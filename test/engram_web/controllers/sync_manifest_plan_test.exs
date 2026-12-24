defmodule EngramWeb.SyncManifestPlanTest do
  # Guard: the sync manifest reads `crdt_head` from an index only, and the
  # attachment usage sum reads an index only.
  #
  # Prod 2026-11-02 (engram_app, RLS set), a 40k-note vault: the notes half
  # read every notes heap row (40k buffers, all cached, 78 ms) and hash-joined
  # every note_bodies heap row of the user for `crdt_head` (40k buffers, 8k
  # disk reads, 604 ms): 839 ms in all. The per-user usage sum read 2,307
  # attachments heap pages (10 ms, 203k calls in 5 days). The notes and
  # attachments heap reads stay: no index carries the uncapped
  # `path_ciphertext` (a btree entry over ~2.7 KB would refuse the write).
  #
  # The plan asserted is the generic one with seq scans off
  # (`Engram.QueryPlan`): the question is whether the covering indexes
  # answer every column, so no heap page is read for an all-visible row.
  # Not async: the test rebuilds three tables' indexes and writes their
  # `pg_class` statistics (both rolled back with the sandbox).
  use EngramWeb.ConnCase, async: false

  alias Engram.Attachments
  alias Engram.QueryPlan
  alias Engram.QueryRecorder

  @tables ~w(notes note_bodies attachments)

  setup %{conn: conn} = ctx do
    # Names off is a self-host before release P's drop, on its indexes.
    if ctx[:names_off] do
      :ok = Engram.Fixtures.keyed_paths!()
      :ok = Engram.Fixtures.names_off!()
    end

    user = insert(:user)
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    {:ok, _} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "A.md", "content" => "a"}, actor: "api")

    Engram.Fixtures.insert_built!(build_list(300, :note, user: user, vault: vault))
    big = build_list(300, :attachment, user: user, vault: vault)
    # A second vault, so the usage sum's `user_id` prefix spans vaults.
    other = insert(:vault, user: user)
    small = build_list(50, :attachment, user: user, vault: other)
    Engram.Fixtures.insert_built!(big ++ small)

    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  defp statements(fun, table) do
    {_, queries} = QueryRecorder.record(fun)
    QueryPlan.reading(queries, table)
  end

  # The decoy rows carry random path ciphertext and no name, so the render
  # after the read raises (named reads refuse them, stored-path reads fail to
  # decrypt); only the statement the read sent is wanted here.
  defp manifest(conn) do
    refused =
      if Engram.Notes.Location.on?(),
        do: {EngramWeb.ManifestIncompleteError, ~r/a live note has no path/},
        else: {RuntimeError, ~r/path decrypt failed/}

    fn ->
      assert_raise elem(refused, 0), elem(refused, 1), fn -> get(conn, "/api/sync/manifest") end
    end
  end

  # Statistics as prod has them (`QueryPlan.vacuumed!/1`): a sandbox rolls
  # its rows back, so an index carries every earlier test's dead entries
  # until a vacuum (64 pages for 300 rows here), which only a rebuild
  # drops; and a sandbox cannot VACUUM, so with no all-visible page every
  # index-only scan is costed as a heap fetch per row. Prod's cold rows are
  # all-visible.
  defp plan(sql, tenant \\ nil) do
    QueryPlan.vacuumed!(@tables)

    if tenant,
      do:
        Engram.Repo.with_tenant!(tenant, fn -> QueryPlan.generic_plan(sql, bitmapscan: false) end),
      else: QueryPlan.generic_plan(sql, bitmapscan: false)
  end

  defp manifest_notes_sql(conn) do
    # The first such statement, whatever follows it.
    [sql | _] =
      for sql <- statements(manifest(conn), "notes"), sql =~ ~s|uuid_send(n0."id")|, do: sql

    sql
  end

  test "the manifest reads crdt_head index-only from note_bodies", %{conn: conn} do
    plan = plan(manifest_notes_sql(conn))
    assert plan =~ "Index Only Scan using note_bodies_user_note_head", plan
  end

  # Prod 2026-11-03, the same 40k-note vault cold: the notes side read 9.3k
  # heap pages (5.5 s at ~0.56 ms a read), about 5 rows a page. Under the
  # tenant's generic plan (what a 6th or later call may run) the notes side
  # is an index-only scan of `notes_manifest`, about 1.4k leaf pages for that
  # vault. Rows whose path ciphertext is too long for a btree entry come from
  # `notes_manifest_long_path`; the no-body head fallback probes `notes_pkey`
  # per row. No other notes index and no heap scan of the vault.
  # With names off (the `note_name` ledger
  # not done) the manifest reads stored paths as before release N.
  @tag :names_off
  test "the manifest's notes side is index-only on notes_manifest under a tenant", ctx do
    plan = plan(manifest_notes_sql(ctx.conn), ctx.user.id)
    assert plan =~ "Index Only Scan using notes_manifest on notes", plan

    # Release M: the vault's probe (`Location.moved_column/1`,
    # `WalkSql.named/0`) also reads the vault's FIRST `notes_path_live`
    # entry (a note with no stored path?), backward, one entry.
    refute plan =~
             ~r/Scan(?: Backward)? using (?!notes_manifest(?:_long_path)?\b|notes_pkey\b|notes_path_live\b)\S+ on notes\b/,
           plan

    refute plan =~ ~r/Index Scan using notes_path_live/, plan

    refute plan =~ ~r/(Seq|Bitmap Heap) Scan on notes\b/, plan

    # Index-only skips the heap only for all-visible pages: notes vacuums
    # often enough to keep its visibility map set.
    %{rows: [[opts]]} =
      Engram.Repo.query!("SELECT reloptions FROM pg_class WHERE oid = 'notes'::regclass")

    assert "autovacuum_vacuum_scale_factor=0.05" in opts
    assert "autovacuum_vacuum_insert_scale_factor=0.02" in opts
  end

  # Release N, names on (prod): ONE read of every stamped live note with
  # its location columns, index-only on `notes_manifest_name` under the
  # tenant, custom and generic. Release M read the stored paths here and the
  # location columns again in a heap read of the vault (prod 0.99.0: +33.5
  # ms mean). The stored path is read later only for rows the derived rule
  # cannot serve, by id.
  test "the manifest's notes side is index-only on notes_manifest_name under RLS", ctx do
    # The named read runs only with release N's write gate open.
    :ok = Engram.KeylessNotes.install_shape!()
    :ok = Engram.ServiceConfig.put_override(:path_write_gate, true)
    # The decoy rows' missing names refuse the render; only the read is
    # wanted.
    {_, queries} =
      QueryRecorder.record(fn ->
        try do
          get(ctx.conn, "/api/sync/manifest")
        rescue
          EngramWeb.ManifestIncompleteError -> :decoys
        end
      end)

    me = self()

    # The named read (the decoys' missing stamps then refuse the manifest).
    [%{sql: sql, params: params} | _] =
      for %{sql: sql, pid: ^me} = q <- queries, sql =~ ~s|uuid_send(n0."id")|, do: q

    refute sql =~ "path_ciphertext", sql

    QueryPlan.vacuumed!(@tables)

    # `notes c` is the completeness count (`live__`), index-only and bound
    # on the vault (EngramWeb.ManifestLocationFoldTest).
    for {kind, full} <- QueryPlan.rls_plans(ctx.user.id, sql, params, bitmapscan: false) do
      # The generic plan keeps the keyless probe of a vault whose stored path
      # keys are still an address, and never runs it.
      plan = QueryPlan.executed(full)
      assert plan =~ "Index Only Scan using notes_manifest_name on notes", "#{kind}:\n#{plan}"
      refute plan =~ ~r/(Seq|Bitmap Heap) Scan on notes n\d/, "#{kind}:\n#{plan}"

      refute plan =~
               ~r/Scan(?: Backward)? using (?!notes_manifest_name\b|notes_pkey\b|notes_path_live\b)\S+ on notes (?!c\b)/,
             "#{kind}:\n#{plan}"
    end
  end

  # The two halves split on `octet_length(path_ciphertext) <= 2000`: a
  # 2,000-byte ciphertext is in the index half, 2,001 bytes and a NULL in
  # the heap half. Each comes back exactly once from the statement the
  # manifest sends (run here as recorded, under the tenant: the render
  # cannot decrypt these rows).
  @tag :names_off
  test "paths at 2,000 and 2,001 bytes and a NULL path each come back once", ctx do
    %{user: user, vault: vault} = ctx

    edge =
      for ct <- [:crypto.strong_rand_bytes(2000), :crypto.strong_rand_bytes(2001), nil],
          do: insert(:note, user: user, vault: vault, path_ciphertext: ct).id

    # Random ciphertext fails the decrypt and a NULL one the native call.
    # No app write leaves a note's path NULL (`Note.changeset` requires it;
    # every bulk path write stores an `Envelope.encrypt` result), but no
    # constraint forbids it either (`notes_kind_shape_check` covers
    # `path_hmac` only), so the SQL halves must still cover NULL. If a
    # `path_ciphertext IS NOT NULL` CHECK lands for notes, drop the NULL row.
    {_, queries} =
      QueryRecorder.record(fn ->
        try do
          get(ctx.conn, "/api/sync/manifest")
          flunk("the manifest rendered undecryptable paths")
        rescue
          e in [RuntimeError, ArgumentError] -> e
        end
      end)

    me = self()

    [%{sql: sql, params: params}] =
      for %{pid: ^me, sql: sql} = q <- queries, sql =~ ~s|uuid_send(n0."id")|, do: q

    assert sql =~ "UNION ALL"

    %{rows: rows, columns: cols} =
      Engram.Repo.with_tenant!(user.id, fn -> Engram.Repo.query!(sql, params) end)

    at = Enum.find_index(cols, &(&1 == "id"))
    counts = rows |> Enum.map(&Ecto.UUID.load!(Enum.at(&1, at))) |> Enum.frequencies()

    for id <- edge, do: assert(counts[id] == 1, "#{id}: #{inspect(counts[id])}")
    assert Enum.all?(counts, fn {_, n} -> n == 1 end)
  end

  test "the per-user attachment usage sum is index-only", %{user: user} do
    [sql] = statements(fn -> {:ok, _} = Attachments.storage_usage(user) end, "attachments")
    assert plan(sql) =~ "Index Only Scan using attachments_user_live_size"
  end
end
