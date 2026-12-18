# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexNameTermsKeyCoverExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (SQL phase 2, T1a, spec A4): UNIQUE `name_terms_key_cover
  (vault_id, dim, ref_kind, ref_id) INCLUDE (user_id)`.

  Name search reads up to 2,000 postings per term backward on
  `name_terms_pkey` (`NameTerms.counts_query/3` and `hits_query/5`). The key
  has no `user_id`, so RLS checks the policy on one heap page per posting:
  1,894 buffers for 2,000 postings, ~1.2 s cold (13 slow lines in 14 days,
  user-facing). With `user_id` included the leakproof policy qual is checked
  on the index entry (docs/context/rls-leakproof-index-quals.md), so the
  scan is index-only.

  UNIQUE because T2 swaps `name_terms_pkey` onto it (`ADD CONSTRAINT ...
  PRIMARY KEY USING INDEX`). It cannot fail on existing rows: the primary
  key holds the same columns.

  Additive: 0.113.0 ignores it. Built CONCURRENTLY (`BoundedIndexBuildV2`,
  the UNIQUE form of `BoundedIndexBuild`: 110 s budget, INVALID leftover
  dropped and rebuilt, rerun-safe).
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"name_terms_key_cover",
         "ON name_terms (vault_id, dim, ref_kind, ref_id) INCLUDE (user_id)", :unique}
      ],
      lock_key: 20_261_212_130_300,
      label: "index_name_terms_key_cover"
    )

    MigrationLog.indexes(repo(), "index_name_terms_key_cover", ~w(name_terms_key_cover), started)
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS name_terms_key_cover"
  end
end
