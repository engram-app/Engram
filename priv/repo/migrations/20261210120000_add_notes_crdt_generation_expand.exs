Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddNotesCrdtGenerationExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. The CRDT lineage generation
  (`docs/superpowers/specs/2026-12-10-crdt-compaction-epoch.md`).

  `notes.crdt_generation`: which Yjs lineage the row's `crdt_state` is. 0
  for every existing note; only `Engram.Notes.CrdtCompaction` raises it
  (`CrdtGeneration.next/2`), in the transaction that writes the rebuilt state. A constant default,
  so the ADD COLUMN is catalog-only on Postgres 11+ (no rewrite); the brief
  ACCESS EXCLUSIVE lock goes through `LockTimeoutRetry`. The previous
  release never reads it, and every note it writes keeps generation 0, which
  is correct until a compaction runs (flag default off).
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE notes ADD COLUMN IF NOT EXISTS crdt_generation bigint NOT NULL DEFAULT 0"
    ])
  end

  def down do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE notes DROP COLUMN IF EXISTS crdt_generation"
    ])
  end
end
