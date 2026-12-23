defmodule Engram.Attachments.UploadLinksTest do
  @moduledoc """
  The upload link primitive (spec 2026-12-18 sections 4.1 to 4.3): mint,
  single-use redeem, session caps, issuer liveness, the expiry sweep and
  the counters.
  """
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Engram.Attachments.UploadLink
  alias Engram.Attachments.UploadLinks
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.AttachmentUploadExpiry

  setup do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:mcp_upload_links, true)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    user = Engram.Billing.with_subscription(user)
    vault = Engram.Fixtures.insert_vault!(user, "Links")
    %{user: user, vault: vault}
  end

  defp mint!(user, vault, folder \\ "Inbox", opts \\ []) do
    assert {:ok, %{token: token, link: link}} = UploadLinks.mint(user, vault, folder, opts)
    {token, link}
  end

  defp row(id), do: Repo.get!(UploadLink, id, skip_tenant_check: true)

  defp set!(id, set) do
    {1, _} =
      Repo.update_all(from(l in UploadLink, where: l.id == ^id), [set: set],
        skip_tenant_check: true
      )

    row(id)
  end

  defp ago(s), do: DateTime.add(DateTime.utc_now(:second), -s)

  describe "mint/4" do
    test "stores only hashes and the encrypted folder", %{user: user, vault: vault} do
      {token, link} = mint!(user, vault, "Inbox/Scans")
      stored = row(link.id)

      assert "eup_" <> _ = token
      assert stored.token_hash == Engram.Crypto.OneTimeToken.hash(token)
      refute stored.folder_ciphertext =~ "Inbox"
      assert {:ok, "Inbox/Scans"} = UploadLinks.folder(user, stored)
      assert stored.max_files == 50
      assert stored.purge_after == stored.expires_at
      assert DateTime.diff(stored.expires_at, stored.inserted_at) in 899..901
    end

    test "cleans the folder: `../x` lands in `x`, `..` alone and `.obsidian` are refused",
         %{user: user, vault: vault} do
      assert {:ok, %{folder: "x"}} = UploadLinks.mint(user, vault, "../x")
      assert {:ok, %{folder: "x"}} = UploadLinks.mint(user, vault, "/x")
      assert {:ok, %{folder: ""}} = UploadLinks.mint(user, vault, "")
      assert {:error, :invalid_path} = UploadLinks.mint(user, vault, "..")
      assert {:error, :invalid_path} = UploadLinks.mint(user, vault, ".obsidian")
      assert {:error, :invalid_path} = UploadLinks.mint(user, vault, "a/.ｏｂｓｉｄｉａｎ")
    end

    test "bytes are capped at the plan's remaining quota", %{user: user, vault: vault} do
      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => 500})
      user = Engram.Billing.with_subscription(Repo.reload!(user))
      assert {:ok, %{link: %{max_bytes: 500}}} = UploadLinks.mint(user, vault, "a")
    end

    test "max_files is 1 to 50; bytes are capped at 10 GiB", %{user: user, vault: vault} do
      assert {:error, {:invalid, :max_files}} = UploadLinks.mint(user, vault, "a", max_files: 51)
      assert {:error, {:invalid, :max_files}} = UploadLinks.mint(user, vault, "a", max_files: 0)

      assert {:ok, %{link: %{max_bytes: 10_737_418_240}}} =
               UploadLinks.mint(user, vault, "a", max_total_bytes: 50 * 1024 ** 3)
    end

    test "at most 10 unredeemed live links per user", %{user: user, vault: vault} do
      for _ <- 1..10, do: mint!(user, vault)
      assert {:error, :too_many_links} = UploadLinks.mint(user, vault, "Inbox")
    end

    test "refused while the flag is off", %{user: user, vault: vault} do
      ServiceConfig.put_override(:mcp_upload_links, false)
      assert {:error, :disabled} = UploadLinks.mint(user, vault, "Inbox")
    end
  end

  describe "redeem/1" do
    test "works once; the replay is the same 410 as an unknown token",
         %{user: user, vault: vault} do
      {token, link} = mint!(user, vault, "Inbox")

      assert {:ok, reply} = UploadLinks.redeem(token)
      assert "eul_" <> _ = reply.session_token
      assert reply.folder == "Inbox"
      assert reply.vault == %{id: vault.id, name: "Links"}
      assert reply.owner_hint =~ "***@"
      assert reply.max_files == 50

      stored = row(link.id)
      assert stored.session_hash == Engram.Crypto.OneTimeToken.hash(reply.session_token)
      assert stored.purge_after == stored.session_expires_at
      assert DateTime.diff(stored.session_expires_at, stored.redeemed_at) == 21_600

      assert {:error, :link_unavailable} = UploadLinks.redeem(token)
    end

    test "two concurrent redeems: exactly one wins", %{user: user, vault: vault} do
      {token, _link} = mint!(user, vault)

      results =
        1..2
        |> Task.async_stream(fn _ -> UploadLinks.redeem(token) end)
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :link_unavailable})) == 1
    end

    test "expired, unknown, malformed, other prefix and flag off are all link_unavailable",
         %{user: user, vault: vault} do
      {expired, link} = mint!(user, vault)
      set!(link.id, expires_at: ago(1))
      assert {:error, :link_unavailable} = UploadLinks.redeem(expired)

      {good, _} = mint!(user, vault)
      <<prefix_and_owner::binary-size(26), _::binary>> = good

      assert {:error, :link_unavailable} =
               UploadLinks.redeem(prefix_and_owner <> String.duplicate("A", 43))

      assert {:error, :link_unavailable} = UploadLinks.redeem("garbage")
      assert {:error, :link_unavailable} = UploadLinks.redeem(nil)
      assert {:error, :link_unavailable} = UploadLinks.redeem("eul_" <> binary_part(good, 4, 65))

      ServiceConfig.put_override(:mcp_upload_links, false)
      assert {:error, :link_unavailable} = UploadLinks.redeem(good)
    end

    test "a token naming another user as owner finds nothing", %{user: user, vault: vault} do
      {token, _} = mint!(user, vault)
      {:ok, other} = Engram.Fixtures.user_with_dek_fixture()
      other_owner = Base.url_encode64(Ecto.UUID.dump!(other.id), padding: false)
      <<"eup_", _owner::binary-size(22), random::binary>> = token
      assert {:error, :link_unavailable} = UploadLinks.redeem("eup_" <> other_owner <> random)
    end

    test "a revoked issuing grant kills the link", %{user: user, vault: vault} do
      grant = insert(:oauth_refresh_token, user_id: user.id)
      {token, _} = mint!(user, vault, "Inbox", issuer: {:grant, grant.family_id})

      Repo.update_all(
        from(t in Engram.OAuth.RefreshToken, where: t.family_id == ^grant.family_id),
        [set: [revoked_at: DateTime.utc_now(:second)]],
        skip_tenant_check: true
      )

      Engram.Cache.evict(:oauth_grant, grant.family_id)
      assert {:error, :link_unavailable} = UploadLinks.redeem(token)
    end

    test "deleting the issuing API key deletes its links", %{user: user, vault: vault} do
      {:ok, _raw, key} = Engram.Accounts.create_api_key(user, "k")
      {token, link} = mint!(user, vault, "Inbox", issuer: {:api_key, key.id})
      :ok = Engram.Accounts.revoke_api_key(user, key.id)

      assert Repo.get(UploadLink, link.id, skip_tenant_check: true) == nil
      assert {:error, :link_unavailable} = UploadLinks.redeem(token)
    end

    test "a deleted account's link is unavailable", %{user: user, vault: vault} do
      {token, _} = mint!(user, vault)

      Repo.update_all(
        from(u in Engram.Accounts.User, where: u.id == ^user.id),
        [set: [deleted_at: DateTime.utc_now(:second)]],
        skip_tenant_check: true
      )

      Engram.Cache.evict(:user, user.id)
      assert {:error, :link_unavailable} = UploadLinks.redeem(token)
    end
  end

  describe "resolve_session/1" do
    setup %{user: user, vault: vault} do
      {token, link} = mint!(user, vault)
      {:ok, %{session_token: session}} = UploadLinks.redeem(token)
      %{session: session, link: link, link_token: token}
    end

    test "resolves to the user and link", %{session: session, link: link, user: user} do
      assert {:ok, resolved_user, resolved} = UploadLinks.resolve_session(session)
      assert resolved_user.id == user.id
      assert resolved.id == link.id
    end

    test "the link token is not a session token", %{link_token: token} do
      assert {:error, :invalid_token} = UploadLinks.resolve_session(token)
    end

    test "idle 30 minutes ends it", %{session: session, link: link} do
      set!(link.id, last_used_at: ago(1801))
      assert {:error, :invalid_token} = UploadLinks.resolve_session(session)
    end

    test "the 6 h absolute cap ends it", %{session: session, link: link} do
      set!(link.id, session_expires_at: ago(1), last_used_at: DateTime.utc_now(:second))
      assert {:error, :invalid_token} = UploadLinks.resolve_session(session)
    end

    test "the flag off ends it", %{session: session} do
      ServiceConfig.put_override(:mcp_upload_links, false)
      assert {:error, :invalid_token} = UploadLinks.resolve_session(session)
    end
  end

  describe "the expiry sweep" do
    test "a redeemed link survives a run 20 minutes after mint; one past purge_after goes",
         %{user: user, vault: vault} do
      {token, redeemed} = mint!(user, vault)
      {:ok, %{session_token: session}} = UploadLinks.redeem(token)
      # 20 minutes on: the 15-minute redeem deadline has passed.
      set!(redeemed.id, expires_at: ago(300), inserted_at: ago(1200))

      {_t, stale} = mint!(user, vault)
      set!(stale.id, purge_after: ago(1))

      assert :ok = perform_job(AttachmentUploadExpiry, %{})

      assert Repo.get(UploadLink, redeemed.id, skip_tenant_check: true)
      assert {:ok, _, _} = UploadLinks.resolve_session(session)
      assert Repo.get(UploadLink, stale.id, skip_tenant_check: true) == nil
    end
  end

  describe "reserve/2" do
    test "files and bytes are capped; the refusal names which", %{user: user, vault: vault} do
      {_t, link} = mint!(user, vault, "a", max_files: 2, max_total_bytes: 100)

      Repo.with_tenant(user.id, fn ->
        assert :ok = UploadLinks.reserve(link, 60)
        assert {:error, {:link_limit, :bytes}} = UploadLinks.reserve(link, 41)
        assert :ok = UploadLinks.reserve(link, 40)
        assert {:error, {:link_limit, :files}} = UploadLinks.reserve(link, 0)
      end)

      assert %{used_files: 2, used_bytes: 100} = row(link.id)
    end

    test "two concurrent reservations cannot both take the last slot",
         %{user: user, vault: vault} do
      {_t, link} = mint!(user, vault, "a", max_files: 1)

      results =
        1..2
        |> Task.async_stream(fn _ ->
          {:ok, r} = Repo.with_tenant(user.id, fn -> UploadLinks.reserve(link, 1) end)
          r
        end)
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.sort(results) == Enum.sort([:ok, {:error, {:link_limit, :files}}])
      assert %{used_files: 1} = row(link.id)
    end
  end

  defp perform_job(worker, args), do: worker.perform(%Oban.Job{args: args})
end
