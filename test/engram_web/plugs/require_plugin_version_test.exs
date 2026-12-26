defmodule EngramWeb.Plugs.RequirePluginVersionTest do
  # async: FALSE. The wiring setup below flips `:billing_enabled` in the
  # application env, which is global — run async, it leaked into whatever
  # concurrent test happened to read it and turned six unrelated
  # MultiTenantTest cases into `onboarding_required` 403s.
  # `lifecycle_gate_channel_test.exs` is async: false for this same reason.
  use EngramWeb.ConnCase, async: false

  alias Engram.LegalFixtures
  alias Engram.Onboarding
  alias Engram.Onboarding.GateCache
  alias Engram.Vaults
  alias EngramWeb.Plugs.RequirePluginVersion

  defp with_version(conn, value),
    do: Plug.Conn.put_req_header(conn, "x-plugin-version", value)

  defp with_ua(conn, ua), do: Plug.Conn.put_req_header(conn, "user-agent", ua)

  describe "call/2" do
    test "passes when the header is absent", %{conn: conn} do
      result = RequirePluginVersion.call(conn, [])
      refute result.halted
      assert result.assigns[:plugin_version] == nil
    end

    test "passes and records the version when at the floor", %{conn: conn} do
      result =
        conn
        |> with_version("1.43.0")
        |> RequirePluginVersion.call([])

      refute result.halted
      assert result.assigns[:plugin_version] == "1.43.0"
    end

    test "passes for an unparseable version", %{conn: conn} do
      refute conn |> with_version("nightly") |> RequirePluginVersion.call([]) |> Map.get(:halted)
    end

    test "426s below the floor with everything the client needs to recover", %{conn: conn} do
      result =
        conn
        |> with_version("1.0.0")
        |> RequirePluginVersion.call([])

      assert result.halted
      body = json_response(result, 426)
      # LITERALS, not PluginVersion.minimum()/update_url(). Asserting a value
      # against the module that produces it re-derives the answer and passes
      # even if that module is corrupted — the same trap plugin_version_test
      # opens by naming.
      assert body["error"] == "plugin_upgrade_required"
      assert body["min_version"] == "1.43.0"
      assert body["your_version"] == "1.0.0"
      assert body["update_url"] == "obsidian://show-plugin?id=engram-vault-sync"
    end

    # THE incident: pre-1.29.0 plugins send no header, so the floor never
    # reached them. Fails without the fix (the call used to pass).
    test "426s an Obsidian user agent that reports no version", %{conn: conn} do
      result =
        conn
        |> with_ua("Mozilla/5.0 obsidian/1.15.1 Electron/33")
        |> RequirePluginVersion.call([])

      assert result.halted
      body = json_response(result, 426)
      assert body["error"] == "plugin_upgrade_required"
      assert body["min_version"] == "1.43.0"
      assert body["your_version"] == nil
      assert body["update_url"] == "obsidian://show-plugin?id=engram-vault-sync"
      assert Plug.Conn.get_resp_header(result, "retry-after") == ["3600"]
    end

    test "a refusal is recorded and names the version for the request log", %{conn: conn} do
      user = insert(:user)

      refuse = fn conn ->
        conn |> Plug.Conn.assign(:current_user, user) |> RequirePluginVersion.call([])
      end

      result = conn |> with_version("1.30.0") |> refuse.()
      assert result.assigns.reject_reason == "plugin_upgrade_required"
      assert result.assigns.reject_meta == [plugin_version: "1.30.0"]

      assert [%{floor: "1.43.0", plugin_version: "1.30.0"}] =
               Engram.Repo.with_tenant!(user.id, fn ->
                 Engram.Repo.all(Engram.PluginRefusals.Refusal)
               end)

      result = conn |> with_ua("obsidian/1.15.1") |> refuse.()
      assert result.assigns.reject_meta == [plugin_version: "none"]
    end

    test "426s an Obsidian user agent sending an empty version header", %{conn: conn} do
      result =
        conn |> with_ua("obsidian/1.15.1") |> with_version("") |> RequirePluginVersion.call([])

      assert result.halted
      assert json_response(result, 426)["your_version"] == nil
    end

    test "an Obsidian user agent on a current version passes", %{conn: conn} do
      result =
        conn
        |> with_ua("obsidian/1.15.1")
        |> with_version("1.43.0")
        |> RequirePluginVersion.call([])

      refute result.halted
    end

    test "non-plugin user agents with no version still pass", %{conn: conn} do
      for ua <- [
            "Mozilla/5.0 Chrome/130 Safari/537",
            "node",
            "curl/8.5.0",
            "Claude-User",
            "python-requests/2.32"
          ] do
        refute conn |> with_ua(ua) |> RequirePluginVersion.call([]) |> Map.get(:halted), ua
      end

      refute RequirePluginVersion.call(conn, []).halted
    end

    test "records the version even on the refusal, so the block is countable", %{conn: conn} do
      result = conn |> with_version("1.0.0") |> RequirePluginVersion.call([])
      assert result.assigns[:plugin_version] == "1.0.0"
    end

    test "an over-long header is not parsed, so it never reaches the echo", %{conn: conn} do
      # The 426 body echoes `your_version`. The only thing keeping that echo
      # bounded is that `supported?/1` refuses to parse an over-long value, so
      # an over-long one can never reach the refusal branch at all. Assert the
      # absence of a response, not just `refute halted` — the old version of
      # this test claimed "nor echoed back" and checked nothing of the kind.
      result =
        conn
        |> with_version(String.duplicate("9", 5000))
        |> RequirePluginVersion.call([])

      refute result.halted
      assert result.status == nil
      assert result.resp_body == nil
    end
  end

  # Everything above calls the plug directly, which pins its BEHAVIOUR and
  # nothing about whether it runs. Deleting the `plug` line from `:authed_api`
  # left all of them green while the HTTP floor was gone entirely. This is the
  # only test that fails for that.
  describe "wiring into :authed_api" do
    setup %{conn: conn} do
      # FULLY onboarded, deliberately. The floor sits after `RequireOnboarding`
      # in the pipeline, so a half-set-up user 403s before reaching it and this
      # test would pass while proving nothing about the wiring.
      prev = Application.get_env(:engram, :billing_enabled)
      Application.put_env(:engram, :billing_enabled, true)

      LegalFixtures.insert_version(
        document: "terms_of_service",
        version: "2026-05-15",
        content_hash: "canonical",
        material: true,
        effective_date: nil
      )

      LegalFixtures.reset_version_cache()
      GateCache.evict_all()

      on_exit(fn ->
        Application.put_env(:engram, :billing_enabled, prev)
        LegalFixtures.reset_version_cache()
        GateCache.evict_all()
      end)

      user = insert_user(onboarding_profile: %{})
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
      {:ok, _vault, _} = Vaults.register_vault(user, "Floor", Ecto.UUID.generate())
      {:ok, _} = Onboarding.accept_terms(user, "2026-05-15", %{})
      {:ok, _} = Onboarding.accept_free_tier(user)
      {:ok, user} = Onboarding.set_profile(user, %{uses_obsidian: true, tools: ["claude"]})
      GateCache.evict_all()

      {:ok, conn: authenticate(conn, user), user: user}
    end

    test "a below-floor client is refused on a real vault-scoped route", %{conn: conn} do
      conn =
        conn
        |> Plug.Conn.put_req_header("x-plugin-version", "1.0.0")
        |> get(~p"/api/folders")

      assert json_response(conn, 426)["error"] == "plugin_upgrade_required"
    end

    test "a header-less Obsidian client is refused on a real route, and the web is not", %{
      conn: conn
    } do
      refused = conn |> with_ua("obsidian/1.15.1") |> get(~p"/api/folders")
      assert json_response(refused, 426)["error"] == "plugin_upgrade_required"

      served = conn |> with_ua("Mozilla/5.0 Chrome/130") |> get(~p"/api/folders")
      assert json_response(served, 200)
    end

    # The liveness invariant: a refused request must still stamp
    # `last_active_at` (BumpActivity runs first), or `InactivityCleanup` would
    # soft-delete an account for being blocked. Fails if the plug is moved
    # ahead of BumpActivity.
    test "a refused header-less Obsidian request still stamps activity", %{conn: conn, user: user} do
      assert is_nil(Engram.UsageMeters.last_active_at(user.id))

      conn |> with_ua("obsidian/1.15.1") |> get(~p"/api/folders") |> json_response(426)

      assert %DateTime{} = Engram.UsageMeters.last_active_at(user.id)
    end

    # `refute conn.status == 426` would pass on a 403, a 500, or a deleted
    # plug. Assert the route actually SERVED, so this case fails if the
    # fixture stops producing a request that reaches the controller.
    test "the same route without the header is served normally", %{conn: conn} do
      assert json_response(get(conn, ~p"/api/folders"), 200)
    end
  end
end
