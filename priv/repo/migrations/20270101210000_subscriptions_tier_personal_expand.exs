defmodule Engram.Repo.Migrations.SubscriptionsTierPersonalExpand do
  use Ecto.Migration

  # Lets `subscriptions.tier` hold "personal" (the $3.75 plan). Widening only:
  # every stored value stays valid and the previous release writes none of the
  # new one. One small table, so the validating scan runs in the migration's
  # transaction, as 20260702150100 did.
  def up, do: swap("'free','personal','starter','pro'")

  # Fails, and changes nothing, while a personal subscription exists.
  def down, do: swap("'free','starter','pro'")

  defp swap(tiers) do
    execute("ALTER TABLE subscriptions DROP CONSTRAINT IF EXISTS subscriptions_tier_check")

    execute("""
    ALTER TABLE subscriptions ADD CONSTRAINT subscriptions_tier_check
      CHECK (tier IN (#{tiers})) NOT VALID
    """)

    execute("ALTER TABLE subscriptions VALIDATE CONSTRAINT subscriptions_tier_check")
  end
end
