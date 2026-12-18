defmodule Engram.Repo.Migrations.AnalyticsEventsPartitionFunctionExpand do
  use Ecto.Migration

  # phase/expand: analytics partitions P1a (docs/superpowers/specs/
  # 2026-12-16-analytics-events-partitioning-design.md, section 4). Adds the
  # function that creates monthly partitions ahead of time. Nothing calls it
  # until the table is partitioned (P2), and while `public.analytics_events` is
  # an ordinary table it returns (0, -1) and touches nothing.
  #
  # SECURITY BOUNDARY. SECURITY DEFINER, owned by `engram_analytics_owner`
  # (which owns only analytics tables), EXECUTE for `engram_maintenance` alone.
  # `search_path = ''` and `TimeZone = 'UTC'`: every relation is `public.<x>`,
  # every function `pg_catalog.<f>`. Not `pg_catalog, public`: without `pg_temp`
  # last, a caller's temp table would shadow `analytics_events`, and on a
  # writable `public` a caller-made `public.format(...)` overload would run as
  # the owner. Partitions are read through `pg_inherits`, never by name.
  # `CREATE TABLE` has no IF NOT EXISTS: a pre-planted table of the same name
  # fails the run loudly instead of being attached.
  #
  # The role is also created in `Engram.Release.do_prepare_database/1`; both
  # create it if missing (n1-compat, as engram_key_lookup).

  @function """
  CREATE OR REPLACE FUNCTION public.analytics_events_create_partitions(ahead integer, raw_events text[])
  RETURNS TABLE (created integer, months_ahead integer)
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ''
  SET "TimeZone" = 'UTC'
  AS $fn$
  DECLARE
    ev text;
    parent oid;
    top timestamptz;
    cur timestamptz;
    target timestamptz;
    m timestamptz;
    nxt timestamptz;
    month_tbl text;
    raw_list text;
    n integer := 0;
    ahead_n integer;
  BEGIN
    IF ahead IS NULL OR ahead OPERATOR(pg_catalog.<) 1 OR ahead OPERATOR(pg_catalog.>) 12 THEN
      RAISE EXCEPTION 'ahead must be between 1 and 12' USING ERRCODE = '22023';
    END IF;
    IF raw_events IS NULL OR pg_catalog.cardinality(raw_events) OPERATOR(pg_catalog.<) 1 THEN
      RAISE EXCEPTION 'raw_events must be a non-empty array' USING ERRCODE = '22023';
    END IF;
    FOREACH ev IN ARRAY raw_events LOOP
      IF ev IS NULL OR ev OPERATOR(pg_catalog.!~) '^[a-z][a-z0-9_]{0,62}$' THEN
        RAISE EXCEPTION 'invalid event name' USING ERRCODE = '22023';
      END IF;
    END LOOP;

    parent := pg_catalog.to_regclass('public.analytics_events');
    IF parent IS NULL OR NOT EXISTS (
         SELECT 1 FROM pg_catalog.pg_class c WHERE c.oid OPERATOR(pg_catalog.=) parent AND c.relkind OPERATOR(pg_catalog.=) 'p') THEN
      RETURN QUERY SELECT 0, -1;
      RETURN;
    END IF;

    -- Newest upper bound among the parent's range partitions (the legacy
    -- table's, until the first month exists).
    SELECT pg_catalog.max((pg_catalog.substring(pg_catalog.pg_get_expr(c.relpartbound, c.oid),
             'TO \\(''([^'']+)''\\)'))::timestamptz)
      INTO top
      FROM pg_catalog.pg_inherits i
      JOIN pg_catalog.pg_class c ON c.oid OPERATOR(pg_catalog.=) i.inhrelid
     WHERE i.inhparent OPERATOR(pg_catalog.=) parent;
    IF top IS NULL THEN
      RAISE EXCEPTION 'analytics_events has no range partition to extend' USING ERRCODE = '55000';
    END IF;

    cur := pg_catalog.date_trunc('month', pg_catalog.now());
    target := cur OPERATOR(pg_catalog.+) pg_catalog.make_interval(months => ahead);

    SELECT pg_catalog.string_agg(pg_catalog.quote_literal(e), ', ' ORDER BY e)
      INTO raw_list FROM pg_catalog.unnest(raw_events) AS e;

    m := top;
    WHILE m OPERATOR(pg_catalog.<=) target LOOP
      nxt := m OPERATOR(pg_catalog.+) pg_catalog.make_interval(months => 1);
      month_tbl := 'analytics_events_y' OPERATOR(pg_catalog.||) pg_catalog.to_char(m, 'YYYY')
                   OPERATOR(pg_catalog.||) 'm' OPERATOR(pg_catalog.||) pg_catalog.to_char(m, 'MM');

      EXECUTE pg_catalog.format(
        'CREATE TABLE public.%I (LIKE public.analytics_events INCLUDING DEFAULTS) PARTITION BY LIST (event)',
        month_tbl);
      EXECUTE pg_catalog.format('CREATE TABLE public.%I (LIKE public.analytics_events INCLUDING DEFAULTS)',
        month_tbl OPERATOR(pg_catalog.||) '_raw');
      EXECUTE pg_catalog.format('CREATE TABLE public.%I (LIKE public.analytics_events INCLUDING DEFAULTS)',
        month_tbl OPERATOR(pg_catalog.||) '_kept');
      EXECUTE pg_catalog.format('ALTER TABLE public.%I ATTACH PARTITION public.%I FOR VALUES IN (%s)',
        month_tbl, month_tbl OPERATOR(pg_catalog.||) '_raw', raw_list);
      EXECUTE pg_catalog.format('ALTER TABLE public.%I ATTACH PARTITION public.%I DEFAULT',
        month_tbl, month_tbl OPERATOR(pg_catalog.||) '_kept');
      -- ATTACH takes SHARE UPDATE EXCLUSIVE on the parent: inserts never wait.
      EXECUTE pg_catalog.format(
        'ALTER TABLE public.analytics_events ATTACH PARTITION public.%I FOR VALUES FROM (%L) TO (%L)',
        month_tbl, m, nxt);

      n := n OPERATOR(pg_catalog.+) 1;
      m := nxt;
    END LOOP;

    -- `m` is now the first month with no partition: months_ahead counts the
    -- whole months after the current one that exist.
    ahead_n := (pg_catalog.date_part('year', m)::integer OPERATOR(pg_catalog.*) 12 OPERATOR(pg_catalog.+) pg_catalog.date_part('month', m)::integer)
      OPERATOR(pg_catalog.-)
      (pg_catalog.date_part('year', cur)::integer OPERATOR(pg_catalog.*) 12 OPERATOR(pg_catalog.+) pg_catalog.date_part('month', cur)::integer)
      OPERATOR(pg_catalog.-) 1;
    IF ahead_n OPERATOR(pg_catalog.<) 0 THEN ahead_n := 0; END IF;
    RETURN QUERY SELECT n, ahead_n;
  END
  $fn$;
  """

  def up do
    execute """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_analytics_owner') THEN
        CREATE ROLE engram_analytics_owner NOLOGIN;
      END IF;
    END
    $$;
    """

    execute "GRANT CREATE ON SCHEMA public TO engram_analytics_owner"
    execute "GRANT engram_analytics_owner TO CURRENT_USER WITH INHERIT TRUE, SET TRUE"

    execute @function

    execute "ALTER FUNCTION public.analytics_events_create_partitions(integer, text[]) OWNER TO engram_analytics_owner"

    # The REVOKE and the GRANT belong to the same transaction as the CREATE:
    # the function never exists with PUBLIC execute.
    execute "REVOKE ALL ON FUNCTION public.analytics_events_create_partitions(integer, text[]) FROM PUBLIC"

    execute "GRANT EXECUTE ON FUNCTION public.analytics_events_create_partitions(integer, text[]) TO engram_maintenance"
  end

  def down do
    execute "DROP FUNCTION IF EXISTS public.analytics_events_create_partitions(integer, text[])"
  end
end
