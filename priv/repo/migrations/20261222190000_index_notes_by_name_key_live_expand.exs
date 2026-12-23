# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexNotesByNameKeyLiveExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (Engram#3170): `notes_by_name_key_live`, live notes by
  `name_key` alone, for the by-path lookup run before every note create
  (`Engram.Folders.WalkSql.note_id_by_key/0`).

  `notes_name_key_live (vault_id, name_key)` needs the vault as an index
  condition. In a vault no ANALYZE has seen (every first sync) the planner
  puts any vault at one row, so every vault-led index ties with it and the
  lookup read the whole vault, once per created note. `name_key` ends in the
  folder row's id, so it names one vault by itself: led by it, the lookup only
  checks the vault and nothing ties
  (docs/context/notes-generic-plan-mis-pick.md, sixth instance).

  Same predicate as `notes_name_key_live`, which other probes still read;
  dropping it is a later contract step. Write cost until then: one more entry
  per live keyed note written.

  Additive: the previous release ignores it. Built CONCURRENTLY by
  `BoundedIndexBuildV2` (110 s budget, an INVALID leftover dropped and rebuilt
  on the next boot): rerun-safe with no operator step.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"notes_by_name_key_live",
         "ON notes (name_key) WHERE name_key IS NOT NULL AND deleted_at IS NULL"}
      ],
      lock_key: 20_261_222_190_000,
      label: "index_notes_by_name_key_live"
    )

    MigrationLog.indexes(
      repo(),
      "index_notes_by_name_key_live",
      ~w(notes_by_name_key_live),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS notes_by_name_key_live"
  end
end
