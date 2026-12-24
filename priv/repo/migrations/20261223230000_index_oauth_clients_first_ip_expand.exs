# Shared helpers; see each file for why they are not in lib/.
Code.require_file("bounded_index_build_v2.exs", __DIR__)
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.IndexOauthClientsFirstIpExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.{BoundedIndexBuildV2, MigrationLog}

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand: `oauth_clients_first_ip_inserted_at`, the clients that still
  hold the IP they registered from, by registration time.

  `Engram.OAuth.clear_old_client_ips/0` clears that IP 30 days after
  registration, hourly. Registration is an open endpoint, so the table grows
  without a bound we control; this index holds only the rows still to clear
  (about a month of registrations), so a run never walks the rest.

  Additive: the previous release ignores it. Built CONCURRENTLY by
  `BoundedIndexBuildV2` (a small table, seconds inside its budget):
  rerun-safe with no operator step. No backfill here: the hourly job clears
  the old rows in batches.
  """

  def up do
    started = MigrationLog.now()

    BoundedIndexBuildV2.build!(
      repo(),
      [
        {"oauth_clients_first_ip_inserted_at",
         "ON oauth_clients (inserted_at) WHERE first_ip IS NOT NULL"}
      ],
      lock_key: 20_261_223_230_000,
      label: "index_oauth_clients_first_ip"
    )

    MigrationLog.indexes(
      repo(),
      "index_oauth_clients_first_ip",
      ~w(oauth_clients_first_ip_inserted_at),
      started
    )
  end

  def down do
    execute "DROP INDEX CONCURRENTLY IF EXISTS oauth_clients_first_ip_inserted_at"
  end
end
