defmodule Engram.Notes.DriftedBody do
  @moduledoc """
  Keeps what only a note's stored body holds before a save replaces it.

  A save writes the text of the CRDT copy over the stored body
  (`note_bodies.content_ct`). On an old note the two can differ from before the
  save: a property only the stored body shows, a board beside old top-level
  keys, a board the state never held (#3136). The save would then drop text
  nobody deleted.

  The user edits what the CRDT copy shows. So the row's OWN state, before this
  save, tells the two cases apart: it projects the stored body, and whatever
  the save removes was removed on purpose; or it does not, and the stored body
  goes into version history first, in the save's transaction. The one false
  copy is a delete that only ever reached the CRDT copy. It costs a row.

  A save writes both copies alike, so a drifted note is copied about once.

  ## Cost

  A REST or MCP write hashes the text its merge already started from. A room
  asks once: at bind, or with one derive of the row's state at its first
  checkpoint (`:body_checked`). Neither adds a query. The stored body is read
  only where the hashes differ.

  ## Fail closed

  `check/4` runs before the vault seq lock, `keep/1` after it and before the
  fenced write, so saves of one vault queue there and the second finds the
  first one's copy. No copy, no save: the checkpoint keeps its tail and room,
  whose timer retries it a few times and then waits for the next edit or the
  room's end; a REST or MCP write answers a transient error. Each failure
  counts (`result: "failed"`) and logs, so a note stuck on one is seen.

  A stored body that cannot be decrypted is copied as it is and never blocks.
  Nor does a full history: past `Revisions.max_drift_copies/0` copies of one
  note the save goes through without one (`result: "full"`, logged).

  Kill switch: the `drifted_body_copy` service override, default ON.
  """

  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Crypto.{Envelope, RotationGate, RotationInProgressError}
  alias Engram.Notes.{BodyDrift, CrdtText, LineEndings, Note, NoteBody, Revisions}
  alias Engram.{Repo, ServiceConfig}

  @event [:engram, :notes, :drifted_body]
  @stored_body [:content_ciphertext, :content_nonce, :dek_version]
  # What `PreImageFence` compares.
  @fence [:seq, :crdt_state_nonce]

  @type verdict :: :clean | {:keep, Note.t(), String.t() | nil}

  @doc """
  Whether the row's stored body must be kept before a save replaces it.
  `note` is the pre-write row with its path, `state` its decrypted CRDT state
  (nil: none), `key` the user's content hash key. Most rows store no path: the
  caller derives it. One without any is never taken for clean.
  """
  @spec check(Note.t(), binary() | nil, User.t(), binary()) :: verdict()
  def check(%Note{} = note, state, %User{} = user, key) do
    kind = kind(note.path)

    # Any other file keeps no text of its own in step with the state: its
    # checkpoint never writes the body.
    if kind != nil and on?(),
      do: compare(note, shown(note, state, kind), kind, user, key),
      else: :clean
  end

  defp on?, do: ServiceConfig.get(:drifted_body_copy, true) != false

  @doc "The verdict for a row whose state or key could not be read: keep its body."
  @spec unjudged(Note.t()) :: verdict()
  def unjudged(%Note{} = note),
    do: if(on?(), do: {:keep, with_stored_body(note), note.content_hash}, else: :clean)

  defp kind(nil), do: :unknown
  defp kind(path), do: CrdtText.kind(path)

  defp shown(_note, _state, :unknown), do: nil

  defp shown(note, state, kind) do
    case CrdtText.derive(state, [], kind, note_id: note.id) do
      {:ok, text, _clients} -> text
      {:error, _reason} -> nil
    end
  end

  @doc "Whether `text` is the row's stored body, by its hash."
  @spec stored?(Note.t(), String.t() | nil, binary()) :: boolean()
  def stored?(_note, nil, _key), do: false
  def stored?(note, text, key), do: Crypto.hmac_content_hash(key, text) == note.content_hash

  defp compare(note, text, kind, user, key) do
    if stored?(note, text, key),
      do: :clean,
      else: compare_read(note, read_body(note, @fence ++ @stored_body), text, kind, user, key)
  end

  # Another save committed since `note` was read. It kept what had to be kept,
  # and this one misses its fence: copying the new body would keep text nobody
  # lost. Only what the fence compares says so: a re-encode gives the body a
  # new nonce and moves neither, and this save still replaces that body.
  defp compare_read(note, now, text, kind, user, key) do
    if now != nil and Map.take(now, @fence) == Map.take(note, @fence),
      do: note |> put_body(now) |> compare_stored(text, kind, user, key),
      else: :clean
  end

  defp compare_stored(%Note{content_ciphertext: ct} = note, text, kind, user, key)
       when is_binary(ct) do
    cond do
      # The bare tag: an empty body, nothing to keep.
      byte_size(ct) <= Envelope.tag_bytes() ->
        :clean

      stored = stored_text(note, user) ->
        if text != nil and formatting_only?(text, stored, kind),
          do: :clean,
          else: {:keep, note, Crypto.hmac_content_hash(key, stored)}

      true ->
        {:keep, note, note.content_hash}
    end
  end

  defp compare_stored(_no_body, _text, _kind, _user, _key), do: :clean

  defp stored_text(note, user) do
    case Crypto.decrypt_note_body_stored(note, user) do
      {:ok, %Note{content: stored}} when is_binary(stored) -> stored
      _ -> nil
    end
  end

  # Only what is surely formatting. The audit's `:frontmatter_format_only` and
  # `:canvas_format_only` are left out on purpose: a copy too many costs a row
  # and loses nothing, a wrong class trusted here would lose text. Unsure: copy.
  defp formatting_only?(text, stored, :text),
    do: LineEndings.to_lf(text) == LineEndings.to_lf(stored)

  defp formatting_only?(text, stored, :canvas),
    do: BodyDrift.classify(text, stored, :canvas) in [:match, :canvas_blank]

  @doc """
  Makes the copy `check/4` asked for. Inside the save's transaction, after
  `Vaults.next_seq!` and before the fenced write.
  """
  @spec keep(verdict()) :: :ok | {:error, :drifted_body_not_kept}
  def keep(:clean), do: :ok

  def keep({:keep, %Note{} = note, hash}) do
    :ok = hold_off_rotation!(note.user_id)
    result = copy_fun().(note, hash)
    :telemetry.execute(@event, %{count: 1}, %{result: to_string(result), kind: kind(note.path)})
    if result == :failed, do: {:error, :drifted_body_not_kept}, else: :ok
  end

  # A rotation does not rewrap copies, so it asks for them once it holds the
  # user's lock. This holds the user row until the save commits: a rotation
  # either waits and sees this copy, or came first and the save stops here,
  # answered as every save during a rotation is.
  defp hold_off_rotation!(user_id) do
    if RotationGate.check(user_id, share_lock: true) == {:error, :rotation_in_progress},
      do: raise(RotationInProgressError),
      else: :ok
  end

  # Test seam, as `CanvasHeal`'s: compiled in only by config/test.exs.
  if Application.compile_env(:engram, :canvas_heal_test_seams, false) do
    defp copy_fun,
      do: Application.get_env(:engram, :drifted_body_copy_fun) || (&Revisions.keep_drifted/2)
  else
    defp copy_fun, do: &Revisions.keep_drifted/2
  end

  @doc """
  `note` with its stored body, for a row read without one: such a row reads as
  an empty body. The nonce and key version that open it come along. An MCP edit
  prepares its write outside a transaction, so this enters the tenant itself.
  """
  @spec with_stored_body(Note.t()) :: Note.t()
  def with_stored_body(%Note{} = note) do
    case read_body(note, @stored_body) do
      %Note{} = row -> put_body(note, row)
      nil -> note
    end
  end

  defp read_body(note, fields),
    do: Repo.with_tenant!(note.user_id, fn -> NoteBody.get(note.id, fields) end)

  defp put_body(note, row), do: struct!(note, Map.take(row, @stored_body))
end
