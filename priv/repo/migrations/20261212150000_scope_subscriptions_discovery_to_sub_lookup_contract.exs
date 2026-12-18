defmodule Engram.Repo.Migrations.ScopeSubscriptionsDiscoveryToSubLookupContract do
  use Ecto.Migration

  # phase/contract, step 2 of 2 (Engram#2916). Scopes `subscriptions_discovery`
  # TO `engram_sub_lookup`, the shape `api_keys_discovery` got in #1867.
  #
  # WHY. The policy is `FOR SELECT USING (no tenant set)` with no TO clause, so
  # it applied to every role: any unscoped engram_app query on the request path
  # read every user's tier, status and Paddle ids. Only
  # `Billing.get_subscription_by_paddle_id/1` legitimately needs the tenant-less
  # read, and since the previous release (#2915, migration 20261210120200) it
  # runs it under `SET LOCAL ROLE engram_sub_lookup`. engram_app holds that
  # role WITHOUT INHERIT, so a policy scoped TO it no longer applies to plain
  # engram_app. Cross-tenant sweeps use the maintenance pool (`maintenance_all`)
  # and are unaffected.
  #
  # ORDERING. Must ship in a release AFTER the one carrying #2915. Code older
  # than that reads as plain engram_app and would miss every Paddle
  # subscription once this applies. The role exists: 20261210120200 creates it
  # if `prepare_database` has not.
  def up do
    execute "ALTER POLICY subscriptions_discovery ON subscriptions TO engram_sub_lookup"
  end

  # Restores the original shape from 20261006180000 (no TO clause, so PUBLIC).
  def down do
    execute "ALTER POLICY subscriptions_discovery ON subscriptions TO PUBLIC"
  end
end
