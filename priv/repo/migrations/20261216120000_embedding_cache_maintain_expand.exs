defmodule Engram.Repo.Migrations.EmbeddingCacheMaintainExpand do
  use Ecto.Migration

  # MAINTAIN on embedding_cache for engram_app, the runtime role, so the
  # daily `Oban.Reindexer` (`Engram.Jobs.reindexer/0`, SQL phase 2 C6) may
  # REINDEX `embedding_cache_pkey`. Only the owner could before, so the run
  # would fail with "must be owner". Same guard as 20261103200000 (oban_jobs):
  # MAINTAIN is Postgres 17+, and installs that connect as the owner
  # (self-host) need nothing. A privilege only: no table rewrite, no lock
  # beyond the catalog update. MAINTAIN also allows VACUUM, ANALYZE,
  # CLUSTER, REFRESH and LOCK TABLE on this table; it reads no row, so RLS
  # is unchanged.
  def up do
    execute maintain_sql("GRANT MAINTAIN ON TABLE embedding_cache TO engram_app")
  end

  def down do
    execute maintain_sql("REVOKE MAINTAIN ON TABLE embedding_cache FROM engram_app")
  end

  # EXECUTE so a pre-17 server never plans the statement.
  defp maintain_sql(statement) do
    """
    DO $$
    BEGIN
      IF current_setting('server_version_num')::int >= 170000
         AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'engram_app') THEN
        EXECUTE '#{statement}';
      END IF;
    END $$
    """
  end
end
