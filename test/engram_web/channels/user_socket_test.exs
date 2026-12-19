defmodule EngramWeb.UserSocketTest do
  # async: false. The setup mutates the global Logger level to :info; every
  # other test that does this is async: false to avoid corrupting concurrent
  # async modules (e.g. sync_channel_test) that rely on the default :warning.
  use EngramWeb.ChannelCase, async: false
  import ExUnit.CaptureLog

  alias EngramWeb.UserSocket

  setup do
    previous_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    user = insert(:user)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "socket-test")
    %{user: user, token: api_key}
  end

  # A user's own delete keeps its tokens until the cascade commits; its plugin
  # must not reconnect and queue writes behind the cascade's locks.
  test "a deleted account is refused at connect, its API key still valid", ctx do
    %{user: user, token: token} = ctx

    Engram.Repo.update!(Ecto.Changeset.change(user, deleted_at: DateTime.utc_now()),
      skip_tenant_check: true
    )

    Engram.Accounts.evict_user(user.id)

    log = capture_log(fn -> assert :error = connect(UserSocket, %{"token" => token}) end)
    assert log =~ "account_deleted"
  end

  test "connect stores conn_id/device_id and logs ws connect", %{token: token} do
    log =
      capture_log(fn ->
        assert {:ok, socket} =
                 connect(UserSocket, %{
                   "token" => token,
                   "conn_id" => "conn-abc",
                   "device_id" => "dev-1",
                   "vault_id" => "vault-9"
                 })

        assert socket.assigns.conn_id == "conn-abc"
        assert socket.assigns.device_id == "dev-1"
      end)

    assert log =~ "ws connect"
    assert log =~ "conn-abc"

    # Phoenix's own "CONNECTED TO ... Parameters:" line renders the connect
    # params. RedactFilter cannot help here — it scrubs metadata, never the
    # message body — so the only control is :filter_parameters. This asserts
    # the credential itself, not the presence of "[FILTERED]", because a
    # future refactor could drop the line entirely and should still pass.
    refute log =~ token
  end

  # Phoenix matches filter_parameters by SUBSTRING on the key, so the entries
  # are prefixes/fragments, not names. "token" does NOT cover device_code —
  # which redeems into both an access and a refresh token, and so is a bearer
  # credential in its own right for its 300s life.
  test "filters credential-bearing param names, not just exact matches", %{token: token} do
    log =
      capture_log(fn ->
        assert {:ok, _socket} =
                 connect(UserSocket, %{
                   "token" => token,
                   "device_code" => "dev-code-secret",
                   "code_verifier" => "pkce-secret"
                 })
      end)

    refute log =~ "dev-code-secret"
    refute log =~ "pkce-secret"
  end

  # The ChatGPT file import's signed source URL (spec 2026-12-18 section 8.4).
  test "filters download_url from logged params" do
    filtered =
      Phoenix.Logger.filter_values(%{
        "files" => [%{"download_url" => "https://files.oaiusercontent.com/f?sig=URLSECRET"}]
      })

    refute inspect(filtered) =~ "URLSECRET"
  end

  test "connect still works with no conn params (backward compatible)", %{token: token} do
    assert {:ok, socket} = connect(UserSocket, %{"token" => token})
    assert socket.assigns.conn_id == nil
  end

  # ------------------------------------------------------------------
  # plugin_version — the socket half of the compatibility floor.
  #
  # `connect/3` is the ONLY place the reported version enters the system on
  # the socket side. `ChannelGate` reads `socket.assigns[:plugin_version]`,
  # and every channel test builds its socket with `Phoenix.ChannelTest.socket/3`,
  # assigning that key by hand — so deleting the assign from `accept/5` left
  # the whole socket floor permanently fail-open with every test still green.
  # ------------------------------------------------------------------

  defp version_token(user) do
    {:ok, user} =
      user
      |> Ecto.Changeset.change(external_id: Ecto.UUID.generate())
      |> Engram.Repo.update(skip_tenant_check: true)

    {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)
    token
  end

  test "the plugin_version param lands in assigns", %{user: user} do
    assert {:ok, socket} =
             connect(EngramWeb.UserSocket, %{
               "token" => version_token(user),
               "plugin_version" => "1.29.0"
             })

    assert socket.assigns.plugin_version == "1.29.0"
  end

  # The user agent is the only signal for a plugin too old to send
  # `plugin_version`; without it reaching assigns the socket floor is open.
  test "an Obsidian user agent sets obsidian_client; anything else does not", %{user: user} do
    token = version_token(user)

    assert {:ok, s} =
             connect(EngramWeb.UserSocket, %{"token" => token}, %{
               user_agent: "obsidian/1.15.1 Electron"
             })

    assert s.assigns.obsidian_client == true

    for info <- [%{}, %{user_agent: nil}, %{user_agent: "Mozilla/5.0 Chrome/130"}] do
      assert {:ok, s} = connect(EngramWeb.UserSocket, %{"token" => token}, connect_info: info)
      assert s.assigns.obsidian_client == false
    end

    # A client cannot claim it either way through its own params.
    assert {:ok, s} =
             connect(EngramWeb.UserSocket, %{"token" => token, "obsidian_client" => true},
               connect_info: %{}
             )

    assert s.assigns.obsidian_client == false
  end

  # The unit tests above hand `connect_info` to `connect/3`; nothing else
  # proves the Endpoint actually asks Phoenix to collect it, so a typo in
  # endpoint.ex would leave every real socket with a nil user agent and the
  # socket floor open. Read the live endpoint config.
  test "the real endpoint collects the user agent for /socket" do
    {"/socket", EngramWeb.UserSocket, opts} =
      Enum.find(
        EngramWeb.Endpoint.__sockets__(),
        &match?({"/socket", EngramWeb.UserSocket, _}, &1)
      )

    assert :user_agent in Keyword.fetch!(opts[:websocket], :connect_info)
  end

  test "a known platform param lands in assigns; anything else is nil", %{user: user} do
    for {sent, want} <- [
          {"mobile", "mobile"},
          {"desktop", "desktop"},
          {"toaster", nil},
          {nil, nil}
        ] do
      params = %{"token" => version_token(user), "platform" => sent}
      assert {:ok, socket} = connect(EngramWeb.UserSocket, params)
      assert socket.assigns.platform == want
    end
  end

  # `caps=a,b`: what the client opts into. Only known names count; a list
  # value or an over-long one is ignored whole, like `plugin_version`.
  test "caps: name_taken sets name_taken_terminal, anything else does not", %{user: user} do
    for {sent, want} <- [
          {"name_taken", true},
          {"later_cap,name_taken", true},
          {"later_cap", false},
          {"NAME_TAKEN", false},
          {String.duplicate("name_taken,", 20), false},
          {["name_taken"], false},
          {nil, false}
        ] do
      params = %{"token" => version_token(user), "caps" => sent}
      assert {:ok, socket} = connect(EngramWeb.UserSocket, params)
      assert socket.assigns.name_taken_terminal == want, inspect(sent)
    end
  end

  test "a socket that sends no plugin_version assigns nil, not a crash", %{user: user} do
    assert {:ok, socket} = connect(EngramWeb.UserSocket, %{"token" => version_token(user)})

    assert socket.assigns.plugin_version == nil
  end

  # Attacker-controlled query param that lands in Logger metadata, and prod
  # serializes all metadata. Unbounded, any token holder could push ~10KB per
  # connect into a long-retention aggregator — the same failure `user_agent`
  # is truncated for in `request_logger.ex`.
  test "an over-long plugin_version is dropped before it reaches the log", %{user: user} do
    assert {:ok, socket} =
             connect(EngramWeb.UserSocket, %{
               "token" => version_token(user),
               "plugin_version" => String.duplicate("9", 10_000)
             })

    assert socket.assigns.plugin_version == nil
  end

  # NON-ASCII, deliberately. The first version of this guard used
  # `String.slice(v, 0, 32)`, which counts GRAPHEMES — and an ASCII-only test
  # cannot tell the two apart, so it passed while the bound did not exist.
  # These are the inputs that expose it.
  test "a multi-byte payload cannot smuggle bytes past the bound", %{user: user} do
    # ONE grapheme, 6001 bytes: "e" plus 3000 combining acute accents.
    combining = "e" <> String.duplicate("\u0301", 3000)
    assert String.length(combining) == 1
    assert byte_size(combining) > 32

    assert {:ok, socket} =
             connect(EngramWeb.UserSocket, %{
               "token" => version_token(user),
               "plugin_version" => combining
             })

    assert socket.assigns.plugin_version == nil

    # 32 graphemes, 128 bytes.
    assert {:ok, socket} =
             connect(EngramWeb.UserSocket, %{
               "token" => version_token(user),
               "plugin_version" => String.duplicate("😀", 32)
             })

    assert socket.assigns.plugin_version == nil
  end

  # Truncating instead of dropping would make the SOCKET stricter than HTTP for
  # the identical string: the plug feeds `supported?/1` the raw header (over 32
  # bytes -> unparsed -> allowed), so a truncated param that suddenly parses
  # below the floor would refuse sync while REST kept working.
  test "an over-long value is not truncated into a parseable one", %{user: user} do
    raw = "1.0.0-" <> String.duplicate("a", 34)
    assert byte_size(raw) > 32
    # What the HTTP plug would conclude from the same string.
    assert Engram.PluginVersion.supported?(raw)

    assert {:ok, socket} =
             connect(EngramWeb.UserSocket, %{
               "token" => version_token(user),
               "plugin_version" => raw
             })

    assert Engram.PluginVersion.supported?(socket.assigns.plugin_version)
  end

  test "a value exactly at the bound is kept", %{user: user} do
    at_bound = String.duplicate("9", 32)

    assert {:ok, socket} =
             connect(EngramWeb.UserSocket, %{
               "token" => version_token(user),
               "plugin_version" => at_bound
             })

    assert socket.assigns.plugin_version == at_bound
  end

  # The gate reads the bounded raw value; the log only gets a real version.
  test "a non-version plugin_version reaches assigns but not the ws connect log", %{user: user} do
    ref = make_ref()
    handler_id = :user_socket_version_log_handler
    :logger.add_handler(handler_id, __MODULE__, %{config: %{parent: self(), ref: ref}})
    on_exit(fn -> :logger.remove_handler(handler_id) end)

    for {sent, logged} <- [{"1.39.3", "1.39.3"}, {"x/y", nil}] do
      assert {:ok, socket} =
               connect(EngramWeb.UserSocket, %{
                 "token" => version_token(user),
                 "plugin_version" => sent
               })

      assert socket.assigns.plugin_version == sent
      assert_receive {^ref, meta}, 1000
      assert meta[:plugin_version] == logged
    end
  end

  # :logger handler callback: forwards the ws connect line's metadata.
  def log(%{msg: {:string, msg}, meta: meta}, %{config: %{parent: parent, ref: ref}}) do
    if IO.chardata_to_string(msg) == "ws connect", do: send(parent, {ref, meta})
    :ok
  end

  def log(_event, _config), do: :ok

  # `?plugin_version[]=1.0.0` decodes to a list. Dropping it keeps the assign
  # matching its `String.t() | nil` spec rather than making that a runtime lie.
  test "a non-string plugin_version becomes nil", %{user: user} do
    assert {:ok, socket} =
             connect(EngramWeb.UserSocket, %{
               "token" => version_token(user),
               "plugin_version" => ["1.0.0"]
             })

    assert socket.assigns.plugin_version == nil
  end

  # Every socket write rides crdt:, which refuses a read-level vault at join,
  # so a read-only OAuth grant (#174) may still open the socket and listen.
  test "an mcp:read OAuth token opens the sync socket", %{user: user} do
    user = EngramWeb.ConnCase.ensure_external_id(user)
    token = Engram.Accounts.generate_jwt(user, %{"scope" => "mcp:read"})

    assert {:ok, socket} = connect(UserSocket, %{"token" => token})

    refute Engram.Permissions.writable_anywhere?(
             Engram.Permissions.vault_scope(socket.assigns),
             []
           )
  end

  # The claims are read with the signature checked but NOT `exp`: the resolver
  # has just validated the token in full, so one that expires in between must
  # keep its restriction. Re-validating read it as claim-less, which on the
  # self-host branch meant unrestricted for the socket's life.
  test "a grant token that expires between resolve and the claims read keeps its scope",
       %{user: user} do
    vault_id = Ecto.UUID.generate()

    expired =
      Engram.Accounts.generate_jwt(user, %{
        "scope" => "mcp",
        "vault_ids" => [vault_id],
        "exp" => System.system_time(:second) - 1
      })

    assert {:error, _} = Engram.Accounts.verify_jwt(expired)
    assert {:ok, %{"vault_ids" => [^vault_id]}} = UserSocket.read_claims(expired)
  end

  test "a full mcp OAuth token still opens the sync socket", %{user: user} do
    user = EngramWeb.ConnCase.ensure_external_id(user)
    token = Engram.Accounts.generate_jwt(user, %{"scope" => "mcp"})

    assert {:ok, _socket} = connect(UserSocket, %{"token" => token})
  end

  # auth L3: the credential may travel in the `sec-websocket-protocol` header
  # (Phoenix 1.8 `authToken`) so it stays out of URLs; the query param stays
  # for clients that predate it.
  describe "token transport" do
    test "accepts the token from the auth_token header", %{user: user, token: token} do
      assert {:ok, socket} = connect(UserSocket, %{}, connect_info: %{auth_token: token})
      assert socket.assigns.current_user.id == user.id
    end

    test "still accepts the token from the query param", %{user: user, token: token} do
      assert {:ok, socket} = connect(UserSocket, %{"token" => token})
      assert socket.assigns.current_user.id == user.id
    end

    test "the header wins over a query param", %{user: user, token: token} do
      assert {:ok, socket} =
               connect(UserSocket, %{"token" => "engram_not_a_real_key"},
                 connect_info: %{auth_token: token}
               )

      assert socket.assigns.current_user.id == user.id
    end

    test "a bad header token is refused, never retried as the query param", %{token: token} do
      capture_log(fn ->
        assert :error =
                 connect(UserSocket, %{"token" => token},
                   connect_info: %{auth_token: "engram_not_a_real_key"}
                 )
      end)
    end

    test "no token anywhere is refused" do
      assert :error = connect(UserSocket, %{}, connect_info: %{auth_token: nil})
      assert :error = connect(UserSocket, %{})
    end

    test "no log line carries the token, accepted or refused", %{token: token} do
      bad = "engram_" <> String.duplicate("z", 40)

      log =
        capture_log([level: :debug], fn ->
          assert {:ok, _} = connect(UserSocket, %{"token" => token, "conn_id" => "c1"})
          assert :error = connect(UserSocket, %{"token" => bad})
          assert {:ok, _} = connect(UserSocket, %{}, connect_info: %{auth_token: token})
        end)

      assert log =~ "ws connect"
      refute log =~ token
      refute log =~ bad
    end
  end

  # The tests above call connect/3 directly, which skips the transport. These
  # go through the real endpoint, so they also pin the `/socket` options that
  # decide whether Phoenix reads the header at all (a websocket-level
  # `auth_token` is silently overwritten by the top-level one).
  describe "token transport through the endpoint" do
    test "a header-only token upgrades the socket", %{token: token} do
      header = "phoenix, base64url.bearer.phx." <> Base.encode64(token, padding: false)
      conn = ws_upgrade("/socket/websocket?vsn=2.0.0", header)

      assert conn.state == :upgraded, "expected an upgrade, got HTTP #{inspect(conn.status)}"
      assert [{:websocket, _}] = Plug.Test.sent_upgrades(conn)
      # Only `phoenix` is negotiated; the credential entry is never echoed.
      assert Plug.Conn.get_resp_header(conn, "sec-websocket-protocol") == ["phoenix"]
    end

    test "a query-param token still upgrades the socket", %{token: token} do
      conn = ws_upgrade("/socket/websocket?vsn=2.0.0&token=#{URI.encode_www_form(token)}", nil)

      assert conn.state == :upgraded, "expected an upgrade, got HTTP #{inspect(conn.status)}"
    end

    test "no token anywhere is refused at the upgrade" do
      conn = ws_upgrade("/socket/websocket?vsn=2.0.0", "phoenix")

      assert conn.status == 403
    end

    # Phoenix 1.8.17 decodes this value without raising and answers a bad one
    # with a 400; pinned so a dependency change can't make it a 500.
    test "a malformed header token is refused, not a server error" do
      for encoded <- ["!!!", "QQ=", "A", "é", ""] do
        log =
          capture_log(fn ->
            conn =
              ws_upgrade(
                "/socket/websocket?vsn=2.0.0",
                "phoenix, base64url.bearer.phx." <> encoded
              )

            assert conn.status in [400, 403], "expected a refusal for #{inspect(encoded)}"
          end)

        # An empty entry decodes to no token, so the socket refuses it like any
        # missing credential: Phoenix's info-level REFUSED CONNECTION line,
        # parameters only. What must never appear is an error line or the
        # header itself.
        refute log =~ "[error]", "unexpected error log for #{inspect(encoded)}: #{log}"
        refute log =~ "bearer.phx", "header logged for #{inspect(encoded)}: #{log}"

        if encoded != "" do
          assert log == "", "unexpected log for #{inspect(encoded)}: #{log}"
        end
      end
    end

    test "a malformed header token is refused even with a valid query token", %{token: token} do
      conn =
        ws_upgrade(
          "/socket/websocket?vsn=2.0.0&token=#{URI.encode_www_form(token)}",
          "phoenix, base64url.bearer.phx.!!!"
        )

      assert conn.status == 400
    end

    # Phoenix answers a header it can't negotiate `phoenix` from with a 403 and
    # a `Logger.error` that inspects the raw header: anyone can flood error
    # logs, and with two credential entries (which Phoenix leaves in place)
    # the log line carries the token.
    test "an unnegotiable header is refused without an error log", %{token: token} do
      encoded = Base.encode64(token, padding: false)

      for header <- [
            "",
            " , ",
            "x",
            "base64url.bearer.phx.#{encoded}, x",
            "base64url.bearer.phx.#{encoded}, base64url.bearer.phx.#{encoded}"
          ] do
        log =
          capture_log(fn ->
            conn = ws_upgrade("/socket/websocket?vsn=2.0.0", header)
            assert conn.status == 403, "expected a refusal for #{inspect(header)}"
          end)

        refute log =~ encoded, "token logged for #{inspect(header)}"
        assert log == "", "unexpected log for #{inspect(header)}: #{log}"
      end
    end

    test "a token entry alone still upgrades the socket", %{token: token} do
      header = "base64url.bearer.phx." <> Base.encode64(token, padding: false)
      conn = ws_upgrade("/socket/websocket?vsn=2.0.0", header)

      assert conn.state == :upgraded, "expected an upgrade, got HTTP #{inspect(conn.status)}"
    end

    test "two token entries beside phoenix fall back to the query token", %{token: token} do
      entry = "base64url.bearer.phx." <> Base.encode64(token, padding: false)

      conn =
        ws_upgrade(
          "/socket/websocket?vsn=2.0.0&token=#{URI.encode_www_form(token)}",
          "phoenix, #{entry}, #{entry}"
        )

      assert conn.state == :upgraded, "expected an upgrade, got HTTP #{inspect(conn.status)}"
    end

    defp ws_upgrade(path, protocols) do
      conn = Plug.Test.conn(:get, path)

      # Set directly: WebSockAdapter requires `host`, which put_req_header/3 refuses.
      headers =
        [
          {"host", conn.host},
          {"connection", "upgrade"},
          {"upgrade", "websocket"},
          {"sec-websocket-version", "13"},
          {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
        ] ++ if(protocols, do: [{"sec-websocket-protocol", protocols}], else: [])

      EngramWeb.Endpoint.call(
        %{conn | req_headers: headers ++ conn.req_headers},
        EngramWeb.Endpoint.init([])
      )
    end
  end
end
