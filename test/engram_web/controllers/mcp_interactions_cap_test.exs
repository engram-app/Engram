defmodule EngramWeb.McpInteractionsCapTest do
  @moduledoc """
  `interactions_per_day`: every successful MCP `tools/call` but `list_vaults`
  spends one unit, whatever the credential. Driven through the real
  `POST /api/mcp` route (a path plug never sees MCP:
  docs/context/mcp-bypasses-path-shaped-plugs.md).
  """
  use EngramWeb.ConnCase, async: true

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, _vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user}
  end

  defp set_cap(user, n) do
    insert(:user_limit_override, user: user, key: "interactions_per_day", value: %{"v" => n})
    Engram.Billing.OverrideCache.evict(user.id)
  end

  defp call(conn, name \\ "list_tags", args \\ %{}) do
    conn
    |> post("/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => args}
    })
    |> json_response(200)
  end

  test "call number cap+1 is refused as a tool error that explains the limit", %{
    conn: conn,
    user: user
  } do
    set_cap(user, 2)

    refute call(conn)["result"]["isError"]
    refute call(conn)["result"]["isError"]

    result = call(conn)["result"]
    assert result["isError"] == true
    assert result["_meta"]["engram.page/error_code"] == "rate_limited"
    [%{"text" => text}] = result["content"]
    assert text =~ "Engram tool calls a day"
    assert text =~ ~r/\b2\b/
    assert text =~ ~r/00:00 UTC \(in about \d+h\)/
    refute text =~ ~r/upgrad|https?:/i
  end

  # The machine-readable key a client routes on ("upgrade", not "retry"), the
  # MCP twin of the REST 402's `limit_key`; the text stays plain words.
  test "the refusal carries the limit key in _meta, not the text", %{conn: conn, user: user} do
    set_cap(user, 1)
    refute call(conn)["result"]["isError"]

    result = call(conn)["result"]
    assert result["isError"] == true
    assert result["_meta"]["engram.page/limit_key"] == "interactions_per_day"
    assert result["_meta"]["engram.page/error_code"] == "rate_limited"
    refute hd(result["content"])["text"] =~ "interactions_per_day"
  end

  test "a read of no paths spends nothing", %{conn: conn, user: user} do
    set_cap(user, 1)
    for _ <- 1..3, do: refute(call(conn, "get_notes", %{"paths" => []})["result"]["isError"])
    refute call(conn)["result"]["isError"]
  end

  test "a read tool is refused too, not only search", %{conn: conn, user: user} do
    set_cap(user, 1)
    call(conn, "list_tags")
    assert call(conn, "list_tags")["result"]["isError"] == true
  end

  # Reviewer recommendation (PR 2875): clients call list_vaults at the start
  # of every session and to recover a lost vault, so it neither spends a unit
  # nor is refused.
  test "list_vaults is free and still answers when capped", %{conn: conn, user: user} do
    set_cap(user, 1)

    for _ <- 1..3, do: refute(call(conn, "list_vaults")["result"]["isError"])

    # The one unit is still there.
    refute call(conn)["result"]["isError"]
    assert call(conn)["result"]["isError"] == true
    refute call(conn, "list_vaults")["result"]["isError"]
  end

  # A model retrying a wrong path must not burn the day on errors.
  test "a call that ends in a tool error spends nothing", %{conn: conn, user: user} do
    set_cap(user, 1)

    for _ <- 1..3 do
      result = call(conn, "rename_note", %{"old_path" => "nope.md", "new_path" => "x.md"})
      assert result["result"]["isError"] == true
      assert result["result"]["_meta"]["engram.page/error_code"] != "rate_limited"
    end

    refute call(conn)["result"]["isError"]
    assert call(conn)["result"]["isError"] == true
  end

  test "an unlimited override never refuses", %{conn: conn, user: user} do
    set_cap(user, -1)
    for _ <- 1..5, do: refute(call(conn)["result"]["isError"])
  end

  test "tools/list and initialize are not interactions", %{conn: conn, user: user} do
    set_cap(user, 1)

    for method <- ["tools/list", "ping"] do
      conn
      |> post("/api/mcp", %{"jsonrpc" => "2.0", "id" => 2, "method" => method, "params" => %{}})
      |> json_response(200)
    end

    refute call(conn)["result"]["isError"]
  end

  describe "REST, personal API key" do
    test "spends the same bucket, then 402 names the limit and the upgrade URL", %{
      conn: conn,
      user: user
    } do
      set_cap(user, 2)

      assert conn |> get("/api/tags") |> response(200)
      # One MCP call and one REST call share the bucket.
      refute call(conn)["result"]["isError"]

      body = conn |> get("/api/tags") |> json_response(402)
      assert body["error"] == "limit_exceeded"
      assert body["limit_key"] == "interactions_per_day"
      assert body["limit"] == 2
      assert body["upgrade_url"] == Application.fetch_env!(:engram, :upgrade_url)
    end

    # The budget is per user, not per credential: minting a second key must
    # not hand out a fresh 60.
    test "a second API key of the same user shares the bucket", %{conn: conn, user: user} do
      set_cap(user, 1)
      {:ok, other_key, _} = Engram.Accounts.create_api_key(user, "k2")

      assert conn |> get("/api/tags") |> response(200)

      body =
        build_conn()
        |> put_req_header("authorization", "Bearer #{other_key}")
        |> get("/api/tags")
        |> json_response(402)

      assert body["limit_key"] == "interactions_per_day"
    end

    test "a failed request (404) spends nothing", %{conn: conn, user: user} do
      set_cap(user, 1)

      for _ <- 1..3, do: assert(conn |> get("/api/notes/nope.md") |> response(404))

      assert conn |> get("/api/tags") |> response(200)
      assert conn |> get("/api/tags") |> response(402)
    end

    test "account routes stay reachable when capped", %{conn: conn, user: user} do
      set_cap(user, 1)
      get(conn, "/api/tags")
      assert conn |> get("/api/me") |> response(200)
    end

    # The Obsidian plugin still offers "authenticate with a token" on every
    # plan, so a Free user can sync with a personal API key. Its REST sync
    # (manifest, changes, attachments, uploads) must not spend the MCP/API
    # budget, or a first sync of a few hundred notes 402s after 60 requests.
    test "the Obsidian plugin syncing with an API key is not metered", %{
      conn: conn,
      user: user
    } do
      set_cap(user, 1)

      for _ <- 1..3 do
        assert conn
               |> put_req_header("x-plugin-version", "9.9.9")
               |> get("/api/tags")
               |> response(200)
      end

      # The plugin's requests left the bucket untouched.
      assert conn |> get("/api/tags") |> response(200)
      assert conn |> get("/api/tags") |> response(402)
    end

    test "a Clerk/device-style credential is never metered here", %{user: user} do
      set_cap(user, 1)

      for _ <- 1..3 do
        assert build_conn()
               |> authenticate(user)
               |> get("/api/tags")
               |> response(200)
      end
    end
  end
end
