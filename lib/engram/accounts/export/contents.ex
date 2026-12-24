defmodule Engram.Accounts.Export.Contents do
  @moduledoc """
  What goes into one vault's export zip: a lazy list of `Zstream` entries, read
  and decrypted one at a time as the zip is written.

  Notes come from `Engram.Notes.current_text/3` (the text the app shows, edits
  not yet checkpointed included) and attachments from the readers in
  `Engram.Attachments`, a segment at a time for a segmented file. Both sit at
  the path the app shows them at. Only ids are listed up front, so memory is
  bounded by the largest note or segment, not by the vault. A format-1
  attachment is one sealed blob and is read whole, as every other reader does.

  An item that cannot be read is left out and listed in
  `EXPORT-WARNINGS.txt`. A segmented file that fails part way is already partly
  in the zip: it stays, and is listed as incomplete. An outage is not
  "unreadable": it raises `InterruptedError` so the job runs again, until the last
  attempt (`last?`), which takes what it can get.

  The user's key is the exception (`key_fault/1`): without it nothing can be
  read, and the readers report that as damage. So it is asked for on its own,
  and its failure ends the last attempt too, rather than list a whole vault as
  unreadable. A key rotation in progress ends any attempt.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.Export.EntryNames
  alias Engram.Accounts.Export.InterruptedError
  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Format
  alias Engram.Attachments.Location, as: AttachmentLocation
  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.Notes
  alias Engram.Notes.Location
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Storage.MimeWhitelist

  @warnings_file "EXPORT-WARNINGS.txt"
  @page 200
  @attempts 4
  @missing [:blob_missing, :not_found]

  defstruct [:user_id, :vault_id, :names, :warnings, :note_ids, :attachment_ids, last?: false]

  @type t :: %__MODULE__{}

  @doc "Lists the live notes and attachments of one vault. Call `close/1` when done."
  @spec open(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) :: t()
  def open(user_id, vault_id, opts \\ []) do
    owner = %{id: user_id}

    {note_ids, attachment_ids} =
      Repo.with_tenant!(user_id, fn ->
        {Repo.all(from(n in live_notes(owner, vault_id), select: n.id, order_by: n.id)),
         Repo.all(
           from(a in Attachments.scoped_live(owner, vault_id), select: a.id, order_by: a.id)
         )}
      end)

    names = EntryNames.new()
    @warnings_file = EntryNames.place(names, @warnings_file)

    %__MODULE__{
      user_id: user_id,
      vault_id: vault_id,
      names: names,
      warnings: :ets.new(:export_warnings, [:ordered_set, :private]),
      note_ids: note_ids,
      attachment_ids: attachment_ids,
      last?: Keyword.get(opts, :last?, false)
    }
  end

  @spec close(t()) :: true
  def close(%__MODULE__{} = c) do
    EntryNames.close(c.names)
    :ets.delete(c.warnings)
  end

  @doc "How many items the vault holds."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{} = c), do: length(c.note_ids) + length(c.attachment_ids)

  @doc "How many of them are notes."
  @spec note_count(t()) :: non_neg_integer()
  def note_count(%__MODULE__{} = c), do: length(c.note_ids)

  @doc "How many of them were left out or are incomplete, once `entries/1` was consumed."
  @spec warning_count(t()) :: non_neg_integer()
  def warning_count(%__MODULE__{} = c), do: :ets.info(c.warnings, :size)

  @doc "The zip's entries, the warnings file last. Consume once, in the process that opened `c`."
  @spec entries(t()) :: Enumerable.t()
  def entries(%__MODULE__{} = c) do
    Stream.concat([
      items(c, c.note_ids, &note_rows/3, &note_entry/3),
      items(c, c.attachment_ids, &attachment_rows/3, &attachment_entry/3),
      Stream.flat_map([:warnings], fn _ -> warnings_entry(c) end)
    ])
  end

  defp items(c, ids, rows, entry) do
    ids
    |> Stream.chunk_every(@page)
    |> Stream.flat_map(fn page ->
      # Fresh for every page: a key rotation may have run since the last.
      user = keyed_user!(c)
      Stream.flat_map(rows.(c, user, page), &entry.(c, user, &1))
    end)
  end

  defp user!(c) do
    with %User{deleted_at: nil} = user <- Accounts.get_user_uncached(c.user_id),
         :ok <- RotationGate.check_user(user) do
      user
    else
      # Rows already moved to the new key would read as damaged.
      {:error, :rotation_in_progress} -> raise InterruptedError, reason: :rotation_in_progress
      _ -> raise InterruptedError, reason: :gone
    end
  end

  # `user!/1` with a key that loads.
  defp keyed_user!(c) do
    user = user!(c)
    :ok = retrying(c, user, &if(fault = key_fault(&1), do: {:error, fault}, else: :ok))
    user
  end

  @doc """
  `{:key, label}` when the user's key does not load, whatever the reason: a
  stalled or throttled key service, a refusal, a key that no longer opens. Nil
  when it does, or when there is none (nothing of theirs is encrypted).
  """
  @spec key_fault(User.t()) :: {:key, atom()} | nil
  def key_fault(%User{} = user) do
    case Crypto.get_dek(user) do
      {:ok, _dek} -> nil
      {:error, :no_dek} -> nil
      {:error, _reason} = failed -> {:key, Crypto.key_reason(failed)}
    end
  end

  # -- notes ------------------------------------------------------------------

  defp live_notes(user, vault_id),
    do: from(n in Notes.scoped_live(user, vault_id), where: n.kind == "note")

  defp note_rows(c, user, ids) do
    fields = Location.select_fields([:mtime_at, :updated_at])

    rows =
      Repo.with_tenant!(user.id, fn ->
        Repo.all(
          from(n in live_notes(user, c.vault_id),
            where: n.id in ^ids,
            order_by: n.id,
            select: struct(n, ^fields)
          )
        )
      end)

    with_paths(c, user, rows, &Location.paths/2)
  end

  # `rows` with the path each is shown at. The readers answer nil for a path
  # that does not decrypt AND for a key that did not load just then, so those
  # are read once more with a key known to load.
  defp with_paths(c, user, rows, read) do
    paths = read.(user, rows)

    paths =
      case Enum.filter(rows, &is_nil(paths[&1.id])) do
        [] -> paths
        unread -> Map.merge(paths, read.(keyed_user!(c), unread))
      end

    Enum.map(rows, &{&1, paths[&1.id]})
  end

  defp note_entry(c, _user, {row, nil}), do: warn(c, "Note", row.id, nil, :unreadable)

  defp note_entry(c, user, {%Note{} = row, path}) do
    case retrying(c, user, &read_note(&1, row.id)) do
      {:ok, text} -> [entry(c, path, [text], row)]
      :gone -> []
      {:error, reason} -> warn(c, "Note", row.id, path, reason)
    end
  end

  defp read_note(user, id) do
    case Notes.fetch_note_with_tail(id, user.id) do
      {:ok, note, tail} -> guarded(fn -> Notes.current_text(user, note, tail) end)
      # Deleted since the list was read: no longer the user's live data.
      {:error, _} -> :gone
    end
  end

  # -- attachments ------------------------------------------------------------

  defp attachment_rows(c, user, ids) do
    fields = AttachmentLocation.row_fields() ++ [:mime_type, :mtime_at, :updated_at]

    rows =
      Repo.with_tenant!(user.id, fn ->
        Repo.all(
          from(a in Attachments.scoped_live(user, c.vault_id),
            where: a.id in ^ids,
            order_by: a.id,
            select: struct(a, ^fields)
          )
        )
      end)

    with_paths(c, user, rows, &attachment_paths/2)
  end

  defp attachment_paths(user, rows) do
    shown = AttachmentLocation.shown_paths(user, rows)
    Map.new(rows, &{&1.id, Map.get_lazy(shown, &1.id, fn -> stored_path(&1, user) end)})
  end

  defp stored_path(row, user) do
    case Crypto.maybe_decrypt_attachment_fields(row, user) do
      {:ok, %{path: path}} -> path
      _ -> nil
    end
  end

  defp attachment_entry(c, _user, {row, nil}), do: warn(c, "File", row.id, nil, :unreadable)

  defp attachment_entry(c, user, {%Attachment{} = row, path}) do
    case retrying(c, user, &read_file(c, &1, row.id, nil, 0)) do
      {:ok, bytes, next} ->
        [entry(c, path, Stream.concat([bytes], rest(c, row, path, next)), row)]

      :gone ->
        []

      {:error, reason} ->
        warn(c, "File", row.id, path, reason)
    end
  end

  defp rest(c, row, path, next) do
    Stream.unfold(next, fn
      :done ->
        nil

      {key, offset} ->
        case retrying(c, user!(c), &read_file(c, &1, row.id, key, offset)) do
          {:ok, bytes, next} ->
            {bytes, next}

          _failed ->
            _ = warn(c, "File", row.id, path, :incomplete)
            nil
        end
    end)
  end

  # One step of a file from byte `offset`: `{:ok, iodata, next}`, `next` being
  # `:done` or where to go on. The row is read again every time, so a rotated
  # file key is picked up. `key` pins the stored object the first step read:
  # a file replaced half way must not become a mix of both.
  defp read_file(c, user, id, key, offset) do
    att =
      Repo.with_tenant!(user.id, fn ->
        Repo.one(from(a in Attachments.scoped_live(user, c.vault_id), where: a.id == ^id))
      end)

    cond do
      is_nil(att) -> :gone
      key && att.storage_key != key -> {:error, :replaced}
      true -> guarded(fn -> read_step(user, att, offset) end)
    end
  end

  defp read_step(user, att, offset) do
    with :ok <- Attachments.servable(att) do
      if Format.segmented?(att) and att.size_bytes > 0 and is_binary(att.storage_key),
        do: read_segment(user, att, offset),
        else: read_whole(user, att)
    end
  end

  defp read_segment(user, att, offset) do
    last = min(offset + att.segment_size, att.size_bytes) - 1

    with {:ok, stream} <- Attachments.segment_stream(user, att, offset, last),
         {:ok, bytes} <- collect(stream) do
      {:ok, bytes, if(last + 1 < att.size_bytes, do: {att.storage_key, last + 1}, else: :done)}
    end
  end

  defp read_whole(user, att) do
    case Attachments.load_content(user, att) do
      {:ok, %{content: {:segments, stream}}} ->
        with {:ok, bytes} <- collect(stream), do: {:ok, bytes, :done}

      {:ok, %{content: bytes}} ->
        {:ok, bytes, :done}

      {:error, _} = error ->
        error
    end
  end

  defp collect(stream) do
    Enum.reduce_while(stream, {:ok, []}, fn
      {:ok, bytes}, {:ok, acc} -> {:cont, {:ok, [acc | bytes]}}
      {:error, _} = error, _acc -> {:halt, error}
    end)
  end

  # -- failures ---------------------------------------------------------------

  # Every failure gets a second look with a freshly loaded user: a key rotation
  # or a replaced blob between two reads looks like corruption once. The key is
  # asked for again here: the readers call its failure `:decrypt_failed`.
  defp retrying(c, user, read, attempt \\ 1) do
    case read.(user) do
      {:error, reason} ->
        reason = key_fault(user) || reason
        passing? = passing?(reason)

        cond do
          attempt < if(passing?, do: @attempts, else: 2) ->
            if passing?, do: Process.sleep(retry_ms() * attempt)
            retrying(c, user!(c), read, attempt + 1)

          match?({:key, _}, reason) ->
            raise InterruptedError, reason: reason

          # Not an outage: the read-back of a file uploaded moments ago.
          passing? and reason != :verify_pending and not c.last? ->
            raise InterruptedError, reason: reason

          true ->
            {:error, reason}
        end

      other ->
        other
    end
  end

  defp passing?(reason) when reason in [:read_busy, :verify_pending], do: true
  defp passing?({:storage, reason}), do: reason not in @missing
  defp passing?({:key, _label}), do: true
  # Loaded again by the time `key_fault/1` asked.
  defp passing?(reason), do: Crypto.transient_dek_error?(reason)

  defp retry_ms, do: Application.get_env(:engram, :account_export_retry_ms, 2_000)

  # A malformed row raises in the readers. The exception is dropped: its
  # message can carry decrypted bytes. The database going away is not the
  # row's fault and must not read as "unreadable".
  defp guarded(fun) do
    fun.()
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error, Crypto.DekUnavailableError] ->
      reraise e, __STACKTRACE__

    _ ->
      {:error, :unreadable}
  end

  defp warn(c, kind, id, path, reason) do
    :ets.insert(c.warnings, {:ets.info(c.warnings, :size), kind, path || "id #{id}", why(reason)})
    []
  end

  defp why(:incomplete), do: "could only be read in part, the copy in this export is incomplete"
  defp why(:verify_pending), do: "was uploaded moments before the export and was not ready yet"

  defp why({:storage, reason}) when reason in @missing,
    do: "its content is missing from our storage"

  defp why(_reason), do: "could not be read"

  defp warnings_entry(c) do
    if warning_count(c) == 0 do
      []
    else
      lines =
        c.warnings
        |> :ets.tab2list()
        |> Enum.map(fn {_n, kind, what, why} ->
          # A path stored long ago may not be valid UTF-8, on which `/u` raises.
          what = what |> String.replace_invalid("_") |> String.replace(~r/[[:cntrl:]]/u, " ")
          [kind, ": ", what, " (", why, ")\n"]
        end)

      head = "These items are missing from this export, or incomplete:\n\n"
      [zip_entry(@warnings_file, [[head | lines]], DateTime.utc_now(), Zstream.Coder.Deflate)]
    end
  end

  defp entry(c, path, stream, row) do
    name = EntryNames.place(c.names, path)
    zip_entry(name, stream, row.mtime_at || row.updated_at, coder(row))
  end

  # Deflating a photo or a video again is most of an export's CPU time.
  defp coder(%Attachment{mime_type: mime}) do
    if MimeWhitelist.compressed?(mime), do: Zstream.Coder.Stored, else: Zstream.Coder.Deflate
  end

  defp coder(%Note{}), do: Zstream.Coder.Deflate

  # Zip dates run from 1980 to 2107; a clock outside that must not break the file.
  defp zip_entry(name, stream, at, coder) do
    at = if at.year in 1980..2107, do: at, else: %{at | year: 1980}
    Zstream.entry(name, stream, mtime: at, coder: coder)
  end
end
