defmodule EngramWeb.VaultsControllerTest do
  # async: false — the vault-limit tests read the global `:limits_enforced`
  # flag, which LimitsTest / RequireApi*Test flip via Application.put_env. Under
  # async this module can run concurrently with a flip and observe `:unlimited`
  # → 201 where 402 is expected. Reading global state means leaving the async
  # pool too, not just the writers. See engram-app/engram#183, #236.
  use EngramWeb.ConnCase, async: false

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Auth.DeviceFlow
  alias Engram.Vaults
  alias Engram.Vaults.WelcomeNote

  setup %{conn: conn} do
    user = insert(:user)
    # Give the user unlimited vaults for most tests
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})
    {:ok, raw_key, _api_key} = Accounts.create_api_key(user, "test")
    lift_api_rps_cap!(user)
    conn = put_req_header(conn, "authorization", "Bearer #{raw_key}")
    {:ok, conn: conn, user: user}
  end

  describe "GET /api/vaults" do
    test "returns empty list for new user", %{conn: conn} do
      conn = get(conn, "/api/vaults")
      body = json_response(conn, 200)
      assert body["vaults"] == []
    end

    test "lists user's vaults", %{conn: conn, user: user} do
      {:ok, vault, _} = Vaults.register_vault(user, "My Vault", Ecto.UUID.generate())
      conn = get(conn, "/api/vaults")
      body = json_response(conn, 200)
      ids = Enum.map(body["vaults"], & &1["id"])
      assert vault.id in ids
    end

    test "does not include vaults of other users", %{conn: conn, user: user} do
      other_user = insert(:user)
      insert(:user_limit_override, user: other_user, key: "vaults_cap", value: %{"v" => 5})

      {:ok, other_vault, _} =
        Vaults.register_vault(other_user, "Other Vault", Ecto.UUID.generate())

      {:ok, _my_vault, _} = Vaults.register_vault(user, "My Vault", Ecto.UUID.generate())

      conn = get(conn, "/api/vaults")
      body = json_response(conn, 200)
      ids = Enum.map(body["vaults"], & &1["id"])
      refute other_vault.id in ids
    end

    test "returns 401 without auth", %{conn: conn} do
      conn =
        conn
        |> delete_req_header("authorization")
        |> get("/api/vaults")

      assert json_response(conn, 401)
    end

    test "returns suggested_vault_name when ?user_code= matches a pending device flow",
         %{conn: conn} do
      {:ok, auth} =
        DeviceFlow.start_device_flow("client_test", "My Obsidian Vault")

      conn = get(conn, "/api/vaults?user_code=#{auth.user_code}")
      body = json_response(conn, 200)
      assert body["suggested_vault_name"] == "My Obsidian Vault"
      assert body["user_code_valid"] == true
    end

    test "suggested_device_name is null for an unknown code", %{conn: conn} do
      body = conn |> get("/api/vaults?user_code=ZZZZ-ZZZZ") |> json_response(200)
      assert body["suggested_device_name"] == nil
    end

    test "returns suggested_device_name for a pending device flow", %{conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_test", nil, "todd-laptop")

      body = conn |> get("/api/vaults?user_code=#{auth.user_code}") |> json_response(200)
      assert body["suggested_device_name"] == "todd-laptop"
    end

    # /link's confirm step: a code started from another network is the shape
    # of a phishing link. The address itself is never returned.
    test "requested_from_this_network is true for a code started from this IP", %{conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_test", nil, nil, "127.0.0.1")

      body = conn |> get("/api/vaults?user_code=#{auth.user_code}") |> json_response(200)
      assert body["requested_from_this_network"] == true
      assert {:ok, _, _} = DateTime.from_iso8601(body["requested_at"])
      refute inspect(body) =~ "127.0.0.1"
    end

    test "requested_from_this_network is false for a code started elsewhere", %{conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_test", nil, nil, "203.0.113.9")

      body = conn |> get("/api/vaults?user_code=#{auth.user_code}") |> json_response(200)
      assert body["requested_from_this_network"] == false
      refute inspect(body) =~ "203.0.113.9"
    end

    test "requested_from_this_network is null when the start IP is unknown or the code is bad",
         %{conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_test")

      body = conn |> get("/api/vaults?user_code=#{auth.user_code}") |> json_response(200)
      assert body["requested_from_this_network"] == nil

      body = conn |> get("/api/vaults?user_code=ZZZZ-ZZZZ") |> json_response(200)
      assert body["requested_from_this_network"] == nil
      assert body["requested_at"] == nil
    end

    test "POST /api/auth/device records the requester's IP" do
      body =
        build_conn()
        |> post("/api/auth/device", %{"client_id" => "obsidian"})
        |> json_response(200)

      ip =
        Engram.Repo.one!(
          from(da in Engram.Auth.DeviceAuthorization,
            where: da.user_code == ^body["user_code"],
            select: da.requester_ip
          ),
          skip_tenant_check: true
        )

      assert ip == "127.0.0.1"
    end

    # A pending code with no hint is still a code the user can link with, so
    # it must report valid. /link keys its reject on `user_code_valid`, not on
    # a missing name — conflating the two is the bug this field exists to stop.
    test "suggested_vault_name is nil but the code is still valid when no hint was stored",
         %{conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_test")
      conn = get(conn, "/api/vaults?user_code=#{auth.user_code}")
      body = json_response(conn, 200)
      assert Map.has_key?(body, "suggested_vault_name")
      assert body["suggested_vault_name"] == nil
      assert body["user_code_valid"] == true
    end

    test "omits suggested_vault_name and user_code_valid when no user_code passed",
         %{conn: conn} do
      conn = get(conn, "/api/vaults")
      body = json_response(conn, 200)
      refute Map.has_key?(body, "suggested_vault_name")
      refute Map.has_key?(body, "user_code_valid")
    end

    test "reports user_code_valid false for unknown user_code", %{conn: conn} do
      conn = get(conn, "/api/vaults?user_code=ZZZZ-ZZZZ")
      body = json_response(conn, 200)
      assert body["suggested_vault_name"] == nil
      assert body["user_code_valid"] == false
    end

    test "reports user_code_valid false for an expired code", %{conn: conn} do
      {:ok, auth} = DeviceFlow.start_device_flow("client_test", "Stale Vault")
      past = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      Engram.Repo.update_all(
        from(da in Engram.Auth.DeviceAuthorization, where: da.id == ^auth.id),
        [set: [expires_at: past]],
        skip_tenant_check: true
      )

      conn = get(conn, "/api/vaults?user_code=#{auth.user_code}")
      body = json_response(conn, 200)
      assert body["user_code_valid"] == false
      assert body["suggested_vault_name"] == nil
    end

    test "another user probing a code already claimed by someone else gets nil",
         %{conn: conn} do
      # First user claims by reading /vaults?user_code=
      {:ok, auth} =
        DeviceFlow.start_device_flow("client_test", "Sensitive Vault")

      conn1 = get(conn, "/api/vaults?user_code=#{auth.user_code}")
      assert json_response(conn1, 200)["suggested_vault_name"] == "Sensitive Vault"

      # Second user (different account, valid auth) probes the same code —
      # the row's viewer_user_id is locked to user 1, so user 2 gets nil.
      other_user = insert(:user)
      insert(:user_limit_override, user: other_user, key: "vaults_cap", value: %{"v" => 5})

      {:ok, other_raw_key, _api_key} =
        Engram.Accounts.create_api_key(other_user, "probe")

      lift_api_rps_cap!(other_user)

      conn2 =
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.put_req_header("authorization", "Bearer #{other_raw_key}")
        |> get("/api/vaults?user_code=#{auth.user_code}")

      assert json_response(conn2, 200)["suggested_vault_name"] == nil
    end

    # `populated` answers "has this vault got a real note yet?", the same
    # question the vault_populated event answers. The seeded welcome note
    # counts in note_count but not here.
    test "index reports populated, ignoring the seeded welcome note", %{conn: conn, user: user} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      vault = insert(:vault, user: user)
      :ok = Engram.Vaults.WelcomeNote.seed(user, vault)

      row = fn ->
        conn
        |> get(~p"/api/vaults")
        |> json_response(200)
        |> Map.fetch!("vaults")
        |> Enum.find(&(&1["id"] == vault.id))
      end

      assert %{"note_count" => 1, "populated" => false} = row.()

      {:ok, _} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "real.md",
            "content" => "x",
            "mtime" => 1.0
          },
          actor: "api"
        )

      assert %{"note_count" => 2, "populated" => true} = row.()
    end

    test "index includes note_count and attachment_count", %{conn: conn, user: user} do
      vault = insert(:vault, user: user)
      insert(:note, user: user, vault: vault)
      insert(:note, user: user, vault: vault)
      insert(:attachment, user: user, vault: vault)

      resp = conn |> get(~p"/api/vaults") |> json_response(200)
      row = Enum.find(resp["vaults"], &(&1["id"] == vault.id))

      assert row["note_count"] == 2
      assert row["attachment_count"] == 1
    end

    test "under a scoped grant lists only the granted vault", %{conn: conn} do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      granted =
        insert(:vault, user: user, slug: "granted", is_default: true, client_id: "granted-cid")

      _hidden = insert(:vault, user: user, slug: "hidden")

      user = ensure_external_id(user)
      token = Accounts.generate_jwt(user, %{"scope" => "mcp", "vault_ids" => [granted.id]})

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> get("/api/vaults")

      slugs = conn |> json_response(200) |> Map.fetch!("vaults") |> Enum.map(& &1["slug"])
      assert slugs == ["granted"]
    end

    test "an unscoped token still lists every vault", %{conn: conn} do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      _vault_a = insert(:vault, user: user, slug: "vault-a", is_default: true)
      _vault_b = insert(:vault, user: user, slug: "vault-b")

      user = ensure_external_id(user)
      token = Accounts.generate_jwt(user, %{"scope" => "mcp"})

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> get("/api/vaults")

      slugs = conn |> json_response(200) |> Map.fetch!("vaults") |> Enum.map(& &1["slug"])
      assert Enum.sort(slugs) == ["vault-a", "vault-b"]
    end
  end

  # `POST /api/vaults` is gone — it created a vault per call with no
  # idempotency key. Its coverage (201, 402, 422 blank name) now lives in the
  # `POST /api/vaults/register` describe below, which additionally covers the
  # duplicate-client_id 200 that made the old endpoint redundant.

  describe "GET /api/vaults/:id" do
    test "returns vault by id", %{conn: conn, user: user} do
      {:ok, vault, _} = Vaults.register_vault(user, "Fetched", Ecto.UUID.generate())
      conn = get(conn, "/api/vaults/#{vault.id}")
      body = json_response(conn, 200)
      assert body["vault"]["id"] == vault.id
      assert body["vault"]["name"] == "Fetched"
    end

    test "returns 404 for non-existent vault", %{conn: conn} do
      conn = get(conn, "/api/vaults/00000000-0000-0000-0000-000099999999")
      assert json_response(conn, 404)
    end

    test "returns 404 for another user's vault", %{conn: conn} do
      other_user = insert(:user)
      insert(:user_limit_override, user: other_user, key: "vaults_cap", value: %{"v" => 5})
      {:ok, other_vault, _} = Vaults.register_vault(other_user, "Other", Ecto.UUID.generate())

      conn = get(conn, "/api/vaults/#{other_vault.id}")
      assert json_response(conn, 404)
    end
  end

  describe "PATCH /api/vaults/:id" do
    test "updates vault name", %{conn: conn, user: user} do
      {:ok, vault, _} = Vaults.register_vault(user, "Old Name", Ecto.UUID.generate())
      conn = patch(conn, "/api/vaults/#{vault.id}", %{name: "New Name"})
      body = json_response(conn, 200)
      assert body["vault"]["name"] == "New Name"
    end

    test "returns 404 for non-existent vault", %{conn: conn} do
      conn = patch(conn, "/api/vaults/00000000-0000-0000-0000-000099999999", %{name: "X"})
      assert json_response(conn, 404)
    end

    test "returns 422 with changeset errors for an invalid is_default", %{conn: conn, user: user} do
      {:ok, vault, _} = Vaults.register_vault(user, "Valid", Ecto.UUID.generate())
      conn = patch(conn, "/api/vaults/#{vault.id}", %{is_default: "banana"})
      assert %{"errors" => %{"is_default" => [_ | _]}} = json_response(conn, 422)
    end

    test "sets the name of the index notes; blank goes back to the default", %{
      conn: conn,
      user: user
    } do
      Engram.ServiceConfig.put_override(:mcp_vault_index, true)
      {:ok, vault, _} = Vaults.register_vault(user, "Valid", Ecto.UUID.generate())

      set = fn name ->
        conn |> patch("/api/vaults/#{vault.id}", %{index_name: name}) |> json_response(200)
      end

      assert %{"vault" => %{"index_name" => "_índice.md", "name" => "Valid"}} = set.("_índice")
      {:ok, stored} = Vaults.get_vault(user, vault.id)
      assert stored.index_name == "_índice.md"
      refute stored.index_name_ciphertext =~ "ndice"
      assert %{"vault" => %{"index_name" => "_index.md"}} = set.(" ")

      bad = patch(conn, "/api/vaults/#{vault.id}", %{index_name: "a/b"})
      assert %{"errors" => %{"index_name" => [_ | _]}} = json_response(bad, 422)
    end

    test "names no index note while indexes are off", %{conn: conn, user: user} do
      {:ok, vault, _} = Vaults.register_vault(user, "Valid", Ecto.UUID.generate())
      body = conn |> patch("/api/vaults/#{vault.id}", %{name: "B"}) |> json_response(200)
      assert body["vault"]["index_name"] == nil
    end
  end

  describe "DELETE /api/vaults/:id" do
    test "soft-deletes vault and returns 200", %{conn: conn, user: user} do
      {:ok, vault, _} = Vaults.register_vault(user, "To Delete", Ecto.UUID.generate())
      conn = delete(conn, "/api/vaults/#{vault.id}")
      body = json_response(conn, 200)
      assert body["deleted"] == true
      assert body["id"] == vault.id

      # Verify it's gone from list
      assert Vaults.get_vault(user, vault.id) == {:error, :not_found}
    end

    test "returns 404 for non-existent vault", %{conn: conn} do
      conn = delete(conn, "/api/vaults/00000000-0000-0000-0000-000099999999")
      assert json_response(conn, 404)
    end
  end

  describe "GET /api/vaults?deleted=true" do
    test "lists soft-deleted vaults with a purge_at and content counts", %{conn: conn, user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "Trashed", Ecto.UUID.generate())
      insert(:note, user: user, vault: v)
      insert(:attachment, user: user, vault: v)
      {:ok, _} = Vaults.delete_vault(user, v.id)

      body = conn |> get("/api/vaults?deleted=true") |> json_response(200)
      [item] = body["vaults"]
      assert item["id"] == v.id
      assert item["deleted_at"]
      assert item["purge_at"]
      assert item["note_count"] == 1
      assert item["attachment_count"] == 1
    end

    test "reads the trash switch at most twice however many vaults", %{conn: conn, user: user} do
      for i <- 1..11 do
        {:ok, v, _} = Vaults.register_vault(user, "Trashed #{i}", Ecto.UUID.generate())
        {:ok, _} = Vaults.delete_vault(user, v.id)
      end

      {conn, queries} =
        Engram.QueryRecorder.record(fn -> get(conn, "/api/vaults?deleted=true") end)

      assert length(json_response(conn, 200)["vaults"]) == 11
      assert Enum.count(queries, &(&1.sql =~ "maintenance_cursors")) <= 2
    end

    test "active listing excludes deleted vaults", %{conn: conn, user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "Trashed", Ecto.UUID.generate())
      {:ok, _} = Vaults.delete_vault(user, v.id)

      body = conn |> get("/api/vaults") |> json_response(200)
      assert body["vaults"] == []
    end

    test "under a scoped grant lists only the granted deleted vault", %{conn: conn} do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      granted =
        insert(:vault, user: user, slug: "granted", is_default: true, client_id: "granted-cid")

      hidden = insert(:vault, user: user, slug: "hidden")
      {:ok, _} = Vaults.delete_vault(user, granted.id)
      {:ok, _} = Vaults.delete_vault(user, hidden.id)

      user = ensure_external_id(user)
      token = Accounts.generate_jwt(user, %{"scope" => "mcp", "vault_ids" => [granted.id]})

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> get("/api/vaults?deleted=true")

      slugs = conn |> json_response(200) |> Map.fetch!("vaults") |> Enum.map(& &1["slug"])
      assert slugs == ["granted"]
    end

    test "an unscoped token still lists every deleted vault", %{conn: conn} do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      vault_a = insert(:vault, user: user, slug: "vault-a", is_default: true)
      vault_b = insert(:vault, user: user, slug: "vault-b")
      {:ok, _} = Vaults.delete_vault(user, vault_a.id)
      {:ok, _} = Vaults.delete_vault(user, vault_b.id)

      user = ensure_external_id(user)
      token = Accounts.generate_jwt(user, %{"scope" => "mcp"})

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> get("/api/vaults?deleted=true")

      slugs = conn |> json_response(200) |> Map.fetch!("vaults") |> Enum.map(& &1["slug"])
      assert Enum.sort(slugs) == ["vault-a", "vault-b"]
    end
  end

  describe "POST /api/vaults/:id/restore" do
    test "restores a deleted vault", %{conn: conn, user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "Back", Ecto.UUID.generate())
      {:ok, _} = Vaults.delete_vault(user, v.id)

      body = conn |> post("/api/vaults/#{v.id}/restore") |> json_response(200)
      assert body["vault"]["id"] == v.id
    end

    test "returns 402 when over cap", %{conn: _conn} do
      # fresh user with default cap (1), no override
      other = insert(:user)
      {:ok, raw_key, _} = Engram.Accounts.create_api_key(other, "k")
      lift_api_rps_cap!(other)
      oconn = build_conn() |> put_req_header("authorization", "Bearer #{raw_key}")

      {:ok, first, _} = Vaults.register_vault(other, "First", Ecto.UUID.generate())
      {:ok, _} = Vaults.delete_vault(other, first.id)
      {:ok, _, _} = Vaults.register_vault(other, "Replacement", Ecto.UUID.generate())

      body = oconn |> post("/api/vaults/#{first.id}/restore") |> json_response(402)
      assert body["error"] == "limit_exceeded"
      assert body["reason"] == "vaults_cap_exceeded"
      assert body["limit_key"] == "vaults_cap"
      assert body["limit"] == 1
      assert body["current"] == 1
    end

    test "returns 404 for an active vault", %{conn: conn, user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "Active", Ecto.UUID.generate())
      conn |> post("/api/vaults/#{v.id}/restore") |> json_response(404)
    end

    test "returns 409 once the vault's purge has started", %{conn: conn, user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "Purging", Ecto.UUID.generate())
      {:ok, _} = Vaults.delete_vault(user, v.id)

      Engram.Repo.update_all(
        from(x in Engram.Vaults.Vault, where: x.id == ^v.id),
        [set: [purge_started_at: DateTime.utc_now(:second)]],
        skip_tenant_check: true
      )

      body = conn |> post("/api/vaults/#{v.id}/restore") |> json_response(409)
      assert body["error"] == "purge_started"
    end
  end

  describe "POST /api/vaults/:id/purge" do
    # Purge is session-only (irreversible destruction), so this block swaps the
    # module's API-key conn for a session token. The key rejection is pinned
    # below rather than left as an accident of the setup.
    setup %{conn: conn, user: user} do
      user = ensure_external_id(user)
      {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)
      %{conn: put_req_header(conn, "authorization", "Bearer #{token}"), user: user}
    end

    test "rejects an API key — purge needs the human at the keyboard", %{user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "KeyDoomed", Ecto.UUID.generate())
      {:ok, _} = Vaults.delete_vault(user, v.id)
      {:ok, raw_key, _} = Accounts.create_api_key(user, "purge-key")
      lift_api_rps_cap!(user)

      assert %{"error" => "api_key_not_allowed"} =
               build_conn()
               |> put_req_header("accept", "application/json")
               |> put_req_header("authorization", "Bearer #{raw_key}")
               |> post("/api/vaults/#{v.id}/purge")
               |> json_response(403)

      assert Engram.Repo.get(Engram.Vaults.Vault, v.id, skip_tenant_check: true)
    end

    test "purges a deleted vault", %{conn: conn, user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "Doomed", Ecto.UUID.generate())
      {:ok, _} = Vaults.delete_vault(user, v.id)

      body = conn |> post("/api/vaults/#{v.id}/purge") |> json_response(200)
      assert body["purged"] == true
      assert body["id"] == v.id
    end

    test "returns 404 for an active vault", %{conn: conn, user: user} do
      {:ok, v, _} = Vaults.register_vault(user, "Active", Ecto.UUID.generate())
      conn |> post("/api/vaults/#{v.id}/purge") |> json_response(404)
    end
  end

  describe "POST /api/vaults/register" do
    test "creates vault on first call (201)", %{conn: conn} do
      conn = post(conn, "/api/vaults/register", %{name: "My Mac", client_id: "mac-001"})
      body = json_response(conn, 201)
      assert body["name"] == "My Mac"
      assert is_binary(body["id"])
      assert body["status"] == "created"
    end

    test "returns 422 with blank name", %{conn: conn} do
      conn = post(conn, "/api/vaults/register", %{name: "  ", client_id: "mac-blank"})

      assert json_response(conn, 422) == %{
               "errors" => %{"name" => ["can't be blank"]}
             }
    end

    test "returns existing vault on duplicate client_id (200)", %{conn: conn} do
      post(conn, "/api/vaults/register", %{name: "My Mac", client_id: "mac-dup"})
      conn2 = post(conn, "/api/vaults/register", %{name: "My Mac", client_id: "mac-dup"})
      body = json_response(conn2, 200)
      assert body["name"] == "My Mac"
      assert body["status"] == "existing"
    end

    test "seeds the welcome note on create", %{conn: conn, user: user} do
      conn = post(conn, "/api/vaults/register", %{name: "Seeded", client_id: "mac-seed"})
      body = json_response(conn, 201)

      # The request created the user's DEK. The setup struct predates it, so
      # every path lookup through it hashes with the wrong filter key and
      # misses. `Repo.get!` is NOT enough — the DEK is not a users column.
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault} = Vaults.get_vault(user, body["id"])
      assert {:ok, note} = Engram.Notes.get_note(user, vault, WelcomeNote.path())
      assert note.content =~ "## Try these"
    end

    # The plugin uploads the vault on disk next. A note already on the server
    # turns its one-click first upload into a mixed preview (#2116).
    for credential <- [:device_token, :api_key] do
      test "a vault the plugin registers starts empty (#{credential})", %{conn: conn, user: user} do
        conn =
          if unquote(credential) == :device_token do
            token = user |> ensure_external_id() |> Accounts.generate_jwt()
            put_req_header(conn, "authorization", "Bearer #{token}")
          else
            conn
          end

        body =
          conn
          |> put_req_header("x-plugin-version", "1.49.2")
          |> post("/api/vaults/register", %{name: "From disk", client_id: "obsidian-new"})
          |> json_response(201)

        assert body["note_count"] == 0

        {:ok, user} = Engram.Crypto.ensure_user_dek(user)
        {:ok, vault} = Vaults.get_vault(user, body["id"])
        assert {:error, :not_found} = Engram.Notes.get_note(user, vault, WelcomeNote.path())
      end
    end

    # A brand-new user's DEK is created by the welcome seed inside this request,
    # after the controller already holds the user. The response must still
    # recognise the seed, or `populated` reads true for a welcome-only vault.
    test "reports a freshly seeded vault as not yet populated", %{conn: conn} do
      body =
        conn
        |> post("/api/vaults/register", %{name: "Fresh", client_id: "mac-fresh"})
        |> json_response(201)

      assert %{"note_count" => 1, "populated" => false} = body
    end

    test "does not re-seed the welcome note on an existing vault", %{conn: conn, user: user} do
      body =
        conn
        |> post("/api/vaults/register", %{name: "Seeded", client_id: "mac-reseed"})
        |> json_response(201)

      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault} = Vaults.get_vault(user, body["id"])
      :ok = Engram.Notes.delete_note(user, vault, WelcomeNote.path())

      post(conn, "/api/vaults/register", %{name: "Seeded", client_id: "mac-reseed"})
      |> json_response(200)

      # A deleted welcome note stays deleted. Re-seeding on the idempotent
      # path would resurrect a note the user threw away on every plugin retry.
      assert {:error, :not_found} = Engram.Notes.get_note(user, vault, WelcomeNote.path())
    end

    test "returns 402 when vault limit reached", %{conn: conn, user: user} do
      Engram.Repo.delete_all(
        from o in Engram.Billing.UserLimitOverride, where: o.user_id == ^user.id
      )

      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 1})
      # Re-grant API access after wiping all overrides above.
      lift_api_rps_cap!(user)

      {:ok, _, _} = Vaults.register_vault(user, "First", Ecto.UUID.generate())

      conn = post(conn, "/api/vaults/register", %{name: "New", client_id: "xyz"})
      body = json_response(conn, 402)
      assert body["error"] == "limit_exceeded"
      assert body["reason"] == "vaults_cap_exceeded"
      assert body["limit_key"] == "vaults_cap"
      assert body["limit"] == 1
      assert body["current"] == 1
    end

    test "returns 400 when name or client_id missing", %{conn: conn} do
      conn = post(conn, "/api/vaults/register", %{name: "No ID"})
      assert json_response(conn, 400)
    end

    # A blank client_id used to slip the is_nil guard, persist as NULL, and
    # miss its own lookup — so a client retrying with one got a NEW vault
    # every call instead of the same one.
    test "returns 400 for a blank client_id", %{conn: conn} do
      conn = post(conn, "/api/vaults/register", %{name: "My Mac", client_id: ""})
      assert json_response(conn, 400)
    end

    # `slugify/1` assumed a binary: a JSON number for `name` passed the old
    # is_nil guard and raised on the way to a 500.
    test "returns 400 for a non-string name", %{conn: conn} do
      conn = post(conn, "/api/vaults/register", %{name: 123, client_id: "mac-num"})
      assert json_response(conn, 400)
    end
  end

  # Free-tier launch §4.5 — standardized 402 shape via LimitResponse.halt/5
  describe "POST /api/vaults — Free tier vaults_cap exceeded" do
    setup %{conn: _conn} do
      # Fresh user with no vaults_cap override → falls through to the Free
      # default of 1 (lib/engram/billing/limit_keys.ex). Seed 1 vault so the
      # next create hits the cap with current == 1.
      user =
        insert(:user, free_tier_accepted_at: DateTime.utc_now(), suspended_at: nil)

      {:ok, raw_key, _} = Engram.Accounts.create_api_key(user, "ft-test-key")
      lift_api_rps_cap!(user)
      {:ok, _first, _} = Vaults.register_vault(user, "First", Ecto.UUID.generate())

      authed =
        build_conn()
        |> put_req_header("authorization", "Bearer #{raw_key}")

      %{conn: authed, user: user}
    end

    test "returns standardized 402 shape", %{conn: conn} do
      conn = post(conn, ~p"/api/vaults/register", %{name: "Second", client_id: "ft-second"})
      body = json_response(conn, 402)
      assert body["error"] == "limit_exceeded"
      assert body["reason"] == "vaults_cap_exceeded"
      assert body["tier"] == "free"
      assert body["limit_key"] == "vaults_cap"
      assert body["limit"] == 1
      assert body["current"] == 1
      assert body["upgrade_url"] =~ "/#settings/billing"
    end
  end

  describe "per-vault destructive routes honour the grant's scope" do
    # `delete`/`purge`/`restore` are irreversible and carried NO scope check,
    # so a grant over vaults A+B could destroy vault C. `show`/`update` leaked
    # and mutated out-of-scope vaults respectively.
    setup do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => 10})

      granted =
        insert(:vault, user: user, slug: "granted", is_default: true, client_id: "granted-cid")

      outside = insert(:vault, user: user, slug: "outside", client_id: "outside-cid")

      user = ensure_external_id(user)

      scoped =
        Accounts.generate_jwt(user, %{"scope" => "mcp", "vault_ids" => [granted.id]})

      unscoped = Accounts.generate_jwt(user, %{"scope" => "mcp"})

      %{user: user, granted: granted, outside: outside, scoped: scoped, unscoped: unscoped}
    end

    defp bearer(token) do
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{token}")
    end

    test "a scoped grant cannot DELETE a vault outside its scope", %{
      scoped: scoped,
      outside: outside
    } do
      conn = delete(bearer(scoped), ~p"/api/vaults/#{outside.id}")

      # 404, identical to a missing vault: a 403 told the grant it exists.
      assert %{"error" => "not found"} = json_response(conn, 404)
      # Still alive — a refusal that soft-deleted it anyway would be the real bug.
      assert is_nil(
               Engram.Repo.get!(Engram.Vaults.Vault, outside.id, skip_tenant_check: true).deleted_at
             )
    end

    test "NO OAuth grant may purge — irreversible destruction is session-only", %{
      scoped: scoped,
      unscoped: unscoped,
      outside: outside,
      granted: granted
    } do
      # Purge is immediate and unrecoverable, so it is gated on RequireSession
      # rather than on scope: a grant is consent to read and write notes, not to
      # destroy a vault beyond recovery. Even an ALL-VAULTS grant is refused,
      # and even for a vault it plainly covers.
      for {label, token, vault} <- [
            {"scoped, out of scope", scoped, outside},
            {"scoped, IN scope", scoped, granted},
            {"all-vaults grant", unscoped, outside}
          ] do
        conn = post(bearer(token), ~p"/api/vaults/#{vault.id}/purge")

        assert %{"error" => "oauth_grant_not_allowed"} = json_response(conn, 403), label
        assert Engram.Repo.get(Engram.Vaults.Vault, vault.id, skip_tenant_check: true), label
      end
    end

    test "an all-vaults grant is refused PURGE but still allowed DELETE", %{
      unscoped: unscoped,
      outside: outside
    } do
      # THE distinction, in one test. Same credential, same vault: purge is
      # refused because it is irreversible; delete is permitted because it is
      # soft and restorable within 30 days.
      assert %{"error" => "oauth_grant_not_allowed"} =
               bearer(unscoped)
               |> post(~p"/api/vaults/#{outside.id}/purge")
               |> json_response(403)

      assert %{"deleted" => true} =
               bearer(unscoped)
               |> delete(~p"/api/vaults/#{outside.id}")
               |> json_response(200)
    end

    test "a session JWT can still purge", %{user: user, outside: outside} do
      # Over-block guard: purging a deleted vault is a real button in the
      # settings UI, and the SPA is the only caller. Purge only applies to a
      # soft-deleted vault — an active one 404s whatever the credential.
      {:ok, _} = Vaults.delete_vault(user, outside.id)
      {:ok, token} = Engram.Auth.Providers.Local.issue_access_token(user.external_id, user.email)

      # `purge_vault/2` ENQUEUES Engram.Workers.CleanupVault and returns; the row
      # is removed by the worker, so asserting the row is gone here would be
      # asserting against the wrong mechanism. The 200 is the guard's whole
      # claim: RequireSession let a session through.
      assert %{"purged" => true} =
               bearer(token)
               |> post(~p"/api/vaults/#{outside.id}/purge")
               |> json_response(200)
    end

    test "a scoped grant cannot RESTORE a vault outside its scope", %{
      scoped: scoped,
      outside: outside
    } do
      conn = post(bearer(scoped), ~p"/api/vaults/#{outside.id}/restore")

      assert %{"error" => "not found"} = json_response(conn, 404)
    end

    test "a scoped grant cannot SHOW or UPDATE a vault outside its scope", %{
      scoped: scoped,
      outside: outside
    } do
      # Same leak class Task 8 closed on the index — `show` returned the name
      # and counts, `update` renamed it.
      assert %{"error" => "not found"} =
               bearer(scoped) |> get(~p"/api/vaults/#{outside.id}") |> json_response(404)

      assert %{"error" => "not found"} =
               bearer(scoped)
               |> patch(~p"/api/vaults/#{outside.id}", %{name: "renamed"})
               |> json_response(404)
    end

    test "a scoped grant CAN delete a vault inside its scope", %{
      scoped: scoped,
      granted: granted
    } do
      # Over-block guard: the check narrows to the grant, it does not forbid
      # per-vault writes outright.
      conn = delete(bearer(scoped), ~p"/api/vaults/#{granted.id}")

      assert %{"deleted" => true} = json_response(conn, 200)
    end

    test "an UNRESTRICTED grant can still delete any of the user's vaults", %{
      unscoped: unscoped,
      outside: outside
    } do
      # An all-vaults grant is deliberately still allowed here: this is a scope
      # check, not a session requirement. Deciding otherwise is a product call,
      # not a security one.
      conn = delete(bearer(unscoped), ~p"/api/vaults/#{outside.id}")

      assert %{"deleted" => true} = json_response(conn, 200)
    end

    # #1869: register is keyed by client_id, not vault id, so the id-based
    # `with_scoped_vault` check never ran. A scoped grant that knew another
    # vault's client_id got its id, decrypted name and counts back.
    test "a scoped grant cannot REGISTER into a vault outside its scope", %{
      scoped: scoped,
      outside: outside
    } do
      conn =
        post(bearer(scoped), ~p"/api/vaults/register", %{
          name: "x",
          client_id: outside.client_id
        })

      assert %{"error" => "Not authorized for this vault"} = json_response(conn, 403)
    end

    test "a scoped grant CAN register-fetch a vault inside its scope", %{
      scoped: scoped,
      granted: granted
    } do
      conn =
        post(bearer(scoped), ~p"/api/vaults/register", %{
          name: "x",
          client_id: granted.client_id
        })

      assert %{"id" => id, "status" => "existing"} = json_response(conn, 200)
      assert id == granted.id
    end

    test "a scoped grant cannot CREATE a vault via register", %{scoped: scoped, user: user} do
      # A vault it creates is outside its own scope, so it could never use it;
      # creating one only burns the user's vaults_cap.
      conn =
        post(bearer(scoped), ~p"/api/vaults/register", %{name: "new", client_id: "scoped-new"})

      assert %{"error" => "Not authorized for this vault"} = json_response(conn, 403)
      assert length(Vaults.list_vaults(user)) == 2
    end

    test "an UNRESTRICTED grant can still create via register", %{unscoped: unscoped} do
      conn =
        post(bearer(unscoped), ~p"/api/vaults/register", %{name: "new", client_id: "all-new"})

      assert %{"status" => "created"} = json_response(conn, 201)
    end
  end
end
