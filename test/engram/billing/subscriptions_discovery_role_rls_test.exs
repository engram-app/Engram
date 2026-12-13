defmodule Engram.Billing.SubscriptionsDiscoveryRoleRlsTest do
  @moduledoc """
  `subscriptions_discovery` (the no-tenant SELECT policy the Paddle webhook
  lookup needs) used to apply to every role, so any unscoped engram_app query
  saw every user's Paddle ids, tier and status. The fix mirrors #1867 for
  `api_keys_discovery`: `Billing.get_subscription_by_paddle_id/1` reads as the
  dedicated `engram_sub_lookup` role (#2915, expand), and migration
  20261212150000 scopes the policy TO that role (#2916, contract). These tests
  run against the migrated schema: the webhook lookup still finds its row, and
  a plain unscoped read finds none.

  The control is a different tenant seeing zero rows, which holds whether or
  not the contract has applied, so a zero from the unscoped read is RLS and
  not a broken harness. Harness: `docs/context/rls-enforcement-testing-traps.md`.
  """
  use Engram.DataCase, async: false

  import Engram.RlsCase

  alias Engram.Billing
  alias Engram.Billing.Subscription

  setup do
    user = insert(:user)

    sub =
      insert(:subscription,
        user: user,
        tier: "pro",
        status: "active",
        paddle_subscription_id: "sub_role_#{System.unique_integer([:positive])}"
      )

    %{sub: sub}
  end

  defp count_unscoped(sub) do
    Repo.cross_tenant(fn ->
      Repo.one(from(s in Subscription, where: s.id == ^sub.id, select: count(s.id)))
    end)
  end

  test "the policy is scoped TO engram_sub_lookup only" do
    %{rows: [[roles]]} =
      Repo.query!("""
      SELECT ARRAY(SELECT rolname FROM pg_roles WHERE oid = ANY(p.polroles) ORDER BY 1)
      FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
      WHERE c.relname = 'subscriptions' AND p.polname = 'subscriptions_discovery'
      """)

    assert roles == ["engram_sub_lookup"]
  end

  test "control: the dropped role under another tenant cannot see the subscription", %{sub: sub} do
    other = insert(:user)

    outcome =
      as_prod_role(fn ->
        Repo.with_tenant!(other.id, fn ->
          Repo.one(from(s in Subscription, where: s.id == ^sub.id, select: count(s.id)))
        end)
      end)

    assert outcome == {:returned, 0},
           "Harness is not engaging RLS on subscriptions (got #{inspect(outcome)})"
  end

  describe "with the policy scoped TO engram_sub_lookup (the contract)" do
    test "a plain unscoped engram_app read sees no subscription", %{sub: sub} do
      assert as_prod_role(fn -> count_unscoped(sub) end) == {:returned, 0}
    end

    test "the Paddle-id lookup still finds the row", %{sub: sub} do
      assert {:returned, %Subscription{id: id}} =
               as_prod_role(fn ->
                 Billing.get_subscription_by_paddle_id(sub.paddle_subscription_id)
               end)

      assert id == sub.id
    end

    test "an unknown Paddle id is nil, not another user's row" do
      assert as_prod_role(fn -> Billing.get_subscription_by_paddle_id("sub_unknown") end) ==
               {:returned, nil}
    end

    test "the lookup leaves the connection as engram_app, not the lookup role", %{sub: sub} do
      assert {:returned, {role, 0}} =
               as_prod_role(fn ->
                 _ = Billing.get_subscription_by_paddle_id(sub.paddle_subscription_id)

                 Repo.transaction(fn ->
                   %{rows: [[role]]} = Repo.query!("SELECT current_user::text")
                   {role, count_unscoped(sub)}
                 end)
                 |> elem(1)
               end)

      assert role == "engram_app"
    end
  end

  describe "the role" do
    test "may only read subscriptions" do
      %{rows: [[select, insert, update, delete]]} =
        Repo.query!("""
        SELECT has_table_privilege('engram_sub_lookup', 'subscriptions', 'SELECT'),
               has_table_privilege('engram_sub_lookup', 'subscriptions', 'INSERT'),
               has_table_privilege('engram_sub_lookup', 'subscriptions', 'UPDATE'),
               has_table_privilege('engram_sub_lookup', 'subscriptions', 'DELETE')
        """)

      assert {select, insert, update, delete} == {true, false, false, false}
    end

    test "engram_app may SET it but does not inherit it" do
      %{rows: [[can_set, inherits]]} =
        Repo.query!("""
        SELECT pg_has_role('engram_app', 'engram_sub_lookup', 'SET'),
               pg_has_role('engram_app', 'engram_sub_lookup', 'USAGE')
        """)

      assert {can_set, inherits} == {true, false}
    end
  end
end
