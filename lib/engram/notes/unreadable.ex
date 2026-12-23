defmodule Engram.Notes.Unreadable do
  @moduledoc """
  Notes served without their text because their stored text does not open
  (#3238). One such note must not fail a whole catch-up page: the client would
  ask for the same page for good.

  A ciphertext also fails to open under a WRONG key, and then the note is
  fine: a cursor that passes it loses it. So a note counts as damaged only
  once `confirm!/3` has shown that the key is the right one.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.{Crypto, Repo}
  alias Engram.Crypto.{HMAC, RotationGate}
  alias Engram.Logger.Metadata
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
  Checks the `unreadable` ones of `notes`, one page read as the encrypted
  `rows`, then counts and logs each live one. Raises, so the page fails and
  is asked for again, unless each is damaged at rest:

    * no DEK rotation runs, and none starts while this looks (the user row is
      held `FOR SHARE`),
    * the key opens the name of the note's vault, which a rotation re-seals
      with the notes: a node that still caches the old key fails here,
    * the note, read again under that lock, still does not open: one read
      before a rotation that ended meanwhile does open.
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

        case Repo.with_tenant!(user.id, fn -> check(Enum.map(damaged, &by_id[&1.id]), user) end) do
          :ok -> for note <- damaged, is_nil(note.deleted_at), do: report(note, user)
          {:error, reason} -> refuse!(user, reason)
        end

        :ok
    end
  end

  @doc """
  `rows` of a seq feed whose reader leaves out what does not open
  (attachments), served as `changes`: raises when one was left out and the key
  is not proven (`confirm!/3`), so no cursor passes a file that is fine.
  """
  @spec refuse_unproven_gap!([map()], [map()], User.t()) :: :ok
  def refuse_unproven_gap!(changes, rows, user) do
    if length(changes) < length(rows) do
      case Repo.with_tenant!(user.id, fn -> prove_key(rows, user) end) do
        :ok -> :ok
        {:error, reason} -> refuse!(user, reason)
      end
    else
      :ok
    end
  end

  defp check(rows, user) do
    with :ok <- prove_key(rows, user), do: still_closed(rows, user)
  end

  defp prove_key(rows, user) do
    with :ok <- RotationGate.check(user.id, share_lock: true),
         do: key_opens_vaults(rows, user)
  end

  defp key_opens_vaults(rows, user) do
    ids = rows |> Enum.map(& &1.vault_id) |> Enum.uniq()
    vaults = Repo.all(from(v in Vault, where: v.id in ^ids))

    if length(vaults) == length(ids) and
         Enum.all?(vaults, &match?({:ok, _}, Crypto.maybe_decrypt_vault_fields(&1, user))),
       do: :ok,
       else: {:error, :key_not_proven}
  end

  # A row that did not carry its body (`fields: :meta`) is not judged by it.
  defp still_closed(rows, user) do
    now =
      from(n in Note, where: n.kind == "note" and n.id in ^Enum.map(rows, & &1.id))
      |> NoteBody.select_note(NoteBody.read_fields())
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    Enum.find_value(rows, :ok, fn row ->
      again = now[row.id]
      again = if again && is_nil(row.content_ciphertext), do: drop_body(again), else: again

      case again && Crypto.maybe_decrypt_note_fields(again, user) do
        {:error, :decrypt_failed} -> nil
        {:error, reason} -> {:error, reason}
        # Gone, or it opens now.
        _ -> {:error, :changed_meanwhile}
      end
    end)
  end

  defp drop_body(note), do: %{note | content_ciphertext: nil, content_nonce: nil}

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
            "(user_id=#{user.id} reason=#{Engram.Telemetry.error_kind(reason)})"
  end
end
