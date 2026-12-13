defmodule EngramWeb.LimitResponseUpgradeUrlTest do
  # async: false. These tests rewrite the global :upgrade_url app env, which
  # every module that renders a limit message reads.
  use EngramWeb.ConnCase, async: false

  alias EngramWeb.LimitResponse

  defp put_upgrade_url(value) do
    prior = Application.get_env(:engram, :upgrade_url)
    Application.put_env(:engram, :upgrade_url, value)
    on_exit(fn -> Application.put_env(:engram, :upgrade_url, prior) end)
  end

  describe "halt/5 upgrade_url config" do
    test "upgrade_url is nil when config sets it nil" do
      put_upgrade_url(nil)

      user = insert(:user, free_tier_accepted_at: DateTime.utc_now())
      conn = build_conn() |> assign(:current_user, user)
      conn = LimitResponse.halt(conn, "notes_cap_exceeded", :notes_cap, 10_000, 10_000)
      assert Jason.decode!(conn.resp_body)["upgrade_url"] == nil
    end

    # Self-host sets ENGRAM_UPGRADE_URL="" to drop the link. The 402 and the
    # MCP refusal copy (`Engram.Billing.LimitCopy`) must read it one way.
    test "upgrade_url is nil when config sets it empty, as in the MCP copy" do
      put_upgrade_url("")

      user = insert(:user, free_tier_accepted_at: DateTime.utc_now())
      conn = build_conn() |> assign(:current_user, user)
      conn = LimitResponse.halt(conn, "notes_cap_exceeded", :notes_cap, 10_000, 10_000)

      assert Jason.decode!(conn.resp_body)["upgrade_url"] ==
               Engram.Billing.LimitCopy.upgrade_url()

      assert Jason.decode!(conn.resp_body)["upgrade_url"] == nil
    end
  end
end
