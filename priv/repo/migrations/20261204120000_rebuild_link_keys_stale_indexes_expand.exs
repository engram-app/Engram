# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.RebuildLinkKeysStaleIndexesExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: the four link-key "stale" partial indexes carry the Unicode
  version their predicate inlines (20261018230001: "15.1.0", 20261021110300:
  code 1501). Elixir 1.20 moves it to 17.0 ("17.0.0" = 0x31372e302e30, code
  1700); a query only uses a partial index when its text matches, so the
  readers (`Engram.Links`, `Engram.Bookkeeping.Drain`) would stop using them.
  Rebuilt here under the same names with the new literal. `LinkKeysIndexTest`
  and `NoteKeysTest` pin the match.

  A valid index with the 15.1 literal is dropped first, then each is built by
  `BoundedIndexBuild` (INVALID leftovers are dropped, a current index is
  kept), so a rerun is a no-op. Between the drop and the build a query reads
  the basename index instead: correct, slower, and nothing hot (the stale set
  is empty once the backfill has run).

  Rolling deploy and rollback: a node on the 15.1 literal cannot use the
  rebuilt indexes and falls back the same way. Its keys are still right: the
  stored hashes do not change (`Engram.Casefold` freezes the lowercasing at
  15.1), only the stamp does, and a row whose stamp it does not recognise is
  decrypted, never trusted. `LinkResolutionKeys` re-stamps them under
  its own `17.0.0` ledger name.
  """

  @stale_ver "link_keys_stamp IS DISTINCT FROM (%s || '\\x31372e302e30'::bytea)"

  @indexes [
    {"notes_link_keys_stale_index",
     "ON notes (user_id, vault_id, basename_hmac) WHERE basename_hmac IS NOT NULL AND " <>
       String.replace(@stale_ver, "%s", "path_nonce")},
    {"attachments_link_keys_stale_index",
     "ON attachments (user_id, vault_id, basename_hmac) WHERE basename_hmac IS NOT NULL AND " <>
       String.replace(@stale_ver, "%s", "path_nonce")},
    {"note_links_link_keys_stale_index",
     "ON note_links (user_id, vault_id, target_basename_hmac) WHERE " <>
       String.replace(@stale_ver, "%s", "target_text_nonce")},
    {"notes_link_keys_stale",
     "ON notes (vault_id, basename_id) WHERE basename_id IS NOT NULL AND " <>
       "link_keys_v IS DISTINCT FROM 1700"}
  ]

  def up do
    started = MigrationLog.now()

    for {name, _} <- @indexes, outdated?(name) do
      # Not `execute/1`: that is queued until `up/0` returns, after the build.
      repo().query!("DROP INDEX CONCURRENTLY IF EXISTS #{name}", [], timeout: :infinity)
    end

    BoundedIndexBuild.build!(repo(), @indexes,
      lock_key: 20_261_204_120_000,
      label: "rebuild_link_keys_stale_indexes"
    )

    MigrationLog.indexes(
      repo(),
      "rebuild_link_keys_stale_indexes",
      Enum.map(@indexes, &elem(&1, 0)),
      started
    )
  end

  # Nothing to undo: the 15.1 literal is only right for 15.1 runtimes, and the
  # indexes are an optimisation.
  def down, do: :ok

  # A valid index whose predicate is not the 17.0 one. Invalid ones are
  # `BoundedIndexBuild`'s to drop.
  defp outdated?(name) do
    %{rows: rows} =
      repo().query!(
        "SELECT i.indisvalid, pg_get_indexdef(i.indexrelid) FROM pg_index i " <>
          "JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = $1",
        [name],
        log: false
      )

    case rows do
      [[true, ddl]] -> not (ddl =~ "31372e302e30" or ddl =~ "IS DISTINCT FROM 1700")
      _ -> false
    end
  end
end
