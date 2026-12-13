defmodule EngramWeb.UserSocket do
  use Phoenix.Socket

  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.PluginVersion

  require Logger

  channel "sync:*", EngramWeb.SyncChannel
  channel "crdt:*", EngramWeb.CrdtChannel
  channel "user:*", EngramWeb.UserChannel

  @impl true
  def connect(params, socket, connect_info) do
    case socket_token(params, connect_info) do
      nil -> :error
      token -> connect_with(token, Map.delete(params, "token"), socket, connect_info)
    end
  end

  # The header token (`authToken`, sent as `sec-websocket-protocol`) wins: it
  # never appears in a URL. The `token` query param stays for clients that
  # predate it; it is filtered from Phoenix's connect log (`filter_parameters`)
  # and `request_query` is redacted (`Engram.Logger.RedactFilter`).
  defp socket_token(_params, %{auth_token: token}) when is_binary(token) and token != "",
    do: token

  defp socket_token(%{"token" => token}, _connect_info) when is_binary(token), do: token
  defp socket_token(_params, _connect_info), do: nil

  defp connect_with(token, params, socket, connect_info) do
    # The user agent is what names a plugin too old to send `plugin_version`
    # (see `PluginVersion.supported?/2`); `ChannelGate` reads the boolean, the
    # raw header is not kept.
    params =
      Map.put(
        params,
        "obsidian_client",
        PluginVersion.obsidian_client?(connect_info[:user_agent])
      )

    resolve_and_accept(token, params, socket)
  end

  # `:rest`: an MCP OAuth token has no business on the sync socket.
  #
  # A deleted account is refused here, the one gate every channel passes. HTTP
  # has `AccountLifecycle` (410 everywhere but `DELETE /api/me`); the socket
  # had nothing, and a user's own delete keeps its tokens until the cascade
  # commits, so its plugin reconnected and queued writes behind the cascade's
  # row locks, each holding a pool connection, for the whole delete.
  defp resolve_and_accept(token, params, socket) do
    case Engram.Auth.TokenResolver.resolve(token, :rest) do
      {:ok, %{deleted_at: %DateTime{}}} ->
        reject(:account_deleted, token)

      {:ok, %{deleted_at: %DateTime{}}, _} ->
        reject(:account_deleted, token)

      {:ok, user} ->
        # See `read_claims/1` for why this branch reads grant claims too
        # (self-host only: a Clerk JWT never carries a grant).
        case provider_claims(token) do
          {:ok, claims} -> {:ok, accept(socket, user, nil, claims, params)}
          :error -> {:ok, accept(socket, user, nil, nil, params)}
          :revoked -> reject(:grant_revoked, token)
        end

      {:ok, user, :internal_jwt} ->
        # Device-flow / OAuth / MCP access tokens. Mirror the Auth plug's
        # branch — current_api_key stays nil so downstream code that
        # branches on its presence (e.g. SyncChannel api-key vault
        # restriction) doesn't misclassify this as a PAT auth and try to
        # treat the atom `:internal_jwt` as a struct. One of OUR tokens whose
        # claims cannot be read is refused: an unreadable grant is never
        # "no restriction".
        case read_claims(token) do
          {:ok, claims} -> {:ok, accept(socket, user, nil, claims, params)}
          :revoked -> reject(:grant_revoked, token)
          :error -> :error
        end

      {:ok, user, api_key} ->
        # A raw API key is not a JWT: it carries no grant claims.
        {:ok, accept(socket, user, api_key, nil, params)}

      {:error, reason} ->
        # Previously silent — during a Clerk break every SPA reconnect storms
        # this path with no log and no metric. Mirror the HTTP plug.
        reject(reason, token)
    end
  end

  # One log line and one `[:engram, :auth, :rejected]` event per refused
  # connect, as `Plugs.Auth` does for HTTP, a revoked grant included.
  defp reject(reason, token) do
    label = Engram.Auth.emit_rejected(reason, :socket)

    Logger.warning(
      "auth rejected",
      Metadata.with_category(
        :warning,
        :auth,
        [reason: label] ++ Engram.Auth.TokenDebug.metadata(token)
      )
    )

    :error
  end

  defp provider_claims(token) do
    if Engram.Auth.provider_tokens_carry_grants?(), do: read_claims(token), else: :error
  end

  # Stamps connection-correlation ids into assigns and logs the connect. The
  # ids are client-supplied (URL query params); conn_id is unique per physical
  # socket, device_id is stable per install. Both are echoed on every channel
  # lifecycle log so a plugin log line and a backend log line for the same
  # socket share a key.
  defp accept(socket, user, api_key, claims, params) do
    conn_id = params["conn_id"]
    device_id = params["device_id"]
    vault_id = params["vault_id"]
    # BOUNDED, because this is an attacker-controlled query param that lands in
    # Logger metadata, and prod serializes all metadata. Unbounded, any holder
    # of a valid token could push ~10KB (Bandit's request-line cap) per connect
    # into a long-retention aggregator. Two in-repo precedents bound the same
    # kind of value: `request_logger.ex` truncates `user_agent` to 200 for this
    # exact reason, and `logs.ex` clamps the stored `plugin_version` column on
    # the client-log ingest path. 32 is `PluginVersion`'s own bound and holds
    # every version this repo can emit with room to spare. See
    # `bounded_version/1` for why it DROPS rather than truncates. This bounded
    # value is what the gate reads (assigns); the LOG gets the stricter
    # `PluginVersion.loggable/1`, the one filter for logged and traced versions.
    plugin_version = bounded_version(params["plugin_version"])

    # This line is the per-SOCKET version record: the evidence you read before
    # raising `Engram.PluginVersion.minimum/0`, at ~1 line per client per
    # reconnect. The version also rides re-emitted client log lines
    # (`Engram.Logs`) and request spans (`TraceUserAttrs`), all through
    # `loggable/1`. Do not add it to `RequestLogger`; see the ingest-cost note
    # there.
    #
    # Read it in CLOUDWATCH (`/ecs/engram-saas-prod`), not Loki. This is an
    # `:info` + `:websocket` line, and while `Logger.Category` lists
    # `:websocket` in `@info_to_loki`, the Fluent Bit category regex does not
    # — so info websocket lines reach CloudWatch and NOT Loki. That mismatch is
    # deliberate and pre-existing (see the NOTE in `category.ex`); do not
    # widen the routing rule to make this queryable in Grafana without first
    # deciding the volume.
    Logger.info(
      "ws connect",
      Metadata.with_category(:info, :websocket,
        conn_id: conn_id,
        device_id: device_id,
        vault_id: vault_id,
        plugin_version: PluginVersion.loggable(plugin_version),
        user_id: HMAC.hash_user_id(to_string(user.id))
      )
    )

    assign(socket, %{
      current_user: user,
      current_api_key: api_key,
      oauth_scope_vault_ids: claims && Engram.Permissions.scope_ids_from_claims(claims),
      oauth_access: claims && Engram.Permissions.from_claims(claims),
      # Kept so a `crdt:` join can re-resolve the grant (`gid`): a grant
      # revoked or narrowed after connect must not keep joining.
      oauth_claims: claims,
      conn_id: conn_id,
      device_id: device_id,
      vault_id_param: vault_id,
      plugin_version: plugin_version,
      # compat(plugin): name_taken - remove when plugin floor includes Engram-obsidian#727 (#2722)
      # The client handles a taken name as final (`CrdtChannel` then replies
      # `id_conflict` instead of `create_failed`).
      name_taken_terminal: "name_taken" in caps(params["caps"]),
      obsidian_client: params["obsidian_client"] == true,
      # Product analytics only (forwarded on surface_active). An enum, so a
      # client can never put free text into an event.
      platform: if(params["platform"] in ~w(desktop mobile), do: params["platform"])
    })
  end

  # The grant claims OAuthScopeEnforce surfaces for HTTP, read ONCE per
  # connect. Plugs do not run for a socket connect, so without this the
  # channels have no OAuth scope to enforce and a vault-scoped token joins any
  # vault's topic.
  #
  # Re-read rather than threaded out of TokenResolver: `resolve/1` is shared
  # with the HTTP Auth plug, and widening its return shape for one caller is a
  # bigger blast radius than a local re-read. `grant_claims/1` checks the
  # signature but not `exp` (the resolver just validated it in full), so a
  # token in its final second cannot pass resolve/1 and then read here as
  # claim-less, i.e. unrestricted for the socket's lifetime.
  #
  # Also read on the resolver's plain `{:ok, user}` branch: under the `:local`
  # provider (self-host) an OAuth access token verifies as an ordinary
  # provider JWT and resolves there, so reading only on `:internal_jwt` would
  # leave self-host unenforced. A token with no grant claims (a session JWT)
  # yields nil, which `Permissions` reads as unrestricted.
  @doc false
  @spec read_claims(String.t()) :: {:ok, map()} | :error | :revoked
  def read_claims(token), do: Engram.Accounts.grant_claims(token)

  # Every socket write rides the crdt: channel, which refuses a read-level
  # vault at join (#174, #332), so a read-only credential may still connect:
  # sync: and user: accept no inbound writes and are how it hears about
  # changes.

  # DROP an over-long value; do not truncate it. Two bugs live in the obvious
  # `String.slice(v, 0, 32)`:
  #
  #   * `String.slice/3` counts GRAPHEMES, and a grapheme cluster is unbounded
  #     in bytes. `"e" <> String.duplicate(<combining acute>, 3000)` is ONE
  #     grapheme, so the "32-byte" clamp returned 6KB — the exact ingest cost
  #     this function exists to prevent.
  #   * Truncating CHANGES THE VERDICT. `PluginVersion.supported?/1` refuses to
  #     parse anything over 32 bytes and therefore allows it. Truncate first
  #     and a 40-byte `"1.0.0-" <> 34 a's` becomes a parseable `1.0.0`, which
  #     is below the floor — so the same client got 200 on REST (raw header)
  #     and `plugin_upgrade_required` on a channel join (clamped param). The
  #     gate must see what the CLIENT sent, on both transports.
  #
  # Dropping is verdict-identical to passing the raw value through — both end
  # at `supported?(_) -> true` — and bounds the log. Non-binaries
  # (`?plugin_version[]=x` decodes to a list) go the same way, which also keeps
  # the assign honest against its `String.t() | nil` spec.
  defp bounded_version(v) when is_binary(v) and byte_size(v) <= 32, do: v
  defp bounded_version(_), do: nil

  # Capabilities the client opts into, `caps=a,b`. Known names only, so no
  # free text reaches an assign; a non-string (`caps[]=x`) or over-long value
  # is ignored whole, for `bounded_version/1`'s reasons.
  @caps ~w(name_taken)
  defp caps(v) when is_binary(v) and byte_size(v) <= 64,
    do: v |> String.split(",") |> Enum.filter(&(&1 in @caps))

  defp caps(_), do: []

  @impl true
  def id(socket), do: "user_socket:#{socket.assigns.current_user.id}"
end
