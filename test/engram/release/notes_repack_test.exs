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

  test "need_bytes is 1.5 x the estimate with a 3 GiB floor" do
    assert NotesRepack.need_bytes(0) == 3 * @gib
    assert NotesRepack.need_bytes(2 * @gib) == 3 * @gib
    assert NotesRepack.need_bytes(4 * @gib) == 6 * @gib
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
    test "aborts under max(3 GiB, 1.5 x estimate), touches nothing, restores FORCE" do
      log =
        capture_log(fn ->
          assert {:error, {:low_disk, free, need}} =
                   run(flags: @on, free_bytes: free({:ok, 2 * @gib}), pg_repack: "/nonexistent")

          assert free == 2 * @gib
          assert need >= 3 * @gib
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

    test "enough free storage passes it (the next gate, the client version, stops this run)" do
      capture_log(fn ->
        assert {:error, {:version_mismatch, _, _}} =
                 run(flags: @on, free_bytes: free({:ok, 100 * @gib}), pg_repack: "/nonexistent")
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

  # The real client, end to end (verify.yml `pg-repack`): committed notes
  # with TOAST residue of a dropped column, as in prod.
  @tag :pg_repack
  @tag timeout: 300_000
  test "a real run rewrites notes once, keeps every row and frees dropped-column TOAST" do
    {user, vault} =
      unboxed(fn ->
        {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
        vault = Engram.Fixtures.insert_vault!(user, "Repack")
        entries = for i <- 1..200, do: %{path: "n#{i}.md", content: "note #{i}\n"}
        _ = Engram.Fixtures.insert_notes!(user, vault, entries)

        # ~4 KB of random (incompressible, so out-of-line) bytes per row in a
        # column that is then dropped: the prod residue's shape.
        Repo.query!("ALTER TABLE notes ADD COLUMN repack_junk bytea")

        Repo.query!(
          "UPDATE notes SET repack_junk = decode((SELECT string_agg(md5(random()::text || g::text || notes.id::text), '') " <>
            "FROM generate_series(1, 128) g), 'hex')"
        )

        Repo.query!("ALTER TABLE notes DROP COLUMN repack_junk")
        {user, vault}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete!(vault, skip_tenant_check: true)
        Repo.delete!(user, skip_tenant_check: true)
      end)
    end)

    snapshot = fn ->
      unboxed(fn ->
        %{rows: [row]} =
          Repo.query!("""
          SELECT (SELECT count(*) FROM notes),
                 (SELECT md5(string_agg(n::text, '|' ORDER BY n.id)) FROM notes n),
                 c.relfilenode, c.relrowsecurity, c.relforcerowsecurity,
                 pg_total_relation_size(c.reltoastrelid),
                 (SELECT string_agg(polname, ',' ORDER BY polname) FROM pg_policy WHERE polrelid = c.oid)
          FROM pg_class c WHERE c.oid = 'public.notes'::regclass
          """)

        row
      end)
    end

    [count, sum, node, rls, force, toast, policies] = snapshot.()
    assert count >= 200

    capture_log(fn ->
      assert run(flags: @on, free_bytes: free({:ok, 100 * @gib}), watch_ms: 1_000) == :done
    end)

    [count2, sum2, node2, rls2, force2, toast2, policies2] = snapshot.()
    assert {count2, sum2} == {count, sum}
    assert node2 != node
    assert {rls2, force2, policies2} == {rls, force, policies}
    assert rls2 and force2
    assert toast2 < div(toast, 4)
    assert ledger() == true
    refute extension?()
    assert run(flags: @on, free_bytes: free({:ok, 100 * @gib})) == :skipped
  end
end
