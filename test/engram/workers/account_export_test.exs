defmodule Engram.Workers.AccountExportTest do
  @moduledoc """
  The export job against the in-memory store: finishing, failing, being
  interrupted and starting again. What the zip holds is
  `Engram.Accounts.Export.StreamerTest`.
  """

  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.Factory
  import Engram.Fixtures
  import Mox

  alias Engram.Accounts.Export
  alias Engram.Accounts.Export.Schema
  alias Engram.Repo
  alias Engram.Storage.InMemory
  alias Engram.Test.ExportZip
  alias Engram.Test.HookedStorage
  alias Engram.Workers.AccountExport
  alias Engram.Workers.AccountExportEmail

  defp as_pro(user) do
    insert(:subscription, user: user, tier: "pro", status: "active")
    user
  end

  setup do
    Engram.Test.ExportZip.reset_storage()
    Application.put_env(:engram, :account_export_retry_ms, 0)
    on_exit(fn -> Application.delete_env(:engram, :account_export_retry_ms) end)
    :ok
  end

  describe "perform/1 happy path" do
    test "streams a vault to S3 multipart and marks the export :ready" do
      user = insert(:user) |> as_pro()
      vault = insert(:vault, user: user)
      _note = insert(:note, user: user, vault: vault)
      _attachment = insert(:attachment, user: user, vault: vault, size_bytes: 1024)

      {:ok, export} = Export.request(user)

      assert :ok = perform_job(AccountExport, %{"export_id" => export.id})

      reloaded = Repo.reload!(export, skip_tenant_check: true)
      assert reloaded.status == :ready
      assert is_integer(reloaded.size_bytes)
      assert reloaded.size_bytes > 0
      assert reloaded.expires_at
      assert reloaded.ready_at

      assert DateTime.diff(reloaded.expires_at, reloaded.ready_at, :second) == 3 * 86_400

      # s3_keys are stored as plain maps with the documented shape
      assert is_list(reloaded.s3_keys)
      assert reloaded.s3_keys != []

      Enum.each(reloaded.s3_keys, fn entry ->
        assert is_binary(entry["key"])
        assert is_integer(entry["part"])
        assert is_integer(entry["of"])
        assert is_integer(entry["size_bytes"])
        assert is_binary(entry["vault_id"])
        # No vault name or slug: both derive from the encrypted name, and
        # this map is stored in plaintext on the export row.
        refute Map.has_key?(entry, "vault_name")
      end)

      # The S3 sink actually has the blob.
      [%{"key" => key, "size_bytes" => size}] = reloaded.s3_keys
      assert {:ok, body} = InMemory.get(key)
      assert byte_size(body) == size
    end

    test "key encodes user_id, export_id, and vault id, never a slug" do
      user = insert(:user) |> as_pro()
      vault = insert(:vault, user: user, slug: "legacy-plaintext")
      _note = insert(:note, user: user, vault: vault)

      {:ok, export} = Export.request(user)
      assert :ok = perform_job(AccountExport, %{"export_id" => export.id})

      reloaded = Repo.reload!(export, skip_tenant_check: true)

      Enum.each(reloaded.s3_keys, fn %{"key" => key} ->
        assert key == "exports/#{user.id}/#{export.id}/#{vault.id}.part-1of1.zip"
        refute String.contains?(key, "legacy-plaintext")
      end)
    end

    test "multi-vault user: one s3 key per vault" do
      user = insert(:user) |> as_pro()
      v1 = insert(:vault, user: user)
      v2 = insert(:vault, user: user)
      _ = insert(:note, user: user, vault: v1)
      _ = insert(:note, user: user, vault: v2)

      {:ok, export} = Export.request(user)
      assert :ok = perform_job(AccountExport, %{"export_id" => export.id})

      reloaded = Repo.reload!(export, skip_tenant_check: true)
      vault_ids = reloaded.s3_keys |> Enum.map(& &1["vault_id"]) |> Enum.sort()
      assert vault_ids == Enum.sort([v1.id, v2.id])
    end

    test "user with no vaults: marks :ready with empty s3_keys" do
      user = insert(:user) |> as_pro()
      {:ok, export} = Export.request(user)

      assert :ok = perform_job(AccountExport, %{"export_id" => export.id})

      reloaded = Repo.reload!(export, skip_tenant_check: true)
      assert reloaded.status == :ready
      assert reloaded.s3_keys == []
      assert reloaded.size_bytes == 0
    end

    test "missing export row: noop, does not crash" do
      assert :ok =
               perform_job(AccountExport, %{"export_id" => "00000000-0000-0000-0000-000999999999"})
    end
  end

  describe "perform/1 status transitions" do
    test "pending → running → ready" do
      user = insert(:user) |> as_pro()
      _vault = insert(:vault, user: user)

      {:ok, export} = Export.request(user)
      assert export.status == :pending

      assert :ok = perform_job(AccountExport, %{"export_id" => export.id})

      assert %Schema{status: :ready} = Repo.reload!(export, skip_tenant_check: true)
    end
  end

  describe "perform/1 interrupted" do
    setup do
      {:ok, user} = user_with_dek_fixture()
      as_pro(user)
      [v1, v2] = Enum.sort_by([insert_vault!(user, "A"), insert_vault!(user, "B")], & &1.id)
      insert_note!(user, v1, %{path: "one.md", content: "one"})
      insert_note!(user, v2, %{path: "two.md", content: "two"})
      {:ok, export} = Export.request(user)
      HookedStorage.install()
      %{user: user, v1: v1, v2: v2, export: export}
    end

    defp run(export, opts \\ []),
      do:
        perform_job(AccountExport, %{"export_id" => export.id, "user_id" => export.user_id}, opts)

    defp row(export), do: Repo.get(Schema, export.id, skip_tenant_check: true)

    test "killed mid-upload: the next attempt drops that upload, keeps the finished zip", ctx do
      # A kill runs no cleanup: rebuild the state it leaves, one vault done and
      # an upload open for the second.
      parts = :counters.new(1, [])

      HookedStorage.hook({:upload_part, 4}, fn _ ->
        :counters.add(parts, 1, 1)
        if :counters.get(parts, 1) == 2, do: exit(:killed), else: :pass
      end)

      assert_raise Oban.CrashError, fn -> run(ctx.export) end

      assert %{status: :running, s3_keys: [first], s3_upload_ids: [upload]} = row(ctx.export)
      assert first["vault_id"] == ctx.v1.id
      assert InMemory.multipart_open?(upload["key"])

      parent = self()

      HookedStorage.hook({:upload_part, 4}, fn [key | _] ->
        send(parent, {:sent, key})
        :pass
      end)

      assert :ok = run(ctx.export, attempt: 2)

      assert %{status: :ready, s3_keys: [^first, second], s3_upload_ids: []} = row(ctx.export)
      assert second["part"] == 2
      assert ExportZip.files(second) == %{"two.md" => "two"}
      assert ExportZip.open_uploads() == []
      # The first vault was not written again.
      first_key = first["key"]
      refute_received {:sent, ^first_key}
    end

    test "a failed attempt keeps the export running, the last one fails it and cleans up", ctx do
      v2 = ctx.v2.id

      HookedStorage.hook({:upload_part, 4}, fn [key | _] ->
        if key =~ v2, do: {:error, {:http_error, 503, "https://bucket/#{key}?sig=1"}}, else: :pass
      end)

      assert {:error, reason} = run(ctx.export, attempt: 1, max_attempts: 2)
      refute inspect(reason) =~ "exports/"
      assert %{status: :running, s3_keys: [_]} = row(ctx.export)

      assert {:error, _} = run(ctx.export, attempt: 2, max_attempts: 2)
      failed = row(ctx.export)
      assert %{status: :failed, s3_keys: [], s3_upload_ids: []} = failed
      refute failed.error_reason =~ "exports/"
      assert ExportZip.stored_keys() == []
      assert ExportZip.open_uploads() == []
      assert all_enqueued(worker: AccountExportEmail) == []

      # It cost the user nothing.
      assert {:ok, _} = Export.request(ctx.user)
    end

    test "account deleted while it runs: stops, keeps nothing, sends nothing", ctx do
      user = ctx.user

      HookedStorage.hook({:complete_multipart_upload, 3}, fn _ ->
        user
        |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
        |> Repo.update!(skip_tenant_check: true)

        :pass
      end)

      assert :ok = run(ctx.export)
      assert Repo.reload!(user, skip_tenant_check: true).deleted_at
      assert ExportZip.stored_keys() == []
      assert ExportZip.open_uploads() == []
      assert all_enqueued(worker: AccountExportEmail) == []
      refute row(ctx.export).status == :ready
    end

    test "row gone with its account: what a killed attempt stored is deleted", ctx do
      {:ok, _} =
        InMemory.put(Engram.Storage.export_key(ctx.user.id, ctx.export.id, ctx.v1.id, 1, 1), "z")

      Repo.delete!(ctx.export, skip_tenant_check: true)
      assert :ok = run(ctx.export)
      assert ExportZip.stored_keys() == []
    end

    test "switched off while queued: failed, quota untouched", ctx do
      Application.put_env(:engram, :account_export, false)
      on_exit(fn -> Application.put_env(:engram, :account_export, true) end)

      assert {:cancel, :disabled} = run(ctx.export)
      assert %{status: :failed, s3_keys: []} = row(ctx.export)

      Application.put_env(:engram, :account_export, true)
      assert {:ok, _} = Export.request(ctx.user)
    end

    test "run again after it finished: nothing changes", ctx do
      assert :ok = run(ctx.export)
      done = row(ctx.export)
      assert :ok = run(ctx.export, attempt: 2)
      assert row(ctx.export) == done
      assert [_one] = all_enqueued(worker: AccountExportEmail)
    end
  end

  describe "the ready email" do
    setup :verify_on_exit!

    setup do
      prev = Application.get_env(:engram, :email_provider)
      Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:engram, :email_provider, prev),
          else: Application.delete_env(:engram, :email_provider)
      end)

      {:ok, user} = user_with_dek_fixture()
      insert_note!(user, insert_vault!(user, "Secret name"), %{path: "Hidden.md", content: "x"})
      {:ok, export} = Export.request(user)
      args = %{"export_id" => export.id, "user_id" => user.id}
      :ok = perform_job(AccountExport, args)
      %{user: user, export: export, args: args}
    end

    test "links to Settings and holds no storage URL, key or name", ctx do
      assert [%{args: args}] = all_enqueued(worker: AccountExportEmail)
      assert args == ctx.args
      to = ctx.user.email
      export_id = ctx.export.id

      expect(Engram.Email.ProviderMock, :send, fn ^to, subject, html, opts ->
        assert html =~ "/#settings/account"
        assert opts[:idempotency_key] == "account-export-#{export_id}"

        for leak <- ["exports/", ".zip", export_id, "Hidden", "Secret name", "X-Amz"],
            do: refute(subject <> html =~ leak, leak)

        {:ok, %{id: "1"}}
      end)

      assert :ok = perform_job(AccountExportEmail, args)
    end

    test "not sent (no provider call) once the export expired or the account is deleted", ctx do
      ctx.export
      |> Repo.reload!(skip_tenant_check: true)
      |> Ecto.Changeset.change(status: :expired)
      |> Repo.update!(skip_tenant_check: true)

      assert :ok = perform_job(AccountExportEmail, ctx.args)

      assert :ok =
               perform_job(AccountExportEmail, %{ctx.args | "user_id" => Ecto.UUID.generate()})
    end

    test "an empty export sends none" do
      user = insert(:user)
      {:ok, export} = Export.request(user)
      :ok = perform_job(AccountExport, %{"export_id" => export.id, "user_id" => user.id})
      refute Enum.any?(all_enqueued(worker: AccountExportEmail), &(&1.args["user_id"] == user.id))
    end
  end
end
