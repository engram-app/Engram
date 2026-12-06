defmodule Engram.PromEx.DunningMaintenanceTest do
  @moduledoc """
  The past_due gauge counts every tenant's subscriptions through a real
  maintenance pool connected as `engram_maintenance` (no SUPERUSER, no
  BYPASSRLS), the way prod runs it. Rows are COMMITTED so that second
  connection sees them, and deleted on exit.
  """
  use Engram.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Accounts.User
  alias Engram.Billing.Subscription
  alias Engram.Repo
  alias Engram.Test.MaintenancePool

  @email_prefix "dunning-gauge-maint-test-"

  setup do
    MaintenancePool.start!()
    delete_committed!()
    on_exit(&delete_committed!/0)

    prev = Application.get_env(:engram, :billing_enabled)
    Application.put_env(:engram, :billing_enabled, true)
    on_exit(fn -> Application.put_env(:engram, :billing_enabled, prev) end)

    Sandbox.unboxed_run(Repo, fn ->
      for n <- 1..2 do
        user =
          insert(:user, email: "#{@email_prefix}#{n}-#{System.unique_integer([:positive])}@t.co")

        insert(:subscription, user: user, status: "past_due")
      end
    end)

    :ok
  end

  defp delete_committed! do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL lock_timeout = '5s'")
        ids = from(u in User, where: like(u.email, ^"#{@email_prefix}%"), select: u.id)

        Repo.delete_all(from(s in Subscription, where: s.user_id in subquery(ids)),
          skip_tenant_check: true
        )

        Repo.delete_all(ids, skip_tenant_check: true)
      end)
    end)
  end

  test "counts two tenants' past_due rows through the maintenance role" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :billing, :past_due]])
    on_exit(fn -> :telemetry.detach(ref) end)

    Engram.PromEx.Dunning.execute_dunning_metrics()
    assert_received {[:engram, :billing, :past_due], ^ref, %{count: count}, _}
    assert count >= 2
  end
end
