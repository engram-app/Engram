# safety_assured: "Raw SQL because Engram.Release.IndexContract runs these @statements as a boot step (up is a no-op): two index drops (CONCURRENTLY, no table lock). Each is dropped only after its covering replacement from 20261212130000 / 20261212130100 is valid."

defmodule Engram.Repo.Migrations.IndexContractDrops do
  @moduledoc """
  phase/contract, SQL phase 2 T2a (Engram#3045): drops the indexes T1a
  replaced.

    * `notes_reconcile_due_v2`: replaced by `notes_reconcile_due_v3`
      (20261212130000), the sweep's exact predicate.
    * `chunk_points_note_id_position_index`: replaced by the UNIQUE covering
      `chunk_points_note_position_cover` (20261212130100). Uniqueness of
      `(note_id, position)` stays enforced by the new one.

  Not dropped, on purpose: `attachments_name_key_live` (C8: the by-path
  attachment lookup in a vault with a folder moved without a cascade,
  `Engram.Folders.WalkSql.attachment_name_match/0`, probes it by
  `(vault_id, name_key)`; few scans because that gate is rare, and without
  it the lookup reads the vault's attachments,
  `Engram.Attachments.LocationRlsPlanTest`), `attachments_folder_ref_live`, the two
  `*_link_keys_stale_index`es (the bookkeeping drain probes are served by
  them; `Engram.Release.IndexContract` reindexes them instead),
  `vault_daily_metrics_user_id_index` (the `user_id` FK cascade index) and
  `notes_user_id_vault_id_folder_hmac_index` (self-host still reads folder
  markers by `folder_hmac`; needs a prod scan re-check).

  `up` is a no-op guard. The SQL is `@statements`, run after the migrations
  by `Engram.Release.IndexContract` (never fails or blocks boot, ledger
  `index_contract`; the `name_terms` and `chunk_points` primary key swaps are a separate
  by-hand call, `IndexContract.swap_keys/0`). The step parses this file and
  never loads it.

  `down` recreates the two indexes (a schema restore for a code rollback
  below T1a; the covering indexes stay).
  """
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Each element a plain string literal (no `<>`): the boot step parses them
  # (`Engram.Release.BootStep.migration_statements/1`).
  @statements [
    "DROP INDEX CONCURRENTLY IF EXISTS notes_reconcile_due_v2",
    "DROP INDEX CONCURRENTLY IF EXISTS chunk_points_note_id_position_index"
  ]

  def up, do: :ok

  def down do
    execute """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_reconcile_due_v2 ON notes (updated_at)
      WHERE kind = 'note' AND deleted_at IS NULL
        AND (embed_hash IS NULL OR embed_hash <> content_hash OR dense_indexed_hash IS NULL)
        AND (embed_budget_parked IS NOT TRUE OR embed_hash IS DISTINCT FROM content_hash)
    """

    execute "CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS chunk_points_note_id_position_index ON chunk_points (note_id, position)"
  end

  def statements, do: @statements
end
