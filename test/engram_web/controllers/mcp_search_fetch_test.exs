defmodule EngramWeb.McpSearchFetchTest do
  @moduledoc "ChatGPT's `search` and `fetch`: OpenAI's shapes, who sees them, and vault scope."
  use EngramWeb.ConnCase, async: true

  alias Engram.MCP.Citations
  alias Engram.MCP.Tools

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Main", Ecto.UUID.generate())
    {:ok, other, _} = Engram.Vaults.register_vault(user, "Other", Ecto.UUID.generate())
    {:ok, key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)
    Engram.ServiceConfig.put_override(:mcp_search_fetch, true)
    %{user: user, vault: vault, other: other, key: key}
  end

  defp as(key), do: put_req_header(build_conn(), "authorization", "Bearer #{key}")

  defp note(user, vault, path, content) do
    attrs = %{"path" => path, "content" => content, "mtime" => 1.0}
    {:ok, note} = Engram.Notes.upsert_note(user, vault, attrs, actor: "api")
    note
  end

  defp fetch(key, id),
    do: (key |> as() |> call_tool("fetch", %{"id" => id}) |> json_response(200))["result"]

  defp search(key, query),
    do: (key |> as() |> call_tool("search", %{"query" => query}) |> json_response(200))["result"]

  defp listed(key, agent) do
    key
    |> as()
    |> put_req_header("user-agent", agent)
    |> post("/api/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})
    |> json_response(200)
    |> get_in(["result", "tools"])
    |> Enum.map(& &1["name"])
  end

  test "listed for ChatGPT alone, and only while the flag is on", ctx do
    assert ~w(search fetch) -- listed(ctx.key, "openai-mcp/1.0.0") == []
    assert listed(ctx.key, "claude-code/2.1.357") == Enum.map(Tools.wire_list(), & &1["name"])

    Engram.ServiceConfig.put_override(:mcp_search_fetch, false)
    refute Enum.any?(listed(ctx.key, "openai-mcp/1.0.0"), &(&1 in ~w(search fetch)))

    note = note(ctx.user, ctx.vault, "N.md", "text")
    assert inspect(fetch(ctx.key, "#{ctx.vault.id}/#{note.id}")) =~ "not available"
    assert inspect(search(ctx.key, "text")) =~ "not available"
  end

  test "fetch returns OpenAI's shape, as JSON text too, with no vault named", ctx do
    note = note(ctx.user, ctx.vault, "Dir/Plan.md", "# Plan\nship it")
    id = "#{ctx.vault.id}/#{note.id}"
    result = fetch(ctx.key, id)

    assert %{"id" => ^id, "title" => "Plan", "text" => "# Plan\nship it" <> _} =
             got = result["structuredContent"]

    assert got["url"] == EngramWeb.FrontendUrl.url("/v/#{ctx.vault.slug}/#{note.id}")
    assert got["metadata"] == %{"path" => "Dir/Plan.md", "vault" => "Main"}
    assert Jason.decode!(hd(result["content"])["text"]) == got
  end

  test "a long note comes in parts that join up, and an edit in between is refused", ctx do
    text = Enum.map_join(1..3_000, "\n", &"line #{&1} é")
    note = note(ctx.user, ctx.vault, "Long.md", text)
    whole = Engram.Notes.get_note_by_id(ctx.user, ctx.vault, note.id) |> elem(1)

    first = fetch(ctx.key, "#{ctx.vault.id}/#{note.id}")["structuredContent"]
    assert next = first["metadata"]["next_id"]
    # Said in the text as well: a client may not show the model `metadata`.
    assert first["text"] =~ "For the next part, fetch the id #{next}]"

    parts =
      first
      |> Stream.iterate(&fetch(ctx.key, &1["metadata"]["next_id"])["structuredContent"])
      |> Enum.reduce_while([], fn part, done ->
        step = if part["metadata"]["next_id"], do: :cont, else: :halt
        [text | _] = String.split(part["text"], "\n\n[This note goes on.")
        {step, [text | done]}
      end)

    assert parts |> Enum.reverse() |> Enum.join() == whole.content

    note(ctx.user, ctx.vault, "Long.md", text <> "\nmore")
    assert %{"isError" => true, "content" => [%{"text" => why} | _]} = fetch(ctx.key, next)
    assert why =~ "version_conflict"
  end

  test "ids that were never handed out are refused", ctx do
    note = note(ctx.user, ctx.vault, "E.md", "éé")
    id = "#{ctx.vault.id}/#{note.id}"
    {:ok, stored} = Engram.Notes.get_note_by_id(ctx.user, ctx.vault, note.id)
    hash = Engram.MCP.NotesPage.hash(stored.content)

    stranger = insert(:user)
    {:ok, stranger} = Engram.Crypto.ensure_user_dek(stranger)
    {:ok, theirs, _} = Engram.Vaults.register_vault(stranger, "Theirs", Ecto.UUID.generate())
    their_note = note(stranger, theirs, "T.md", "their text")

    for bad <- [
          "",
          "E.md",
          id <> "@1.#{hash}",
          id <> "@#{byte_size(stored.content)}.#{hash}",
          id <> "@99999.#{hash}",
          "#{theirs.id}/#{their_note.id}",
          "#{ctx.vault.id}/#{their_note.id}",
          "#{ctx.vault.id}/#{Ecto.UUID.generate()}",
          "#{Ecto.UUID.generate()}/#{note.id}",
          # Right note, wrong vault.
          "#{ctx.other.id}/#{note.id}"
        ] do
      assert fetch(ctx.key, bad)["isError"], bad
    end
  end

  test "a key limited to one vault cannot fetch from another", ctx do
    secret = note(ctx.user, ctx.other, "S.md", "secret text")
    id = "#{ctx.other.id}/#{secret.id}"
    assert fetch(ctx.key, id)["structuredContent"]["text"] =~ "secret text"

    {:ok, limited, row} = Engram.Accounts.create_api_key(ctx.user, "limited")

    Engram.Repo.insert_all("api_key_vaults", [
      %{api_key_id: Ecto.UUID.dump!(row.id), vault_id: Ecto.UUID.dump!(ctx.vault.id)}
    ])

    result = fetch(limited, id)
    assert result["isError"]
    refute inspect(result) =~ "secret text"
  end

  test "search rows carry id, title and url, and skip a hit with no note", ctx do
    hit = %{vault_id: ctx.vault.id, note_id: "n1", title: nil, source_path: "Dir/A b.canvas"}
    gone = %{hit | note_id: nil}
    foreign = %{hit | vault_id: Ecto.UUID.generate()}

    assert Citations.rows([hit, gone, foreign], [ctx.vault]) == [
             %{
               "id" => "#{ctx.vault.id}/n1",
               "title" => "A b",
               "url" => EngramWeb.FrontendUrl.url("/v/#{ctx.vault.slug}/n1")
             }
           ]
  end

  test "a blank search is refused", ctx do
    result = search(ctx.key, " ")
    assert result["isError"]
    assert result["_meta"]["engram.page/error_code"] == "invalid_arguments"
  end
end
