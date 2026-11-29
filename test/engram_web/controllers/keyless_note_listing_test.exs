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

  # A missing manifest entry reads to the plugin as a remote delete, so a
  # note with no stored path whose folder chain does not resolve is listed
  # at its name under the root (counted, logged) rather than dropped.
  test "the manifest keeps a note with no stored path whose chain is broken",
       %{conn: conn, user: u, vault: v, keyless: keyless} do
    a = Repo.with_tenant!(u.id, fn -> Engram.Folders.Rows.ids_by_path(u, v.id, ["A"]) end)["A"]
    Repo.query!("UPDATE folders SET deleted_at = now() WHERE id = $1", [Ecto.UUID.dump!(a)])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        body = json_response(get(conn, "/api/sync/manifest"), 200)
        assert %{"path" => "n.md"} = Enum.find(body["notes"], &(&1["id"] == keyless.id))
      end)

    assert log =~ "location keyless chain broken"
  end

  test "a rename onto the note with no stored path conflicts", %{user: u, vault: v} do
    assert {:error, :conflict} = Notes.rename_note(u, v, "A/kept.md", "A/B/n.md")
  end

  test "get_notes serves the note with no stored path", %{user: u, vault: v, keyless: k} do
    got =
      for {p, fetch} <- Notes.get_notes_within(u, v, ["A/B/n.md", "A/kept.md"], 1_000_000),
          into: %{},
          do: {p, fetch.()}

    assert %{id: id, path: "A/B/n.md"} = got["A/B/n.md"]
    assert id == k.id
    assert %{path: "A/kept.md"} = got["A/kept.md"]
  end
end
