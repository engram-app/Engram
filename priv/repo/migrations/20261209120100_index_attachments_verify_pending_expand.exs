# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexAttachmentsVerifyPendingExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: the two partial indexes over attachments whose
  `VerifyAttachment` read-back is pending (Engram #2896, spec section 4).

    * `attachments_verify_pending_user`: `RotationLock.acquire/1` asks
      whether a user has any pending row before a DEK rotation may start.
    * `attachments_verify_pending_requested`: the sweep's oldest-pending
      alert and its keyset walk over `(verify_requested_at, id)`.

  Both predicates are `verified IS NULL AND storage_key IS NOT NULL`, and
  every query that should use them repeats it in full: Postgres uses a
  partial index only when the query's WHERE implies its predicate. Only
  direct writes ever go pending, so today both indexes are empty and stay
  tiny: a row leaves them at its verdict.

  Additive: the previous release ignores them. The CONCURRENTLY build runs
  inside BoundedIndexBuild's 110 s budget, under SHARE UPDATE EXCLUSIVE
  (reads and writes go on); a build that outruns it is cancelled and left
  INVALID, the boot raises, and the next boot drops and rebuilds it.
  Rerun-safe with no operator step.
  """

  @pending "WHERE verified IS NULL AND storage_key IS NOT NULL"

  def up do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(
      repo(),
      [
        {"attachments_verify_pending_user", "ON attachments (user_id) " <> @pending},
        {"attachments_verify_pending_requested",
         "ON attachments (verify_requested_at, id) " <> @pending}
      ],
      lock_key: 20_261_209_120_100,
      label: "index_attachments_verify_pending"
    )

    MigrationLog.indexes(
      repo(),
      "index_attachments_verify_pending",
      ~w(attachments_verify_pending_user attachments_verify_pending_requested),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS attachments_verify_pending_requested"
    execute "DROP INDEX CONCURRENTLY IF EXISTS attachments_verify_pending_user"
  end
end
