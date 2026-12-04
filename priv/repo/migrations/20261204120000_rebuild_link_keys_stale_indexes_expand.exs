# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.RebuildLinkKeysStaleIndexesExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: the link-key "stale" partial indexes carry the Unicode
  version their predicate inlines (20261018230001: "15.1.0", 20261021110300:
  code 1501). Elixir 1.20 moves it to 17.0 ("17.0.0" = 0x31372e302e30); a
  query only uses a partial index when its text matches, so the readers
  (`Engram.Links`, `Engram.Bookkeeping.Drain`) would stop using them.

  The two that have readers (attachments, note_links) are rebuilt here under
  the same names with the new literal. The two on `notes` are dropped, not
  rebuilt: since release O a note resolves by basename alone and carries a
  NULL stamp (`Engram.Links.note_keys/0`), nothing reads them (no drain
  probe, `BackfillLinkKeys` skips notes, the `Engram.Links` stale and current
  queries are on attachments and note_links), and rebuilt they would cover
  every note. `LinkKeysIndexTest` pins both halves.

  A valid index with the 15.1 literal is dropped first, then each is built by
  `BoundedIndexBuild` (INVALID leftovers are dropped, a current index is
  kept), so a rerun is a no-op. Between the drop and the build a query reads
  the basename index instead: correct, slower.

  Rolling deploy and rollback: a node on the 15.1 literal cannot use the
  rebuilt indexes and falls back the same way. Its keys are still right: the
  stored hashes do not change (`Engram.Casefold` freezes the lowercasing at
  15.1), only the stamp does, and a row whose stamp it does not recognise is
  decrypted, never trusted. The stamp has to move: OTP 29's grapheme rules
  (`path_length`) differ from OTP 27's for existing characters (Indic
  conjuncts). `LinkResolutionKeys` re-stamps attachments and note_links under
  its own `17.0.0` ledger name; an old node's drain re-stamps them back, so a
  rollback rewrites those rows again.
  """

  @stale_ver "link_keys_stamp IS DISTINCT FROM (%s || '\\x31372e302e30'::bytea)"

  @indexes [
    {"attachments_link_keys_stale_index",
     "ON attachments (user_id, vault_id, basename_hmac) WHERE basename_hmac IS NOT NULL AND " <>
       String.replace(@stale_ver, "%s", "path_nonce")},
    {"note_links_link_keys_stale_index",
     "ON note_links (user_id, vault_id, target_basename_hmac) WHERE " <>
       String.replace(@stale_ver, "%s", "target_text_nonce")}
  ]

  # No reader since release O.
  @dropped ["notes_link_keys_stale_index", "notes_link_keys_stale"]

  @stale_151 "link_keys_stamp IS DISTINCT FROM (%s || '\\x31352e312e30'::bytea)"

  # What `down/0` puts back: all four as 20261018230001 and 20261021110300
  # built them, so a rolled-back (15.1) node's stale reads and drain probes
  # find their indexes again instead of scanning attachments and note_links.
  @restored [
    {"notes_link_keys_stale_index",
     "ON notes (user_id, vault_id, basename_hmac) WHERE basename_hmac IS NOT NULL AND " <>
       String.replace(@stale_151, "%s", "path_nonce")},
    {"attachments_link_keys_stale_index",
     "ON attachments (user_id, vault_id, basename_hmac) WHERE basename_hmac IS NOT NULL AND " <>
       String.replace(@stale_151, "%s", "path_nonce")},
    {"note_links_link_keys_stale_index",
     "ON note_links (user_id, vault_id, target_basename_hmac) WHERE " <>
       String.replace(@stale_151, "%s", "target_text_nonce")},
    {"notes_link_keys_stale",
     "ON notes (vault_id, basename_id) WHERE basename_id IS NOT NULL AND " <>
       "link_keys_v IS DISTINCT FROM 1501"}
  ]

  @doc false
  # For `LinkKeysIndexTest`: the indexes `down/0` builds.
  def restored, do: @restored

  def up do
    started = MigrationLog.now()

    for name <- @dropped do
      repo().query!("DROP INDEX CONCURRENTLY IF EXISTS #{name}", [], timeout: :infinity)
    end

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

  # Back to the 15.1 literal the previous release reads with: the 17.0
  # rebuilds are dropped (a kept one would stop `BoundedIndexBuild` building
  # the old one under its name), then all four are built as before.
  def down do
    for {name, _} <- @indexes, not outdated?(name) do
      repo().query!("DROP INDEX CONCURRENTLY IF EXISTS #{name}", [], timeout: :infinity)
    end

    BoundedIndexBuild.build!(repo(), @restored,
      lock_key: 20_261_204_120_000,
      label: "rebuild_link_keys_stale_indexes_down"
    )
  end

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
