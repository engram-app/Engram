defmodule EngramWeb.FreeTierSearchCapRouteTest do
  @moduledoc """
  Route-level proof that `ai_searches_per_day` refuses on every transport that
  can reach a retrieval.

  The charge lives in `Engram.Search.search/4` — the single funnel — rather than
  at each transport, so these tests exist to prove the funnel is REACHED from
  the real routes, not to re-test the arithmetic. The predecessor design charged
  per-transport against a hand-maintained list of retrieval tools, which is how
  the old cap went unenforced on all of MCP for months (#1527).

  Both transports share one key and one counter, so a bucket spent over REST is
  spent over MCP too. That is the whole point of collapsing six keys into one.
  """
  use EngramWeb.ConnCase, async: false

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "cap-test")
    lift_api_rps_cap!(user)

    # The budget is a Hammer bucket in ETS, which is process-global and NOT
    # reset by the DB sandbox. Each test mints a fresh user id, so keys never
    # collide, but reset anyway so a leaked bucket from another file cannot
    # make a refusal look like a pass.
    EngramWeb.RateLimiter.reset_buckets!()

    # Every tier's search embeds the query now. Only the gate is under test, so
    # any vector will do.
    Mox.stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts ->
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    %{
      conn: put_req_header(conn, "authorization", "Bearer #{api_key}"),
      user: user,
      vault: vault
    }
  end

  defp cap!(user, n),
    do: insert(:user_limit_override, user: user, key: "ai_searches_per_day", value: %{"v" => n})

  defp rest_search(conn), do: post(conn, "/api/search", %{"query" => "anything"})

  defp mcp_search(conn) do
    post(conn, "/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "search_notes", "arguments" => %{"query" => "anything"}}
    })
  end

  defp mcp_text(conn) do
    json_response(mcp_search(conn), 200)["result"]["content"] |> hd() |> Map.get("text")
  end

  test "REST refuses with a 402 naming the key", %{conn: conn, user: user} do
    cap!(user, 1)

    _first = rest_search(conn)
    body = json_response(rest_search(conn), 402)

    assert body["limit_key"] == "ai_searches_per_day"
    assert body["error"] == "limit_exceeded"
    assert Map.has_key?(body, "upgrade_url")
  end

  test "MCP refuses and names the key rather than reporting an outage", %{
    conn: conn,
    user: user
  } do
    cap!(user, 1)

    _first = mcp_search(conn)
    text = json_response(mcp_search(conn), 200)["result"]["content"] |> hd() |> Map.get("text")

    # "Search unavailable." is the outage rendering. A plan limit must be
    # distinguishable from one, or the client retries forever instead of
    # surfacing an upgrade.
    assert text =~ "Daily limit of 1 searches reached"
    refute text =~ "unavailable"
  end

  # The text no longer names the internal key (#2905: the model relays it to
  # the user), so a client tells "upgrade" from "try again later" by this
  # field, the MCP twin of the REST 402's `limit_key`.
  test "MCP refusal carries the limit key in _meta, not the text", %{conn: conn, user: user} do
    cap!(user, 1)

    _first = mcp_search(conn)
    result = json_response(mcp_search(conn), 200)["result"]

    assert result["isError"] == true
    assert result["_meta"]["engram.page/limit_key"] == "ai_searches_per_day"
    assert result["_meta"]["engram.page/error_code"] == "rate_limited"
    refute hd(result["content"])["text"] =~ "ai_searches_per_day"
  end

  test "one budget spans both transports", %{conn: conn, user: user} do
    cap!(user, 1)

    _spent_over_rest = rest_search(conn)
    text = json_response(mcp_search(conn), 200)["result"]["content"] |> hd() |> Map.get("text")

    assert text =~ "Daily limit of 1 searches reached"
  end

  # The allowance as shipped: no override, so a wrong `LimitKeys` number or a
  # gate that stopped running both fail here.
  describe "the shipped Free allowance" do
    @free_allowance 50

    # A real 200 on every allowed search: an unreachable Qdrant answers 500,
    # which would pass for "not refused" without proving the search ran.
    setup do
      bypass = Bypass.open()
      Engram.QdrantStub.stub_retrieve(bypass)
      Engram.QdrantStub.stub_healthy(bypass)
      Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query/batch", fn c ->
        c
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(Engram.QdrantStub.batch(c, %{"result" => []}))
        )
      end)

      :ok
    end

    test "REST allows #{@free_allowance} searches and refuses the next", %{conn: conn} do
      for _ <- 1..@free_allowance, do: assert(rest_search(conn).status == 200)

      body = json_response(rest_search(conn), 402)
      assert body["error"] == "limit_exceeded"
      assert body["limit_key"] == "ai_searches_per_day"
      assert body["limit"] == @free_allowance
      assert Map.has_key?(body, "upgrade_url")
    end

    test "MCP allows #{@free_allowance} searches and refuses the next", %{conn: conn} do
      for _ <- 1..@free_allowance do
        refute json_response(mcp_search(conn), 200)["result"]["isError"]
      end

      text = mcp_text(conn)
      assert text =~ "Daily limit of 50 searches reached"
      refute text =~ "unavailable"
    end

    for tier <- ~w(personal starter pro) do
      test "#{tier} stays unmetered past the Free allowance", %{conn: conn, user: user} do
        insert(:subscription, user: user, tier: unquote(tier), status: "active")
        Engram.Cache.evict(:subscription, user.id)
        Engram.Billing.EntitlementCache.evict_all()

        assert Engram.Billing.cap(user, :ai_searches_per_day) == nil

        for _ <- 1..(@free_allowance + 1), do: assert(rest_search(conn).status == 200)
        refute json_response(mcp_search(conn), 200)["result"]["isError"]
      end
    end
  end

  test "create_note still succeeds on a spent budget", %{conn: conn, user: user, vault: vault} do
    cap!(user, 1)
    _spend = rest_search(conn)

    resp =
      post(conn, "/api/mcp", %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{
          "name" => "create_note",
          "arguments" => %{
            "title" => "Degrade",
            "content" => "body",
            "vault_id" => vault.id
          }
        }
      })

    # `auto_place_folder/4` runs a search for folder placement and IS charged,
    # but a spent budget must DEGRADE (default folder) rather than fail the
    # write. Refusing a note creation because the search budget is gone is a
    # worse product than an unplaced note.
    refute json_response(resp, 200)["result"]["isError"]
  end
end
