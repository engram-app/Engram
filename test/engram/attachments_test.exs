defmodule Engram.AttachmentsTest do
  use Engram.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Mox

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Crypto
  alias Engram.Storage.InMemory

  @path "photos/test.png"
  @valid_content Base.encode64("test image content")

  setup :verify_on_exit!

  setup do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)

    user = insert(:user)
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put_attachment(user, vault, path) do
    Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts -> :ok end)

    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("x")
      })

    att
  end

  defp live_paths(user, vault) do
    {:ok, metas} = Attachments.list_attachments(user, vault)
    metas |> Enum.map(& &1.path) |> Enum.sort()
  end

  describe "executable blocklist enforcement at the context boundary" do
    # The gate used to be enforced only in AttachmentsController — any
    # non-HTTP caller (MCP tool, Oban job, console) bypassed it entirely.
    test "rejects a blocklisted extension whatever the claimed MIME", %{
      user: user,
      vault: vault
    } do
      assert {:error, {:extension_not_allowed, ".exe"}} =
               Attachments.upsert_attachment(user, vault, %{
                 "path" => "tools/evil.exe",
                 "content_base64" => @valid_content,
                 "mime_type" => "image/png"
               })
    end

    test "rejects a blocked extension hidden behind trailing dots or spaces", %{
      user: user,
      vault: vault
    } do
      for path <- ["evil.exe.", "evil.exe ", "evil.exe. .", "EVIL.EXE."] do
        assert {:error, {:extension_not_allowed, ".exe"}} =
                 Attachments.upsert_attachment(user, vault, %{
                   "path" => path,
                   "content_base64" => @valid_content
                 }),
               inspect(path)
      end
    end

    test "rejects a header-illegal mime_type", %{user: user, vault: vault} do
      assert {:error, :invalid_mime} =
               Attachments.upsert_attachment(user, vault, %{
                 "path" => "data/blob.txt",
                 "content_base64" => @valid_content,
                 "mime_type" => "text/plain\r\nx: y"
               })
    end
  end

  describe "batch_delete/3 size cap" do
    test "rejects more than 500 paths per batch", %{user: user, vault: vault} do
      paths = for i <- 1..501, do: "bulk/file-#{i}.png"

      assert {:error, :batch_too_large} = Attachments.batch_delete(user, vault, paths)
    end
  end

  describe "concurrent upsert race (T3-audit H1)" do
    # T3-audit H1 — pre-fix, two concurrent upserts to the same path could
    # race: each reads "no existing row," allocates a fresh att_id, encrypts
    # blob with AAD bound to its own id, and PUTs to the same S3 key (last
    # writer wins). The DB row that survives the unique-path_hmac constraint
    # may have an id that doesn't match the AAD baked into the blob → next
    # GET decrypt fails with `:decrypt_failed`. Fix: serialize same-path
    # upserts via `pg_advisory_xact_lock` keyed on (user_id, path_hmac).
    test "upsert_attachment/3 takes the advisory lock inside the transaction that writes the row",
         %{user: user, vault: vault} do
      # Real cross-connection concurrency is untestable under the sandbox, so
      # assert the executed statements instead: the lock and the row write
      # must share one transaction, or the lock does not serialize the write
      # and does not auto-release on commit/rollback.
      Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts -> :ok end)

      {{:ok, _}, queries} =
        Engram.QueryRecorder.record(fn ->
          Attachments.upsert_attachment(user, vault, %{
            "path" => @path,
            "content_base64" => @valid_content
          })
        end)

      locked =
        queries
        |> Engram.QueryRecorder.transactions()
        |> Enum.filter(fn txn -> Enum.any?(txn, &(&1 =~ "pg_advisory_xact_lock")) end)

      assert [txn] = locked,
             "expected exactly one transaction holding the per-path advisory lock " <>
               "(T3-audit H1)\n" <> Engram.QueryRecorder.format(queries)

      assert Enum.any?(txn, &(&1 =~ ~r/^INSERT INTO "attachments"|^UPDATE "attachments"/)),
             "the attachment row write must run inside the locked transaction"
    end
  end

  describe "storage failure surfacing" do
    test "logs the underlying storage reason when the S3 PUT fails", %{
      user: user,
      vault: vault
    } do
      # A storage PUT failure (e.g. SignatureDoesNotMatch on a misconfigured
      # MinIO secret) becomes a 502 to the client. Without a log line the
      # operator has no way to tell why — the reason must hit the server log.
      expect(Engram.MockStorage, :put, fn _key, _binary, _opts ->
        {:error, {:http_error, 403, "SignatureDoesNotMatch"}}
      end)

      log =
        capture_log(fn ->
          assert {:error, {:storage, _reason}} =
                   Attachments.upsert_attachment(user, vault, %{
                     "path" => @path,
                     "content_base64" => @valid_content
                   })
        end)

      assert log =~ "attachment storage"
      assert log =~ "SignatureDoesNotMatch"
    end
  end

  describe "own-write retry blob probe" do
    # A retry whose identical first attempt committed while the retry was in
    # flight keeps that row only once its blob is confirmed present. The probe
    # is S3 I/O, so it must run with no transaction, no pool connection and no
    # vault SeqGate held: other writes to the vault proceed while it is slow.
    test "runs outside the transaction and the vault gate", %{user: user, vault: vault} do
      stub_with(Engram.MockStorage, InMemory)
      test_pid = self()
      first_done = :counters.new(1, [])
      v2 = %{"path" => @path, "content_base64" => Base.encode64("v2 bytes")}

      {:ok, _v1} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => Base.encode64("v1 bytes")
        })

      stub(Engram.MockStorage, :put, fn key, bin, opts ->
        if :counters.get(first_done, 1) == 0 do
          :counters.add(first_done, 1, 1)
          {:ok, first} = Attachments.upsert_attachment(user, vault, v2)
          send(test_pid, {:first, first})
        end

        InMemory.put(key, bin, opts)
      end)

      stub(Engram.MockStorage, :get_range, fn key, offset, len ->
        send(test_pid, {:probing, self(), Engram.Repo.in_transaction?()})

        receive do
          :go -> :ok
        after
          5_000 -> :ok
        end

        InMemory.get_range(key, offset, len)
      end)

      retry = Task.async(fn -> Attachments.upsert_attachment(user, vault, v2) end)
      assert_receive {:first, first}, 5_000
      assert_receive {:probing, prober, false}, 5_000

      # While the probe is blocked, another write to the same vault lands.
      other =
        Task.async(fn ->
          Attachments.upsert_attachment(user, vault, %{
            "path" => "photos/other.png",
            "content_base64" => Base.encode64("other")
          })
        end)

      assert {:ok, {:ok, _}} = Task.yield(other, 2_000)

      send(prober, :go)
      assert {:ok, att} = Task.await(retry)
      assert att.storage_key == first.storage_key
      row = Repo.get!(Attachment, first.id, skip_tenant_check: true)
      assert row.version == first.version
      assert row.updated_at == first.updated_at
    end
  end

  describe "upsert_attachment/3 transaction shape" do
    test "S3 PUT runs outside the row transaction on the common path", %{
      user: user,
      vault: vault
    } do
      # A slow S3 PUT inside the transaction holds a pool connection (and
      # the per-path advisory lock) for the whole upload — ~10 concurrent
      # uploads can starve the entire API of DB connections.
      test_pid = self()

      expect(Engram.MockStorage, :put, fn _key, _binary, _opts ->
        send(test_pid, {:put_in_txn, Engram.Repo.in_transaction?()})
        :ok
      end)

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => @valid_content
        })

      assert_received {:put_in_txn, false}
    end

    test "raced first-upload converges: blob AAD re-bound to the surviving row id", %{
      user: user,
      vault: vault
    } do
      # With the PUT outside the lock, two concurrent first-uploads can
      # encrypt under different att_ids. The locked re-read must detect
      # that the surviving row id differs from the AAD baked into the
      # uploaded blob and re-encrypt + re-PUT (T3-audit H1 invariant:
      # surviving blob AAD == surviving row id) AFTER rolling back, so the
      # re-PUT never runs under the vault lock either.
      test_pid = self()
      {:ok, user} = Crypto.ensure_user_dek(user)
      {:ok, filter_key} = Crypto.dek_filter_key(user)
      path_hmac = Crypto.hmac_field(filter_key, @path)
      competing_id = Ecto.UUID.generate()

      {:ok, raced} = Agent.start_link(fn -> false end)

      stub(Engram.MockStorage, :get, &InMemory.get/1)
      stub(Engram.MockStorage, :get_range, &InMemory.get_range/3)

      # One PUT: the file key's wrap binds the row id and is redone for the
      # surviving id; the segments bind the upload id and are not re-sealed.
      expect(Engram.MockStorage, :put, 1, fn key, binary, opts ->
        # First PUT happens in the pre-lock window — simulate a concurrent
        # upsert winning the lock first by inserting the surviving row now.
        unless Agent.get_and_update(raced, &{&1, true}) do
          insert(:attachment,
            id: competing_id,
            user: user,
            vault: vault,
            path_hmac: path_hmac
          )
        end

        send(test_pid, {:put_in_txn, Engram.Repo.in_transaction?()})
        InMemory.put(key, binary, opts)
      end)

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => @valid_content
        })

      # The pre-existing row won; our upload updated it rather than
      # inserting a duplicate path.
      assert att.id == competing_id

      # End-to-end proof the blob decrypts under the surviving id.
      {:ok, fetched} = Engram.Fixtures.get_attachment(user, vault, @path)
      assert fetched.content == Base.decode64!(@valid_content)

      assert_received {:put_in_txn, false}
    end
  end

  describe "upsert_attachment/3 lock order" do
    setup do
      stub(Engram.MockStorage, :put, fn _key, _binary, _opts -> :ok end)
      :ok
    end

    defp upload_queries(user, vault) do
      {{:ok, _}, queries} =
        Engram.QueryRecorder.record(fn ->
          Attachments.upsert_attachment(user, vault, %{
            "path" => @path,
            "content_base64" => @valid_content
          })
        end)

      me = self()
      for %{sql: q, pid: ^me} <- queries, do: q
    end

    # An account delete deletes the vault rows, then the users row. An upload
    # that share-locked the users row and then waited on the vault row was
    # the other half of a 40P01 cycle (#2339's order).
    test "locks the vault row before the users row", %{user: user, vault: vault} do
      queries = upload_queries(user, vault)
      vault_at = Enum.find_index(queries, &(&1 =~ ~r/FROM vaults .*FOR NO KEY UPDATE/))
      users_at = Enum.find_index(queries, &(&1 =~ ~r/FROM "users".*FOR SHARE/s))

      assert vault_at && users_at, inspect(queries, pretty: true)
      assert vault_at < users_at
    end

    test "an unlimited plan takes no per-user quota lock", %{user: user, vault: vault} do
      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => -1})
      refute Enum.any?(upload_queries(user, vault), &(&1 =~ "hashtextextended"))
    end

    # The user-wide usage SUM is serialized by the quota lock; run under the
    # vault row lock it stalled every writer of the vault for its duration.
    test "a capped plan sums usage before taking the vault row lock", %{user: user, vault: vault} do
      insert(:user_limit_override,
        user: user,
        key: "attachment_bytes_cap",
        value: %{"v" => 100_000_000}
      )

      # From the locked transaction on (the pre-lock window sums once too).
      queries =
        user
        |> upload_queries(vault)
        |> Enum.drop_while(&(not (&1 =~ "pg_advisory_xact_lock")))

      sum_at = Enum.find_index(queries, &(&1 =~ ~r/sum\(.*FROM "attachments"/is))
      vault_at = Enum.find_index(queries, &(&1 =~ ~r/FROM vaults .*FOR NO KEY UPDATE/))

      assert sum_at && vault_at, inspect(queries, pretty: true)
      assert sum_at < vault_at
    end

    # The quota advisory lock runs outside any tenant leg: a request lock bound
    # reached there must still shed (429), not surface a raw 55P03 (500).
    test "a quota-lock wait past the request bound sheds as 429", %{user: user, vault: vault} do
      insert(:user_limit_override,
        user: user,
        key: "attachment_bytes_cap",
        value: %{"v" => 100_000_000}
      )

      # The shed upload deletes its fresh blob (deleting_blob_on_raise/4).
      stub(Engram.MockStorage, :delete, fn _key -> :ok end)
      {:ok, holder} = Postgrex.start_link(Engram.Application.repo_connection_opts())

      Postgrex.query!(holder, "SELECT pg_advisory_lock(hashtextextended($1, 0))", [
        Attachments.quota_lock_id(user.id)
      ])

      try do
        :ok = Engram.Repo.put_db_bounds(%{statement: 5_000, lock: 50, class: :write})

        error =
          assert_raise Engram.Repo.ShedError, fn ->
            Attachments.upsert_attachment(user, vault, %{
              "path" => @path,
              "content_base64" => @valid_content
            })
          end

        assert error.code == :lock_not_available
      after
        Engram.Repo.put_db_bounds(nil)
        GenServer.stop(holder)
      end
    end

    test "a capped plan still serializes on the quota lock", %{user: user, vault: vault} do
      insert(:user_limit_override,
        user: user,
        key: "attachment_bytes_cap",
        value: %{"v" => 100_000_000}
      )

      assert Enum.any?(upload_queries(user, vault), &(&1 =~ "hashtextextended"))
    end
  end

  # The usage SUM ran on every pre-check AND under the quota lock: 203k sums
  # in 5 days on prod (pss), two or three per upload. Only the locked one is
  # authoritative; a pre-check may answer :ok from the last usage this node
  # saw, never refuse from it.
  describe "upsert_attachment/3 usage sums" do
    setup %{user: user} do
      insert(:user_limit_override,
        user: user,
        key: "attachment_bytes_cap",
        value: %{"v" => 1_000}
      )

      Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts -> :ok end)
      Mox.stub(Engram.MockStorage, :delete, fn _key -> :ok end)
      Engram.Cache.evict_local(:storage_usage, user.id)
      :ok
    end

    defp upload_sums(user, vault, path, bytes) do
      {result, queries} =
        Engram.QueryRecorder.record(fn ->
          Attachments.upsert_attachment(user, vault, %{
            "path" => path,
            "content_base64" => Base.encode64(bytes)
          })
        end)

      me = self()
      sums = for %{sql: q, pid: ^me} <- queries, q =~ ~r/sum\(.*FROM "attachments"/is, do: q
      {result, length(sums)}
    end

    test "a second upload sums usage once, under the quota lock", %{user: user, vault: vault} do
      {{:ok, _}, _} = upload_sums(user, vault, "a.png", "aaaa")
      assert {{:ok, _}, 1} = upload_sums(user, vault, "b.png", "bbbb")
    end

    test "the pre-check never refuses from a stale usage", %{user: user, vault: vault} do
      # As if this node last saw the account full (a delete since then).
      Engram.Cache.put(:storage_usage, user.id, 1_000)
      assert {{:ok, _}, 2} = upload_sums(user, vault, "c.png", "cccc")
    end

    # A smaller replacement caches `current - prior + new`, below real usage
    # if it rolls back (and an upload session start commits nothing): the
    # cached value must never drop below the usage just summed.
    test "a smaller replacement never caches usage below the sum", %{user: user, vault: vault} do
      {{:ok, big}, _} = upload_sums(user, vault, "f.png", String.duplicate("f", 600))
      :ok = Attachments.validate_storage_cap(user, big, 100)
      assert {:ok, used} = Engram.Cache.get(:storage_usage, user.id)
      assert used >= 600
    end

    test "an upload over the cap is still refused", %{user: user, vault: vault} do
      {{:ok, _}, _} = upload_sums(user, vault, "d.png", "dddd")

      assert {{:error, {:storage_cap_reached, _, 1_000}}, _} =
               upload_sums(user, vault, "e.png", String.duplicate("e", 1_000))
    end
  end

  # A client that re-sends bytes the server already has must not cost a
  # re-encrypt, an S3 PUT, or a row write. On 2026-08-21 one looping Obsidian
  # client re-uploaded the same 667 attachments for 90 minutes and held prod at
  # ~30% CPU on a 0.5-vCPU task; every request was individually legal and no
  # rate limit came close to firing (the loop ran at ~1 req/s against a 30 rps
  # cap). `content_hash` is already computed and stored on every write — this
  # makes the write path consult it.
  describe "upsert_attachment/3 — identical-content short-circuit" do
    # The short-circuit probes the blob first (#2159): present = no write.
    setup do
      Mox.stub(Engram.MockStorage, :get_range, fn _key, 0, 1 -> {:ok, <<0>>} end)
      :ok
    end

    test "re-uploading identical bytes does not touch storage again", %{
      user: user,
      vault: vault
    } do
      # Exactly ONE put across two upserts. Mox fails the test if a second
      # arrives, which is the whole assertion.
      expect(Engram.MockStorage, :put, 1, fn _key, _binary, _opts -> :ok end)

      params = %{"path" => @path, "content_base64" => @valid_content}

      assert {:ok, first} = Attachments.upsert_attachment(user, vault, params)
      assert {:ok, second} = Attachments.upsert_attachment(user, vault, params)

      assert second.id == first.id
      assert second.content_hash == first.content_hash
    end

    test "the short-circuit does not bump the row (no spurious sync fan-out)", %{
      user: user,
      vault: vault
    } do
      expect(Engram.MockStorage, :put, 1, fn _key, _binary, _opts -> :ok end)
      params = %{"path" => @path, "content_base64" => @valid_content}

      {:ok, first} = Attachments.upsert_attachment(user, vault, params)
      {:ok, second} = Attachments.upsert_attachment(user, vault, params)

      # A bumped seq is a change event every other device would chase. The
      # loop was writing ~1/s; without this the fan-out is the second bill.
      assert second.seq == first.seq
      assert second.updated_at == first.updated_at
    end

    # #2159: the client's matching local copy is the only source left on a
    # backend with no versions (self-host, Database adapter), so an identical
    # upload onto a live row whose blob is gone must write it back.
    test "an identical upload heals a live row whose blob is missing, once", %{
      user: user,
      vault: vault
    } do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)
      params = %{"path" => @path, "content_base64" => @valid_content}

      {:ok, first} = Attachments.upsert_attachment(user, vault, params)
      :ok = Engram.Storage.InMemory.delete(first.storage_key)

      assert {:error, {:storage, :blob_missing}} =
               Engram.Fixtures.get_attachment(user, vault, @path)

      # config/test.exs sets :warning; this module is async: false.
      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      log =
        capture_log([level: :info], fn ->
          assert {:ok, _} = Attachments.upsert_attachment(user, vault, params)
        end)

      Logger.configure(level: previous_level)
      assert log =~ "attachment blob healed from client"
      assert {:ok, healed} = Engram.Fixtures.get_attachment(user, vault, @path)
      assert healed.content == Base.decode64!(@valid_content)

      # Present again, so the next identical upload writes nothing.
      test_pid = self()

      Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts ->
        send(test_pid, :put)
        :ok
      end)

      assert {:ok, _} = Attachments.upsert_attachment(user, vault, params)
      refute_received :put
    end

    # A storage error is "unknown", not "missing": the bytes are in hand, so
    # the upload writes them again (safe, idempotent) and the request
    # succeeds, rather than crashing on the error or logging a heal that may
    # not have been needed (#2233).
    test "an identical upload during a storage error rewrites the bytes and succeeds", %{
      user: user,
      vault: vault
    } do
      test_pid = self()
      params = %{"path" => @path, "content_base64" => @valid_content}
      expect(Engram.MockStorage, :put, 1, fn _key, _binary, _opts -> :ok end)
      {:ok, _first} = Attachments.upsert_attachment(user, vault, params)

      Mox.stub(Engram.MockStorage, :get_range, fn _key, _, _ -> {:error, :timeout} end)
      Mox.stub(Engram.MockStorage, :delete, fn _key -> :ok end)

      Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts ->
        send(test_pid, :put)
        :ok
      end)

      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      log =
        capture_log([level: :info], fn ->
          assert {:ok, _} = Attachments.upsert_attachment(user, vault, params)
        end)

      Logger.configure(level: previous_level)
      assert_received :put
      refute log =~ "attachment blob healed from client"
    end

    test "different bytes at the same path still write", %{user: user, vault: vault} do
      expect(Engram.MockStorage, :put, 2, fn _key, _binary, _opts -> :ok end)

      # The overwrite moves the row to a fresh key and releases the old blob.
      expect(Engram.MockStorage, :delete, fn key ->
        send(self(), {:deleted, key})
        :ok
      end)

      {:ok, first} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => @valid_content
        })

      {:ok, second} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => Base.encode64("genuinely different bytes")
        })

      assert second.id == first.id
      refute second.content_hash == first.content_hash
      assert second.size_bytes == byte_size("genuinely different bytes")
      assert_received {:deleted, key} when key == first.storage_key
    end

    test "a corrected mime_type still lands even when the bytes are identical", %{
      user: user,
      vault: vault
    } do
      # Re-uploading identical bytes with a corrected type is how a
      # mis-detected MIME gets fixed. Gating the short-circuit on content
      # ALONE silently swallowed the correction and answered 200 with the old
      # type — found by adversarially reviewing the short-circuit, not by any
      # existing test.
      b64 = Base.encode64("PNGDATA")
      expect(Engram.MockStorage, :put, 2, fn _key, _binary, _opts -> :ok end)

      # The overwrite moves the row to a fresh key and releases the old blob.
      expect(Engram.MockStorage, :delete, fn key ->
        send(self(), {:deleted, key})
        :ok
      end)

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/a.png",
          "content_base64" => b64,
          "mime_type" => "image/jpeg"
        })

      {:ok, corrected} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/a.png",
          "content_base64" => b64,
          "mime_type" => "image/png"
        })

      assert corrected.mime_type == "image/png"
    end

    test "delete then re-upload identical bytes resurrects the attachment", %{
      user: user,
      vault: vault
    } do
      # `fetch_existing` is `scoped_live`, so a tombstoned row is invisible to
      # the short-circuit and resurrection takes the full write path. Pinned
      # because "identical bytes are a no-op" is exactly the reasoning that
      # would break it.
      stub(Engram.MockStorage, :put, fn _key, _binary, _opts -> :ok end)
      stub(Engram.MockStorage, :delete, fn _key -> :ok end)
      params = %{"path" => @path, "content_base64" => @valid_content}

      {:ok, _} = Attachments.upsert_attachment(user, vault, params)
      :ok = Attachments.delete_attachment(user, vault, @path)
      {:ok, _} = Attachments.upsert_attachment(user, vault, params)

      assert @path in live_paths(user, vault)
    end

    test "identical bytes at a DIFFERENT path still write", %{user: user, vault: vault} do
      # The short-circuit keys on (path, hash) — matching content under a new
      # path is a new attachment, not a no-op.
      expect(Engram.MockStorage, :put, 2, fn _key, _binary, _opts -> :ok end)

      {:ok, a} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => @valid_content
        })

      {:ok, b} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "photos/copy.png",
          "content_base64" => @valid_content
        })

      refute b.id == a.id
      assert b.path == "photos/copy.png"
    end
  end

  describe "upsert_attachment/3" do
    test "creates attachment with vault_id scoped correctly", %{user: user, vault: vault} do
      expect(Engram.MockStorage, :put, fn _key, _binary, _opts -> :ok end)

      assert {:ok, att} =
               Attachments.upsert_attachment(user, vault, %{
                 "path" => @path,
                 "content_base64" => @valid_content
               })

      assert att.path == @path
      assert att.user_id == user.id
      assert att.vault_id == vault.id
      assert att.size_bytes == byte_size("test image content")
    end

    test "rejects attachment over per-plan max_file_bytes (§G)",
         %{user: user, vault: vault} do
      Engram.Factory.insert(:user_limit_override,
        user: user,
        key: "max_file_bytes",
        value: %{"v" => 1_048_576}
      )

      oversized = Base.encode64(:binary.copy("x", 1_048_576 + 1))

      assert {:error, {:too_large, 1_048_576}} =
               Attachments.upsert_attachment(user, vault, %{
                 "path" => @path,
                 "content_base64" => oversized
               })
    end

    test "a negative max_file_bytes override means unlimited, not reject-everything",
         %{user: user, vault: vault} do
      expect(Engram.MockStorage, :put, fn _key, _binary, _opts -> :ok end)

      # -1 is the codebase-wide "unlimited" sentinel (check_limit/3,
      # normalize_capability/2). Read as a literal ceiling it rejects every
      # upload, and the client's own pre-gate still passes because plan_state
      # serializes negatives to nil — so the rejection looks like a server bug.
      Engram.Factory.insert(:user_limit_override,
        user: user,
        key: "max_file_bytes",
        value: %{"v" => -1}
      )

      assert {:ok, _att} =
               Attachments.upsert_attachment(user, vault, %{
                 "path" => @path,
                 "content_base64" => Base.encode64(:binary.copy("x", 4_000_000))
               })
    end

    test "a negative attachment_bytes_cap override means unlimited, not reject-everything",
         %{user: user, vault: vault} do
      expect(Engram.MockStorage, :put, fn _key, _binary, _opts -> :ok end)

      Engram.Factory.insert(:user_limit_override,
        user: user,
        key: "attachment_bytes_cap",
        value: %{"v" => -1}
      )

      assert {:ok, _att} =
               Attachments.upsert_attachment(user, vault, %{
                 "path" => @path,
                 "content_base64" => @valid_content
               })
    end

    test "returns error for invalid base64 content", %{user: user, vault: vault} do
      assert {:error, :invalid_base64} =
               Attachments.upsert_attachment(user, vault, %{
                 "path" => @path,
                 "content_base64" => "not valid base64!!!"
               })
    end

    test "returns error when content_base64 is missing", %{user: user, vault: vault} do
      assert {:error, :missing_content} =
               Attachments.upsert_attachment(user, vault, %{"path" => @path})
    end

    test "updates existing attachment at same path", %{user: user, vault: vault} do
      expect(Engram.MockStorage, :put, 2, fn _key, _binary, _opts -> :ok end)

      # The overwrite moves the row to a fresh key and releases the old blob.
      expect(Engram.MockStorage, :delete, fn key ->
        send(self(), {:deleted, key})
        :ok
      end)

      {:ok, v1} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => Base.encode64("original content")
        })

      {:ok, v2} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => @path,
          "content_base64" => Base.encode64("updated content")
        })

      # Same DB row id — it's an update, not a new insert
      assert v1.id == v2.id
      assert v2.size_bytes == byte_size("updated content")
      refute v2.storage_key == v1.storage_key
      assert_received {:deleted, key} when key == v1.storage_key
    end

    test "vault isolation — attachment in vault A not visible from vault B", %{user: user} do
      vault_a = insert(:vault, user: user)
      vault_b = insert(:vault, user: user)

      expect(Engram.MockStorage, :put, fn _key, _binary, _opts -> :ok end)

      {:ok, _att} =
        Attachments.upsert_attachment(user, vault_a, %{
          "path" => @path,
          "content_base64" => @valid_content
        })

      # vault_b has no attachment at this path — MockStorage get would only be called if found
      assert {:ok, nil} = Engram.Fixtures.get_attachment(user, vault_b, @path)
    end

    test "Phase B dual-write — populates path_hmac/ciphertext/nonce", %{user: user, vault: vault} do
      expect(Engram.MockStorage, :put, fn _key, _binary, _opts -> :ok end)

      # Ensure user has DEK before calling upsert_attachment
      user = user |> Engram.Repo.reload!()
      {:ok, _} = Crypto.ensure_user_dek(user)
      user = user |> Engram.Repo.reload!()

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "photos/test.png",
          "content_base64" => Base.encode64("img bytes")
        })

      {:ok, filter_key} = Crypto.dek_filter_key(user)
      expected_hmac = Crypto.hmac_field(filter_key, "photos/test.png")

      assert att.path_hmac == expected_hmac
      assert is_binary(att.path_ciphertext)
      assert byte_size(att.path_nonce) == 12
      assert att.path == "photos/test.png", "dual-write keeps plaintext path until B.3"
    end
  end

  describe "changeset validations" do
    setup %{user: user, vault: vault} do
      base = %{
        path: "x.png",
        content_hash: "abc",
        mime_type: "image/png",
        size_bytes: 10,
        user_id: user.id,
        vault_id: vault.id,
        encryption_version: 1,
        content_nonce: :crypto.strong_rand_bytes(12)
      }

      %{base: base}
    end

    test "rejects encryption_version other than 1", %{base: base} do
      changeset = Attachment.changeset(%Attachment{}, %{base | encryption_version: 0})
      refute changeset.valid?
      assert "is invalid" in errors_on(changeset).encryption_version
    end

    test "missing content_nonce errors on the public :content key", %{base: base} do
      changeset = Attachment.changeset(%Attachment{}, %{base | content_nonce: nil})
      refute changeset.valid?
      assert "can't be blank" in errors_on(changeset).content
      refute Map.has_key?(errors_on(changeset), :content_nonce)
    end

    test "missing path trio errors on the public :path key", %{base: base} do
      changeset =
        Attachment.changeset(
          %Attachment{},
          Map.drop(base, [:path_ciphertext, :path_nonce, :path_hmac])
        )

      refute changeset.valid?
      assert "can't be blank" in errors_on(changeset).path
      refute Map.has_key?(errors_on(changeset), :path_ciphertext)
    end
  end

  describe "list_attachments/2" do
    setup do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)
      :ok
    end

    # Every other bulk path decrypt in the codebase is measured
    # (:notes, :vault_tree_notes, :manifest_notes, :manifest_attachments).
    # This one was the blind spot: /api/vault/tree delegates its attachment
    # half here, so without a span the tree endpoint reports only half its
    # decrypt cost. See PR #1316 review follow-up.
    test "emits a decrypt_batch span sized to the rows decrypted", %{user: user, vault: vault} do
      for name <- ["one.png", "two.png"] do
        {:ok, _} =
          Attachments.upsert_attachment(user, vault, %{
            "path" => name,
            "content_base64" => Base.encode64("PNGDATA"),
            "mime_type" => "image/png"
          })
      end

      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :crypto, :decrypt_batch]])

      {:ok, list} = Attachments.list_attachments(user, vault)
      assert length(list) == 2

      assert_receive {[:engram, :crypto, :decrypt_batch], ^ref, measurements,
                      %{kind: :attachments}}

      assert measurements.count == 2
      assert is_integer(measurements.duration_us) and measurements.duration_us >= 0
    end

    test "returns non-deleted attachment metadata for the vault", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/a.png",
          "content_base64" => Base.encode64("PNGDATA"),
          "mime_type" => "image/png"
        })

      {:ok, _b} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "b.pdf",
          "content_base64" => Base.encode64("PDFDATA"),
          "mime_type" => "application/pdf"
        })

      :ok = Attachments.delete_attachment(user, vault, "b.pdf")

      {:ok, list} = Attachments.list_attachments(user, vault)

      paths = Enum.map(list, & &1.path)
      assert "img/a.png" in paths
      refute "b.pdf" in paths

      a = Enum.find(list, &(&1.path == "img/a.png"))
      assert a.mime_type == "image/png"
      assert a.size_bytes == byte_size("PNGDATA")
      assert Map.has_key?(a, :updated_at)
      assert a.id != nil
      refute Map.has_key?(a, :deleted_at)
    end

    test "scopes to the given user+vault", %{user: user, vault: vault} do
      other = insert(:user)
      other_vault = insert(:vault, user: other)

      {:ok, _} =
        Attachments.upsert_attachment(other, other_vault, %{
          "path" => "secret.png",
          "content_base64" => Base.encode64("X"),
          "mime_type" => "image/png"
        })

      {:ok, list} = Attachments.list_attachments(user, vault)
      refute Enum.any?(list, &(&1.path == "secret.png"))
    end

    test "skips an undecryptable row instead of crashing the whole list",
         %{user: user, vault: vault} do
      {:ok, _good} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "good.png",
          "content_base64" => Base.encode64("X"),
          "mime_type" => "image/png"
        })

      {:ok, bad} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "bad.png",
          "content_base64" => Base.encode64("Y"),
          "mime_type" => "image/png"
        })

      # Corrupt the bad row's path ciphertext → decrypt_metadata returns
      # {:error, :decrypt_failed} for it (AEAD verification fails).
      Engram.Repo.with_tenant(user.id, fn ->
        from(a in Attachment, where: a.id == ^bad.id)
        |> Engram.Repo.update_all(set: [path_ciphertext: :crypto.strong_rand_bytes(48)])
      end)

      log =
        capture_log(fn ->
          {:ok, list} = Attachments.list_attachments(user, vault)
          paths = Enum.map(list, & &1.path)
          assert "good.png" in paths
          refute "bad.png" in paths
          assert length(list) == 1
        end)

      assert log =~ "Skipping undecryptable attachment"
    end
  end

  describe "encrypted S3 storage path" do
    setup do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)
      :ok
    end

    test "encrypts attachment content before put" do
      user = insert(:user) |> Engram.Repo.reload!()
      vault = insert(:vault, user: user)
      plaintext = "secret bytes"
      b64 = Base.encode64(plaintext)

      test_pid = self()

      Mox.expect(Engram.MockStorage, :put, fn _key, bytes, _opts ->
        send(test_pid, {:put_bytes, bytes})
        :ok
      end)

      {:ok, _att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "secret.png",
          "content_base64" => b64,
          "mtime" => 0.0
        })

      assert_receive {:put_bytes, stored}, 500
      refute stored =~ plaintext
      # Format 2: one segment, nonce (12) + ciphertext + tag (16).
      assert byte_size(stored) == byte_size(plaintext) + 28
    end

    test "get_attachment locates row via path_hmac" do
      user = insert(:user) |> Engram.Repo.reload!()
      vault = insert(:vault, user: user)

      {:ok, created} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Real/file.png",
          "content_base64" => Base.encode64("hello"),
          "mtime" => 0.0
        })

      assert {:ok, fetched} = Engram.Fixtures.get_attachment(user, vault, "Real/file.png")
      assert fetched.id == created.id
      assert fetched.path == "Real/file.png"
    end

    # #2896 carry-in: a 0-byte v2 row raised FunctionClauseError on read.
    test "a 0-byte file round-trips as a v2 row of one empty segment" do
      user = insert(:user) |> Engram.Repo.reload!()
      vault = insert(:vault, user: user)

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "empty.txt",
          "content_base64" => "",
          "mtime" => 0.0
        })

      row = Engram.Repo.get!(Attachment, att.id, skip_tenant_check: true)
      assert row.encryption_version == 2
      assert row.size_bytes == 0
      assert row.segment_count == 1
      assert {:ok, %{content: ""}} = Engram.Fixtures.get_attachment(user, vault, "empty.txt")

      # An identical re-upload adopts the row: same hash, no new write.
      {:ok, again} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "empty.txt",
          "content_base64" => ""
        })

      assert again.content_hash == row.content_hash
      assert again.storage_key == row.storage_key
    end

    test "round-trips encrypted attachment via get_attachment" do
      user = insert(:user) |> Engram.Repo.reload!()
      vault = insert(:vault, user: user)
      plaintext = "round trip me"
      b64 = Base.encode64(plaintext)

      {:ok, _att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "rt.png",
          "content_base64" => b64,
          "mtime" => 0.0
        })

      {:ok, fetched} = Engram.Fixtures.get_attachment(user, vault, "rt.png")
      assert fetched.content == plaintext
      assert fetched.encryption_version == 2
      assert is_nil(fetched.content_nonce)
    end

    test "returns {:error, :decrypt_failed} when the file key's nonce is corrupted" do
      user = insert(:user) |> Engram.Repo.reload!()
      vault = insert(:vault, user: user)

      {:ok, _real} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "ghost.png",
          "content_base64" => Base.encode64("real plaintext"),
          "mtime" => 0.0
        })

      ghost = Engram.Fixtures.raw_attachment_by_path!(user, "ghost.png")

      {:ok, _} =
        Engram.Repo.with_tenant(user.id, fn ->
          from(a in Attachment, where: a.id == ^ghost.id)
          |> Engram.Repo.update_all(set: [file_key_nonce: :crypto.strong_rand_bytes(12)])
        end)

      assert {:error, :decrypt_failed} = Engram.Fixtures.get_attachment(user, vault, "ghost.png")
    end

    test "logs and returns {:error, {:storage, :blob_missing}} when storage object is gone" do
      user = insert(:user) |> Engram.Repo.reload!()
      vault = insert(:vault, user: user)
      path = "missing.png"

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => path,
          "content_base64" => Base.encode64("orphan me"),
          "mtime" => 0.0
        })

      # Delete the underlying object directly to simulate storage corruption
      # while leaving the DB row live. Blobs are UUID-keyed since Task 2.
      InMemory.delete(att.storage_key)

      log =
        capture_log(fn ->
          assert {:error, {:storage, :blob_missing}} =
                   Engram.Fixtures.get_attachment(user, vault, path)
        end)

      assert log =~ "Attachment blob missing"
    end

    # The read path used to be `att.storage_key || Storage.key(user, vault, path)`,
    # so a NULL storage_key silently REBUILT "user/vault/<cleartext path>" and
    # put a vault path in the S3 URL — and from there in S3 access logs, CDN
    # logs and ExAws's own line, none of which any control here can reach.
    #
    # `Storage.key/3` is deleted, so a NULL is now what it actually is: a broken
    # row. Prod was counted before this shipped — 129 attachments, all
    # UUID-keyed, ZERO NULL — so no live row takes this path today. It is
    # asserted anyway because the failure mode it replaces was silent.
    test "a NULL storage_key fails loudly instead of rebuilding a path key" do
      user = insert(:user) |> Engram.Repo.reload!()
      vault = insert(:vault, user: user)
      path = "Medical/biopsy.png"

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => path,
          "content_base64" => Base.encode64("x"),
          "mtime" => 0.0
        })

      Engram.Repo.with_tenant(user.id, fn ->
        from(a in Attachment, where: a.id == ^att.id)
        |> Engram.Repo.update_all(set: [storage_key: nil])
      end)

      log =
        capture_log(fn ->
          assert {:error, {:storage, :blob_missing}} =
                   Engram.Fixtures.get_attachment(user, vault, path)
        end)

      assert log =~ "no storage_key"

      # NOT `refute log =~ "Medical"` — that passed under the old code too, so
      # it proved nothing. The old leak went into the S3 URL, which this test
      # never renders. What actually distinguishes the fix is that NO storage
      # read is attempted at all: the deleted fallback would have rebuilt a key
      # from the path and fetched it.
      refute log =~ "Attachment blob missing",
             "a key was reconstructed and fetched — the fallback is back"
    end
  end

  describe "uuid-keyed storage (Task 2)" do
    setup do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)
      :ok
    end

    test "new upload keys storage by uuid, not by path", %{user: user, vault: vault} do
      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/cat.png",
          "content_base64" => Base.encode64("PNGDATA"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      # A fresh uuid per stored blob (not the row id: an overwrite must not
      # write over the live blob before it holds the lock).
      assert att.storage_key =~ ~r"^#{user.id}/#{vault.id}/objects/[0-9a-f-]{36}$"
      refute att.storage_key =~ "img/cat.png"
    end

    test "a new upload to a vacated path does NOT clobber a different blob", %{
      user: user,
      vault: vault
    } do
      {:ok, a} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "p/x.png",
          "content_base64" => Base.encode64("AAA"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      :ok = Attachments.delete_attachment(user, vault, "p/x.png")

      {:ok, b} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "p/x.png",
          "content_base64" => Base.encode64("BBB"),
          "mime_type" => "image/png",
          "mtime" => 2.0
        })

      refute a.storage_key == b.storage_key
    end
  end

  describe "move_attachment/4" do
    setup %{user: user, vault: vault} do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "old/a.png",
          "content_base64" => Base.encode64("DATA"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      %{att: att}
    end

    test "repoints the live row, blob/storage_key untouched", %{
      user: user,
      vault: vault,
      att: att
    } do
      {:ok, moved} = Attachments.move_attachment(user, vault, "old/a.png", "new/b.png")
      assert moved.id == att.id
      assert moved.path == "new/b.png"
      assert moved.storage_key == att.storage_key
      {:ok, fetched} = Engram.Fixtures.get_attachment(user, vault, "new/b.png")
      assert fetched.content == "DATA"
    end

    test "emits a soft-deleted tombstone at the old path", %{user: user, vault: vault} do
      {:ok, _} = Attachments.move_attachment(user, vault, "old/a.png", "new/b.png")
      {:ok, %{changes: changes}} = Attachments.list_changes_by_seq(user, vault, 0)
      assert Enum.any?(changes, &(&1.path == "old/a.png" and &1.deleted))
      assert Enum.any?(changes, &(&1.path == "new/b.png" and not &1.deleted))
    end

    test "conflict on occupied target → :conflict", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "new/b.png",
          "content_base64" => Base.encode64("X"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      assert {:error, :conflict} =
               Attachments.move_attachment(user, vault, "old/a.png", "new/b.png")
    end

    test "no-op move (old == new) is idempotent, no tombstone", %{user: user, vault: vault} do
      {:ok, _} = Attachments.move_attachment(user, vault, "old/a.png", "old/a.png")
      {:ok, %{changes: changes}} = Attachments.list_changes_by_seq(user, vault, 0)
      refute Enum.any?(changes, & &1.deleted)
    end

    test "missing source → :not_found", %{user: user, vault: vault} do
      assert {:error, :not_found} = Attachments.move_attachment(user, vault, "nope.png", "x.png")
    end
  end

  describe "batch_move/4 + batch_delete/3" do
    setup %{user: user, vault: vault} do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)

      for p <- ["a.png", "b.png"] do
        {:ok, _} =
          Attachments.upsert_attachment(user, vault, %{
            "path" => p,
            "content_base64" => Base.encode64(p),
            "mime_type" => "image/png",
            "mtime" => 1.0
          })
      end

      :ok
    end

    test "batch_move relocates each into the target folder", %{user: user, vault: vault} do
      {:ok, %{moved: 2}} = Attachments.batch_move(user, vault, ["a.png", "b.png"], "img")
      {:ok, _} = Engram.Fixtures.get_attachment(user, vault, "img/a.png")
      {:ok, _} = Engram.Fixtures.get_attachment(user, vault, "img/b.png")
    end

    test "batch_move to root keeps basenames", %{user: user, vault: vault} do
      {:ok, _} = Attachments.batch_move(user, vault, ["a.png"], "img")
      {:ok, %{moved: 1}} = Attachments.batch_move(user, vault, ["img/a.png"], "")
      {:ok, _} = Engram.Fixtures.get_attachment(user, vault, "a.png")
    end

    # The target is sanitized for the 422, then each item's new path again in
    # the mover; both passes must agree, or a double-encoded `..` survives the
    # first and lands the file in the vault root on the second.
    test "batch_move refuses a double-encoded traversal target", %{user: user, vault: vault} do
      assert {:error, :invalid_path} =
               Attachments.batch_move(user, vault, ["a.png"], "%252e%252e")

      {:ok, _} = Engram.Fixtures.get_attachment(user, vault, "a.png")
    end

    test "batch_move into B/%252e%252e lands in B", %{user: user, vault: vault} do
      {:ok, %{moved: 1}} = Attachments.batch_move(user, vault, ["a.png"], "B/%252e%252e")
      {:ok, %{path: "B/a.png"}} = Engram.Fixtures.get_attachment(user, vault, "B/a.png")
    end

    test "batch_move into a%252Fb lands in a/b", %{user: user, vault: vault} do
      {:ok, %{moved: 1}} = Attachments.batch_move(user, vault, ["a.png"], "a%252Fb")
      {:ok, %{path: "a/b/a.png"}} = Engram.Fixtures.get_attachment(user, vault, "a/b/a.png")
    end

    test "batch_move rolls back on conflict", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/a.png",
          "content_base64" => Base.encode64("X"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      assert {:error, {:conflict, "a.png"}} =
               Attachments.batch_move(user, vault, ["a.png"], "img")

      # a.png still at root (rolled back)
      {:ok, _} = Engram.Fixtures.get_attachment(user, vault, "a.png")
    end

    test "batch_move reverts an already-moved item when a later item conflicts",
         %{user: user, vault: vault} do
      # Pre-occupy the target of the SECOND item so a.png moves first, then
      # b.png conflicts — proving the whole batch (incl. a.png) rolls back.
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "img/b.png",
          "content_base64" => Base.encode64("X"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      assert {:error, {:conflict, "b.png"}} =
               Attachments.batch_move(user, vault, ["a.png", "b.png"], "img")

      # a.png's earlier move was rolled back: still at root, NOT at img/a.png.
      {:ok, _} = Engram.Fixtures.get_attachment(user, vault, "a.png")
      {:ok, nil} = Engram.Fixtures.get_attachment(user, vault, "img/a.png")
    end

    test "batch_delete soft-deletes each", %{user: user, vault: vault} do
      {:ok, %{deleted: 2}} = Attachments.batch_delete(user, vault, ["a.png", "b.png"])
      {:ok, nil} = Engram.Fixtures.get_attachment(user, vault, "a.png")
      {:ok, nil} = Engram.Fixtures.get_attachment(user, vault, "b.png")
    end

    test "batch_delete counts only paths that held a live row", %{user: user, vault: vault} do
      {:ok, %{deleted: 1}} = Attachments.batch_delete(user, vault, ["a.png", "absent.png"])
    end
  end

  # A single-request write stores its ciphertext before it takes the path
  # lock. Writing it over the live row's blob meant any refusal under the
  # lock left the row pointing at bytes it cannot decrypt.
  describe "single-request overwrites write a fresh blob" do
    setup %{user: user} do
      Mox.stub_with(Engram.MockStorage, InMemory)
      {:ok, user} = Crypto.ensure_user_dek(user)
      %{user: user}
    end

    defp upsert(user, vault, path, bytes),
      do: Attachments.upsert_attachment(user, vault, %{path: path, content: bytes})

    defp blobs(user, vault) do
      prefix = "#{user.id}/#{vault.id}/"

      :ets.foldl(
        fn {k, _}, acc -> if String.starts_with?(k, prefix), do: [k | acc], else: acc end,
        [],
        :engram_test_storage_in_memory
      )
      |> Enum.sort()
    end

    defp content(user, vault, path) do
      {:ok, att} = Engram.Fixtures.get_attachment(Crypto.fresh_user(user), vault, path)
      att.content
    end

    # Runs `fun` inside the first storage PUT, i.e. after the pre-lock checks
    # and before the locked row write.
    defp during_first_put(fun) do
      ran = :counters.new(1, [])

      Mox.stub(Engram.MockStorage, :put, fn key, bin, opts ->
        {:ok, _} = InMemory.put(key, bin, opts)

        if :counters.get(ran, 1) == 0 do
          :counters.add(ran, 1, 1)
          fun.()
        end

        :ok
      end)
    end

    defp set_rotation_lock(user, at) do
      Repo.update_all(
        from(u in Engram.Accounts.User, where: u.id == ^user.id),
        [set: [dek_rotation_locked_at: at]],
        skip_tenant_check: true
      )
    end

    test "a successful overwrite leaves exactly the new blob", %{user: user, vault: vault} do
      {:ok, a} = upsert(user, vault, "a.txt", "original")
      {:ok, b} = upsert(user, vault, "a.txt", "replacement")

      assert b.id == a.id
      refute b.storage_key == a.storage_key
      assert blobs(user, vault) == [b.storage_key]
      assert content(user, vault, "a.txt") == "replacement"
    end

    test "refused by the rotation gate: the live attachment is untouched, no new blob", %{
      user: user,
      vault: vault
    } do
      {:ok, a} = upsert(user, vault, "a.txt", "original")
      during_first_put(fn -> set_rotation_lock(user, DateTime.utc_now(:second)) end)

      assert {:error, :rotation_in_progress} = upsert(user, vault, "a.txt", "replacement")
      assert blobs(user, vault) == [a.storage_key]

      set_rotation_lock(user, nil)
      assert content(user, vault, "a.txt") == "original"
    end

    test "refused by the locked quota re-check: the live attachment is untouched, no new blob",
         %{user: user, vault: vault} do
      insert(:user_limit_override, user: user, key: "attachment_bytes_cap", value: %{"v" => 30})
      {:ok, a} = upsert(user, vault, "a.txt", :binary.copy("a", 10))

      # Another upload takes the headroom between the pre-lock and locked checks.
      during_first_put(fn ->
        assert {:ok, _} = upsert(user, vault, "other.txt", :binary.copy("o", 15))
      end)

      assert {:error, {:storage_cap_reached, _, _}} =
               upsert(user, vault, "a.txt", :binary.copy("b", 20))

      {:ok, other} = Engram.Fixtures.get_attachment(Crypto.fresh_user(user), vault, "other.txt")
      assert blobs(user, vault) == Enum.sort([a.storage_key, other.storage_key])
      assert content(user, vault, "a.txt") == :binary.copy("a", 10)
    end

    # The tombstone keeps the deleted row's id, so writing under it raised
    # Ecto.ConstraintError and orphaned the fresh blob.
    test "the live row deleted before the lock: a fresh row, readable, no orphan blob", %{
      user: user,
      vault: vault
    } do
      {:ok, a} = upsert(user, vault, "a.txt", "original")
      during_first_put(fn -> :ok = Attachments.delete_attachment(user, vault, "a.txt") end)

      assert {:ok, b} = upsert(user, vault, "a.txt", "replacement")
      refute b.id == a.id
      assert content(user, vault, "a.txt") == "replacement"
      # a's blob stays with its tombstone for AttachmentBlobGC (#2159); the
      # point is that nothing ELSE is left behind.
      assert blobs(user, vault) == Enum.sort([a.storage_key, b.storage_key])
    end

    test "a raise after the PUT still deletes the fresh blob", %{user: user, vault: vault} do
      {:ok, original} = upsert(user, vault, "a.txt", "original")

      # The bytes land, then a DEK rotation locks the user: the gated write's
      # transaction raises before it writes anything.
      Mox.stub(Engram.MockStorage, :put, fn key, bin, opts ->
        {:ok, _} = InMemory.put(key, bin, opts)

        {1, _} =
          Engram.Repo.update_all(
            from(u in Engram.Accounts.User, where: u.id == ^user.id),
            [set: [dek_rotation_locked_at: DateTime.utc_now()]],
            skip_tenant_check: true
          )

        :ok
      end)

      assert_raise Engram.Crypto.RotationInProgressError, fn ->
        Engram.Crypto.RotationGate.gated(fn -> upsert(user, vault, "a.txt", "replacement") end)
      end

      assert blobs(user, vault) == [original.storage_key]
    end

    # Format v2 binds the stored segments to the upload id, not the row id: a
    # write whose row id changed under it rewraps the 32-byte file key and
    # keeps the one blob it stored.
    test "a row deleted under the PUT costs a rewrap, not a second PUT", %{
      user: user,
      vault: vault
    } do
      {:ok, original} = upsert(user, vault, "a.txt", "original")
      puts = :counters.new(1, [])

      Mox.stub(Engram.MockStorage, :put, fn key, bin, opts ->
        :counters.add(puts, 1, 1)
        {:ok, _} = InMemory.put(key, bin, opts)

        if :counters.get(puts, 1) == 1,
          do: :ok = Attachments.delete_attachment(user, vault, "a.txt")

        :ok
      end)

      {:ok, fresh} = upsert(user, vault, "a.txt", "replacement")
      assert :counters.get(puts, 1) == 1
      refute fresh.id == original.id

      assert {:ok, %{content: "replacement"}} =
               Engram.Fixtures.get_attachment(user, vault, "a.txt")

      assert Enum.sort(blobs(user, vault)) == Enum.sort([original.storage_key, fresh.storage_key])
    end
  end

  describe "note_changed broadcast (kind=attachment)" do
    setup do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)
      :ok
    end

    test "move broadcasts delete(old) + upsert(new) with kind=attachment", %{
      user: user,
      vault: vault
    } do
      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "old/a.png",
          "content_base64" => Base.encode64("D"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)

      {:ok, _} = Attachments.move_attachment(user, vault, "old/a.png", "new/b.png")

      assert_receive %Phoenix.Socket.Broadcast{
        event: "note_changed",
        payload: %{"event_type" => "delete", "kind" => "attachment", "path" => "old/a.png"}
      }

      assert_receive %Phoenix.Socket.Broadcast{
        event: "note_changed",
        payload: %{
          "event_type" => "upsert",
          "kind" => "attachment",
          "path" => "new/b.png",
          "mime_type" => "image/png"
        }
      }

      _ = att
    end

    test "delete_attachment broadcasts delete with kind=attachment", %{user: user, vault: vault} do
      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "gone.png",
          "content_base64" => Base.encode64("D"),
          "mime_type" => "image/png",
          "mtime" => 1.0
        })

      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)

      :ok = Attachments.delete_attachment(user, vault, "gone.png")

      assert_receive %Phoenix.Socket.Broadcast{
        event: "note_changed",
        payload: %{"event_type" => "delete", "kind" => "attachment", "path" => "gone.png"}
      }
    end

    test "deleting an absent path broadcasts nothing", %{user: user, vault: vault} do
      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)

      :ok = Attachments.delete_attachment(user, vault, "never-existed.png")

      refute_receive %Phoenix.Socket.Broadcast{event: "note_changed"}
    end
  end

  describe "attachments_enabled gates user moves, not the internal cascade" do
    # `move_attachment/4` is reached three ways: directly (REST rename + the MCP
    # `move_attachment` tool), via `batch_move/4`, and via `rename_folder/4` —
    # which `Folders.rename/4` calls after `Notes.rename_folder/4` on every
    # folder rename, REST and MCP alike. Gating the shared mover refused the
    # attachment leg, rolled the whole `Folders.rename` transaction back, and
    # turned a revoked attachments grant into "you cannot rename a folder".
    setup do
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault, _} = Engram.Vaults.register_vault(user, "V", Ecto.UUID.generate())
      put_attachment(user, vault, "Docs/a.png")

      Repo.insert!(
        %Engram.Billing.UserLimitOverride{
          id: Ecto.UUID.generate(),
          user_id: user.id,
          key: "attachments_enabled",
          value: %{"v" => false},
          reason: "test",
          set_by: "test"
        },
        skip_tenant_check: true
      )

      # The row went in behind the cache's back: `put_attachment` above
      # already read (and cached) the absent override through the shared
      # plan gate.
      Engram.Billing.OverrideCache.evict(user.id)

      %{user: user, vault: vault}
    end

    test "a folder rename still cascades its attachments", %{user: user, vault: vault} do
      assert {:ok, 1} = Attachments.rename_folder(user, vault, "Docs", "Archive")
    end

    test "a direct move is still refused", %{user: user, vault: vault} do
      assert {:error, :feature_not_available} =
               Attachments.move_attachment(user, vault, "Docs/a.png", "Docs/b.png")
    end

    test "a batch move is refused at the context, not only the controller", %{
      user: user,
      vault: vault
    } do
      assert {:error, :feature_not_available} =
               Attachments.batch_move(user, vault, ["Docs/a.png"], "Archive")
    end
  end

  # A rename is a write of the new path: without the gate, upload notes.txt
  # and rename it to evil.exe. Folder renames keep every basename, so they
  # cannot change an extension and stay ungated.
  describe "the executable blocklist on moves" do
    setup %{user: user, vault: vault} do
      Mox.stub_with(Engram.MockStorage, Engram.Storage.InMemory)
      put_attachment(user, vault, "notes.txt")

      prev = Application.get_env(:engram, :attachment_mime_bypass)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:engram, :attachment_mime_bypass, prev),
          else: Application.delete_env(:engram, :attachment_mime_bypass)
      end)

      :ok
    end

    # A file stored while an operator had the bypass on (or before the list
    # grew to cover it).
    defp legacy_blocked!(user, vault, path) do
      Application.put_env(:engram, :attachment_mime_bypass, true)
      put_attachment(user, vault, path)
      Application.delete_env(:engram, :attachment_mime_bypass)
    end

    test "a rename onto a blocked extension is refused and moves nothing", %{
      user: user,
      vault: vault
    } do
      for target <- ["evil.exe", "evil.exe.", "dir/EVIL.EXE "] do
        assert {:error, {:extension_not_allowed, ".exe"}} =
                 Attachments.move_attachment(user, vault, "notes.txt", target),
               inspect(target)
      end

      assert live_paths(user, vault) == ["notes.txt"]
    end

    test "a batch move of a blocked file is refused", %{user: user, vault: vault} do
      legacy_blocked!(user, vault, "tool.exe")

      assert {:error, {:extension_not_allowed, ".exe"}} =
               Attachments.batch_move(user, vault, ["notes.txt", "tool.exe"], "dir")

      assert live_paths(user, vault) == ["notes.txt", "tool.exe"]
    end

    test "a folder rename still moves a blocked file it holds", %{user: user, vault: vault} do
      legacy_blocked!(user, vault, "Docs/tool.exe")

      assert {:ok, 1} = Attachments.rename_folder(user, vault, "Docs", "Archive")
      assert "Archive/tool.exe" in live_paths(user, vault)
    end
  end

  describe "rename_folder/4 (attachment cascade)" do
    test "moves nested attachments under the folder, preserving structure", %{
      user: user,
      vault: vault
    } do
      put_attachment(user, vault, "Docs/a.png")
      put_attachment(user, vault, "Docs/sub/b.png")
      put_attachment(user, vault, "Other/c.png")

      assert {:ok, 2} = Attachments.rename_folder(user, vault, "Docs", "Archive")

      assert live_paths(user, vault) == ["Archive/a.png", "Archive/sub/b.png", "Other/c.png"]
    end

    test "empty folder is an idempotent no-op", %{user: user, vault: vault} do
      assert {:ok, 0} = Attachments.rename_folder(user, vault, "Nope", "Archive")
    end

    test "conflict when a target path is already occupied", %{user: user, vault: vault} do
      put_attachment(user, vault, "Docs/a.png")
      put_attachment(user, vault, "Archive/a.png")

      # BARE :conflict atom (Bug 1) — matches Notes.rename_folder/4 so the
      # coordinator + REST + MCP callers (which match bare {:error, :conflict})
      # don't CaseClauseError → 500 on a real attachment-destination collision.
      assert {:error, :conflict} =
               Attachments.rename_folder(user, vault, "Docs", "Archive")

      # rolled back — source untouched
      assert "Docs/a.png" in live_paths(user, vault)
    end

    # One file on macOS and Windows: a device that applies the delete of
    # a/b/Pic.png last would remove the file that just landed there.
    test "a file landing on a case variant of a path the move leaves is a conflict", %{
      user: user,
      vault: vault
    } do
      put_attachment(user, vault, "a/b/Pic.png")
      put_attachment(user, vault, "a/b/b/pic.png")

      assert {:error, :conflict} = Attachments.rename_folder(user, vault, "a/b", "a")
      assert live_paths(user, vault) == ["a/b/Pic.png", "a/b/b/pic.png"]

      assert {:error, :conflict} =
               Attachments.check_move_targets(user, vault, [
                 {"a/b/Pic.png", "a/Pic.png"},
                 {"a/b/b/pic.png", "a/b/pic.png"}
               ])
    end

    test "renaming only the letter case of a folder moves its files", %{user: user, vault: vault} do
      put_attachment(user, vault, "Foo/Pic.png")
      put_attachment(user, vault, "Foo/pic.png")
      put_attachment(user, vault, "Foo/foo/a.png")

      assert {:ok, 3} = Attachments.rename_folder(user, vault, "Foo", "foo")
      assert live_paths(user, vault) == ["foo/Pic.png", "foo/foo/a.png", "foo/pic.png"]
    end
  end

  describe "delete_folder/3 (attachment cascade)" do
    test "soft-deletes nested attachments under the folder", %{user: user, vault: vault} do
      Mox.stub(Engram.MockStorage, :delete_many, fn _keys -> {:ok, 0} end)
      put_attachment(user, vault, "Docs/a.png")
      put_attachment(user, vault, "Docs/sub/b.png")
      put_attachment(user, vault, "Other/c.png")

      assert {:ok, 2} = Attachments.delete_folder(user, vault, "Docs")
      assert live_paths(user, vault) == ["Other/c.png"]
    end

    test "empty folder is an idempotent no-op", %{user: user, vault: vault} do
      assert {:ok, 0} = Attachments.delete_folder(user, vault, "Nope")
    end

    test "cascades a folder larger than the 500-path batch cap", %{user: user, vault: vault} do
      # batch_delete/3 rejects >500 paths ({:error, :batch_too_large}) — a
      # REQUEST-boundary guard. The folder cascade is server-internal and
      # must chunk under it, not crash on a big folder.
      Mox.stub(Engram.MockStorage, :delete_many, fn keys -> {:ok, length(keys)} end)
      Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts -> :ok end)
      atts = for i <- 1..501, do: %{path: "Big/f#{i}.png"}
      Engram.Fixtures.insert_attachments!(user, vault, atts, placed: true)

      assert {:ok, 501} = Attachments.delete_folder(user, vault, "Big")
      assert live_paths(user, vault) == []
    end
  end

  describe "delete_attachment on a legacy row (nil basename_hmac)" do
    # Incident 2026-08-12 (Engram-obsidian#416 / #1369): rows created before
    # the basename_hmac backfill have NULL basename_hmac; the post-delete
    # RebindNoteLinks enqueue crashed on Base.encode64(nil) AFTER the
    # soft-delete + blob delete had committed, so the client saw a 500 for a
    # delete that had actually succeeded and queued a doomed retry.
    test "returns :ok instead of crashing after commit", %{user: user, vault: vault} do
      Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts -> :ok end)
      Mox.stub(Engram.MockStorage, :delete, fn _key -> :ok end)

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "legacy/old.png",
          "content_base64" => Base.encode64("PNGDATA"),
          "mime_type" => "image/png"
        })

      # Regress the row to its pre-backfill shape.
      {:ok, {1, _}} =
        Engram.Repo.with_tenant(user.id, fn ->
          import Ecto.Query

          from(a in Engram.Attachments.Attachment, where: is_nil(a.deleted_at))
          |> Engram.Repo.update_all(set: [basename_hmac: nil])
        end)

      assert :ok = Attachments.delete_attachment(user, vault, "legacy/old.png")
    end
  end
end
