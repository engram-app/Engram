Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddRespBytesToClientOriginStatsExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. Reply bytes per user, day and client class
  (`Engram.Abuse.OriginStats`, fed by `EngramWeb.EgressMeter`): the bytes
  sent as written (after any compression) and the uncompressed body size.

  Expand only. ADD COLUMN with a constant default is catalog-only on
  Postgres 11+, so no row is rewritten and old rows read 0. No backfill.
  `client_origin_stats` has no RLS (see `rls_coverage_test`). The buffer
  flushes every 30 s, so the brief ACCESS EXCLUSIVE lock goes through
  `LockTimeoutRetry` (5 s lock_timeout, retried on 55P03). Rerun-safe
  (`IF NOT EXISTS`).
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE client_origin_stats ADD COLUMN IF NOT EXISTS resp_bytes bigint NOT NULL DEFAULT 0",
      "ALTER TABLE client_origin_stats ADD COLUMN IF NOT EXISTS resp_body_bytes bigint NOT NULL DEFAULT 0"
    ])
  end

  def down do
    alter table(:client_origin_stats) do
      remove_if_exists :resp_body_bytes, :bigint
      remove_if_exists :resp_bytes, :bigint
    end
  end
end
