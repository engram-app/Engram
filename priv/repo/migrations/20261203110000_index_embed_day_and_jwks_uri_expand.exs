# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexEmbedDayAndJwksUriExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuild, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: two partial indexes for reads that scanned their whole table
  (scale audit 2026-12-03, F12). Neither table has RLS, and both reads are
  an equality on a plain column, so a bound value drives the index; the
  equality implies `IS NOT NULL`, so a generic plan can use the partial one.

    * `usage_meters_embed_day`: the embed-ceiling poll
      (`Engram.UsageMeters.day_stats/2`, ~182 a hour in prod) filters
      `embed_day = today`. `embed_day` changes once a user a day, so this
      costs at most one non-HOT update a user a day; `embed_day_tokens`,
      written every embed pass, is not keyed.
    * `oauth_clients_jwks_uri`: `Engram.OAuth.Cimd.JwksCache`'s persisted
      lookup and its store, both `jwks_uri = $1`. Only CIMD clients with
      `private_key_jwt` have one, so it holds few rows.

  Additive: the previous release ignores them. Small tables (one row per
  user, one per client), seconds inside BoundedIndexBuild's budget.
  Rerun-safe.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuild.build!(
      repo(),
      [
        {"usage_meters_embed_day", "ON usage_meters (embed_day) WHERE embed_day IS NOT NULL"},
        {"oauth_clients_jwks_uri", "ON oauth_clients (jwks_uri) WHERE jwks_uri IS NOT NULL"}
      ],
      lock_key: 20_261_203_100_000,
      label: "index_embed_day_and_jwks_uri"
    )

    MigrationLog.indexes(
      repo(),
      "index_embed_day_and_jwks_uri",
      ~w(usage_meters_embed_day oauth_clients_jwks_uri),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS oauth_clients_jwks_uri"
    execute "DROP INDEX CONCURRENTLY IF EXISTS usage_meters_embed_day"
  end
end
