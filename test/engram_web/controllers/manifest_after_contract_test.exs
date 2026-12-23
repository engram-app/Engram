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
    :ok = Engram.Fixtures.keyed_paths!()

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
  # drop it runs on dropped indexes and raises on any keyless row, so it is
  # never taken: both cases refuse the manifest (503).
  defp put_all(u, v, paths) do
    Map.new(paths, fn p ->
      {:ok, n} = Notes.upsert_note(u, v, %{"path" => p, "content" => "x"}, actor: "api")
      {p, n.id}
    end)
  end

  # `drifted` gets `target`'s folder reference: shown in `target`'s folder.
  defp drift!(drifted, target) do
    Engram.Repo.query!(
      "UPDATE notes d SET folder_ref_id = z.folder_ref_id FROM notes z " <>
        "WHERE d.id = $1 AND z.id = $2",
      [Ecto.UUID.dump!(drifted), Ecto.UUID.dump!(target)]
    )
  end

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

  # Prod's vault after the drop: a row written keyed before it keeps its
  # stored path, and a folder renamed after the drop (no cascade) leaves it
  # stale. A collision is refused (503), never served at that stale path.
  test "after the drop, a collision with a stale stored path refuses the manifest",
       %{conn: conn, user: u, vault: v} do
    :ok = Engram.Fixtures.keyed_paths!()
    keyed = put_all(u, v, ["F/x.md"])
    :ok = Engram.Fixtures.path_contract!()

    assert {:ok, _} =
             Engram.Repo.with_tenant(u.id, fn ->
               Notes.rename_folder_uncascaded(u, v, "F", "G")
             end)

    assert {:ok, %{path: "G/x.md"}} = Notes.get_note_by_id(u, v, keyed["F/x.md"])
    assert is_binary(Engram.Fixtures.raw_note!(keyed["F/x.md"]).path_ciphertext)

    keyless = put_all(u, v, ["Z/x.md", "G/y.md"])
    drift!(keyless["Z/x.md"], keyless["G/y.md"])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {_, queries} =
          QueryRecorder.record(fn ->
            assert_error_sent 503, fn -> get(conn, "/api/sync/manifest") end
          end)

        refute full_read?(queries), Enum.map_join(queries, "\n\n", & &1.sql)
      end)

    assert log =~ "two notes at one derived path, refusing to render"
  end

  # Both keyless: refused (503) as well. Only where `notes_name_live` was
  # never built: it refuses the second note.
  test "after the drop, a keyless collision refuses the manifest",
       %{conn: conn, user: u, vault: v} do
    :ok = Engram.Fixtures.keyed_paths!()
    :ok = Engram.Fixtures.path_contract!()
    ids = put_all(u, v, ["A/x.md", "Z/y.md", "Z/x.md"])
    drift!(ids["A/x.md"], ids["Z/y.md"])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {_, queries} =
          QueryRecorder.record(fn ->
            assert_error_sent 503, fn -> get(conn, "/api/sync/manifest") end
          end)

        refute full_read?(queries), Enum.map_join(queries, "\n\n", & &1.sql)
      end)

    assert log =~ "two notes at one derived path, refusing to render"
  end

  # A drop whose column ALTER deferred (lock timeout) has already dropped
  # the indexes keyed writes and M's full read lean on: from there names
  # are the only address, the switch off included, until a boot finishes.
  test "after the index drops alone, writes are keyless and the manifest reads by name",
       %{conn: conn, user: u, vault: v} do
    :ok = ServiceConfig.put_override(:path_write_stop, false)
    :ok = Engram.Fixtures.path_contract!(:indexes)
    assert PathWrites.contracted?() and PathWrites.stop?()
    ids = put_all(u, v, ["A/x.md", "B/y.md"])
    assert Engram.Fixtures.raw_note!(ids["A/x.md"]).path_hmac == nil

    {paths, queries} = manifest(conn)
    assert paths == ["A/x.md", "B/y.md"]
    refute full_read?(queries), Enum.map_join(queries, "\n\n", & &1.sql)
  end
end
