defmodule Engram.Folders.IntoParentTest do
  # Moving a folder up onto a folder that has a row but no notes, when the
  # moved folder holds a subfolder that lands at the moved folder's own old
  # path (a/b to a, with a/b/b). The row being merged away must not hold that
  # place, or the notes end up on a row that is retired with them on it (#3442).
  #
  # When a note lands on the path another moving note is leaving, the move is
  # refused: the feed would delete the landed note's file on an offline device.
  use Engram.DataCase, async: true
  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Attachments, Folders, Notes, Repo}
  alias Engram.FolderRows
  alias Engram.Folders.Rows
  alias Engram.Workers.{ExtractNoteLinks, RewriteNoteLinks}

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "IntoParent", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp note!(u, v, path) do
    {:ok, note} =
      Notes.upsert_note(u, v, %{"path" => path, "content" => "from " <> path}, actor: "api")

    note.id
  end

  defp file!(u, v, path) do
    {:ok, att} =
      Attachments.upsert_attachment(u, v, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes of " <> path)
      })

    att.id
  end

  defp folder_id(u, path), do: FolderRows.tree(u)[path][:id]

  # Every note in `moves` (`%{old => new}`) reads back at its new path with its
  # own id and text, sits on the live row of its folder, and nothing else is live.
  defp assert_notes(u, v, ids, moves) do
    tree = FolderRows.tree(u)

    for {old, new} <- moves do
      assert {:ok, note} = Notes.get_note(u, v, new)
      assert note.id == ids[old]
      assert note.content == "from " <> old
      assert FolderRows.ref("notes", note.id) == tree[Path.dirname(new)].id
    end

    for old <- Map.keys(moves) -- Map.values(moves) do
      assert {:error, :not_found} = Notes.get_note(u, v, old)
    end

    assert_no_dead_refs(v)
  end

  defp assert_no_dead_refs(v) do
    for table <- ["notes", "attachments"] do
      kind = if table == "notes", do: "AND t.kind = 'note'", else: ""

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM #{table} t LEFT JOIN folders f ON f.id = t.folder_ref_id " <>
                   "WHERE t.vault_id = $1 AND t.deleted_at IS NULL #{kind} " <>
                   "AND (f.id IS NULL OR f.deleted_at IS NOT NULL)",
                 [Ecto.UUID.dump!(v.id)]
               )
    end
  end

  # Live folder rows have search terms of their own name, dead ones have none.
  defp assert_name_terms(v) do
    %{rows: rows} =
      Repo.query!(
        "SELECT f.deleted_at IS NULL, EXISTS (SELECT 1 FROM name_terms n WHERE n.ref_id = f.id), " <>
          "f.name_terms_stamp = '\\x01'::bytea || f.name_hmac " <>
          "FROM folders f WHERE f.vault_id = $1 AND f.id <> f.vault_id",
        [Ecto.UUID.dump!(v.id)]
      )

    for [live?, terms?, stamped?] <- rows do
      assert terms? == live?
      if live?, do: assert(stamped?)
    end
  end

  # Every row of the vault as stored (paths, folders, seqs, links), and what the
  # change feed holds.
  defp stored(u, v) do
    rows =
      for table <- ["folders", "notes", "attachments", "note_links"], into: %{} do
        %{rows: rows} =
          Repo.query!(
            "SELECT t::text FROM #{table} t WHERE t.vault_id = $1 ORDER BY t::text",
            [Ecto.UUID.dump!(v.id)]
          )

        {table, rows}
      end

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(u, v, 0)
    Map.put(rows, :feed, Enum.map(changes, &{&1.seq, &1.id, &1.path, &1.deleted}))
  end

  # `move` is refused and nothing changed: folders, notes, attachments, feed,
  # links, and no link rewrite waits.
  defp assert_refused(u, v, move) do
    file!(u, v, "a/b/pic.png")
    before = stored(u, v)

    assert {:error, :conflict} = move.()

    assert stored(u, v) == before
    refute_enqueued(worker: RewriteNoteLinks)
  end

  # What a device that was offline has on disk once it applied the feed after
  # `seq` in order, deletes by path as the plugin does.
  defp disk_after(u, v, seq) do
    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(u, v, seq)

    changes
    |> Enum.reduce(MapSet.new(), fn c, disk ->
      if c.deleted, do: MapSet.delete(disk, c.path), else: MapSet.put(disk, c.path)
    end)
    |> Enum.sort()
  end

  defp top_seq(u, v) do
    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(u, v, 0)
    changes |> Enum.map(& &1.seq) |> Enum.max()
  end

  describe "a note that would land where another moving note leaves" do
    for {name, from, to, paths} <- [
          {"the parent's note first", "a/b", "a", ["a/b/x.md", "a/b/b/x.md"]},
          {"the subfolder's note first", "a/b", "a", ["a/b/b/x.md", "a/b/x.md"]},
          {"at every level of a deeper chain", "a/b", "a",
           ["a/b/x.md", "a/b/b/x.md", "a/b/b/b/x.md"]},
          {"only below the top", "a/b", "a", ["a/b/c/x.md", "a/b/b/c/x.md"]},
          # One file on macOS and Windows.
          {"names that differ only by case", "a/b", "a", ["a/b/X.md", "a/b/b/x.md"]},
          {"two levels up", "a/b/c", "a", ["a/b/c/x.md", "a/b/c/b/c/x.md"]}
        ] do
      test "Folders.rename refuses the whole move: #{name}", %{user: u, vault: v} do
        for path <- unquote(paths), do: note!(u, v, path)
        note!(u, v, "a/b/other.md")

        assert_refused(u, v, fn -> Folders.rename(u, v, unquote(from), unquote(to)) end)
      end
    end

    test "Notes.rename_folder/4, called directly, refuses it too", %{user: u, vault: v} do
      for path <- ["a/b/x.md", "a/b/b/x.md"], do: note!(u, v, path)

      assert_refused(u, v, fn -> Notes.rename_folder(u, v, "a/b", "a") end)
    end

    test "links keep naming the notes they named", %{user: u, vault: v} do
      note!(u, v, "a/b/x.md")
      note!(u, v, "a/b/b/x.md")
      text = "[[a/b/x]] | [[a/b/b/x]]"

      {:ok, linking} =
        Notes.upsert_note(u, v, %{"path" => "links.md", "content" => text}, actor: "api")

      :ok = perform_job(ExtractNoteLinks, %{note_id: linking.id})

      assert_refused(u, v, fn -> Folders.rename(u, v, "a/b", "a") end)

      Oban.drain_queue(queue: :link_rewrite, with_scheduled: true, with_recursion: true)
      assert {:ok, %{content: ^text}} = Notes.get_note(u, v, "links.md")
    end

    test "Folders.batch_move refuses a folder moved onto its own parent", ctx do
      %{user: u, vault: v} = ctx
      {:ok, _} = Folders.create_markers(u, v, ["a/a"])
      for path <- ["a/a/x.md", "a/a/a/x.md"], do: note!(u, v, path)

      assert_refused(u, v, fn -> Folders.batch_move(u, v, [folder_id(u, "a/a")], "root") end)
    end

    # p/b/x.md goes to b/x.md, and q/p/b/x.md to p/b/x.md.
    test "Folders.batch_move refuses it between two folders of one batch", ctx do
      %{user: u, vault: v} = ctx
      {:ok, _} = Folders.create_markers(u, v, ["p/b", "q/p"])
      for path <- ["p/b/x.md", "q/p/b/x.md"], do: note!(u, v, path)
      picked = Enum.map(["p/b", "q/p"], &folder_id(u, &1))

      assert_refused(u, v, fn -> Folders.batch_move(u, v, picked, "root") end)
    end

    # q/a goes to a, then a/a (it moved along) to a: q/a/a/a/x.md ends on
    # a/a/x.md, which no row held before the batch and q/a/a/x.md just left.
    test "Folders.batch_move refuses it on a path only the batch itself used", ctx do
      %{user: u, vault: v} = ctx
      {:ok, _} = Folders.create_markers(u, v, ["q/a", "q/a/a"])
      for path <- ["q/a/a/x.md", "q/a/a/a/x.md"], do: note!(u, v, path)
      picked = Enum.map(["q/a", "q/a/a"], &folder_id(u, &1))

      assert_refused(u, v, fn -> Folders.batch_move(u, v, picked, "root") end)
    end
  end

  describe "still allowed" do
    test "changing only the case of a folder whose notes differ only by case", ctx do
      %{user: u, vault: v} = ctx
      for path <- ["Foo/a.md", "Foo/A.md"], do: note!(u, v, path)

      assert {:ok, _} = Folders.rename(u, v, "Foo", "foo")
      for path <- ["foo/a.md", "foo/A.md"], do: assert({:ok, _} = Notes.get_note(u, v, path))
    end

    test "an offline device ends with every file after a/b to a", %{user: u, vault: v} do
      for path <- ["a/b/x.md", "a/b/b/y.md"], do: note!(u, v, path)
      seq = top_seq(u, v)

      assert {:ok, _} = Folders.rename(u, v, "a/b", "a")
      assert disk_after(u, v, seq) == ["a/b/y.md", "a/x.md"]
    end

    test "a rename that changes only the letter case", %{user: u, vault: v} do
      moves = %{"Foo/x.md" => "foo/x.md", "Foo/Foo/x.md" => "foo/Foo/x.md"}
      ids = Map.new(moves, fn {old, _} -> {old, note!(u, v, old)} end)

      assert {:ok, %{notes: 2}} = Folders.rename(u, v, "Foo", "foo")
      assert_notes(u, v, ids, moves)
    end

    test "a rename to its own path, and a batch move to where the folder is", ctx do
      %{user: u, vault: v} = ctx
      {:ok, _} = Folders.create_markers(u, v, ["a/b"])
      moves = %{"a/b/x.md" => "a/b/x.md", "a/b/b/x.md" => "a/b/b/x.md"}
      ids = Map.new(moves, fn {old, _} -> {old, note!(u, v, old)} end)

      assert {:ok, %{notes: _}} = Folders.rename(u, v, "a/b", "a/b")
      assert {:ok, _} = Folders.batch_move(u, v, [folder_id(u, "a/b")], {:path, "a"})
      assert_notes(u, v, ids, moves)
    end

    test "a plain rename with same-named notes at two depths", %{user: u, vault: v} do
      moves = %{"a/b/x.md" => "a/z/x.md", "a/b/b/x.md" => "a/z/b/x.md"}
      ids = Map.new(moves, fn {old, _} -> {old, note!(u, v, old)} end)

      assert {:ok, %{notes: 2}} = Folders.rename(u, v, "a/b", "a/z")
      assert_notes(u, v, ids, moves)
    end
  end

  describe "Folders.rename/5 of a/b to a" do
    for {name, moves} <- [
          {"only the same-named subfolder holds a note", %{"a/b/b/x.md" => "a/b/x.md"}},
          {"both hold a note", %{"a/b/x.md" => "a/x.md", "a/b/b/y.md" => "a/b/y.md"}},
          {"a deeper chain", %{"a/b/b/b/x.md" => "a/b/b/x.md"}},
          {"a note at every level of a deeper chain",
           %{
             "a/b/x.md" => "a/x.md",
             "a/b/b/y.md" => "a/b/y.md",
             "a/b/b/b/z.md" => "a/b/b/z.md"
           }},
          {"siblings beside the same-named subfolder",
           %{
             "a/b/b/x.md" => "a/b/x.md",
             "a/b/b/c/y.md" => "a/b/c/y.md",
             "a/b/c/z.md" => "a/c/z.md"
           }}
        ] do
      test name, %{user: u, vault: v} do
        moves = unquote(Macro.escape(moves))
        ids = Map.new(moves, fn {old, _} -> {old, note!(u, v, old)} end)

        assert {:ok, %{notes: n}} = Folders.rename(u, v, "a/b", "a")
        assert n == map_size(moves)
        assert_notes(u, v, ids, moves)
        assert_name_terms(v)
      end
    end

    test "the subfolder keeps its row, and the row it replaces is retired", ctx do
      %{user: u, vault: v} = ctx
      note!(u, v, "a/b/b/x.md")
      [a, ab, abb] = Enum.map(["a", "a/b", "a/b/b"], &folder_id(u, &1))

      assert {:ok, _} = Folders.rename(u, v, "a/b", "a")

      tree = FolderRows.tree(u)
      assert Map.keys(tree) |> Enum.reject(&(&1 == "")) |> Enum.sort() == ["a", "a/b"]
      assert %{"a" => %{id: ^a}, "a/b" => %{id: ^abb}} = tree
      assert FolderRows.row(ab).deleted_at

      # The retired row has its own name hash again.
      {:ok, fk} = Engram.Crypto.dek_filter_key(u)
      own = Rows.name_hmac(fk, "b")

      assert %{rows: [[^own]]} =
               Repo.query!("SELECT name_hmac FROM folders WHERE id = $1", [Ecto.UUID.dump!(ab)])
    end

    test "attachments move with their folders", %{user: u, vault: v} do
      note!(u, v, "a/b/b/x.md")
      top = file!(u, v, "a/b/top.png")
      deep = file!(u, v, "a/b/b/deep.png")

      assert {:ok, %{notes: 1, attachments: 2}} = Folders.rename(u, v, "a/b", "a")

      for {id, old, new} <- [
            {top, "a/b/top.png", "a/top.png"},
            {deep, "a/b/b/deep.png", "a/b/deep.png"}
          ] do
        assert {:ok, att} = Attachments.get_attachment(u, v, new)
        assert att.id == id
        assert Attachments.collect(att.content) == {:ok, "bytes of " <> old}
        assert FolderRows.ref("attachments", id) == folder_id(u, Path.dirname(new))
      end

      assert_no_dead_refs(v)
    end

    test "each explicit flag follows its folder", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["a/b"])
      note!(u, v, "a/b/b/x.md")

      assert {:ok, _} = Folders.rename(u, v, "a/b", "a")
      assert %{"a" => %{explicit: true}, "a/b" => %{explicit: false}} = FolderRows.tree(u)
    end

    test "an empty explicit subfolder lands at the old path", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["a/b", "a/b/b"])
      sub = folder_id(u, "a/b/b")

      assert {:ok, _} = Folders.rename(u, v, "a/b", "a")

      assert %{"a" => %{explicit: true}, "a/b" => %{id: ^sub, explicit: true}} =
               FolderRows.tree(u)
    end
  end

  # The place is the moved folder's own, two levels up: a/b/c to a, a/b/c/b/c.
  test "a move up two levels", %{user: u, vault: v} do
    moves = %{"a/b/c/b/c/x.md" => "a/b/c/x.md", "a/b/c/y.md" => "a/y.md"}
    ids = Map.new(moves, fn {old, _} -> {old, note!(u, v, old)} end)

    assert {:ok, %{notes: 2}} = Folders.rename(u, v, "a/b/c", "a")
    assert_notes(u, v, ids, moves)
  end

  describe "Folders.batch_move/4" do
    test "a folder moved to the root, onto its own parent", %{user: u, vault: v} do
      {:ok, _} = Folders.create_markers(u, v, ["a/a"])
      moves = %{"a/a/x.md" => "a/x.md", "a/a/a/y.md" => "a/a/y.md"}
      ids = Map.new(moves, fn {old, _} -> {old, note!(u, v, old)} end)
      file!(u, v, "a/a/a/deep.png")

      # `notes:` counts the folders moved here.
      assert {:ok, %{notes: 1, attachments: 1}} =
               Folders.batch_move(u, v, [folder_id(u, "a/a")], "root")

      assert_notes(u, v, ids, moves)

      assert {:ok, att} = Attachments.get_attachment(u, v, "a/a/deep.png")
      assert Attachments.collect(att.content) == {:ok, "bytes of a/a/a/deep.png"}

      assert %{"a" => %{explicit: true}} = FolderRows.tree(u)
    end

    # The first move merges p/b away; the second lands q/p/b at p/b, while the
    # first one's row still waits to be retired.
    test "a later move lands where an earlier one merged a folder away", ctx do
      %{user: u, vault: v} = ctx
      {:ok, _} = Folders.create_markers(u, v, ["p/b", "q/p"])

      moves = %{
        "p/b/x.md" => "b/x.md",
        "q/p/b/z.md" => "p/b/z.md",
        "b/c/y.md" => "b/c/y.md"
      }

      ids = Map.new(moves, fn {old, _} -> {old, note!(u, v, old)} end)
      picked = Enum.map(["p/b", "q/p"], &folder_id(u, &1))

      assert {:ok, %{notes: 2}} = Folders.batch_move(u, v, picked, "root")
      assert_notes(u, v, ids, moves)
    end
  end

  test "a path created after the merge, before the retire, gets its own row", ctx do
    %{user: u, vault: v} = ctx
    note!(u, v, "a/b/k/x.md")
    ab = folder_id(u, "a/b")

    assert {:ok, {found, made}} =
             Rows.with_deferred_retires(fn ->
               Repo.with_tenant!(u.id, fn ->
                 :ok = Rows.rename(u, v.id, "a/b", "a")
                 found = Rows.ids_by_path(u, v.id, ["a/b"])["a/b"]
                 {:ok, %{"a/b" => made}} = Rows.ensure_all(u, v.id, ["a/b"])
                 {:ok, {found, made}}
               end)
             end)

    assert found == nil
    refute made == ab
    assert folder_id(u, "a/b") == made
  end
end
