defmodule EngramWeb.McpMentionsTest do
  @moduledoc "What ChatGPT's own screens call: the @ picker and the account label."
  use EngramWeb.ConnCase, async: true

  alias Engram.DailyBudget
  alias Engram.MCP.Tools

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Main", Ecto.UUID.generate())
    {:ok, other, _} = Engram.Vaults.register_vault(user, "Other", Ecto.UUID.generate())
    {:ok, key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)
    Engram.ServiceConfig.put_override(:mcp_mentions, true)
    Engram.ServiceConfig.put_override(:mcp_profile, true)
    %{user: user, vault: vault, other: other, key: key}
  end

  defp as(key), do: put_req_header(build_conn(), "authorization", "Bearer #{key}")

  defp rpc(key, method, params \\ %{}, agent \\ "openai-mcp/1.0.0") do
    key
    |> as()
    |> put_req_header("user-agent", agent)
    |> post("/api/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    |> json_response(200)
    |> Map.fetch!("result")
  end

  # `server/discover`, the handshake of the 2026-07-28 revision.
  defp discover(key) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    key
    |> as()
    |> put_req_header("mcp-protocol-version", "2026-07-28")
    |> post("/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "server/discover",
      "params" => %{"_meta" => meta}
    })
    |> json_response(200)
    |> get_in(["result", "capabilities", "extensions"])
  end

  defp call(key, tool, args \\ %{}),
    do: (key |> as() |> call_tool(tool, args) |> json_response(200))["result"]

  defp items(key, query),
    do: call(key, "mention_notes", %{"query" => query})["structuredContent"]["items"]

  defp note(user, vault, path) do
    attrs = %{"path" => path, "content" => "body of #{path}", "mtime" => 1.0}
    {:ok, note} = Engram.Notes.upsert_note(user, vault, attrs, actor: "api")
    note
  end

  # A key that reaches `vault` alone.
  defp limited_key(user, vault) do
    {:ok, key, row} = Engram.Accounts.create_api_key(user, "limited")

    Engram.Repo.insert_all("api_key_vaults", [
      %{api_key_id: Ecto.UUID.dump!(row.id), vault_id: Ecto.UUID.dump!(vault.id)}
    ])

    key
  end

  test "typing finds notes by name in every vault, as links that can be read", ctx do
    note(ctx.user, ctx.vault, "Work/Launch plan.md")
    note(ctx.user, ctx.other, "Launch party.md")
    note(ctx.user, ctx.vault, "Groceries.md")

    items = items(ctx.key, "launch")

    assert Enum.sort(Enum.map(items, & &1["name"])) ==
             ["Main › Work/Launch plan.md", "Other › Launch party.md"]

    for item <- items do
      assert item["type"] == "resource_link"

      assert [%{"text" => "body of " <> _}] =
               rpc(ctx.key, "resources/read", %{"uri" => item["uri"]})["contents"]
    end
  end

  test "nothing typed yet offers the notes changed last", ctx do
    note(ctx.user, ctx.vault, "One.md")
    assert [%{"name" => "Main › One.md"}] = items(ctx.key, "")

    # One vault with a full list must not hide a newer note in the next.
    for i <- 1..20, do: note(ctx.user, ctx.vault, "Old #{i}.md")
    note(ctx.user, ctx.other, "Newest.md")
    assert [%{"name" => "Other › Newest.md"} | rest] = items(ctx.key, "")
    assert length(rest) == 19
  end

  test "a key limited to one vault is offered nothing from another", ctx do
    note(ctx.user, ctx.vault, "Launch plan.md")
    note(ctx.user, ctx.other, "Launch party.md")
    key = limited_key(ctx.user, ctx.other)

    for query <- ["launch", ""], do: assert([%{"name" => "Launch party.md"}] = items(key, query))
  end

  test "typing and the account label spend no daily interactions", ctx do
    insert(:user_limit_override, user: ctx.user, key: "interactions_per_day", value: %{"v" => 5})
    Engram.Billing.OverrideCache.evict(ctx.user.id)
    before = DailyBudget.usage(ctx.user, :interactions_per_day)
    items(ctx.key, "x")
    call(ctx.key, "get_account")
    assert DailyBudget.usage(ctx.user, :interactions_per_day) == before

    call(ctx.key, "list_folder", %{"vault_id" => ctx.vault.id})
    refute DailyBudget.usage(ctx.user, :interactions_per_day) == before
  end

  test "fast typing past the budget gets empty answers, not errors", ctx do
    note(ctx.user, ctx.vault, "Launch plan.md")
    # Builds the name index, so the burst is all fast searches.
    items(ctx.key, "warm")
    EngramWeb.RateLimiter.await_fresh_window!()
    # 65 > two windows' worth (2 x 30), so a burst over one window edge still
    # has at least 5 refused.
    results = for _ <- 1..65, do: items(ctx.key, "launch")
    assert [%{"name" => "Main › Launch plan.md"}] = hd(results)
    assert Enum.count(results, &(&1 == [])) >= 5
  end

  test "a vault name that cannot be read is left out of the label", ctx do
    vaults = [%{is_default: true, name: nil}]
    assert {:ok, _, %{"id" => _} = payload} = Engram.MCP.Profile.get(ctx.user, vaults, %{})
    assert Map.keys(payload) == ["id"]
  end

  test "the account label is stable, differs by account and holds no email", ctx do
    result = call(ctx.key, "get_account")
    assert %{"id" => "acct_" <> _ = id, "nickname" => "Main"} = got = result["structuredContent"]
    assert Map.keys(got) == ["id", "nickname"]
    assert Jason.decode!(hd(result["content"])["text"]) == got

    {:ok, second, _} = Engram.Accounts.create_api_key(ctx.user, "second")
    assert call(second, "get_account")["structuredContent"]["id"] == id

    {:ok, stranger, _} = Engram.Accounts.create_api_key(insert(:user), "k")
    refute call(stranger, "get_account")["structuredContent"]["id"] == id
  end

  test "declared and listed for ChatGPT, and gone with the flags off", ctx do
    init = %{"protocolVersion" => "2025-11-25", "capabilities" => %{}}

    names = fn agent ->
      Enum.map(rpc(ctx.key, "tools/list", %{}, agent)["tools"], & &1["name"])
    end

    declared = fn -> rpc(ctx.key, "initialize", init)["capabilities"]["extensions"] end

    assert declared.() ==
             %{"openai/mentions" => %{"searchTool" => "mention_notes", "searchHint" => "notes"}}

    assert discover(ctx.key)["openai/mentions"]["searchTool"] == "mention_notes"
    assert ~w(mention_notes get_account) -- names.("openai-mcp/1.0.0") == []
    assert names.("claude-code/2.1.357") == Enum.map(Tools.wire_list(), & &1["name"])

    account = Enum.find(rpc(ctx.key, "tools/list")["tools"], &(&1["name"] == "get_account"))
    assert account["_meta"]["openai/profile"] == true

    Engram.ServiceConfig.put_override(:mcp_mentions, false)
    Engram.ServiceConfig.put_override(:mcp_profile, false)
    assert declared.() == nil
    refute Map.has_key?(discover(ctx.key) || %{}, "openai/mentions")

    assert ~w(mention_notes get_account) -- names.("openai-mcp/1.0.0") ==
             ~w(mention_notes get_account)

    assert inspect(call(ctx.key, "mention_notes", %{"query" => "x"})) =~ "not available"
    assert inspect(call(ctx.key, "get_account")) =~ "not available"
  end
end
