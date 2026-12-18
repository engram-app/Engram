# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexAttachmentUploadsV3BudgetExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (attachments v3, spec 2026-12-16 section 6): partial index
  `attachment_uploads_v3_budget (user_id, inserted_at) WHERE format = 3`.

  The per-user hourly v3 budget is a term in direct start's capacity query
  (`Uploads.open_sessions/1`): `sum(size_bytes) WHERE user_id = $1 AND
  format = 3 AND inserted_at > now() - interval '1 hour'`. This index serves
  it; it holds only v3 sessions, so it is empty until the write flag goes on.

  Additive: the previous release ignores it. Built CONCURRENTLY
  (`BoundedIndexBuildV2`: 110 s budget, INVALID leftover dropped and
  rebuilt, rerun-safe).
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"attachment_uploads_v3_budget",
         "ON attachment_uploads (user_id, inserted_at) WHERE format = 3"}
      ],
      lock_key: 20_261_216_150_100,
      label: "index_attachment_uploads_v3_budget"
    )

    MigrationLog.indexes(
      repo(),
      "index_attachment_uploads_v3_budget",
      ~w(attachment_uploads_v3_budget),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS attachment_uploads_v3_budget"
  end
end
