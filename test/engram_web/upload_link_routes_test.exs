defmodule EngramWeb.UploadLinkRoutesTest do
  @moduledoc """
  The upload link over HTTP (spec 2026-12-18 sections 4.3, 4.4 and 11):
  the redeem route, and default deny for the session token over the whole
  route table. A future authenticated route that forgets the surface rule
  fails here.
  """
  use EngramWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.UploadLink
  alias Engram.Attachments.UploadLinks
  alias Engram.Repo
  alias Engram.ServiceConfig

  # The only routes that declare `token_surface: :upload_link`.
  @allowed [
    {:post, "/api/attachment-uploads/direct"},
    {:post, "/api/attachment-uploads/complete"},
    {:post, "/api/attachment-uploads/:id/part-urls"},
    {:post, "/api/logs"}
  ]

  setup do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:mcp_upload_links, true)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    user = Engram.Billing.with_subscription(user)
    vault = Engram.Fixtures.insert_vault!(user, "Up")
    other = Engram.Fixtures.insert_vault!(user, "Other")
    {:ok, %{token: link_token}} = UploadLinks.mint(user, vault, "Inbox")
    %{user: user, vault: vault, other: other, link_token: link_token}
  end

  defp redeem(conn, token), do: post(conn, "/api/upload-links/redeem", %{"token" => token})

  defp session!(conn, token) do
    %{"session_token" => session} = conn |> redeem(token) |> json_response(200)
    session
  end

  defp as(conn, session, vault) do
    conn
    |> put_req_header("authorization", "Bearer " <> session)
    |> put_req_header("x-vault-id", to_string(vault.id))
  end

  defp start_item(path) do
    key = SegmentedCipher.new_file_key()
    id = Ecto.UUID.generate()
    sealed = SegmentedCipher.seal_segment("hi", key, id, 0, 1)

    %{
      "client_upload_id" => id,
      "path" => path,
      "size_bytes" => 2,
      "file_key" => Base.encode64(key),
      "part_sha256" => [Base.encode64(:crypto.hash(:sha256, sealed))]
    }
  end

  describe "POST /api/upload-links/redeem" do
    test "200 once, then 410; unknown is the same 410 body", %{conn: conn, link_token: token} do
      first = redeem(conn, token)
      assert %{"session_token" => "eul_" <> _, "folder" => "Inbox"} = json_response(first, 200)
      assert get_resp_header(first, "cache-control") == ["no-store"]

      replay = conn |> recycle() |> redeem(token) |> json_response(410)
      unknown = build_conn() |> redeem("eup_nope") |> json_response(410)
      missing = build_conn() |> post("/api/upload-links/redeem", %{}) |> json_response(410)

      assert replay == %{"error" => "link_unavailable"}
      assert unknown == replay
      assert missing == replay
    end

    test "flag off: 410", %{conn: conn, link_token: token} do
      ServiceConfig.put_override(:mcp_upload_links, false)
      assert conn |> redeem(token) |> json_response(410) == %{"error" => "link_unavailable"}
    end
  end

  describe "the session token" do
    test "works on direct start in the link's vault and folder", ctx do
      session = session!(ctx.conn, ctx.link_token)

      body =
        build_conn()
        |> as(session, ctx.vault)
        |> post("/api/attachment-uploads/direct", %{"uploads" => [start_item("Inbox/a.txt")]})
        |> json_response(200)

      assert [%{"status" => 201}] = body["uploads"]
    end

    test "a path outside the folder is 403 outside_link_folder", ctx do
      session = session!(ctx.conn, ctx.link_token)

      body =
        build_conn()
        |> as(session, ctx.vault)
        |> post("/api/attachment-uploads/direct", %{"uploads" => [start_item("Elsewhere/a.txt")]})
        |> json_response(200)

      assert [%{"status" => 403, "error" => "outside_link_folder"}] = body["uploads"]
    end

    # VaultPlug answers a vault outside the credential's scope 404, like a
    # random id (no existence oracle), as for any scoped key or grant.
    test "another X-Vault-ID is refused 404", ctx do
      session = session!(ctx.conn, ctx.link_token)

      conn =
        build_conn()
        |> as(session, ctx.other)
        |> post("/api/attachment-uploads/direct", %{"uploads" => [start_item("Inbox/a.txt")]})

      assert conn.status == 404
    end

    # The upload widget's warn/error lines (#3120): write only, `GET /api/logs`
    # is in the 401 sweep below.
    test "writes client logs for the link's vault, under the line budget", ctx do
      previous = Application.fetch_env(:engram, :client_log_line_budget_override)
      Application.put_env(:engram, :client_log_line_budget_override, 1)

      on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:engram, :client_log_line_budget_override, v)
          :error -> Application.delete_env(:engram, :client_log_line_budget_override)
        end
      end)

      session = session!(ctx.conn, ctx.link_token)
      line = %{"level" => "error", "category" => "upload", "message" => "widget failed"}

      post_log = fn vault ->
        build_conn()
        |> as(session, vault)
        |> post("/api/logs", %{"logs" => [line]})
      end

      assert post_log.(ctx.other).status == 404
      assert %{"ok" => true, "count" => 1} = json_response(post_log.(ctx.vault), 200)
      assert %{"count" => 0, "throttled" => true} = json_response(post_log.(ctx.vault), 200)

      # Exactly one row: the owner's, in the link's vault.
      assert {:ok, [row]} = Engram.Logs.list_logs(ctx.user)
      assert row.user_id == ctx.user.id
      assert row.vault_id == ctx.vault.id
      assert row.message == "widget failed"
    end

    test "an expired session writes no client logs", ctx do
      session = session!(ctx.conn, ctx.link_token)

      {1, _} =
        Repo.update_all(
          from(l in UploadLink, where: l.user_id == ^ctx.user.id),
          [set: [session_expires_at: DateTime.add(DateTime.utc_now(:second), -1)]],
          skip_tenant_check: true
        )

      conn =
        build_conn()
        |> as(session, ctx.vault)
        |> post("/api/logs", %{"logs" => [%{"level" => "error", "message" => "late"}]})

      assert conn.status == 401
      assert {:ok, []} = Engram.Logs.list_logs(ctx.user)
    end

    test "is 401 on every other authenticated route in the router", ctx do
      session = session!(ctx.conn, ctx.link_token)
      routes = authed_routes()

      # The allowed routes are authenticated routes too: the filter
      # below is not vacuous.
      for allowed <- @allowed, do: assert(allowed in routes, "#{inspect(allowed)} not found")
      assert length(routes) > 50

      for {verb, template} <- routes, {verb, template} not in @allowed do
        conn =
          build_conn()
          |> as(session, ctx.vault)
          |> dispatch(@endpoint, verb, sample_path(template), %{})

        assert conn.status == 401,
               "#{verb} #{template} -> #{conn.status} #{String.slice(conn.resp_body || "", 0, 200)}"
      end
    end

    test "the link token itself authenticates nothing", ctx do
      conn =
        build_conn()
        |> as(ctx.link_token, ctx.vault)
        |> post("/api/attachment-uploads/direct", %{"uploads" => [start_item("Inbox/a.txt")]})

      assert conn.status == 401
    end

    test "neither token reaches a log line", ctx do
      log =
        capture_log([level: :debug], fn ->
          session = session!(ctx.conn, ctx.link_token)

          build_conn()
          |> as(session, ctx.vault)
          |> post("/api/attachment-uploads/direct", %{"uploads" => [start_item("Inbox/a.txt")]})

          build_conn() |> as(session, ctx.vault) |> get("/api/notes")
          send(self(), {:session, session})
        end)

      assert_received {:session, session}
      <<_::binary-size(26), link_random::binary>> = ctx.link_token
      <<_::binary-size(26), session_random::binary>> = session
      refute log =~ link_random
      refute log =~ session_random
    end
  end

  # Every route that authenticates a bearer (`Plugs.Auth`, directly or in
  # `:authed_api`).
  defp authed_routes do
    for r <- Phoenix.Router.routes(EngramWeb.Router),
        r.verb != :*,
        info =
          Phoenix.Router.route_info(
            EngramWeb.Router,
            r.verb |> to_string() |> String.upcase(),
            sample_path(r.path),
            ""
          ),
        is_map(info),
        pipes = Map.get(info, :pipe_through, []),
        :authed_api in pipes or EngramWeb.Plugs.Auth in pipes,
        uniq: true,
        do: {r.verb, r.path}
  end

  defp sample_path(template) do
    template
    |> String.replace(~r/\*\w+/, "Dir/a.md")
    |> String.replace(~r/:\w+/, Ecto.UUID.generate())
  end
end
