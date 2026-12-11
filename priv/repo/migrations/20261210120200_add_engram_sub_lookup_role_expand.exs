defmodule Engram.Repo.Migrations.AddEngramSubLookupRoleExpand do
  use Ecto.Migration

  # phase/expand, step 1 of 2. Gives `engram_sub_lookup` (the role
  # `Billing.get_subscription_by_paddle_id/1` switches to for its tenant-less
  # Paddle-id lookup) SELECT on subscriptions. The same shape as
  # `engram_key_lookup` for `api_keys_discovery` (#1867).
  #
  # Additive: `subscriptions_discovery` still applies to every role, so N-1
  # code keeps finding Paddle subscriptions during the rolling deploy. A
  # follow-up contract migration, in a LATER release, runs
  # `ALTER POLICY subscriptions_discovery ON subscriptions TO engram_sub_lookup`
  # once no N-1 task is serving. Shipping both in one release would make every
  # Paddle webhook on an old task miss its subscription.
  #
  # The role is created here if missing because the n1-compat gate runs the
  # previous tag's `prepare_database`, which predates it. `prepare_database`
  # owns the role and engram_app's membership; only the table grant is here,
  # because on a fresh database `prepare_database` runs before the table exists.
  def up do
    execute """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'engram_sub_lookup') THEN
        CREATE ROLE engram_sub_lookup NOLOGIN;
      END IF;
    END
    $$;
    """

    execute "GRANT SELECT ON public.subscriptions TO engram_sub_lookup"
  end

  def down do
    execute "REVOKE SELECT ON public.subscriptions FROM engram_sub_lookup"
  end
end
