defmodule Engram.Accounts.LifecycleTest.RacingStorage do
  @moduledoc """
  Storage adapter that deletes the user row mid-cascade, standing in for a
  concurrent hard delete that commits first. Runs in Step 3, after the
  `Repo.get` guard and before the commit point.
  """

  import Ecto.Query

  alias Engram.Repo

  def delete_prefix(prefix) do
    case Process.delete(:race_delete_user_id) do
      nil ->
        :ok

      user_id ->
        Repo.delete_all(from(v in Engram.Vaults.Vault, where: v.user_id == ^user_id),
          skip_tenant_check: true
        )

        Repo.delete_all(from(u in Engram.Accounts.User, where: u.id == ^user_id),
          skip_tenant_check: true
        )
    end

    Engram.Storage.InMemory.delete_prefix(prefix)
  end
end

defmodule Engram.Accounts.LifecycleTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox
  import Engram.Test.ObanEmail, only: [deliver_account_notices: 0]

  alias Engram.Accounts.Lifecycle
  alias Engram.Accounts.User
  alias Engram.Auth.RefreshToken
  alias Engram.Repo
  alias Engram.Storage.InMemory
  alias Engram.Test.ExportZip
  alias Engram.Test.HookedStorage
  alias Engram.Test.LogCapture
  alias Engram.Workers.PaddleCancelSubscription
  alias Engram.Workers.PurgeExports
  alias Engram.Workers.PurgeUserVectors

  setup :verify_on_exit!

  setup do
    InMemory.ensure_table()

    prev_provider = Application.get_env(:engram, :email_provider)
    prev_storage = Application.get_env(:engram, :storage)
    prev_clerk_api = Application.get_env(:engram, :clerk_api)
    prev_paddle_client = Application.get_env(:engram, :paddle_client)

    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)
    Application.put_env(:engram, :storage, InMemory)

    on_exit(fn ->
      if is_nil(prev_provider),
        do: Application.delete_env(:engram, :email_provider),
        else: Application.put_env(:engram, :email_provider, prev_provider)

      if is_nil(prev_storage),
        do: Application.delete_env(:engram, :storage),
        else: Application.put_env(:engram, :storage, prev_storage)

      if is_nil(prev_clerk_api),
        do: Application.delete_env(:engram, :clerk_api),
        else: Application.put_env(:engram, :clerk_api, prev_clerk_api)

      if is_nil(prev_paddle_client),
        do: Application.delete_env(:engram, :paddle_client),
        else: Application.put_env(:engram, :paddle_client, prev_paddle_client)
    end)

    :ok
  end

  defp attach_refresh_token!(user) do
    %RefreshToken{}
    |> RefreshToken.changeset(%{
      user_id: user.id,
      token_hash: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower),
      family_id: Ecto.UUID.generate(),
      expires_at:
        DateTime.utc_now() |> DateTime.add(86_400, :second) |> DateTime.truncate(:second)
    })
    |> Repo.insert!(skip_tenant_check: true)
  end

  defp revoked_token_count(user) do
    from(rt in RefreshToken,
      where: rt.user_id == ^user.id and not is_nil(rt.revoked_at)
    )
    |> Repo.aggregate(:count)
  end

  defp soft_delete!(user) do
    user
    |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
    |> Repo.update!(skip_tenant_check: true)
  end

  describe "soft_delete/2" do
    # The inactivity sweep is the one caller left that drops Qdrant before the
    # hard delete (a user or Clerk delete goes through `delete_account/2`). It
    # is a background job, so it keeps the patient indexing retries.
    test "inactivity soft-delete retries a failed Qdrant drop" do
      bypass = Bypass.open()
      Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
      Engram.ServiceConfig.put_override(:qdrant_retry, :transient)
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      test_pid = self()

      Bypass.stub(bypass, "POST", "/collections/:col/points/delete", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:qdrant_delete, Jason.decode!(body)})

        case Agent.get_and_update(attempts, &{&1 + 1, &1 + 1}) do
          1 -> Plug.Conn.send_resp(conn, 503, ~s({"status":"overloaded"}))
          _ -> Plug.Conn.send_resp(conn, 200, ~s({"status":"ok","result":{}}))
        end
      end)

      stub(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)
      user = insert(:user)
      Engram.KeywordStoreRecorder.install()

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Lifecycle.soft_delete(user, :inactivity)
      end)

      assert Agent.get(attempts, & &1) == 2
      # The same user filter delete as before the seam, then the keyword seam.
      expected =
        Jason.decode!(Jason.encode!(%{must: [Engram.Vector.Qdrant.match_filter(:user, user.id)]}))

      assert_received {:qdrant_delete, %{"filter" => ^expected}}
      user_id = to_string(user.id)
      assert_received {:keyword_store, :delete_user, [^user_id, :soft]}
    end

    test "sets users.deleted_at, revokes refresh tokens, emits telemetry" do
      user = insert(:user)
      attach_refresh_token!(user)

      expect(Engram.Email.ProviderMock, :send, fn to, subject, _html, _opts ->
        assert to == user.email
        # :user reason → user-requested subject (NOT the inactivity copy)
        assert subject == "Your Engram account has been deleted"
        :ok
      end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :account, :soft_deleted]
        ])

      assert :ok = Lifecycle.soft_delete(user, :user)
      deliver_account_notices()

      reloaded = Repo.reload!(user)
      assert %DateTime{} = reloaded.deleted_at
      assert revoked_token_count(user) > 0

      assert_receive {[:engram, :account, :soft_deleted], ^ref, %{count: 1},
                      %{user_id_hmac: hmac, reason: :user}}

      assert is_binary(hmac)
      assert String.length(hmac) == 64
    end

    test "clears chunk reuse markers, so a restored account cannot reuse deleted points" do
      # This path drops the user's Qdrant points and deliberately KEEPS their
      # chunk rows for the later hard-delete sweep. A surviving `context_hmac`
      # would let a re-index reuse point ids that are no longer in Qdrant —
      # rows naming nothing, which self-heals through nothing and reads as
      # silently missing content rather than as an error. See #1592.
      user = insert(:user)
      vault = insert(:vault, user: user)
      note = insert(:note, user: user, vault: vault)

      chunk =
        Repo.insert!(
          %Engram.Notes.ChunkPoint{
            note_id: note.id,
            user_id: user.id,
            position: 0,
            char_start: 0,
            char_end: 10,
            token_count: 3,
            point_id: Ecto.UUID.generate(),
            context_hmac: String.duplicate("a", 64)
          },
          skip_tenant_check: true
        )

      expect(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)

      assert :ok = Lifecycle.soft_delete(user, :user)
      deliver_account_notices()

      reloaded = Repo.get!(Engram.Notes.ChunkPoint, chunk.point_id, skip_tenant_check: true)
      assert is_nil(reloaded.context_hmac)

      # The row itself must SURVIVE — the hard-delete sweep is what collects it,
      # and deleting it here would be a different (worse) change.
      assert reloaded.point_id == chunk.point_id
    end

    test "telemetry carries the passed-in reason atom" do
      user = insert(:user)

      expect(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :account, :soft_deleted]
        ])

      assert :ok = Lifecycle.soft_delete(user, :clerk)
      deliver_account_notices()
      assert_receive {[:engram, :account, :soft_deleted], ^ref, _, %{reason: :clerk}}
    end

    test "no email/qdrant/telemetry on already-soft-deleted retry — but tokens still revoked" do
      user = insert(:user) |> soft_delete!()

      # Tokens may have been re-issued between attempt 1 and the retry —
      # revoke again. Other side effects already fired on attempt 1.
      attach_refresh_token!(user)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :account, :soft_deleted]
        ])

      # No `expect` — Mox verifies provider.send/4 is NOT called.
      assert :ok = Lifecycle.soft_delete(user, :user)

      # Token from between-attempt issuance is now revoked.
      assert revoked_token_count(user) > 0

      # No telemetry on retry (already fired on attempt 1).
      refute_received {[:engram, :account, :soft_deleted], ^ref, _, _}
    end
  end

  describe "delete_account/2" do
    # #2182: the soft-then-hard path cleared Qdrant twice inside the user's
    # request. It must not call Qdrant at all; the purge is a job queued once
    # the account is gone.
    test "never calls Qdrant inline, and queues the purge once the account is gone" do
      bypass = Bypass.open()
      Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
      test_pid = self()

      Bypass.stub(bypass, "POST", "/collections/:col/points/delete", fn conn ->
        send(test_pid, :qdrant_delete)
        Plug.Conn.send_resp(conn, 503, ~s({"status":"overloaded"}))
      end)

      stub(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)
      user = insert(:user, external_id: nil)

      assert :ok = Lifecycle.delete_account(user, :user)

      refute_received :qdrant_delete
      refute Repo.get(User, user.id, skip_tenant_check: true)
      assert_enqueued(worker: PurgeUserVectors, args: %{"user_id" => user.id})
    end

    test "queues no purge when the hard delete refuses (last admin)" do
      stub(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)
      admin = insert(:user, role: "admin", external_id: nil)

      assert {:error, :last_admin} = Lifecycle.delete_account(admin, :clerk)

      assert %DateTime{} = Repo.reload!(admin).deleted_at
      refute_enqueued(worker: PurgeUserVectors)
    end
  end

  describe "hard_delete/2" do
    # Two deletes racing (a replayed or double-clicked DELETE /api/me): the
    # loser passes the `Repo.get` guard, then finds the row gone at the commit
    # point. It must answer :ok, not raise StaleEntryError (a 500), and must
    # queue nothing: the rolled-back transaction takes its purge job with it.
    test "a delete that loses a race to another answers :ok and queues no purge" do
      user = insert(:user, external_id: nil)
      Process.put(:race_delete_user_id, user.id)
      Application.put_env(:engram, :storage, __MODULE__.RacingStorage)

      assert :ok = Lifecycle.hard_delete(user, :user)

      refute Repo.get(User, user.id, skip_tenant_check: true)
      refute_enqueued(worker: PurgeUserVectors)
    end

    test "no-op when user already deleted (re-entry guard)" do
      user = insert(:user)
      Repo.delete!(user, skip_tenant_check: true)

      # No Paddle / Clerk / Storage expectations — guard should short-circuit
      # since Repo.get by stale id returns nil.
      assert :ok = Lifecycle.hard_delete(user, :user)
    end

    test "user with no paddle sub + no external_id: skips Paddle + Clerk + wipes user" do
      user = insert(:user, external_id: nil)
      vault = insert(:vault, user: user)
      _note = insert(:note, vault: vault, user: user)
      InMemory.put("#{user.id}/vault1/file.png", "binary")
      InMemory.put("exports/#{user.id}/export-1.zip.enc", "binary")

      user_id = user.id

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :account, :deleted]
        ])

      # NO Paddle.ClientMock expectation — no sub means we skip.
      # NO Clerk.ApiMock expectation — nil external_id means we skip.
      # Mox verifies on exit that neither was called.

      assert :ok = Lifecycle.hard_delete(user, :user)

      refute Repo.get(User, user_id, skip_tenant_check: true)
      refute InMemory.exists?("#{user.id}/vault1/file.png")
      refute InMemory.exists?("exports/#{user.id}/export-1.zip.enc")

      assert_receive {[:engram, :account, :deleted], ^ref, %{count: 1},
                      %{user_id_hmac: hmac, reason: :user, had_sub: false}}

      assert is_binary(hmac)
      assert String.length(hmac) == 64
    end

    test "with paddle sub + external_id: cancels Paddle + deletes Clerk + emits had_sub:true" do
      user = insert(:user, external_id: "user_clerk_xyz")
      sub = insert(:subscription, user: user, paddle_subscription_id: "sub_test_abc")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn sub_id, effective_from, opts ->
        assert sub_id == "sub_test_abc"
        assert effective_from == :immediately
        assert Keyword.get(opts, :idempotency_key) == "hard-delete-#{user.id}"
        {:ok, %{}}
      end)

      expect(Engram.Auth.Clerk.ApiMock, :delete_user, fn clerk_id ->
        assert clerk_id == "user_clerk_xyz"
        :ok
      end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :account, :deleted]])

      user_id = user.id
      assert :ok = Lifecycle.hard_delete(user, :user)

      refute Repo.get(User, user_id, skip_tenant_check: true)
      # Subscription FK cascade
      refute Repo.get(Engram.Billing.Subscription, sub.id, skip_tenant_check: true)

      assert_receive {[:engram, :account, :deleted], ^ref, _, %{reason: :user, had_sub: true}}
    end

    test "Paddle cancel failure does not abort the cascade, and enqueues a retry" do
      user = insert(:user, external_id: nil)
      insert(:subscription, user: user, paddle_subscription_id: "sub_fail")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ ->
        {:error, :paddle_unavailable}
      end)

      user_id = user.id
      assert :ok = Lifecycle.hard_delete(user, :user)
      refute Repo.get(User, user_id, skip_tenant_check: true)

      assert_enqueued(
        worker: PaddleCancelSubscription,
        args: %{"user_id" => user_id, "paddle_subscription_id" => "sub_fail"}
      )
    end

    test "Paddle cancel success does not enqueue a redundant retry job" do
      user = insert(:user, external_id: nil)
      insert(:subscription, user: user, paddle_subscription_id: "sub_ok")

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ -> {:ok, %{}} end)

      assert :ok = Lifecycle.hard_delete(user, :user)

      refute_enqueued(worker: PaddleCancelSubscription)
    end

    test "Clerk delete failure does not abort (commit point already passed)" do
      user = insert(:user, external_id: "user_clerk_fail")

      expect(Engram.Auth.Clerk.ApiMock, :delete_user, fn _ ->
        {:error, :clerk_unavailable}
      end)

      user_id = user.id
      assert :ok = Lifecycle.hard_delete(user, :user)
      refute Repo.get(User, user_id, skip_tenant_check: true)
    end

    test "wipes every per-user storage prefix, including note version blobs, and no one else's" do
      user = insert(:user, external_id: nil)
      other = insert(:user, external_id: nil)

      mine = [
        "#{user.id}/vault1/objects/att",
        "exports/#{user.id}/export-1/v.part-1of1.zip",
        "revisions/#{user.id}/vault1/note1/rev1"
      ]

      theirs = [
        "#{other.id}/vault1/objects/att",
        "exports/#{other.id}/export-1/v.part-1of1.zip",
        "revisions/#{other.id}/vault1/note1/rev1"
      ]

      Enum.each(mine ++ theirs, &InMemory.put(&1, "binary"))

      assert :ok = Lifecycle.hard_delete(user, :user)

      for key <- mine, do: refute(InMemory.exists?(key), "left behind: #{key}")
      for key <- theirs, do: assert(InMemory.exists?(key), "wrongly deleted: #{key}")
    end

    test "deletes the user's exports from a bucket of their own, and nobody else's" do
      Application.put_env(:engram, :storage_export_bucket, "exports-only")
      on_exit(fn -> Application.delete_env(:engram, :storage_export_bucket) end)
      user = insert(:user, external_id: nil)
      other = insert(:user)
      bucket = [bucket: "exports-only"]

      [mine, theirs] =
        for u <- [user, other] do
          key = Engram.Storage.export_key(u.id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1, 1)
          {:ok, id} = InMemory.start_multipart(key, bucket)
          {:ok, etag} = InMemory.upload_part(key, id, 1, "zip", bucket)
          parts = [%{part_number: 1, etag: etag}]
          {:ok, _} = InMemory.complete_multipart_upload(key, id, parts, bucket)
          key
        end

      assert :ok = Lifecycle.hard_delete(user, :user)
      assert {:error, _} = InMemory.get_range(mine, 0, 3, bucket)
      assert {:ok, "zip"} = InMemory.get_range(theirs, 0, 3, bucket)
    end

    test "an export that could not be deleted is retried by a job once the account is gone" do
      Application.put_env(:engram, :storage_export_bucket, "exports-only")
      on_exit(fn -> Application.delete_env(:engram, :storage_export_bucket) end)
      ExportZip.reset_storage()
      HookedStorage.install()
      down = fn _ -> {:error, {:http_error, 503, "SlowDown"}} end

      for call <- [delete: 2, delete_prefix: 2, abort_multipart_upload: 3],
          do: HookedStorage.hook(call, down)

      user = insert(:user, external_id: nil)
      zip = stored_export!(user, "exports-only")
      open = open_upload!(user, "exports-only")
      insert_export!(user, %{s3_keys: [zip], s3_upload_ids: [open]})

      assert :ok = Lifecycle.hard_delete(user, :user)
      refute Repo.get(User, user.id, skip_tenant_check: true)
      assert [_] = ExportZip.stored_keys()

      assert [job] = all_enqueued(worker: PurgeExports)
      assert {:error, _} = perform_job(PurgeExports, job.args)

      for call <- [delete: 2, delete_prefix: 2, abort_multipart_upload: 3],
          do: HookedStorage.unhook(call)

      assert :ok = perform_job(PurgeExports, job.args)
      assert ExportZip.stored_keys() == []
      assert ExportZip.open_uploads() == []
    end

    # The orphan sweep would never find it: a user who only wrote notes has no
    # `<user_id>/` prefix.
    test "exports in the attachments bucket that could not be deleted are retried too" do
      ExportZip.reset_storage()
      HookedStorage.install()
      HookedStorage.hook({:delete_prefix, 1}, fn _ -> {:error, :s3_down} end)
      user = insert(:user, external_id: nil)
      {:ok, _} = InMemory.put("exports/#{user.id}/left.zip", "zip")

      assert :ok = Lifecycle.hard_delete(user, :user)
      assert [job] = all_enqueued(worker: PurgeExports)
      HookedStorage.unhook({:delete_prefix, 1})
      assert :ok = perform_job(PurgeExports, job.args)
      assert ExportZip.stored_keys() == []
    end

    test "deletes exports and open uploads where their row says they are, whatever the bucket now" do
      ExportZip.reset_storage()
      user = insert(:user, external_id: nil)
      other = insert(:user)
      zip = stored_export!(user, "old-exports")
      theirs = stored_export!(other, "old-exports")
      insert_export!(user, %{s3_keys: [zip], s3_upload_ids: [open_upload!(user, "old-exports")]})

      assert :ok = Lifecycle.hard_delete(user, :user)
      assert ExportZip.stored_keys() == ["@old-exports/" <> theirs["key"]]
      assert ExportZip.open_uploads() == []
      assert all_enqueued(worker: PurgeExports) == []
    end

    defp insert_export!(user, attrs) do
      %Engram.Accounts.Export.Schema{}
      |> Engram.Accounts.Export.Schema.changeset(
        Map.merge(%{user_id: user.id, status: :running, reason: :user_request}, attrs)
      )
      |> Repo.insert!(skip_tenant_check: true)
    end

    defp open_upload!(user, bucket) do
      key = Engram.Storage.export_key(user.id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1, 1)
      {:ok, id} = InMemory.start_multipart(key, bucket: bucket)
      %{"key" => key, "bucket" => bucket, "upload_id" => id}
    end

    defp stored_export!(user, bucket) do
      %{"key" => key, "upload_id" => id} = open_upload!(user, bucket)
      {:ok, etag} = InMemory.upload_part(key, id, 1, "zip", bucket: bucket)
      parts = [%{part_number: 1, etag: etag}]
      {:ok, _} = InMemory.complete_multipart_upload(key, id, parts, bucket: bucket)
      %{"key" => key, "bucket" => bucket, "size_bytes" => 3}
    end

    # The orphan sweep finds departed users only by `<user_id>/`. If a version
    # blob delete fails twice, that prefix must stay so the sweep retries it.
    test "keeps the attachment prefix when the version blob delete fails" do
      user = insert(:user, external_id: nil)
      user_id = user.id
      test_pid = self()

      Application.put_env(:engram, :storage, Engram.MockStorage)

      stub(Engram.MockStorage, :delete_prefix, fn prefix ->
        send(test_pid, {:delete_prefix, prefix})
        if String.starts_with?(prefix, "revisions/"), do: {:error, :s3_down}, else: {:ok, 0}
      end)

      assert :ok = Lifecycle.hard_delete(user, :user)
      refute Repo.get(User, user_id, skip_tenant_check: true)
      anchor = "#{user_id}/"
      refute_received {:delete_prefix, ^anchor}
    end

    test "S3 prefix delete retries once on first failure, continues on second" do
      user = insert(:user, external_id: nil)
      user_id = user.id

      # Swap default InMemory for MockStorage so we can assert call counts
      # without leaking a module into the global VM namespace.
      Application.put_env(:engram, :storage, Engram.MockStorage)

      # The first prefix fails its initial call and its retry; the wipe stops
      # there (`<user_id>/` stays for the orphan sweep) and the delete goes on.
      expect(
        Engram.MockStorage,
        :delete_prefix,
        2,
        fn _prefix ->
          {:error, :s3_down}
        end
      )

      assert :ok = Lifecycle.hard_delete(user, :user)
      refute Repo.get(User, user_id, skip_tenant_check: true)
    end

    test "S3 prefix delete succeeds on retry after first failure" do
      user = insert(:user, external_id: nil)
      user_id = user.id

      Application.put_env(:engram, :storage, Engram.MockStorage)

      # First call fails, retry succeeds, per prefix: calls alternate fail/ok.
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      expect(
        Engram.MockStorage,
        :delete_prefix,
        2 * length(Engram.Storage.user_prefixes(user_id)),
        fn _prefix ->
          n = Agent.get_and_update(counter, fn s -> {s + 1, s + 1} end)
          if rem(n, 2) == 1, do: {:error, :s3_down}, else: {:ok, 0}
        end
      )

      assert :ok = Lifecycle.hard_delete(user, :user)
      refute Repo.get(User, user_id, skip_tenant_check: true)
    end

    test "idempotent: second call after Repo.delete is :ok and no-op" do
      user = insert(:user, external_id: nil)

      assert :ok = Lifecycle.hard_delete(user, :user)

      # Stale struct: second call sees no DB row, exits at re-entry guard.
      # No Paddle/Clerk expects — guard must prevent any side-effect.
      assert :ok = Lifecycle.hard_delete(user, :user)
    end

    test "passes :clerk reason through to telemetry" do
      user = insert(:user, external_id: nil)

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :account, :deleted]])

      assert :ok = Lifecycle.hard_delete(user, :clerk)

      assert_receive {[:engram, :account, :deleted], ^ref, _, %{reason: :clerk, had_sub: false}}
    end

    test "refuses to purge last active admin → {:error, :last_admin}" do
      admin = insert(:user, role: "admin", external_id: nil)
      admin_id = admin.id

      # No Paddle/Clerk/Storage expectations — guard short-circuits before
      # any cascade work. Mox verifies none are called.
      assert {:error, :last_admin} = Lifecycle.hard_delete(admin, :user)

      # User row still present — guard kicked in before Repo.delete.
      assert Repo.get(User, admin_id, skip_tenant_check: true)
    end

    test "allows admin purge when another admin remains" do
      _keep = insert(:user, role: "admin", external_id: nil)
      victim = insert(:user, role: "admin", external_id: nil)
      victim_id = victim.id

      assert :ok = Lifecycle.hard_delete(victim, :user)
      refute Repo.get(User, victim_id, skip_tenant_check: true)
    end

    test "passes :inactivity reason through to telemetry" do
      user = insert(:user, external_id: nil)

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :account, :deleted]])

      assert :ok = Lifecycle.hard_delete(user, :inactivity)

      assert_receive {[:engram, :account, :deleted], ^ref, _, %{reason: :inactivity}}
    end

    test "milestone log carries category: :lifecycle and loki_ship: true" do
      # Test env defaults the logger to :warning; raise to :info so the
      # milestone line reaches the capture handler. Restore on exit.
      prev_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: prev_level) end)

      user = insert(:user, external_id: nil)

      {result, events} = LogCapture.with_events(fn -> Lifecycle.hard_delete(user, :user) end)

      assert result == :ok

      milestone =
        Enum.find(events, fn event ->
          event.level == :info and event.meta[:category] == :lifecycle
        end)

      assert milestone, "expected an :info :lifecycle milestone log event"
      assert milestone.meta[:loki_ship] == true
    end
  end

  describe "hard_delete/2 PostHog erasure" do
    setup do
      prev_key = Application.get_env(:engram, :posthog_erasure_api_key)
      prev_project = Application.get_env(:engram, :posthog_project_id)
      prev_host = Application.get_env(:engram, :posthog_host)

      bypass = Bypass.open()
      Application.put_env(:engram, :posthog_erasure_api_key, "phx_test_key")
      Application.put_env(:engram, :posthog_project_id, "1")
      Application.put_env(:engram, :posthog_host, "http://localhost:#{bypass.port}")

      on_exit(fn ->
        if is_nil(prev_key),
          do: Application.delete_env(:engram, :posthog_erasure_api_key),
          else: Application.put_env(:engram, :posthog_erasure_api_key, prev_key)

        if is_nil(prev_project),
          do: Application.delete_env(:engram, :posthog_project_id),
          else: Application.put_env(:engram, :posthog_project_id, prev_project)

        if is_nil(prev_host),
          do: Application.delete_env(:engram, :posthog_host),
          else: Application.put_env(:engram, :posthog_host, prev_host)
      end)

      {:ok, bypass: bypass}
    end

    test "hard_delete sends the stashed delete reason once the account is gone",
         %{bypass: bypass} do
      prev_capture_key = Application.get_env(:engram, :posthog_key)
      Application.put_env(:engram, :posthog_key, "phc_test_token")
      on_exit(fn -> Application.put_env(:engram, :posthog_key, prev_capture_key) end)

      user =
        insert(:user,
          external_id: nil,
          email: "leaving@example.com",
          onboarding_profile: %{"delete_reason" => "not_using", "delete_detail" => "busy"}
        )

      Bypass.stub(bypass, "GET", "/api/projects/1/persons/", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, ~s({"results":[]}))
      end)

      parent = self()

      # account_deleted goes out too; this test is about the reason.
      Bypass.stub(bypass, "POST", "/capture/", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:posthog, Jason.decode!(body)})
        Plug.Conn.resp(conn, 200, "1")
      end)

      assert :ok = Lifecycle.hard_delete(user, :user)

      assert_receive {:posthog,
                      %{
                        "event" => "account_delete_reason",
                        "properties" => %{"reason" => "not_using"}
                      }},
                     1_000
    end

    # Erasure takes the churned user's history with it, so a person-less
    # summary of who left is all that survives. Coarse buckets only.
    test "hard_delete always sends an anonymous account_deleted summary", %{bypass: bypass} do
      prev_capture_key = Application.get_env(:engram, :posthog_key)
      Application.put_env(:engram, :posthog_key, "phc_test_token")
      on_exit(fn -> Application.put_env(:engram, :posthog_key, prev_capture_key) end)

      user =
        insert(:user,
          external_id: nil,
          email: "churn@example.com",
          created_at: DateTime.add(DateTime.utc_now(:second), -10, :day),
          onboarding_profile: %{}
        )

      insert(:subscription, user: user, tier: "pro", status: "active")
      insert(:api_key, user: user)

      Repo.insert!(%Engram.Onboarding.Action{user_id: user.id, action: "plugin_connected"},
        skip_tenant_check: true
      )

      expect(Engram.Paddle.ClientMock, :cancel_subscription, fn _, _, _ -> {:ok, %{}} end)

      Bypass.stub(bypass, "GET", "/api/projects/1/persons/", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, ~s({"results":[]}))
      end)

      parent = self()

      Bypass.stub(bypass, "POST", "/capture/", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:posthog, Jason.decode!(body)})
        Plug.Conn.resp(conn, 200, "1")
      end)

      assert :ok = Lifecycle.hard_delete(user, :user)

      assert_receive {:posthog, %{"event" => "account_deleted"} = body}, 1_000
      props = body["properties"]
      assert props["$process_person_profile"] == false
      refute body["distinct_id"] == Engram.Observability.PostHog.analytics_id(user.email)
      assert props["tenure_bucket"] == "7_30"
      assert props["plan"] == "pro"
      assert props["notes_bucket"] == "0"
      assert props["surfaces_used"] == ["api", "obsidian"]
      # With plan, tenure and notes it narrowed an anonymous row to a person.
      refute Map.has_key?(props, "ever_paid")
      assert props["trigger"] == "user"
      refute_receive {:posthog, %{"event" => "account_delete_reason"}}, 200
    end

    # The HTTP side (lookup, delete, not-found tolerance, retry) is covered by
    # Engram.Workers.PostHogErasureTest; here, only that erasure is scheduled
    # for every id, immediately and again after any in-flight person sync.
    test "hard_delete erases the analytics and legacy Clerk-id persons, twice" do
      user = insert(:user, external_id: "user_clerk_legacy", email: "legacy@example.com")
      ids = [Engram.Observability.PostHog.analytics_id(user.email), "user_clerk_legacy"]

      expect(Engram.Auth.Clerk.ApiMock, :delete_user, fn _ -> :ok end)

      assert :ok = Lifecycle.hard_delete(user, :user)

      jobs = all_enqueued(worker: Engram.Workers.PostHogErasure)
      assert Enum.map(jobs, & &1.args) == [%{"distinct_ids" => ids}, %{"distinct_ids" => ids}]

      assert Enum.any?(jobs, fn job ->
               DateTime.diff(job.scheduled_at, DateTime.utc_now(), :minute) in 9..10
             end)
    end
  end
end
