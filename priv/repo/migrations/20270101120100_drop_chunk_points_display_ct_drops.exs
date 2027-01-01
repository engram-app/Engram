# safety_assured: "Raw SQL because Engram.Release.DisplayContract runs these @statements as a boot step (up is a no-op). No release at or above the rollback floor (release-v0.131.2) names the column: reads stopped in 0.116.0 (Engram#3000), the schema field and the key rotation's re-key went in 0.126.0 (Engram#3134), both in priv/release_floor_contains."

# Shared helper (down only); see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.DropChunkPointsDisplayCtDrops do
  @moduledoc """
  phase/contract, SQL phase 2 T4d (Engram#3054): drops
  `chunk_points.display_ct`, the second sealed copy of old big notes' chunk
  text, and with it `chunk_points_with_display_index`, the partial index on
  it. Search shows every chunk sliced from the note's own text.

  `up` is a no-op guard. The SQL is `@statements`, run after the migrations
  by `Engram.Release.DisplayContract` (never fails or blocks boot), which
  parses this file and never loads it. In order, which the step relies on:

    1. Whether the column is still there.
    2. Whether any row holds the sealed copy but no `slice_sum`, the checksum
       search needs to show the chunk from the note. For such a row the copy
       is the only chunk text stored, so the drop is refused while one exists.
    3. The drop: catalog only, ACCESS EXCLUSIVE on `chunk_points` for
       milliseconds. Postgres drops the partial index with its column. The
       bytes go at the next rewrite of the table.

  `down` recreates the EMPTY column and its index: a schema restore, never a
  data restore (that is a snapshot from before the drop).
  """
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Plain string literals: the boot step parses them
  # (`Engram.Release.BootStep.migration_statements/1`).
  @statements [
    """
    SELECT EXISTS (SELECT 1 FROM pg_attribute
      WHERE attrelid = 'public.chunk_points'::regclass AND attname = 'display_ct' AND NOT attisdropped)
    """,
    "SELECT EXISTS (SELECT 1 FROM chunk_points WHERE display_ct IS NOT NULL AND slice_sum IS NULL)",
    "ALTER TABLE chunk_points DROP COLUMN IF EXISTS display_ct"
  ]

  def up, do: :ok

  def down, do: LockTimeoutRetry.with_lock_timeout(repo(), restore_statements())

  @doc false
  # `down`'s statements, public for the tests that need the column back.
  def restore_statements do
    [
      "ALTER TABLE chunk_points ADD COLUMN IF NOT EXISTS display_ct bytea",
      "ALTER TABLE chunk_points ALTER COLUMN display_ct SET STORAGE EXTERNAL",
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS chunk_points_with_display_index " <>
        "ON chunk_points (user_id, point_id) WHERE display_ct IS NOT NULL"
    ]
  end

  def statements, do: @statements
end
