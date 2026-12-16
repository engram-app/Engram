Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddAttachmentUploadsV3Expand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. Attachment format v3 (spec
  `docs/superpowers/specs/2026-12-16-attachments-v3-compression.md` section
  5): a client-sealed session carries the server's part plan.

  `attachment_uploads`:
    * `format`: 2 (fixed-stride parts) or 3 (compressed segments packed by
      the server's plan). Default 2, so every existing session stays v2.
    * `part_plan`: v3 only, the plan `Engram.Attachments.Direct` packed at
      start (each part's last segment and exact sealed length).
    * `sealed_size`: v3 only, the object's total sealed bytes (cost metrics
      and the assembled-object check; never served).
    * `segment_index`: v3 only, the sealed segment index (under the file
      key), copied to the attachment row at commit.
    * `part_size` loses NOT NULL: a v3 session has no fixed part size.

  The budget's partial index ships in the next migration (CONCURRENTLY).

  Expand only. Every ADD COLUMN is nullable or has a constant default
  (catalog-only, no rewrite) and DROP NOT NULL is catalog-only. The brief
  ACCESS EXCLUSIVE locks go through `LockTimeoutRetry`. Rerun-safe. The
  previous release reads none of these columns and writes only v2 sessions,
  which take the default.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS format bigint NOT NULL DEFAULT 2",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS part_plan bytea",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS sealed_size bigint",
      "ALTER TABLE attachment_uploads ADD COLUMN IF NOT EXISTS segment_index bytea",
      "ALTER TABLE attachment_uploads ALTER COLUMN part_size DROP NOT NULL"
    ])
  end

  def down do
    alter table(:attachment_uploads) do
      remove_if_exists :segment_index, :binary
      remove_if_exists :sealed_size, :bigint
      remove_if_exists :part_plan, :binary
      remove_if_exists :format, :bigint
    end

    execute "ALTER TABLE attachment_uploads ALTER COLUMN part_size SET NOT NULL"
  end
end
