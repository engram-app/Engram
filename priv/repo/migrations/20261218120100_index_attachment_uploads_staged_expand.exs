# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexAttachmentUploadsStagedExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (MCP staged uploads, spec 2026-12-18 section 7): three
  partial indexes on `attachment_uploads`, each over a handful of rows.

    * `attachment_uploads_staged_live (user_id, vault_id, path_hmac)`:
      live staged sessions, the supersede lookup at complete.
    * `attachment_uploads_staging_inserted (inserted_at)`: rows whose
      plaintext may still be in the staging bucket, the expiry sweep's
      pass and the plaintext-age gauge.
    * `attachment_uploads_staging_user (user_id)`: the same rows by user,
      for `Uploads.drop_staged/2` on vault and account delete.

  Additive: the previous release ignores them; all three are empty until
  the `mcp_staged_uploads` flag goes on. Built CONCURRENTLY
  (`BoundedIndexBuildV2`: bounded, INVALID leftover dropped and rebuilt,
  rerun-safe).
  """

  @indexes [
    {"attachment_uploads_staged_live",
     "ON attachment_uploads (user_id, vault_id, path_hmac) WHERE server_seal AND completed_at IS NULL AND superseded_at IS NULL AND seal_error IS NULL"},
    {"attachment_uploads_staging_inserted",
     "ON attachment_uploads (inserted_at) WHERE staging_key IS NOT NULL"},
    {"attachment_uploads_staging_user",
     "ON attachment_uploads (user_id) WHERE staging_key IS NOT NULL"}
  ]

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(repo(), @indexes,
      lock_key: 20_261_218_120_100,
      label: "index_attachment_uploads_staged"
    )

    MigrationLog.indexes(
      repo(),
      "index_attachment_uploads_staged",
      Enum.map(@indexes, &elem(&1, 0)),
      started
    )
  end

  def down do
    for {name, _} <- Enum.reverse(@indexes),
        do: execute("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
  end
end
