# safety_assured: "Raw SQL because Engram.Release.ChunksContract runs these @statements as a boot step (up is a no-op), gated on the rollback floor at release-v0.111.0 (R4, Engram#2824, the first release that neither reads nor writes chunks on SaaS). No lib/ code reads or writes the chunks table from this release on: the Chunk schema, the chunk_points_backfill copy and ChunkRows.retire!/1 are deleted here. The lib/ hits for the bare word are the parser's chunk lists, telemetry names and comments."

# Shared helper (down only); see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.DropChunksTableDrops do
  @moduledoc """
  phase/contract, release R5 (retiring `chunks`, step 3b): drops the legacy
  `chunks` table and its counter trigger function. Release R4 (0.111.0,
  Engram#2824) moved every reader and writer to `chunk_points`; on SaaS it
  touches `chunks` nowhere. The step waits for the rollback floor to reach
  R4 (`Engram.Release.ChunksContract.reads_release/0`): 0.107.1 to 0.110.0
  still delete `chunks` rows on re-index, trash strip and hard delete, so a
  rollback to them would fail those paths once the table is gone.

  `up` is a no-op guard. The SQL is `@statements`, run AFTER the migrations
  by `Engram.Release.ChunksContract` (from `Engram.Release.migrate/0`, on the
  same migrator connection), which never fails or blocks boot: a lock it
  cannot get in 5 s is retried, then deferred, its ledger stays open and the
  next boot retries (release P's pattern, `Engram.Release.BootStep`). The
  statements live here so the migration-gates contract-references check
  reads the drop. The step parses this file for them and never loads it.

  Order, which the step relies on (`ChunksContract.split/1`):

    1. The copy batch: the next 5,000 `chunks` rows past the cursor `$1`
       (by primary key, so a boot walks the table once, not once a batch)
       of live notes with no `chunk_points` twin, by point id or by
       position, inserted as `chunk_points` rows (the R4 copy's columns,
       `context_hmac` NULL so the next edit re-embeds instead of reusing a
       vector for changed text). It locks the notes it copies for
       (`FOR UPDATE OF n SKIP LOCKED`), the lock order every chunk row
       writer shares (`Engram.Indexing.ChunkRows`), and returns the batch's
       last id (the next cursor, NULL when the walk is done), the rows
       copied and the copied notes, whose counters the step recounts in the
       same transaction, under those locks. Run only while the
       `chunk_points_backfill` ledger is open (a self-host); SaaS closed it
       2026-12-05.
    2. Whether any such row is left (a skipped lock; the drop waits while
       one is).
    3. to 5. The three foreign keys, one statement each. Each takes ACCESS
       EXCLUSIVE on its hot parent (`notes`, `vaults`, `users`; Postgres
       removes the parent's RI triggers), held for milliseconds; while it
       waits, reads and writes of that parent queue behind it, so the wait
       is bounded by a short `lock_timeout` (`ChunksContract`).
    6. The table: catalog only, ACCESS EXCLUSIVE on `chunks`, which nothing
       in R4 or later reads or writes. It takes with it the primary key, the
       four indexes (`chunks_note_id_position_index`,
       `chunks_vault_id_index`, `idx_chunks_user`,
       `chunks_qdrant_point_id_index`), the RLS policies
       (`tenant_isolation_chunks`, `maintenance_all`), the extended
       statistics `chunks_user_vault_stats`, the grants and the three
       `chunks_sync_note_counts_*` triggers.
    7. The trigger function, now unused.

  Every statement is idempotent, so a rerun from any point is safe.

  `down` recreates an EMPTY table with R4's shape, its indexes, policies,
  statistics, triggers and function: a schema restore for a code rollback
  below R4, never a data restore (that is the pre-drop RDS snapshot).
  """
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Each element a plain string literal (no `<>`): the boot step parses them
  # (`Engram.Release.BootStep.migration_statements/1`).
  @statements [
    """
    WITH batch AS (
      SELECT c.id, c.qdrant_point_id, c.note_id, c.user_id, c.char_start, c.char_end, c.token_count,
             c.position, c.member_hmacs
      FROM chunks c
      JOIN notes n ON n.id = c.note_id AND n.kind = 'note' AND n.deleted_at IS NULL
      WHERE c.id > $1
        AND c.qdrant_point_id IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM chunk_points q WHERE q.point_id = c.qdrant_point_id)
        AND NOT EXISTS (SELECT 1 FROM chunk_points q WHERE q.note_id = c.note_id AND q.position = c.position)
      ORDER BY c.id
      LIMIT 5000
      FOR UPDATE OF n SKIP LOCKED
    ), copied AS (
      INSERT INTO chunk_points (point_id, note_id, user_id, char_start, char_end, token_count, position, member_fps)
      SELECT qdrant_point_id, note_id, user_id, char_start, char_end, token_count, position,
             decode(array_to_string(member_hmacs, ''), 'hex')
      FROM batch
      ON CONFLICT DO NOTHING
      RETURNING note_id
    )
    SELECT (SELECT id FROM batch ORDER BY id DESC LIMIT 1),
           (SELECT count(*) FROM copied),
           ARRAY(SELECT DISTINCT note_id FROM copied)
    """,
    """
    SELECT EXISTS (
      SELECT 1 FROM chunks c
      JOIN notes n ON n.id = c.note_id AND n.kind = 'note' AND n.deleted_at IS NULL
      WHERE c.qdrant_point_id IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM chunk_points q WHERE q.point_id = c.qdrant_point_id)
        AND NOT EXISTS (SELECT 1 FROM chunk_points q WHERE q.note_id = c.note_id AND q.position = c.position))
    """,
    "ALTER TABLE IF EXISTS chunks DROP CONSTRAINT IF EXISTS chunks_note_id_fkey",
    "ALTER TABLE IF EXISTS chunks DROP CONSTRAINT IF EXISTS chunks_vault_id_fkey",
    "ALTER TABLE IF EXISTS chunks DROP CONSTRAINT IF EXISTS chunks_user_id_fkey",
    "DROP TABLE IF EXISTS chunks",
    "DROP FUNCTION IF EXISTS chunks_sync_note_counts()"
  ]

  @doc false
  def statements, do: @statements

  def up, do: :ok

  def down, do: LockTimeoutRetry.with_lock_timeout(repo(), restore_statements())

  @tenant "user_id = (SELECT NULLIF((SELECT current_setting('app.current_tenant', true)), '')::uuid)"

  @doc false
  # `down`'s statements, public for the boot step's test, which restores the
  # schema with them. R4's shape: structure.sql's table, plus token_count,
  # context_hmac and member_hmacs, less created_at and idx_chunks_note.
  def restore_statements do
    [
      "CREATE TABLE IF NOT EXISTS chunks (" <>
        "id uuid DEFAULT uuidv7() NOT NULL PRIMARY KEY, " <>
        "note_id uuid NOT NULL REFERENCES notes(id) ON DELETE CASCADE, " <>
        "user_id uuid NOT NULL REFERENCES users(id), " <>
        "position smallint NOT NULL, heading_path text, " <>
        "char_start integer NOT NULL, char_end integer NOT NULL, " <>
        "qdrant_point_id uuid NOT NULL, " <>
        "vault_id uuid NOT NULL REFERENCES vaults(id) ON DELETE CASCADE, " <>
        "token_count bigint, context_hmac text, member_hmacs text[]) WITH (fillfactor = 90)",
      "CREATE UNIQUE INDEX IF NOT EXISTS chunks_note_id_position_index ON chunks (note_id, position)",
      "CREATE INDEX IF NOT EXISTS chunks_vault_id_index ON chunks (vault_id)",
      "CREATE INDEX IF NOT EXISTS idx_chunks_user ON chunks (user_id)",
      "CREATE INDEX IF NOT EXISTS chunks_qdrant_point_id_index ON chunks (qdrant_point_id)",
      "CREATE STATISTICS IF NOT EXISTS chunks_user_vault_stats (dependencies, ndistinct) " <>
        "ON user_id, vault_id FROM chunks",
      "ALTER TABLE chunks ENABLE ROW LEVEL SECURITY",
      "ALTER TABLE chunks FORCE ROW LEVEL SECURITY",
      "DROP POLICY IF EXISTS tenant_isolation_chunks ON chunks",
      "CREATE POLICY tenant_isolation_chunks ON chunks USING (#{@tenant}) WITH CHECK (#{@tenant})",
      "DROP POLICY IF EXISTS maintenance_all ON chunks",
      "CREATE POLICY maintenance_all ON chunks TO engram_maintenance USING (true) WITH CHECK (true)",
      previous_function(),
      "CREATE OR REPLACE TRIGGER chunks_sync_note_counts_insert " <>
        "AFTER INSERT ON chunks REFERENCING NEW TABLE AS new_chunks " <>
        "FOR EACH STATEMENT EXECUTE FUNCTION chunks_sync_note_counts()",
      "CREATE OR REPLACE TRIGGER chunks_sync_note_counts_update " <>
        "AFTER UPDATE ON chunks REFERENCING OLD TABLE AS old_chunks NEW TABLE AS new_chunks " <>
        "FOR EACH STATEMENT EXECUTE FUNCTION chunks_sync_note_counts()",
      "CREATE OR REPLACE TRIGGER chunks_sync_note_counts_delete " <>
        "AFTER DELETE ON chunks REFERENCING OLD TABLE AS old_chunks " <>
        "FOR EACH STATEMENT EXECUTE FUNCTION chunks_sync_note_counts()"
    ]
  end

  # 20261028000000_chunks_sync_note_counts_expand's function, verbatim.
  defp previous_function do
    """
    CREATE OR REPLACE FUNCTION chunks_sync_note_counts() RETURNS trigger
    LANGUAGE plpgsql SET search_path = '' AS $$
    DECLARE
      ids uuid[];
    BEGIN
      IF TG_OP = 'INSERT' THEN
        SELECT array_agg(DISTINCT note_id) INTO ids FROM new_chunks;
      ELSIF TG_OP = 'DELETE' THEN
        SELECT array_agg(DISTINCT note_id) INTO ids FROM old_chunks;
      ELSE
        SELECT array_agg(DISTINCT x.note_id) INTO ids
        FROM (SELECT note_id FROM new_chunks UNION SELECT note_id FROM old_chunks) x;
      END IF;
      IF ids IS NULL THEN
        RETURN NULL;
      END IF;
      PERFORM 1 FROM public.note_index_state
        WHERE note_id = ANY(ids) ORDER BY note_id FOR UPDATE;
      UPDATE public.note_index_state s
        SET points = c.p, len_rows = c.lr, len_sum = c.ls
        FROM (SELECT x.id, count(ch.note_id)::int AS p, count(ch.token_count)::int AS lr,
                     coalesce(sum(ch.token_count), 0)::bigint AS ls
              FROM unnest(ids) AS x(id)
              LEFT JOIN public.chunks ch ON ch.note_id = x.id
              GROUP BY x.id) c
        WHERE s.note_id = c.id
          AND (s.points, s.len_rows, s.len_sum) IS DISTINCT FROM (c.p, c.lr, c.ls);
      RETURN NULL;
    END
    $$
    """
  end
end
