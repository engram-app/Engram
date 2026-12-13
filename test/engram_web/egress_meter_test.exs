defmodule EngramWeb.EgressMeterTest do
  use Engram.DataCase, async: true

  import Plug.Conn

  alias Engram.Abuse.OriginStats
  alias EngramWeb.EgressMeter

  @stop [:bandit, :request, :stop]

  setup do
    ref = make_ref()
    me = self()
    handler = "egress-#{inspect(ref)}"

    # Tagged with this test's ref so async tests never see each other's events.
    :ok =
      :telemetry.attach(
        handler,
        [:engram, :egress, :response],
        fn _event, measurements, meta, _ ->
          if Process.get(:egress_test_ref) == ref, do: send(me, {:egress, measurements, meta})
        end,
        nil
      )

    Process.put(:egress_test_ref, ref)
    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  defp conn(user, opts \\ []) do
    conn =
      Plug.Test.conn(:post, "/api/mcp")
      |> put_req_header("user-agent", Keyword.get(opts, :ua, "Python-urllib/3.12"))
      |> Map.put(:status, Keyword.get(opts, :status, 200))

    conn = if user, do: assign(conn, :current_user, user), else: conn

    conn =
      if c = opts[:controller], do: put_private(conn, :phoenix_controller, c), else: conn

    Enum.reduce(Keyword.get(opts, :assigns, []), conn, fn {k, v}, c -> assign(c, k, v) end)
  end

  test "is attached to Bandit's request stop at boot" do
    ids = for %{id: id} <- :telemetry.list_handlers(@stop), do: id
    assert :engram_egress_meter in ids
  end

  test "an MCP reply is recorded for the account, wire and body bytes" do
    user = insert(:user)
    conn = user |> conn(controller: EngramWeb.McpController) |> EgressMeter.put_body_bytes(9_000)

    EgressMeter.handle_event(@stop, %{resp_body_bytes: 2_000}, %{conn: conn}, nil)

    assert_received {:egress, %{bytes: 2_000, body_bytes: 9_000}, %{surface: "mcp"}}
    OriginStats.flush(user.id)

    assert [%{class: "unknown", bytes: 2_000, body_bytes: 9_000}] =
             OriginStats.summary(user.id, 1)
  end

  test "body bytes fall back to Bandit's own compression, then to the wire size" do
    user = insert(:user)

    EgressMeter.handle_event(
      @stop,
      %{resp_body_bytes: 100, resp_uncompressed_body_bytes: 400},
      %{conn: conn(user)},
      nil
    )

    EgressMeter.handle_event(@stop, %{resp_body_bytes: 50}, %{conn: conn(user)}, nil)

    assert_received {:egress, %{bytes: 100, body_bytes: 400}, _}
    assert_received {:egress, %{bytes: 50, body_bytes: 50}, _}
    OriginStats.flush(user.id)
    assert [%{bytes: 150, body_bytes: 450}] = OriginStats.summary(user.id, 1)
  end

  test "surface follows the credential off the MCP route" do
    user = insert(:user)

    EgressMeter.handle_event(
      @stop,
      %{resp_body_bytes: 1},
      %{conn: conn(user, assigns: [current_api_key: %{id: 1}])},
      nil
    )

    EgressMeter.handle_event(
      @stop,
      %{resp_body_bytes: 1},
      %{conn: conn(user, assigns: [current_auth_method: :internal_jwt])},
      nil
    )

    EgressMeter.handle_event(@stop, %{resp_body_bytes: 1}, %{conn: conn(user)}, nil)

    assert_received {:egress, _, %{surface: "api"}}
    assert_received {:egress, _, %{surface: "obsidian_sync"}}
    assert_received {:egress, _, %{surface: "web"}}
    OriginStats.flush(user.id)
  end

  test "an unauthenticated reply counts toward the fleet total only" do
    EgressMeter.handle_event(@stop, %{resp_body_bytes: 70}, %{conn: conn(nil)}, nil)

    assert_received {:egress, %{bytes: 70, body_bytes: 70}, %{surface: "anon"}}
  end

  test "a WebSocket upgrade and a request without a conn are skipped" do
    user = insert(:user)

    EgressMeter.handle_event(@stop, %{}, %{conn: conn(user, status: 101)}, nil)
    EgressMeter.handle_event(@stop, %{}, %{error: "closed"}, nil)

    refute_received {:egress, _, _}
    OriginStats.flush(user.id)
    assert OriginStats.summary(user.id, 1) == []
  end
end
