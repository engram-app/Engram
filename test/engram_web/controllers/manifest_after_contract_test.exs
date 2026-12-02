defmodule EngramWeb.ManifestAfterContractTest do
  # Release P retired the `path_write_stop` kill switch: once its drop has
  # run (`Engram.Release.NotesPathContract`, the link-key columns gone), the
  # manifest reads by name whatever any flag says. Its full read probes the
  # `notes_manifest*` indexes P dropped, so taking it would read the vault.
  # Red before P: names off (`name_reads` false) or the write gate closed
  # sent the full read.
  use EngramWeb.ConnCase, async: false

  alias Engram.{Notes, QueryRecorder, Repo, ServiceConfig}
  alias Engram.Notes.PathWrites
  alias Engram.Release.NotesPathContract

  setup %{conn: conn} do
    :ok = Engram.KeylessNotes.install_shape!()
    user = insert(:user)
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  # P's statements, inside the test's transaction (rolled back with it): no
  # CONCURRENTLY there, which a transaction refuses.
  defp contract! do
    for sql <- NotesPathContract.statements(),
        do: Repo.query!(String.replace(sql, " CONCURRENTLY", ""))

    assert PathWrites.contracted?()
  end

  # The full read's halves select the stored path ciphertext by its length.
  defp full_read?(queries), do: Enum.any?(queries, &(&1.sql =~ "octet_length"))

  test "after the drop, flags off still send the named read", %{conn: conn, user: u, vault: v} do
    for path <- ["A/x.md", "B/y.md"],
        do: {:ok, _} = Notes.upsert_note(u, v, %{"path" => path, "content" => "x"}, actor: "api")

    :ok = ServiceConfig.put_override(:path_contracted, :db)
    refute PathWrites.contracted?()
    contract!()

    # Every flag that used to send the full read, off.
    :ok = ServiceConfig.put_override(:name_reads, false)
    :ok = ServiceConfig.put_override(:path_write_gate, false)

    {resp, queries} = QueryRecorder.record(fn -> get(conn, "/api/sync/manifest") end)
    assert %{"notes" => notes} = json_response(resp, 200)
    assert Enum.sort(Enum.map(notes, & &1["path"])) == ["A/x.md", "B/y.md"]
    refute full_read?(queries), Enum.map_join(queries, "\n\n", & &1.sql)
  end
end
