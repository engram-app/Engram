defmodule EngramWeb.OriginMatchTest do
  @moduledoc """
  The one origin-allowlist matcher (spec 2026-12-18 section 6.2): exact
  origins and `scheme://*.domain` subdomain wildcards. Shared by
  `Plugs.McpOriginGuard` (`MCP_GATEWAY_ORIGINS`) and `Plugs.CORS`
  (`MCP_APP_ORIGINS`).
  """
  use ExUnit.Case, async: true

  alias EngramWeb.OriginMatch

  @entries ["https://smithery.ai", "https://*.run.tools"]

  test "an exact entry matches only itself" do
    assert OriginMatch.match?(@entries, "https://smithery.ai")
    refute OriginMatch.match?(@entries, "https://smithery.ai.evil.example")
    refute OriginMatch.match?(@entries, "https://smithery.ai:8443")
  end

  test "a wildcard matches any subdomain but not the apex" do
    assert OriginMatch.match?(@entries, "https://memory--engram.run.tools")
    assert OriginMatch.match?(@entries, "https://a.b.run.tools")
    refute OriginMatch.match?(@entries, "https://run.tools")
  end

  test "look-alike hosts and other schemes are refused" do
    refute OriginMatch.match?(@entries, "https://evilrun.tools")
    refute OriginMatch.match?(@entries, "http://memory--engram.run.tools")
  end

  test "the opaque origin null is never accepted, even if configured" do
    refute OriginMatch.match?(["null"], "null")
    refute OriginMatch.match?(@entries, "null")
  end

  test "an empty list or a missing origin matches nothing" do
    refute OriginMatch.match?([], "https://smithery.ai")
    refute OriginMatch.match?(@entries, nil)
  end
end
