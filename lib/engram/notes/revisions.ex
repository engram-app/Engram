defmodule Engram.Notes.Revisions do
  @moduledoc """
  The version-history write path (#1710, epic #609).

  `record_write/4` runs inside a content write's own transaction, right after
  that write's fenced UPDATE succeeded, and decides whether the save starts a
  new version. A new version starts when a different actor writes, when more
  than the session gap has passed since the open version's last write, or on
  the note's first save after history shipped.

  When it does, the version being closed gets a copy of the note's OLD content
  ciphertext (the outbox). Nothing touches storage, and nothing is decrypted
  unless the old text is only in the CRDT state (`Engram.Notes.BodyStamp`):
  then it is derived and sealed here, and the outbox holds the same kind of
  copy either way. `Engram.Workers.FinalizeRevision` moves the copy to
  storage after commit.

  ## Why after the write, not before

  A losing fenced write does not abort its transaction. The checkpoint's
  `update_all` returns `{0, _}` and the transaction commits, and
  `Notes.lookup_and_write` retries INSIDE the same transaction. A history step
  placed before the write would commit a version for a save that never
  happened. After a successful UPDATE the note row is locked until commit, so
  concurrent saves to one note serialize behind it, history step included.

  ## Recording is decided before the transaction

  Each caller evaluates `recording?/1` (the global switch AND the tier key)
  BEFORE opening its write transaction and passes the boolean in. The billing
  lookup then never runs under the vault row lock `Vaults.next_seq!` takes, and
  the same answer gates the post-commit finalize enqueue (`finalize?/3`).

  ## History never fails a save

  Every statement runs with `mode: :savepoint`, so a failure rolls back only
  itself and leaves the caller's transaction usable. The function-level rescue
  is total (every exception, not just database errors): a cast error or a bad
  AAD argument must not fail the caller's save any more than a constraint
  violation may. It logs at error level with a redacted reason and returns
  `:error`. That is a deliberate isolation boundary, not a silent swallow:
  losing one history entry is the right trade against losing the user's write,
  and the log line says so on its own key. `recording?/1` holds the same line
  for the billing lookup: a failure there logs and records nothing.
  """
  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Billing
  alias Engram.Crypto
  alias Engram.Crypto.{Envelope, HMAC}
  alias Engram.Logger.Metadata
  alias Engram.Notes.{BodyStamp, Helpers, Note, Revision}
  alias Engram.{Repo, Storage}

  require Logger

  @savepoint [mode: :savepoint]
  # A drifted note is copied about once. This bounds a note some path would
  # find drifted at every save: nothing prunes these copies.
  @max_drift_copies 20

  @doc """
  True when history is recorded for `user`: the global switch AND the tier key.
  Call it before the write's transaction. A failed billing lookup logs and
  answers false, so it never fails the save it gates.
  """
  @spec recording?(User.t()) :: boolean()
  def recording?(%User{} = user) do
    Application.get_env(:engram, :history_recording, false) and
      Billing.granted?(user, :history_enabled)
  rescue
    e ->
      Logger.error(
        "history recording? lookup failed user_id=#{user.id} err=#{Metadata.safe_reason(e)} " <>
          "at=#{Metadata.format_location(__STACKTRACE__)}",
        Metadata.with_category(:error, :sync, user_id: user.id)
      )

      false
  end

  @doc """
  Whether a committed write should enqueue `FinalizeRevision`: history was
  recording for it, it UPDATED an existing note (a create has no old text to
  copy), and the content changed.
  """
  @spec finalize?(boolean(), String.t() | nil, String.t() | nil) :: boolean()
  def finalize?(recording, prev_hash, new_hash),
    do: recording and is_binary(prev_hash) and prev_hash != new_hash

  @doc """
  Record a content write. Call inside the write's transaction, AFTER its fenced
  UPDATE succeeded. `existing` is the PRE-write row: its `content_ciphertext`
  is the text being replaced. `recording` is `recording?/1`, evaluated before
  the transaction opened.
  """
  @spec record_write(Note.t(), String.t(), boolean(), DateTime.t()) :: :ok | :skipped | :error
  def record_write(existing, actor, recording, now \\ DateTime.utc_now())

  def record_write(%Note{}, actor, false, _now) when is_binary(actor), do: :skipped

  def record_write(%Note{} = existing, actor, true, now) when is_binary(actor) do
    do_record_write(existing, actor, now)
  rescue
    e ->
      Logger.error(
        "history record_write failed note_id=#{existing.id} err=#{Metadata.safe_reason(e)} " <>
          "at=#{Metadata.format_location(__STACKTRACE__)}",
        Metadata.with_category(:error, :sync, note_id: existing.id)
      )

      :error
  end

  @doc """
  Keep the stored body of `existing` before a save replaces text only it holds
  (`Engram.Notes.DriftedBody`), whatever the tier's history setting. Unlike
  `record_write/4` it always makes a copy and says when it could not, so the
  caller can refuse the save. `hash` is the stored body's own content hash:
  a body already in history is not copied twice, its version becomes the copy
  (`:already`).

  Its origin is `drift`: the only copy of text the user never deleted, so
  retention (#1712) must skip it. A note holds at most `max_drift_copies/0`:
  past that a new body is not copied (`:full`, logged) and the save goes on.
  Callers hold the vault seq lock, so the count cannot race.
  """
  @spec keep_drifted(Note.t(), String.t() | nil) :: :kept | :already | :full | :failed
  def keep_drifted(%Note{} = existing, hash) do
    keep_once(existing, hash, fn ->
      attrs = %{actor: "maintenance", origin: "drift", content_hash: hash}
      insert_copy(existing, attrs, DateTime.utc_now())
    end)
  end

  @doc "`keep_drifted/2` for `text` the row does not store."
  @spec keep_drifted_text(Note.t(), User.t(), String.t()) :: :kept | :already | :full | :failed
  def keep_drifted_text(%Note{} = note, %User{} = user, text) do
    case Crypto.dek_content_hash_key(user) do
      {:ok, key} ->
        keep_once(note, Crypto.hmac_content_hash(key, text), fn ->
          case keep_text(note, user, text, %{actor: "maintenance", origin: "drift"}) do
            {:ok, _id} -> :ok
            :error -> :error
          end
        end)

      _ ->
        :failed
    end
  end

  defp keep_once(existing, hash, insert) do
    cond do
      claimed_from_history?(existing.id, hash) ->
        :already

      drift_copies_full?(existing.id) ->
        Logger.warning(
          "history drift copies full note=#{HMAC.hash_id(existing.id)} max=#{@max_drift_copies}",
          Metadata.with_category(:warning, :sync)
        )

        :full

      true ->
        case insert.() do
          :ok -> :kept
          :error -> :failed
        end
    end
  rescue
    e ->
      Logger.error(
        "history keep_drifted failed note_id=#{existing.id} err=#{Metadata.safe_reason(e)} " <>
          "at=#{Metadata.format_location(__STACKTRACE__)}",
        Metadata.with_category(:error, :sync, note_id: existing.id)
      )

      :failed
  end

  @doc "How many copies `keep_drifted/2` keeps of one note."
  def max_drift_copies, do: @max_drift_copies

  @doc """
  A closed version holding `text` of `note`, whatever the tier's history
  setting: what a repair saw, or is about to write. `attrs` names its writer,
  origin and, for a linked pair, `restored_from_id`. The row's `content_hash`
  is `text`'s, under the user's current key.
  """
  @spec keep_text(Note.t(), User.t(), String.t(), map()) :: {:ok, Ecto.UUID.t()} | :error
  def keep_text(%Note{} = note, %User{} = user, text, attrs) when is_binary(text) do
    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, key} <- Crypto.dek_content_hash_key(user) do
      {ct, nonce} = Envelope.encrypt(text, dek, Crypto.aad_for_row(:notes, :content, note.id))

      copy = %{
        pending_ciphertext: ct,
        pending_nonce: nonce,
        pending_dek_version: Crypto.row_version_aad_bound(),
        content_hash: Crypto.hmac_content_hash(key, text)
      }

      now = DateTime.utc_now()

      %{
        note_id: note.id,
        user_id: note.user_id,
        vault_id: note.vault_id,
        session_started_at: note.updated_at || now,
        closed_at: now
      }
      |> Map.merge(copy)
      |> Map.merge(attrs)
      |> Revision.closed_copy_changeset()
      |> Repo.insert(@savepoint)
      |> case do
        {:ok, rev} -> {:ok, rev.id}
        {:error, _changeset} -> refused(note.id)
      end
    else
      _ -> refused(note.id)
    end
  rescue
    e ->
      Logger.error(
        "history keep_text failed note=#{HMAC.hash_id(note.id)} err=#{Metadata.safe_reason(e)} " <>
          "at=#{Metadata.format_location(__STACKTRACE__)}",
        Metadata.with_category(:error, :sync)
      )

      :error
  end

  @doc """
  Whether the note's NEWEST version by `actor` is this linked before/after
  pair; if so it is dated now, so a run that uses the pair again is found by
  its own time (`CanvasUndo`'s `since:`). An older equal pair does not count:
  the undo reads only the newest.
  """
  @spec renew_pair?(Ecto.UUID.t(), String.t(), String.t(), String.t()) :: boolean()
  def renew_pair?(note_id, actor, before_hash, after_hash) do
    newest =
      from(a in Revision,
        left_join: b in Revision,
        on: b.id == a.restored_from_id,
        where: a.note_id == ^note_id and a.actor == ^actor,
        order_by: [desc: a.id],
        limit: 1,
        select: {a.id, b.content_hash, a.content_hash}
      )

    case Repo.one(newest) do
      {id, ^before_hash, ^after_hash} ->
        now = DateTime.utc_now()

        {1, _} =
          Repo.update_all(from(r in Revision, where: r.id == ^id),
            set: [inserted_at: now, updated_at: now]
          )

        true

      _ ->
        false
    end
  end

  @doc """
  A version's text, from its outbox copy or from storage, checked against the
  `content_hash` it was kept with. Inside the user's tenant.
  """
  @spec read_text(Revision.t(), User.t()) :: {:ok, String.t()} | {:error, term()}
  def read_text(%Revision{} = rev, %User{} = user) do
    with {:ok, text} <- copy_text(rev, user),
         {:ok, key} <- Crypto.dek_content_hash_key(user),
         true <- Crypto.hmac_content_hash(key, text) == rev.content_hash do
      {:ok, text}
    else
      false -> {:error, :hash_mismatch}
      error -> error
    end
  end

  defp copy_text(%Revision{pending_ciphertext: ct} = rev, user) when is_binary(ct),
    do: decrypt_pending(rev, user)

  defp copy_text(%Revision{storage_key: key, blob_nonce: nonce} = rev, user)
       when is_binary(key) do
    with {:ok, blob} <- Storage.adapter().get(key),
         {:ok, dek} <- Crypto.get_dek(user),
         aad = Crypto.aad_for_row(:note_revisions, :content, rev.id),
         {:ok, text} <- Envelope.decrypt(blob, nonce, dek, aad) do
      {:ok, text}
    else
      :error -> {:error, :decrypt_failed}
      error -> error
    end
  end

  defp copy_text(%Revision{}, _user), do: {:error, :no_copy}

  @doc "Whether a note holds all the copies it may (`keep_drifted/2` answers `:full`)."
  @spec drift_copies_full?(Ecto.UUID.t()) :: boolean()
  def drift_copies_full?(note_id) do
    copies =
      Revision
      |> where([r], r.note_id == ^note_id and r.origin == "drift")
      |> Repo.aggregate(:count, @savepoint)

    copies >= @max_drift_copies
  end

  @doc """
  Whether a copy `keep_drifted/2` made of the body hashing to `hash` can be
  read back: its text, from the row or from storage, hashes to it again.
  `key` is the user's content hash key. Opens its own tenant transaction, so
  never inside one: a storage read would hold it open.
  """
  @spec drift_copy_reads?(User.t(), Ecto.UUID.t(), String.t(), binary()) :: boolean()
  def drift_copy_reads?(%User{} = user, note_id, hash, key) do
    copies =
      Repo.with_tenant!(user.id, fn ->
        Repo.all(
          from(r in Revision,
            where: r.note_id == ^note_id and r.origin == "drift" and r.content_hash == ^hash
          )
        )
      end)

    Enum.any?(copies, fn copy ->
      case copy_text(copy, user) do
        {:ok, text} -> Crypto.hmac_content_hash(key, Helpers.scrub_utf8(text, :read)) == hash
        _ -> false
      end
    end)
  end

  @doc "Whether the user has a copy `keep_drifted/2` made. In the user's tenant."
  @spec drift_copies?(Ecto.UUID.t()) :: boolean()
  def drift_copies?(user_id),
    do: Repo.exists?(from(r in Revision, where: r.user_id == ^user_id and r.origin == "drift"))

  defp claimed_from_history?(_note_id, nil), do: false

  # A version of any origin that holds this body becomes the drift copy: as an
  # `edit` it could be pruned, and it is the only copy from here on.
  defp claimed_from_history?(note_id, hash) do
    {marked, _} =
      Revision
      |> where([r], r.note_id == ^note_id and r.content_hash == ^hash)
      |> where([r], not is_nil(r.pending_ciphertext) or not is_nil(r.storage_key))
      |> Repo.update_all([set: [origin: "drift"]], @savepoint)

    marked > 0
  end

  # ONE statement whatever the case: the touch of the common write (same
  # writer, inside the session gap) is a data-modifying CTE, and the same
  # statement returns the open version, so a miss decides from it without a
  # second read. (It was a read, then the touch.)
  defp do_record_write(existing, actor, now) do
    case touch_or_open(existing.id, actor, now) do
      {%Revision{}, true} ->
        :ok

      {%Revision{actor: ^actor} = open, false} ->
        if within_gap?(open.updated_at, now),
          do: touch(open, now),
          else: close_and_open(open, existing, actor, now)

      {%Revision{} = open, false} ->
        close_and_open(open, existing, actor, now)

      nil ->
        first_or_orphaned(existing, actor, now)
    end
  end

  # `{open_version, touched?}`, or nil when the note has no open version. The
  # CTE's UPDATE is the touch; the outer SELECT reads the pre-statement
  # snapshot, so it sees the open row either way.
  defp touch_or_open(note_id, actor, now) do
    since = DateTime.add(now, -session_gap_seconds(), :second)

    touch =
      Revision
      |> where(
        [r],
        r.note_id == ^note_id and is_nil(r.closed_at) and r.actor == ^actor and
          r.updated_at >= ^since
      )
      |> update([r], set: [updated_at: ^now])
      |> select([r], %{id: r.id})

    Revision
    |> with_cte("touched_revision", as: ^touch, operation: :update_all)
    |> where([r], r.note_id == ^note_id and is_nil(r.closed_at))
    |> select([r], {r, fragment("EXISTS (SELECT 1 FROM touched_revision)")})
    |> Repo.one(@savepoint)
  end

  # The session gap runs from the open version's own last write, not from
  # notes.updated_at, which renames and folder moves bump too. So each
  # coalesced write restarts it.
  defp touch(open, now) do
    query = from(r in Revision, where: r.id == ^open.id and is_nil(r.closed_at))

    case Repo.update_all(query, [set: [updated_at: now]], @savepoint) do
      {1, _} -> :ok
      {0, _} -> refused(open.note_id)
    end
  end

  # No open version. Either the note has no history at all (first save after
  # history shipped), or a later issue left history without an open row (#1711
  # restore, #1712 prune). Either way keep the text being replaced as a
  # baseline: its author is unknown, so it is not credited to this writer.
  defp first_or_orphaned(existing, actor, now) do
    copy_result =
      if has_content?(existing),
        do: insert_baseline(existing, now),
        else: :ok

    with :ok <- copy_result, do: insert_open(existing, actor, now)
  end

  # No text to keep: drop the open version rather than close it with neither
  # a pending copy nor a blob, the same rule the baseline follows.
  defp close_and_open(open, existing, actor, now) do
    if has_content?(existing),
      do: close_with_copy(open, existing, actor, now),
      else: replace_open(open, existing, actor, now)
  end

  defp replace_open(open, existing, actor, now) do
    query = from(r in Revision, where: r.id == ^open.id and is_nil(r.closed_at))

    case Repo.delete_all(query, @savepoint) do
      {1, _} -> insert_open(existing, actor, now)
      {0, _} -> refused(existing.id)
    end
  end

  defp close_with_copy(open, existing, actor, now) do
    query = from(r in Revision, where: r.id == ^open.id and is_nil(r.closed_at))
    set = [closed_at: now, updated_at: now] ++ Map.to_list(copy_of(existing))

    case Repo.update_all(query, [set: set], @savepoint) do
      {1, _} -> insert_open(existing, actor, now)
      {0, _} -> refused(existing.id)
    end
  end

  defp insert_open(existing, actor, now) do
    %{
      note_id: existing.id,
      user_id: existing.user_id,
      vault_id: existing.vault_id,
      actor: actor,
      origin: origin_for(actor),
      session_started_at: now
    }
    |> Revision.open_changeset()
    # The session gap is measured from here (see touch/2).
    |> Ecto.Changeset.put_change(:updated_at, now)
    |> insert(existing.id)
  end

  defp insert_baseline(existing, now),
    do: insert_copy(existing, %{actor: "baseline", origin: "baseline"}, now)

  # A version born closed. `attrs` names its writer and may name its hash.
  defp insert_copy(existing, attrs, now) do
    %{
      note_id: existing.id,
      user_id: existing.user_id,
      vault_id: existing.vault_id,
      session_started_at: existing.updated_at || now,
      closed_at: now
    }
    |> Map.merge(copy_of(existing))
    |> Map.merge(attrs)
    |> Revision.closed_copy_changeset()
    |> insert(existing.id)
  end

  defp insert(changeset, note_id) do
    case Repo.insert(changeset, @savepoint) do
      {:ok, _} -> :ok
      {:error, _changeset} -> refused(note_id)
    end
  end

  defp refused(note_id) do
    Logger.error(
      "history version refused note=#{HMAC.hash_id(note_id)}",
      Metadata.with_category(:error, :sync)
    )

    :error
  end

  # The outbox copy: the note's own ciphertext, still bound to the notes AAD of
  # note_id, plus the AAD-format marker needed to decrypt it later.
  # A row that stores no text gets its derived text sealed under that AAD.
  defp copy_of(existing) do
    {ct, nonce} = old_envelope(existing)

    %{
      pending_ciphertext: ct,
      pending_nonce: nonce,
      pending_dek_version: existing.dek_version,
      content_hash: existing.content_hash
    }
  end

  # Only a version that closes pays the owner read and the derive. A text
  # that cannot be derived raises: `record_write/4` logs it and keeps the save.
  defp old_envelope(%Note{content_ciphertext: ct} = existing) do
    if BodyStamp.stamped?(ct) do
      {:ok, envelope} = Crypto.content_envelope(existing, Accounts.get_user!(existing.user_id))
      envelope
    else
      {ct, existing.content_nonce}
    end
  end

  # An empty note encrypts to the bare AEAD tag. There is nothing to go back
  # to. (`BodyWrite` never stamps an empty text.)
  defp has_content?(%Note{content_ciphertext: ct}) when is_binary(ct),
    do: BodyStamp.stored_bytes(ct) > Envelope.tag_bytes()

  defp has_content?(_), do: false

  defp within_gap?(%DateTime{} = last, now),
    do: DateTime.diff(now, last, :second) <= session_gap_seconds()

  defp within_gap?(_, _now), do: false

  defp session_gap_seconds,
    do: Application.get_env(:engram, :history_session_gap_minutes, 10) * 60

  defp origin_for("restore"), do: "restore"
  defp origin_for(_actor), do: "edit"

  @doc """
  Decrypt a version's outbox copy. It is the note's own ciphertext, so it
  decrypts exactly as `notes.content` would: notes AAD of note_id when the
  copied row was AAD-bound, empty AAD for a legacy row.
  """
  @spec decrypt_pending(Revision.t(), User.t()) :: {:ok, String.t()} | {:error, term()}
  def decrypt_pending(
        %Revision{pending_ciphertext: ct, pending_nonce: nonce, pending_dek_version: v} = rev,
        %User{} = user
      )
      when is_binary(ct) and is_binary(nonce) and is_integer(v) do
    aad =
      if v >= Crypto.row_version_aad_bound(),
        do: Crypto.aad_for_row(:notes, :content, rev.note_id),
        else: <<>>

    with {:ok, dek} <- Crypto.get_dek(user) do
      case Envelope.decrypt(ct, nonce, dek, aad) do
        {:ok, text} -> {:ok, text}
        :error -> {:error, :decrypt_failed}
      end
    end
  end

  def decrypt_pending(%Revision{}, _user), do: {:error, :nothing_pending}
end
