defmodule EngramWeb.McpController do
  @moduledoc """
  MCP (Model Context Protocol) server — JSON-RPC 2.0 over HTTP POST.
  Dispatches initialize, tools/list and tools/call to the tool registry, and
  prompts/list and prompts/get to `Engram.MCP.Prompts`, and resources/* and
  completion/complete to `Engram.MCP.Resources`.
  """
  use EngramWeb, :controller

  alias Engram.Abuse.OriginStats
  alias Engram.Analytics.McpClient
  alias Engram.Attachments.RemoteImport
  alias Engram.Attachments.UploadLinks
  alias Engram.Crypto
  alias Engram.DailyBudget
  alias Engram.JsonStrings.Text
  alias Engram.Logger.Metadata
  alias Engram.MCP.Citations
  alias Engram.MCP.Handlers
  alias Engram.MCP.Images
  alias Engram.MCP.Mentions
  alias Engram.MCP.Profile
  alias Engram.MCP.Prompts
  alias Engram.MCP.Resources
  alias Engram.MCP.ShownProperties
  alias Engram.MCP.Skills
  alias Engram.MCP.ToolError
  alias Engram.MCP.Tools
  alias Engram.MCP.VaultIndex
  alias Engram.Vaults.SeqGate
  alias EngramWeb.LargeJson
  alias EngramWeb.OAuthMetadata
  alias EngramWeb.Plugs.GzipLarge

  require Logger

  plug GzipLarge when action == :handle

  @capabilities %{
    "tools" => %{"listChanged" => false},
    "prompts" => %{"listChanged" => false},
    "resources" => %{"listChanged" => false, "subscribe" => false},
    "completions" => %{}
  }

  # `openai-plugin/assets/logo.png` at 96 px and 64 colours, 3.4 KB. Claude
  # takes one inline PNG or JPEG of 64 to 128 px under 10 KB, and fetches no URL
  # (https://claude.com/docs/connectors/building/mcp-apps/design-guidelines,
  # "Declare an app icon for Claude").
  #
  # No `sizes`, which is optional: it became an array late, and clients built on
  # TypeScript SDK 1.18 or rmcp 0.7 / 0.8.0 read a string there and would refuse
  # the whole handshake.
  @icon_path "priv/mcp/icon.png"
  @external_resource @icon_path
  @icon %{
    "src" => "data:image/png;base64," <> Base.encode64(File.read!(@icon_path)),
    "mimeType" => "image/png"
  }

  @doc """
  Who this server is, on every modern reply. The version is the build version,
  the same number `/api/health` reports.
  """
  def server_info,
    do: %{"name" => "engram", "version" => to_string(Application.spec(:engram, :vsn))}

  @doc """
  `server_info/0` plus the icon (4.6 KB), for the places a client reads once:
  `initialize`, `server/discover` and the server card. `icons` is defined from
  revision `2025-11-25`; the older schemas allow unknown keys here.
  """
  def handshake_server_info, do: Map.put(server_info(), "icons", [@icon])

  @doc "Capabilities every handshake advertises. The server card's tripwire test reads it."
  def capabilities, do: @capabilities

  # Shared rules live here once instead of in every tool description. ChatGPT
  # may read only the first 512 characters, so those stand alone; Claude Code
  # cuts at 4,096.
  @instructions "Engram is the user's personal knowledge base: markdown notes and files in one " <>
                  "or more vaults, synced to their devices. Paths are relative to the vault, " <>
                  "like \"Projects/Alpha.md\". Users with more than one vault pass vault_id on " <>
                  "every call; list_vaults has the names. search_notes finds notes by content, " <>
                  "read_notes reads them. Replacing a whole note needs the content_hash from a " <>
                  "full read, so an edit made elsewhere is never lost.\n\n" <>
                  "Edits, moves and deletes reach every connected device. Deletes go to trash and " <>
                  "can be undone for a limited time. A reply that did not fit carries a " <>
                  "next_cursor. An error ends with an Engram error code and says how to fix the call."

  @doc "Server instructions, on `initialize` and `server/discover`."
  def instructions, do: @instructions

  # Newest first. `2025-06-18` is what makes structured tool output reachable:
  # `outputSchema` / `structuredContent` landed in that revision, so announcing
  # only `2025-03-26` left the whole feature unreadable by a conformant client.
  #
  # We meet it: no JSON-RPC batching (removed there, we never had it), OAuth
  # resource-server metadata already shipped, and elicitation / resource links
  # are optional capabilities we simply do not advertise.
  #
  # `2025-03-26` stays supported so a client pinned to it keeps working. This
  # list is the negotiation surface — adding a revision means meeting it.
  @supported_protocol_versions [
    "2026-07-28",
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05"
  ]

  # `2025-11-25` is claimed because we meet it, audited against its changelog
  # rather than assumed from the version number. Almost everything it adds is
  # someone else's job or optional:
  #
  #   * elicitation (ElicitResult/EnumSchema, URL mode) and tool-calling in
  #     sampling are CLIENT capabilities — we advertise neither
  #   * icons, `Implementation.description` and experimental tasks are optional
  #     server metadata
  #   * CIMD as the recommended client registration already shipped (#1148)
  #   * SEP-1303 (input validation as a Tool Execution Error) already shipped
  #     (#1657)
  #   * RFC 9728 protected-resource metadata and the `WWW-Authenticate`
  #     fallback both already exist
  #   * JSON Schema 2020-12 is the default dialect, which our schemas are
  #
  # The one obligation we did NOT already meet was the clarification that a
  # server MUST answer HTTP 403 to an invalid `Origin`. That is what
  # `Plugs.McpOriginGuard` does, and it is also #1259 finding 2 — the same gap
  # from both directions.

  # `2026-07-28` is a different ERA, not just a newer revision: it deletes the
  # `initialize` handshake entirely and moves protocol version, client info and
  # client capabilities into a per-request `_meta`. The spec's own terms are
  # "modern" (per-request metadata) vs "legacy" (handshake), and it permits a
  # "dual-era" server to serve both concurrently on one endpoint. That is what
  # we are — `do_handle/2` below is the legacy path, untouched.
  #
  # Revisions are ISO dates, so lexical >= is the era test.
  @modern_era_floor "2026-07-28"

  # What a LEGACY `initialize` may be answered with. Deliberately excludes the
  # modern revisions: the lifecycle rule is "answer with the latest you
  # support", but answering a handshake with a revision that HAS no handshake
  # hands the client a version it cannot speak. A legacy client asking for
  # something unknown must land on the newest legacy revision, not the newest
  # revision overall.
  @legacy_protocol_versions Enum.reject(
                              @supported_protocol_versions,
                              &(&1 >= @modern_era_floor)
                            )

  # Per-request `_meta` keys the modern era defines. `protocolVersion` and
  # `clientCapabilities` are REQUIRED on every request; a request missing
  # either is malformed and MUST be refused with -32602 on HTTP 400.
  @meta_protocol_version "io.modelcontextprotocol/protocolVersion"
  @meta_client_capabilities "io.modelcontextprotocol/clientCapabilities"
  @meta_server_info "io.modelcontextprotocol/serverInfo"
  @meta_client_info "io.modelcontextprotocol/clientInfo"

  # Removed by `2026-07-28`. They still work in the legacy era — `ping` is a
  # base-protocol MUST there (#1680) — so this is era-scoped, not a deletion.
  @modern_removed_methods ~w(initialize ping logging/setLevel notifications/roots/list_changed)

  # Cache hints the modern era REQUIRES on `resultType: "complete"` results
  # from a fixed set of operations. We expose all of them.
  #
  # An hour: both results change only on deploy. We advertise
  # `listChanged: false`, so there is no invalidation signal and the TTL is the
  # client's only freshness mechanism — a client can therefore run an hour
  # behind a deploy that changed the tool list. That is acceptable because a
  # call against a stale list fails with a tool error, which the spec names as
  # a reason a client MAY re-fetch early.
  #
  # `tools/list` is `private`: a credential with no writable vault (an
  # `mcp:read` grant, or every level read, #174) sees only the read-only
  # tools, so the list varies by credential and a shared cache must
  # not serve one token's list to another. Per-call authorization lives in
  # `tools/call` and does not depend on this.
  # `prompts/list` is public: `Prompts.wire_list/0` is a compile-time constant
  # and identical for every caller.
  @cacheable_results %{
    "server/discover" => %{"ttlMs" => 3_600_000, "cacheScope" => "public"},
    "tools/list" => %{"ttlMs" => 3_600_000, "cacheScope" => "private"},
    "prompts/list" => %{"ttlMs" => 3_600_000, "cacheScope" => "public"},
    "resources/templates/list" => %{"ttlMs" => 3_600_000, "cacheScope" => "public"},
    # Compiled in, the same for every caller.
    "skills/list" => %{"ttlMs" => 3_600_000, "cacheScope" => "public"},
    "skills/get" => %{"ttlMs" => 3_600_000, "cacheScope" => "public"},
    # Per user and per credential scope, and notes change constantly.
    "resources/list" => %{"ttlMs" => 60_000, "cacheScope" => "private"},
    "resources/read" => %{"ttlMs" => 0, "cacheScope" => "private"}
  }

  # `2024-11-05` is on the list for CONTINUITY, not ambition. SDKs released
  # before ~June 2025 ship `SUPPORTED_PROTOCOL_VERSIONS = ["2025-03-26",
  # "2024-11-05"]` and ABORT with "Server's protocol version is not supported"
  # on anything else. Omitting it meant such a client asked for `2024-11-05`,
  # got `2025-06-18`, and stopped connecting — a client that worked yesterday
  # breaking on an upgrade it never requested. We meet it trivially: it is
  # strictly older than what we already serve.
  #
  # Answered when a client names no version at all. Pinned to `2025-03-26`
  # rather than the list's last entry, so the floor does not drift downward
  # when an older revision is added for compatibility — this is the value the
  # server answered before negotiation existed, and a versionless client should
  # see no change.
  @default_protocol_version "2025-03-26"

  # Handshake fields are free text from the far side of the connection, so they
  # are length-bounded before they reach the log — an unbounded `clientInfo` is
  # billed as log volume on every reconnect.
  @handshake_field_limit 64

  # engram-app/engram-infra#340 — closed-set map from tool name strings to
  # atoms, used as the cardinality-bounded `:tool` tag on MCP PromEx metrics.
  # Derived from the real roster at COMPILE time, so a new tool can no longer
  # silently degrade to the `:unknown` bucket by being forgotten here.
  #
  # `String.to_atom/1` is safe precisely because this runs at compile time over
  # a closed list: the atoms intern once while compiling and this module only
  # reads the finished map afterwards — nothing per-request touches the atom
  # table, which was the whole objection to `String.to_atom/1` here.
  @tool_atoms Map.new(Tools.all_callable(), &{&1.name, String.to_atom(&1.name)})

  # The same exempt set the tool definitions use, read once at compile time
  # rather than restated here (see `dispatch_tool/4`).
  @vault_exempt Tools.vault_scoping_exempt()

  @doc """
  Entry point for every JSON-RPC call.

  `MCP-Protocol-Version` is required on subsequent HTTP requests from
  `2025-06-18`. An ABSENT header is fine — it means a pre-2025-06-18 client,
  which the spec says to treat as `2025-03-26` — but a header naming a revision
  we do not speak must be refused with 400 rather than silently served as
  though it were supported, which would leave the client believing we agreed.
  """
  def handle(conn, params) do
    emit_client_connected(conn, params)
    header = List.first(get_req_header(conn, "mcp-protocol-version"))

    case tool_call_budget(conn, params) do
      {:deny, limit, retry_after_ms} ->
        tool_call_rate_exceeded(conn, limit, retry_after_ms)

      :ok ->
        if modern_request?(header, params),
          do: modern_handle(conn, header, params),
          else: legacy_gate(conn, header, params)
    end
  end

  # Per-user `tools/call` budget (`mcp_tool_calls_per_min`) for requests
  # without an API key: API-key traffic is already under `api_rps_cap`
  # (`RequireApiRpsBudget`), and OAuth MCP had only the 600/min pre-auth
  # bucket. Counted before era validation, so a malformed call still spends.
  # `Billing.cap/2` is nil when limits are not enforced (self-host): no
  # limiter call at all.
  @tool_call_window_ms 60_000

  defp tool_call_budget(
         %{assigns: %{current_user: %{} = user} = assigns},
         %{"method" => "tools/call"} = rpc
       )
       when not is_map_key(assigns, :current_api_key) do
    case Engram.Billing.cap(user, :mcp_tool_calls_per_min) do
      # The per-user kill switch, as `api_rps_cap` 0 is: refused outright,
      # with no Retry-After a client would loop on.
      0 ->
        {:deny, 0, nil}

      limit when is_integer(limit) and limit > 0 ->
        count_tool_call(rpc, user, limit)

      _unlimited ->
        :ok
    end
  end

  defp tool_call_budget(_conn, _params), do: :ok

  # One call per keystroke, by ChatGPT and not the model: it must not use up the
  # minute the model's own calls need. `path_completion_budget/1` bounds it.
  defp count_tool_call(%{"params" => %{"name" => "mention_notes"}}, _user, _limit), do: :ok

  defp count_tool_call(_rpc, user, limit) do
    case EngramWeb.RateLimiter.hit(
           "mcp_tool_call:#{user.id}",
           @tool_call_window_ms,
           limit,
           :mcp_tool_call
         ) do
      {:allow, _count} -> :ok
      {:deny, retry_after_ms} -> {:deny, limit, retry_after_ms}
    end
  end

  # The REST refusal shape; `McpErrorEnvelope` turns it into a JSON-RPC error
  # (status kept, body in `data`), like every other MCP pipeline refusal.
  defp tool_call_rate_exceeded(conn, 0, nil) do
    EngramWeb.Plugs.Halt.json(conn, 429, %{
      error: "mcp_tool_calls_disabled",
      message: "MCP tool calls are switched off for this account. Contact support.",
      limit: 0
    })
  end

  defp tool_call_rate_exceeded(conn, limit, retry_after_ms) do
    retry_after_s = max(div(retry_after_ms + 999, 1_000), 1)

    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after_s))
    |> EngramWeb.Plugs.Halt.json(429, %{
      error: "mcp_tool_rate_exceeded",
      message:
        "Rate limit: #{limit} tool calls per minute. Retry after #{retry_after_s} seconds.",
      limit: limit,
      period_ms: @tool_call_window_ms,
      retry_after_ms: retry_after_ms
    })
  end

  # A request is modern when it carries the era's own `_meta` keys, or when the
  # header names a modern revision. Checking `_meta` first matters for the
  # unsupported-version case: a client asking for a revision we have never
  # heard of is still recognisably modern by the shape of its metadata, and the
  # spec requires it get -32022 (which it can act on) rather than a generic
  # refusal (which it cannot).
  defp modern_request?(header, params) do
    meta = request_meta(params)

    Map.has_key?(meta, @meta_protocol_version) or
      Map.has_key?(meta, @meta_client_capabilities) or
      modern_header?(header)
  end

  # `String.valid?` before the comparison, not after: header bytes are
  # attacker-controlled, and an invalid-UTF-8 blob can compare >= the era floor
  # by raw byte order. Treating that as "modern" routed a malformed header into
  # the modern validator, which then complained about a missing `_meta` key
  # instead of about the header that was actually wrong.
  defp modern_header?(header) when is_binary(header),
    do: String.valid?(header) and header >= @modern_era_floor

  defp modern_header?(_header), do: false

  defp request_meta(params) when is_non_struct_map(params) do
    case params["params"] do
      %{"_meta" => meta} when is_non_struct_map(meta) -> meta
      _ -> %{}
    end
  end

  defp request_meta(_params), do: %{}

  # -- Legacy era (`initialize` handshake) --

  defp legacy_gate(conn, header, params) do
    if is_binary(header) and header not in @supported_protocol_versions do
      conn
      |> assign(:reject_reason, "mcp unsupported version #{safe_header_label(header)}")
      |> put_status(400)
      |> send_jsonrpc_error(
        jsonrpc_id(params["id"]),
        -32_600,
        "Unsupported MCP protocol version: #{safe_header_label(header)}. " <>
          "Supported: #{Enum.join(@supported_protocol_versions, ", ")}."
      )
    else
      do_handle(conn, params)
    end
  end

  # -- Modern era (`2026-07-28`, per-request metadata) --

  defp modern_handle(conn, header, params) do
    meta = request_meta(params)
    id = jsonrpc_id(params["id"])
    version = meta[@meta_protocol_version]
    # The revision asked for: `_meta`'s, or the header's when `_meta` names none.
    requested = if is_nil(version), do: header, else: version

    cond do
      # A contradiction is refused before either value is interpreted: the
      # header and the envelope naming different revisions means the client
      # disagrees with itself, and picking one is how a request gets served
      # under rules neither side chose. This precedes even the era decision,
      # because there is no trustworthy era to decide from.
      is_binary(header) and is_binary(version) and header != version ->
        modern_error(conn, id, -32_020, "Header mismatch", %{
          "header" => "MCP-Protocol-Version",
          "headerValue" => safe_header_label(header),
          "bodyValue" => safe_header_label(version)
        })

      # Then era, and version-support before that. Both precede every
      # modern-only requirement below, because those requirements do not apply
      # to a request that asked for an older revision.
      #
      # A version we do not implement is -32022 whichever era it names: the
      # client needs the supported list to retry with, and has no other way to
      # get it. Also when only the header names it: complaining about a missing
      # `_meta` key would hide that list (#3405).
      is_binary(requested) and requested not in @supported_protocol_versions ->
        modern_error(conn, id, -32_022, "Unsupported protocol version", %{
          "supported" => @supported_protocol_versions,
          "requested" => safe_header_label(requested)
        })

      # The ERA is whatever the client DECLARED, not whatever shape its
      # metadata took. A client can carry modern per-request `_meta` while
      # asking for a revision that has no `resultType` and no caching model;
      # answering that with a modern envelope replies in a dialect it did not
      # ask for. The `_meta` shape only tells us where to READ the declared
      # version — it does not promote the request to a newer revision.
      #
      # This MUST come before the `_meta` requirements below.
      # `clientCapabilities` is required only in the modern era, so validating
      # it first rejected a well-formed legacy request with -32602 for omitting
      # a field its revision never defined.
      is_binary(version) and version < @modern_era_floor ->
        legacy_gate(conn, header, params)

      # From here down the request is modern, so the era's own rules apply.
      # `Mcp-Method` restates the body's method so an
      # intermediary can route without parsing the body. A mismatch means the
      # two disagree about what is being called.
      method_header_mismatch?(conn, params) ->
        modern_error(conn, id, -32_020, "Header mismatch", %{
          "header" => "Mcp-Method",
          "headerValue" => safe_header_label(List.first(get_req_header(conn, "mcp-method"))),
          "bodyValue" => tool_name_label(params["method"])
        })

      name_header_mismatch?(conn, params) ->
        modern_error(conn, id, -32_020, "Header mismatch", %{
          "header" => "Mcp-Name",
          "headerValue" => safe_header_label(List.first(get_req_header(conn, "mcp-name"))),
          "bodyValue" => tool_name_label(named_target(params))
        })

      not is_binary(version) ->
        modern_error(conn, id, -32_602, "Invalid params: #{@meta_protocol_version} is required")

      not is_non_struct_map(meta[@meta_client_capabilities]) ->
        modern_error(
          conn,
          id,
          -32_602,
          "Invalid params: #{@meta_client_capabilities} is required"
        )

      true ->
        modern_dispatch(conn, params, id)
    end
  end

  # Compared as raw binaries: an invalid-UTF-8 header cannot equal a valid
  # method name, so it mismatches and is refused rather than crashing a
  # String function or being silently ignored.
  defp method_header_mismatch?(conn, params) do
    case get_req_header(conn, "mcp-method") do
      [declared | _] -> declared != params["method"]
      [] -> false
    end
  end

  # `Mcp-Name` restates what the call names. A value a header cannot hold is
  # sent as `=?base64?...?=`; one that does not decode is compared as it is, so
  # it mismatches.
  defp name_header_mismatch?(conn, params) do
    case {get_req_header(conn, "mcp-name"), named_target(params)} do
      {[declared | _], target} when is_binary(target) -> decode_name(declared) != target
      _ -> false
    end
  end

  defp named_target(%{"method" => "resources/read", "params" => %{"uri" => uri}}), do: uri

  defp named_target(%{"method" => method, "params" => %{"name" => name}})
       when method in ["tools/call", "prompts/get"],
       do: name

  defp named_target(_params), do: nil

  defp decode_name("=?base64?" <> rest = raw) do
    with true <- String.ends_with?(rest, "?="),
         {:ok, name} <- Base.decode64(binary_part(rest, 0, byte_size(rest) - 2)) do
      name
    else
      _ -> raw
    end
  end

  defp decode_name(raw), do: raw

  # A removed method sent as a REQUEST gets 404 + -32601. Sent as a
  # NOTIFICATION it gets an acknowledgement and nothing else: JSON-RPC says the
  # receiver MUST NOT respond to a notification, and MCP adds that an id MUST
  # NOT be null — this clause used to match on the method alone, so it answered
  # notifications with a 404 body carrying `"id": null`, breaking both, and
  # telling a sender that was not listening.
  #
  # `notifications/roots/list_changed` is on the removed list and is only ever
  # sent as a notification, so it hit this every time.
  defp modern_dispatch(conn, %{"jsonrpc" => "2.0", "id" => _, "method" => method} = params, id)
       when method in @modern_removed_methods do
    _ = params

    conn
    |> put_status(404)
    |> send_jsonrpc_error(
      id,
      -32_601,
      "Method not found: #{tool_name_label(method)} was removed in #{@modern_era_floor}"
    )
  end

  defp modern_dispatch(conn, %{"jsonrpc" => "2.0", "method" => method}, _id)
       when method in @modern_removed_methods do
    send_resp(conn, 202, "")
  end

  defp modern_dispatch(conn, %{"jsonrpc" => "2.0", "id" => _id, "method" => method} = params, id) do
    case dispatch(conn, method, params["params"] || %{}) do
      {:ok, result} ->
        send_result(conn, id, modern_result(result, method))

      # An unrecognised method is 404 on HTTP in this era, not a 200 carrying
      # an error — the status is how a dual-era client tells a modern server
      # from a legacy one without parsing the body.
      {:error, -32_601, message} ->
        conn |> put_status(404) |> send_jsonrpc_error(id, -32_601, message)

      {:error, code, message} ->
        send_jsonrpc_error(conn, id, code, message)
    end
  end

  # Notification: no id, so no response. `_meta` still had to validate above.
  defp modern_dispatch(conn, %{"jsonrpc" => "2.0", "method" => _method}, _id) do
    send_resp(conn, 202, "")
  end

  defp modern_dispatch(conn, _params, id) do
    send_jsonrpc_error(conn, id, -32_600, "Invalid Request")
  end

  # Every modern result MUST carry `resultType`, and SHOULD identify the server
  # in `_meta` — both exist so a stateless request is self-describing, with no
  # handshake to have established either.
  defp modern_result(result, method) when is_non_struct_map(result) do
    result
    |> Map.put_new("resultType", "complete")
    |> Map.update("_meta", %{@meta_server_info => server_info()}, fn meta ->
      Map.put_new(meta, @meta_server_info, server_info())
    end)
    |> Map.merge(Map.get(@cacheable_results, method, %{}))
  end

  defp modern_error(conn, id, code, message, data \\ nil) do
    error =
      %{"code" => code, "message" => message}
      |> then(&if data, do: Map.put(&1, "data", data), else: &1)

    # On the request's log line, which otherwise says 400 and nothing else.
    # Never `bodyValue`: for `Mcp-Name` it is a tool argument.
    detail = data && (data["header"] || data["requested"])

    conn
    |> assign(:reject_reason, Enum.join(["mcp", message | List.wrap(detail)], " "))
    |> put_status(400)
    |> json(%{"jsonrpc" => "2.0", "id" => id, "error" => error})
  end

  defp do_handle(conn, %{"jsonrpc" => "2.0", "id" => id, "method" => method} = params) do
    result = dispatch(conn, method, params["params"] || %{})
    send_jsonrpc(conn, id, result)
  end

  # Notification (no id) — acknowledge
  defp do_handle(conn, %{"jsonrpc" => "2.0", "method" => _method}) do
    send_resp(conn, 202, "")
  end

  defp do_handle(conn, _params) do
    send_jsonrpc_error(conn, nil, -32_600, "Invalid Request")
  end

  # Streamable-HTTP clients may open a GET for a server-initiated SSE stream,
  # or DELETE to terminate a session. This server is POST-only JSON-RPC and
  # offers neither, so respond 405 with Allow per the MCP spec — not 404,
  # which clients treat as a missing endpoint and abort the connection.
  #
  # One action per verb, deliberately. A single shared action is the shape
  # `Config.CSRFRoute` flags: a GET route reaching the same controller action as
  # a state-changing verb is how a mutation gets triggerable by navigation. It
  # is not a real CSRF here (both answers are a bodyless 405 that changes
  # nothing), but the router should not carry the shape at all. Keep them split
  # even though the bodies are identical.
  def unsupported_transport_get(conn, _params), do: method_not_allowed(conn)

  def unsupported_transport_delete(conn, _params), do: method_not_allowed(conn)

  defp method_not_allowed(conn) do
    # Normal step of every Streamable-HTTP connect, so log it at :info, not :warning.
    conn
    |> assign(:expected_client_status, true)
    |> put_resp_header("allow", "POST")
    |> send_resp(405, "")
  end

  @doc """
  Protocol revisions this server can speak, newest first.

  Public so tests and the negotiation logic read one list rather than
  restating it.
  """
  @spec supported_protocol_versions() :: [String.t(), ...]
  def supported_protocol_versions, do: @supported_protocol_versions

  @doc """
  Revisions a LEGACY `initialize` handshake may be answered with.

  Excludes the modern era: `2026-07-28` has no handshake, so answering one
  with it hands the client a revision it cannot speak.
  """
  @spec legacy_protocol_versions() :: [String.t(), ...]
  def legacy_protocol_versions, do: @legacy_protocol_versions

  @doc """
  The revision to answer a handshake with.

  Per the lifecycle spec: echo the requested version when we support it,
  otherwise answer with the latest we do support. Neither branch fails the
  handshake — a version mismatch is for the client to act on, not a reason to
  refuse the connection.
  """
  @spec negotiate_protocol_version(term()) :: String.t()
  def negotiate_protocol_version(requested) when is_binary(requested) do
    if requested in @legacy_protocol_versions,
      do: requested,
      else: List.first(@legacy_protocol_versions)
  end

  def negotiate_protocol_version(nil), do: @default_protocol_version

  # A non-string version is a malformed request, not a legacy client, so it
  # gets the newest rather than the floor.
  def negotiate_protocol_version(_other), do: List.first(@legacy_protocol_versions)

  @doc """
  Structured metadata for the `mcp_handshake` log line.

  Public only so it can be unit-tested without asserting on rendered log text.

  Carries `mcp_protocol_requested` alongside `mcp_protocol_served` so a
  DOWNGRADE is visible: the two are equal on a normal handshake and differ when
  a client asked for something outside `supported_protocol_versions/0`. That
  difference is the signal for when a revision can be retired, and it is not
  recoverable from anywhere else.
  """
  @spec handshake_metadata(term()) :: keyword()
  # `is_non_struct_map/1`, not `is_map/1`, in BOTH places. Two reasons a
  # non-plain-map reaches here:
  #
  #   * JSON-RPC 2.0 allows array-form `params`, and an empty list is truthy, so
  #     `params["params"] || %{}` passes a list straight through.
  #   * The endpoint parses `:multipart` with `pass: ["*/*"]`, so an
  #     authenticated multipart POST with a file field named `params[clientInfo]`
  #     puts a `%Plug.Upload{}` here. A struct matches `%{}` but does not
  #     implement `Access`, so `info["name"]` raises and the handshake 500s.
  def handshake_metadata(params) when not is_non_struct_map(params),
    do: handshake_metadata(%{})

  def handshake_metadata(params) do
    client =
      case params["clientInfo"] do
        info when is_non_struct_map(info) -> info
        _ -> %{}
      end

    Metadata.with_category(:info, :lifecycle,
      mcp_protocol_requested: bounded(params["protocolVersion"]),
      mcp_client_name: bounded(client["name"]),
      mcp_client_version: bounded(client["version"]),
      mcp_protocol_served: negotiate_protocol_version(params["protocolVersion"])
    )
  end

  # JSON-RPC 2.0 allows an id of string, number or null, and nothing else. The
  # endpoint parses `:multipart` with `pass: ["*/*"]`, so a form part named `id`
  # WITH A FILENAME arrives as a `%Plug.Upload{}` — a map, so no container guard
  # catches it, and it has no `Jason.Encoder`, so echoing it raises
  # `Protocol.UndefinedError` and turns this 400 into a 500. A 500 here is not
  # cosmetic: it fires Sentry and feeds `HTTPCode_Target_5XX_Count`, the one
  # status class that actually pages.
  defp jsonrpc_id(id) when is_binary(id) or is_number(id), do: id
  defp jsonrpc_id(_id), do: nil

  # A raw header value, unlike a JSON-decoded one, is arbitrary bytes: it need
  # not be valid UTF-8 and has no length bound short of the server's header
  # limit. Echoing it unchecked let invalid UTF-8 raise `Jason.EncodeError`
  # while rendering the 400 — turning the intended refusal into a 500 — and let
  # a 4 KB header come back verbatim in the error body.
  # No non-binary clause: `get_req_header/2` only ever yields binaries, and
  # dialyzer flags the dead branch.
  defp safe_header_label(value) do
    if String.valid?(value), do: bounded(value), else: "<invalid>"
  end

  defp bounded(nil), do: "unknown"

  # Byte guard FIRST. `String.slice/3` counts graphemes, and a grapheme cluster
  # is unbounded in size — 64 clusters of "a" plus 5,000 combining marks is
  # ~640 KB that survives "bounded at 64" intact, turning one authenticated
  # handshake into megabytes of Loki ingest. That is the exact cost this bound
  # exists to prevent.
  #
  # Labelled, not truncated: `binary_slice/3` would cut mid-codepoint and hand
  # the JSON formatter invalid UTF-8, crashing the log call. An oversize value
  # has no diagnostic worth anyway — the fact worth keeping is that it was
  # oversize. 4 bytes per grapheme is the UTF-8 maximum, so anything under the
  # guard is genuinely bounded by the slice below.
  defp bounded(value) when is_binary(value) and byte_size(value) > @handshake_field_limit * 4,
    do: "<oversize>"

  defp bounded(value) when is_binary(value),
    do: String.slice(value, 0, @handshake_field_limit)

  # A non-string handshake field is labelled by TYPE, never rendered. Rendering
  # it would put an arbitrary client-supplied term into Loki, and the value
  # carries no diagnostic worth that: what matters is that the client sent the
  # wrong shape. Same treatment `tool_name_label/1` gives a bad tool name, and
  # the JSON types are the same closed set.
  defp bounded(value), do: tool_name_label(value)

  # `params` is NOT necessarily a plain map: JSON-RPC 2.0 allows array-form
  # params (and `[]` is truthy, so `params["params"] || %{}` passes it through),
  # and the endpoint parses multipart with `pass: ["*/*"]`, so a field named
  # `params` lands a `%Plug.Upload{}`. `Access` raises on both. Indexing it
  # directly is the crash `handshake_metadata/1` already guards against; this is
  # the one other reader, and it must use the same guard.
  defp requested_protocol_version(params) when is_non_struct_map(params),
    do: params["protocolVersion"]

  defp requested_protocol_version(_params), do: nil

  # -- Method dispatch --

  defp dispatch(_conn, "initialize", params) do
    Logger.info("mcp_handshake", handshake_metadata(params))

    {:ok,
     %{
       "protocolVersion" => requested_protocol_version(params) |> negotiate_protocol_version(),
       "serverInfo" => handshake_server_info(),
       "capabilities" => Mentions.declare(@capabilities),
       "instructions" => @instructions
     }}
  end

  # Base protocol in every revision we serve: the receiver MUST respond
  # promptly with an empty result. Params (a `_meta.progressToken`) are
  # ignored by design — there is no progress to report on a liveness check.
  #
  # SEP-2575 removes `ping` from the stateless 2026 revision, but the header
  # gate already refuses that revision outright, so no clause is needed for it.
  #
  # No `OriginStats.record/2` here, unlike `tools/call` below. That call exists
  # so a client sending nothing but malformed arguments stays visible to abuse
  # fingerprinting; a liveness check carries no such signal. Clients ping on a
  # timer, so recording it would bury the fingerprint data in keepalive noise
  # for an endpoint that reads nothing and writes nothing. The bucket in
  # `PreAuthRateLimit` (600/60s) is what bounds ping volume.
  defp dispatch(_conn, "ping", _params) do
    {:ok, %{}}
  end

  # MUST be implemented in `2026-07-28`. It is the modern replacement for the
  # information `initialize` used to return, and the probe a dual-era client
  # uses on stdio to decide which era a server speaks.
  defp dispatch(_conn, "server/discover", _params) do
    {:ok,
     %{
       "supportedVersions" => @supported_protocol_versions,
       # Skills need this era, so `initialize` and the card do not name them.
       "capabilities" => @capabilities |> Skills.declare() |> Mentions.declare(),
       "instructions" => @instructions,
       # This era's only place for it; `modern_result/2` keeps what is here.
       "_meta" => %{@meta_server_info => handshake_server_info()}
     }}
  end

  # The same check `tools/call` applies to a vault write (a credential that
  # can write no vault), so every listed tool is one the caller can call. The
  # per-vault check stays at call time: a credential that can write SOME vault
  # lists the write tools. No plan gate: API keys write on every tier (#1974).
  defp dispatch(conn, "tools/list", _params) do
    extras = if Tools.chatgpt_extras?() and chatgpt?(conn), do: Tools.wire_chatgpt(), else: []
    tools = Tools.wire_list() ++ extras

    tools =
      if read_only_grant?(conn),
        do: Enum.reject(tools, &Tools.writes_vault?(&1["name"])),
        else: tools

    {:ok, %{"tools" => tools}}
  end

  defp dispatch(_conn, "prompts/list", _params) do
    {:ok, %{"prompts" => Prompts.wire_list()}}
  end

  # Unknown name and bad arguments are both -32602, per the prompts spec.
  defp dispatch(_conn, "prompts/get", params) when is_non_struct_map(params) do
    case Prompts.get(params["name"], Map.get(params, "arguments") || %{}) do
      {:ok, result} -> {:ok, result}
      {:error, msg} -> {:error, -32_602, msg}
    end
  end

  defp dispatch(_conn, "prompts/get", _params) do
    {:error, -32_602, "Invalid params: name required"}
  end

  defp dispatch(_conn, "resources/templates/list", _params) do
    {:ok, %{"resourceTemplates" => [Resources.template()]}}
  end

  defp dispatch(conn, "resources/list", params) do
    user = conn.assigns.current_user
    cursor = if is_non_struct_map(params), do: params["cursor"]

    case Resources.list(user, accessible_vaults(user, conn), cursor) do
      {:ok, result} -> {:ok, with_app_entry(result, cursor)}
      :error -> {:error, -32_602, "Invalid params: unknown cursor"}
    end
  end

  defp dispatch(conn, "resources/read", %{"uri" => uri}) when is_binary(uri) do
    cond do
      Skills.uri?(uri) -> skill_result(Skills.contents(uri))
      Resources.app_uri?(uri) -> read_app(uri)
      true -> read_note(conn, uri)
    end
  end

  defp dispatch(_conn, "resources/read", _params) do
    {:error, -32_602, "Invalid params: uri required"}
  end

  defp dispatch(_conn, "skills/list", _params) do
    if Skills.enabled?(), do: {:ok, %{"skills" => Skills.list()}}, else: method_not_found()
  end

  # Answered whatever the client declared: Claude does not name the extension
  # on every request.
  defp dispatch(_conn, "skills/get", params) do
    uri = if is_non_struct_map(params), do: params["uri"]

    if Skills.enabled?(),
      do: skill_result(with {:ok, entry} <- Skills.get(uri), do: {:ok, %{"skill" => entry}}),
      else: method_not_found()
  end

  defp dispatch(
         conn,
         "completion/complete",
         %{"ref" => %{"type" => _} = ref, "argument" => %{"name" => name, "value" => value}} =
           params
       )
       when is_binary(name) and is_binary(value) do
    user = conn.assigns.current_user
    template = Resources.template_uri()

    completion =
      case {ref, name} do
        {%{"type" => "ref/resource", "uri" => ^template}, "vault"} ->
          Resources.complete_vaults(accessible_vaults(user, conn), value)

        {%{"type" => "ref/resource", "uri" => ^template}, "path"} ->
          with {:allow, _} <- path_completion_budget(user),
               {:ok, vault} <- completion_vault(user, params["context"], conn) do
            Resources.complete_paths(user, vault, value, completion_client(conn))
          else
            _ -> Resources.completion([])
          end

        # Prompt arguments are free text; nothing to suggest.
        _ ->
          Resources.completion([])
      end

    {:ok, %{"completion" => completion}}
  end

  defp dispatch(_conn, "completion/complete", _params) do
    {:error, -32_602, "Invalid params: ref and argument required"}
  end

  defp dispatch(conn, "tools/call", %{"name" => name, "arguments" => args}) do
    start_mono = System.monotonic_time()
    trace_tool(name)

    # OriginStats runs for every call against a KNOWN tool regardless of whether
    # its arguments turn out to be valid — a client that always sends malformed
    # args must not be invisible to abuse fingerprinting (#1491/#1492).
    #
    # The one usage meter here is `interactions_per_day` (`Engram.DailyBudget`:
    # checked below, charged by `run_metered/4` only when the tool succeeded).
    # `ai_searches_per_day` is charged
    # inside `Engram.Search.search/4`, the funnel every retrieval passes through,
    # so this controller cannot forget to charge a new retrieval tool. Volume is
    # bounded per user by `mcp_tool_calls_per_min` (`tool_call_budget/2`, OAuth)
    # or `api_rps_cap` (API keys), and by `PreAuthRateLimit` on the pipeline.
    with {:ok, tool} <- Tools.get(name),
         :ok <- check_read_only_grant(conn, tool),
         user = conn.assigns.current_user,
         # §E — record origin fingerprint for daily-rollup aggregation.
         _ = OriginStats.record(user.id, List.first(get_req_header(conn, "user-agent"))),
         args = drop_exempt_vault_id(tool, args),
         :ok <- validate_tool_args(tool, args),
         # After validation: a malformed call never reaches a handler, so it is
         # not an interaction. Refused as a tool result (`isError`), not a 429,
         # so the model reads the cap and the reset and tells the user
         # instead of seeing a transport failure.
         :ok <- check_interactions(tool, user) do
      run_metered(tool, user, normalize_args(tool, args), conn)
    else
      {:error, :interactions_exceeded, cap} ->
        {:error, refusal} = Handlers.budget_refusal(:interactions_per_day, cap)
        error_result(refusal)

      :error ->
        {:error, -32_602, "Unknown tool: #{tool_name_label(name)}"}

      :read_only_grant ->
        error_result(
          {:vault_read_only,
           "This connection was granted read-only access: #{name} changes vault data and is not " <>
             "available. Reconnect without \"Read only\" to allow changes.", sign_in_meta(conn)}
        )

      {:error, tool_name, msg} ->
        # `with`/`else` doesn't carry earlier clauses' bindings into `else` —
        # validate_tool_args threads the tool name through its own error
        # value rather than relying on an outer `tool` binding here.
        emit_rejected_call_telemetry(conn.assigns.current_user, tool_name, start_mono, msg)
        record_rejected_files(tool_name, args)

        # A Tool Execution Error, not a Protocol Error. The spec reserves
        # protocol errors for an unknown tool or a malformed request, and
        # routes anything the model could fix by retrying with different
        # arguments through `isError: true` so it can self-correct — a
        # protocol error just aborts the call (SEP-1303). The rejection is
        # unchanged: the handler still never runs.
        error_result({:invalid_arguments, msg})
    end
  end

  defp dispatch(_conn, "tools/call", _params) do
    {:error, -32_602, "Invalid params: name and arguments required"}
  end

  defp dispatch(_conn, _method, _params) do
    method_not_found()
  end

  defp method_not_found, do: {:error, -32_601, "Method not found"}

  # The extension wants -32602 here, not the -32002 of the other resources.
  defp skill_result({:ok, result}), do: {:ok, result}
  defp skill_result(:error), do: {:error, -32_602, "No skill is served at this uri"}

  # The upload widget heads the first page while its flag is on.
  defp with_app_entry(result, nil) do
    if UploadLinks.enabled?(:widget),
      do: Map.update!(result, "resources", &[Resources.app_entry() | &1]),
      else: result
  end

  defp with_app_entry(result, _cursor), do: result

  # An MCP Apps `ui://` URI is matched before the note template. Off (the
  # widget needs `mcp_upload_widget` and `mcp_upload_links`), every `ui://`
  # read is the same -32002 as an unknown one.
  defp read_app(uri) do
    with true <- UploadLinks.enabled?(:widget),
         {:ok, result} <- Resources.app_contents(uri) do
      {:ok, result}
    else
      _ -> {:error, -32_002, "Resource not found: #{uri}"}
    end
  end

  # The vault is looked up by slug inside `accessible_vaults/2`, so a URI can
  # reach nothing a tool call cannot, and an out-of-scope vault, a missing
  # vault and a missing note all answer the same -32002.
  defp read_note(conn, uri) do
    user = conn.assigns.current_user

    case Resources.parse(uri) do
      {:ok, slug, path} ->
        with {:ok, vault} <- Resources.find_vault(accessible_vaults(user, conn), slug),
             {:ok, note} <- Engram.Notes.get_note(user, vault, path) do
          {:ok, Resources.contents(uri, note)}
        else
          _ -> {:error, -32_002, "Resource not found: #{uri}"}
        end

      :error ->
        {:error, -32_602, "Invalid params: uri must look like engram://{vault}/{path}"}
    end
  end

  # Which tool, on the request span (OTel MCP semconv names), so Tempo
  # answers "which tool, which user" with `app.user_id` (`TraceUserAttrs`).
  # Bounded: a name off the roster is `unknown`, never client text.
  defp trace_tool(name) do
    OpenTelemetry.Tracer.set_attributes([
      {"mcp.method.name", "tools/call"},
      {"gen_ai.tool.name", @tool_atoms |> Map.get(name, :unknown) |> Atom.to_string()}
    ])
  end

  # Enforced at call time, not only by hiding the tool from `tools/list`: a
  # client can call any name it likes, including retired aliases never listed.
  # Only tools that write vault data (`Tools.writes_vault?/1`): send_feedback
  # changes nothing in a vault, so a read-only grant may still send it.
  defp check_read_only_grant(conn, tool) do
    if Tools.writes_vault?(tool.name) and read_only_grant?(conn),
      do: :read_only_grant,
      else: :ok
  end

  # What makes ChatGPT offer to sign the user in again (OpenAI, "Triggering
  # authentication UI"; both `error` and `error_description` are required).
  # Only for an OAuth grant: an API key has no sign-in that would help.
  #
  # A missing or expired token never gets here: the pipeline answers it with
  # the HTTP 401 the MCP spec requires (`McpAuthChallenge`).
  defp sign_in_meta(%{assigns: %{oauth_scope: scope}} = conn) when is_binary(scope) do
    challenge =
      OAuthMetadata.bearer_challenge(conn,
        scope: Engram.OAuth.write_scope(),
        error: "insufficient_scope",
        error_description: "This connection is read-only. Sign in again and allow changes."
      )

    %{"mcp/www_authenticate" => [challenge]}
  end

  defp sign_in_meta(_conn), do: %{}

  # The OAuth client the credential was issued to, else what the request calls
  # itself: OpenAI documents no marker for its scan of a published plugin. Codex
  # shares the client, so it counts too. Never an authorization input.
  defp chatgpt?(conn) do
    current_client_family() == "chatgpt" or
      with {:ok, %{"client_id" => id}} <- conn.assigns[:grant_claims],
           {:ok, client} <- Engram.OAuth.get_client(id) do
        match?({"chatgpt", _}, McpClient.of_client(client))
      else
        _ -> false
      end
  end

  # No vault the credential can write, listed or created later: an `mcp:read`
  # grant, or every level read (#174, #332). Write tools are hidden and refused.
  # An unrestricted credential writes everywhere: answered without reading
  # the vault list.
  defp read_only_grant?(conn) do
    case Engram.Permissions.vault_scope(conn) do
      :all ->
        false

      scope ->
        live = Enum.map(Engram.Vaults.list_vaults(conn.assigns.current_user), & &1.id)
        not Engram.Permissions.writable_anywhere?(scope, live)
    end
  end

  # A credential that can write SOME vault still lists the write tools, so the
  # vault each call acts on is checked here, after it is resolved. The tool is
  # listed and the call well-formed, so this is a Tool Execution Error
  # (`isError: true`) the model can act on by picking another vault, the same
  # shape as a no-access vault. No sign-in challenge here, unlike
  # `check_read_only_grant/2`: another vault is the likelier fix, and the
  # grant already holds the write scope.
  defp check_vault_writable(conn, tool, vault) do
    if not Tools.writes_vault?(tool.name) or
         Engram.Permissions.decide(Engram.Permissions.vault_scope(conn), vault, :write) == :ok do
      :ok
    else
      {:error,
       {:vault_read_only,
        "Vault #{vault.name || vault.id} is read-only for this connection: #{tool.name} " <>
          "changes notes and is not available there. Use a vault this connection can write, " <>
          "or reconnect with write access to this one."}}
    end
  end

  defp tool_name_label(name) when is_binary(name), do: name
  defp tool_name_label(name) when is_map(name), do: "<object>"
  defp tool_name_label(name) when is_list(name), do: "<array>"
  defp tool_name_label(name) when is_boolean(name), do: to_string(name)
  defp tool_name_label(name) when is_number(name), do: to_string(name)
  defp tool_name_label(nil), do: "null"

  # Emits the same [:engram, :mcp, :tool, :stop] event `call_tool/4` emits on
  # a real dispatch, so a call rejected by argument validation is still
  # visible on the MCP PromEx dashboards instead of disappearing entirely
  # (found in adversarial review of #1491/#1492's fix).
  defp emit_rejected_call_telemetry(user, tool_name, start_mono, msg) do
    tool_atom = Map.get(@tool_atoms, tool_name, :unknown)

    :telemetry.execute(
      [:engram, :mcp, :tool, :stop],
      %{duration: System.monotonic_time() - start_mono, result_bytes: byte_size_safe(msg)},
      %{tool: tool_atom, status: :invalid_args, code: "invalid_arguments"}
    )

    emit_tool_analytics(user, tool_atom, :invalid_args, "invalid_arguments")
  end

  # ChatGPT fills `files` itself, so a rejected call is our only evidence of
  # what it sent: record the shape (types and names, never a value).
  defp record_rejected_files("import_chat_files", %{} = args),
    do: if(RemoteImport.enabled?(), do: RemoteImport.record_shape(args["files"]), else: :ok)

  defp record_rejected_files(_tool_name, _args), do: :ok

  # #1491/#1492 — the JSON-RPC layer never checked a call's arguments against
  # the tool's own advertised inputSchema, so a caller using the wrong key
  # name (or an absent/null/wrong-typed arg) fell through each handler's
  # `args["key"] || default` fallback and silently ran against that default
  # (e.g. vault root) instead of erroring. Validates EVERY declared property
  # present in `args` (not just required ones — an optional arg like
  # `vault_id` sent as the wrong type is the same silent-wrong-target failure
  # class), plus presence for required ones. An explicit "" stays valid for
  # tools like list_folder that use it to mean "root". `arguments` itself may
  # not be a JSON object at all (client sent a string/array/null) — reject
  # that outright, independent of whether the tool has any required args, so
  # it can't reach a handler's map access.

  # The server's own `server/discover` "instructions" tell every model to pass
  # `vault_id` on EVERY tool call, since MCP keeps no active-vault state
  # between calls. `list_vaults` (`@vault_exempt`, no `vault_id` property at
  # all) used to reject that as an unknown argument — a model obeying the
  # server's own instruction had no way to avoid the error. Dropped here,
  # before validation, but ONLY when the tool doesn't declare `vault_id`
  # itself: `set_vault` is also in `@vault_exempt` but declares its OWN
  # `vault_id` (the vault to validate, a real required-by-meaning arg), so it
  # must reach `validate_declared_args` untouched. Every other undeclared key
  # on every tool, including these two, is still rejected below.
  defp drop_exempt_vault_id(%{name: name} = tool, args)
       when is_map(args) and name in @vault_exempt do
    properties = get_in(tool.inputSchema, ["properties"]) || %{}
    if Map.has_key?(properties, "vault_id"), do: args, else: Map.delete(args, "vault_id")
  end

  defp drop_exempt_vault_id(_tool, args), do: args

  defp validate_tool_args(tool, args) when not is_map(args) do
    {:error, tool.name, "Arguments must be an object"}
  end

  # #1492 REOPENED (found reviewing task 3.5): making an optional arg's own
  # key the only thing that varies across a tool (list_folder's `folder`
  # dropped out of `required`) meant a caller using the WRONG key name for
  # it — e.g. "path" instead of "folder" — was no longer caught by the
  # required/type checks below, since neither of those inspects a key that
  # ISN'T declared. It fell straight through the handler's `args["folder"]
  # || ""` fallback to the vault root, silently. This is the same
  # silent-wrong-target class #1491/#1492 already closed for missing/
  # wrong-typed DECLARED args, just triggered by an undeclared key instead —
  # closed here, at the same shared choke point, for every tool at once, so
  # it can't reopen again the next time some other tool's required arg goes
  # optional. `hidden_params` (declared on the tool_def, not the wire
  # `inputSchema`) is the escape hatch for a handler that intentionally
  # reads an undocumented alias for a declared key (edit_note's
  # `old_text`/`new_text` for `find`/`replace`) — it must stay reachable
  # without being advertised, so it is checked for membership but never
  # listed in the "Valid arguments" a caller sees.
  defp validate_tool_args(tool, args) do
    properties = Tools.params(tool)
    declared = MapSet.new(Map.keys(properties) ++ Map.get(tool, :hidden_params, []))
    unknown = args |> Map.keys() |> Enum.reject(&MapSet.member?(declared, &1))

    case unknown do
      [] -> validate_declared_args(tool, args, properties)
      _ -> {:error, tool.name, unknown_argument_message(tool.name, unknown, properties)}
    end
  end

  # A caller-supplied key name is echoed straight into this message, so an
  # adversarial or oversized client payload must not blow up the response it
  # caused: each echoed key is capped at 64 chars, and at most 10 keys are
  # echoed (the rest collapse into a count) regardless of how many were sent.
  @max_echoed_keys 10
  @max_echoed_key_length 64

  defp unknown_argument_message(name, unknown, properties) do
    total = length(unknown)
    label = if total == 1, do: "argument", else: "arguments"

    quoted =
      unknown
      |> Enum.take(@max_echoed_keys)
      |> Enum.map_join(", ", &~s("#{truncate_key(&1)}"))

    quoted =
      if total > @max_echoed_keys,
        do: "#{quoted}, and #{total - @max_echoed_keys} more",
        else: quoted

    valid =
      case properties |> Map.keys() |> Enum.sort() do
        [] -> "#{name} takes no arguments."
        keys -> "Valid arguments: #{Enum.join(keys, ", ")}."
      end

    "Unknown #{label} #{quoted} for #{name}. #{valid}"
  end

  defp truncate_key(key) do
    if String.length(key) > @max_echoed_key_length do
      String.slice(key, 0, @max_echoed_key_length) <> "..."
    else
      key
    end
  end

  defp validate_declared_args(tool, args, properties) do
    required = get_in(tool.inputSchema, ["required"]) || []

    # `paths` in place of a tool's required `path`, where it takes both.
    instead = for {key, other} <- Map.get(tool, :instead_of, %{}), args[other], do: key
    required = required -- instead

    invalid =
      Enum.filter(Map.keys(properties), fn key ->
        case Map.get(args, key) do
          nil -> key in required
          value -> not matches_schema_type?(value, Map.get(properties, key))
        end
      end)

    case invalid do
      [] -> :ok
      _ -> {:error, tool.name, invalid_argument_message(tool.name, invalid, args)}
    end
  end

  # ChatGPT, not the model, turns a chosen file into an object with a
  # download link, and sometimes it does not: a bare ID or name arrives. The
  # model cannot fix that by correcting `files`, so say what can be done.
  defp invalid_argument_message("import_chat_files", ["files"], %{"files" => files} = args)
       when is_list(files) do
    if Enum.any?(files, &is_binary/1),
      do: Handlers.unlinked_chat_files_message(),
      else: invalid_argument_message(nil, ["files"], args)
  end

  defp invalid_argument_message(_name, invalid, _args),
    do: "Invalid or missing argument(s): #{Enum.join(invalid, ", ")}"

  # Coerces a whole-number float (e.g. `2.0`) into a real integer for any
  # property whose schema declares `"type" => "integer"`, so handlers that
  # pattern-match on integer literals (e.g. patch_note's `occurrence: -1`)
  # get an actual integer rather than a float that passed validation but
  # can't match those clauses (found in adversarial review of #1491/#1492's
  # fix — update_section's `level` and patch_note's `occurrence` are both
  # declared `"integer"` but were never coerced, so a JSON client that always
  # encodes numbers as floats could pass validation and still misbehave).
  defp normalize_args(tool, args) when is_map(args) do
    properties = get_in(tool.inputSchema, ["properties"]) || %{}

    Enum.reduce(properties, args, fn {key, schema}, acc ->
      case {schema["type"], Map.get(acc, key)} do
        {"integer", value} when is_float(value) -> Map.put(acc, key, trunc(value))
        _ -> acc
      end
    end)
  end

  defp matches_schema_type?(value, %{"type" => "string"}), do: is_binary(value)
  defp matches_schema_type?(value, %{"type" => "boolean"}), do: is_boolean(value)
  defp matches_schema_type?(value, %{"type" => "number"}), do: is_number(value)

  defp matches_schema_type?(value, %{"type" => "integer"}),
    do: is_integer(value) or (is_float(value) and value == trunc(value))

  defp matches_schema_type?(value, %{"type" => "array"} = schema) do
    is_list(value) and
      (is_nil(schema["items"]) or Enum.all?(value, &matches_schema_type?(&1, schema["items"])))
  end

  defp matches_schema_type?(value, %{"type" => "object"}), do: is_map(value)
  # No declared type, or a type this validator doesn't model (e.g. a future
  # JSON-Schema union type) — fail open rather than crash the whole
  # validation gate on a schema shape we don't recognize.
  defp matches_schema_type?(_value, _schema), do: true

  defp call_tool(tool, user, vault, args) do
    # engram-app/engram-infra#340 — span emits
    # [:engram, :mcp, :tool, :stop] for the PromEx Mcp plugin.
    # Cardinality contract: only `:tool` (bounded enum from
    # `Engram.MCP.Tools.list/0`, ~18 tools) + `:status`.
    tool_atom = Map.get(@tool_atoms, tool.name, :unknown)
    start_mono = System.monotonic_time()

    :telemetry.execute(
      [:engram, :mcp, :tool, :start],
      %{system_time: System.system_time(), monotonic_time: start_mono},
      %{tool: tool_atom}
    )

    {result, status, result_bytes} = run_tool_handler(tool, user, vault, args)
    code = result_code(result)

    :telemetry.execute(
      [:engram, :mcp, :tool, :stop],
      %{duration: System.monotonic_time() - start_mono, result_bytes: result_bytes},
      %{tool: tool_atom, status: status, code: code}
    )

    emit_tool_analytics(user, tool_atom, status, code)

    result
  end

  # #1974: `mcp_client_connected` used to fire only from `initialize`. A
  # modern-era (`2026-07-28`) client never sends one, and a legacy client that
  # initialized before it was authenticated (the 401 that starts OAuth) never
  # sends it again, so ChatGPT and Claude connections were never counted.
  # It now fires on EVERY authenticated request, throttled per user and
  # client family (1/h), which is "the first request per connection" in
  # practice. An API key also reports `mcp_api_key_connected` once a day per
  # key, so the key-on-MCP fallback is visible.
  #
  # The family is resolved once per request and kept in the request process,
  # because the tool-analytics call sites are several frames below any conn.
  @client_family_key :engram_mcp_client_family

  # `client_agent` and `client_version` (2026-10-24): Codex reports as
  # `chatgpt` or `other` by name, and only Codex >= 0.164 stops racing
  # refresh rotation, so the share on a fixed release is read from here.
  # Both are bounded (`McpClient.agent/2`, `McpClient.version/2`).
  defp emit_client_connected(conn, envelope) do
    info = request_client_info(envelope)
    ua = conn |> get_req_header("user-agent") |> List.first()
    family = client_family(info["name"], ua)
    Process.put(@client_family_key, family)

    case conn.assigns[:current_user] do
      nil ->
        :ok

      user ->
        Engram.Analytics.track_activity(user, :mcp)
        agent = McpClient.agent(ua, family)

        # Lazy: built only when the throttle lets the event through.
        props = fn ->
          maybe_put_prop(
            %{client: family, client_agent: agent},
            :client_version,
            McpClient.version(info["version"], ua)
          )
        end

        Engram.Analytics.track_throttled(
          user,
          "mcp_client_connected",
          "#{family}:#{agent}",
          :timer.hours(1),
          props
        )

        emit_api_key_connected(user, conn.assigns[:current_api_key], family)
    end
  end

  defp maybe_put_prop(props, _key, nil), do: props
  defp maybe_put_prop(props, key, value), do: Map.put(props, key, value)

  defp emit_api_key_connected(_user, nil, _family), do: :ok

  defp emit_api_key_connected(user, %{id: key_id}, family) do
    Engram.Analytics.track_throttled(
      user,
      "mcp_api_key_connected",
      to_string(key_id),
      :timer.hours(24),
      %{client: family}
    )
  end

  defp emit_api_key_connected(_user, _key, _family), do: :ok

  # The client's own `clientInfo` (legacy `initialize`, or the modern
  # per-request `_meta`), or `%{}`. Its fields are client text: callers
  # bucket them (`McpClient`), never pass them on raw.
  defp request_client_info(envelope) do
    inner = if is_non_struct_map(envelope), do: envelope["params"], else: nil

    case inner do
      %{"clientInfo" => info} when is_non_struct_map(info) -> info
      %{"_meta" => %{@meta_client_info => info}} when is_non_struct_map(info) -> info
      _ -> %{}
    end
  end

  # The client's own name wins, then its user agent. Bucketed either way.
  defp client_family(name, ua) do
    case McpClient.family(name) do
      "other" -> McpClient.family(ua)
      family -> family
    end
  end

  defp current_client_family, do: Process.get(@client_family_key, "other")

  # Product analytics, not ops telemetry: who is using MCP and which tools. Every
  # label is bounded (`tool_atom` is `:unknown` off the allowlist; `status` is a
  # fixed atom; `code` is one of `ToolError.codes/0` or "none"), so no client-supplied text reaches PostHog. The tool event is
  # throttled per user, tool and client (1/min) so an agent loop cannot flood
  # PostHog; `calls` and `errors` carry every call folded into the window, so
  # call volume per tool per client stays exact.
  defp emit_tool_analytics(user, tool_atom, status, code) do
    Engram.Analytics.track_activity(user, :mcp)
    tool = Atom.to_string(tool_atom)
    client = current_client_family()

    Engram.Analytics.track_folded(
      user,
      "mcp_tool_called",
      "#{tool}:#{client}",
      60_000,
      %{tool: tool, status: Atom.to_string(status), client: client, error_code: code},
      %{calls: 1, errors: if(status == :ok, do: 0, else: 1)}
    )
  end

  # Every tool call runs in ONE tenant transaction (its with_tenant blocks
  # nest for free; side effects wait for commit via Repo.after_commit/1). The
  # response goes out after this returns, so after commit. These tools stay
  # outside one: a transaction must not hold a connection and row locks across
  # external I/O (Voyage/Qdrant for search_notes and suggest_folder),
  # delete_folder commits its cascade chunk by chunk (#2159) and an outer
  # transaction would turn that back into one long one, and a rename claims
  # its path in the vault index room (`Notes.Identity`), a separate process
  # whose claim must commit before the row transaction. restore_deleted does
  # both: it claims restored paths in the index first, then commits its rows
  # chunk by chunk and broadcasts each chunk after it commits (#609).
  # move_item and delete_item run those same renames and deletes, item by item.
  # import_chat_files waits for the job it enqueues: inside a transaction the
  # job stays invisible until the wait ends, with the vault's gate held.
  # get_attachment_download_target waits the same way for its copy job.
  # mention_notes can wait for a vault's name index to be built.
  @no_request_txn ~w(search_notes search suggest_folder delete_folder rename_note rename_folder
                     move_item delete_item restore_deleted import_chat_files mention_notes
                     get_attachment_download_target)

  defp busy_result(tool, reason) do
    log_shed(tool, reason)

    err =
      ToolError.busy(
        "The vault is busy with other writes, so this did not finish. Part of it may " <>
          "already be applied; check the result"
      )

    {error_result(err), :error, byte_size_safe(ToolError.message(err))}
  end

  defp log_shed(tool, reason) do
    Logger.warning(
      "mcp tool call shed",
      Metadata.with_category(:warning, :http, tool: tool.name, reason: reason)
    )
  end

  # Called by ChatGPT's own screens (the @ picker, the account list), not for
  # the user's question: no model reads the reply.
  @screen_tools ~w(mention_notes get_account)

  @doc false
  def run_tool_handler(tool, user, vault, args) do
    case tool
         |> call_handler(user, vault, args)
         |> ShownProperties.add(tool.name, user, vault, args)
         |> VaultIndex.add(tool.name, user, vault, args) do
      {:ok, text} ->
        text = deprecation_note(tool, text)

        result =
          text |> text_result() |> add_images(tool, user, vault, args) |> legal_note(tool, user)

        {{:ok, result}, :ok, byte_size_safe(text)}

      # A converted tool (#1660) answers with both renderings. `content` stays
      # mandatory — `structuredContent` is additive, and a client that ignores
      # it must still get a usable answer.
      {:ok, text, structured} when is_map(structured) ->
        text = deprecation_note(tool, text)

        result =
          text
          |> text_result()
          |> add_images(tool, user, vault, args)
          |> legal_note(tool, user)
          |> Map.put("structuredContent", structured)

        # `text` only, deliberately. A previous pass added a second Jason.encode
        # here so the size metric would count structuredContent too. That was
        # wrong three ways: prod relabels
        # `engram_prom_ex_mcp_tool_result_bytes_bucket` to drop (engram-infra
        # ecs.tf, "ZERO dashboard/alert consumers"), the extra encode costs
        # ~7.6ms on a 225KB payload for a metric nobody reads, and its error
        # fallback swallowed the one signal that catches a non-JSON-safe
        # payload. The metric also documents itself as LLM context cost, which
        # is `content` — structuredContent is for programmatic use.
        {{:ok, result}, :ok, byte_size_safe(text)}

      # Plus a result `_meta` for an MCP Apps view (the upload widget's link
      # token, spec 2026-12-18 section 6.3): for the view, not the model.
      {:ok, text, structured, meta} when is_map(structured) and is_map(meta) ->
        text = deprecation_note(tool, text)

        result =
          text
          |> text_result()
          |> legal_note(tool, user)
          |> Map.put("structuredContent", structured)
          |> Map.put("_meta", meta)

        {{:ok, result}, :ok, byte_size_safe(text)}

      {:error, err} ->
        {error_result(err), :error, byte_size_safe(ToolError.message(err))}
    end
  catch
    # Load, not a crash, and logged at warning (a shed is otherwise invisible
    # on MCP; the DB sheds are also counted). A write shed by the vault's
    # SeqGate, or a lock wait past the request's DB bound: a retryable
    # `rate_limited` tool error. The message does not say "nothing changed": a
    # gated tool can commit part of its work first (a rename's index claim,
    # which then completes on its own). `_meta` carries the wait for programs.
    :error, %SeqGate.BusyError{} ->
      busy_result(tool, :busy)

    :error, %Engram.Repo.ShedError{code: :lock_not_available} ->
      busy_result(tool, :lock_not_available)

    # A key rotation that began after `RotationLockCheck` let the call through:
    # the write stopped (`Engram.Notes.DriftedBody`) and works once it is done.
    :error, %Engram.Crypto.RotationInProgressError{} ->
      busy_result(tool, :rotation_in_progress)

    # The key was lost while the tool ran. A tool in one transaction rolled
    # back; one that commits in steps may have saved some of them.
    :error, %Engram.Crypto.DekUnavailableError{reason: reason} ->
      log_shed(tool, Crypto.format_dek_error(reason))

      message =
        if tool.name in @no_request_txn or tool.name == "update_frontmatter",
          do: Handlers.key_lost(reason),
          else: Handlers.key_unavailable(reason)

      {error_result(message), :error, byte_size(message)}

    # A statement past its bound is not load (it would time out again), so it
    # says so instead of inviting a retry.
    :error, %Engram.Repo.ShedError{code: code} ->
      log_shed(tool, code)
      err = "This request took too long on the server and was stopped; narrow it before retrying"
      {error_result(err), :error, byte_size(err)}

    kind, reason ->
      # T3.0.1 follow-up — never `inspect/1` an exit/throw reason into a
      # response body. The reason can be an arbitrary term originating
      # deep in the call stack (including %Note{} virtual decrypted fields
      # if the throw came out of a crypto path). Log structured details
      # server-side; surface a low-cardinality label to the client.

      Logger.error(
        "mcp tool dispatch trapped",
        Metadata.with_category(:error, :http,
          tool: tool.name,
          kind: kind,
          reason_label: Engram.Telemetry.error_kind(reason)
        )
      )

      message = safe_trapped_message(kind, reason, __STACKTRACE__)

      {error_result(message), :error, byte_size_safe(message)}
  end

  # After the call's transaction, never in it: this reads storage.
  defp add_images(result, tool, user, vault, args),
    do: add_blocks(result, Images.blocks(tool.name, user, vault, args))

  defp call_handler(%{name: name} = tool, user, vault, args) when name in @no_request_txn,
    do: tool.handler.(user, vault, args)

  # Many notes: each commits on its own, as in move_item.
  defp call_handler(
         %{name: "update_frontmatter"} = tool,
         user,
         vault,
         %{"paths" => [_ | _]} = args
       ),
       do: tool.handler.(user, vault, args)

  # External work goes first, outside the transaction: create_note's folder
  # placement (Voyage + Qdrant), and the user's DEK. Provisioning commits in
  # its own transaction (KMS wrap + users row lock) and a cache miss unwraps
  # through KMS, so neither may run while the request transaction holds a
  # connection, and a rolled-back request must not leave a cached DEK whose
  # wrap never committed. A provisioning failure is the tool's error (retrying
  # it inside the transaction would call KMS there). An unwrap failure keeps
  # the provisioned user and lets the tool's own crypto path report it.
  #
  # A tool that writes vault data takes the vault's SeqGate BEFORE the
  # transaction opens, so concurrent tool calls against one vault (agents
  # issue them in parallel) queue in the BEAM holding no pool connection,
  # instead of each checking one out and waiting on the vault row lock inside
  # it. Every lib write inside the call then runs ungated (in a transaction,
  # and already the vault's holder). The slow work (folder placement, the
  # section parse) runs in before_txn, outside both.
  defp call_handler(tool, user, vault, args) do
    case Crypto.ensure_dek_loaded(user) do
      {:ok, user} ->
        args = Handlers.before_txn(tool.name, user, vault, args)

        run = fn ->
          Engram.Repo.with_tenant!(user.id, fn -> tool.handler.(user, vault, args) end)
        end

        case vault do
          %{id: vault_id} when is_binary(vault_id) ->
            if Tools.writes_vault?(tool.name), do: SeqGate.with_vault(vault_id, run), else: run.()

          _ ->
            run.()
        end

      {:error, reason} ->
        {:error, Handlers.key_unavailable(reason)}
    end
  end

  # Retired tool names (Task 3.1's `deprecated_for`) still work exactly as
  # before — `structuredContent` is untouched — but the text `content` gets
  # one appended line so the model learns the replacement name. A tool with no
  # `deprecated_for` key falls through to the second clause unchanged.
  defp deprecation_note(%{deprecated_for: replacement, name: name}, text) do
    Logger.info("mcp deprecated tool called", tool: name, replacement: replacement)
    Text.append(text, "\n\n(#{name} is deprecated; use #{replacement}.)")
  end

  defp deprecation_note(_tool, text), do: text

  # MCP-only users never see the web banner, so a pending legal change rides
  # on a tool result for the model to relay (#321). Once a day per user (the
  # `:mcp_legal_note` cache TTL), not every call. Its own block, as for
  # `with_near_cap_notice/2`: a tool's text can be JSON.
  defp legal_note(result, %{name: name}, _user) when name in @screen_tools, do: result

  defp legal_note(result, _tool, user) do
    with :miss <- Engram.Cache.get(:mcp_legal_note, user.id),
         [_ | _] = notices <- Engram.Onboarding.legal_notices(user) do
      :ok = Engram.Cache.put(:mcp_legal_note, user.id, true)
      add_text_block(result, Enum.map_join(notices, "\n", &legal_sentence/1))
    else
      _ -> result
    end
  end

  defp add_text_block(result, text),
    do: add_blocks(result, [%{"type" => "text", "text" => text}])

  defp add_blocks(%{"content" => content} = result, blocks),
    do: %{result | "content" => content ++ blocks}

  defp legal_sentence(notice) do
    date = Calendar.strftime(notice.effective_date, "%B %-d, %Y")

    base =
      "(Please tell the user: Engram's #{Engram.Legal.name(notice.document)} has an update, effective #{date}. " <>
        "#{notice.changelog} Read it at #{notice.url}."

    if notice.material,
      do: base <> " They must accept it at #{notice.accept_url} to keep using Engram.)",
      else: base <> ")"
  end

  # Builds a client-safe message for a trapped tool-handler failure.
  #
  # For `:error`, the raw `reason` may be a bare term (e.g. the atom
  # `:function_clause`) rather than an exception struct, so we cannot call
  # `Exception.message/1` on it directly — that itself raises and would escape
  # the trap into a 500. `Exception.normalize/3` coerces any reason into an
  # exception struct. We surface only its struct name (low-cardinality, no user
  # data) and never its message, which can embed the offending term — including
  # decrypted %Note{} fields. Full detail is logged server-side above.
  @doc false
  def safe_trapped_message(:error, reason, stacktrace) do
    exception = Exception.normalize(:error, reason, stacktrace)
    # Module name only (e.g. "KeyError") — never inspect/Exception.message the
    # struct, whose contents can embed decrypted %Note{} fields (T3.0.6).
    type = exception.__struct__ |> Module.split() |> List.last()
    "Tool execution failed (#{type})"
  end

  def safe_trapped_message(:exit, _reason, _stacktrace), do: "Process exited"
  def safe_trapped_message(:throw, _reason, _stacktrace), do: "Unexpected throw"

  defp byte_size_safe(s) when is_binary(s), do: byte_size(s)
  defp byte_size_safe(%Text{bytes: bytes}), do: bytes
  defp byte_size_safe(_), do: 0

  # -- interactions_per_day --

  # `list_vaults` is every client's session opener and the recovery call when
  # no vault resolves; it is neither checked nor charged, so a capped user can
  # still discover their vaults and a session start costs nothing.
  @unmetered_tools ["list_vaults" | @screen_tools]

  defp check_interactions(%{name: name}, _user) when name in @unmetered_tools, do: :ok

  defp check_interactions(_tool, user),
    do: DailyBudget.check(user, :interactions_per_day, surface: "mcp")

  # Charged after the tool ran, and only when it succeeded: a tool error
  # (`isError`, e.g. a not-found path the model retries) spends nothing. A
  # raise propagates uncharged.
  defp run_metered(%{name: name} = tool, user, args, conn) when name in @unmetered_tools,
    do: dispatch_tool(tool, user, args, conn)

  # A read of no paths reads nothing, so it spends nothing.
  defp run_metered(%{name: name} = tool, user, %{"paths" => []} = args, conn)
       when name in ~w(get_notes read_notes),
       do: dispatch_tool(tool, user, args, conn)

  defp run_metered(tool, user, args, conn) do
    result = dispatch_tool(tool, user, args, conn)

    if tool_succeeded?(result) do
      DailyBudget.charge(user, :interactions_per_day, surface: "mcp")
      with_near_cap_notice(result, DailyBudget.near_cap_notice(user))
    else
      result
    end
  end

  # Near the daily cap (`DailyBudget.near_cap_notice/1`), one extra text
  # block. A separate `content` block, not appended to the text, so
  # `structuredContent` and the text that mirrors it stay exactly as the
  # tool's outputSchema describes.
  defp with_near_cap_notice(result, nil), do: result

  defp with_near_cap_notice({:ok, %{"content" => _} = body}, notice),
    do: {:ok, add_text_block(body, notice)}

  defp with_near_cap_notice(result, _notice), do: result

  defp tool_succeeded?({:ok, %{"isError" => true}}), do: false
  defp tool_succeeded?({:ok, _result}), do: true

  # -- Tool dispatch (vault context) --

  # Feedback names the client the way the web form does: from the request's
  # user agent, stamped here so the model cannot set it.
  defp dispatch_tool(%{name: "send_feedback"} = tool, user, args, conn) do
    ua = conn |> get_req_header("user-agent") |> List.first()
    call_tool(tool, user, [], Map.put(args, "user_agent", ua))
  end

  # ChatGPT's `search` and `fetch` (`Engram.MCP.Citations`). The vault comes
  # from the id, and goes through the same scope check as a named one.
  defp dispatch_tool(%{name: name} = tool, user, args, conn) when name in ~w(search fetch) do
    cond do
      not Citations.enabled?() ->
        error_result("#{name} is not available on this server")

      name == "search" ->
        search_across_accessible(tool, user, args, conn)

      true ->
        case Citations.parse_id(args["id"]) do
          {:ok, ref} ->
            resolve_and_call(tool, user, %{"vault_id" => ref.vault_id, ref: ref}, conn)

          {:error, err} ->
            error_result(err)
        end
    end
  end

  # The @ picker (`Engram.MCP.Mentions`). Past the typing budget it suggests
  # nothing until the window turns, as `completion/complete` does.
  defp dispatch_tool(%{name: "mention_notes"} = tool, user, args, conn) do
    if Mentions.enabled?() do
      vaults =
        case path_completion_budget(user) do
          {:allow, _} -> accessible_vaults(user, conn)
          _ -> []
        end

      call_tool(tool, user, vaults, Map.put(args, :client, completion_client(conn)))
    else
      error_result("mention_notes is not available on this server")
    end
  end

  defp dispatch_tool(%{name: "get_account"} = tool, user, args, conn) do
    if Profile.enabled?(),
      do: call_tool(tool, user, accessible_vaults(user, conn), args),
      else: error_result("get_account is not available on this server")
  end

  # `list_vaults` and `set_vault` don't operate on a single vault's contents, so
  # they aren't blocked by the controller's own vault resolution — `list_vaults`
  # is the discovery call a client uses to pick a vault in a multi-vault account,
  # and to recover when there is no usable default (deleted default #951, or a
  # restricted key that excludes it). That recovery works because MCP is off the
  # VaultPlug pipeline (see router.ex) — no default-vault 404/403 gates it.
  # `list_vaults` is handed the credential-scoped vault set so it can't advertise
  # vaults this token/key cannot use (#729).
  #
  # set_vault only validates + echoes, but it MUST respect the credential's
  # scope — it sees the same accessible set as list_vaults, so a bound token
  # can't confirm the name/existence of a vault it was scoped away from (#729).
  defp dispatch_tool(%{name: name} = tool, user, args, conn) when name in @vault_exempt do
    call_tool(tool, user, accessible_vaults(user, conn), args)
  end

  # search_notes defaults to ALL the credential's vaults (product decision
  # 2026-07-10): a bare search spans everything the credential can reach; an
  # explicit vault_id narrows to one.
  defp dispatch_tool(%{name: "search_notes"} = tool, user, args, conn) do
    if is_binary(args["vault_id"]) do
      resolve_and_call(tool, user, args, conn)
    else
      search_across_accessible(tool, user, args, conn)
    end
  end

  # The link dies with the credential that minted it, so the handler is told
  # which one (an atom key: a client's JSON arguments cannot set it).
  defp dispatch_tool(%{name: name} = tool, user, args, conn)
       when name in ~w(upload_attachment create_upload_link import_chat_files) do
    resolve_and_call(tool, user, Map.put(args, :issuer, upload_link_issuer(conn)), conn)
  end

  defp dispatch_tool(tool, user, args, conn) do
    resolve_and_call(tool, user, args, conn)
  end

  defp upload_link_issuer(conn) do
    case conn.assigns do
      %{current_api_key: %{id: id}} -> {:api_key, id}
      %{grant_claims: {:ok, %{"gid" => gid}}} when is_binary(gid) -> {:grant, gid}
      _ -> nil
    end
  end

  defp resolve_and_call(tool, user, args, conn) do
    with {:ok, vault} <- resolve_mcp_vault(user, args, conn),
         :ok <- check_vault_writable(conn, tool, vault) do
      call_tool(tool, user, vault, args)
    else
      {:error, msg} -> error_result(msg)
    end
  end

  # A vault named by its name or slug is found with the user's key.
  defp vault_by_ref(user, ref) do
    Engram.Vaults.get_vault_by_ref(user, ref)
  rescue
    e in Engram.Crypto.DekUnavailableError -> {:error, Handlers.key_unavailable(e.reason)}
  end

  # Picks the vault context for a bare (no vault_id) search. A credential that
  # reaches exactly one vault searches it directly; anything wider goes through
  # one Qdrant query carrying an any-match filter over the accessible set, so
  # the result set can never include a vault the credential was scoped away
  # from (#729).
  defp search_across_accessible(tool, user, args, conn) do
    case resolve_bare_vault(user, conn) do
      {:ok, only} -> call_tool(tool, user, only, args)
      {:many, many} -> call_tool(tool, user, {:cross_vault, many}, args)
      {:error, msg} -> error_result(msg)
    end
  end

  # The credential's vault set for a call that named no vault: exactly one
  # reachable vault, more than one, or none. Fetches the vault list ONCE and
  # derives both the accessible set and the empty-set message from it (no second
  # list_vaults query on the error path), and never widens past the scoped list.
  # Callers differ only in what they do with `{:many, _}`: a bare search spans
  # them, everything else fails loud (#985).
  defp resolve_bare_vault(user, conn) do
    all = Engram.Vaults.list_vaults(user)

    case scope_vaults(all, conn) do
      [only] -> {:ok, only}
      [] -> {:error, {:vault_not_found, no_vault_message_for(all)}}
      many -> {:many, many}
    end
  end

  # Path completion decrypts every path in the vault, and OAuth clients skip
  # `RequireApiRpsBudget`, so only the 10/s pre-auth bucket bounded it. 30 per
  # 10s covers typing (clients debounce); past it the user sees no suggestions
  # until the window turns rather than an error. 10s, not 1s: the limiter's
  # test harness aligns bursts to 10s window edges.
  @path_completions_per_window 30
  defp path_completion_budget(user),
    do:
      EngramWeb.RateLimiter.hit(
        "mcp_complete:#{user.id}",
        10_000,
        @path_completions_per_window,
        :mcp_complete
      )

  # Latest-wins is per client, so two agents on one vault never cancel each
  # other's searches. The credential is the client; hashed, never stored.
  defp completion_client(conn),
    do: :erlang.phash2(get_req_header(conn, "authorization"))

  # The vault picked earlier in the same completion, else the credential's
  # only vault. Several vaults and no pick suggests nothing rather than guess.
  defp completion_vault(user, %{"arguments" => %{"vault" => slug}}, conn) when is_binary(slug),
    do: Resources.find_vault(accessible_vaults(user, conn), slug)

  defp completion_vault(user, _context, conn), do: resolve_bare_vault(user, conn)

  defp text_result(text),
    do: %{"content" => [%{"type" => "text", "text" => text}], "isError" => false}

  defp error_result(err), do: {:ok, ToolError.result(err)}

  # Why the call failed, as the client was told it: a `ToolError` code, or
  # "none". Read off the reply, so a metric and the reply cannot disagree.
  defp result_code({:ok, %{"isError" => true} = result}), do: ToolError.result_code(result)
  defp result_code(_ok), do: "none"

  # -- Vault resolution --

  # "Which vaults can THIS credential reach" — answered by Engram.Permissions,
  # which intersects the OAuth grant's vault set with the API key's restricted
  # set (either may be unrestricted). Every vault-scope decision (resolve,
  # set_vault, list_vaults) routes through here, and here through Permissions,
  # so the privacy boundary is enforced in exactly one place.
  defp accessible_vaults(user, conn), do: scope_vaults(Engram.Vaults.list_vaults(user), conn)

  # Narrows an already-loaded vault list to what the credential may reach, so a
  # caller that already has the list (e.g. bare search) doesn't re-query it.
  defp scope_vaults(vaults, conn),
    do: Engram.Permissions.filter(Engram.Permissions.vault_scope(conn), vaults)

  # Resolves which vault a tool call targets. MCP is stateless — there is no
  # active-vault session — so the vault comes from either an explicit `vault_id`
  # arg or (only when unambiguous) the credential's single reachable vault. It
  # NEVER silently falls back to the default vault (#985). Both branches decide
  # against the ACCESSIBLE set, so OAuth binding + API-key scope are enforced
  # once, here.
  defp resolve_mcp_vault(user, args, conn) do
    case args["vault_id"] do
      # Named vault → single lookup + scope check. No need to load every vault.
      requested when is_binary(requested) ->
        resolve_requested_vault(user, requested, conn)

      # Bare call → resolve the credential's sole reachable vault, or fail loud.
      _ ->
        case resolve_bare_vault(user, conn) do
          {:many, _vaults} ->
            {:error,
             {:vault_required,
              "This connection can reach more than one vault — specify which. Pass " <>
                "vault_id on this tool call, as either the vault's name or its UUID. " <>
                "Call list_vaults to see them."}}

          ok_or_error ->
            ok_or_error
        end
    end
  end

  # A caller-named vault: enforce the credential's scope with a single get_vault
  # (not a full list). vault_denied_message/2 re-derives the specific reason on
  # the error path only.
  defp resolve_requested_vault(user, requested, conn) do
    # by_ref, not get_vault/2: a model naming the vault it wants ("Engram")
    # should not have to spend a list_vaults call first just to learn the UUID.
    # The scope check below is unchanged and still runs on the resolved vault,
    # so a name cannot reach anything a UUID could not.
    with {:ok, vault} <- vault_by_ref(user, requested),
         :ok <- Engram.Permissions.decide(Engram.Permissions.vault_scope(conn), vault, :read) do
      {:ok, vault}
    else
      # Two vaults share this display name (#1665). Naming the candidates is
      # what makes the error actionable — but only for a credential that can
      # already see every vault. For a restricted one it would re-open the
      # enumeration oracle `vault_denied_message/2` exists to close, so that
      # path falls through to the same scope-shaped refusal as everything else.
      {:error, {:ambiguous_ref, ids}} ->
        if Engram.Permissions.vault_scope(conn) == :all do
          {:error,
           {:vault_ambiguous,
            "#{length(ids)} vaults are named #{requested}. Pass a UUID or a slug " <>
              "instead — slugs are unique. Candidates: #{Enum.join(ids, ", ")}."}}
        else
          {:error, {:vault_not_found, vault_denied_message(requested, conn)}}
        end

      {:error, message} when is_binary(message) ->
        {:error, message}

      _ ->
        {:error, {:vault_not_found, vault_denied_message(requested, conn)}}
    end
  end

  # Explains why a requested vault isn't reachable — a restricted credential
  # (an OAuth grant's levels, an API-key restriction, or both) or a genuinely
  # unknown vault — so the caller gets actionable guidance instead of a flat
  # "not found".
  defp vault_denied_message(requested, conn) do
    case Engram.Permissions.vault_scope(conn) do
      :all ->
        "Vault not found: #{requested}. vault_id takes a vault's name or its UUID; " <>
          "call list_vaults to see the ones this connection can use."

      # Keyed on the credential's SCOPE, never on whether `requested` exists.
      #
      # This branch used to probe with a lookup, which was tolerable while
      # vault_id took only a UUID — you had to guess a v4 to learn anything.
      # Once a NAME resolves, the same probe turns into a dictionary oracle: a
      # third party holding a vault-restricted API key could walk a wordlist
      # ("Work", "Journal", "Taxes") and read a clean yes/no per guess off the
      # differing message. Vault names are encrypted at rest precisely because
      # they are sensitive, and `set_vault` already refuses to distinguish the
      # two cases — these two paths must not disagree about that rule.
      #
      # A restricted credential therefore gets one answer for every ref, real
      # or invented. The count is of the vaults it reaches by its LEVELS
      # (#174 / #332), the same answer list_vaults gives, and does not depend
      # on `requested`. Never the legacy `vault_ids` claim: on a leveled grant
      # that lists only write vaults, or a sentinel no vault has.
      scope ->
        reachable =
          length(
            Engram.Permissions.filter(scope, Engram.Vaults.list_vaults(conn.assigns.current_user))
          )

        "This connection is restricted to a subset of your vaults (it can reach " <>
          "#{reachable}) and cannot access vault #{requested}. Call list_vaults to see the " <>
          "ones it can use, or reconnect with access to this vault."
    end
  end

  # Empty accessible set: distinguish "user has no vaults at all" (sync to make
  # one) from "the credential can reach none of the user's vaults" (a scope /
  # deleted-vault problem that syncing won't fix).
  defp no_vault_message_for([]), do: EngramWeb.FrontendUrl.no_vault_message()

  defp no_vault_message_for(_vaults),
    do:
      "This connection can't reach any of your vaults — its credential is scoped to a " <>
        "vault that no longer exists or that it isn't permitted to use."

  # -- Response helpers --

  defp send_jsonrpc(conn, id, {:ok, result}), do: send_result(conn, id, result)

  defp send_jsonrpc(conn, id, {:error, code, message}) do
    send_jsonrpc_error(conn, id, code, message)
  end

  # A tool result can be made from MBs of note text (a get_notes page is 80 KB, but of a note that can be 10 MB).
  # Its large strings are encoded in Rust (`Engram.JsonStrings`); the bytes
  # are the ones `json/2` alone would send. A large reply's binaries are
  # released once it is sent (`EngramWeb.LargeJson`).
  defp send_result(conn, id, result),
    do: LargeJson.send(conn, %{"jsonrpc" => "2.0", "id" => id, "result" => result})

  defp send_jsonrpc_error(conn, id, code, message) do
    json(conn, %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => code, "message" => message}
    })
  end
end
