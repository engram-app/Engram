defmodule Engram.VaultTreeTest do
  # The paged tree reads (`Engram.VaultTree`): a client that walks the pages
  # and then applies the changes holds the vault as it is, whatever was
  # written meanwhile; and no read grows with the vault.
  use Engram.DataCase, async: true

  alias Engram.{Attachments, Crypto, Folders, Notes, Repo, VaultTree}

  setup do
    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    %{user: user, vault: insert(:vault, user: user)}
  end

  # ---- a client ------------------------------------------------------------

  defp decode({:ok, body}), do: body |> IO.iodata_to_binary() |> Jason.decode!()

  # The sandbox runs the test in one transaction, so the note of the seq it
  # took is cleared here, as each commit does.
  defp commit(user),
    do:
      Repo.with_tenant!(user.id, fn ->
        Repo.query!("SELECT set_config('engram.vault_seq', '', true)")
      end)

  defp apply_reply(store, reply) do
    for kind <- ~w(folders notes attachments), row <- reply[kind], reduce: store do
      acc ->
        key = {kind, row["id"]}
        if row["deleted"], do: Map.delete(acc, key), else: Map.put(acc, key, row)
    end
  end

  defp walk(user, vault, limit, between \\ fn -> :ok end) do
    Stream.unfold({nil, %{}, nil}, fn
      :done ->
        nil

      {cursor, store, head} ->
        commit(user)
        reply = decode(VaultTree.page(user, vault, cursor, limit: limit))
        rows = Enum.sum(for k <- ~w(folders notes attachments), do: length(reply[k]))
        assert rows <= limit
        store = apply_reply(store, reply)
        head = head || reply["head"]
        between.()

        {{store, head}, if(next = reply["next"], do: {next, store, head}, else: :done)}
    end)
    |> Enum.at(-1)
  end

  defp catch_up(user, vault, store, since, limit, cursor \\ nil) do
    commit(user)
    reply = decode(VaultTree.changes(user, vault, since, cursor, limit: limit))
    refute reply["reset"]
    store = apply_reply(store, reply)

    if next = reply["next"],
      do: catch_up(user, vault, store, since, limit, next),
      else: {store, reply["head"]}
  end

  # `%{kind => paths}` the client shows.
  defp paths(store) do
    folders = for {{"folders", id}, row} <- store, into: %{}, do: {id, row}

    path = fn path, id ->
      case folders[id] do
        nil -> nil
        %{"parent_id" => nil, "name" => name} -> name
        %{"parent_id" => up, "name" => name} -> (p = path.(path, up)) && p <> "/" <> name
      end
    end

    place = fn
      %{"path" => path} -> path
      %{"parent_id" => nil, "name" => name} -> name
      %{"parent_id" => id, "name" => name} -> (p = path.(path, id)) && p <> "/" <> name
    end

    shown = fn kind -> for {{^kind, _}, row} <- store, do: place.(row) end
    files = Enum.flat_map(~w(notes attachments), shown)

    # An implied folder shows while something is in it.
    made = for {{"folders", _}, row} <- store, !row["implied"], do: place.(row)

    held =
      Enum.flat_map(files, &(&1 |> prefixes() |> Enum.drop(-1))) ++
        Enum.flat_map(made, &prefixes/1)

    folders = shown.("folders")
    assert Enum.uniq(held) -- folders == [], "a folder has no row"

    %{
      "folders" => held |> Enum.uniq() |> Enum.sort(),
      "notes" => Enum.sort(shown.("notes")),
      "attachments" => Enum.sort(shown.("attachments"))
    }
  end

  # What the whole-vault endpoint shows.
  defp truth(user, vault) do
    tree =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.assign(:current_user, user)
      |> Plug.Conn.assign(:current_vault, vault)
      |> EngramWeb.VaultTreeController.show(%{})
      |> Phoenix.ConnTest.json_response(200)

    %{
      # It lists full paths, and leaves out a folder that holds no note: its
      # client finds those in the file paths.
      "folders" =>
        (Enum.flat_map(tree["folders"], &prefixes(&1["name"])) ++
           Enum.flat_map(tree["attachments"], &(&1["path"] |> prefixes() |> Enum.drop(-1))))
        |> Enum.uniq()
        |> Enum.sort(),
      "notes" => tree["notes"] |> Enum.map(& &1["path"]) |> Enum.sort(),
      "attachments" => tree["attachments"] |> Enum.map(& &1["path"]) |> Enum.sort()
    }
  end

  defp prefixes(path),
    do: path |> String.split("/", trim: true) |> Enum.scan(&"#{&2}/#{&1}")

  defp note(user, vault, path) do
    {:ok, note} = put_note(user, vault, path)
    note
  end

  # Refused at a path deleted a moment ago.
  defp put_note(user, vault, path),
    do:
      Notes.upsert_note(user, vault, %{"path" => path, "content" => path, "mtime" => 1.0},
        actor: "api"
      )

  defp attachment(user, vault, path) do
    {:ok, a} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64(path),
        "mime_type" => "image/png",
        "mtime" => 2.5
      })

    a
  end

  # ---- tests ---------------------------------------------------------------

  test "a small vault fits in one reply, with what the tree shows", %{user: u, vault: v} do
    n = note(u, v, "A/B/n ü.md")
    note(u, v, "top.md")
    a = attachment(u, v, "A/pic.png")
    commit(u)

    reply = decode(VaultTree.page(u, v, nil))
    assert reply["next"] == nil and reply["version"] == 1

    assert paths(apply_reply(%{}, reply)) == %{
             "folders" => ["A", "A/B"],
             "notes" => ["A/B/n ü.md", "top.md"],
             "attachments" => ["A/pic.png"]
           }

    row = Enum.find(reply["notes"], &(&1["id"] == n.id))
    assert {:ok, _, 0} = DateTime.from_iso8601(row["created_at"])
    assert {:ok, _, 0} = DateTime.from_iso8601(row["updated_at"])

    assert [%{"mime_type" => "image/png", "mtime" => 2.5, "size_bytes" => size} = row] =
             reply["attachments"]

    assert row["id"] == a.id and size == byte_size("A/pic.png")
  end

  test "a user with no key yet has an empty tree" do
    user = insert(:user)
    vault = insert(:vault, user: user)
    reply = decode(VaultTree.page(user, vault, nil))

    assert {[], [], [], nil} =
             {reply["folders"], reply["notes"], reply["attachments"], reply["next"]}
  end

  test "random writes between pages, then the changes, equal the vault", %{user: u, vault: v} do
    seed = :rand.uniform(1_000_000)
    :rand.seed(:exsss, {seed, 1, 1})
    dirs = ["", "A/", "A/B/", "A/B/C/", "D/", "D/E/"]
    any = fn -> Enum.random(dirs) end

    op = fn ->
      i = :rand.uniform(12)

      case :rand.uniform(8) do
        k when k in 1..2 ->
          # A path deleted moments ago refuses a plain write.
          case put_note(u, v, "#{any.()}n#{i}.md") do
            {:ok, _} -> :ok
            {:error, :recently_deleted} -> :ok
          end

        3 ->
          Attachments.upsert_attachment(u, v, %{
            "path" => "#{any.()}a#{i}.png",
            "content_base64" => "eA==",
            "mime_type" => "image/png",
            "mtime" => 1.0
          })

        4 ->
          Notes.delete_note(u, v, "#{any.()}n#{i}.md")

        5 ->
          Notes.rename_note(u, v, "#{any.()}n#{i}.md", "#{any.()}m#{i}.md")

        6 ->
          Folders.rename(u, v, Enum.random(~w(A A/B D D/E)), "R#{i}")

        7 ->
          Folders.create_markers(u, v, ["#{any.()}x#{i}"])

        8 ->
          Folders.delete(u, v, Enum.random(~w(A/B A/B/C D/E)), recursive: true)
      end
    end

    for _ <- 1..25, do: op.()

    {store, head} = walk(u, v, 3, op)
    {store, head} = catch_up(u, v, store, head, 3)
    assert {seed, paths(store)} == {seed, truth(u, v)}

    # A client that went away and came back.
    for _ <- 1..20, do: op.()
    {store, _} = catch_up(u, v, store, head, 3)
    assert {seed, paths(store)} == {seed, truth(u, v)}
    # And a fresh walk agrees.
    {fresh, _} = walk(u, v, 4)
    assert {seed, fresh} == {seed, store}
  end

  test "a folder rename is one row in the changes", %{user: u, vault: v} do
    for i <- 1..5, do: note(u, v, "A/B/n#{i}.md")
    {store, head} = walk(u, v, 100)
    {:ok, _} = Folders.rename(u, v, "A", "Z")
    commit(u)

    reply = decode(VaultTree.changes(u, v, head, nil))
    assert [%{"name" => "Z"}] = reply["folders"]
    assert paths(apply_reply(store, reply)) == truth(u, v)
  end

  test "children: one level, paged, the root and several folders at once", %{user: u, vault: v} do
    for i <- 1..3, do: note(u, v, "A/n#{i}.md")
    note(u, v, "A/B/deep.md")
    note(u, v, "top.md")
    attachment(u, v, "top.png")
    attachment(u, v, "A/in.png")
    commit(u)

    all = fn ids, limit ->
      Stream.unfold(nil, fn
        :done ->
          nil

        cursor ->
          reply = decode(VaultTree.children(u, v, ids, cursor, limit: limit))
          {reply, reply["next"] || :done}
      end)
      |> Enum.reduce(%{}, &apply_reply(&2, &1))
    end

    names = fn store ->
      store |> Map.values() |> Enum.map(&(&1["name"] || &1["path"])) |> Enum.sort()
    end

    root = all.([nil], 100)
    assert names.(root) == ["A", "top.md", "top.png"]
    a = Enum.find_value(root, fn {{k, id}, r} -> k == "folders" and r["name"] == "A" and id end)
    assert names.(all.([a], 100)) == ["B", "in.png", "n1.md", "n2.md", "n3.md"]

    for limit <- 1..4,
        do: assert(all.([a, nil], limit) == Map.merge(root, all.([a], 100)), "limit #{limit}")
  end

  test "another user's folders, vault and cursors give nothing", %{user: u, vault: v} do
    for i <- 1..3, do: note(u, v, "A/n#{i}.md")
    {:ok, other} = Crypto.ensure_user_dek(insert(:user))
    theirs = insert(:vault, user: other)
    commit(u)

    page = decode(VaultTree.page(u, v, nil, limit: 1))
    [a] = page["folders"]
    assert VaultTree.page(other, theirs, page["next"]) == {:error, :invalid_cursor}
    assert VaultTree.changes(u, v, 0, page["next"]) == {:error, :invalid_cursor}

    empty = %{"folders" => [], "notes" => [], "attachments" => []}

    for reply <- [
          decode(VaultTree.children(other, theirs, [a["id"]], nil)),
          decode(VaultTree.children(other, theirs, [a["id"], nil], nil))
        ],
        do: assert(Map.take(reply, Map.keys(empty)) == empty)

    # A children cursor is for the folders it was minted for.
    c = decode(VaultTree.children(u, v, [a["id"]], nil, limit: 1))["next"]
    assert VaultTree.children(u, v, [nil], c) == {:error, :invalid_cursor}
    assert VaultTree.children(u, v, [], nil) == {:error, :invalid_ids}
  end

  test "a file whose folder row died under it is in the changes", %{user: u, vault: v} do
    # A merge rename retires the folder under a file uploaded meanwhile.
    ref = Engram.FolderRows.ref("attachments", attachment(u, v, "S/a.png").id)
    {store, head} = walk(u, v, 100)

    commit(u)

    Repo.with_tenant!(u.id, fn ->
      Repo.query!("UPDATE folders SET deleted_at = now() WHERE id = $1", [Ecto.UUID.dump!(ref)])
    end)

    {store, _} = catch_up(u, v, store, head, 100)
    {fresh, _} = walk(u, v, 100)
    assert store == fresh
  end

  test "a since past the head says to walk again", %{user: u, vault: v} do
    note(u, v, "n.md")
    commit(u)
    head = decode(VaultTree.page(u, v, nil))["head"]
    assert %{"reset" => true, "notes" => []} = decode(VaultTree.changes(u, v, head + 1, nil))
    refute decode(VaultTree.changes(u, v, head, nil))["reset"]
  end

  test "an old folder marker is never a note, live or deleted", %{user: u, vault: v} do
    :ok = Engram.Fixtures.marker_rows(%{})
    note(u, v, "n.md")
    {:ok, marker} = Engram.Notes.create_folder_marker(u, v, "A")
    assert marker.kind == "folder"

    for {:ok, _} = reply <- [
          VaultTree.page(u, v, nil),
          VaultTree.changes(u, v, 0, nil),
          VaultTree.children(u, v, [nil], nil)
        ] do
      assert %{"folders" => [%{"name" => "A"}], "notes" => [%{"name" => "n.md"}], "skipped" => 0} =
               decode(reply)
    end

    Repo.with_tenant!(u.id, fn ->
      Repo.update_all(from(n in Engram.Notes.Note, where: n.id == ^marker.id),
        set: [deleted_at: DateTime.utc_now()]
      )
    end)

    assert %{"notes" => [%{"name" => "n.md"}]} = decode(VaultTree.changes(u, v, 0, nil))
  end

  test "a row whose name does not open is left out, the rest is served", %{user: u, vault: v} do
    bad = note(u, v, "bad.md")
    note(u, v, "good.md")

    Repo.with_tenant!(u.id, fn ->
      Repo.update_all(from(n in Engram.Notes.Note, where: n.id == ^bad.id),
        set: [name_ciphertext: :crypto.strong_rand_bytes(30)]
      )
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"notes" => [%{"name" => "good.md"}], "skipped" => 1} =
                 decode(VaultTree.page(u, v, nil))
      end)

    assert log =~ "1 rows did not decrypt"
  end
end
