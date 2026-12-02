defmodule Engram.Release.NotesRepackTest do
  @moduledoc """
  `Engram.Release.NotesRepack`: the one-off `pg_repack` of `notes`. Runs
  unboxed (its DDL commits), so each test leaves `notes` FORCE'd, without
  the extension and without a ledger row.

  The real client run is tagged `:pg_repack` (excluded unless
  PG_REPACK_TESTS=1): neither CI's Postgres nor the dev box has the
  extension or the binary.
  """
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Release.NotesRepack
  alias Engram.Repo

  @gib 1024 * 1024 * 1024

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp clean! do
    unboxed(fn ->
      Repo.query!("DELETE FROM data_migrations WHERE name = $1", [NotesRepack.name()])
      Repo.query!("ALTER TABLE notes FORCE ROW LEVEL SECURITY")
    end)

    Engram.DataMigrations.reset_cache()
  end

  setup do
    clean!()
    on_exit(&clean!/0)
    :ok
  end

  defp run(opts), do: unboxed(fn -> NotesRepack.run(Repo, opts) end)

  # nil (no row) or completed?
  defp ledger do
    unboxed(fn ->
      case Repo.query!(
             "SELECT completed_at IS NOT NULL FROM data_migrations WHERE name = $1",
             [NotesRepack.name()]
           ).rows do
        [] -> nil
        [[done]] -> done
      end
    end)
  end

  defp forced? do
    unboxed(fn ->
      %{rows: [[f]]} =
        Repo.query!(
          "SELECT relforcerowsecurity FROM pg_class WHERE oid = 'public.notes'::regclass"
        )

      f
    end)
  end

  defp extension? do
    unboxed(fn ->
      Repo.query!("SELECT 1 FROM pg_extension WHERE extname = 'pg_repack'").rows != []
    end)
  end

  defp free(bytes) do
    test = self()

    fn ->
      send(test, :free_read)
      bytes
    end
  end

  @on %{notes_repack: true}

  # 4 KB of random bytes from the row id: out of line, not compressible.
  @random_4k "decode((SELECT string_agg(md5(random()::text || g::text || id::text), '') " <>
               "FROM generate_series(1, 128) g), 'hex')"

  defp gib(x), do: trunc(x * @gib)

  test "need_bytes is 1.2 x the worst-case peak (copy + its WAL) with a 4.5 GiB floor" do
    assert NotesRepack.min_free_bytes() == div(9 * @gib, 2)
    assert NotesRepack.peak_bytes(1_000) == 2_150
    assert NotesRepack.need_bytes(0) == NotesRepack.min_free_bytes()
    # prod's ~1.8 GB estimate: the floor binds.
    assert NotesRepack.need_bytes(1_800_000_000) == NotesRepack.min_free_bytes()
    assert NotesRepack.need_bytes(4 * @gib) == div(4 * @gib * 215 * 12, 100 * 10)
  end

  test "min_datapoint takes the smallest Minimum, and none is an error" do
    xml = """
    <GetMetricStatisticsResponse><GetMetricStatisticsResult><Datapoints>
    <member><Minimum>6.1E9</Minimum></member>
    <member><Minimum>5712345678.0</Minimum></member>
    </Datapoints></GetMetricStatisticsResult></GetMetricStatisticsResponse>
    """

    assert NotesRepack.min_datapoint(xml) == {:ok, 5_712_345_678}

    assert NotesRepack.min_datapoint("<r><Datapoints></Datapoints></r>") ==
             {:error, :no_datapoints}
  end

  test "the client gets the repo's login through libpq env, never argv" do
    env =
      NotesRepack.pg_env(
        hostname: "db",
        port: 5432,
        username: "u",
        password: "p",
        database: "d",
        ssl: [verify: :verify_peer]
      )
      |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)

    assert env["PGPASSWORD"] == "p"
    assert env["PGSSLMODE"] == "verify-full"
    assert env["PGOPTIONS"] == "-c row_security=off"
  end

  describe "the flag" do
    test "absent or false does nothing" do
      for flags <- [%{}, %{notes_repack: false}] do
        assert run(flags: flags, free_bytes: free({:ok, 100 * @gib}), pg_repack: "/nonexistent") ==
                 :disabled

        refute_received :free_read
      end

      assert ledger() == nil
      assert forced?()
      refute extension?()
    end
  end

  describe "the disk pre-check" do
    test "4.4 GiB free aborts (the 4.5 GiB floor), touches nothing, restores FORCE" do
      log =
        capture_log(fn ->
          assert {:error, {:low_disk, free, need}} =
                   run(flags: @on, free_bytes: free({:ok, gib(4.4)}), pg_repack: "/nonexistent")

          assert free == gib(4.4)
          assert need == NotesRepack.min_free_bytes()
        end)

      assert log =~
               ~r/\[error\].*notes_repack aborted reason=low_disk free_bytes=\d+ need_bytes=\d+/

      assert_received :free_read
      assert ledger() == nil
      assert forced?()
      refute extension?()
    end

    test "unknown free storage is an abort, never a guess" do
      capture_log(fn ->
        assert run(
                 flags: @on,
                 free_bytes: free({:error, :no_datapoints}),
                 pg_repack: "/nonexistent"
               ) ==
                 {:error, :no_datapoints}
      end)

      assert ledger() == nil
      assert forced?()
    end

    test "4.6 GiB free passes it (the next gate, the client version, stops this run)" do
      capture_log(fn ->
        assert {:error, {:version_mismatch, _, _}} =
                 run(flags: @on, free_bytes: free({:ok, gib(4.6)}), pg_repack: "/nonexistent")
      end)

      assert ledger() == nil
      assert forced?()
    end
  end

  describe "the ledger" do
    test "a done run never runs again" do
      unboxed(fn -> Engram.DataMigrations.mark_done(NotesRepack.name(), NotesRepack.version()) end)

      assert run(flags: @on, free_bytes: free({:ok, 100 * @gib}), pg_repack: "/nonexistent") ==
               :skipped

      refute_received :free_read
    end
  end

  test "recovery puts FORCE back even with the flag off" do
    unboxed(fn -> Repo.query!("ALTER TABLE notes NO FORCE ROW LEVEL SECURITY") end)
    refute forced?()

    capture_log(fn -> assert run(flags: %{}) == :disabled end)

    assert forced?()
  end

  defp no_force!,
    do: unboxed(fn -> Repo.query!("ALTER TABLE notes NO FORCE ROW LEVEL SECURITY") end)

  # Another session holding the run's advisory lock, like a live run.
  defp hold_run_lock! do
    test = self()

    holder =
      spawn(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.checkout(fn ->
            Repo.query!("SELECT pg_advisory_lock($1)", [NotesRepack.lock_key()])
            send(test, :locked)

            receive do
              :release -> Repo.query!("SELECT pg_advisory_unlock($1)", [NotesRepack.lock_key()])
            end
          end)
        end)

        send(test, :released)
      end)

    assert_receive :locked, 5_000

    on_exit(fn ->
      send(holder, :release)
    end)

    holder
  end

  describe "the boot check (ensure_forced/1)" do
    test "FORCE off and no run: restores it and logs an error" do
      no_force!()

      log =
        capture_log(fn ->
          assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :restored
        end)

      assert forced?()

      assert log =~
               ~r/\[error\].*notes_repack boot check found notes FORCE ROW LEVEL SECURITY off/
    end

    test "FORCE off while a run holds the lock: leaves it alone" do
      no_force!()
      holder = hold_run_lock!()

      log =
        capture_log(fn -> assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :busy end)

      refute forced?()
      refute log =~ "[error]"
      send(holder, :release)
      assert_receive :released, 5_000
    end

    test "FORCE on: nothing to do" do
      log =
        capture_log(fn -> assert unboxed(fn -> NotesRepack.ensure_forced(Repo) end) == :ok end)

      assert forced?()
      refute log =~ "[error]"
    end
  end

  # The real client, end to end (verify.yml `pg-repack`): two tenants'
  # committed notes with TOAST residue of a dropped column, as in prod, and a
  # writer running inserts, TOASTed updates and deletes across both tenants
  # for the whole run. Ground truth: every write commits together with its
  # row's md5 in `repack_truth`, a plain table the repack never touches, so
  # after the swap `notes` must hash exactly as the truth does.
  @tag :pg_repack
  @tag timeout: 600_000
  test "a real run under concurrent writes keeps every committed write and frees dropped-column TOAST" do
    owners =
      unboxed(fn ->
        owners =
          for t <- 1..2 do
            {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
            vault = Engram.Fixtures.insert_vault!(user, "Repack #{t}")
            entries = for i <- 1..1_000, do: %{path: "s#{i}.md", content: "seed #{i}\n"}
            ids = Engram.Fixtures.insert_notes!(user, vault, entries)
            %{user: user, vault: vault, hot: Enum.take(ids, 20), doomed: Enum.drop(ids, 20)}
          end

        # ~4 KB of random (incompressible, so out-of-line) bytes per row in a
        # column that is then dropped: the prod residue's shape.
        Repo.query!("ALTER TABLE notes ADD COLUMN repack_junk bytea")
        Repo.query!("UPDATE notes SET repack_junk = #{@random_4k}")
        Repo.query!("ALTER TABLE notes DROP COLUMN repack_junk")

        Repo.query!("CREATE TABLE repack_truth (id uuid PRIMARY KEY, h text NOT NULL)")
        Repo.query!("INSERT INTO repack_truth SELECT id, md5(n::text) FROM notes n")
        owners
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!("DROP TABLE IF EXISTS repack_truth")

        for %{user: user, vault: vault} <- owners do
          Repo.delete!(vault, skip_tenant_check: true)
          Repo.delete!(user, skip_tenant_check: true)
        end
      end)
    end)

    [node, rls, force, toast, policies] = catalog()

    writer = start_writer(owners)
    started = System.monotonic_time(:millisecond)

    capture_log(fn ->
      assert run(flags: @on, free_bytes: free({:ok, 100 * @gib}), watch_ms: 1_000) == :done
    end)

    finished = System.monotonic_time(:millisecond)
    send(writer, :stop)
    assert_receive {:writer_done, ops, errors}, 30_000

    assert errors == []
    # Writes landed during the run, of every kind and for both tenants.
    during = Enum.filter(ops, fn {_, _, at, _} -> at >= started and at <= finished end)
    assert MapSet.new(during, &elem(&1, 0)) == MapSet.new([:insert, :update, :delete])
    assert MapSet.new(during, &elem(&1, 1)) == MapSet.new([0, 1])
    # No write blocked for more than 5 s (the lock_timeout steps, the swap).
    assert Enum.max(Enum.map(ops, &elem(&1, 3))) < 5_000

    # Every committed write is present after the swap, and nothing else.
    unboxed(fn ->
      %{rows: [truth]} =
        Repo.query!(
          "SELECT count(*), md5(string_agg(id::text || h, '|' ORDER BY id)) FROM repack_truth"
        )

      %{rows: [actual]} =
        Repo.query!(
          "SELECT count(*), md5(string_agg(id::text || md5(n::text), '|' ORDER BY id)) FROM notes n"
        )

      assert actual == truth
    end)

    [node2, rls2, force2, toast2, policies2] = catalog()
    assert node2 != node
    assert {rls2, force2, policies2} == {rls, force, policies}
    assert rls2 and force2
    assert toast2 < div(toast, 4)
    assert ledger() == true
    refute extension?()
    assert run(flags: @on, free_bytes: free({:ok, 100 * @gib})) == :skipped
  end

  defp catalog do
    unboxed(fn ->
      %{rows: [row]} =
        Repo.query!("""
        SELECT c.relfilenode, c.relrowsecurity, c.relforcerowsecurity,
               pg_total_relation_size(c.reltoastrelid),
               (SELECT string_agg(polname, ',' ORDER BY polname) FROM pg_policy WHERE polrelid = c.oid)
        FROM pg_class c WHERE c.oid = 'public.notes'::regclass
        """)

      row
    end)
  end

  # Round-robin over the tenants: insert a note, rewrite a hot note's title
  # with 4 KB (TOASTed), delete a seeded note. Each op commits with its truth
  # row. Reports `{kind, tenant, at_ms, took_ms}` per committed op.
  defp start_writer(owners) do
    test = self()

    spawn_link(fn ->
      done = write_loop(%{owners: List.to_tuple(owners), i: 0, ops: [], errors: []})
      send(test, {:writer_done, done.ops, done.errors})
    end)
  end

  defp write_loop(state) do
    receive do
      :stop -> state
    after
      0 ->
        t = rem(state.i, 2)
        kind = Enum.at([:insert, :update, :delete], rem(div(state.i, 2), 3))
        owner = elem(state.owners, t)
        t0 = System.monotonic_time(:millisecond)

        result =
          try do
            unboxed(fn -> Repo.transaction(fn -> write(kind, owner, state.i) end) end)
          rescue
            e -> {:error, Exception.message(e)}
          end

        t1 = System.monotonic_time(:millisecond)

        state =
          case result do
            {:ok, owner} ->
              %{
                state
                | owners: put_elem(state.owners, t, owner),
                  ops: [{kind, t, t1, t1 - t0} | state.ops]
              }

            error ->
              %{state | errors: [{kind, error} | state.errors]}
          end

        write_loop(%{state | i: state.i + 1})
    end
  end

  defp write(:insert, owner, i) do
    note =
      Engram.Fixtures.insert_note!(owner.user, owner.vault, %{
        path: "w#{i}.md",
        content: "w #{i}\n"
      })

    truth!(note.id)
    owner
  end

  defp write(:update, owner, i) do
    id = Enum.at(owner.hot, rem(i, length(owner.hot)))
    Repo.query!("UPDATE notes SET title_ciphertext = #{@random_4k} WHERE id = $1", [uuid(id)])
    truth!(id)
    owner
  end

  defp write(:delete, %{doomed: [id | rest]} = owner, _i) do
    Repo.query!("DELETE FROM notes WHERE id = $1", [uuid(id)])
    Repo.query!("DELETE FROM repack_truth WHERE id = $1", [uuid(id)])
    %{owner | doomed: rest}
  end

  defp truth!(id) do
    Repo.query!(
      "INSERT INTO repack_truth SELECT id, md5(n::text) FROM notes n WHERE id = $1 " <>
        "ON CONFLICT (id) DO UPDATE SET h = EXCLUDED.h",
      [uuid(id)]
    )
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)
end
