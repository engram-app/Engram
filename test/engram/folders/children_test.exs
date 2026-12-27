defmodule Engram.Folders.ChildrenTest do
  # `list_folder` reads the asked folder's children, never the vault: its work
  # must not grow with folders and notes elsewhere, and its rows must be the
  # ones the whole-vault listing (`list_folders`) has for that level.
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Fixtures, Folders, Notes, QueryPlan, QueryRecorder, Repo}
  alias Engram.Folders.Children
  alias Engram.MCP.Handlers

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp note!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")

    note
  end

  defp file!(user, vault, path) do
    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes of " <> path)
      })

    att
  end

  defp exec!(sql, id), do: Repo.query!(sql, [Ecto.UUID.dump!(id)])

  # The level under `folder` cut out of the whole-vault listing.
  defp from_whole_vault(user, vault, folder) do
    {:ok, _, %{"folders" => rows}} = Handlers.handle("list_folders", user, vault, %{})
    prefix = if folder == "", do: "", else: folder <> "/"

    for %{"folder" => path, "count" => count} <- rows,
        path != "" and String.starts_with?(path, prefix),
        not (path |> String.replace_prefix(prefix, "") |> String.contains?("/")),
        into: %{},
        do: {path, count}
  end

  # `folder` and everything under it, cut out of the same listing.
  defp tree_from_whole_vault(user, vault, folder) do
    {:ok, _, %{"folders" => rows}} = Handlers.handle("list_folders", user, vault, %{})

    for %{"folder" => path, "count" => count} <- rows,
        path == folder or String.starts_with?(path, folder <> "/"),
        into: %{},
        do: {path, count}
  end

  defp assert_same_levels(user, vault, folders) do
    for folder <- folders do
      assert {:ok, counts} = Children.counts(user, vault, folder)
      assert {folder, counts} == {folder, from_whole_vault(user, vault, folder)}

      if folder != "" do
        assert {:ok, tree} = Children.tree(user, vault, folder)
        assert {folder, tree} == {folder, tree_from_whole_vault(user, vault, folder)}
      end
    end
  end

  test "every level equals the whole-vault listing's", %{user: u, vault: v} do
    # A live note with no folder row only exists with a stored path.
    Fixtures.keyed_writes!()

    for p <- ["root.md", "A/a.md", "A/b.md", "A/B/C/c.md", "AB/x.md", "Só/Ünï/n.md"],
        do: note!(u, v, p)

    file!(u, v, "Files/Deep/er/a.png")
    file!(u, v, "loose.png")
    {:ok, _} = Folders.create_markers(u, v, ["Made", "Made/Inner/Most"])

    # Rows that outlive their last file: shown nowhere.
    gone = note!(u, v, "Gone/Below/n.md")
    :ok = Notes.delete_note(u, v, gone.path)

    # Not placed by reference yet, so placed by decrypted path.
    Engram.LegacyNullRefs.allow!()
    exec!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", note!(u, v, "A/Drift/d.md").id)
    exec!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", note!(u, v, "A/B/d.md").id)

    exec!(
      "UPDATE attachments SET folder_ref_id = NULL, folder_ref_stamp = NULL WHERE id = $1",
      file!(u, v, "Stale/Sub/s.png").id
    )

    levels = ["", "A", "A/B", "A/B/C", "Files", "Files/Deep", "Made", "Made/Inner", "Stale"]
    assert_same_levels(u, v, levels ++ ["Só", "Gone", "Nowhere"])

    assert {:ok, %{"A" => 2, "Files" => 0, "Made" => 0, "Stale" => 0} = root} =
             Children.counts(u, v, "")

    refute is_map_key(root, "Gone")
    assert {:ok, %{"A/B" => 1, "A/Drift" => 1}} = Children.counts(u, v, "A")
  end

  test "another vault's or user's folders are never listed", %{user: u, vault: v} do
    sibling = insert(:vault, user: u)
    {:ok, stranger} = Fixtures.user_with_dek_fixture()
    theirs = insert(:vault, user: stranger)
    note!(u, v, "Mine/a.md")
    note!(u, sibling, "Sibling/a.md")
    note!(stranger, theirs, "Theirs/a.md")

    assert Children.counts(u, v, "") == {:ok, %{"Mine" => 1}}
    assert Children.counts(u, sibling, "") == {:ok, %{"Sibling" => 1}}
    assert Children.counts(u, theirs, "") == {:ok, %{}}
    assert Children.tree(u, v, "Sibling") == {:ok, %{}}
    assert Children.tree(u, theirs, "Theirs") == {:ok, %{}}
  end

  for {kind, args} <- [direct: %{}, recursive: %{"recursive" => true}] do
    test "a #{kind} list_folder does the same reads whatever else the vault holds", ctx do
      %{user: u, vault: v} = ctx
      args = unquote(Macro.escape(args))
      note!(u, v, "Small/Sub/a.md")
      before = rows_returned(u, v, args)

      {:ok, _} = Folders.create_markers(u, v, for(i <- 1..40, do: "Other/f#{i}"))
      for i <- 1..5, do: note!(u, v, "Other/f#{i}/n.md")

      assert rows_returned(u, v, args) == before
    end
  end

  for {kind, args} <- [direct: %{}, recursive: %{"recursive" => true}] do
    test "a later page of a long #{kind} listing does not read the folder again", ctx do
      %{user: u, vault: v} = ctx
      args = Map.put(unquote(Macro.escape(args)), "folder", "Long")
      # Long names: 300 rows are over one reply's 40,000 bytes.
      name = fn i -> "Long/#{String.duplicate("n", 120)}#{i}" end
      {:ok, _} = Folders.create_markers(u, v, for(i <- 1..300, do: name.(i)))

      {{:ok, _, first}, _} = recorded(fn -> Handlers.handle("list_folder", u, v, args) end)
      assert is_binary(first["next_cursor"])
      next = Map.put(args, "cursor", first["next_cursor"])
      {{:ok, _, second}, read} = recorded(fn -> Handlers.handle("list_folder", u, v, next) end)

      assert second["folders"] != []
      assert read |> Enum.filter(&is_integer/1) |> Enum.sum() < 50, inspect(read)

      # A write between pages is seen: the kept listing is for its seq only.
      {:ok, _} = Folders.create_markers(u, v, for(i <- 301..320, do: name.(i)))
      paths = MapSet.new(first["folders"] ++ rest(u, v, args, first), & &1["folder"])
      assert MapSet.size(paths) > 300
    end
  end

  defp rest(_user, _vault, _args, %{"next_cursor" => nil}), do: []

  defp rest(user, vault, args, %{"next_cursor" => cursor}) do
    {:ok, _, page} = Handlers.handle("list_folder", user, vault, Map.put(args, "cursor", cursor))
    page["folders"] ++ rest(user, vault, args, page)
  end

  test "slashes around a folder's name change nothing", %{user: u, vault: v} do
    note!(u, v, "A/B/c.md")

    for folder <- ["A", "A/", "/A"], recursive? <- [false, true] do
      args = %{"folder" => folder, "recursive" => recursive?}
      {:ok, _, %{"folders" => folders}} = Handlers.handle("list_folder", u, v, args)

      assert {folder, recursive?, folders} ==
               {folder, recursive?, [%{"folder" => "A/B", "count" => 1}]}
    end
  end

  test "a user loaded before their first upload sees its folder" do
    before = insert(:user)
    vault = insert(:vault, user: before)
    assert before.encrypted_dek == nil
    {:ok, user} = Engram.Crypto.ensure_user_dek(before)
    file!(user, vault, "Pics/a.png")

    assert Children.counts(before, vault, "") == {:ok, %{"Pics" => 0}}
    assert Children.tree(before, vault, "Pics") == {:ok, %{"Pics" => 0}}
  end

  # The row count of each statement one `list_folder` of `Small` runs.
  defp rows_returned(user, vault, args) do
    {{:ok, _, %{"folders" => folders}}, rows} =
      recorded(fn ->
        Handlers.handle("list_folder", user, vault, Map.put(args, "folder", "Small"))
      end)

    assert folders == [%{"folder" => "Small/Sub", "count" => 1}]
    rows
  end

  # `fun`'s result and the row count of each statement it ran. A handler runs
  # in the process that queried, so only this test's are taken.
  defp recorded(fun) do
    me = self()
    id = "children-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(id, [:engram, :repo, :query], &__MODULE__.forward/4, me)

    result =
      try do
        fun.()
      after
        :telemetry.detach(id)
      end

    {result, drain([])}
  end

  def forward(_event, _measurements, meta, pid) do
    with ^pid <- self(), {:ok, %{num_rows: n}} <- meta[:result], do: send(pid, {:rows, n})
  end

  defp drain(acc) do
    receive do
      {:rows, n} -> drain([n | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "both reads run on the parent and reference indexes", %{user: u, vault: v} do
    for i <- 1..30, do: note!(u, v, "P/c#{i}/deep/n#{i}.md")
    for i <- 1..60, do: note!(u, v, "Elsewhere/e#{i}/n.md")
    QueryPlan.vacuumed!(["notes", "folders", "attachments"])

    {{:ok, counts}, level} = QueryRecorder.record(fn -> Children.counts(u, v, "P") end)
    assert map_size(counts) == 30
    {{:ok, tree}, below} = QueryRecorder.record(fn -> Children.tree(u, v, "P") end)
    assert map_size(tree) == 61
    queries = level ++ below

    # Each read's folders with their counts, and the look below the uncounted
    # children.
    reads =
      for %{sql: sql} = q <- queries,
          sql =~ ~s(FROM "folders"),
          sql =~ "count(" or sql =~ "down(",
          do: q

    assert length(reads) == 3

    for %{sql: sql, params: params} <- reads do
      %{custom: plan} = QueryPlan.rls_plans(u.id, sql, params, bitmapscan: false)
      assert plan =~ ~r/Index Only Scan using notes_folder_ref_live_id on notes/, plan
      refute plan =~ "Seq Scan", plan
      refute plan =~ "Hash Join", plan
      refute plan =~ "hashed SubPlan", plan
      refute plan =~ "notes_recent_index", plan
      refute plan =~ "folders_user", plan
    end
  end
end
