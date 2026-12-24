defmodule EngramWeb.KeylessNoteListingTest do
  # Release M (notes.path_* read switch): the whole-vault listings serve a
  # live note with no stored path (release N's write shape, M is N's
  # rollback target) at its folder row's path plus its name, and never try
  # to decrypt a path it does not have.
  use EngramWeb.ConnCase, async: false

  alias Engram.{Notes, Repo}

  setup %{conn: conn} do
    # Prod's shape CHECK (release L's v5), so a keyless note is live-only.
    :ok = Engram.KeylessNotes.install_shape!()

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    {:ok, kept} =
      Notes.upsert_note(user, vault, %{"path" => "A/kept.md", "content" => "k"}, actor: "api")

    {:ok, keyless} =
      Notes.upsert_note(user, vault, %{"path" => "A/B/n.md", "content" => "n"}, actor: "api")

    :ok = Engram.KeylessNotes.keyless!(keyless.id)

    %{
      conn: put_req_header(conn, "authorization", "Bearer #{api_key}"),
      user: user,
      vault: vault,
      kept: kept,
      keyless: keyless
    }
  end

  test "the manifest lists the note with no stored path at its derived path",
       %{conn: conn, kept: kept, keyless: keyless} do
    body = json_response(get(conn, "/api/sync/manifest"), 200)
    paths = Map.new(body["notes"], &{&1["id"], &1["path"]})
    assert paths == %{kept.id => "A/kept.md", keyless.id => "A/B/n.md"}
  end

  test "the vault tree lists the note with no stored path at its derived path",
       %{conn: conn, kept: kept, keyless: keyless} do
    body = json_response(get(conn, "/api/vault/tree"), 200)
    paths = Map.new(body["notes"], &{&1["id"], &1["path"]})
    assert paths == %{kept.id => "A/kept.md", keyless.id => "A/B/n.md"}
  end

  # Names off (the `note_name` ledger not done), a keyless note's path comes only from
  # the listing read gated on the `moved__` latch, which the keyless note
  # sets (`folders_moved__` would not): both listings still serve it.
  for {what, url} <- [manifest: "/api/sync/manifest", vault_tree: "/api/vault/tree"] do
    test "names off, the #{what} lists the note with no stored path",
         %{conn: conn, kept: kept, keyless: keyless} do
      :ok = Engram.Fixtures.names_off!()
      body = json_response(get(conn, unquote(url)), 200)
      paths = Map.new(body["notes"], &{&1["id"], &1["path"]})
      assert paths == %{kept.id => "A/kept.md", keyless.id => "A/B/n.md"}
    end
  end

  # A missing manifest entry reads to the plugin as a remote delete, so a
  # note with no stored path whose folder chain does not resolve fails the
  # listing (retried, nothing deleted), as a keyed note whose path will not
  # decrypt does; it is never left out or shown somewhere invented.
  test "the manifest refuses a note with no stored path whose chain is broken",
       %{conn: conn, user: u, vault: v} do
    Engram.LegacyNullRefs.allow!()
    a = Repo.with_tenant!(u.id, fn -> Engram.Folders.Rows.ids_by_path(u, v.id, ["A"]) end)["A"]

    # No trigger: it would NULL the notes' reference, which the shape CHECK
    # refuses for a note with no stored path. A broken chain is damage.
    Repo.query!("SET LOCAL session_replication_role = replica")
    Repo.query!("UPDATE folders SET deleted_at = now() WHERE id = $1", [Ecto.UUID.dump!(a)])
    Repo.query!("SET LOCAL session_replication_role = origin")

    assert_raise RuntimeError, ~r/no shown path/, fn -> get(conn, "/api/sync/manifest") end
  end

  test "a rename onto the note with no stored path conflicts", %{user: u, vault: v} do
    assert {:error, :conflict} = Notes.rename_note(u, v, "A/kept.md", "A/B/n.md")
  end

  test "read_notes serves the note with no stored path", %{user: u, vault: v, keyless: k} do
    got =
      for {p, fetch} <- Notes.get_notes_within(u, v, ["A/B/n.md", "A/kept.md"], 1_000_000),
          into: %{},
          do: {p, fetch.()}

    assert %{id: id, path: "A/B/n.md"} = got["A/B/n.md"]
    assert id == k.id
    assert %{path: "A/kept.md"} = got["A/kept.md"]
  end
end
