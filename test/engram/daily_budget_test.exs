defmodule Engram.DailyBudgetTest do
  @moduledoc """
  `Engram.DailyBudget`, the one daily-budget system: both meters, the
  unlimited path (counted in telemetry, never refused, never in the limiter),
  what is not charged, refusal analytics, and a gate-removed proof for each of
  its three wiring points, driven through the real entry points
  (docs/context/mcp-bypasses-path-shaped-plugs.md, "How to actually prove a
  limit"):

    * MCP `tools/call` (`McpController.check_interactions/2` + `run_metered/4`)
    * REST with an API key (`Plugs.RequireInteractionsBudget`)
    * search (`Engram.Search.search/4`)

  Deleting the `check` line at any wiring point lets call cap+1 through;
  deleting the `charge` line leaves the bucket empty so call cap+1 passes the
  peek. Either way the "gate-removed proof" test of that wiring point fails.

  `async: false`: the telemetry handlers and the PostHog env are global.
  """
  use EngramWeb.ConnCase, async: false

  alias Engram.Billing.LimitCopy
  alias Engram.DailyBudget
  alias Engram.Search
  alias Engram.ServiceConfig

  @meters [:ai_searches_per_day, :interactions_per_day]

  setup %{conn: conn} do
    user = insert(:user, external_id: "user_clerk_#{System.unique_integer([:positive])}")
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)

    %{
      api: put_req_header(conn, "authorization", "Bearer #{api_key}"),
      user: user,
      vault: vault
    }
  end

  defp set_cap(user, meter, n) do
    insert(:user_limit_override, user: user, key: to_string(meter), value: %{"v" => n})
    Engram.Billing.OverrideCache.evict(user.id)
  end

  defp mcp(conn, name \\ "list_tags") do
    conn
    |> post("/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => %{}}
    })
    |> json_response(200)
    |> Map.fetch!("result")
  end

  # Forwards both the uncapped counter and every limiter decision to the test.
  defp watch_telemetry do
    test = self()
    id = "daily-budget-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        id,
        [[:engram, :daily_budget, :unmetered], [:engram, :rate_limiter, :hit]],
        fn event, _measurements, meta, _ -> send(test, {:telemetry, event, meta}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  describe "both meters" do
    for meter <- @meters do
      @meter meter

      test "#{meter}: check spends nothing, charge spends one, cap+1 is refused", %{user: user} do
        set_cap(user, @meter, 2)

        for _ <- 1..5, do: assert(DailyBudget.check(user, @meter) == :ok)

        DailyBudget.charge(user, @meter)
        assert DailyBudget.check(user, @meter) == :ok
        DailyBudget.charge(user, @meter)

        assert {:error, reason, 2} = DailyBudget.check(user, @meter)

        assert reason ==
                 %{
                   ai_searches_per_day: :search_cap_exceeded,
                   interactions_per_day: :interactions_exceeded
                 }[@meter]
      end

      test "#{meter}: a 0 cap refuses outright (the kill switch)", %{user: user} do
        set_cap(user, @meter, 0)
        assert {:error, _reason, 0} = DailyBudget.check(user, @meter)
      end

      test "#{meter}: usage reports used, limit and the reset, and reading spends nothing",
           %{user: user} do
        set_cap(user, @meter, 3)
        DailyBudget.charge(user, @meter)

        for _ <- 1..3 do
          assert %{used: 1, limit: 3, resets_at: resets_at} = DailyBudget.usage(user, @meter)
          {:ok, at, 0} = DateTime.from_iso8601(resets_at)
          assert at.hour == 0 and at.minute == 0
          assert DateTime.diff(at, DateTime.utc_now(), :hour) in 0..24
        end
      end

      # resets_at used to add the OS clock's now (`DateTime.utc_now/0`) to the
      # limiter clock's wait (`System.system_time/1`, read a moment later), so
      # a millisecond tick between the two reads, or any drift between the
      # clocks, landed it on 23:59:59 instead of 00:00:00.
      test "#{meter}: resets_at is exactly the next 00:00:00 UTC, every time", %{user: user} do
        set_cap(user, @meter, 3)

        for _ <- 1..20_000 do
          %{resets_at: resets_at} = DailyBudget.usage(user, @meter)

          assert {:ok, %DateTime{hour: 0, minute: 0, second: 0}, 0} =
                   DateTime.from_iso8601(resets_at)
        end
      end

      test "#{meter}: the refusal copy carries the cap, the reset and the upgrade link" do
        msg = DailyBudget.message(@meter, 7)

        # The model relays this text to the user: no internal limit key in it.
        refute msg =~ to_string(@meter)
        assert msg =~ ~r/\b7\b/
        # A pattern, not `reset_phrase/0` again: the hour count can tick
        # between the two reads at the top of an hour.
        assert msg =~ ~r/00:00 UTC \(in about \d+h\)/
        assert msg =~ LimitCopy.upgrade_url(:mcp)
      end
    end
  end

  describe "unlimited users" do
    test "are counted in telemetry by kind, surface and tier, never refused, never in the limiter",
         %{user: user} do
      for meter <- @meters, do: set_cap(user, meter, -1)
      watch_telemetry()

      for _ <- 1..3, meter <- @meters do
        assert DailyBudget.check(user, meter) == :ok
        DailyBudget.charge(user, meter, surface: "mcp")
      end

      for kind <- [:search, :interaction], _ <- 1..3 do
        assert_received {:telemetry, [:engram, :daily_budget, :unmetered],
                         %{kind: ^kind, surface: :mcp, tier: :free}}
      end

      refute_received {:telemetry, [:engram, :rate_limiter, :hit], %{purpose: :interaction}}
      refute_received {:telemetry, [:engram, :rate_limiter, :hit], %{purpose: :ai_search}}

      assert DailyBudget.usage(user, :interactions_per_day) ==
               %{used: nil, limit: nil, resets_at: nil}
    end

    test "an unknown surface is :other, never a raw label", %{user: user} do
      set_cap(user, :interactions_per_day, -1)
      watch_telemetry()

      DailyBudget.charge(user, :interactions_per_day, surface: "user-agent/1.0 #{user.id}")

      assert_received {:telemetry, [:engram, :daily_budget, :unmetered], %{surface: :other}}
    end

    test "over MCP and REST, label their transport", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, -1)
      watch_telemetry()

      refute mcp(api)["isError"]
      assert api |> get("/api/tags") |> response(200)

      assert_received {:telemetry, [:engram, :daily_budget, :unmetered],
                       %{kind: :interaction, surface: :mcp}}

      assert_received {:telemetry, [:engram, :daily_budget, :unmetered],
                       %{kind: :interaction, surface: :api}}

      refute_received {:telemetry, [:engram, :rate_limiter, :hit], %{purpose: :interaction}}
    end
  end

  describe "gate-removed proof" do
    test "MCP tools/call: the unit is checked and charged", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, 1)

      refute mcp(api)["isError"]
      refused = mcp(api)
      assert refused["isError"] == true
      assert refused["_meta"]["engram.page/error_code"] == "rate_limited"
    end

    test "REST with an API key: the unit is checked and charged", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, 1)

      assert api |> get("/api/tags") |> response(200)

      assert (api |> get("/api/tags") |> json_response(402))["limit_key"] ==
               "interactions_per_day"
    end

    # The Obsidian plugin may sync with an API key. Every plugin request
    # carries X-Plugin-Version, so a capped Free user's sync must stay 200 and
    # spend nothing; the generic-script request after it still sees the cap.
    test "REST from the plugin with an API key is never metered", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, 1)
      plugin = put_req_header(api, "x-plugin-version", "9.9.9")

      for _ <- 1..3, do: assert(plugin |> get("/api/tags") |> response(200))

      assert api |> get("/api/tags") |> response(200)

      assert (api |> get("/api/tags") |> json_response(402))["limit_key"] ==
               "interactions_per_day"
    end

    # A plugin older than the header names Obsidian in its user agent; the
    # version floor refuses it (426) before the budget plug, so it is never
    # mistaken for a script and handed a 402.
    test "an Obsidian client without the header gets 426, never 402", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, 0)

      conn =
        api
        |> put_req_header("user-agent", "Mozilla/5.0 obsidian/1.8.10 Electron/34")
        |> get("/api/tags")

      assert conn.status == 426
    end

    test "MCP and REST spend the same bucket", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, 2)

      refute mcp(api)["isError"]
      assert api |> get("/api/tags") |> response(200)
      assert mcp(api)["isError"] == true
    end
  end

  describe "near-cap warning" do
    defp spend(user, n),
      do: for(_ <- 1..n//1, do: DailyBudget.charge(user, :interactions_per_day))

    test "starts at 45 of 60 used, counts down to 0, and leaves structuredContent alone",
         %{api: api, user: user} do
      set_cap(user, :interactions_per_day, 60)

      base = mcp(api)
      refute base["isError"]
      assert Map.has_key?(base, "structuredContent")

      # 1 used. 42 more = 43; the next call is the 44th: no line.
      spend(user, 42)
      assert mcp(api)["content"] == base["content"]

      at45 = mcp(api)
      assert [notice] = at45["content"] -- base["content"]
      assert at45["content"] == base["content"] ++ [notice]
      assert at45["structuredContent"] == base["structuredContent"]
      assert notice["type"] == "text"
      assert notice["text"] =~ "15 of 60 tool calls left today"
      assert notice["text"] =~ "00:00 UTC"
      assert notice["text"] =~ "src=mcp_warn"

      spend(user, 14)
      assert [%{"text" => last}] = mcp(api)["content"] -- base["content"]
      assert last =~ "0 of 60 tool calls left today"
    end

    test "an unlimited user never sees it", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, -1)
      base = mcp(api)
      for _ <- 1..3, do: assert(mcp(api)["content"] == base["content"])
      assert DailyBudget.near_cap_notice(user) == nil
    end
  end

  describe "upgrade link source" do
    test "src joins the query before the #settings/billing fragment" do
      prior = Application.get_env(:engram, :upgrade_url)
      Application.put_env(:engram, :upgrade_url, "https://app.example/#settings/billing")
      on_exit(fn -> Application.put_env(:engram, :upgrade_url, prior) end)

      assert LimitCopy.upgrade_url(:mcp) == "https://app.example/?src=mcp#settings/billing"
      assert LimitCopy.upgrade_url(:mcp_warn) =~ "?src=mcp_warn#settings/billing"
      assert LimitCopy.upgrade_url(nil) == "https://app.example/#settings/billing"
      assert DailyBudget.message(:interactions_per_day, 60) =~ "?src=mcp#"
      assert DailyBudget.message(:ai_searches_per_day, 50) =~ "?src=mcp#"
    end

    test "no URL configured (self-host): the sentence just ends" do
      prior = Application.get_env(:engram, :upgrade_url)
      Application.put_env(:engram, :upgrade_url, nil)
      on_exit(fn -> Application.put_env(:engram, :upgrade_url, prior) end)

      assert LimitCopy.upgrade_url(:mcp) == nil
      assert LimitCopy.upgrade_tail(:mcp) == "."
    end

    test "the REST 402 upgrade_url stays untagged", %{api: api, user: user} do
      set_cap(user, :interactions_per_day, 0)

      assert api |> get("/api/tags") |> json_response(402) |> Map.fetch!("upgrade_url") ==
               Application.fetch_env!(:engram, :upgrade_url)
    end
  end

  describe "search" do
    setup do
      bypass = Bypass.open()
      ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

      json = fn conn, body ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, body)
      end

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
        json.(conn, ~s({"result":[{"points":[]},{"points":[]}]}))
      end)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        json.(conn, ~s({"result":{"points":[]}}))
      end)

      Mox.stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts ->
        {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      :ok
    end

    test "gate-removed proof: Search.search/4 checks before and charges after",
         %{user: user, vault: vault} do
      set_cap(user, :ai_searches_per_day, 1)

      assert Search.search(user, vault, "served") == {:ok, []}
      assert {:error, :search_cap_exceeded, 1} = Search.search(user, vault, "capped")
    end

    test "a refused search never embeds", %{user: user, vault: vault} do
      set_cap(user, :ai_searches_per_day, 0)

      Mox.stub(Engram.MockEmbedder, :embed_texts, fn _, _ ->
        flunk("embedded a refused search")
      end)

      assert {:error, :search_cap_exceeded, 0} = Search.search(user, vault, "capped")
    end

    test "an unlimited user's search is counted as kind :search with its surface",
         %{user: user, vault: vault} do
      set_cap(user, :ai_searches_per_day, -1)
      watch_telemetry()

      assert Search.search(user, vault, "served", surface: "web") == {:ok, []}

      assert_received {:telemetry, [:engram, :daily_budget, :unmetered],
                       %{kind: :search, surface: :web}}

      refute_received {:telemetry, [:engram, :rate_limiter, :hit], %{purpose: :ai_search}}
    end
  end

  describe "refusal analytics" do
    setup do
      bypass = Bypass.open()

      prior =
        {Application.get_env(:engram, :posthog_key), Application.get_env(:engram, :posthog_host)}

      Application.put_env(:engram, :posthog_key, "phc_daily_budget_test")
      Application.put_env(:engram, :posthog_host, "http://localhost:#{bypass.port}")

      on_exit(fn ->
        Application.put_env(:engram, :posthog_key, elem(prior, 0))
        Application.put_env(:engram, :posthog_host, elem(prior, 1))
      end)

      test = self()

      Bypass.stub(bypass, "POST", "/capture/", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:posthog_body, Jason.decode!(body)})
        Plug.Conn.resp(conn, 200, "1")
      end)

      :ok
    end

    defp drain_events(acc \\ []) do
      receive do
        {:posthog_body, %{"event" => event, "properties" => props}} ->
          drain_events([{event, props} | acc])
      after
        500 -> Enum.reverse(acc)
      end
    end

    # A client retrying past its cap must send one limit_hit, not one per retry.
    test "an interactions refusal is one throttled limit_hit, and no search_performed",
         %{user: user} do
      set_cap(user, :interactions_per_day, 0)

      for _ <- 1..4 do
        assert {:error, :interactions_exceeded, 0} =
                 DailyBudget.check(user, :interactions_per_day, surface: "mcp")
      end

      events = drain_events()
      hits = for {"limit_hit", p} <- events, do: p

      assert [%{"limit_key" => "interactions_per_day", "surface" => "mcp"}] = hits
      refute Enum.any?(events, &match?({"search_performed", _}, &1))
    end

    test "a search refusal is one throttled limit_hit and one search_performed refused",
         %{user: user} do
      set_cap(user, :ai_searches_per_day, 0)

      for _ <- 1..4 do
        assert {:error, :search_cap_exceeded, 0} =
                 DailyBudget.check(user, :ai_searches_per_day, surface: "web")
      end

      events = drain_events()

      assert [%{"limit_key" => "ai_searches_per_day"}] = for({"limit_hit", p} <- events, do: p)

      assert [%{"status" => "refused", "surface" => "web"}] =
               for({"search_performed", p} <- events, do: p)
    end
  end
end
