defmodule Engram.Billing.HarnessOverridesTest do
  @moduledoc """
  Every harness account that makes MCP `tools/call`s or unversioned API-key
  REST calls must lift Free's `interactions_per_day` (60). The load sim alone
  sends ~0.34 MCP calls/s at 1x (`RATES` in `e2e/load/sim.py`), so a 2h run
  would refuse every MCP op after an account's 60th and report it as a
  server failure.
  """
  use ExUnit.Case, async: true

  @key "interactions_per_day"

  test "the e2e session users lift it (e2e/helpers/billing.py)" do
    assert File.read!("e2e/helpers/billing.py") =~ ~s|"#{@key}": -1|
  end

  test "the headless replicas lift it (e2e/headless/run.ts)" do
    assert File.read!("e2e/headless/run.ts") =~ "#{@key}: -1"
  end

  test "the load-sim accounts lift it (e2e/load/grant.sql)" do
    assert File.read!("e2e/load/grant.sql") =~ "('#{@key}')"
  end
end
