defmodule Engram.Attachments.DirectV3Test do
  @moduledoc """
  Direct uploads in attachment format v3 (spec
  `docs/superpowers/specs/2026-12-16-attachments-v3-compression.md`
  sections 5, 6, 8, 9 and 12): the server's plan at start, part URLs signed
  for planned lengths, complete against the plan, the hourly budget, the
  verify lane's backpressure, the write and read flags, and download
  targets with `formats` and the segment index cap. Plus the v2 regression:
  with both flags at their defaults and `format` omitted, a v2 round
  answers exactly as before.

  The client is played here: it seals each segment with
  `Native.segment_seal_v3/5` under its own key and upload id, sends the
  sealed lengths, then PUTs the parts of the plan it is given.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.Test.RandomText

  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Direct
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Attachments.Uploads
  alias Engram.Attachments.VerifyLane
  alias Engram.Native
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory
  alias Engram.Workers.AttachmentUploadExpiry
  alias Engram.Workers.VerifyAttachment

  @mib 1024 * 1024
  @gib 1024 * @mib
  @part 8 * @mib
  @v3_queue "attachment_verify_v3"
  @multipart_table :engram_test_storage_in_memory_multipart

  setup do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:attachments_v3, true)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    insert(:user_limit_override, user: user, key: "max_file_bytes", value: %{"v" => 1024 * @mib})
    vault = Engram.Fixtures.insert_vault!(user, "Direct v3")
    %{user: user, vault: vault}
  end

  # ── The client ─────────────────────────────────────────────────────

  defp plain_len(size, i), do: min(@part, size - i * @part) |> max(0)

  defp floor_len(size, i), do: 29 + div(plain_len(size, i) + 31, 32)

  # A v3 file sealed the way a client does: its own key and upload id.
  defp sealed_v3(bytes, opts \\ []) do
    key = Keyword.get(opts, :key, SegmentedCipher.new_file_key())
    id = Keyword.get(opts, :id, Ecto.UUID.generate())
    size = byte_size(bytes)
    {:ok, _ps, count} = SegmentedCipher.layout(size)

    segments =
      for i <- 0..(count - 1) do
        plain = binary_part(bytes, min(i * @part, size), plain_len(size, i))
        sealed = Native.segment_seal_v3(plain, key, Ecto.UUID.dump!(id), i, count)
        assert is_binary(sealed)
        sealed
      end

    %{
      id: id,
      key: key,
      segments: segments,
      lens: Enum.map(segments, &byte_size/1),
      size: size,
      digest: SegmentedCipher.plaintext_digest([bytes])
    }
  end

  defp item_v3(file, path, extra \\ %{}) do
    Map.merge(
      %{
        "client_upload_id" => file.id,
        "path" => path,
        "size_bytes" => file.size,
        "mtime" => 1.0,
        "file_key" => Base.encode64(file.key),
        "format" => 3,
        "sealed_lens" => file.lens
      },
      extra
    )
  end

  defp start_v3!(user, vault, file, path) do
    assert {:ok, [{:ok, session}]} = Direct.start(user, vault, [item_v3(file, path)])
    session
  end

  # The bytes of plan part `p`: its segments, in order.
  defp part_body(file, %{first_seg: first, last_seg: last}),
    do: file.segments |> Enum.slice(first..last//1) |> IO.iodata_to_binary()

  defp b64sum(body), do: Base.encode64(:crypto.hash(:sha256, body))

  defp put_parts!(user, vault, file, parts) do
    for p <- parts do
      body = part_body(file, p)

      assert {:ok, %{urls: [%{n: n, url: url}]}} =
               Direct.part_urls(user, vault, file.id, [%{"n" => p.n, "sha256" => b64sum(body)}])

      assert n == p.n
      assert {:ok, _etag} = InMemory.put_presigned(url, body)
    end

    :ok
  end

  defp complete(user, vault, file) do
    {:ok, [result]} =
      Direct.complete(user, vault, [
        %{"upload_id" => file.id, "plaintext_digest" => Base.encode64(file.digest)}
      ])

    result
  end

  defp upload_v3!(user, vault, path, bytes, opts \\ []) do
    file = sealed_v3(bytes, opts)
    session = start_v3!(user, vault, file, path)
    :ok = put_parts!(user, vault, file, session.parts)
    assert {:ok, %Attachment{} = att} = complete(user, vault, file)
    {file, raw(att.id)}
  end

  # A v2 file, the shipped client's way.
  defp sealed_v2(bytes) do
    key = SegmentedCipher.new_file_key()
    id = Ecto.UUID.generate()
    {:ok, ps, count} = SegmentedCipher.layout(byte_size(bytes))

    parts =
      for i <- 0..(count - 1) do
        plain =
          if bytes == "",
            do: "",
            else: binary_part(bytes, i * ps, min(ps, byte_size(bytes) - i * ps))

        SegmentedCipher.seal_segment(plain, key, id, i, count)
      end

    %{
      id: id,
      key: key,
      parts: parts,
      size: byte_size(bytes),
      digest: SegmentedCipher.plaintext_digest([bytes])
    }
  end

  defp item_v2(file, path, extra \\ %{}) do
    Map.merge(
      %{
        "client_upload_id" => file.id,
        "path" => path,
        "size_bytes" => file.size,
        "mtime" => 1.0,
        "file_key" => Base.encode64(file.key),
        "part_sha256" => Enum.map(file.parts, &b64sum/1)
      },
      extra
    )
  end

  defp raw(id), do: Repo.get!(Attachment, id, skip_tenant_check: true)
  defp session(id), do: Repo.get(Upload, id, skip_tenant_check: true)

  defp multipart_count do
    case :ets.whereis(@multipart_table) do
      :undefined -> 0
      _ -> :ets.info(@multipart_table, :size)
    end
  end

  defp set!(%Attachment{id: id}, set) do
    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^id), [set: set],
        skip_tenant_check: true
      )

    raw(id)
  end

  # A completed v3 session of `bytes` started at `at`: what an earlier start
  # (any node's) leaves in the budget's sum.
  defp budget_row!(user, vault, bytes, at \\ DateTime.utc_now(:second)) do
    # Upload timestamps are :utc_datetime (no microseconds); `ago/1` is usec
    # for Oban's columns.
    at = DateTime.truncate(at, :second)
    id = Ecto.UUID.generate()

    {1, _} =
      Repo.insert_all(
        Upload,
        [
          %{
            id: id,
            user_id: user.id,
            vault_id: vault.id,
            attachment_id: Ecto.UUID.generate(),
            path_hmac: :crypto.strong_rand_bytes(32),
            path_ciphertext: "ct",
            path_nonce: :crypto.strong_rand_bytes(12),
            mime_type: "text/plain",
            size_bytes: bytes,
            part_count: 1,
            storage_key: "k/#{id}",
            s3_upload_id: "s3-#{id}",
            wrapped_file_key: "w",
            file_key_nonce: "n",
            dek_version: 1,
            direct: true,
            format: 3,
            part_size: 8 * 1024 * 1024,
            part_plan: <<0::32, 29::32>>,
            sealed_size: 29,
            segment_index: "i",
            completed_at: at,
            inserted_at: at,
            updated_at: at
          }
        ],
        skip_tenant_check: true
      )

    id
  end

  defp lane_job!(state, size_bytes, scheduled_at) do
    %{"attachment_id" => Ecto.UUID.generate(), "size_bytes" => size_bytes}
    |> Oban.Job.new(worker: VerifyAttachment, queue: @v3_queue)
    |> Ecto.Changeset.put_change(:state, state)
    |> Ecto.Changeset.put_change(:scheduled_at, scheduled_at)
    |> Repo.insert!()
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  # ── Start and the plan ─────────────────────────────────────────────

  describe "start" do
    test "answers the server's plan and no URL; the session holds plan, sealed size and index",
         %{user: user, vault: vault} do
      bytes = random_text(2 * @part + 100)
      file = sealed_v3(bytes)
      session = start_v3!(user, vault, file, "notes/big.csv")

      assert session.format == 3
      refute Map.has_key?(session, :urls)
      refute Map.has_key?(session, :part_size)
      assert session.part_count == length(session.parts)

      # Every segment in exactly one part, in order; each part's length the
      # sum of its segments.
      assert hd(session.parts).first_seg == 0
      assert List.last(session.parts).last_seg == 2

      for p <- session.parts do
        assert p.len == file.lens |> Enum.slice(p.first_seg..p.last_seg//1) |> Enum.sum()
      end

      up = session(file.id)
      assert up.format == 3
      # NOT NULL column: a v3 session stores its plaintext segment size (the
      # v2 constant), never read as a sealed stride (the plan is).
      assert up.part_size == @part
      assert up.part_count == length(session.parts)
      assert up.sealed_size == Enum.sum(file.lens)
      assert byte_size(up.segment_index) == 4 + 4 * 3 + 28

      # The lengths are stored sealed under the file key, never in clear.
      clear = for l <- file.lens, into: <<>>, do: <<l::32>>
      refute :binary.match(up.segment_index, clear) != :nomatch

      assert {:ok, entries} =
               Native.segment_index_open(
                 up.segment_index,
                 file.key,
                 Ecto.UUID.dump!(file.id),
                 file.size
               )

      assert Enum.map(entries, &elem(&1, 1)) == file.lens
    end

    test "plan refusals: wrong count, under the floor, over plain_len + 29, before any S3 call",
         %{user: user, vault: vault} do
      size = @part + 10
      file = sealed_v3(random_text(size))
      [l0, l1] = file.lens
      before = multipart_count()

      for lens <- [
            [l0],
            [l0, l1, 29],
            [floor_len(size, 0) - 1, l1],
            [l0, floor_len(size, 1) - 1],
            [plain_len(size, 0) + 30, l1],
            [l0, plain_len(size, 1) + 30]
          ] do
        assert {:ok, [{:error, :bad_segment_plan}]} =
                 Direct.start(user, vault, [item_v3(file, "a.csv", %{"sealed_lens" => lens})]),
               "lens #{inspect(lens)}"
      end

      assert multipart_count() == before
      refute session(file.id)
    end

    test "the plan bounds the extremes: floor and plain_len + 29 are both accepted",
         %{user: user, vault: vault} do
      size = @part + 10
      key = SegmentedCipher.new_file_key()

      for {lens, n} <- [
            {[floor_len(size, 0), floor_len(size, 1)], 1},
            {[plain_len(size, 0) + 29, plain_len(size, 1) + 29], 2}
          ] do
        file = %{id: Ecto.UUID.generate(), key: key, lens: lens, size: size}
        assert {:ok, [{:ok, s}]} = Direct.start(user, vault, [item_v3(file, "x#{n}.csv")])
        assert s.format == 3
      end
    end

    test "a v3 item may not carry part digests, and its sealed_lens must be u32",
         %{user: user, vault: vault} do
      file = sealed_v3(random_text(100))

      assert {:ok, [{:error, {:invalid, :part_sha256}}]} =
               Direct.start(user, vault, [
                 item_v3(file, "a.csv", %{"part_sha256" => [b64sum("x")]})
               ])

      assert {:ok, [{:error, {:invalid, :sealed_lens}}]} =
               Direct.start(user, vault, [item_v3(file, "a.csv", %{"sealed_lens" => [-1]})])

      assert {:ok, [{:error, {:invalid, :sealed_lens}}]} =
               Direct.start(user, vault, [
                 item_v3(file, "a.csv", %{"sealed_lens" => [4_294_967_296]})
               ])

      assert {:ok, [{:error, {:invalid, :format}}]} =
               Direct.start(user, vault, [item_v3(file, "a.csv", %{"format" => 4})])
    end

    test "bounds per call: 10,000 sealed_lens, 256 MiB of v3 plaintext unless the file is alone",
         %{user: user, vault: vault} do
      size = 200 * @mib
      {:ok, _ps, count} = SegmentedCipher.layout(size)
      raw_lens = for i <- 0..(count - 1), do: plain_len(size, i) + 29
      big = fn -> %{id: Ecto.UUID.generate(), key: SegmentedCipher.new_file_key(), size: size} end

      a = Map.put(big.(), :lens, raw_lens)
      b = Map.put(big.(), :lens, raw_lens)

      assert {:error, :batch_too_large} =
               Direct.start(user, vault, [item_v3(a, "a.bin"), item_v3(b, "b.bin")])

      # Alone, the same file is no batch refusal.
      assert {:ok, [{:ok, %{format: 3}}]} = Direct.start(user, vault, [item_v3(a, "a.bin")])

      many = %{
        id: Ecto.UUID.generate(),
        key: SegmentedCipher.new_file_key(),
        size: 1,
        lens: List.duplicate(30, 10_001)
      }

      assert {:error, :batch_too_large} = Direct.start(user, vault, [item_v3(many, "m.bin")])
    end

    test "a retry returns the stored plan; other sealed_lens or another format conflict",
         %{user: user, vault: vault} do
      size = @part + 10
      file = sealed_v3(random_text(size))
      first = start_v3!(user, vault, file, "a.csv")
      again = start_v3!(user, vault, file, "a.csv")
      assert again.parts == first.parts
      assert again.upload_id == file.id

      # Valid lengths, but not the ones the session was planned for (the
      # 10-byte final segment is raw, so change the first one).
      [l0, l1] = file.lens
      other = [l0 + 1, l1]

      assert {:ok, [{:error, :upload_id_conflict}]} =
               Direct.start(user, vault, [item_v3(file, "a.csv", %{"sealed_lens" => other})])

      # The same id as format 2.
      v2 = %{sealed_v2(random_text(size)) | id: file.id, key: file.key}

      assert {:ok, [{:error, :upload_id_conflict}]} =
               Direct.start(user, vault, [item_v2(v2, "a.csv")])

      # And a v2 session retried as v3.
      v2 = sealed_v2(random_text(100))
      assert {:ok, [{:ok, _}]} = Direct.start(user, vault, [item_v2(v2, "b.csv")])
      v3 = sealed_v3(random_text(100), id: v2.id, key: v2.key)

      assert {:ok, [{:error, :upload_id_conflict}]} =
               Direct.start(user, vault, [item_v3(v3, "b.csv")])
    end
  end

  # ── Budget ─────────────────────────────────────────────────────────

  describe "hourly v3 budget" do
    test "the sum is SQL: another node's starts count, and past it a file goes v2",
         %{user: user, vault: vault} do
      budget = Direct.v3_hourly_plaintext_bytes()
      a = sealed_v3(random_text(100))
      b = sealed_v3(random_text(100))
      # Another node's start an hour ago no longer counts; one this hour does.
      budget_row!(user, vault, budget, ago(3_700))
      budget_row!(user, vault, budget - 150)

      assert {:ok, [{:ok, %{format: 3}}]} = Direct.start(user, vault, [item_v3(a, "a.csv")])

      # A second start, as from another node: a new process, the sum from SQL.
      second =
        Task.async(fn -> Direct.start(user, vault, [item_v3(b, "b.csv")]) end) |> Task.await()

      assert {:ok, [{:error, {:format_unsupported, :budget}}]} = second
      refute session(b.id)

      # The client seals it v2 and starts again: accepted.
      v2 = sealed_v2(random_text(100))
      assert {:ok, [{:ok, %{part_size: _}}]} = Direct.start(user, vault, [item_v2(v2, "b.csv")])
    end

    test "within one call: each accepted v3 file counts against the next",
         %{user: user, vault: vault} do
      budget_row!(user, vault, Direct.v3_hourly_plaintext_bytes() - 150)
      a = sealed_v3(random_text(100))
      b = sealed_v3(random_text(100))

      assert {:ok, [{:ok, %{format: 3}}, {:error, {:format_unsupported, :budget}}]} =
               Direct.start(user, vault, [item_v3(a, "a.csv"), item_v3(b, "b.csv")])
    end

    test "a start retry is never charged again nor refused by the budget",
         %{user: user, vault: vault} do
      file = sealed_v3(random_text(100))
      first = start_v3!(user, vault, file, "a.csv")
      # The budget is now spent.
      budget_row!(user, vault, Direct.v3_hourly_plaintext_bytes())

      assert %{v3_hour_bytes: before} = Uploads.open_sessions(user, v3_hour: true)
      again = start_v3!(user, vault, file, "a.csv")
      assert again.parts == first.parts
      assert %{v3_hour_bytes: ^before} = Uploads.open_sessions(user, v3_hour: true)

      assert Repo.aggregate(from(u in Upload, where: u.id == ^file.id), :count,
               skip_tenant_check: true
             ) == 1
    end

    test "completed sessions are not deleted within an hour, so the sum cannot be emptied",
         %{user: user, vault: vault} do
      {file, _att} = upload_v3!(user, vault, "a.csv", random_text(500))
      up = session(file.id)
      assert up.completed_at

      # The sweep keys on `updated_at`; a session started this hour has one
      # within the hour too.
      at = ago(3_540)

      {1, _} =
        Repo.update_all(from(u in Upload, where: u.id == ^up.id), [set: [updated_at: at]],
          skip_tenant_check: true
        )

      assert :ok = perform_job(AttachmentUploadExpiry, %{})
      assert session(file.id)
      assert %{v3_hour_bytes: 500} = Uploads.open_sessions(user, v3_hour: true)
    end
  end

  # ── Backpressure ───────────────────────────────────────────────────

  describe "verify lane backpressure" do
    test "an available v3 job waiting past v3_backpressure_age sends new v3 files to v2",
         %{user: user, vault: vault} do
      lane_job!("available", 10, ago(VerifyLane.default_age_s() + 60))
      file = sealed_v3(random_text(100))

      assert {:ok, [{:error, {:format_unsupported, :backpressure}}]} =
               Direct.start(user, vault, [item_v3(file, "a.csv")])

      refute session(file.id)
    end

    test "available v3 jobs past v3_backpressure_bytes send new v3 files to v2",
         %{user: user, vault: vault} do
      half = div(VerifyLane.default_bytes(), 2) + 1
      lane_job!("available", half, DateTime.utc_now())
      lane_job!("available", half, DateTime.utc_now())
      file = sealed_v3(random_text(100))

      assert {:ok, [{:error, {:format_unsupported, :backpressure}}]} =
               Direct.start(user, vault, [item_v3(file, "a.csv")])
    end

    test "an executing, retryable or scheduled job, or a v2 queue job, does not count",
         %{user: user, vault: vault} do
      old = ago(VerifyLane.default_age_s() * 10)
      huge = VerifyLane.default_bytes() * 2

      for state <- ~w(executing retryable scheduled), do: lane_job!(state, huge, old)

      %{"attachment_id" => Ecto.UUID.generate(), "size_bytes" => huge}
      |> Oban.Job.new(worker: VerifyAttachment, queue: "attachment_verify")
      |> Ecto.Changeset.put_change(:state, "available")
      |> Ecto.Changeset.put_change(:scheduled_at, old)
      |> Repo.insert!()

      refute VerifyLane.behind?()
      file = sealed_v3(random_text(100))
      assert {:ok, [{:ok, %{format: 3}}]} = Direct.start(user, vault, [item_v3(file, "a.csv")])
    end

    test "a runtime threshold change takes effect at the next start, with no restart",
         %{user: user, vault: vault} do
      lane_job!("available", 10, ago(120))
      refute VerifyLane.behind?()

      # The lane reading stays cached; the threshold is read on every call.
      ServiceConfig.put_override(:v3_backpressure_age, 60)
      assert VerifyLane.behind?()

      file = sealed_v3(random_text(100))

      assert {:ok, [{:error, {:format_unsupported, :backpressure}}]} =
               Direct.start(user, vault, [item_v3(file, "a.csv")])

      ServiceConfig.put_override(:v3_backpressure_age, 600)
      ServiceConfig.put_override(:v3_backpressure_bytes, 5)
      assert VerifyLane.behind?()
      ServiceConfig.put_override(:v3_backpressure_bytes, 1_000)
      refute VerifyLane.behind?()
    end

    test "refresh caches the reading and emits the lane-wait gauge", %{} do
      lane_job!("available", 10, ago(1_300))
      ref = :telemetry_test.attach_event_handlers(self(), [VerifyLane.gauge_event()])

      assert %{oldest_wait_s: wait, bytes: 10} = VerifyLane.refresh()
      assert wait >= 1_300
      assert_receive {_event, ^ref, %{wait_s: ^wait}, _meta}
      assert {:ok, %{bytes: 10}} = Engram.Cache.get(:verify_lane, :stats)
    end

    test "a v2 start never reads the lane", %{user: user, vault: vault} do
      lane_job!("available", 10, ago(VerifyLane.default_age_s() * 10))
      v2 = sealed_v2(random_text(100))
      assert {:ok, [{:ok, %{part_size: _}}]} = Direct.start(user, vault, [item_v2(v2, "a.csv")])
      assert Engram.Cache.get(:verify_lane, :stats) == :miss
    end
  end

  # ── Write flag ─────────────────────────────────────────────────────

  describe "attachments_v3 off" do
    test "start answers format_unsupported; an open v3 session still completes",
         %{user: user, vault: vault} do
      open = sealed_v3(random_text(300))
      session = start_v3!(user, vault, open, "open.csv")

      ServiceConfig.put_override(:attachments_v3, false)

      fresh = sealed_v3(random_text(100))

      assert {:ok, [{:error, {:format_unsupported, :flag}}]} =
               Direct.start(user, vault, [item_v3(fresh, "new.csv")])

      # The open one: its retry still answers the plan, then it finishes.
      assert start_v3!(user, vault, open, "open.csv").parts == session.parts
      :ok = put_parts!(user, vault, open, session.parts)
      assert {:ok, %Attachment{} = att} = complete(user, vault, open)
      assert raw(att.id).encryption_version == 3
    end
  end

  # ── Part URLs ──────────────────────────────────────────────────────

  describe "part-urls" do
    test "each URL is signed for its planned length and the client's SHA-256",
         %{user: user, vault: vault} do
      file = sealed_v3(random_text(2 * @part))
      session = start_v3!(user, vault, file, "a.csv")

      for p <- session.parts do
        body = part_body(file, p)

        {:ok, %{format: 3, urls: [%{url: url}]} = urls} =
          Direct.part_urls(user, vault, file.id, [%{"n" => p.n, "sha256" => b64sum(body)}])

        refute Map.has_key?(urls, :part_size)
        q = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
        assert String.to_integer(q["h:content-length"]) == p.len
        assert q["h:x-amz-checksum-sha256"] == b64sum(body)

        assert {:error, :signature_does_not_match} = InMemory.put_presigned(url, body <> "x")
        assert {:ok, _} = InMemory.put_presigned(url, body)
      end
    end

    test "a part outside the plan is refused", %{user: user, vault: vault} do
      file = sealed_v3(random_text(100))
      session = start_v3!(user, vault, file, "a.csv")

      assert {:error, :bad_part_number} =
               Direct.part_urls(user, vault, file.id, [
                 %{"n" => session.part_count + 1, "sha256" => b64sum("x")}
               ])
    end
  end

  # ── Complete ───────────────────────────────────────────────────────

  describe "complete" do
    test "commits a v3 row pending, its verify job on the v3 queue",
         %{user: user, vault: vault} do
      {file, att} = upload_v3!(user, vault, "a.csv", random_text(@part + 10))
      up = session(file.id)

      assert att.encryption_version == 3
      assert att.verified == nil
      assert att.upload_id == file.id
      assert att.segment_count == 2
      assert att.segment_size == @part
      assert att.segment_index == up.segment_index
      assert att.sealed_size == Enum.sum(file.lens)
      assert {:ok, %{size_bytes: size}} = InMemory.head(att.storage_key)
      assert size == att.sealed_size

      assert_enqueued(
        worker: VerifyAttachment,
        queue: @v3_queue,
        args: %{"attachment_id" => att.id}
      )

      refute_enqueued(worker: VerifyAttachment, queue: "attachment_verify")
    end

    test "a missing part is retryable: the session and the other parts are kept",
         %{user: user, vault: vault} do
      file = sealed_v3(random_text(2 * @part))
      session = start_v3!(user, vault, file, "a.csv")
      assert [first | rest] = session.parts
      assert rest != [], "expected a plan of at least two parts"
      :ok = put_parts!(user, vault, file, [first])

      assert {:error, {:missing_parts, missing}} = complete(user, vault, file)
      assert missing == Enum.map(rest, & &1.n)
      assert session(file.id)

      :ok = put_parts!(user, vault, file, rest)
      assert {:ok, %Attachment{}} = complete(user, vault, file)
    end

    test "a part above P is terminal: the session is dropped, no version",
         %{user: user, vault: vault} do
      file = sealed_v3(random_text(100))
      session = start_v3!(user, vault, file, "a.csv")
      :ok = put_parts!(user, vault, file, session.parts)
      up = session(file.id)

      # Unreachable through a signed URL; a client bug or a forged PUT.
      {:ok, _} =
        InMemory.upload_part(up.storage_key, up.s3_upload_id, session.part_count + 1, "x")

      assert {:error, :bad_part_size} = complete(user, vault, file)
      refute session(file.id)
      assert {:error, :not_found} = InMemory.head(up.storage_key)
    end

    test "v2 and v3 of the same file hash the same; the second adopts the first",
         %{user: user, vault: vault} do
      bytes = random_text(3000)
      v2 = sealed_v2(bytes)
      assert {:ok, [{:ok, s}]} = Direct.start(user, vault, [item_v2(v2, "same.csv")])

      for %{n: n, url: url} <- s.urls,
          do: assert({:ok, _} = InMemory.put_presigned(url, Enum.at(v2.parts, n - 1)))

      {:ok, [{:ok, first}]} =
        Direct.complete(user, vault, [
          %{"upload_id" => v2.id, "plaintext_digest" => Base.encode64(v2.digest)}
        ])

      v3 = sealed_v3(bytes)
      session = start_v3!(user, vault, v3, "same.csv")
      :ok = put_parts!(user, vault, v3, session.parts)
      up = session(v3.id)

      assert {:ok, %Attachment{id: id}} = complete(user, vault, v3)
      assert id == first.id
      # Adopted before S3 assembled: the row stays the v2 one.
      assert raw(id).encryption_version == 2
      assert raw(id).content_hash == first.content_hash
      assert {:error, :not_found} = InMemory.head(up.storage_key)
      assert session(v3.id).completed_at
    end
  end

  describe "part_size on a v3 session" do
    # part_size stays NOT NULL (squawk ban-drop-not-null); for v3 it holds
    # the plaintext segment size. No v3 path may read it as a sealed stride:
    # with it overwritten, part URLs and complete still follow the plan.
    test "is never the sealed stride: part urls and complete follow the plan",
         %{user: user, vault: vault} do
      file = sealed_v3(random_text(2 * @part + 100))
      session = start_v3!(user, vault, file, "stride.csv")

      {1, _} =
        Repo.update_all(from(u in Upload, where: u.id == ^file.id), [set: [part_size: 7]],
          skip_tenant_check: true
        )

      :ok = put_parts!(user, vault, file, session.parts)
      assert {:ok, %Attachment{} = att} = complete(user, vault, file)
      assert raw(att.id).segment_size == @part
      assert raw(att.id).encryption_version == 3
    end
  end

  # ── Download targets ───────────────────────────────────────────────

  describe "download-targets" do
    setup %{user: user, vault: vault} do
      {file, att} = upload_v3!(user, vault, "v3.csv", random_text(@part + 10))
      %{v3_file: file, att: set!(att, verified: true)}
    end

    test "a verified v3 row for a client listing 3: the sealed index, never sealed_size",
         %{user: user, vault: vault, v3_file: file, att: att} do
      assert {:ok, [{:ok, target}]} =
               Direct.download_targets(user, vault, {:paths, ["v3.csv"]}, formats: [2, 3])

      assert target.file_key == file.key
      assert target.fields.format == 3
      assert target.fields.segment_index == Base.encode64(att.segment_index)
      refute Map.has_key?(target.fields, :sealed_size)
      assert {:ok, blob} = InMemory.get_presigned(target.url)
      assert byte_size(blob) == att.sealed_size
    end

    test "via server for a client without 3, and for every client with the read flag off",
         %{user: user, vault: vault} do
      assert {:ok, [:via_server]} = Direct.download_targets(user, vault, {:paths, ["v3.csv"]})

      assert {:ok, [:via_server]} =
               Direct.download_targets(user, vault, {:paths, ["v3.csv"]}, formats: [2])

      ServiceConfig.put_override(:attachments_v3_direct_read, false)

      assert {:ok, [:via_server]} =
               Direct.download_targets(user, vault, {:paths, ["v3.csv"]}, formats: [2, 3])
    end

    test "formats must be a list of integers", %{user: user, vault: vault} do
      assert {:error, {:invalid, :formats}} =
               Direct.download_targets(user, vault, {:paths, ["v3.csv"]}, formats: "3")

      assert {:error, {:invalid, :formats}} =
               Direct.download_targets(user, vault, {:paths, ["v3.csv"]}, formats: ["3"])
    end

    test "at most 1 MiB of segment index per response; items past it answer retry",
         %{user: user, vault: vault, att: att} do
      # Index sizes chosen to cross the cap (as served, base64); bytes are
      # never opened here.
      big = :crypto.strong_rand_bytes(300_000)

      paths =
        for n <- 1..4 do
          {_f, a} = upload_v3!(user, vault, "big#{n}.csv", random_text(100))
          set!(a, verified: true, segment_index: big)
          "big#{n}.csv"
        end

      assert {:ok, results} =
               Direct.download_targets(user, vault, {:paths, ["v3.csv" | paths]}, formats: [2, 3])

      assert [{:ok, _}, {:ok, _}, {:ok, _}, :retry, :retry] = results

      served =
        for {:ok, t} <- results, reduce: 0 do
          acc -> acc + byte_size(t.fields.segment_index)
        end

      assert served <= Direct.max_index_bytes()
      assert byte_size(Base.encode64(att.segment_index)) < 1_000
    end
  end

  # ── v2 regression: flags at defaults, format omitted ───────────────

  describe "v2 at default flags" do
    setup do
      ServiceConfig.put_override(:attachments_v3, false)
      ServiceConfig.put_override(:attachments_v3_direct_read, true)
      :ok
    end

    test "start, part-urls, complete and download-targets answer exactly as before",
         %{user: user, vault: vault} do
      for {path, extra} <- [{"omitted.bin", %{}}, {"two.bin", %{"format" => 2}}] do
        file = sealed_v2(:crypto.strong_rand_bytes(@part + 10))
        [p1, p2] = file.parts
        item = item_v2(file, path, extra) |> Map.put("part_sha256", [b64sum(p1)])

        assert {:ok, [{:ok, session}]} = Direct.start(user, vault, [item])

        assert session |> Map.keys() |> Enum.sort() ==
                 [:expires_at, :part_count, :part_size, :upload_id, :urls]

        assert session.part_size == @part
        assert session.part_count == 2
        assert [%{n: 1, url: u1}] = session.urls
        assert {:ok, _} = InMemory.put_presigned(u1, p1)

        assert {:ok, more} =
                 Direct.part_urls(user, vault, file.id, [%{"n" => 2, "sha256" => b64sum(p2)}])

        assert more |> Map.keys() |> Enum.sort() == Map.keys(session) |> Enum.sort()
        assert [%{n: 2, url: u2}] = more.urls
        assert {:ok, _} = InMemory.put_presigned(u2, p2)

        up = session(file.id)
        assert up.format == 2
        assert up.part_size == @part
        assert {up.part_plan, up.sealed_size, up.segment_index} == {nil, nil, nil}

        {:ok, [{:ok, att}]} =
          Direct.complete(user, vault, [
            %{"upload_id" => file.id, "plaintext_digest" => Base.encode64(file.digest)}
          ])

        row = raw(att.id)
        assert row.encryption_version == 2
        assert {row.segment_size, row.segment_count} == {@part, 2}
        assert {row.segment_index, row.sealed_size} == {nil, nil}

        assert_enqueued(
          worker: VerifyAttachment,
          queue: "attachment_verify",
          args: %{"attachment_id" => att.id}
        )

        set!(row, verified: true)

        for opts <- [[], [formats: [2]], [formats: [2, 3]]] do
          assert {:ok, [{:ok, target}]} =
                   Direct.download_targets(user, vault, {:paths, [path]}, opts)

          assert target |> Map.keys() |> Enum.sort() == [
                   :att,
                   :expires_at,
                   :fields,
                   :file_key,
                   :url
                 ]

          assert target.fields == %{}
          assert target.file_key == file.key
        end
      end
    end

    test "the open-session read is unchanged without the v3 term", %{user: user, vault: vault} do
      v2 = sealed_v2("hello")
      assert {:ok, [{:ok, _}]} = Direct.start(user, vault, [item_v2(v2, "a.txt")])

      assert Uploads.open_sessions(user) ==
               %{server: 0, staged_small: 0, direct: 1, pending_bytes: 5}
    end

    test "a v3 start with the write flag at its default goes v2", %{user: user, vault: vault} do
      file = sealed_v3(random_text(100))

      assert {:ok, [{:error, {:format_unsupported, :flag}}]} =
               Direct.start(user, vault, [item_v3(file, "a.csv")])
    end

    test "a v2 item carrying sealed_lens is refused", %{user: user, vault: vault} do
      v2 = sealed_v2("hello")

      assert {:ok, [{:error, {:invalid, :sealed_lens}}]} =
               Direct.start(user, vault, [item_v2(v2, "a.txt", %{"sealed_lens" => [33]})])
    end
  end

  # ── Session changeset ──────────────────────────────────────────────

  describe "session changeset" do
    defp attrs(extra) do
      Map.merge(
        %{
          user_id: Ecto.UUID.generate(),
          vault_id: Ecto.UUID.generate(),
          attachment_id: Ecto.UUID.generate(),
          path_hmac: "h",
          path_ciphertext: "c",
          path_nonce: "n",
          mime_type: "text/plain",
          size_bytes: 10,
          part_count: 1,
          storage_key: "k",
          s3_upload_id: "s",
          wrapped_file_key: "w",
          file_key_nonce: "f",
          dek_version: 1,
          direct: true
        },
        extra
      )
    end

    test "format 2 (the default) needs part_size and no v3 field" do
      assert Upload.changeset(%Upload{}, attrs(%{part_size: @part})).valid?
      refute Upload.changeset(%Upload{}, attrs(%{})).valid?

      for {field, value} <- [part_plan: <<0::64>>, sealed_size: 29, segment_index: "i"] do
        refute Upload.changeset(%Upload{}, attrs(%{:part_size => @part, field => value})).valid?
      end
    end

    test "format 3 needs plan, sealed size, index and the plaintext segment size" do
      v3 = %{
        format: 3,
        part_size: @part,
        part_plan: <<0::32, 29::32>>,
        sealed_size: 29,
        segment_index: "i"
      }

      assert Upload.changeset(%Upload{}, attrs(v3)).valid?
      refute Upload.changeset(%Upload{}, attrs(Map.delete(v3, :part_size))).valid?
      refute Upload.changeset(%Upload{}, attrs(%{v3 | part_size: @part + 29})).valid?

      for field <- [:part_plan, :sealed_size, :segment_index],
          do: refute(Upload.changeset(%Upload{}, attrs(Map.delete(v3, field))).valid?)

      refute Upload.changeset(%Upload{}, attrs(%{v3 | format: 4})).valid?
    end
  end

  # ── Advert ─────────────────────────────────────────────────────────

  test "attachment_formats: [2, 3] only with the write flag on and an accepted credential" do
    assert Direct.formats(nil) == [2, 3]
    assert Direct.formats(%{"sub" => "u"}) == [2, 3]
    assert Direct.formats(%{"scope" => "mcp", "gid" => "g"}) == [2]

    ServiceConfig.put_override(:attachments_v3, false)
    assert Direct.formats(nil) == [2]

    ServiceConfig.put_override(:attachments_v3, true)
    ServiceConfig.put_override(:direct_attachments, false)
    assert Direct.formats(nil) == [2]

    assert EngramWeb.UserChannel.features().attachment_formats == [2]
  end

  # ── Section 11 counters ────────────────────────────────────────────

  test "start and complete counters carry format, mime class and session kind only",
       %{user: user, vault: vault} do
    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:engram, :attachments, :direct_start],
        [:engram, :attachments, :direct_complete]
      ])

    {file, _att} = upload_v3!(user, vault, "a.csv", random_text(500))

    assert_receive {[:engram, :attachments, :direct_start], ^ref, %{count: 1}, start_meta}
    # `kind` splits client-sealed from staged (MCP) starts (spec 2026-12-18
    # section 11); still no path, size or key.
    assert start_meta == %{format: 3, mime_class: :text, result: :ok, kind: :client}

    assert_receive {[:engram, :attachments, :direct_complete], ^ref, measurements, meta}
    assert meta == %{format: 3, mime_class: :text}
    assert measurements.plaintext_bytes == 500
    assert measurements.sealed_bytes == Enum.sum(file.lens)

    budget_row!(user, vault, Direct.v3_hourly_plaintext_bytes())
    other = sealed_v3(random_text(100))
    {:ok, [_]} = Direct.start(user, vault, [item_v3(other, "b.png")])

    assert_receive {[:engram, :attachments, :direct_start], ^ref, _,
                    %{format: 3, mime_class: :image, result: :budget}}
  end

  test "the budget is 20 GiB per user per hour, and a new user has spent none", %{user: user} do
    assert Direct.v3_hourly_plaintext_bytes() == 20 * @gib
    assert %{v3_hour_bytes: 0} = Uploads.open_sessions(user, v3_hour: true)
  end
end
