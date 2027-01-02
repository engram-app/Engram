# Shared lock-wait bound; see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.SubscriptionsTierPersonalExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Lets `subscriptions.tier` hold "personal" (the $3.75 plan). Widening only:
  # every stored value stays valid and the previous release writes none of the
  # new one. Plan lookups read this table on live traffic, so each statement
  # waits for its lock at most 5 s. A rerun starts at the DROP and is safe.
  @statements [
    "ALTER TABLE subscriptions DROP CONSTRAINT IF EXISTS subscriptions_tier_check",
    """
    ALTER TABLE subscriptions ADD CONSTRAINT subscriptions_tier_check
      CHECK (tier IN ('free','personal','starter','pro')) NOT VALID
    """,
    "ALTER TABLE subscriptions VALIDATE CONSTRAINT subscriptions_tier_check"
  ]

  def up, do: LockTimeoutRetry.with_lock_timeout(repo(), @statements)

  # Stays widened: without a transaction, narrowing could drop the check and
  # then fail on a stored personal row.
  def down, do: :ok
end
