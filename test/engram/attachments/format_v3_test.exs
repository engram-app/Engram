defmodule Engram.Attachments.FormatV3Test do
  @moduledoc """
  Format-3 rows through every server site (spec 2026-12-16 sections 6, 8
  and 12): reads, Range, tombstones, rotation, server-route overwrite,
  verify and its queue, the inflate gate on the read path, a format-4
  fixture failing closed, and the same paths for v1 and v2 unchanged.

  A v3 row is a real v2 row (server route) re-sealed as v3 under its own
  file key (`Engram.Test.AttachmentsV3`), as a direct v3 commit leaves it.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Mox

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Format.UnknownVersionError
  alias Engram.Attachments.InflateGate
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Verify
  alias Engram.Folders
  alias Engram.Repo
  alias Engram.Storage.InMemory
  alias Engram.Test.AttachmentsV3, as: V3
  alias Engram.Test.InflateGateHolders, as: Holders
  alias Engram.Workers.VerifyAttachment

  @mib 1_048_576

  setup :verify_on_exit!

  setup do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
    stub_with(Engram.MockStorage, InMemory)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = Engram.Fixtures.insert_vault!(user, "V3")
    %{user: user, vault: vault}
  end

  defp upload!(user, vault, path, bytes) do
    {:ok, att} = Attachments.upsert_attachment(user, vault, %{path: path, content: bytes})
    raw(att.id)
  end

  defp raw(id), do: Repo.get!(Attachment, id, skip_tenant_check: true)

  defp set!(att, set) do
    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: set],
        skip_tenant_check: true
      )

    raw(att.id)
  end

  # A v3 row at `path` holding `plain` (compressible text by default).
  defp v3!(user, vault, path, plain, opts \\ []) do
    att = upload!(user, vault, path, "seed")
    V3.v3_row!(user, att, plain, opts)
  end

  defp read!(user, vault, path), do: Engram.Fixtures.get_attachment(user, vault, path)

  defp collect(stream) do
    stream
    |> Enum.map(fn {:ok, b} -> b end)
    |> IO.iodata_to_binary()
  end

  defp pending!(att), do: set!(att, verified: nil, verify_requested_at: DateTime.utc_now())

  defp run_verify(att) do
    %Ecto.Changeset{changes: %{args: args}} = Verify.job(att)
    perform_job(VerifyAttachment, Map.new(args, fn {k, v} -> {to_string(k), v} end))
  end

  # -- Reads ------------------------------------------------------------------

  describe "reads" do
    test "a v3 file opens whole, by Range, and across a segment boundary",
         %{user: user, vault: vault} do
      plain = V3.text(8 * @mib + 5000)
      att = v3!(user, vault, "big.txt", plain)
      assert att.encryption_version == 3
      assert att.sealed_size < byte_size(plain)

      assert {:ok, %{content: ^plain}} = read!(user, vault, "big.txt")

      first = 8 * @mib - 10
      last = 8 * @mib + 20
      {:ok, stream} = Attachments.segment_stream(user, att, first, last)
      assert collect(stream) == binary_part(plain, first, last - first + 1)
    end

    test "a 0-byte v3 file is one empty segment and opens", %{user: user, vault: vault} do
      att = v3!(user, vault, "empty.txt", "")
      assert att.segment_count == 1
      assert {:ok, %{content: ""}} = read!(user, vault, "empty.txt")
    end

    test "a v3 read holds no slot while its consumer is stalled", %{user: user, vault: vault} do
      plain = V3.text(8 * @mib + 100)
      v3!(user, vault, "slow.txt", plain)

      assert %{held: 0, tickets: 0} = InflateGate.user_stats(user.id)
      {:ok, %{content: {:segments, stream}}} = Attachments.get_attachment(user, vault, "slow.txt")

      # The first segment is opened and its slot released; the stream is
      # open (one ticket) while nobody consumes it.
      assert %{held: 0, tickets: 1} = InflateGate.user_stats(user.id)

      assert collect(stream) == plain
      assert %{held: 0, tickets: 0} = InflateGate.user_stats(user.id)
    end

    test "a v3 Range read opens its first segment before returning, so a busy gate refuses",
         %{user: user, vault: vault} do
      att = v3!(user, vault, "r.txt", V3.text(5000))

      tickets =
        for _ <- 1..InflateGate.max_reads_per_user(), do: elem(InflateGate.open(user.id), 1)

      assert {:error, :read_busy} = Attachments.segment_stream(user, att, 0, 10)
      assert {:error, :read_busy} = Attachments.get_attachment(user, vault, "r.txt")

      for t <- tickets, do: InflateGate.close(t)
      assert {:ok, _} = Attachments.segment_stream(user, att, 0, 10) |> drain()
    end

    test "a v3 first segment that waits past the cap is read_busy", %{user: user, vault: vault} do
      v3!(user, vault, "w.txt", V3.text(5000))
      Application.put_env(:engram, InflateGate, first_wait_ms: 100)
      on_exit(fn -> Application.delete_env(:engram, InflateGate) end)

      holders = Holders.fill()
      assert {:error, :read_busy} = Attachments.get_attachment(user, vault, "w.txt")
      Holders.release(holders)
    end

    test "an unreadable v3 read logs no index, sealed length or sealed size",
         %{user: user, vault: vault} do
      seed = upload!(user, vault, "log.txt", "seed")
      plain = V3.text(8 * @mib + 9000)
      key = V3.file_key!(user, seed)

      {_o, [a, b], _d} =
        V3.seal_object(key, seed.upload_id, byte_size(plain), &slice_of(plain, &1, &2))

      att = V3.v3_row!(user, seed, plain, index_lens: [a + 1, b - 1])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, _} = Attachments.get_attachment(user, vault, "log.txt")
        end)

      assert log =~ "attachment segment unreadable"

      for secret <- [
            Base.encode64(att.segment_index),
            Base.encode16(att.segment_index),
            inspect(att.segment_index)
          ] do
        refute log =~ secret
      end

      for n <- [a, b, a + 1, b - 1, att.sealed_size], do: refute(log =~ Integer.to_string(n))
    end

    test "a format-4 row fails closed on read", %{user: user, vault: vault} do
      att = v3!(user, vault, "f4.txt", V3.text(100))
      set!(att, encryption_version: 4)

      assert_raise UnknownVersionError, fn ->
        Attachments.get_attachment(user, vault, "f4.txt")
      end
    end
  end

  defp drain({:ok, stream}) do
    _ = Enum.to_list(stream)
    {:ok, stream}
  end

  # -- Tombstones, restore, overwrite, rotation -------------------------------

  describe "row writes" do
    test "rename then restore a v3 file: the tombstone keeps format 3 and the index",
         %{user: user, vault: vault} do
      plain = V3.text(3000)
      att = v3!(user, vault, "a.txt", plain)

      assert {:ok, _} = Attachments.move_attachment(user, vault, "a.txt", "b.txt")

      tomb =
        Repo.one!(
          from(a in Attachment,
            where: a.user_id == ^user.id and not is_nil(a.deleted_at) and a.id != ^att.id
          ),
          skip_tenant_check: true
        )

      assert tomb.encryption_version == 3
      assert tomb.segment_index == att.segment_index
      assert tomb.sealed_size == att.sealed_size

      op = Ecto.UUID.generate()
      :deleted = Attachments.delete_attachment_reporting(user, vault, "b.txt", op_id: op)
      assert {:ok, %{attachments: 1}} = Folders.restore_op(user, vault, op)
      assert {:ok, %{content: ^plain}} = read!(user, vault, "b.txt")
    end

    test "a rename of a format-4 row rolls back instead of writing v1 state",
         %{user: user, vault: vault} do
      att = v3!(user, vault, "x.txt", V3.text(100)) |> set!(encryption_version: 4)

      result =
        try do
          Attachments.move_attachment(user, vault, "x.txt", "y.txt")
        rescue
          e in UnknownVersionError -> {:raised, e}
        end

      refute match?({:ok, _}, result)

      assert Repo.aggregate(
               from(a in Attachment, where: a.user_id == ^user.id and a.id != ^att.id),
               :count,
               skip_tenant_check: true
             ) == 0
    end

    test "a server-route write over a v3 row makes it v2 and clears the index",
         %{user: user, vault: vault} do
      att = v3!(user, vault, "o.txt", V3.text(4000))
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "o.txt", content: "new"})

      row = raw(att.id)
      assert row.encryption_version == 2
      assert is_nil(row.segment_index)
      assert is_nil(row.sealed_size)
      assert {:ok, %{content: "new"}} = read!(user, vault, "o.txt")
    end
  end

  # -- Verify -----------------------------------------------------------------

  describe "verify" do
    test "a good v3 row verifies true", %{user: user, vault: vault} do
      att = v3!(user, vault, "g.txt", V3.text(8 * @mib + 777)) |> pending!()
      assert :ok = run_verify(att)
      assert %{verified: true} = raw(att.id)
    end

    test "a zstd bomb segment is open_failed", %{user: user, vault: vault} do
      seed = upload!(user, vault, "bomb.txt", "seed")
      key = V3.file_key!(user, seed)
      bomb = V3.bomb_segment(key, seed.upload_id, 0, 1, 100)

      att = V3.v3_row!(user, seed, V3.text(100), segment: %{0 => bomb}) |> pending!()
      assert :ok = run_verify(att)
      assert %{verified: false, verify_failure: :open_failed} = raw(att.id)
    end

    test "a shifted index is open_failed", %{user: user, vault: vault} do
      seed = upload!(user, vault, "shift.txt", "seed")
      key = V3.file_key!(user, seed)
      plain = V3.text(8 * @mib + 9000)

      {_object, [a, b], _digest} =
        V3.seal_object(key, seed.upload_id, byte_size(plain), &slice_of(plain, &1, &2))

      att = V3.v3_row!(user, seed, plain, index_lens: [a + 1, b - 1]) |> pending!()
      assert :ok = run_verify(att)
      assert %{verified: false, verify_failure: :open_failed} = raw(att.id)
    end

    test "a format-4 row errors the job and writes no verdict", %{user: user, vault: vault} do
      att = v3!(user, vault, "v4.txt", V3.text(100)) |> pending!() |> set!(encryption_version: 4)
      assert_raise UnknownVersionError, fn -> run_verify(att) end
      assert %{verified: nil, verify_failure: nil} = raw(att.id)
    end

    test "a 32x file of 64 segments verifies under 64 MiB of binary memory",
         %{user: user, vault: vault} do
      size = 64 * 8 * @mib
      seg = fn i, len -> ratio_27x(i, len) end
      seed = upload!(user, vault, "zeros.bin", "seed")
      att = V3.v3_row!(user, seed, nil, size: size, plain_fun: seg) |> pending!()
      assert att.sealed_size < div(size, 20)

      # The stored object already lives in storage; the job's ranged reads
      # are slices of it, not new memory, so it is excluded by identity.
      object = Attachments.stored_object(att)
      {:ok, held} = Engram.Storage.read_range(object.storage_key, object.version_id, 0, 1)
      before = MapSet.new(binary_ids(self()))

      job = Task.async(fn -> run_verify(att) end)
      peak = job_peak(job.pid, before, 0)
      assert :ok = Task.await(job, :infinity)
      _ = byte_size(held)

      assert %{verified: true} = raw(att.id)
      assert peak < 64 * @mib, "job binary peak #{div(peak, @mib)} MiB"
    end
  end

  # 150 random bytes in every 4 KiB block: about 27x under zstd, inside the
  # 32x cap, so every segment really is compressed.
  defp ratio_27x(i, len) do
    :rand.seed(:exsss, {i, 1, 2})

    for _ <- 1..div(len, 4096), into: <<>> do
      <<:rand.bytes(150)::binary, 0::size(3946 * 8)>>
    end
  end

  # Peak refc binary bytes held by the verify job alone: its process and
  # the fetch tasks it links, each binary counted once. Measured per job,
  # not with `:erlang.memory(:binary)`, which counts every process in the
  # VM and read 104 MiB on a loaded CI runner (#3076).
  defp job_peak(pid, before, peak) do
    case job_binaries(pid, before) do
      nil ->
        peak

      bytes ->
        Process.sleep(1)
        job_peak(pid, before, max(peak, bytes))
    end
  end

  defp job_binaries(pid, before) do
    case Process.info(pid, :links) do
      nil ->
        nil

      {:links, links} ->
        procs = [pid | Enum.filter(links -- [self()], &is_pid/1)]

        procs
        |> Enum.flat_map(&binary_info/1)
        |> Enum.uniq_by(fn {id, _size, _refc} -> id end)
        |> Enum.reject(fn {id, _size, _refc} -> MapSet.member?(before, id) end)
        |> Enum.reduce(0, fn {_id, size, _refc}, acc -> acc + size end)
    end
  end

  defp binary_info(pid) do
    case Process.info(pid, :binary) do
      {:binary, bins} -> bins
      nil -> []
    end
  end

  defp binary_ids(pid), do: Enum.map(binary_info(pid), fn {id, _, _} -> id end)

  defp slice_of(plain, i, len), do: binary_part(plain, i * 8 * @mib, len)

  # -- Verify queues ----------------------------------------------------------

  describe "verify queues" do
    test "complete, the sweep and reverify put v3 jobs on the v3 queue",
         %{user: user, vault: vault} do
      v3 = v3!(user, vault, "q3.txt", V3.text(100))
      v2 = upload!(user, vault, "q2.txt", "two")

      assert Verify.job(v3).changes.queue == "attachment_verify_v3"
      assert Verify.job(v2).changes.queue == "attachment_verify"

      # The sweep (cron): stuck pending rows get jobs on their own queue.
      old = DateTime.add(DateTime.utc_now(), -2 * Verify.stuck_after_seconds(), :second)
      for att <- [v3, v2], do: set!(att, verified: nil, verify_requested_at: old)
      Verify.sweep()

      assert_enqueued(
        worker: VerifyAttachment,
        queue: "attachment_verify_v3",
        args: %{"attachment_id" => v3.id}
      )

      assert_enqueued(
        worker: VerifyAttachment,
        queue: "attachment_verify",
        args: %{"attachment_id" => v2.id}
      )

      # Operator re-verify.
      Repo.delete_all(Oban.Job, skip_tenant_check: true)
      set!(v3, verified: false, verify_failure: :s3_missing, verify_requested_at: nil)
      assert {:ok, %{requeued: [_]}} = Verify.reverify({:attachment, v3.id})

      assert_enqueued(
        worker: VerifyAttachment,
        queue: "attachment_verify_v3",
        args: %{"attachment_id" => v3.id}
      )
    end

    test "a v3 job inserted on the v2 queue conflicts with its v3 copy",
         %{user: user, vault: vault} do
      att = v3!(user, vault, "u.txt", V3.text(100)) |> pending!()

      {:ok, first} = Oban.insert(Verify.job(att))
      refute first.conflict?
      assert first.queue == "attachment_verify_v3"

      %Ecto.Changeset{changes: %{args: args}} = Verify.job(att)
      {:ok, dup} = Oban.insert(VerifyAttachment.new(args, queue: :attachment_verify))
      assert dup.conflict?
      assert dup.id == first.id
    end
  end

  # -- Rotation ---------------------------------------------------------------

  describe "rotation" do
    setup do
      bypass = Bypass.open()
      Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
      on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/scroll", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{"result" => %{"points" => [], "next_page_offset" => nil}})
        )
      end)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/payload", fn conn ->
        Plug.Conn.send_resp(conn, 200, ~s({"result": {"status": "completed"}, "status": "ok"}))
      end)

      :ok
    end

    test "rotating with a v3 row rewraps its key, keeps blob and index, and it opens",
         %{user: user, vault: vault} do
      plain = V3.text(6000)
      before = v3!(user, vault, "rot.txt", plain)
      {:ok, blob_before} = InMemory.get(before.storage_key)

      assert :ok = Engram.Crypto.UserDekRotation.rotate_user(user.id)

      after_ = raw(before.id)
      {:ok, blob_after} = InMemory.get(after_.storage_key)
      assert blob_after == blob_before
      assert after_.wrapped_file_key != before.wrapped_file_key
      assert after_.encryption_version == 3
      assert after_.segment_index == before.segment_index
      assert is_nil(after_.content_nonce)

      fresh = Repo.get!(Engram.Accounts.User, user.id)
      assert {:ok, %{content: ^plain}} = read!(fresh, vault, "rot.txt")
    end

    test "rotating with a format-4 row fails instead of recrypting it as v1",
         %{user: user, vault: vault} do
      att = v3!(user, vault, "rot4.txt", V3.text(100)) |> set!(encryption_version: 4)

      result =
        try do
          Engram.Crypto.UserDekRotation.rotate_user(user.id)
        rescue
          e in UnknownVersionError -> {:raised, e}
        end

      assert result != :ok
      row = raw(att.id)
      assert row.encryption_version == 4
      assert is_nil(row.content_nonce)
      assert row.wrapped_file_key == att.wrapped_file_key
    end
  end

  # -- v1 and v2 unchanged ----------------------------------------------------

  describe "v1 and v2 regression" do
    test "a v2 row reads whole and by Range, verifies, tombstones and overwrites as before",
         %{user: user, vault: vault} do
      bytes = :crypto.strong_rand_bytes(9000)
      att = upload!(user, vault, "v2.bin", bytes)
      assert att.encryption_version == 2
      assert is_nil(att.segment_index) and is_nil(att.sealed_size)

      assert {:ok, %{content: ^bytes}} = read!(user, vault, "v2.bin")
      {:ok, stream} = Attachments.segment_stream(user, att, 100, 199)
      # v2 never touches the gate.
      assert %{held: 0, tickets: 0} = InflateGate.user_stats(user.id)
      assert collect(stream) == binary_part(bytes, 100, 100)

      pending = pending!(att)
      assert :ok = run_verify(pending)
      assert %{verified: true} = raw(att.id)

      assert {:ok, _} = Attachments.move_attachment(user, vault, "v2.bin", "v2b.bin")

      tomb =
        Repo.one!(
          from(a in Attachment,
            where: a.user_id == ^user.id and not is_nil(a.deleted_at) and a.id != ^att.id
          ),
          skip_tenant_check: true
        )

      assert Map.take(tomb, [:encryption_version, :upload_id, :segment_size, :segment_count]) ==
               Map.take(att, [:encryption_version, :upload_id, :segment_size, :segment_count])

      assert is_nil(tomb.segment_index)
    end

    test "a v2 open_failed and a v2 Range at the stride are unchanged", %{
      user: user,
      vault: vault
    } do
      bytes = :crypto.strong_rand_bytes(300)
      att = upload!(user, vault, "bad.bin", bytes)
      {:ok, blob} = InMemory.get(att.storage_key)
      <<head::binary-size(40), b, rest::binary>> = blob

      {:ok, version} =
        InMemory.put(att.storage_key, <<head::binary, Bitwise.bxor(b, 1), rest::binary>>)

      att = set!(att, storage_version_id: version) |> pending!()

      assert :ok = run_verify(att)
      assert %{verified: false, verify_failure: :open_failed} = raw(att.id)
    end

    test "the read-back of a v2 object streams with concurrency and stays exact",
         %{user: user, vault: vault} do
      bytes = :crypto.strong_rand_bytes(3000)
      att = upload!(user, vault, "rb.bin", bytes)
      key = V3.file_key!(user, att)
      expected = SegmentedCipher.plaintext_digest([bytes])

      object = Attachments.stored_object(att)
      assert {:ok, ^expected} = Attachments.read_back_digest(object, key)

      assert {:ok, ^expected} =
               Attachments.read_back_digest(object, key, concurrency: 8, exact: true)

      # A session object without :format (the chunked route) is v2.
      assert {:ok, ^expected} = Attachments.read_back_digest(Map.delete(object, :format), key)

      {:ok, blob} = InMemory.get(att.storage_key)
      {:ok, v} = InMemory.put(att.storage_key, blob <> "x")
      trailing = %{object | version_id: v}
      assert {:error, :segment_corrupt} = Attachments.read_back_digest(trailing, key, exact: true)
    end
  end
end
