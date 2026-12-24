defmodule Engram.Folders.ChangeSeqTest do
  # The paged tree asks for folder rows past a seq (spec 2026-12-24). The
  # database stamps them, so every writer is covered; a row the stamp misses is
  # a folder the browser never hears of.
  use Engram.DataCase, async: true

  alias Engram.{Folders, Notes, Repo}
  alias Engram.Folders.{Folder, Rows}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    %{user: user, vault: insert(:vault, user: user)}
  end

  # The head a client is handed. The sandbox runs a test in one transaction, so
  # the note of the seq it took is cleared here, as each commit does.
  defp head(user, vault) do
    Repo.with_tenant!(user.id, fn ->
      Repo.query!("SELECT set_config('engram.vault_seq', '', true)")
      Repo.one!(from(v in Engram.Vaults.Vault, where: v.id == ^vault.id, select: v.change_seq))
    end)
  end

  # The folders past `since`, dead ones as `{:dead, path}`.
  defp changed(user, vault, since, names) do
    Repo.with_tenant!(user.id, fn ->
      from(f in Folder,
        where: f.vault_id == ^vault.id and f.change_seq > ^since and f.id != ^vault.id,
        select: {f.id, is_nil(f.deleted_at)}
      )
      |> Repo.all()
    end)
    |> Enum.map(fn {id, live?} -> {Map.get(names, id, :new), live?} end)
    |> Enum.sort()
  end

  defp ids(user, vault, paths) do
    Repo.with_tenant!(user.id, fn -> Rows.ids_by_path(user, vault.id, paths) end)
    |> Map.new(fn {path, id} -> {id, path} end)
  end

  test "a create, a move, a delete and its undo each put the row past the old head",
       %{user: u, vault: v} do
    h0 = head(u, v)
    {:ok, _} = Folders.create_markers(u, v, ["a", "a/b", "c"])
    names = ids(u, v, ["a", "a/b", "c"])
    assert changed(u, v, h0, names) == [{"a", true}, {"a/b", true}, {"c", true}]

    h1 = head(u, v)
    {:ok, _} = Folders.rename(u, v, "a", "c/a")
    # One row: the folders under it name their parent by id.
    assert changed(u, v, h1, names) == [{"a", true}]

    h2 = head(u, v)
    op = Ecto.UUID.generate()
    {:ok, _} = Folders.delete(u, v, "c", recursive: true, op_id: op)
    assert changed(u, v, h2, names) == [{"a", false}, {"a/b", false}, {"c", false}]

    h3 = head(u, v)
    {:ok, _} = Folders.restore_op(u, v, op)
    assert Enum.all?(changed(u, v, h3, names), &match?({_, true}, &1))
    assert length(changed(u, v, h3, names)) == 3
  end

  test "a note that makes its folder stamps it; saving the note again does not",
       %{user: u, vault: v} do
    write = fn body ->
      attrs = %{"path" => "n/x.md", "content" => body, "mtime" => 1.0}
      {:ok, _} = Notes.upsert_note(u, v, attrs, actor: "api")
    end

    h0 = head(u, v)
    write.("one")
    assert [{:new, true}] = changed(u, v, h0, %{})

    h1 = head(u, v)
    write.("two")
    assert changed(u, v, h1, %{}) == []
  end

  test "a write that took no seq gets one, and its rows share it", %{user: u, vault: v} do
    h = head(u, v)
    Repo.with_tenant!(u.id, fn -> {:ok, _} = Rows.ensure_all(u, v.id, ["q", "q/r", "s"]) end)
    assert head(u, v) == h + 1
    assert length(changed(u, v, h, %{})) == 3
    # Nothing to send twice once a client is at the head.
    assert changed(u, v, h + 1, %{}) == []
  end

  test "a rolled back savepoint takes its seq back", %{user: u, vault: v} do
    h = head(u, v)

    Repo.with_tenant!(u.id, fn ->
      Repo.query!("SAVEPOINT s")
      Engram.Vaults.next_seq!(v.id)
      Repo.query!("ROLLBACK TO SAVEPOINT s")
      {:ok, _} = Rows.ensure_all(u, v.id, ["a"])
    end)

    assert head(u, v) == h + 1
    assert length(changed(u, v, h, %{})) == 1
  end

  test "a seq given back is not taken for this transaction's own", %{user: u, vault: v} do
    h = head(u, v)

    Repo.with_tenant!(u.id, fn ->
      :ok = Engram.Vaults.return_seq!(v.id, Engram.Vaults.next_seq!(v.id))
      {:ok, _} = Rows.ensure_all(u, v.id, ["new"])
    end)

    assert [{:new, true}] = changed(u, v, h, %{})
  end

  test "each vault in one transaction gets its own seq", %{user: u, vault: v} do
    other = insert(:vault, user: u)
    {h, ho} = {head(u, v), head(u, other)}

    Repo.with_tenant!(u.id, fn ->
      Engram.Vaults.next_seq!(v.id)
      {:ok, _} = Rows.ensure_all(u, other.id, ["a"])
      {:ok, _} = Rows.ensure_all(u, v.id, ["a"])
    end)

    assert length(changed(u, other, ho, %{})) == 1
    assert length(changed(u, v, h, %{})) == 1
  end
end
