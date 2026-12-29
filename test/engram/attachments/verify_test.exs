defmodule Engram.Attachments.VerifyTest do
  @moduledoc """
  Direct-to-S3 read-back (#2896, spec 2026-12-09 section 4 and section 10):
  the verdict, the stale-key rule, the rotation gate, the sweep and the
  operator re-verify. A pending row is made the way a direct complete
  leaves it: a real v2 row (server route) set `verified = nil` with a
  `verify_requested_at`.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Mox

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Uploads
  alias Engram.Attachments.Verify
  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.Crypto.RotationLock
  alias Engram.Repo
  alias Engram.Storage.InMemory
  alias Engram.Workers.VerifyAttachment

  setup :verify_on_exit!

  setup do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
    stub_with(Engram.MockStorage, InMemory)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = Engram.Fixtures.insert_vault!(user, "Verify")
    %{user: user, vault: vault}
  end

  defp upload!(user, vault, path, bytes) do
    {:ok, att} = Attachments.upsert_attachment(user, vault, %{path: path, content: bytes})
    att
  end

  # What a direct complete commits: the row pending, its job to run.
  defp pending!(user, vault, path, bytes, set \\ []) do
    att = upload!(user, vault, path, bytes)

    {1, _} =
      Repo.update_all(
        from(a in Attachment, where: a.id == ^att.id),
        [set: [verified: nil, verify_requested_at: DateTime.utc_now()] ++ set],
        skip_tenant_check: true
      )

    raw(att.id)
  end

  defp raw(id), do: Repo.get!(Attachment, id, skip_tenant_check: true)

  defp run(att, extra \\ %{}) do
    %Ecto.Changeset{changes: %{args: args}} = Verify.job(att)
    perform_job(VerifyAttachment, Map.merge(stringify(args), extra))
  end

  defp stringify(args), do: Map.new(args, fn {k, v} -> {to_string(k), v} end)

  # Rewrites `att`'s object with `fun` applied and pins the row to that
  # version, as if the client had uploaded those bytes.
  defp rewrite!(att, fun) do
    {:ok, blob} = InMemory.get(att.storage_key)
    {:ok, version} = InMemory.put(att.storage_key, fun.(blob))

    {1, _} =
      Repo.update_all(
        from(a in Attachment, where: a.id == ^att.id),
        [set: [storage_version_id: version]],
        skip_tenant_check: true
      )

    raw(att.id)
  end

  defp flip_byte(blob, at) do
    <<head::binary-size(^at), b, rest::binary>> = blob
    <<head::binary, Bitwise.bxor(b, 1), rest::binary>>
  end

  describe "verdict" do
    test "a correct read-back marks the row verified, takes a seq and announces after commit",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", :crypto.strong_rand_bytes(5000))
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      assert :ok = run(att)

      row = raw(att.id)
      assert row.verified == true
      assert is_nil(row.verify_requested_at)
      assert row.seq > att.seq
      assert row.content_hash == att.content_hash

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{"event_type" => "upsert", "path" => "a.png", "seq" => seq} = payload
      }

      assert seq == row.seq
      refute Map.has_key?(payload, "blob_missing")
    end

    test "a hash mismatch keeps the claimed hash, marks it false and announces blob_missing",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "real bytes", content_hash: String.duplicate("ab", 32))
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      assert :ok = run(att)

      row = raw(att.id)
      assert row.verified == false
      assert row.verify_failure == :hash_mismatch
      assert row.content_hash == String.duplicate("ab", 32)
      assert row.seq > att.seq

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{"event_type" => "upsert", "blob_missing" => true, "path" => "a.png"}
      }
    end

    test "a segment that does not open marks it open_failed; the same bytes then write again",
         %{user: user, vault: vault} do
      bytes = :crypto.strong_rand_bytes(300)
      att = pending!(user, vault, "a.png", bytes) |> rewrite!(&flip_byte(&1, 40))

      assert :ok = run(att)
      assert %{verified: false, verify_failure: :open_failed} = raw(att.id)

      # The claimed hash is the real one: an identical upload is a write,
      # not an adopt, and the row ends verified on new bytes.
      healed = upload!(user, vault, "a.png", bytes)
      assert healed.id == att.id
      refute healed.storage_key == att.storage_key
      assert %{verified: true, verify_failure: nil} = raw(att.id)
      assert {:ok, %{content: ^bytes}} = Engram.Fixtures.get_attachment(user, vault, "a.png")
    end

    test "bytes trailing the last segment fail the reader rules", %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "short") |> rewrite!(&(&1 <> "x"))
      assert :ok = run(att)
      assert %{verified: false, verify_failure: :open_failed} = raw(att.id)
    end

    test "a 0-byte direct row verifies (one 28-byte segment)", %{user: user, vault: vault} do
      att = pending!(user, vault, "empty.txt", "")
      assert {:ok, <<_::binary-size(28)>>} = InMemory.get(att.storage_key)
      assert :ok = run(att)
      assert raw(att.id).verified == true
    end

    test "the read is pinned to the row's object version", %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "pinned bytes")
      # A newer object at the same key does not change what is verified.
      {:ok, _} = InMemory.put(att.storage_key, "garbage")
      assert :ok = run(att)
      assert raw(att.id).verified == true
    end

    test "a job for a row since overwritten changes nothing on the new row",
         %{user: user, vault: vault} do
      att =
        pending!(user, vault, "a.png", "broken write", content_hash: String.duplicate("cd", 32))

      newer = upload!(user, vault, "a.png", "good write")
      before = raw(newer.id)

      assert :ok = run(att)
      assert raw(newer.id) == before
      assert before.verified == true
    end

    test "a storage error retries; a key that does not unwrap snoozes; neither decides",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes")
      stub(Engram.MockStorage, :get_range_version, fn _, _, _, _ -> {:error, :timeout} end)
      assert {:error, {:storage, _}} = run(att)
      assert is_nil(raw(att.id).verified)

      stub_with(Engram.MockStorage, InMemory)

      {1, _} =
        Repo.update_all(
          from(a in Attachment, where: a.id == ^att.id),
          [set: [wrapped_file_key: :crypto.strong_rand_bytes(48)]],
          skip_tenant_check: true
        )

      assert {:snooze, 60} = run(raw(att.id))
      assert is_nil(raw(att.id).verified)
    end

    test "the snooze is capped: past 10 snoozes the job errors", %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes")

      {1, _} =
        Repo.update_all(
          from(a in Attachment, where: a.id == ^att.id),
          [set: [wrapped_file_key: :crypto.strong_rand_bytes(48)]],
          skip_tenant_check: true
        )

      %Ecto.Changeset{changes: %{args: args}} = Verify.job(raw(att.id))

      assert {:snooze, 60} =
               perform_job(VerifyAttachment, stringify(args), meta: %{"snoozed" => 9})

      assert {:error, {:snooze_cap, :unwrap_failed}} =
               perform_job(VerifyAttachment, stringify(args), meta: %{"snoozed" => 10})
    end
  end

  describe "read_back_digest memory bound" do
    # An ordered `Task.async_stream` frees a slot as soon as a task finishes,
    # even while its result waits behind a slower earlier segment, so one
    # stalled GET let every later segment be read and held in memory (8 MiB
    # each: an 80 GB file is 10,000 of them). At most `concurrency` segments
    # may be read while the first is still outstanding.
    test "a stalled segment holds back the reads behind it" do
      file_key = SegmentedCipher.new_file_key()
      upload_id = Ecto.UUID.generate()
      {seg, count} = {16, 40}
      plain = :crypto.strong_rand_bytes(seg * count)

      sealed =
        for i <- 0..(count - 1), into: <<>> do
          plain
          |> binary_part(i * seg, seg)
          |> SegmentedCipher.seal_segment(file_key, upload_id, i, count)
        end

      key = "verify-bound/" <> Ecto.UUID.generate()
      {:ok, _} = InMemory.put(key, sealed)

      started = :counters.new(1, [:atomics])
      test_pid = self()

      stub(Engram.MockStorage, :get_range, fn k, offset, len ->
        :counters.add(started, 1, 1)

        if offset == 0 do
          Process.sleep(300)
          send(test_pid, {:head_done, :counters.get(started, 1)})
        end

        InMemory.get_range(k, offset, len)
      end)

      object = %{
        storage_key: key,
        version_id: nil,
        size_bytes: seg * count,
        segment_size: seg,
        segment_count: count,
        upload_id: upload_id
      }

      assert {:ok, digest} = Attachments.read_back_digest(object, file_key, concurrency: 8)
      assert digest == SegmentedCipher.plaintext_digest([plain])
      assert_received {:head_done, reads_while_stalled}
      assert reads_while_stalled <= 8
    end
  end

  describe "tombstones" do
    for {verdict, hash} <- [{true, nil}, {false, String.duplicate("ef", 32)}] do
      test "a #{verdict} verdict on a deleted path: no seq, no event", %{user: user, vault: vault} do
        set = if unquote(hash), do: [content_hash: unquote(hash)], else: []
        att = pending!(user, vault, "a.png", "bytes", set)
        :ok = Attachments.delete_attachment(user, vault, "a.png")
        tomb = raw(att.id)
        EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

        assert :ok = run(att)

        row = raw(att.id)
        assert row.verified == unquote(verdict)
        assert row.seq == tomb.seq
        refute_receive %Phoenix.Socket.Broadcast{}
      end
    end

    test "a tombstone whose blob GC cleared its key: the job ends with no write",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes")
      :ok = Attachments.delete_attachment(user, vault, "a.png")

      {1, _} =
        Repo.update_all(
          from(a in Attachment, where: a.id == ^att.id),
          [set: [storage_key: nil]],
          skip_tenant_check: true
        )

      before = raw(att.id)
      assert :ok = run(att)
      assert raw(att.id) == before
    end
  end

  describe "stale key version" do
    test "a pending row hashed under an older DEK version ends needs_reupload with no S3 read",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes")
      assert att.content_hash_key_version == RotationGate.dek_version(user.id)

      {1, _} =
        Repo.update_all(
          from(a in Attachment, where: a.id == ^att.id),
          [set: [content_hash_key_version: att.content_hash_key_version - 1]],
          skip_tenant_check: true
        )

      expect(Engram.MockStorage, :get_range_version, 0, fn _, _, _, _ -> {:ok, ""} end)
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      assert :ok = run(raw(att.id))
      assert %{verified: false, verify_failure: :needs_reupload} = raw(att.id)
      assert_receive %Phoenix.Socket.Broadcast{payload: %{"blob_missing" => true}}
    end
  end

  describe "rotation" do
    test "a pending verify defers the rotation; the verdict lets it start",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes")

      assert {:error, :verify_pending} = RotationLock.acquire(user.id, "sealed")
      requested = Repo.reload!(user, skip_tenant_check: true).dek_rotation_requested_at
      assert %DateTime{} = requested

      # The deferral clock is kept, not restarted, by the next deferral.
      assert {:error, :verify_pending} = RotationLock.acquire(user.id, "sealed")
      assert Repo.reload!(user, skip_tenant_check: true).dek_rotation_requested_at == requested

      assert {:snooze, 60} =
               perform_job(Engram.Workers.RotateUserDek, %{"user_id" => user.id})

      assert :ok = run(att)
      assert raw(att.id).verified == true

      assert {:ok, _} = RotationLock.acquire(user.id, "sealed")
      assert is_nil(Repo.reload!(user, skip_tenant_check: true).dek_rotation_requested_at)
    end

    test "a verdict while a rotation holds the user snoozes and writes nothing",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes")

      {1, _} =
        Repo.update_all(
          from(u in Engram.Accounts.User, where: u.id == ^user.id),
          [set: [dek_rotation_locked_at: DateTime.utc_now()]],
          skip_tenant_check: true
        )

      assert {:snooze, 60} = run(att)
      assert is_nil(raw(att.id).verified)
    end

    test "the drain: refused only between 10 minutes and 16 hours of deferral", %{user: user} do
      set_requested = fn ago ->
        {1, _} =
          Repo.update_all(
            from(u in Engram.Accounts.User, where: u.id == ^user.id),
            [set: [dek_rotation_requested_at: DateTime.add(DateTime.utc_now(), -ago, :second)]],
            skip_tenant_check: true
          )
      end

      refute RotationLock.draining?(user.id)
      set_requested.(9 * 60)
      refute RotationLock.draining?(user.id)
      set_requested.(11 * 60)
      assert RotationLock.draining?(user.id)
      set_requested.(17 * 3600)
      refute RotationLock.draining?(user.id)
    end

    test "a lapsed request is reset by the next deferred acquire", %{user: user, vault: vault} do
      _ = pending!(user, vault, "a.png", "bytes")
      old = DateTime.add(DateTime.utc_now(), -17 * 3600, :second)

      {1, _} =
        Repo.update_all(
          from(u in Engram.Accounts.User, where: u.id == ^user.id),
          [set: [dek_rotation_requested_at: old]],
          skip_tenant_check: true
        )

      assert {:error, :verify_pending} = RotationLock.acquire(user.id, "sealed")
      now = Repo.reload!(user, skip_tenant_check: true).dek_rotation_requested_at
      assert DateTime.diff(now, old, :second) > 16 * 3600
    end
  end

  describe "worker bounds" do
    # Spec 2026-12-16 (attachments v3) section 6: `fields: [:worker, :args]`
    # drops the queue from the unique check, so a v3 job dedupes across
    # attachment_verify and attachment_verify_v3.
    test "the unique policy is per row version, executing included, with no window, across queues" do
      assert Engram.Jobs.unique(VerifyAttachment) == [
               fields: [:worker, :args],
               keys: [:attachment_id, :storage_key, :storage_version_id],
               period: :infinity,
               states: [:available, :scheduled, :executing, :retryable]
             ]
    end

    test "timeout is 2 minutes plus 15 s per started GB" do
      gib = 1_073_741_824
      assert VerifyAttachment.timeout_ms(nil) == :timer.minutes(2)
      assert VerifyAttachment.timeout_ms(1) == :timer.minutes(2) + :timer.seconds(15)
      assert VerifyAttachment.timeout_ms(gib) == :timer.seconds(135)
      assert VerifyAttachment.timeout_ms(80 * gib) == :timer.minutes(22)
    end

    test "a file up to 1 GB that fails every attempt is discarded inside 75 minutes" do
      # 10 capped snoozes, 8 timed-out attempts, 7 backoffs at their jitter maximum.
      backoffs =
        for attempt <- 1..7,
            do: Engram.Jobs.capped_backoff(30, attempt - 1, 600, 0.0) * 1.1

      worst_s =
        10 * 60 + 8 * VerifyAttachment.timeout_ms(1_073_741_824) / 1000 + Enum.sum(backoffs)

      assert worst_s <= Verify.stuck_after_seconds()

      job = %Oban.Job{attempt: 7}
      assert VerifyAttachment.backoff(job) <= 660
    end
  end

  describe "sweep" do
    defp age!(att, minutes, set \\ []) do
      {1, _} =
        Repo.update_all(
          from(a in Attachment, where: a.id == ^att.id),
          [
            set:
              [verify_requested_at: DateTime.add(DateTime.utc_now(), -minutes * 60, :second)] ++
                set
          ],
          skip_tenant_check: true
        )

      raw(att.id)
    end

    test "a stuck pending row gets a job; a second run while it lives counts nothing",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes") |> age!(80)

      assert %{enqueued: 1} = Verify.sweep()
      assert [%{args: %{"attachment_id" => id} = args}] = all_enqueued(worker: VerifyAttachment)
      assert id == att.id
      refute Map.has_key?(args, "give_up")
      assert raw(att.id).verify_reenqueues == 1

      # Re-aged as if the job sat there: the insert is a unique conflict.
      _ = age!(att, 80)
      assert %{enqueued: 0} = Verify.sweep()
      assert raw(att.id).verify_reenqueues == 1
      assert length(all_enqueued(worker: VerifyAttachment)) == 1
    end

    test "a fresh pending row is left alone", %{user: user, vault: vault} do
      _ = pending!(user, vault, "a.png", "bytes")
      assert %{enqueued: 0} = Verify.sweep()
      assert all_enqueued(worker: VerifyAttachment) == []
    end

    test "after 3 counted re-enqueues the give-up names the reason and ends the row false",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes") |> age!(80, verify_reenqueues: 3)

      assert %{enqueued: 1} = Verify.sweep()
      assert [%{args: %{"give_up" => true} = args}] = all_enqueued(worker: VerifyAttachment)

      stub(Engram.MockStorage, :get_range_version, fn _, _, _, _ ->
        {:error, {:http_error, 403, %{body: "AccessDenied"}}}
      end)

      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      assert :ok = perform_job(VerifyAttachment, args)
      assert %{verified: false, verify_failure: :s3_forbidden} = raw(att.id)
      assert_receive %Phoenix.Socket.Broadcast{payload: %{"blob_missing" => true}}
    end

    test "a row at 4 re-enqueues whose give-up missed gets another give-up",
         %{user: user, vault: vault} do
      _ = pending!(user, vault, "a.png", "bytes") |> age!(80, verify_reenqueues: 4)
      assert %{enqueued: 1} = Verify.sweep()
      assert [%{args: %{"give_up" => true}}] = all_enqueued(worker: VerifyAttachment)
    end

    test "pages through every stuck row in one run", %{user: user, vault: vault} do
      ids =
        Engram.Fixtures.insert_attachments!(
          user,
          vault,
          for(n <- 1..250, do: %{"path" => "bulk/#{n}.png"})
        )

      old = DateTime.add(DateTime.utc_now(), -80 * 60, :second)

      {250, _} =
        Repo.update_all(
          from(a in Attachment, where: a.id in ^ids),
          [set: [verified: nil, verify_requested_at: old]],
          skip_tenant_check: true
        )

      assert %{enqueued: 250} = Verify.sweep()
      assert length(all_enqueued(worker: VerifyAttachment)) == 250

      assert Repo.all(from(a in Attachment, where: a.id in ^ids, select: a.verify_reenqueues),
               skip_tenant_check: true
             )
             |> Enum.all?(&(&1 == 1))

      assert %{enqueued: 0} = Verify.sweep()
    end

    test "the oldest live pending age is reported; tombstones are not counted",
         %{user: user, vault: vault} do
      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :attachments, :verify_pending]])

      live = pending!(user, vault, "live.png", "bytes") |> age!(30)
      gone = pending!(user, vault, "gone.png", "bytes") |> age!(90)
      :ok = Attachments.delete_attachment(user, vault, "gone.png")

      _ = Verify.sweep()

      assert_receive {[:engram, :attachments, :verify_pending], ^ref, %{oldest_age_s: age}, _}
      assert_in_delta age, 30 * 60, 5
      _ = {live, gone}
    end

    # What is asserted is that the reads are bounded by pending rows, never
    # a scan of all attachments. On a near-empty test table the planner may
    # pick either pending index for the aggregate (both carry the predicate).
    #
    # The table holds prod's shape: many verified live rows, one pending.
    # On an EMPTY table every index whose predicate the query implies costs
    # the same (attachments_folder_ref_live, WHERE deleted_at IS NULL, tied
    # at 8.14 on CI run 48715798502), so the pick fell to physical leftovers
    # of earlier tests in the partition (#2934). `fresh: true` drops those.
    test "the alert and the page read use a pending partial index",
         %{user: user, vault: vault} do
      verified = for i <- 1..40, do: upload!(user, vault, "ok-#{i}.png", "v#{i}").id

      Repo.update_all(
        from(a in Attachment, where: a.id in ^verified),
        [set: [verified: true]],
        skip_tenant_check: true
      )

      _ = pending!(user, vault, "pending.png", "bytes")

      for sql <- [Verify.oldest_pending_sql(), Verify.stuck_page_sql()] do
        plan =
          Engram.QueryPlan.generic_plan(sql,
            analyze: ["attachments"],
            bitmapscan: false,
            fresh: true
          )

        assert plan =~ ~r/attachments_verify_pending_(requested|user)/, plan
      end
    end
  end

  describe "operator re-verify" do
    defp fail!(att, reason, set \\ []) do
      {1, _} =
        Repo.update_all(
          from(a in Attachment, where: a.id == ^att.id),
          [set: [verified: false, verify_failure: reason, verify_requested_at: nil] ++ set],
          skip_tenant_check: true
        )

      raw(att.id)
    end

    test "a given-up row goes pending with a job, and its verdict is announced",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes") |> fail!(:s3_forbidden)
      before = raw(att.id)

      assert {:ok, %{requeued: [id], needs_reupload: []}} = Verify.reverify({:attachment, att.id})
      assert id == att.id
      row = raw(att.id)
      assert is_nil(row.verified)
      assert row.seq == before.seq
      assert [%{args: args}] = all_enqueued(worker: VerifyAttachment)

      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      assert :ok = perform_job(VerifyAttachment, args)
      assert raw(att.id).verified == true
      assert_receive %Phoenix.Socket.Broadcast{payload: %{"event_type" => "upsert"}}
    end

    test "real verdicts need force", %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes") |> fail!(:hash_mismatch)

      assert {:ok, %{requeued: [], needs_reupload: []}} = Verify.reverify({:user, user.id})
      assert raw(att.id).verified == false

      assert {:ok, %{requeued: [_]}} = Verify.reverify({:user, user.id}, force: true)
      assert is_nil(raw(att.id).verified)
    end

    test "a row hashed under an older key is listed for re-upload, never re-verified",
         %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes")
      att = fail!(att, :hash_mismatch, content_hash_key_version: att.content_hash_key_version - 1)

      assert {:ok, %{requeued: [], needs_reupload: [id]}} =
               Verify.reverify({:attachment, att.id}, force: true)

      assert id == att.id
      assert %{verified: false, verify_failure: :needs_reupload} = raw(att.id)
      assert all_enqueued(worker: VerifyAttachment) == []
    end

    test "refused while a rotation holds the user", %{user: user, vault: vault} do
      att = pending!(user, vault, "a.png", "bytes") |> fail!(:s3_missing)

      {1, _} =
        Repo.update_all(
          from(u in Engram.Accounts.User, where: u.id == ^user.id),
          [set: [dek_rotation_locked_at: DateTime.utc_now()]],
          skip_tenant_check: true
        )

      assert {:error, :rotation_in_progress} = Verify.reverify({:attachment, att.id})
      assert raw(att.id).verified == false
    end
  end

  describe "content_hash v2" do
    test "the server route and the chunked route hash a file the same", %{
      user: user,
      vault: vault
    } do
      bytes = :crypto.strong_rand_bytes(9_000)
      server = upload!(user, vault, "s.bin", bytes)

      {:ok, up} =
        Uploads.start(user, vault, %{
          "path" => "c.bin",
          "size_bytes" => byte_size(bytes)
        })

      {:ok, _} = Uploads.put_part(user, vault, up.id, 1, bytes)
      {:ok, chunked} = Uploads.complete(user, vault, up.id)

      {:ok, key} = Crypto.dek_content_hash_key(Crypto.fresh_user(user))
      expected = Attachments.content_hash(key, SegmentedCipher.plaintext_digest([bytes]))

      assert server.content_hash == expected
      assert chunked.content_hash == expected
      assert raw(server.id).content_hash_version == 2
      assert raw(chunked.id).content_hash_version == 2
      assert raw(server.id).content_hash_key_version == RotationGate.dek_version(user.id)
      assert raw(chunked.id).content_hash_key_version == RotationGate.dek_version(user.id)
      assert is_binary(raw(server.id).storage_version_id)
      assert is_binary(raw(chunked.id).storage_version_id)
    end
  end
end
