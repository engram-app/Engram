defmodule EngramWeb.McpControllerTest do
  use EngramWeb.ConnCase, async: true

  import Engram.QdrantFilterView

  alias Engram.QdrantStub
  alias Engram.Vaults.SeqGate

  # ---------------------------------------------------------------------------
  # Setup: authenticated connection + seeded notes
  # ---------------------------------------------------------------------------

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    # Use the public register_vault path so name_ciphertext is real and
    # decrypts back to "Test Vault" — not random factory bytes.
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test Vault", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    authed = put_req_header(conn, "authorization", "Bearer #{api_key}")

    # Seed some notes for read tool tests
    Engram.Notes.upsert_note(
      user,
      vault,
      %{
        "path" => "Health/Supplements.md",
        "content" =>
          "---\ntags: [health, supplements]\n---\n# Supplements\n\n## Shopping List\n\n- Omega 3\n- Vitamin D\n\n## Notes\n\nTake with food.",
        "mtime" => 1_000.0
      },
      actor: "api"
    )

    Engram.Notes.upsert_note(
      user,
      vault,
      %{
        "path" => "Health/Exercise.md",
        "content" => "---\ntags: [health, fitness]\n---\n# Exercise\n\nDaily routine.",
        "mtime" => 1_000.0
      },
      actor: "api"
    )

    Engram.Notes.upsert_note(
      user,
      vault,
      %{
        "path" => "Work/Project.md",
        "content" => "---\ntags: [work]\n---\n# Project\n\nProject notes.",
        "mtime" => 1_000.0
      },
      actor: "api"
    )

    %{conn: authed, user: user, vault: vault}
  end

  # Helper to make JSON-RPC calls
  defp jsonrpc(conn, method, params \\ %{}) do
    post(conn, "/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => params
    })
  end

  # `call_tool/3` and `tool_text/1` come from EngramWeb.ConnCase.

  describe "large reply compression" do
    test "gzips a large read_notes reply, not a small one",
         %{conn: conn, user: user, vault: vault} do
      content = String.duplicate("A line of note text.\n", 3_000)

      {:ok, _} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{"path" => "Big.md", "content" => content, "mtime" => 1_000.0},
          actor: "api"
        )

      conn = put_req_header(conn, "accept-encoding", "br, gzip")

      big = call_tool(conn, "read_notes", %{"paths" => ["Big.md"]})
      assert get_resp_header(big, "content-encoding") == ["gzip"]
      assert big.resp_body |> :zlib.gunzip() |> Jason.decode!() |> Map.has_key?("result")

      small = jsonrpc(conn, "ping")
      assert get_resp_header(small, "content-encoding") == []
    end
  end

  # Argument validation is a Tool Execution Error, not a Protocol Error: the
  # MCP spec reserves protocol errors for an unknown tool or a malformed
  # request, and routes anything the model could fix by retrying with
  # different arguments through `isError: true` so it can self-correct.
  defp assert_tool_error(resp) do
    refute resp["error"],
           "expected a tool execution error, got a protocol error: #{inspect(resp["error"])}"

    assert resp["result"]["isError"] == true
  end

  # =========================================================================
  # Protocol tests
  # =========================================================================

  describe "MCP protocol" do
    test "initialize returns server info and capabilities", %{conn: conn} do
      conn = jsonrpc(conn, "initialize")
      resp = json_response(conn, 200)

      assert resp["jsonrpc"] == "2.0"
      assert resp["id"] == 1
      assert resp["result"]["protocolVersion"] == "2025-03-26"
      assert resp["result"]["serverInfo"]["name"] == "engram"
      assert resp["result"]["capabilities"]["tools"]
    end

    test "tools/list returns 15 tools", %{conn: conn} do
      conn = jsonrpc(conn, "tools/list")
      resp = json_response(conn, 200)

      tools = resp["result"]["tools"]
      assert length(tools) == 15

      names = Enum.map(tools, & &1["name"])

      assert names ==
               ~w(list_vaults search_notes list_properties list_folder read_notes create_note
                  write_note append_to_note edit_note update_frontmatter move_item delete_item
                  restore_deleted upload_attachment send_feedback)

      # Each tool has required fields
      Enum.each(tools, fn t ->
        assert is_binary(t["name"])
        assert is_binary(t["description"])
        assert is_map(t["inputSchema"])
        assert is_binary(t["title"])
        assert is_boolean(t["annotations"]["readOnlyHint"])
        assert t["annotations"]["title"] == t["title"]
      end)
    end

    test "unknown method returns -32_601", %{conn: conn} do
      conn = jsonrpc(conn, "nonexistent/method")
      resp = json_response(conn, 200)

      assert resp["error"]["code"] == -32_601
      assert resp["error"]["message"] =~ "Method not found"
    end

    test "missing jsonrpc field returns -32_600", %{conn: conn} do
      conn = post(conn, "/api/mcp", %{"id" => 1, "method" => "initialize"})
      resp = json_response(conn, 200)

      assert resp["error"]["code"] == -32_600
    end

    test "notification (no id) returns 202", %{conn: conn} do
      conn =
        post(conn, "/api/mcp", %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert conn.status == 202
    end

    test "unknown tool returns -32_602", %{conn: conn} do
      conn = call_tool(conn, "nonexistent_tool", %{})
      resp = json_response(conn, 200)

      assert resp["error"]["code"] == -32_602
      assert resp["error"]["message"] =~ "Unknown tool"
    end

    # Adversarial-review finding: a non-binary "name" (e.g. a bare JSON
    # object) can't match any tool, so Tools.get/1 correctly returns :error
    # — but interpolating it straight into "Unknown tool: #{name}" crashed,
    # since Map doesn't implement String.Chars.
    test "unknown tool with a non-string name returns -32_602, not a 500", %{conn: conn} do
      conn = call_tool(conn, %{"foo" => "bar"}, %{})
      resp = json_response(conn, 200)

      assert resp["error"]["code"] == -32_602
      assert resp["error"]["message"] =~ "Unknown tool"
    end

    # #1491/#1492 — a caller (any MCP client) that sends the wrong argument
    # name for a required param, e.g. "path" instead of the schema's
    # "folder", used to silently fall through to the handler's `|| ""`
    # default and operate on the vault root with no error. Required params
    # must be validated against inputSchema before the handler ever runs.
    # Targets create_folder, whose `folder` is required. list_folder's is
    # optional; its copy of this guard is the #1492 test below.
    test "tools/call with a missing required argument returns a tool error, not a silent default",
         %{
           conn: conn
         } do
      conn = call_tool(conn, "create_folder", %{"path" => "Health"})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ ~s(Unknown argument "path" for create_folder)
      assert tool_text(conn) =~ "Valid arguments: folder"
    end

    # `vault_id` used to be one of the stray arguments this rejected, but the
    # server's own "instructions" tell every model to pass vault_id on EVERY
    # call (see server/discover above) — a vault-scoping-exempt tool getting
    # it back and erroring is the server contradicting its own instructions.
    # Ruled: drop `vault_id` before validation for exempt tools only; every
    # OTHER undeclared key is still rejected, proven by "foo" below.
    test "a stray argument (other than vault_id) on a tool that takes none says so plainly", %{
      conn: conn
    } do
      conn = call_tool(conn, "list_vaults", %{"foo" => "x"})

      assert_tool_error(json_response(conn, 200))

      assert tool_text(conn) =~
               ~s(Unknown argument "foo" for list_vaults. list_vaults takes no arguments.)
    end

    test "vault_id on a vault-scoping-exempt tool is dropped, not rejected", %{conn: conn} do
      conn = call_tool(conn, "list_vaults", %{"vault_id" => "x"})
      resp = json_response(conn, 200)

      refute resp["error"]
      refute resp["result"]["isError"]
      assert tool_text(conn) =~ "Test Vault"
    end

    # A caller-supplied key name is echoed straight into the error message,
    # so an adversarial or buggy client sending an enormous key must not
    # blow up the response body it caused.
    test "an unknown argument key is truncated to 64 chars in the error message", %{conn: conn} do
      long_key = String.duplicate("k", 500)
      conn = call_tool(conn, "list_vaults", %{long_key => "x"})

      text = tool_text(conn)
      truncated = String.duplicate("k", 64) <> "..."

      assert text =~ ~s(Unknown argument "#{truncated}" for list_vaults)
      refute text =~ long_key
    end

    test "at most 10 unknown argument keys are echoed, with a count for the rest", %{conn: conn} do
      stray = for i <- 1..15, into: %{}, do: {"stray#{i}", "x"}
      conn = call_tool(conn, "list_vaults", stray)

      text = tool_text(conn)
      echoed = Regex.scan(~r/"stray\d+"/, text) |> List.flatten() |> Enum.uniq()

      assert length(echoed) == 10
      assert text =~ "and 5 more"
    end

    # #1492 REOPENED by task 3.5, closed for good here: making list_folder's
    # `folder` optional meant the required-arg check above no longer applies
    # to it, so an undeclared key like "path" fell all the way through to the
    # handler's `|| ""` default and silently returned the vault root instead
    # of erroring. Closed at the shared dispatch choke point for every tool,
    # not patched on list_folder alone: validate_tool_args now rejects any
    # argument key a tool's inputSchema does not declare (and does not list
    # as a hidden_params alias), before the handler ever runs.
    test "tools/call with an undeclared argument key is a tool error naming it, not a silent default",
         %{conn: conn} do
      conn = call_tool(conn, "list_folder", %{"path" => "Health"})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      text = tool_text(conn)
      assert text =~ ~s(Unknown argument "path" for list_folder.)
      assert text =~ "Valid arguments:"
      assert text =~ "folder"
      assert text =~ "recursive"
      # Proves the handler never ran: a silent default would have listed the
      # vault root's folders instead of erroring.
      refute text =~ "**Folder:**"
    end

    # A rejected call now answers 200 with `isError: true` rather than a
    # JSON-RPC error, so the response shape alone no longer proves the handler
    # never ran. Assert the vault is untouched as well — this is the case
    # #1491/#1492 was about.
    test "delete_folder with a missing required argument returns a tool error, not a vault-root delete",
         %{conn: conn} do
      rejected = call_tool(conn, "delete_folder", %{"path" => "Health", "recursive" => true})
      resp = json_response(rejected, 200)

      assert_tool_error(resp)
      assert tool_text(rejected) =~ "folder"

      assert tool_text(call_tool(conn, "list_folder", %{"folder" => "Health"})) =~
               "Supplements.md"
    end

    test "delete_folder with an explicit null for the required argument returns a tool error, not a vault-root delete",
         %{conn: conn} do
      conn = call_tool(conn, "delete_folder", %{"folder" => nil, "recursive" => true})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "folder"
    end

    test "tools/call with non-object arguments returns a tool error, not a 500", %{conn: conn} do
      conn = call_tool(conn, "delete_folder", "oops")
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "object"
    end

    # Adversarial-review finding: a zero-required-arg tool (list_tags has no
    # required properties at all) previously let non-object `arguments`
    # through unrejected, since the old check only ever inspected the
    # tool's `required` list — empty for this tool, so nothing was "missing".
    # It then crashed downstream in resolve_mcp_vault's `args["vault_id"]`.
    test "tools/call with non-object arguments on a zero-required-arg tool returns a tool error, not a 500",
         %{conn: conn} do
      conn = call_tool(conn, "list_tags", "oops")
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "object"
    end

    test "create_folder with the wrong JSON type for a required string arg returns a tool error, not a generic FunctionClauseError",
         %{conn: conn} do
      conn = call_tool(conn, "create_folder", %{"folder" => 123})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "folder"
    end

    test "read_notes with the wrong JSON type for a required array arg returns a tool error", %{
      conn: conn
    } do
      conn = call_tool(conn, "read_notes", %{"paths" => "Health/Supplements.md"})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "paths"
    end

    test "read_notes with an undeclared argument key is a tool error naming it", %{conn: conn} do
      conn = call_tool(conn, "read_notes", %{"path" => "Health/Supplements.md"})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      text = tool_text(conn)
      assert text =~ ~s(Unknown argument "path" for read_notes.)
      assert text =~ "paths"
    end

    # Adversarial-review finding: the array-typed check only validated
    # `is_list/1`, not each element's declared `items` type. `paths` is
    # declared `array of string`, so an array of numbers must still be
    # rejected instead of reaching read_notes' own redundant handler-side
    # check.
    test "read_notes with wrong-typed elements inside a correctly-shaped array returns a tool error",
         %{conn: conn} do
      conn = call_tool(conn, "read_notes", %{"paths" => [1, 2, 3]})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "paths"
    end

    # Adversarial-review finding: only REQUIRED args were type-checked —
    # `vault_id` is optional on nearly every tool, so a wrong-typed vault_id
    # (e.g. a number instead of the schema's string/uuid) used to be treated
    # as silently absent by `is_binary(args["vault_id"])` checks downstream,
    # not rejected — the same silent-wrong-target failure class #1491/#1492
    # targeted, just for an optional field.
    test "an optional argument with the wrong JSON type returns a tool error, not silent fallback",
         %{
           conn: conn
         } do
      conn = call_tool(conn, "search_notes", %{"query" => "anything", "vault_id" => 12_345})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "vault_id"
    end

    # An over-long query is a fixable caller error, not "Search unavailable."
    test "search_notes and suggest_folder refuse an over-long query with its limit",
         %{conn: conn} do
      long = String.duplicate("a", Engram.Search.max_query_bytes() + 1)

      # Each names its own parameter (re-review N6).
      for {tool, args, param} <- [
            {"search_notes", %{"query" => long}, "query:"},
            {"suggest_folder", %{"description" => long}, "description:"}
          ] do
        resp = call_tool(conn, tool, args)
        assert_tool_error(json_response(resp, 200))
        assert tool_text(resp) =~ "bytes", tool
        assert tool_text(resp) =~ param, tool
      end
    end

    # Proves the fix lives at the shared dispatch choke point, not as a
    # per-tool patch that happens to cover list_folder/delete_folder/
    # create_folder/read_notes and nothing else.
    test "every tool with required arguments rejects an empty arguments map with a tool error", %{
      conn: conn
    } do
      tools_with_required =
        Enum.filter(Engram.MCP.Tools.all_callable(), fn t ->
          (t.inputSchema["required"] || []) != []
        end)

      assert tools_with_required != []

      Enum.each(tools_with_required, fn tool ->
        result_conn = call_tool(conn, tool.name, %{})
        resp = json_response(result_conn, 200)

        assert resp["result"]["isError"] == true,
               "expected #{tool.name} to reject an empty arguments map, got: #{inspect(resp)}"
      end)
    end

    test "unauthenticated request returns 401" do
      conn = build_conn()

      conn =
        post(conn, "/api/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize"
        })

      assert json_response(conn, 401)
    end
  end

  # =========================================================================
  # Vault tool tests
  # =========================================================================

  describe "list_vaults tool" do
    test "returns list of vaults", %{conn: conn} do
      conn = call_tool(conn, "list_vaults")
      text = tool_text(conn)

      assert text =~ "(default)"
      assert text =~ "ID:"
    end
  end

  describe "set_vault tool" do
    test "without vault_id explains MCP keeps no active-vault state", %{conn: conn} do
      conn = call_tool(conn, "set_vault")
      text = tool_text(conn)

      # It must NOT claim an active vault was set (MCP is stateless — #985).
      refute text =~ "Active vault:"
      assert text =~ "no active-vault state"
      assert text =~ "list_vaults"
    end

    test "with valid vault_id validates it and echoes the id to thread",
         %{conn: conn, user: user} do
      {:ok, vault} = Engram.Vaults.get_default_vault(user)
      conn = call_tool(conn, "set_vault", %{"vault_id" => vault.id})
      text = tool_text(conn)

      refute text =~ "Active vault:"
      assert text =~ vault.name
      assert text =~ vault.id
    end

    test "with invalid vault_id returns error", %{conn: conn} do
      conn = call_tool(conn, "set_vault", %{"vault_id" => "00000000-0000-0000-0000-000000999999"})
      text = tool_text(conn)

      assert text =~ "Error:"
    end

    test "with a malformed (non-UUID) vault_id returns a clean error, not a cast crash",
         %{conn: conn} do
      conn = call_tool(conn, "set_vault", %{"vault_id" => "not-a-uuid"})
      text = tool_text(conn)

      assert text =~ "Vault not found"
    end
  end

  # =========================================================================
  # Multi-vault selection — regression for #985 (set_vault was cosmetic; reads
  # silently hit the default vault). The account here owns two vaults.
  # =========================================================================

  describe "MCP multi-vault selection (#985)" do
    # Self-contained fresh user (not the single-vault main-setup user, whose
    # vaults_cap is already resolved at 1). Override is inserted BEFORE any
    # register_vault so the cap resolves at 10 from the first call.
    setup do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})

      {:ok, default, _} = Engram.Vaults.register_vault(user, "Personal", Ecto.UUID.generate())
      {:ok, vault_b, _} = Engram.Vaults.register_vault(user, "Health", Ecto.UUID.generate())
      {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "multi-key")
      lift_api_rps_cap!(user)

      # A note that lives ONLY in the default vault.
      Engram.Notes.upsert_note(
        user,
        default,
        %{
          "path" => "Health/Supplements.md",
          "content" => "# Supplements\n\nOmega 3.",
          "mtime" => 1_000.0
        },
        actor: "api"
      )

      # A note that lives ONLY in vault_b, in a folder the default vault lacks.
      Engram.Notes.upsert_note(
        user,
        vault_b,
        %{
          "path" => "Journal/Checkup.md",
          "content" => "# Checkup\n\nBlood pressure noted.",
          "mtime" => 1_000.0
        },
        actor: "api"
      )

      authed = build_conn() |> put_req_header("authorization", "Bearer #{api_key}")
      %{conn: authed, user: user, vault_b: vault_b, default: default}
    end

    test "a navigation read with no vault_id fails loud instead of silently using the default",
         %{conn: conn} do
      conn = call_tool(conn, "list_folders")
      resp = json_response(conn, 200)

      assert resp["result"]["isError"] == true
      text = tool_text(conn)
      assert text =~ "more than one vault"
      assert text =~ "list_vaults"
    end

    test "search_notes with no vault_id routes to cross-vault, not the multi-vault guard",
         %{conn: conn} do
      # Unlike navigation reads, a bare search spans every vault the credential
      # can reach. Search execution needs Qdrant/embedder (absent in unit tests),
      # so the tool errors — but crucially NOT with the navigation fail-loud
      # guard, which proves it routed INTO search rather than refusing. The
      # trapped search-unavailable log is expected here and captured.
      {searched, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          call_tool(conn, "search_notes", %{"query" => "anything"})
        end)

      text = tool_text(searched)
      refute text =~ "more than one vault"
      refute text =~ "specify which"
    end

    test "a read targets the requested non-default vault", %{conn: conn, vault_b: vault_b} do
      conn = call_tool(conn, "list_folder", %{"folder" => "Journal", "vault_id" => vault_b.id})
      text = tool_text(conn)

      assert text =~ "Checkup"
      refute text =~ "Error"
    end

    test "requesting vault B does NOT leak the default vault's content",
         %{conn: conn, vault_b: vault_b} do
      # The default vault has Health/Supplements.md; vault_b has no Health folder.
      conn = call_tool(conn, "list_folder", %{"folder" => "Health", "vault_id" => vault_b.id})
      text = tool_text(conn)

      refute text =~ "Supplements"
    end

    test "requesting the default vault explicitly still returns its content",
         %{conn: conn, default: default} do
      conn = call_tool(conn, "list_folder", %{"folder" => "Health", "vault_id" => default.id})
      text = tool_text(conn)

      assert text =~ "Supplements"
    end

    test "an unknown vault_id fails loud (no silent default fallback)", %{conn: conn} do
      conn =
        call_tool(conn, "list_folder", %{
          "folder" => "Health",
          "vault_id" => "00000000-0000-0000-0000-000000000000"
        })

      resp = json_response(conn, 200)
      assert resp["result"]["isError"] == true
      assert tool_text(conn) =~ "Vault not found"
    end

    test "list_vaults advertises every vault for an unrestricted credential",
         %{conn: conn, vault_b: vault_b, default: default} do
      conn = call_tool(conn, "list_vaults")
      text = tool_text(conn)

      assert text =~ to_string(vault_b.id)
      assert text =~ to_string(default.id)
    end
  end

  # =========================================================================
  # Read tool tests (no Qdrant needed)
  # =========================================================================

  describe "list_tags tool" do
    test "returns tags with counts", %{conn: conn} do
      conn = call_tool(conn, "list_tags")
      text = tool_text(conn)

      assert text =~ "| Tag | Count |"
      assert text =~ "health"
      assert text =~ "supplements"
      assert text =~ "fitness"
      # health appears in 2 notes
      assert text =~ "| health | 2 |"
    end
  end

  describe "list_folders tool" do
    test "returns folders with counts", %{conn: conn} do
      conn = call_tool(conn, "list_folders")
      text = tool_text(conn)

      assert text =~ "| Folder | Notes |"
      assert text =~ "| Health | 2 |"
      assert text =~ "| Work | 1 |"
    end
  end

  describe "create_folder tool" do
    test "creates an empty folder marker and returns success", %{conn: conn} do
      conn = call_tool(conn, "create_folder", %{"folder" => "Projects"})
      text = tool_text(conn)

      assert text =~ "Projects"
      assert text =~ "Created"
    end

    test "is idempotent — calling twice still succeeds", %{conn: conn} do
      conn = call_tool(conn, "create_folder", %{"folder" => "Ideas"})
      assert tool_text(conn) =~ "Ideas"

      conn = call_tool(conn, "create_folder", %{"folder" => "Ideas"})
      assert tool_text(conn) =~ "Ideas"
    end

    test "rejects empty folder string", %{conn: conn} do
      conn = call_tool(conn, "create_folder", %{"folder" => ""})
      text = tool_text(conn)

      assert text =~ "folder"
    end

    # Missing (not just empty) required args are now caught at the dispatch
    # layer, before the handler runs — see #1491/#1492.
    test "rejects missing folder param", %{conn: conn} do
      conn = call_tool(conn, "create_folder", %{})
      resp = json_response(conn, 200)

      assert_tool_error(resp)
      assert tool_text(conn) =~ "folder"
    end
  end

  describe "list_folder tool" do
    test "returns notes in a folder", %{conn: conn} do
      conn = call_tool(conn, "list_folder", %{"folder" => "Health"})
      text = tool_text(conn)

      assert text =~ "**Folder:** Health"
      assert text =~ "Supplements"
      assert text =~ "Exercise"
    end

    test "returns message for empty folder", %{conn: conn} do
      conn = call_tool(conn, "list_folder", %{"folder" => "Nonexistent"})
      text = tool_text(conn)

      assert text =~ "No notes found in folder: Nonexistent"
    end
  end

  describe "get_note tool" do
    test "returns full note content", %{conn: conn} do
      conn = call_tool(conn, "get_note", %{"source_path" => "Health/Supplements.md"})
      text = tool_text(conn)

      assert text =~ "# Supplements"
      assert text =~ "**Path:** Health/Supplements.md"
      assert text =~ "**Folder:** Health"
      assert text =~ "Omega 3"
    end

    test "returns not found for missing note", %{conn: conn} do
      conn = call_tool(conn, "get_note", %{"source_path" => "Missing/Note.md"})

      # isError, not a success blob saying "not found" (#1660). The caller
      # named one specific note; not having it is a failed call. read_notes is
      # the batch case and keeps per-path `found` flags instead.
      assert_tool_error(json_response(conn, 200))
      assert tool_text(conn) =~ "Note not found: Missing/Note.md"
    end

    test "does not re-inject title/tags already in the decrypted body (#731)", %{conn: conn} do
      # Seeded note has frontmatter `tags: [...]` + a `# Supplements` H1.
      conn = call_tool(conn, "get_note", %{"source_path" => "Health/Supplements.md"})
      text = tool_text(conn)

      refute text =~ "**Tags:**", "tags live in frontmatter; must not be re-injected"
      assert Enum.count(String.split(text, "\n"), &(&1 == "# Supplements")) == 1
    end
  end

  # =========================================================================
  # Write tool tests (no Qdrant needed)
  # =========================================================================

  describe "write_note tool" do
    test "creates a new note", %{conn: conn} do
      conn =
        call_tool(conn, "write_note", %{
          "path" => "New/Note.md",
          "content" => "# New Note\n\nContent here."
        })

      text = tool_text(conn)
      assert text =~ "Note saved: New/Note.md"

      # Verify it exists
      conn = call_tool(build_authed(conn), "get_note", %{"source_path" => "New/Note.md"})
      assert tool_text(conn) =~ "Content here."
    end
  end

  describe "append_to_note tool" do
    test "appends to existing note", %{conn: conn} do
      conn =
        call_tool(conn, "append_to_note", %{
          "path" => "Health/Supplements.md",
          "text" => "\n## New Section\n\nAppended content."
        })

      text = tool_text(conn)
      assert text =~ "Note appended to: Health/Supplements.md"

      # Verify content was appended
      conn =
        call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/Supplements.md"})

      assert tool_text(conn) =~ "Appended content."
      assert tool_text(conn) =~ "Take with food."
    end

    test "creates note if missing", %{conn: conn} do
      conn =
        call_tool(conn, "append_to_note", %{
          "path" => "New/Appended.md",
          "text" => "Some text."
        })

      text = tool_text(conn)
      assert text =~ "Note created: New/Appended.md"

      conn = call_tool(build_authed(conn), "get_note", %{"source_path" => "New/Appended.md"})
      result = tool_text(conn)
      assert result =~ "# Appended"
      assert result =~ "Some text."
    end
  end

  describe "edit_note tool" do
    # old_text/new_text are undocumented back-compat aliases for find/replace
    # (Handlers.run_edit falls back to them) — not declared in edit_note's
    # inputSchema on purpose, so they must be on the dispatch-level
    # hidden_params allowlist or the new unknown-argument check added for
    # #1492 would reject them at the controller before the handler ever runs.
    test "replace_text accepts the old_text/new_text aliases through the controller", %{
      conn: conn
    } do
      conn =
        call_tool(conn, "edit_note", %{
          "path" => "Health/Supplements.md",
          "mode" => "replace_text",
          "old_text" => "Omega 3",
          "new_text" => "Omega 3 (fish oil)"
        })

      refute json_response(conn, 200)["result"]["isError"]
      assert tool_text(conn) =~ "Health/Supplements.md"

      conn =
        call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/Supplements.md"})

      assert tool_text(conn) =~ "Omega 3 (fish oil)"
    end
  end

  describe "patch_note tool" do
    test "replaces first occurrence", %{conn: conn} do
      conn =
        call_tool(conn, "patch_note", %{
          "path" => "Health/Supplements.md",
          "find" => "Omega 3",
          "replace" => "Fish Oil"
        })

      text = tool_text(conn)
      assert text =~ "Replaced 1 occurrence(s)"

      conn =
        call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/Supplements.md"})

      assert tool_text(conn) =~ "Fish Oil"
      refute tool_text(conn) =~ "Omega 3"
    end

    test "replaces all occurrences with -1", %{conn: conn, user: user} do
      # First add duplicate text — need the vault too
      {:ok, vault} = Engram.Vaults.get_default_vault(user)

      Engram.Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "Test/Dupes.md",
          "content" => "foo bar foo baz foo",
          "mtime" => 1_000.0
        },
        actor: "api"
      )

      conn =
        call_tool(conn, "patch_note", %{
          "path" => "Test/Dupes.md",
          "find" => "foo",
          "replace" => "qux",
          "occurrence" => -1
        })

      text = tool_text(conn)
      assert text =~ "Replaced 3 occurrence(s)"
    end

    test "returns error when text not found", %{conn: conn} do
      conn =
        call_tool(conn, "patch_note", %{
          "path" => "Health/Supplements.md",
          "find" => "nonexistent text",
          "replace" => "something"
        })

      text = tool_text(conn)
      assert text =~ "Text not found"
    end

    # Adversarial-review finding: `occurrence` is declared `"type": "integer"`
    # but was never coerced — a JSON client that always encodes whole
    # numbers as floats (common in JS) sent 0.0-style values straight into
    # `do_replace/4`'s integer-literal pattern match, which never matched,
    # silently falling through to `Enum.take/2` with a float count and
    # crashing. The dispatch layer now normalizes whole-number floats to
    # real integers before the handler ever sees them.
    test "replaces all occurrences with a whole-number float -1.0", %{conn: conn, user: user} do
      {:ok, vault} = Engram.Vaults.get_default_vault(user)

      Engram.Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "Test/DupesFloat.md",
          "content" => "foo bar foo baz foo",
          "mtime" => 1_000.0
        },
        actor: "api"
      )

      conn =
        call_tool(conn, "patch_note", %{
          "path" => "Test/DupesFloat.md",
          "find" => "foo",
          "replace" => "qux",
          "occurrence" => -1.0
        })

      text = tool_text(conn)
      assert text =~ "Replaced 3 occurrence(s)"
    end

    test "rejects a fractional occurrence instead of crashing", %{conn: conn} do
      conn =
        call_tool(conn, "patch_note", %{
          "path" => "Health/Supplements.md",
          "find" => "Omega 3",
          "replace" => "Fish Oil",
          "occurrence" => 1.5
        })

      resp = json_response(conn, 200)
      assert_tool_error(resp)
      assert tool_text(conn) =~ "occurrence"
    end

    test "returns error when note not found", %{conn: conn} do
      conn =
        call_tool(conn, "patch_note", %{
          "path" => "Missing/Note.md",
          "find" => "x",
          "replace" => "y"
        })

      text = tool_text(conn)
      assert text =~ "Note not found: Missing/Note.md"
    end
  end

  describe "update_section tool" do
    # The CommonMark parse can take seconds (ParseGate allows 15 s). Inside the
    # request transaction it pinned a pool connection the whole time, and on a
    # lost race it re-ran under the vault lock. It runs before the transaction
    # opens now, once, and the in-transaction rebuild reuses it.
    test "parses the section outside the request transaction, once", %{conn: conn} do
      test = self()
      id = {__MODULE__, :section_parse}

      :telemetry.attach(
        id,
        [:engram, :mcp, :section_parse, :stop],
        # The handler is global and the suite is async: count only this
        # test's own request (the conn runs in this process).
        fn _, _, _, _ ->
          if self() == test, do: send(test, {:parsed_in_txn, Engram.Repo.in_transaction?()})
        end,
        nil
      )

      try do
        assert conn
               |> call_tool("update_section", %{
                 "path" => "Health/Supplements.md",
                 "heading" => "Shopping List",
                 "content" => "- Fish Oil"
               })
               |> tool_text() =~ "Section 'Shopping List' updated"
      after
        :telemetry.detach(id)
      end

      assert_received {:parsed_in_txn, false}
      refute_received {:parsed_in_txn, _}
    end

    test "replaces section content under heading", %{conn: conn} do
      conn =
        call_tool(conn, "update_section", %{
          "path" => "Health/Supplements.md",
          "heading" => "Shopping List",
          "content" => "- Fish Oil\n- Magnesium"
        })

      text = tool_text(conn)
      assert text =~ "Section 'Shopping List' updated"

      conn =
        call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/Supplements.md"})

      result = tool_text(conn)
      assert result =~ "Fish Oil"
      assert result =~ "Magnesium"
      # Original items should be gone
      refute result =~ "Omega 3"
      refute result =~ "Vitamin D"
      # Content after the section should still be there
      assert result =~ "Take with food."
    end

    # Adversarial-review finding: `level` is declared `"type": "integer"` but
    # was never coerced, and the handler's `h_level <= level` comparison
    # relies on `level` actually being an integer — a whole-number float
    # like 2.0 must behave identically to the integer 2, not silently
    # mis-scan the section boundary.
    test "a whole-number float level behaves identically to the equivalent integer", %{
      conn: conn
    } do
      conn =
        call_tool(conn, "update_section", %{
          "path" => "Health/Supplements.md",
          "heading" => "Shopping List",
          "content" => "- Fish Oil\n- Magnesium",
          "level" => 2.0
        })

      text = tool_text(conn)
      assert text =~ "Section 'Shopping List' updated"

      conn =
        call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/Supplements.md"})

      result = tool_text(conn)
      assert result =~ "Fish Oil"
      refute result =~ "Omega 3"
      assert result =~ "Take with food."
    end

    test "rejects a fractional level instead of silently mis-scanning the section", %{
      conn: conn
    } do
      conn =
        call_tool(conn, "update_section", %{
          "path" => "Health/Supplements.md",
          "heading" => "Shopping List",
          "content" => "new stuff",
          "level" => 2.5
        })

      resp = json_response(conn, 200)
      assert_tool_error(resp)
      assert tool_text(conn) =~ "level"
    end

    test "returns error when heading not found", %{conn: conn} do
      conn =
        call_tool(conn, "update_section", %{
          "path" => "Health/Supplements.md",
          "heading" => "Nonexistent Heading",
          "content" => "new stuff"
        })

      text = tool_text(conn)
      assert text =~ "Heading not found"
    end

    test "returns error when note not found", %{conn: conn} do
      conn =
        call_tool(conn, "update_section", %{
          "path" => "Missing/Note.md",
          "heading" => "Test",
          "content" => "x"
        })

      text = tool_text(conn)
      assert text =~ "Note not found: Missing/Note.md"
    end
  end

  describe "create_note tool" do
    test "creates note with explicit folder", %{conn: conn} do
      conn =
        call_tool(conn, "create_note", %{
          "title" => "New Health Note",
          "content" => "Some health content.",
          "suggested_folder" => "Health"
        })

      text = tool_text(conn)
      assert text =~ "Note created: Health/New Health Note.md"

      conn =
        call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/New Health Note.md"})

      result = tool_text(conn)
      assert result =~ "# New Health Note"
      assert result =~ "Some health content."
    end

    test "creates note with H1 prefix when content lacks one", %{conn: conn} do
      conn =
        call_tool(conn, "create_note", %{
          "title" => "No Heading",
          "content" => "Just body text.",
          "suggested_folder" => "Work"
        })

      assert tool_text(conn) =~ "Note created:"

      conn = call_tool(build_authed(conn), "get_note", %{"source_path" => "Work/No Heading.md"})
      assert tool_text(conn) =~ "# No Heading"
    end

    test "preserves existing H1 in content", %{conn: conn} do
      conn =
        call_tool(conn, "create_note", %{
          "title" => "Has Heading",
          "content" => "# Custom Title\n\nBody.",
          "suggested_folder" => "Work"
        })

      conn = call_tool(build_authed(conn), "get_note", %{"source_path" => "Work/Has Heading.md"})
      result = tool_text(conn)
      assert result =~ "# Custom Title"
      # Should NOT have duplicate "# Has Heading"
      refute result =~ "# Has Heading\n\n# Custom Title"
    end
  end

  describe "rename_note tool" do
    test "renames note to new path", %{conn: conn} do
      conn =
        call_tool(conn, "rename_note", %{
          "old_path" => "Health/Exercise.md",
          "new_path" => "Health/Workout.md"
        })

      text = tool_text(conn)
      assert text =~ "Note renamed: Health/Exercise.md -> Health/Workout.md"

      # Old path gone, new path works
      conn = call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/Exercise.md"})
      assert tool_text(conn) =~ "Note not found"

      conn = call_tool(build_authed(conn), "get_note", %{"source_path" => "Health/Workout.md"})
      assert tool_text(conn) =~ "Daily routine."
    end

    test "returns error for missing note", %{conn: conn} do
      conn =
        call_tool(conn, "rename_note", %{
          "old_path" => "Missing/Note.md",
          "new_path" => "Missing/New.md"
        })

      assert tool_text(conn) =~ "Note not found: Missing/Note.md"
    end
  end

  describe "rename_folder tool" do
    test "renames folder and all notes in it", %{conn: conn} do
      conn =
        call_tool(conn, "rename_folder", %{
          "old_folder" => "Health",
          "new_folder" => "Wellness"
        })

      text = tool_text(conn)
      assert text =~ "Folder renamed: Health -> Wellness (2 notes, 0 attachments updated)"

      conn = call_tool(build_authed(conn), "list_folder", %{"folder" => "Wellness"})
      result = tool_text(conn)
      assert result =~ "Supplements"
      assert result =~ "Exercise"
    end
  end

  describe "delete_note tool" do
    test "deletes a note", %{conn: conn} do
      conn = call_tool(conn, "delete_note", %{"path" => "Work/Project.md"})
      text = tool_text(conn)
      assert text =~ "Note deleted: Work/Project.md"

      conn = call_tool(build_authed(conn), "get_note", %{"source_path" => "Work/Project.md"})
      assert tool_text(conn) =~ "Note not found"
    end
  end

  # =========================================================================
  # API key vault restriction tests
  # =========================================================================

  describe "MCP vault switching with restricted API key" do
    setup do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      vault_a = insert(:vault, user: user, is_default: true, name: "Vault A")

      # Override limit so user can have 2 vaults
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})
      {:ok, vault_b, _} = Engram.Vaults.register_vault(user, "Vault B", Ecto.UUID.generate())

      {:ok, api_key, api_key_record} = Engram.Accounts.create_api_key(user, "restricted-key")
      lift_api_rps_cap!(user)

      # Restrict key to vault_a only
      Engram.Repo.insert_all("api_key_vaults", [
        %{api_key_id: Ecto.UUID.dump!(api_key_record.id), vault_id: Ecto.UUID.dump!(vault_a.id)}
      ])

      authed =
        build_conn()
        |> put_req_header("authorization", "Bearer #{api_key}")

      # Seed a note in vault_b to prove the tool can't read it
      Engram.Notes.upsert_note(
        user,
        vault_b,
        %{
          "path" => "Secret/Note.md",
          "content" => "# Secret",
          "mtime" => 1_000.0
        },
        actor: "api"
      )

      %{conn: authed, user: user, vault_a: vault_a, vault_b: vault_b}
    end

    test "restricted key cannot switch to unauthorized vault via tool arguments",
         %{conn: conn, vault_b: vault_b} do
      conn =
        call_tool(conn, "get_note", %{
          "source_path" => "Secret/Note.md",
          "vault_id" => vault_b.id
        })

      text = tool_text(conn)

      # The load-bearing assertion is that the content never comes back. The
      # refusal deliberately no longer says whether the vault EXISTS: once
      # vault_id accepts a name, a message that distinguishes "exists but
      # denied" from "no such vault" is a dictionary oracle over the account's
      # other vault names.
      refute text =~ "# Secret"
      assert json_response(conn, 200)["result"]["isError"] == true
      assert text =~ "Error:"
      assert text =~ "restricted to a subset of your vaults"
    end

    test "restricted key cannot delete an attachment in an unauthorized vault",
         %{conn: conn, user: user, vault_b: vault_b} do
      {:ok, _} =
        Engram.Attachments.upsert_attachment(user, vault_b, %{
          "path" => "Secret/a.png",
          "content_base64" => Base.encode64("x")
        })

      conn =
        call_tool(conn, "delete_attachment", %{
          "path" => "Secret/a.png",
          "vault_id" => vault_b.id
        })

      assert json_response(conn, 200)["result"]["isError"] == true
      assert tool_text(conn) =~ "restricted to a subset of your vaults"
      assert {:ok, [%{path: "Secret/a.png"}]} = Engram.Attachments.list_attachments(user, vault_b)
    end

    test "restricted key can use its authorized vault via tool arguments",
         %{conn: conn, vault_a: _vault_a} do
      conn =
        call_tool(conn, "list_vaults")

      text = tool_text(conn)
      # Should succeed (list_vaults doesn't use vault_id arg, but validates it works)
      refute text =~ "Error:"
    end

    test "list_vaults advertises only the vaults the restricted key can use (#729)",
         %{conn: conn, vault_a: vault_a, vault_b: vault_b} do
      conn = call_tool(conn, "list_vaults")
      text = tool_text(conn)

      refute text =~ "Error:"
      assert text =~ to_string(vault_a.id)
      # vault_b is restricted away — it must NOT announce itself to this key.
      refute text =~ to_string(vault_b.id)
    end

    test "restricted key with no vault_id resolves to its single permitted vault",
         %{conn: conn} do
      # user owns 2 vaults but the key can reach only vault_a → unambiguous,
      # so a bare read must succeed (not fail-loud) and hit vault_a.
      conn = call_tool(conn, "list_folders")
      text = tool_text(conn)

      refute text =~ "more than one vault"
      refute text =~ "Error:"
    end

    test "set_vault cannot confirm a vault the restricted key can't reach (#729)",
         %{conn: conn, vault_b: vault_b} do
      conn = call_tool(conn, "set_vault", %{"vault_id" => vault_b.id})
      text = tool_text(conn)

      # Refused, and it must not echo vault B as a valid/named vault.
      assert text =~ "Error:"
      assert text =~ "not accessible"
      refute text =~ "is valid"
    end
  end

  # =========================================================================
  # Cross-vault search over a >1 SUBSET returns results from exactly that
  # subset — never a vault the credential was scoped away from (#729). The
  # any-match Qdrant vault filter is what makes this safe; before it existed
  # the only correct answer was to refuse.
  # =========================================================================

  describe "cross-vault search for a subset-restricted key" do
    setup do
      # Per-process override (not Application.put_env) so this stays async-safe.
      bypass = Bypass.open()
      Engram.QdrantStub.stub_retrieve(bypass)
      Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
      Engram.ServiceConfig.put_override(:qdrant_search_timeout, 30_000)

      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})

      {:ok, va, _} = Engram.Vaults.register_vault(user, "A", Ecto.UUID.generate())
      {:ok, vb, _} = Engram.Vaults.register_vault(user, "B", Ecto.UUID.generate())
      {:ok, vc, _} = Engram.Vaults.register_vault(user, "C", Ecto.UUID.generate())

      {:ok, api_key, key_rec} = Engram.Accounts.create_api_key(user, "subset-key")
      lift_api_rps_cap!(user)

      # Permit the key to A and B only — NOT C. accessible = 2, total = 3.
      Engram.Repo.insert_all("api_key_vaults", [
        %{api_key_id: Ecto.UUID.dump!(key_rec.id), vault_id: Ecto.UUID.dump!(va.id)},
        %{api_key_id: Ecto.UUID.dump!(key_rec.id), vault_id: Ecto.UUID.dump!(vb.id)}
      ])

      %{
        conn: build_conn() |> put_req_header("authorization", "Bearer #{api_key}"),
        bypass: bypass,
        user: user,
        va: va,
        vb: vb,
        vc: vc
      }
    end

    test "bare search on a >1 vault subset searches exactly that subset",
         %{va: va, vb: vb, vc: vc} = ctx do
      text = ctx |> subset_search("search_notes") |> Map.get("content") |> inspect()

      # The rendered hits are labelled with the vaults they came from.
      assert text =~ to_string(va.id)
      assert text =~ to_string(vb.id)
      # C was never granted — it must not appear, even as a label.
      refute text =~ to_string(vc.id)
    end

    test "ChatGPT's search covers that subset too, with ids that fetch opens",
         %{conn: conn, user: user, va: va, vb: vb} = ctx do
      Engram.ServiceConfig.put_override(:mcp_search_fetch, true)
      insert(:user_limit_override, user: user, key: "ai_searches_per_day", value: %{"v" => 10})
      {left, 10} = Engram.DailyBudget.peek(user, :ai_searches_per_day)

      result = subset_search(ctx, "search")
      found = result["structuredContent"]

      assert Jason.decode!(hd(result["content"])["text"]) == found
      assert Engram.DailyBudget.peek(user, :ai_searches_per_day) == {left - 1, 10}

      vaults = Enum.map(found["results"], &(&1["id"] |> String.split("/") |> hd()))
      assert Enum.sort(vaults) == Enum.sort([to_string(va.id), to_string(vb.id)])

      for %{"id" => id, "title" => title} <- found["results"] do
        assert title == "Findme"
        fetched = conn |> call_tool("fetch", %{"id" => id}) |> json_response(200)
        assert fetched["result"]["structuredContent"]["id"] == id
      end
    end

    # What `tool` answers with one hit in vault A and one in B, after checking
    # that it asked for those two vaults alone.
    defp subset_search(ctx, tool) do
      %{conn: conn, bypass: bypass, user: user, va: va, vb: vb, vc: vc} = ctx

      Mox.stub(Engram.MockEmbedder, :embed_texts, fn _texts, _opts ->
        {:ok, [[0.1, 0.2, 0.3]]}
      end)

      test_pid = self()
      points = [hit(user, va), hit(user, vb)]

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn bconn ->
          {:ok, raw, bconn} = Plug.Conn.read_body(bconn)
          send(test_pid, {:qdrant_body, Jason.decode!(raw)})

          bconn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(bconn, %{"result" => points}))
          )
        end
      )

      conn = call_tool(conn, tool, %{"query" => "findme"})
      result = json_response(conn, 200)["result"]
      refute result["isError"] == true

      # The safety property: ONE query, every leg of it carrying an any-match
      # filter over exactly the accessible set. Not a nil filter, and never a
      # filter that names C. (MCP defaults to :hybrid, so the filter rides on
      # each `searches` leg; the `[body]` fallback covers the dense shape.)
      assert_received {:qdrant_body, body}
      legs = body["searches"] || [body]
      assert legs != []

      for leg <- legs do
        clause = Enum.find(legacy_view(leg["filter"]["must"]), &(&1["key"] == "vault_id"))
        assert %{"match" => %{"any" => ids}} = clause
        assert Enum.sort(ids) == Enum.sort([to_string(va.id), to_string(vb.id)])
        refute to_string(vc.id) in ids
      end

      result
    end

    # A Qdrant point on a note in `vault`: search reads its text from the
    # chunk row (encrypted the way the real indexer writes it) and its vault
    # from the row, never the payload.
    defp hit(user, vault) do
      note = Engram.Fixtures.insert_note!(user, vault, %{path: "Findme.md", title: "Findme"})
      text = "findme in #{vault.id}"

      %{
        "id" => Engram.Fixtures.insert_chunk!(user, note, Ecto.UUID.generate(), text: text),
        "score" => 0.9
      }
    end
  end

  # =========================================================================
  # MCP is not gated by VaultPlug's default-vault resolution. Before MCP got its
  # own (VaultPlug-free) pipeline, VaultPlug resolved the DEFAULT vault up front
  # and 403'd a restricted key that couldn't reach the default (#729) or 404'd
  # the whole request when there was no default (#951) — blocking the
  # controller's own credential-scoped resolution.
  # =========================================================================

  describe "MCP reachable without a usable default vault (#729/#951)" do
    test "a restricted key whose permitted vault is NOT the default still reaches MCP" do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      vault_a = insert(:vault, user: user, is_default: true, name: "A")
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})
      {:ok, vault_b, _} = Engram.Vaults.register_vault(user, "B", Ecto.UUID.generate())
      {:ok, api_key, key_rec} = Engram.Accounts.create_api_key(user, "b-only")
      lift_api_rps_cap!(user)

      # Restrict the key to vault B — which is NOT the account default (A).
      Engram.Repo.insert_all("api_key_vaults", [
        %{api_key_id: Ecto.UUID.dump!(key_rec.id), vault_id: Ecto.UUID.dump!(vault_b.id)}
      ])

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{api_key}")
        |> call_tool("list_vaults")

      # 200 (not VaultPlug's 403 on the forbidden default), scoped to B only.
      text = tool_text(conn)
      assert text =~ to_string(vault_b.id)
      refute text =~ to_string(vault_a.id)
    end

    test "list_vaults works when the user has no default vault at all" do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})
      v1 = insert(:vault, user: user, is_default: false, name: "One")
      _v2 = insert(:vault, user: user, is_default: false, name: "Two")
      {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "k")
      lift_api_rps_cap!(user)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{api_key}")
        |> call_tool("list_vaults")

      # 200 (not VaultPlug's 404 for a dangling/absent default). The discovery
      # call a client needs to recover is now reachable.
      text = tool_text(conn)
      assert text =~ to_string(v1.id)
    end
  end

  # Helper: rebuild authed conn (since conn is consumed after first request)
  defp build_authed(conn) do
    auth_header =
      Enum.find_value(conn.req_headers, fn
        {"authorization", val} -> val
        _ -> nil
      end)

    build_conn()
    |> put_req_header("authorization", auth_header)
  end

  # ---------------------------------------------------------------------------
  # Trapped tool-handler errors. Regression for the prod 5xx: a tool raised a
  # function_clause error, the catch trapped it, then the formatter called
  # Exception.message/1 on the bare :function_clause atom — which itself has no
  # clause for an atom and raised, escaping the trap into a 500. The formatter
  # must (1) never crash on a non-exception reason and (2) never embed the
  # offending term in the client message (it can carry decrypted %Note{} data).
  # ---------------------------------------------------------------------------
  describe "safe_trapped_message/3" do
    test "returns a safe string for a bare error reason instead of crashing" do
      msg = EngramWeb.McpController.safe_trapped_message(:error, :function_clause, [])

      assert is_binary(msg)
      assert msg =~ "FunctionClauseError"
    end

    test "does not leak the offending term for an exception that carries data" do
      secret = "SUPER_SECRET_DECRYPTED_NOTE_BODY"

      reason =
        try do
          Map.fetch!(Engram.Test.Opaque.opaque(%{unrelated: secret}), :missing_key)
        rescue
          e -> e
        end

      msg = EngramWeb.McpController.safe_trapped_message(:error, reason, [])

      assert is_binary(msg)
      refute msg =~ secret
      assert msg =~ "KeyError"
    end

    test "does not leak a tuple reason term carrying decrypted data" do
      secret = "DECRYPTED_NOTE_FROM_CRYPTO_PATH"

      msg = EngramWeb.McpController.safe_trapped_message(:error, {:badmatch, %{body: secret}}, [])

      assert is_binary(msg)
      refute msg =~ secret
      assert msg =~ "MatchError"
    end

    test "exit and throw return generic messages without the reason term" do
      assert EngramWeb.McpController.safe_trapped_message(:exit, {:shutdown, :secret_detail}, []) ==
               "Process exited"

      assert EngramWeb.McpController.safe_trapped_message(:throw, %{secret: "leak"}, []) ==
               "Unexpected throw"
    end
  end

  describe "run_tool_handler/4 trap path" do
    test "a crashing handler returns a clean error and logs the tool name" do
      crashing = %{
        name: "search_notes",
        handler: fn _user, _vault, _args -> :erlang.error(:function_clause) end
      }

      {{result, status, _bytes}, log} =
        ExUnit.CaptureLog.with_log(fn ->
          EngramWeb.McpController.run_tool_handler(crashing, :user, :vault, %{})
        end)

      # No 500 — the trap produces a structured MCP error result, not a raise.
      assert status == :error
      {:ok, payload} = result
      assert payload["isError"] == true
      assert hd(payload["content"])["text"] =~ "Tool execution failed (FunctionClauseError)"

      # The server-side log must name the tool so future occurrences are
      # diagnosable (the original stacktrace is trapped and otherwise lost).
      assert log =~ "mcp tool dispatch trapped"
      assert log =~ "search_notes"
    end
  end

  describe "run_tool_handler/4 busy vault gate" do
    # rename_note runs outside the request transaction, so it waits on the
    # vault's SeqGate and can shed. That is load, not a crash: the model gets
    # a retryable rate_limited tool error, and no error log is written.
    for error <- [Engram.Vaults.SeqGate.BusyError, Engram.Crypto.RotationInProgressError] do
      test "a write refused by #{inspect(error)} is a rate_limited tool error with a retry hint" do
        busy = %{
          name: "rename_note",
          handler: fn _user, _vault, _args -> raise unquote(error) end
        }

        {{result, status, _bytes}, log} =
          ExUnit.CaptureLog.with_log(fn ->
            EngramWeb.McpController.run_tool_handler(busy, :user, :vault, %{})
          end)

        assert status == :error
        {:ok, payload} = result
        assert payload["isError"] == true
        assert payload["_meta"]["engram.page/error_code"] == "rate_limited"
        text = hd(payload["content"])["text"]
        assert text =~ "retry"
        # A gated tool may have committed part of its work before the shed (a
        # rename's index claim), so it must not claim nothing changed.
        refute text =~ "Nothing was changed"
        assert payload["_meta"]["engram.page/retry_after_s"] == 2
        refute log =~ "mcp tool dispatch trapped"
      end
    end
  end

  describe "run_tool_handler/4 request transaction" do
    defp tenant_probe(name) do
      %{name: name, handler: fn _u, _v, _a -> {:ok, inspect(Process.get(:engram_tenant))} end}
    end

    test "a tool runs inside one tenant transaction for the caller", %{user: user, vault: vault} do
      {{:ok, payload}, :ok, _} =
        EngramWeb.McpController.run_tool_handler(tenant_probe("write_note"), user, vault, %{})

      assert hd(payload["content"])["text"] == inspect(user.id)
    end

    test "tools with external I/O run outside a transaction", %{user: user, vault: vault} do
      for name <- ~w(search_notes suggest_folder delete_folder rename_note rename_folder) do
        {{:ok, payload}, :ok, _} =
          EngramWeb.McpController.run_tool_handler(tenant_probe(name), user, vault, %{})

        assert hd(payload["content"])["text"] == "nil", name
      end
    end

    test "a tool that raises after a write rolls it back with no broadcast", %{
      user: user,
      vault: vault
    } do
      :ok = Phoenix.PubSub.subscribe(Engram.PubSub, "sync:#{user.id}:#{vault.id}")

      tool = %{
        name: "write_note",
        handler: fn u, v, _a ->
          {:ok, _} =
            Engram.Notes.upsert_note(
              u,
              v,
              %{"path" => "Rolled/Back.md", "content" => "# gone\n", "mtime" => 1.0},
              actor: "api"
            )

          raise "after the write"
        end
      }

      {{_result, status, _}, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          EngramWeb.McpController.run_tool_handler(tool, user, vault, %{})
        end)

      assert status == :error
      assert {:error, :not_found} = Engram.Notes.get_note(user, vault, "Rolled/Back.md")
      refute_receive %Phoenix.Socket.Broadcast{}, 100
    end

    test "the DEK is provisioned before the request transaction, so a rollback keeps it", %{
      vault: vault
    } do
      fresh = insert(:user)
      Engram.Crypto.DekCache.invalidate(fresh.id)

      tool = %{
        name: "write_note",
        handler: fn u, _v, _a ->
          {:ok, _u} = Engram.Crypto.ensure_user_dek(u)
          raise "after provisioning"
        end
      }

      ExUnit.CaptureLog.with_log(fn ->
        EngramWeb.McpController.run_tool_handler(tool, fresh, vault, %{})
      end)

      # Any cached DEK must match a wrap that committed.
      reloaded = Engram.Repo.reload!(fresh)
      assert is_binary(reloaded.encrypted_dek)
      assert {:ok, cached} = Engram.Crypto.DekCache.get(fresh.id)
      assert {:ok, ^cached} = Engram.Crypto.get_dek(reloaded)
    end

    test "create_note's folder placement runs before the transaction", %{
      user: user,
      vault: vault
    } do
      parent = self()

      Mox.stub(Engram.MockEmbedder, :embed_texts, fn _texts, _opts ->
        send(parent, {:embed_tenant, Process.get(:engram_tenant)})
        {:error, :down}
      end)

      probe = %{
        name: "create_note",
        handler: fn _u, _v, a -> {:ok, inspect(Map.has_key?(a, :placed_folder))} end
      }

      {{:ok, payload}, :ok, _} =
        EngramWeb.McpController.run_tool_handler(probe, user, vault, %{"title" => "T"})

      assert hd(payload["content"])["text"] == "true"
      # The Voyage embed ran with no tenant transaction open.
      assert_received {:embed_tenant, nil}

      {{:ok, payload}, :ok, _} =
        EngramWeb.McpController.run_tool_handler(probe, user, vault, %{
          "title" => "T",
          "suggested_folder" => "Work"
        })

      assert hd(payload["content"])["text"] == "false"
    end
  end

  describe "run_tool_handler/4 vault write gate" do
    # Agents issue tool calls in parallel. Each used to check out a pool
    # connection at transaction open and then wait on the vault row lock
    # inside it, so ~10 concurrent writes to one vault emptied the pool. A
    # write tool now queues on the vault's SeqGate first, holding nothing.
    defp hold_gate(vault_id) do
      test = self()

      holder =
        spawn(fn ->
          SeqGate.with_vault(vault_id, fn ->
            send(test, :held)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :held
      holder
    end

    defp probe(name, test),
      do: %{
        name: name,
        handler: fn _u, _v, _a ->
          send(test, {:ran, name})
          {:ok, "ran"}
        end
      }

    test "a write tool waits for the vault's gate before opening its transaction", ctx do
      %{user: user, vault: vault} = ctx
      test = self()
      holder = hold_gate(vault.id)

      task =
        Task.async(fn ->
          EngramWeb.McpController.run_tool_handler(probe("write_note", test), user, vault, %{})
        end)

      # Gate THEN transaction: while it waits, the call has opened none (no
      # connection is held by a waiter).
      id = {__MODULE__, :waiter_begin}
      task_pid = task.pid

      :telemetry.attach(
        id,
        [:engram, :repo, :query],
        fn _, _, %{query: q}, _ -> if self() == task_pid, do: send(test, {:waiter_sql, q}) end,
        nil
      )

      refute_receive {:ran, "write_note"}, 200
      :telemetry.detach(id)
      refute_received {:waiter_sql, "begin"}
      assert SeqGate.queue_depth().waiting >= 1

      send(holder, :release)
      assert {{:ok, _}, :ok, _} = Task.await(task)
      assert_received {:ran, "write_note"}
    end

    test "a read-only tool does not wait for the gate", ctx do
      %{user: user, vault: vault} = ctx
      holder = hold_gate(vault.id)

      try do
        assert {{:ok, _}, :ok, _} =
                 EngramWeb.McpController.run_tool_handler(
                   probe("get_note", self()),
                   user,
                   vault,
                   %{}
                 )
      after
        send(holder, :release)
      end
    end
  end

  describe "error branches through the request transaction" do
    test "move_attachment reports a missing attachment", %{conn: conn} do
      text =
        conn
        |> call_tool("move_attachment", %{
          "old_path" => "_attachments/missing.png",
          "new_path" => "_attachments/b.png"
        })
        |> tool_text()

      assert text =~ "Attachment not found: _attachments/missing.png"
    end

    test "move_attachment reports a taken target", %{conn: conn, user: user, vault: vault} do
      for name <- ["a.txt", "b.txt"] do
        {:ok, _} =
          Engram.Attachments.upsert_attachment(user, vault, %{
            "path" => "_attachments/#{name}",
            "content_base64" => Base.encode64("x"),
            "mime_type" => "text/plain",
            "mtime" => 1.0
          })
      end

      text =
        conn
        |> call_tool("move_attachment", %{
          "old_path" => "_attachments/a.txt",
          "new_path" => "_attachments/b.txt"
        })
        |> tool_text()

      assert text =~ "Attachment already exists at: _attachments/b.txt"
    end

    test "edit_note reports a missing heading, and the next call still works", %{conn: conn} do
      text =
        conn
        |> call_tool("edit_note", %{
          "path" => "Health/Exercise.md",
          "mode" => "insert_section",
          "heading" => "No Such Heading",
          "content" => "x"
        })
        |> tool_text()

      assert text =~ "No Such Heading"

      assert conn
             |> call_tool("append_to_note", %{"path" => "Health/Exercise.md", "text" => "ok"})
             |> tool_text() =~ "Note appended to: Health/Exercise.md"
    end

    test "append_to_note reports a bad position", %{conn: conn} do
      text =
        conn
        |> call_tool("append_to_note", %{
          "path" => "Health/Exercise.md",
          "text" => "x",
          "position" => "sideways"
        })
        |> tool_text()

      assert text =~ "position"
      refute text =~ "Tool execution failed"
    end
  end

  # =========================================================================
  # Free-tier search cap (external bucket) over the MCP transport
  # =========================================================================

  describe "attachments_enabled over MCP" do
    # `AttachmentsController.rename/2` and the MCP `move_attachment` tool call
    # the SAME `Engram.Attachments.move_attachment/4`, but the gate lived in the
    # controller — so REST was refused and MCP was not. Identical shape to the
    # search-cap bypass below: a limit that must hold across transports cannot
    # live in one transport's entry point.
    setup %{user: user} do
      insert(:user_limit_override,
        user: user,
        key: "attachments_enabled",
        value: %{"v" => false},
        reason: "revoke for test",
        set_by: "test"
      )

      :ok
    end

    test "move_attachment is refused when the plan does not grant attachments", %{conn: conn} do
      conn =
        call_tool(conn, "move_attachment", %{
          "old_path" => "_attachments/a.png",
          "new_path" => "_attachments/b.png"
        })

      assert json_response(conn, 200)["result"]["isError"]
      assert tool_text(conn) =~ "attachments_enabled"
    end

    test "the gate fires ahead of not_found, so it cannot be probed away", %{conn: conn} do
      text =
        conn
        |> call_tool("move_attachment", %{
          "old_path" => "_attachments/missing.png",
          "new_path" => "_attachments/b.png"
        })
        |> tool_text()

      refute text =~ "not found"
    end
  end

  describe "ai_searches_per_day over MCP" do
    # The refusal itself is proven end-to-end in
    # `EngramWeb.FreeTierSearchCapRouteTest` (REST, MCP, one-budget-spans-both,
    # and the create_note degrade). What is pinned HERE is that
    # `suggest_folder` — a retrieval tool that is not named "search" — is
    # charged too. It used to need an entry in `MCP.Tools.search_tools/0`; now
    # it is charged because it calls `Engram.Search.search/4` like anything
    # else, which is the property worth a regression test.
    setup %{user: user} do
      # The user is fresh, so its budget bucket is too. No global bucket
      # reset: this module is async, and a wipe beside it (or one beside this
      # test) would erase the token `search_notes` spent.
      insert(:user_limit_override, user: user, key: "ai_searches_per_day", value: %{"v" => 1})
      # Both calls in one budget window, never across its edge (midnight UTC).
      EngramWeb.RateLimiter.await_fresh_window!()
      :ok
    end

    test "suggest_folder spends the same budget as search_notes", %{conn: conn} do
      assert tool_text(call_tool(conn, "search_notes", %{"query" => "supplements"}))

      text =
        conn
        |> call_tool("suggest_folder", %{"description" => "vitamin d"})
        |> tool_text()

      assert text =~ "Daily limit of 1 searches reached"
    end
  end

  describe "search_notes with no query lists recent notes (#1793)" do
    # query dropped out of `required` on purpose: absent/blank query means
    # "list recently updated notes" rather than "missing argument". This is
    # the same silent-wrong-target choke point #1491/#1492 guard elsewhere —
    # pinned here so a future required-arg regression is caught end-to-end,
    # not just in the handler unit tests.
    test "an empty arguments map lists recent notes, not an argument error", %{conn: conn} do
      conn = call_tool(conn, "search_notes", %{})
      resp = json_response(conn, 200)

      refute resp["error"]
      refute tool_text(conn) =~ "Invalid or missing argument(s)"
      assert tool_text(conn) =~ "Recently updated"
    end

    test "query: nil lists recent notes, not an argument error", %{conn: conn} do
      conn = call_tool(conn, "search_notes", %{"query" => nil})
      resp = json_response(conn, 200)

      refute resp["error"]
      refute tool_text(conn) =~ "Invalid or missing argument(s)"
      assert tool_text(conn) =~ "Recently updated"
    end

    test "a filter with no query lists matching notes (#2083)", %{conn: conn} = ctx do
      Engram.FieldCatalogHelpers.write_indexed!(
        ctx.user,
        ctx.vault,
        "Tagged/one.md",
        "---\ntags: [filter-only]\n---\nx"
      )

      conn = call_tool(conn, "search_notes", %{"tags" => ["filter-only"]})
      resp = json_response(conn, 200)

      refute resp["error"]
      assert tool_text(conn) =~ "Tagged/one.md"
    end

    test "a filter no note matches says so", %{conn: conn} do
      conn = call_tool(conn, "search_notes", %{"tags" => ["no-such-tag"]})
      refute json_response(conn, 200)["error"]
      assert tool_text(conn) =~ "No notes match these filters."
    end

    # The schema's "minimum" is advertisory only — validate_declared_args
    # checks JSON type, not numeric bounds — so the handler's own floor
    # (max(1, ...)) is what actually keeps this from crashing.
    test "limit 0 is not rejected by the controller and still returns a listing", %{conn: conn} do
      conn = call_tool(conn, "search_notes", %{"limit" => 0})
      resp = json_response(conn, 200)

      refute resp["error"]
      refute tool_text(conn) =~ "Invalid or missing argument(s)"
      assert tool_text(conn) =~ "Recently updated"
    end
  end
end

defmodule EngramWeb.McpControllerShedTest do
  # The gate's wait budget is global app env.
  use EngramWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Engram.Vaults.SeqGate

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Shed", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp sleeper,
    do: %{
      name: "write_note",
      handler: fn _u, _v, _a ->
        Engram.Repo.query!("SELECT pg_sleep(0.5)")
        {:ok, "slept"}
      end
    }

  defp assert_busy({{:ok, result}, :error, _}) do
    assert result["isError"] == true
    assert hd(result["content"])["text"] =~ "busy"
  end

  test "a saturated vault gate is a retryable busy tool error, not a trapped crash", ctx do
    %{user: user, vault: vault} = ctx
    prev = Application.fetch_env!(:engram, :seq_gate_wait_ms)
    Application.put_env(:engram, :seq_gate_wait_ms, 50)
    on_exit(fn -> Application.put_env(:engram, :seq_gate_wait_ms, prev) end)
    test = self()

    holder =
      Task.async(fn ->
        SeqGate.with_vault(vault.id, fn ->
          send(test, :held)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :held

    log =
      capture_log(fn ->
        assert_busy(EngramWeb.McpController.run_tool_handler(sleeper(), user, vault, %{}))
      end)

    send(holder.pid, :release)
    Task.await(holder)
    assert log =~ "mcp tool call shed"
    refute log =~ "trapped"
  end

  test "a statement cancelled by the request's DB bound says so, logged at warning", ctx do
    %{user: user, vault: vault} = ctx
    :ok = Engram.Repo.put_db_bounds(%{statement: 50, lock: 50, class: :write})

    log =
      capture_log(fn ->
        {{:ok, result}, :error, _} =
          EngramWeb.McpController.run_tool_handler(sleeper(), user, vault, %{})

        assert result["isError"] == true
        assert hd(result["content"])["text"] =~ "took too long"
      end)

    assert log =~ "mcp tool call shed"
    refute log =~ "trapped"
  end
end
