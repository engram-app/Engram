defmodule Engram.Accounts.ExportTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.Factory
  import Mox

  alias Engram.Accounts.Export
  alias Engram.Accounts.Export.Schema
  alias Engram.Repo
  alias Engram.Test.HookedStorage

  setup :verify_on_exit!

  defp as_pro(user) do
    insert(:subscription, user: user, tier: "pro", status: "active")
    user
  end

  defp insert_export!(user, status, opts \\ []) do
    inserted_at = Keyword.get(opts, :inserted_at, DateTime.utc_now())
    s3_keys = Keyword.get(opts, :s3_keys, [])

    %Schema{
      user_id: user.id,
      status: status,
      reason: :user_request,
      s3_keys: s3_keys,
      inserted_at: inserted_at,
      updated_at: inserted_at
    }
    |> Repo.insert!(skip_tenant_check: true)
  end

  defp update!(changeset), do: Repo.update!(changeset, skip_tenant_check: true)

  defp put_env(key, value) do
    prev = Application.fetch_env(:engram, key)
    Application.put_env(:engram, key, value)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:engram, key, v)
        :error -> Application.delete_env(:engram, key)
      end
    end)
  end

  describe "enabled?/0" do
    test "SaaS needs a bucket of its own, self-host does not" do
      put_env(:billing_enabled, true)
      put_env(:storage_export_bucket, nil)
      refute Export.enabled?()

      put_env(:storage_export_bucket, "exports")
      assert Export.enabled?()

      put_env(:storage_export_bucket, "")
      refute Export.enabled?()

      put_env(:billing_enabled, false)
      assert Export.enabled?()
    end
  end

  describe "fail/2" do
    test "says so when the row is gone and its archives could not be deleted" do
      HookedStorage.install()
      HookedStorage.hook({:delete_prefix, 1}, fn _ -> {:error, :s3_down} end)
      export = insert_export!(insert(:user), :running)
      Repo.delete!(export, skip_tenant_check: true)

      assert {:error, :s3_down} = Export.fail(export, "x")

      HookedStorage.unhook({:delete_prefix, 1})
      assert :ok = Export.fail(export, "x")
    end
  end

  describe "overview/1" do
    test "says whether a new one can be asked for, and when" do
      user = insert(:user) |> as_pro()
      assert %{exports: [], blocked: nil, retry_at: nil} = Export.overview(user)

      at = DateTime.add(DateTime.utc_now(), -3600, :second)
      insert_export!(user, :ready, inserted_at: at)
      assert %{exports: [_], blocked: :rate_exceeded, retry_at: retry_at} = Export.overview(user)
      assert DateTime.diff(retry_at, at, :hour) == 24

      other = insert(:user) |> as_pro()
      {:ok, _} = Export.request(other)
      assert %{blocked: :already_running} = Export.overview(other)

      free = insert(:user)
      insert_export!(free, :ready)
      assert %{blocked: :lifetime_exceeded, retry_at: nil} = Export.overview(free)
    end
  end

  describe "request/1" do
    test "inserts pending row + enqueues worker" do
      user = insert(:user)
      {:ok, export} = Export.request(user)
      assert export.status == :pending
      assert export.user_id == user.id
      assert export.reason == :user_request

      assert [%Oban.Job{args: %{"export_id" => id}}] =
               all_enqueued(worker: Engram.Workers.AccountExport)

      assert id == export.id
    end

    test "free user past lifetime cap -> :lifetime_exceeded" do
      user = insert(:user)
      _spent = insert_export!(user, :ready)

      assert {:error, :lifetime_exceeded} = Export.request(user)
    end

    test "an operator -1 override means unlimited, not a ceiling of -1" do
      # `-1` is the documented unlimited sentinel (`Billing.check_limit/3`).
      # Export decoded the resolved value with its own `normalize_cap/1`, which
      # only knew `:unlimited`, so `-1` arrived as a real cap and
      # `count >= -1` refused every export — enforcement-off inverted into
      # enforcement-always.
      user = insert(:user)
      _spent = insert_export!(user, :ready)

      Repo.insert!(
        %Engram.Billing.UserLimitOverride{
          id: Ecto.UUID.generate(),
          user_id: user.id,
          key: "account_exports_lifetime",
          value: %{"v" => -1},
          reason: "test",
          set_by: "test"
        },
        skip_tenant_check: true
      )

      assert {:ok, _export} = Export.request(user)
    end

    test "pro user inside 24h window -> :rate_exceeded" do
      user = insert(:user) |> as_pro()
      recent = DateTime.utc_now() |> DateTime.add(-1800, :second)
      _recent = insert_export!(user, :ready, inserted_at: recent)

      assert {:error, :rate_exceeded} = Export.request(user)
    end

    test "both caps set by overrides: the per-24h cap is still enforced (#481 M1)" do
      # `rate_limit_check/1` used a `cond`, so a user carrying BOTH an
      # `account_exports_lifetime` and an `account_export_rate_per_24h` override
      # only ever hit the lifetime branch; the 24h cap was silently skipped.
      user = insert(:user)
      recent = DateTime.utc_now() |> DateTime.add(-1800, :second)
      _recent = insert_export!(user, :ready, inserted_at: recent)

      for {key, v} <- [{"account_exports_lifetime", 10}, {"account_export_rate_per_24h", 1}] do
        Repo.insert!(
          %Engram.Billing.UserLimitOverride{
            id: Ecto.UUID.generate(),
            user_id: user.id,
            key: key,
            value: %{"v" => v},
            reason: "test",
            set_by: "test"
          },
          skip_tenant_check: true
        )
      end

      assert {:error, :rate_exceeded} = Export.request(user)
    end

    test "size estimate over cap -> :too_large" do
      user = insert(:user)
      vault = insert(:vault, user: user)

      insert(:attachment,
        user: user,
        vault: vault,
        size_bytes: 2_000_000_000
      )

      assert {:error, :too_large} = Export.request(user)
    end

    test "notes count towards the size through the account's own counter" do
      user = insert(:user)
      assert %{blocked: nil} = Export.overview(user)

      :ok = Engram.UsageMeters.inc_notes_count(user.id, 10_000_000)
      assert {:error, :too_large} = Export.request(user)
      assert %{blocked: :too_large} = Export.overview(user)
    end

    # It held the only export slot for the whole attempt: asked for again at
    # once, one vault would keep everyone else waiting.
    test "an export that ran out of time cannot be asked for again for a day" do
      user = insert(:user) |> as_pro()
      export = insert_export!(user, :failed, inserted_at: DateTime.utc_now())
      fail_at = fn at -> Repo.update!(Ecto.Changeset.change(export, updated_at: at)) end
      export |> Ecto.Changeset.change(error_reason: "too_large") |> Repo.update!()

      failed_at = DateTime.add(DateTime.utc_now(), -3600, :second)
      fail_at.(failed_at)
      assert {:error, :rate_exceeded} = Export.request(user)
      assert %{blocked: :rate_exceeded, retry_at: retry_at} = Export.overview(user)
      assert DateTime.diff(retry_at, failed_at, :hour) == 24

      fail_at.(DateTime.add(DateTime.utc_now(), -90_000, :second))
      assert %{blocked: nil} = Export.overview(user)
      assert {:ok, _} = Export.request(user)
    end

    test "failed exports do NOT burn lifetime quota" do
      user = insert(:user)
      _failed = insert_export!(user, :failed)

      assert {:ok, _} = Export.request(user)
    end

    test "a free user's only export survives one that gave them nothing" do
      yesterday = DateTime.add(DateTime.utc_now(), -5, :day)

      missed = insert(:user)
      insert_export!(missed, :expired, inserted_at: yesterday)
      assert {:ok, _} = Export.request(missed)

      empty = insert(:user)
      insert_export!(empty, :ready) |> Ecto.Changeset.change(size_bytes: 0) |> update!()
      assert {:ok, _} = Export.request(empty)

      used = insert(:user)

      insert_export!(used, :expired, inserted_at: yesterday)
      |> Ecto.Changeset.change(downloaded_at: DateTime.utc_now())
      |> update!()

      assert {:error, :lifetime_exceeded} = Export.request(used)
    end

    test "trashed files and trashed vaults do not count towards the size cap" do
      user = insert(:user)
      vault = insert(:vault, user: user)
      gone = insert(:vault, user: user, deleted_at: DateTime.utc_now(:second))
      insert(:attachment, user: user, vault: gone, size_bytes: 2_000_000_000)

      insert(:attachment,
        user: user,
        vault: vault,
        size_bytes: 2_000_000_000,
        deleted_at: DateTime.utc_now(:second)
      )

      assert {:ok, _} = Export.request(user)
    end

    test "switched off: refused, nothing queued" do
      put_env(:account_export, false)
      assert {:error, :disabled} = Export.request(insert(:user))
      assert all_enqueued(worker: Engram.Workers.AccountExport) == []
    end

    test "second concurrent request -> :already_running via unique index" do
      user = insert(:user) |> as_pro()
      {:ok, _} = Export.request(user)
      assert {:error, :already_running} = Export.request(user)
    end
  end

  describe "list/2" do
    test "returns most-recent first within limit" do
      user = insert(:user)
      older_ts = DateTime.utc_now() |> DateTime.add(-7200, :second)
      newer_ts = DateTime.utc_now() |> DateTime.add(-600, :second)

      older = insert_export!(user, :ready, inserted_at: older_ts)
      newer = insert_export!(user, :ready, inserted_at: newer_ts)

      [first, second] = Export.list(user, 10)
      assert first.id == newer.id
      assert second.id == older.id
    end

    test "respects limit" do
      user = insert(:user)

      for i <- 1..15 do
        insert_export!(user, :ready,
          inserted_at: DateTime.add(DateTime.utc_now(), -i * 60, :second)
        )
      end

      assert length(Export.list(user, 5)) == 5
    end

    test "scoped to caller — cross-user isolation" do
      a = insert(:user)
      b = insert(:user)
      _b_export = insert_export!(b, :ready)
      assert Export.list(a) == []
    end
  end

  describe "get/2" do
    test "returns {:ok, export} for owner" do
      user = insert(:user)
      e = insert_export!(user, :ready)
      assert {:ok, %Schema{id: id}} = Export.get(user, e.id)
      assert id == e.id
    end

    test "returns {:error, :not_found} for non-owner" do
      a = insert(:user)
      b = insert(:user)
      export = insert_export!(b, :ready)
      assert {:error, :not_found} = Export.get(a, export.id)
    end

    test "returns {:error, :not_found} for unknown id" do
      user = insert(:user)
      assert {:error, :not_found} = Export.get(user, Ecto.UUID.generate())
    end
  end

  describe "mint_download_url/2" do
    setup do
      prev_storage = Application.get_env(:engram, :storage)
      Application.put_env(:engram, :storage, Engram.MockStorage)

      on_exit(fn ->
        if is_nil(prev_storage),
          do: Application.delete_env(:engram, :storage),
          else: Application.put_env(:engram, :storage, prev_storage)
      end)

      # Default-stub callbacks unused by individual tests so existing
      # behaviour callbacks don't blow up if invoked indirectly.
      stub_with(Engram.MockStorage, Engram.Storage.InMemory)
      :ok
    end

    defp s3_key_entry(part, of, key \\ nil) do
      %{
        "key" => key || "exports/u/abc/v.part-#{part}of#{of}.zip",
        "part" => part,
        "of" => of,
        "size_bytes" => 100,
        "vault_id" => 1,
        "vault_name" => "main"
      }
    end

    test "saas → returns fresh 5-minute signed URL keyed by part" do
      user = insert(:user) |> as_pro()

      export =
        insert_export!(user, :ready,
          s3_keys: [s3_key_entry(1, 1, "exports/#{user.id}/abc/main.part-1of1.zip")]
        )

      expect(Engram.MockStorage, :selfhost?, fn -> false end)

      expect(Engram.MockStorage, :sign_url, fn key, opts ->
        assert key == "exports/#{user.id}/abc/main.part-1of1.zip"
        assert Keyword.get(opts, :ttl) == 300

        assert {"response-content-disposition", disposition} =
                 List.keyfind(opts[:query], "response-content-disposition", 0)

        assert disposition =~ ~r/^attachment; filename="engram-export-[0-9-]{10}-1\.zip"$/

        "https://signed.example/" <> key <> "?sig=abc"
      end)

      assert {:ok, %{1 => url}} = Export.mint_download_url(export, 1)
      assert is_binary(url)
      assert url =~ "main.part-1of1.zip"
      assert url =~ "sig=abc"
    end

    test "fresh URL minted per call (no caching)" do
      user = insert(:user) |> as_pro()
      export = insert_export!(user, :ready, s3_keys: [s3_key_entry(1, 1)])

      expect(Engram.MockStorage, :selfhost?, 2, fn -> false end)

      expect(Engram.MockStorage, :sign_url, 2, fn _key, _opts ->
        # Each call returns a distinct URL → proves no caching at this layer.
        "https://signed.example/x?sig=#{System.unique_integer([:positive])}"
      end)

      {:ok, %{1 => u1}} = Export.mint_download_url(export, 1)
      {:ok, %{1 => u2}} = Export.mint_download_url(export, 1)
      assert u1 != u2
    end

    test "selfhost → {:error, :selfhost_uses_stream}" do
      user = insert(:user)
      export = insert_export!(user, :ready, s3_keys: [s3_key_entry(1, 1)])

      expect(Engram.MockStorage, :selfhost?, fn -> true end)

      assert {:error, :selfhost_uses_stream} = Export.mint_download_url(export, 1)
    end

    test "{:error, :no_such_part} when part index out of range" do
      user = insert(:user)
      export = insert_export!(user, :ready, s3_keys: [s3_key_entry(1, 1)])

      expect(Engram.MockStorage, :selfhost?, fn -> false end)

      assert {:error, :no_such_part} = Export.mint_download_url(export, 5)
    end

    test "non-:ready status → {:error, :not_ready}" do
      # Fresh user per iteration — `account_exports_one_active_per_user`
      # partial unique index forbids two pending/running per user.
      for status <- [:pending, :running, :failed, :expired] do
        user = insert(:user)
        export = insert_export!(user, status, s3_keys: [s3_key_entry(1, 1)])
        # No Storage expectations — status guard fires before any adapter call.
        assert {:error, :not_ready} = Export.mint_download_url(export, 1),
               "expected :not_ready for status #{inspect(status)}"
      end
    end

    # The expiry sweep flips :ready → :expired, but it can be down (it refuses
    # when RLS is enforced with no maintenance pool). The window has to hold
    # without it.
    test ":ready past expires_at → {:error, :not_ready}" do
      user = insert(:user)
      export = insert_export!(user, :ready, s3_keys: [s3_key_entry(1, 1)])
      export = %{export | expires_at: DateTime.add(DateTime.utc_now(), -1, :second)}

      # No Storage expectations — the expiry guard fires before any adapter call.
      assert {:error, :not_ready} = Export.mint_download_url(export, 1)
    end

    test ":ready inside expires_at still mints" do
      user = insert(:user)
      export = insert_export!(user, :ready, s3_keys: [s3_key_entry(1, 1)])
      export = %{export | expires_at: DateTime.add(DateTime.utc_now(), 1, :hour)}

      expect(Engram.MockStorage, :selfhost?, fn -> false end)
      expect(Engram.MockStorage, :sign_url, fn _key, _opts -> "https://signed.example/x" end)

      assert {:ok, %{1 => "https://signed.example/x"}} = Export.mint_download_url(export, 1)
    end

    test "multi-part export: returns URL only for requested part" do
      user = insert(:user) |> as_pro()

      export =
        insert_export!(user, :ready,
          s3_keys: [
            s3_key_entry(1, 3, "exports/#{user.id}/x/v.part-1of3.zip"),
            s3_key_entry(2, 3, "exports/#{user.id}/x/v.part-2of3.zip"),
            s3_key_entry(3, 3, "exports/#{user.id}/x/v.part-3of3.zip")
          ]
        )

      expect(Engram.MockStorage, :selfhost?, fn -> false end)

      expect(Engram.MockStorage, :sign_url, fn key, _opts ->
        assert key =~ "part-2of3"
        "https://signed.example/" <> key
      end)

      assert {:ok, %{2 => url}} = Export.mint_download_url(export, 2)
      assert url =~ "part-2of3"
    end
  end
end
