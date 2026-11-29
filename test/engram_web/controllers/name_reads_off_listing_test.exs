defmodule EngramWeb.NameReadsOffListingTest do
  # name_reads=false: the manifest and the vault tree serve a keyed note as
  # release L does, with none of release M's location reads (the vault's
  # name columns, its chains). A keyless note (release N's shape) is still
  # derived: it has no stored path to fall back to (exception b).
  # async: false: the flags live in node-wide `:persistent_term`.
  use EngramWeb.ConnCase, async: false

  import Engram.ServiceFlagsHelpers, only: [start_flags: 1]

  alias Engram.{KeylessNotes, Notes}

  setup %{conn: conn} do
    Engram.ServiceConfig.put_override(:service_overrides_enabled, true)
    :ok = KeylessNotes.install_shape!()
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    {:ok, keyed} =
      Notes.upsert_note(user, vault, %{"path" => "A/keyed.md", "content" => "k"}, actor: "api")

    %{
      conn: put_req_header(conn, "authorization", "Bearer #{api_key}"),
      user: user,
      vault: vault,
      keyed: keyed
    }
  end

  defp name_reads(queries),
    do: Enum.count(queries, &(&1.sql =~ ~s(n0."name_ciphertext")))

  test "the manifest and tree read no names and serve the stored path", %{conn: conn, keyed: k} do
    start_flags(%{"name_reads" => false})

    {_, queries} =
      Engram.QueryRecorder.record(fn ->
        for route <- ["/api/sync/manifest", "/api/vault/tree"] do
          body = json_response(get(conn, route), 200)
          assert %{"path" => "A/keyed.md"} = Enum.find(body["notes"], &(&1["id"] == k.id))
        end
      end)

    assert name_reads(queries) == 0

    # Release L's own chain reads only (`moved_only`: they read nothing here).
    assert Enum.all?(
             Enum.filter(queries, &(&1.sql =~ ~s("folder_up"))),
             &(&1.sql =~ "NOT m.notes_cascaded")
           )
  end

  test "a keyless note is still served at its derived path", %{conn: conn, user: u, vault: v} do
    {:ok, n} = Notes.upsert_note(u, v, %{"path" => "B/C/n.md", "content" => "n"}, actor: "api")
    :ok = KeylessNotes.keyless!(n.id)
    start_flags(%{"name_reads" => false})

    body = json_response(get(conn, "/api/sync/manifest"), 200)
    assert %{"path" => "B/C/n.md"} = Enum.find(body["notes"], &(&1["id"] == n.id))
  end
end
