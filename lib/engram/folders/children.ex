defmodule Engram.Folders.Children do
  @moduledoc """
  The folders in one folder, with the notes directly in each: what
  `list_folder` shows. `counts/3` reads the folder's own children, `tree/3`
  its whole subtree; neither reads the rest of the vault's folders or notes. The whole-vault listing it replaces there
  (`Engram.Notes.list_folders_with_counts/2`) recounts every note after any
  write, which took seconds on a cold cache (prod 2026-12-27).

  Same rows as that listing: a folder shows when it was made on purpose, or
  when it or a folder under it holds a live note or attachment (a folder row
  outlives its last file).
  """

  import Ecto.Query

  alias Engram.{Attachments, Crypto, Notes, Repo}
  alias Engram.Folders.{Rows, WalkSql}

  require WalkSql

  @doc """
  `%{path => notes directly inside}` for the folders directly in `folder`
  ("" is the root). Needs `Rows.explicit_reads?/0`: before it, folders made on
  purpose are known only by their marker rows.

  Cost: one index probe per child and one index entry per note directly in a
  child, plus the drift (none in steady state).
  """
  @spec counts(map(), map(), String.t()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, term()}
  def counts(user, vault, folder), do: with_dek(user, &read(user, vault, normal(folder), &1))

  @doc """
  `%{path => notes directly inside}` for `folder` (not the root: that is the
  vault, `Engram.Notes.list_folders_with_counts/2`) and every folder below it.
  Empty when there is no such folder. Needs `Rows.explicit_reads?/0`, as
  `counts/3`.

  Cost: the folders of the subtree and one index entry per note in it, plus
  the drift.
  """
  @spec tree(map(), map(), String.t()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, term()}
  def tree(user, vault, folder), do: with_dek(user, &read_tree(user, vault, normal(folder), &1))

  defp normal(folder), do: folder |> String.split("/", trim: true) |> Enum.join("/")

  defp with_dek(user, fun) do
    case Crypto.get_dek(user) do
      {:ok, dek} -> {:ok, fun.(dek)}
      {:error, :no_dek} -> {:ok, %{}}
      {:error, _} = error -> error
    end
  end

  defp read_tree(user, vault, folder, dek) do
    {drift, stale, root, rows, held} =
      Repo.with_tenant_snapshot!(user.id, fn ->
        {drift, stale} = unplaced(user, vault, dek)
        root = List.first(Rows.ids_at(user, vault.id, [folder]))
        rows = subtree(user, vault, root)
        {drift, stale, root, rows, with_attachments(rows, user, vault)}
      end)

    {top, below} = Enum.split_with(rows, &(&1.id == root))

    # The subtree's own folder is the tree's root here.
    kids = Enum.map(below, &if(&1.parent_id == root, do: %{&1 | parent_id: nil}, else: &1))
    named = for %{id: id, path: path} <- Rows.decrypt_tree(dek, kids), do: {id, "/" <> path}
    path_of = Map.new(named ++ Enum.map(top, &{&1.id, ""}))

    # A row that is neither explicit nor holds anything shows only as the
    # ancestor of one that does.
    shown =
      for row <- rows,
          below = path_of[row.id],
          row.explicit or row.count > 0 or MapSet.member?(held, row.id),
          do: {folder <> below, row.count}

    placed = Enum.map(drift, fn {_id, at} -> {at, 1} end) ++ Enum.map(stale, &{&1, 0})
    inside = for {at, n} <- placed, at == folder or under?(at, folder), do: {at, n}

    Enum.reduce(shown ++ inside, %{}, fn {path, count}, acc ->
      acc |> Map.update(path, count, &(&1 + count)) |> climb(path, folder)
    end)
  end

  defp under?(path, folder), do: String.starts_with?(path, folder <> "/")

  # Adds the folders from `path` up to `folder`, stopping at one already there:
  # its own ancestors were added with it.
  defp climb(acc, folder, folder), do: acc

  defp climb(acc, path, folder) do
    parent = Rows.parent_path(path)
    if is_map_key(acc, parent), do: acc, else: acc |> Map.put(parent, 0) |> climb(parent, folder)
  end

  # Unplaced rows are read first: one healed between two reads is then in both,
  # never in neither (an MCP call runs this at READ COMMITTED).
  defp unplaced(user, vault, dek) do
    {drift, _unreadable} = Notes.drift_note_folders(user, vault, dek)
    {drift, Attachments.unplaced_folders(user, vault)}
  end

  defp read(user, vault, folder, dek) do
    {drift, stale, rows} =
      Repo.with_tenant_snapshot!(user.id, fn ->
        {drift, stale} = unplaced(user, vault, dek)
        {drift, stale, user |> children(vault, folder) |> shown(user, vault)}
      end)

    # Without their parent the rows are a tree one level deep.
    named = Rows.decrypt_tree(dek, Enum.map(rows, &%{&1 | parent_id: nil}))
    count_of = Map.new(rows, &{&1.id, &1.count})
    prefix = if folder == "", do: "", else: folder <> "/"

    counts = Map.new(named, &{prefix <> &1.name, count_of[&1.id]})
    counts = Enum.reduce(drift, counts, fn {_id, at}, acc -> place(acc, prefix, at, 1) end)
    Enum.reduce(stale, counts, &place(&2, prefix, &1, 0))
  end

  # The child of `prefix` that `path` is in, `count` more notes in it when
  # `path` is that child itself.
  defp place(counts, prefix, path, count) do
    with true <- String.starts_with?(path, prefix),
         [name | below] when name != "" <-
           path |> String.replace_prefix(prefix, "") |> String.split("/", parts: 2) do
      count = if below == [], do: count, else: 0
      Map.update(counts, prefix <> name, count, &(&1 + count))
    else
      _ -> counts
    end
  end

  defp children(user, vault, folder) do
    case parent(user, vault, folder) do
      nil -> []
      under -> counted(user, vault, under)
    end
  end

  # The most folders one subtree read takes: far past every plan's folder limit.
  @subtree 1_000_000

  defp subtree(_user, _vault, nil), do: []

  defp subtree(user, vault, root) do
    ids = Rows.descendant_ids(vault.id, root, @subtree, user_id: user.id)
    counted(user, vault, dynamic([f], f.id in ^ids))
  end

  # The live folder rows `which` names, with the notes directly in each.
  defp counted(user, vault, which) do
    # Both orders are their index's own (`notes_folder_ref_live_id`,
    # `folders_live_name_ids`). Unordered, the count took `notes_name_live`,
    # one heap fetch per note counted (prod plans 2026-12-27).
    inside =
      from(n in Notes.scoped_live(user, vault),
        where: n.kind == "note" and n.folder_ref_id == parent_as(:folder).id,
        order_by: [n.vault_id, n.folder_ref_id, n.id],
        select: %{id: n.id}
      )

    notes = from(n in subquery(inside), select: count())

    from(f in Rows.scoped(user.id, vault.id),
      as: :folder,
      where: is_nil(f.deleted_at),
      where: ^which,
      order_by: [f.vault_id, f.parent_id, f.name_hmac],
      select: %{
        id: f.id,
        parent_id: f.parent_id,
        dek_version: f.dek_version,
        ct: f.name_ciphertext,
        nonce: f.name_nonce,
        explicit: f.explicit,
        count: subquery(notes)
      }
    )
    # Unnamed: a generic plan costs an average tenant
    # (docs/context/notes-generic-plan-mis-pick.md).
    |> Repo.all(prepare: :unnamed)
  end

  defp without_notes(rows), do: for(%{count: 0, explicit: false, id: id} <- rows, do: id)

  # Which of `rows` that nothing else shows hold an attachment of their own.
  defp with_attachments(rows, user, vault) do
    case without_notes(rows) do
      [] ->
        MapSet.new()

      ids ->
        file =
          from(a in Attachments.scoped_live(user, vault),
            as: :a,
            where: a.folder_ref_id == parent_as(:folder).id,
            where: ^Rows.attachment_ref_current(),
            limit: 1,
            select: a.id
          )

        from(f in Rows.scoped(user.id, vault.id),
          as: :folder,
          where: f.id in ^ids,
          where: not is_nil(subquery(file)),
          select: f.id
        )
        |> Repo.all(prepare: :unnamed)
        |> MapSet.new()
    end
  end

  # A top-level folder has no parent, and neither has the root's own row.
  defp parent(_user, vault, ""),
    do: dynamic([f], is_nil(f.parent_id) and f.id != ^Rows.root_id(vault.id))

  defp parent(user, vault, folder) do
    case Rows.ids_at(user, vault.id, [folder]) do
      [id] -> dynamic([f], f.parent_id == ^id)
      [] -> nil
    end
  end

  # Only a child with no note of its own that nobody made on purpose needs a
  # look below it, which stops at the first thing found.
  defp shown(rows, user, vault) do
    case without_notes(rows) do
      [] ->
        rows

      ids ->
        vault_id = vault.id

        filled =
          from(f in Rows.scoped(user.id, vault_id),
            where: f.id in ^ids,
            where:
              fragment(
                WalkSql.filled(),
                f.id,
                type(^vault_id, Ecto.UUID),
                type(^vault_id, Ecto.UUID),
                type(^vault_id, Ecto.UUID)
              ),
            select: f.id
          )
          |> Repo.all(prepare: :unnamed)
          |> MapSet.new()

        Enum.filter(rows, &(&1.explicit or &1.count > 0 or MapSet.member?(filled, &1.id)))
    end
  end
end
