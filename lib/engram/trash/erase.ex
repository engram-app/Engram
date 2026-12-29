defmodule Engram.Trash.Erase do
  @moduledoc """
  "Delete forever" and "Empty trash" (#3347): erases what a user already
  deleted before its window ends. It owns no erase of its own:

    * a note goes through `Engram.Notes.HardDelete`, the strip the nightly
      purge does: content, versions, links, change log, search points and
      version blobs go, and the row stays as a tombstone for offline devices.
    * an attachment goes through `Engram.Workers.AttachmentBlobGC.erase_page/4`,
      the hourly reaper's own claim, delete and finalize.

  Both re-check the row under its lock: still deleted, and by the deletion the
  user was asked about, not a later one. So an item restored a moment before
  survives. Neither needs the user's key, so an item whose name cannot be read
  can go too. An item that could not be erased is still in the trash.

  Not behind the `trash_purge` flag: that switch is for the timed purge, and
  here the user asked.
  """
  import Ecto.Query

  alias Engram.{Attachments, Jobs, Notes, Repo}
  alias Engram.Logger.Metadata
  alias Engram.Notes.HardDelete
  alias Engram.Workers.{AttachmentBlobGC, EmptyTrash}

  require Logger

  # `HardDelete.strip_batch/3` holds one transaction over this many notes.
  @batch 100

  @doc """
  Erases one item of the vault's trash, now. `{:error, :not_found}` when it is
  not in the trash (never was, restored, or already gone), `{:error,
  :not_erased}` when the search index or the storage refused: it is still in
  the trash, and trying again is safe.
  """
  @spec item(map(), map(), :note | :attachment, Ecto.UUID.t()) ::
          :ok | {:error, :not_found | :not_erased}
  def item(user, vault, kind, id) do
    query = from(r in trashed(kind, user, vault), where: r.id == ^id)
    row = from(r in query, select: map(r, [:id, :user_id, :vault_id, :deleted_at]))

    case read(user, row) do
      [] -> {:error, :not_found}
      [found] -> if erase(kind, found), do: :ok, else: refused(kind, user, vault, id)
    end
  end

  # Only the deletion that was read: deleted again after a restore is another.
  defp erase(:note, note) do
    case HardDelete.strip_trashed(note, DateTime.add(note.deleted_at, 1, :microsecond)) do
      {:error, reason} ->
        :ok = log_left([{note, reason}])
        false

      result ->
        result == :stripped
    end
  end

  defp erase(:attachment, %{id: id, deleted_at: at} = file) do
    one = &where(&1, [a], a.id == ^id and a.deleted_at == ^at)
    {gone, _last} = AttachmentBlobGC.erase_page(file.user_id, file.vault_id, one)
    gone == 1
  end

  defp refused(kind, user, vault, id) do
    left? = any?(user, from(r in unerased(kind, user, vault), where: r.id == ^id))
    {:error, if(left?, do: :not_erased, else: :not_found)}
  end

  @doc """
  Queues the erase of everything now in the vault's trash
  (`Engram.Workers.EmptyTrash`) and returns the moment it covers: only
  items deleted before it go. Whole seconds, as an attachment's `deleted_at`:
  something deleted in this very second stays.
  """
  @spec request_empty(map(), map()) :: {:ok, DateTime.t()} | {:error, term()}
  def request_empty(user, vault) do
    before = DateTime.utc_now(:second)

    with {:ok, _job} <- Oban.insert(EmptyTrash.job(user, vault, before)), do: {:ok, before}
  end

  @doc "Whether a `request_empty/2` of this vault is still running or waiting to retry."
  @spec emptying?(map()) :: boolean()
  def emptying?(vault), do: Jobs.unfinished_for_vault(EmptyTrash, vault.id) != []

  @doc """
  Whether the vault's last `request_empty/2` gave up. What it left is not always
  in the list: a file it had claimed is hidden until the hourly reaper settles
  it, so an empty list alone does not mean the trash was emptied.
  """
  @spec empty_failed?(map()) :: boolean()
  def empty_failed?(vault),
    do: Jobs.last_state_for_vault(EmptyTrash, vault.id) in ["discarded", "cancelled"]

  @doc """
  Erases the vault's trash from before `before`, oldest first, in batches until
  `deadline` (monotonic ms). `:done`; `:more` when time ran out with progress
  made; `:left` when items could not be erased (each is still in the trash).
  """
  @spec empty(map(), map(), DateTime.t(), integer()) :: :done | :more | :left
  def empty(user, vault, before, deadline) do
    notes = empty_notes(user, vault, before, deadline, nil, 0)
    files = empty_attachments(user, vault, before, deadline, nil, 0)

    left? =
      Enum.any?([:note, :attachment], fn kind ->
        any?(user, from(r in unerased(kind, user, vault), where: r.deleted_at < ^before))
      end)

    cond do
      not left? -> :done
      # Without progress, "more" would go round for ever.
      past?(deadline) and notes + files > 0 -> :more
      true -> :left
    end
  end

  # Keyset, so a note that would not go is passed once, not read again.
  # Returns how many went.
  defp empty_notes(user, vault, before, deadline, last, erased) do
    query =
      from(n in trashed(:note, user, vault),
        where: n.deleted_at < ^before,
        order_by: [asc: n.deleted_at, asc: n.id],
        limit: @batch,
        select: map(n, [:id, :user_id, :vault_id, :deleted_at])
      )

    case read(user, after_note(query, last)) do
      [] ->
        erased

      notes ->
        done = HardDelete.strip_isolated(user.id, notes, before)
        :ok = log_left(done.failed ++ done.raised)
        erased = erased + done.stripped

        # The vector store is down: every further batch would wait it out.
        if done.outage? or past?(deadline),
          do: erased,
          else: empty_notes(user, vault, before, deadline, List.last(notes), erased)
    end
  end

  defp after_note(query, nil), do: query

  defp after_note(query, %{deleted_at: at, id: id}) do
    where(
      query,
      [n],
      fragment(
        "(?, ?) > (?, ?)",
        n.deleted_at,
        n.id,
        type(^at, :utc_datetime_usec),
        type(^id, Ecto.UUID)
      )
    )
  end

  # The reaper logs each file storage would not delete.
  defp empty_attachments(user, vault, before, deadline, last, erased) do
    old = &where(&1, [a], a.deleted_at < ^before)
    {gone, last} = AttachmentBlobGC.erase_page(user.id, vault.id, old, last)
    erased = erased + gone

    # A whole page refused: storage is down, and the next would be too.
    if last == nil or gone == 0 or past?(deadline),
      do: erased,
      else: empty_attachments(user, vault, before, deadline, last, erased)
  end

  defp log_left([]), do: :ok

  defp log_left([{_note, reason} | _] = left) do
    Logger.warning(
      "trash erase: notes left in the trash",
      Metadata.with_category(:warning, :oban,
        total_count: length(left),
        reason: Metadata.safe_reason(reason)
      )
    )
  end

  # What the Trash page lists (`Engram.Trash.Items`), expired or not.
  defp trashed(:note, user, vault), do: HardDelete.only_trashed(Notes.scoped(user, vault))

  defp trashed(:attachment, user, vault),
    do: Attachments.only_trashed(Attachments.scoped(user, vault))

  # `trashed/3`, and the files a reaper has claimed but not erased. The list
  # leaves those out, but calling one erased would be a lie: its claim can end
  # with the file back in the trash.
  defp unerased(:note, user, vault), do: trashed(:note, user, vault)

  defp unerased(:attachment, user, vault) do
    from(a in Attachments.scoped(user, vault),
      where: not is_nil(a.deleted_at) and not is_nil(a.storage_key)
    )
  end

  defp any?(user, query), do: Repo.with_tenant!(user.id, fn -> Repo.exists?(query) end)

  # Unnamed for the reason `Engram.Trash.Items.list/3` gives.
  defp read(user, query),
    do: Repo.with_tenant!(user.id, fn -> Repo.all(query, prepare: :unnamed) end)

  defp past?(deadline), do: System.monotonic_time(:millisecond) >= deadline
end
