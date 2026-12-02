defmodule EngramWeb.ManifestAfterContractTest do
  # Release P retired the `path_write_stop` and `name_reads` kill switches:
  # once its drop has run (`Engram.Release.NotesPathContract`, the link-key
  # columns gone), the manifest and the by-path lookups read by name
  # whatever any flag or the `note_name` ledger says. The manifest's full
  # read probes the `notes_manifest*` indexes P dropped, so taking it would
  # read the vault; a stored-key lookup would find nothing. Red before P:
  # names off or the write gate closed sent the full read and the keyed
  # lookup.
  use EngramWeb.ConnCase, async: false

  alias Engram.{Notes, QueryRecorder, ServiceConfig}
  alias Engram.Notes.{Location, PathWrites}

  setup %{conn: conn} do
    :ok = Engram.KeylessNotes.install_shape!()
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  # The full read's halves select the stored path ciphertext by its length.
  defp full_read?(queries), do: Enum.any?(queries, &(&1.sql =~ "octet_length"))

  test "after the drop, flags off still send the named read", %{conn: conn, user: u, vault: v} do
    for path <- ["A/x.md", "B/y.md"],
        do: {:ok, _} = Notes.upsert_note(u, v, %{"path" => path, "content" => "x"}, actor: "api")

    :ok = ServiceConfig.put_override(:path_contracted, :db)
    refute PathWrites.contracted?()
    :ok = Engram.Fixtures.path_contract!()

    # Everything that used to send the full read and the keyed lookup, off:
    # the `name_reads` flag (a flags file may still carry it), the ledger,
    # the write gate.
    :ok = ServiceConfig.put_override(:name_reads, false)
    :ok = ServiceConfig.put_override(:name_reads_ledger, :read)
    Engram.Cache.clear_local(:note_name)
    :ok = ServiceConfig.put_override(:path_write_gate, false)
    assert Location.on?() and Location.names_only?()

    {resp, queries} = QueryRecorder.record(fn -> get(conn, "/api/sync/manifest") end)
    assert %{"notes" => notes} = json_response(resp, 200)
    assert Enum.sort(Enum.map(notes, & &1["path"])) == ["A/x.md", "B/y.md"]
    refute full_read?(queries), Enum.map_join(queries, "\n\n", & &1.sql)

    # Lookups by path: by folder row and name, never a stored key.
    {found, lookups} =
      QueryRecorder.record(fn -> Notes.note_ids_for_paths(u, v, ["A/x.md", "B/y.md"]) end)

    assert Map.keys(found) |> Enum.sort() == ["A/x.md", "B/y.md"]
    assert {:ok, %{path: "B/y.md"}} = Notes.get_note(u, v, "B/y.md")

    refute Enum.any?(lookups, &(&1.sql =~ ~r/"path_(id|hmac)" = (ANY\()?\$/)),
           Enum.map_join(lookups, "\n\n", & &1.sql)
  end

  # Release M's full read is the backstop for the two cases below. After the
  # drop every live row is keyless, so it has no stored path to add: it
  # would read the vault on dropped indexes and serve what the named read
  # serves. After the drop both are logged at error and served by name.
  defp put_all(u, v, paths),
    do:
      for(
        p <- paths,
        do: {:ok, _} = Notes.upsert_note(u, v, %{"path" => p, "content" => "x"}, actor: "api")
      )

  defp manifest(conn) do
    {resp, queries} = QueryRecorder.record(fn -> get(conn, "/api/sync/manifest") end)
    assert %{"notes" => notes} = json_response(resp, 200)
    {Enum.sort(Enum.map(notes, & &1["path"])), queries}
  end

  # No stored path is left to serve the unstamped note at; served without
  # it, the plugin would trash its file. Refused (503), never a full read.
  test "after the drop, a live note with no name stamp refuses the manifest",
       %{conn: conn, user: u, vault: v} do
    :ok = Engram.Fixtures.path_contract!()
    put_all(u, v, ["F1/a.md", "F2/b.md", "F3/c.md"])

    Engram.Repo.query!(
      "UPDATE notes SET name_stamp = NULL WHERE vault_id = $1 AND kind = 'note' " <>
        "AND id = (SELECT id FROM notes WHERE vault_id = $1 AND kind = 'note' ORDER BY id LIMIT 1)",
      [Ecto.UUID.dump!(v.id)]
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {_, queries} =
          QueryRecorder.record(fn ->
            assert_error_sent 503, fn -> get(conn, "/api/sync/manifest") end
          end)

        refute full_read?(queries), Enum.map_join(queries, "\n\n", & &1.sql)
      end)

    assert log =~ "live notes without a name stamp, refusing to render"
  end

  test "after the drop, two notes at one derived path are logged, no full read",
       %{conn: conn, user: u, vault: v} do
    :ok = Engram.Fixtures.path_contract!()
    put_all(u, v, ["A/x.md", "Z/y.md", "Z/x.md"])

    # A drift row: A/x.md's folder reference names folder Z.
    Engram.Repo.query!(
      "UPDATE notes d SET folder_ref_id = z.folder_ref_id FROM notes z " <>
        "WHERE d.vault_id = $1 AND z.vault_id = $1 AND d.kind = 'note' AND z.kind = 'note' " <>
        "AND d.id = (SELECT id FROM notes WHERE vault_id = $1 AND kind = 'note' ORDER BY id LIMIT 1) " <>
        "AND z.id = (SELECT id FROM notes WHERE vault_id = $1 AND kind = 'note' ORDER BY id DESC LIMIT 1)",
      [Ecto.UUID.dump!(v.id)]
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {paths, queries} = manifest(conn)
        # No stored path is left to tell them apart: both at the derived one.
        assert paths == ["Z/x.md", "Z/x.md", "Z/y.md"]
        refute full_read?(queries), Enum.map_join(queries, "\n\n", & &1.sql)
      end)

    assert log =~ "two notes at one derived path, no stored path left"
  end
end
