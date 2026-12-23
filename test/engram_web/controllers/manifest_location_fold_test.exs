defmodule EngramWeb.ManifestLocationFoldTest do
  # Release N: `/sync/manifest` reads the notes' location columns in its one
  # notes statement (`Location.listing_from/1`). Release M read them again in
  # a second statement and then the folder chains: prod measured two extra
  # reads per manifest that lists notes (about +33.5 ms mean, 0.99.0,
  # 2026-11-29). The chain read runs only when a listed note is derivable,
  # so a manifest that lists none adds nothing: why staging (a vault whose
  # notes had no current name) measured one extra read and prod two.
  use EngramWeb.ConnCase, async: false

  alias Engram.{Notes, QueryPlan, QueryRecorder}

  # The named read runs only with release N's write gate open (opened here
  # per process; `notes_name_live` is not built, so a test can still make
  # the collision the gate rules out in prod). Notes written here are
  # keyless (N's shape) unless a test closes the gate.
  # Tagged: a row served at its stored path, which prod's rows do not have.
  setup {Engram.Fixtures, :shape_by_tag}

  setup %{conn: conn} do
    :ok = Engram.KeylessNotes.install_shape!()
    :ok = Engram.ServiceConfig.put_override(:path_write_gate, true)
    user = insert(:user)
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  # Prod's path: the gate and the `notes_name_live` guard come from the
  # per-minute node cache (`PathWrites`), not the uncached catalog reads an
  # open `:path_write_gate` override makes. The gate is seeded open, as this
  # file's override opens it; the guard is warmed by one real call before
  # anything is measured.
  defp warm_gate_cache! do
    on_exit(fn -> Engram.Cache.clear_local(:path_write_gate) end)
    :ok = Engram.Cache.put(:path_write_gate, :ready, true)
    :ok = Engram.ServiceConfig.put_override(:path_write_gate, :read)
    _ = Engram.Notes.PathWrites.name_guard_valid?()
    :ok
  end

  defp put_note(user, vault, path) do
    {:ok, _} = Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api")
  end

  defp record_manifest(conn) do
    {resp, queries} = QueryRecorder.record(fn -> get(conn, "/api/sync/manifest") end)
    assert %{"notes" => notes} = json_response(resp, 200)
    {notes, queries}
  end

  defp chain_reads(queries),
    do: for(sql <- QueryPlan.reading(queries, "folders"), sql =~ ~s("notes_cascaded"), do: sql)

  test "a manifest listing notes reads notes once and the chains once", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    for i <- 1..5, do: put_note(u, v, "F#{i}/n#{i}.md")

    {notes, queries} = record_manifest(conn)
    assert length(notes) == 5
    assert Enum.sort(Enum.map(notes, & &1["path"])) == Enum.map(1..5, &"F#{&1}/n#{&1}.md")

    assert [_one] = QueryPlan.reading(queries, "notes")
    assert [_one] = chain_reads(queries)
  end

  # An empty named read proves nothing about the vault: its live-note count
  # is a statement of its own (the completeness check), and no chain is read.
  test "a manifest listing no derivable note reads no chain", ctx do
    {[], queries} = record_manifest(ctx.conn)
    assert [_named, count] = QueryPlan.reading(queries, "notes")
    assert count =~ "count(*)"
    assert chain_reads(queries) == []
  end

  # A large vault, every note stamped (prod's shape): the one notes
  # statement is index-only on `notes_manifest_name` under the tenant (RLS,
  # engram_app), custom and generic, and no row needs its stored path.
  # Another tenant's rows share the table, as in prod, where a vault is a
  # sliver of `notes`. With this vault alone in it, a `notes_pkey` scan
  # filtered on the tenant reads the same rows in the same id order (the
  # merge join with `note_bodies`) and ties with the index-only scan on
  # cost: release Q2's hashless notes (no `folder_hmac`) shrank the heap
  # enough to tip that tie to `notes_pkey` (CI, 2026-12-08).
  test "the notes statement is index-only on notes_manifest_name under RLS", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    for i <- 1..400, do: put_note(u, v, "D#{rem(i, 20)}/d#{i}.md")
    [{other, other_vault}] = Engram.Fixtures.insert_tenants!(1)
    Engram.Fixtures.insert_built!(build_list(400, :note, user: other, vault: other_vault))

    QueryPlan.vacuumed!(~w(notes note_bodies))

    {notes, queries} = record_manifest(conn)
    assert length(notes) == 400
    me = self()

    [%{sql: sql, params: params}] =
      for %{sql: sql, pid: ^me} = q <- queries, sql =~ ~s(FROM "notes"), do: q

    for {kind, plan} <- QueryPlan.rls_plans(u.id, sql, params, bitmapscan: false) do
      assert plan =~ "Index Only Scan using notes_manifest_name on notes", "#{kind}:\n#{plan}"
      refute plan =~ ~r/(Seq|Bitmap Heap) Scan on notes n\d/, "#{kind}:\n#{plan}"

      # The completeness count (`live__`): index-only, bound on the vault.
      assert [[index, cond]] =
               Regex.scan(
                 ~r/Index Only Scan using (\S+) on notes c\b[^\n]*\n\s*Index Cond: ([^\n]*)/,
                 plan,
                 capture: :all_but_first
               ),
             "#{kind}:\n#{plan}"

      assert cond =~ "vault_id =", "#{kind} #{index}:\n#{plan}"
      refute plan =~ ~r/(Seq|Bitmap Heap) Scan on notes c\b/, "#{kind}:\n#{plan}"
    end
  end

  # A live note with no name stamp is not in `notes_manifest_name`; served
  # from it alone, the manifest would drop it and the plugin would trash the
  # file. The count gap sends the request to the full read, logged at error
  # and counted.
  @tag :mid_upgrade_shape
  test "a live note with no name stamp is still in the manifest", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    # Keyed rows: an unstamped row with no stored path has no path at all.
    Engram.ServiceConfig.put_override(:path_write_gate, false)
    for i <- 1..3, do: put_note(u, v, "F#{i}/n#{i}.md")
    Engram.ServiceConfig.put_override(:path_write_gate, true)

    Engram.Repo.query!(
      "UPDATE notes SET name_stamp = NULL WHERE id = (SELECT id FROM notes " <>
        "WHERE vault_id = $1 AND kind = 'note' ORDER BY id LIMIT 1)",
      [Ecto.UUID.dump!(v.id)]
    )

    ref =
      :telemetry_test.attach_event_handlers(self(), [[:engram, :location, :keyless_unanchored]])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {notes, _} = record_manifest(conn)
        assert Enum.sort(Enum.map(notes, & &1["path"])) == Enum.map(1..3, &"F#{&1}/n#{&1}.md")
      end)

    assert log =~ "live notes without a name stamp, full read"
    assert_received {[:engram, :location, :keyless_unanchored], ^ref, %{count: 1}, _}
  end

  # A row the derived rule cannot serve (no folder reference) gets its
  # stored path by id: one bounded statement, not a vault read.
  @tag :mid_upgrade_shape
  test "a row with no folder reference is served at its stored path", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    # Keyed rows (L/M's shape): a keyless one must keep its folder reference.
    Engram.ServiceConfig.put_override(:path_write_gate, false)
    for i <- 1..3, do: put_note(u, v, "F#{i}/n#{i}.md")
    Engram.ServiceConfig.put_override(:path_write_gate, true)

    Engram.LegacyNullRefs.allow!()

    Engram.Repo.query!(
      "UPDATE notes SET folder_ref_id = NULL WHERE vault_id = $1 AND kind = 'note' " <>
        "AND id = (SELECT id FROM notes WHERE vault_id = $1 AND kind = 'note' ORDER BY id LIMIT 1)",
      [Ecto.UUID.dump!(v.id)]
    )

    {notes, queries} = record_manifest(conn)
    assert Enum.sort(Enum.map(notes, & &1["path"])) == Enum.map(1..3, &"F#{&1}/n#{&1}.md")
    assert [_named, by_id] = QueryPlan.reading(queries, "notes")
    assert by_id =~ ~s("path_ciphertext")
  end

  # A drift row: its folder reference names folder Z while its stored path
  # is A/x.md. M serves the stored path.
  defp drift!(u, v) do
    Engram.ServiceConfig.put_override(:path_write_gate, false)
    put_note(u, v, "A/x.md")
    put_note(u, v, "Z/y.md")
    Engram.ServiceConfig.put_override(:path_write_gate, true)

    Engram.Repo.query!(
      "UPDATE notes d SET folder_ref_id = z.folder_ref_id FROM notes z " <>
        "WHERE d.vault_id = $1 AND z.vault_id = $1 AND d.id <> z.id AND d.kind = 'note' " <>
        "AND z.kind = 'note' AND d.created_at <= z.created_at " <>
        "AND d.id = (SELECT id FROM notes WHERE vault_id = $1 AND kind = 'note' ORDER BY id LIMIT 1)",
      [Ecto.UUID.dump!(v.id)]
    )
  end

  # Review of c0f403261, HIGH-1 (a): gate closed, the manifest is M's.
  @tag :mid_upgrade_shape
  test "with the write gate closed a drift row is served at its stored path", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    drift!(u, v)
    Engram.ServiceConfig.put_override(:path_write_gate, false)
    {notes, _} = record_manifest(conn)
    assert Enum.sort(Enum.map(notes, & &1["path"])) == ["A/x.md", "Z/y.md"]
  end

  # HIGH-1 (b): two notes at one derived path send the request to M's read.
  @tag :mid_upgrade_shape
  test "two notes at one derived path fall back to the full read", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    drift!(u, v)
    put_note(u, v, "Z/x.md")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {notes, _} = record_manifest(conn)
        assert Enum.sort(Enum.map(notes, & &1["path"])) == ["A/x.md", "Z/x.md", "Z/y.md"]
      end)

    assert log =~ "two notes at one derived path, full read"
  end

  # Staging row 9 (release N): a keyless note set the manifest's moved
  # latch, which `moved?/1` shares with the keyless probe, so the
  # attachment locations opened a second tenant transaction (12 round trips
  # against M's 9). Only a folder moved without a cascade moves an
  # attachment: a keyless note's vault answers in one transaction, 8 calls
  # (7 before release Q2 made the folder-op wire's folder rows a read of
  # every manifest; prod already read them, its `folder_ops` switch on).
  test "a vault holding a keyless note answers in one transaction, 8 calls", ctx do
    %{conn: conn, user: u, vault: v} = ctx
    {:ok, note} = put_note(u, v, "K/a.md")
    assert is_nil(Engram.Fixtures.raw_note!(note.id).path_hmac)
    warm_gate_cache!()

    {_, queries} = record_manifest(conn)

    # The manifest's transactions (auth's are the request's own): only the
    # snapshot one, which reads the notes, the attachments, the chains and
    # the folder rows.
    manifest =
      for t <- QueryRecorder.transactions(queries),
          Enum.any?(t, &(&1 =~ ~s(FROM "attachments") or &1 =~ ~s(FROM "notes"))),
          do: t

    assert [one] = manifest, inspect(manifest, pretty: true)
    # enter, change_seq, notes, attachments, chains, folder rows, exit: with
    # begin and commit, the budget's 8 calls plus the tenant exit
    # (QueryBudgetTest).
    assert length(one) == 7, Enum.join(one, "\n")
  end
end
