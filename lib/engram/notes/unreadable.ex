defmodule Engram.Notes.Unreadable do
  @moduledoc """
  Notes served without their text because their stored text does not open
  (#3238). One such note must not fail a whole catch-up page: the client would
  ask for the same page for good.

  A ciphertext also fails to open under a WRONG key, and then the note is
  fine: a cursor that passes it loses it. So a note counts as damaged only
  if it fails with a real decrypt failure (`closed!/3`), and again when read
  a second time under a key shown to be the right one (`confirm_damaged!/2`).
  The attachment feeds, which leave out what does not open, use the same two.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Attachments.Attachment
  alias Engram.{Crypto, Repo, Telemetry}
  alias Engram.Crypto.{HMAC, RotationGate}
  alias Engram.Logger.{DecryptFailure, Metadata}
  alias Engram.Notes.{Note, NoteBody}
  alias Engram.Vaults.Vault

  require Logger

  # From this many live rows on, a page of which NONE opens is refused even
  # under a proven key: more likely a fault of ours than that many damaged
  # notes in a row.
  @page_limit 10

  @meta [
    title_ciphertext: nil,
    title_nonce: nil,
    tags_ciphertext: nil,
    tags_nonce: nil,
    type_ciphertext: nil,
    type_nonce: nil,
    description_ciphertext: nil,
    description_nonce: nil,
    resource_ciphertext: nil,
    resource_nonce: nil
  ]

  @doc """
  What can be served of `row` (encrypted): its metadata, or, if the title or
  tags are what does not open, its path alone. If the path does not open
  either, a row with none, which a client skips. Always `unreadable: true`.
  """
  @spec without_body(Note.t(), User.t()) :: Note.t()
  def without_body(row, user) do
    bare = %{row | content_ciphertext: nil, content_nonce: nil, unreadable: true}

    Enum.find_value([bare, struct!(bare, @meta)], bare, fn attempt ->
      case Crypto.maybe_decrypt_note_fields(attempt, user) do
        {:ok, note} -> note
        {:error, _} -> nil
      end
    end)
  end

  @doc """
  The first half of the rule for a row that did not open, a note or an
  attachment: `:ok` for a real decrypt failure, which `confirm_damaged!/2`
  then has to prove. Any other `reason` (the key did not load) says nothing
  about the row, so it raises and the page is asked for again.
  """
  @spec closed!(Note.t() | Attachment.t(), User.t(), term()) :: :ok
  def closed!(_row, _user, :decrypt_failed), do: :ok

  def closed!(row, user, reason), do: raise_undecryptable!(row, user, reason)

  @doc """
  Logs and raises for a row (a note or an attachment) that did not open: the
  one way a failed decrypt is reported. A key that did not load for now is
  its own error (`Crypto.DekUnavailableError`, a retryable 503).
  """
  @spec raise_undecryptable!(Note.t() | Attachment.t(), User.t(), term()) :: no_return()
  def raise_undecryptable!(row, user, reason) do
    {kind, id_key} =
      case row do
        %Note{} -> {"note", :note_id}
        %Attachment{} -> {"attachment", :attachment_id}
      end

    DecryptFailure.log("decrypt_failed", reason, [{:user_id, user.id}, {id_key, row.id}])

    if Crypto.transient_dek_error?(reason), do: raise(Crypto.DekUnavailableError, reason)

    raise "Phase B #{kind} decryption failed (user_id=#{user.id} " <>
            "#{id_key}=#{row.id} error_kind=#{Telemetry.error_kind(reason)})"
  end

  @doc """
  The second half: raises, so the page fails and is asked for again, unless
  each of `rows` (encrypted, all notes or all attachments, `closed!/3` passed)
  is damaged at rest:

    * no DEK rotation runs, and none starts while this looks (the user row is
      held `FOR SHARE`),
    * the key opens the name of the row's vault, which a rotation re-seals
      with the rows: a node that still caches the old key fails here,
    * the row, read again under that lock, still does not open: one read
      before a rotation that ended meanwhile does open.
  """
  @spec confirm_damaged!([Note.t()] | [Attachment.t()], User.t()) :: :ok
  def confirm_damaged!([], _user), do: :ok

  def confirm_damaged!(rows, user) do
    case Repo.with_tenant!(user.id, fn -> check(rows, user) end) do
      :ok -> :ok
      {:error, reason} -> refuse!(user, reason)
    end
  end

  @doc """
  `confirm_damaged!/2` for the `unreadable` ones of `notes`, one page read as
  the encrypted `rows`, then counts and logs each live one. Also raises on a
  full page of which nothing opens.
  """
  @spec confirm!([Note.t()], [Note.t()], User.t()) :: :ok
  def confirm!(notes, rows, user) do
    case Enum.filter(notes, & &1.unreadable) do
      [] ->
        :ok

      damaged ->
        live = Enum.filter(notes, &is_nil(&1.deleted_at))

        if length(live) >= @page_limit and Enum.all?(live, & &1.unreadable),
          do: refuse!(user, :nothing_opens)

        by_id = Map.new(rows, &{&1.id, &1})
        :ok = confirm_damaged!(Enum.map(damaged, &by_id[&1.id]), user)
        damaged |> Enum.filter(&is_nil(&1.deleted_at)) |> Enum.each(&report(&1, user))
    end
  end

  defp check(rows, user) do
    with :ok <- RotationGate.check(user.id, share_lock: true),
         :ok <- key_opens_vaults(rows, user),
         do: still_closed(rows, user)
  end

  defp key_opens_vaults(rows, user) do
    ids = rows |> Enum.map(& &1.vault_id) |> Enum.uniq()
    vaults = Repo.all(from(v in Vault, where: v.id in ^ids))

    if length(vaults) == length(ids) and
         Enum.all?(vaults, &match?({:ok, _}, Crypto.maybe_decrypt_vault_fields(&1, user))),
       do: :ok,
       else: {:error, :key_not_proven}
  end

  defp still_closed(rows, user) do
    now = rows |> read_again() |> Map.new(&{&1.id, &1})

    Enum.find_value(rows, :ok, fn row ->
      case now[row.id] && open(now[row.id], row, user) do
        {:error, :decrypt_failed} -> nil
        {:error, reason} -> {:error, reason}
        # Gone, or it opens now.
        _ -> {:error, :changed_meanwhile}
      end
    end)
  end

  defp read_again([%Note{} | _] = rows) do
    from(n in Note, where: n.kind == "note" and n.id in ^Enum.map(rows, & &1.id))
    |> NoteBody.select_note(NoteBody.read_fields())
    |> Repo.all()
  end

  defp read_again([%Attachment{} | _] = rows),
    do: Repo.all(from(a in Attachment, where: a.id in ^Enum.map(rows, & &1.id)))

  # A row that did not carry its body (`fields: :meta`) is not judged by it.
  defp open(%Note{} = again, %{content_ciphertext: nil}, user) do
    Crypto.maybe_decrypt_note_fields(
      %{again | content_ciphertext: nil, content_nonce: nil},
      user
    )
  end

  defp open(%Note{} = again, _row, user), do: Crypto.maybe_decrypt_note_fields(again, user)

  defp open(%Attachment{} = again, _row, user),
    do: Crypto.maybe_decrypt_attachment_fields(again, user)

  defp report(note, user) do
    :telemetry.execute([:engram, :notes, :unreadable], %{count: 1}, %{})

    Logger.error(
      "note unreadable, served without its body",
      Metadata.with_category(:error, :crypto,
        user_id: user.id,
        note_hmac: HMAC.hash_id(note.id)
      )
    )
  end

  @spec refuse!(User.t(), term()) :: no_return()
  defp refuse!(user, reason) do
    raise "stored text does not open and is not proven damaged " <>
            "(user_id=#{user.id} reason=#{Telemetry.error_kind(reason)})"
  end
end
