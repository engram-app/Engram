defmodule Engram.Analytics.PartitionFunctionTest do
  # async: false: swaps `analytics_events` for a partitioned copy inside the
  # sandbox transaction (DDL rolls back with it), which other tests must not
  # see.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Release
  alias Engram.Workers.{AnalyticsEventsPrune, AnalyticsPartitions}

  @fun "public.analytics_events_create_partitions"
  @raw AnalyticsEventsPrune.raw_events()

  defp make_parts(ahead, raw \\ @raw),
    do: Repo.query!("SELECT created, months_ahead FROM #{@fun}($1, $2)", [ahead, raw]).rows

  # Shape of prod after the swap: a range-partitioned parent whose legacy
  # partition is the old table, bound up to next month.
  defp partition_table! do
    Repo.query!("ALTER TABLE public.analytics_events RENAME TO analytics_events_legacy")

    Repo.query!(
      "CREATE TABLE public.analytics_events (LIKE public.analytics_events_legacy INCLUDING DEFAULTS) PARTITION BY RANGE (inserted_at)"
    )

    Repo.query!("""
    DO $$ BEGIN
      EXECUTE format(
        'ALTER TABLE public.analytics_events ATTACH PARTITION public.analytics_events_legacy FOR VALUES FROM (MINVALUE) TO (%L)',
        date_trunc('month', now()) + interval '1 month');
    END $$
    """)

    for t <- ~w(analytics_events analytics_events_legacy),
        do: Repo.query!("ALTER TABLE public.#{t} OWNER TO engram_analytics_owner")
  end

  defp month_leaves do
    Repo.query!("""
    SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
    WHERE i.inhparent = 'public.analytics_events'::regclass AND c.relname <> 'analytics_events_legacy'
    ORDER BY 1
    """).rows
    |> List.flatten()
  end

  defp migrator_membership do
    Repo.query!("""
    SELECT m.inherit_option, m.set_option FROM pg_auth_members m
    WHERE m.roleid = 'engram_analytics_owner'::regrole
      AND m.member = (SELECT oid FROM pg_roles WHERE rolname = current_user)
    """).rows
  end

  defp as_role(role, fun) do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL ROLE #{role}")
      Repo.rollback(fun.())
    end)
  end

  describe "role and grants" do
    test "owner role is NOLOGIN, can create in public, owns the function; EXECUTE only for maintenance" do
      assert [[false, true, "engram_analytics_owner"]] =
               Repo.query!("""
               SELECT r.rolcanlogin, has_schema_privilege(r.rolname, 'public', 'CREATE'),
                      pg_get_userbyid(p.proowner)
               FROM pg_roles r, pg_proc p
               WHERE r.rolname = 'engram_analytics_owner'
                 AND p.oid = 'public.analytics_events_create_partitions(integer, text[])'::regprocedure
               """).rows

      for {role, want} <- [{"engram_maintenance", true}, {"engram_app", false}, {"public", false}] do
        assert [[^want]] =
                 Repo.query!(
                   "SELECT has_function_privilege($1, 'public.analytics_events_create_partitions(integer, text[])', 'EXECUTE')",
                   [role]
                 ).rows,
               role
      end
    end

    # pg_has_role/3 is always true for the suite's superuser, so it cannot
    # prove the boot-critical grant. Drop the membership row the migration
    # made, then require prepare_database to put it back with INHERIT and SET.
    test "prepare_database is idempotent and grants the migrator INHERIT, SET" do
      Repo.query!("REVOKE engram_analytics_owner FROM CURRENT_USER")
      assert [] = migrator_membership()

      assert :ok = Release.do_prepare_database(Repo)
      assert :ok = Release.do_prepare_database(Repo)

      assert [[true, true]] = migrator_membership()
    end

    test "the app role is denied, the maintenance role may call it" do
      assert {:error, {:denied, msg}} =
               as_role("engram_app", fn ->
                 {:error, e} = Repo.query("SELECT * FROM #{@fun}(3, $1)", [@raw])
                 {:denied, Exception.message(e)}
               end)

      assert msg =~ "permission denied"

      assert {:error, [[0, -1]]} =
               as_role("engram_maintenance", fn ->
                 Repo.query!("SELECT * FROM #{@fun}(3, $1)", [@raw]).rows
               end)
    end

    # Prod's `public` was recreated by the PG18 wipe (`CREATE SCHEMA public`
    # plus grants to named roles only), so PUBLIC holds no USAGE there and every
    # role needs its own. A fresh test or staging database keeps the default
    # `=U`, which hid a missing owner grant: the function runs as the owner and
    # its first `to_regclass('public.analytics_events')` raised 42501 on every
    # prod run. Rebuild prod's ACL here, then require prepare_database to fix it.
    test "the maintenance role may call it when PUBLIC has no USAGE on public (prod's ACL)" do
      Repo.query!("REVOKE USAGE ON SCHEMA public FROM PUBLIC")
      Repo.query!("REVOKE USAGE ON SCHEMA public FROM engram_analytics_owner")

      assert :ok = Release.do_prepare_database(Repo)

      assert {:error, [[0, -1]]} =
               as_role("engram_maintenance", fn ->
                 Repo.query!("SELECT * FROM #{@fun}(3, $1)", [@raw]).rows
               end)

      partition_table!()

      assert {:error, [[3, 3]]} =
               as_role("engram_maintenance", fn ->
                 Repo.query!("SELECT * FROM #{@fun}(3, $1)", [@raw]).rows
               end)
    end
  end

  describe "create function" do
    test "does nothing while analytics_events is not partitioned" do
      assert [[0, -1]] = make_parts(3)
    end

    test "creates the months up to three ahead, once" do
      partition_table!()
      assert [[3, 3]] = make_parts(3)

      leaves = month_leaves()
      assert length(leaves) == 3
      assert Enum.all?(leaves, &String.starts_with?(&1, "analytics_events_y"))

      # Idempotent: a second run finds the months and creates nothing.
      assert [[0, 3]] = make_parts(3)
      assert month_leaves() == leaves
    end

    test "routes raw events to the month's raw leaf and others to the kept leaf" do
      partition_table!()
      make_parts(3)

      [month | _] = month_leaves()

      next =
        Repo.query!("SELECT date_trunc('month', now()) + interval '1 month' + interval '3 days'").rows
        |> hd()
        |> hd()

      Repo.query!(
        "INSERT INTO public.analytics_events (event, inserted_at) VALUES ('mcp_tool_called', $1), ('note_created', $1)",
        [next]
      )

      assert [["mcp_tool_called"]] =
               Repo.query!("SELECT event FROM public.#{month}_raw").rows

      assert [["note_created"]] = Repo.query!("SELECT event FROM public.#{month}_kept").rows
    end

    test "rejects bad input" do
      partition_table!()

      for {ahead, raw} <- [
            {0, @raw},
            {13, @raw},
            {nil, @raw},
            {3, []},
            {3, ["Bad Name"]},
            {3, ["x'); DROP TABLE users; --"]},
            {3, [String.duplicate("a", 64)]}
          ] do
        assert_raise Postgrex.Error, ~r/ahead|raw_events|event name/, fn ->
          Repo.transaction(fn -> make_parts(ahead, raw) end)
        end
      end
    end

    test "ignores a temp table and a public.format overload planted by the caller" do
      partition_table!()

      Repo.query!("CREATE TEMP TABLE analytics_events (id int)")

      Repo.query!("""
      CREATE FUNCTION public.format(text, text, text) RETURNS text LANGUAGE plpgsql
      AS $$ BEGIN RAISE EXCEPTION 'shadowed format ran'; END $$
      """)

      Repo.query!("SET LOCAL search_path = pg_temp, public")
      assert [[3, 3]] = make_parts(3)
    end
  end

  describe "worker" do
    test "creates ahead and is a no-op while unpartitioned" do
      assert :ok = perform_job(AnalyticsPartitions, %{})
      assert {:ok, 0, -1} = AnalyticsPartitions.run()

      partition_table!()
      assert {:ok, 3, 3} = AnalyticsPartitions.run()
      assert :ok = perform_job(AnalyticsPartitions, %{})
      assert length(month_leaves()) == 3
    end
  end
end
