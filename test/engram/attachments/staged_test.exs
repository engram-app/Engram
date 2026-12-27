defmodule Engram.Attachments.StagedTest do
  @moduledoc """
  Staged (MCP) direct uploads (spec
  `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md`): an agent PUTs
  plaintext 8 MiB parts into the private staging bucket, complete records
  the per-part SHA-256 values and enqueues `SealAttachment`, which seals the
  file to format v3 (`Engram.Attachments.Seal`) and commits it pending its
  read-back. The agent is played here with the in-memory adapter's
  presigned PUT, which enforces the signed length and checksum as S3 does;
  the staging bucket is its own namespace there, so a staging key that
  reached the attachments bucket would show.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.Test.RandomText

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Direct
  alias Engram.Attachments.Reseal
  alias Engram.Attachments.ResealRecord
  alias Engram.Attachments.Seal
  alias Engram.Attachments.Upload
  alias Engram.Attachments.Uploads
  alias Engram.Attachments.Verify
  alias Engram.Attachments.VerifyLane
  alias Engram.Crypto
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage
  alias Engram.Storage.InMemory
  alias Engram.Test.HookedStorage
  alias Engram.Workers.AttachmentUploadExpiry
  alias Engram.Workers.SealAttachment
  alias Engram.Workers.VerifyAttachment

  @mib 1024 * 1024
  @part 8 * @mib
  @bucket "engram-test-upload-staging"

  setup do
    ServiceConfig.put_override(:direct_attachments, true)
    ServiceConfig.put_override(:attachments_v3, true)
    ServiceConfig.put_override(:mcp_staged_uploads, true)
    prev = Application.get_env(:engram, :storage_staging_bucket)
    Application.put_env(:engram, :storage_staging_bucket, @bucket)
    on_exit(fn -> Application.put_env(:engram, :storage_staging_bucket, prev) end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    insert(:user_limit_override, user: user, key: "max_file_bytes", value: %{"v" => 1024 * @mib})
    vault = Engram.Fixtures.insert_vault!(user, "Staged")
    %{user: user, vault: vault}
  end

  # ── The agent ──────────────────────────────────────────────────────

  # Two full parts and a tail: over the single-request limit (11,000,000).
  defp big, do: random_text(2 * @part + 12_345)

  defp parts(bytes), do: for(<<p::binary-size(@part) <- bytes>>, do: p) ++ tail(bytes)

  defp tail(bytes) do
    case rem(byte_size(bytes), @part) do
      0 -> []
      r -> [binary_part(bytes, byte_size(bytes) - r, r)]
    end
  end

  defp b64sum(body), do: Base.encode64(:crypto.hash(:sha256, body))

  defp item(bytes, path, extra \\ %{}) do
    Map.merge(
      %{
        "path" => path,
        "size_bytes" => byte_size(bytes),
        "mtime" => 1.0,
        "part_sha256" => Enum.map(parts(bytes), &b64sum/1)
      },
      extra
    )
  end

  defp start(user, vault, item), do: Direct.start(user, vault, [item], seal: :server)

  defp start!(user, vault, bytes, path, extra \\ %{}) do
    assert {:ok, [{:ok, session}]} = start(user, vault, item(bytes, path, extra))
    session
  end

  defp put_all!(session, bytes) do
    ps = parts(bytes)

    for %{n: n, url: url} <- session.urls do
      assert {:ok, _etag} = InMemory.put_presigned(url, Enum.at(ps, n - 1))
    end

    :ok
  end

  defp complete!(user, vault, id) do
    assert {:ok, {:sealing, %{status: "sealing"}}} = Direct.complete_staged(user, vault, id)
    :ok
  end

  # Start, PUT and complete: the session id, staged.
  defp stage!(user, vault, bytes, path) do
    session = start!(user, vault, bytes, path)
    :ok = put_all!(session, bytes)
    :ok = complete!(user, vault, session.upload_id)
    session.upload_id
  end

  defp seal_job!(id) do
    assert [job] = all_enqueued(worker: SealAttachment, args: %{"upload_id" => id})
    job
  end

  defp seal(id), do: perform_job(SealAttachment, seal_job!(id).args)

  defp run_verify(att) do
    %Ecto.Changeset{changes: %{args: args}} = Verify.job(att)
    perform_job(VerifyAttachment, Map.new(args, fn {k, v} -> {to_string(k), v} end))
  end

  defp session(id), do: Repo.get(Upload, id, skip_tenant_check: true)

  defp live(vault, path_hmac) do
    Repo.one(
      from(a in Attachment,
        where: a.vault_id == ^vault.id and a.path_hmac == ^path_hmac and is_nil(a.deleted_at)
      ),
      skip_tenant_check: true
    )
  end

  defp read!(user, vault, path) do
    {:ok, %Attachment{content: {:segments, stream}}} =
      Attachments.get_attachment(user, vault, path)

    stream |> Enum.map(fn {:ok, b} -> b end) |> IO.iodata_to_binary()
  end

  defp staged_key(user, id), do: Storage.staging_key(user.id, id)

  defp staging_mpu_open?(up), do: InMemory.multipart_open?(up.storage_key, bucket: @bucket)

  defp ago!(id, seconds) do
    at = DateTime.add(DateTime.utc_now(:second), -seconds, :second)

    {1, _} =
      Repo.update_all(from(u in Upload, where: u.id == ^id), [set: [inserted_at: at]],
        skip_tenant_check: true
      )

    :ok
  end

  # ── Round trip ─────────────────────────────────────────────────────

  describe "round trip" do
    test "staged plaintext seals to a v3 row that reads back byte-identical",
         %{user: user, vault: vault} do
      bytes = big()
      session = start!(user, vault, bytes, "exports/report.csv")
      assert session.part_size == @part
      assert session.part_count == 3
      assert length(session.urls) == 3

      :ok = put_all!(session, bytes)
      id = session.upload_id
      key = staged_key(user, id)

      # Never in the attachments bucket: the staging bucket is its own namespace.
      refute InMemory.exists?(key)
      refute InMemory.multipart_open?(key)
      assert InMemory.multipart_open?(key, bucket: @bucket)

      :ok = complete!(user, vault, id)
      assert InMemory.staged?(key)
      up = session(id)
      assert up.sealing_at && is_nil(up.completed_at)
      assert is_binary(up.part_sums_ct)
      assert {:ok, %{status: "sealing"}} = Uploads.status(user, vault, id)

      job = seal_job!(id)
      assert job.queue == VerifyLane.queue()

      assert job.args == %{
               "upload_id" => id,
               "user_id" => user.id,
               "vault_id" => vault.id,
               "size_bytes" => byte_size(bytes)
             }

      assert :ok = perform_job(SealAttachment, job.args)

      up = session(id)
      assert up.completed_at
      assert is_nil(up.staging_key)
      refute InMemory.staged?(key)
      refute InMemory.exists?(key)

      att = live(vault, up.path_hmac)
      assert att.encryption_version == 3
      assert att.storage_key == up.sealed_key
      assert att.storage_key == up.storage_key
      assert att.upload_id == id
      assert is_nil(att.verified)
      assert att.sealed_size < byte_size(bytes)
      assert att.size_bytes == byte_size(bytes)

      assert :ok = run_verify(att)
      assert %{verified: true} = Repo.get!(Attachment, att.id, skip_tenant_check: true)
      assert read!(user, vault, "exports/report.csv") == bytes
      assert {:ok, %{status: "committed"}} = Uploads.status(user, vault, id)
    end

    test "the digest from the part checksums equals the digest of the bytes" do
      bytes = big()
      sums = Enum.map(parts(bytes), &:crypto.hash(:sha256, &1))

      assert Engram.Native.segment_digest_of_chunk_hashes(sums) ==
               Attachments.SegmentedCipher.plaintext_digest([bytes])

      assert Engram.Native.segment_digest_of_chunk_hashes([<<1, 2>>]) == :error
    end

    test "the streamed packing rule matches the plan" do
      lens = [6 * @mib, 3 * @mib, 3 * @mib, 2 * @mib, 1_000]
      size = 4 * @part + 1_000

      {:ok, %{parts: plan}} = Engram.Native.segment_plan_v3(size, lens)

      {streamed, _} =
        lens
        |> Enum.with_index()
        |> Enum.reduce({[], {0, 0}}, fn {len, i}, {acc, {first, sum}} ->
          sum = sum + len

          if Engram.Native.segment_part_closes_v3(sum, i == length(lens) - 1),
            do: {acc ++ [{length(acc) + 1, first, i, sum}], {i + 1, 0}},
            else: {acc, {first, sum}}
        end)

      assert streamed == plan
    end
  end

  # ── Refusals ───────────────────────────────────────────────────────

  describe "start" do
    # Todd 2026-12-24, over spec decision E5: every size goes direct. Only an
    # empty file, which has no bytes to keep off the server, does not.
    test "a 1-byte file is staged, sealed and served; a 0-byte one is refused",
         %{user: user, vault: vault} do
      id = stage!(user, vault, "x", "tiny.csv")
      assert :ok = seal(id)
      assert %Upload{attachment_id: att_id, completed_at: %DateTime{}} = session(id)
      att = Repo.get(Attachment, att_id, skip_tenant_check: true)
      assert att.segment_count == 1

      assert {:ok, %{content: {:segments, stream}}} =
               Attachments.get_attachment(user, vault, "tiny.csv")

      assert Enum.to_list(stream) == [{:ok, "x"}]
      refute InMemory.staged?(staged_key(user, id))

      assert Direct.staged_min_bytes() == 1

      assert {:ok, [{:error, :use_single_request}]} =
               start(user, vault, item("", "empty.csv", %{"part_sha256" => []}))
    end

    # #3331 review: a small overwrite used to replace the file at once, so it
    # may not leave the path answering 503 until a second job has run.
    test "a small overwrite is readable after its seal alone, old or new bytes",
         %{user: user, vault: vault} do
      :ok = HookedStorage.install()
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "d.csv", content: "old"})
      id = stage!(user, vault, "new bytes", "d.csv")
      assert %{queue: "attachment_seal_small"} = seal_job!(id)

      # Mid-seal, once the sealed object is being read back: still the old file.
      HookedStorage.hook({:get_range_version, 4}, fn _ ->
        HookedStorage.unhook({:get_range_version, 4})
        assert read!(user, vault, "d.csv") == "old"
        :pass
      end)

      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      assert :ok = seal(id)
      assert read!(user, vault, "d.csv") == "new bytes"
      assert %Attachment{verified: true} = live(vault, session(id).path_hmac)
      assert all_enqueued(worker: VerifyAttachment) == []
      # Announced by the commit: no verdict follows to do it.
      assert_received %Phoenix.Socket.Broadcast{payload: %{"event_type" => "upsert"}}
    end

    test "a small file that does not read back leaves the old one in place",
         %{user: user, vault: vault} do
      :ok = HookedStorage.install()
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "d.csv", content: "old"})
      id = stage!(user, vault, "new bytes", "d.csv")

      HookedStorage.hook({:get_range_version, 4}, fn [_key, _v, _offset, len] ->
        {:ok, :binary.copy(<<0>>, len)}
      end)

      assert :ok = seal(id)
      HookedStorage.unhook({:get_range_version, 4})
      assert %{seal_error: "failed", completed_at: nil} = session(id)
      assert read!(user, vault, "d.csv") == "old"
      refute InMemory.staged?(staged_key(user, id))
      refute InMemory.exists?(session(id).sealed_key)
    end

    test "a storage error on the read-back retries from the commit",
         %{user: user, vault: vault} do
      :ok = HookedStorage.install()
      id = stage!(user, vault, "new bytes", "d.csv")
      HookedStorage.hook({:get_range_version, 4}, fn _ -> {:error, :timeout} end)
      assert {:error, {:storage, _}} = seal(id)
      assert %{completed_at: nil, assembled_at: %DateTime{}} = session(id)

      HookedStorage.unhook({:get_range_version, 4})
      assert :ok = seal(id)
      assert read!(user, vault, "d.csv") == "new bytes"
    end

    # Every session stays open until its seal, so an agent sending a folder of
    # small files would hit the cap of 4 that bounds parked large files.
    test "small files have their own open-session cap, apart from large ones",
         %{user: user, vault: vault} do
      cap = Uploads.max_small_staged_sessions()
      small = "small"
      for i <- 1..cap, do: start!(user, vault, small, "s#{i}.csv")

      assert %{server: 0, staged_small: ^cap} = Uploads.open_sessions(user)
      assert {:ok, [{:error, :too_many_uploads}]} = start(user, vault, item(small, "past.csv"))

      # The parts protocol and large staged files are not held up by them.
      assert {:ok, _} = start(user, vault, item(big(), "big.csv"))
      assert %{server: 1} = Uploads.open_sessions(user)
    end

    test "a file past the hourly v3 budget is too_large", %{user: user, vault: vault} do
      size = Direct.v3_hourly_plaintext_bytes() + 1

      assert {:ok, [{:error, {:staged_unavailable, :too_large}}]} =
               start(user, vault, %{"path" => "huge.bin", "size_bytes" => size})
    end

    test "the flag off refuses start; an open session still completes and seals",
         %{user: user, vault: vault} do
      bytes = big()
      session = start!(user, vault, bytes, "a.csv")
      :ok = put_all!(session, bytes)

      ServiceConfig.put_override(:mcp_staged_uploads, false)
      refute Direct.staged_offered?()

      assert {:ok, [{:error, {:staged_unavailable, :disabled}}]} =
               start(user, vault, item(bytes, "b.csv"))

      :ok = complete!(user, vault, session.upload_id)
      assert :ok = seal(session.upload_id)
      assert session(session.upload_id).completed_at
    end

    test "no staging bucket configured: staged uploads are off", %{user: user, vault: vault} do
      Application.put_env(:engram, :storage_staging_bucket, nil)
      refute Direct.staged_enabled?()
      refute Direct.staged_offered?()

      assert {:ok, [{:error, {:staged_unavailable, :disabled}}]} =
               start(user, vault, item(big(), "a.csv"))

      assert Repo.aggregate(Upload, :count, skip_tenant_check: true) == 0
    end

    test "the v3 lane behind falls back: format_unsupported(backpressure)",
         %{user: user, vault: vault} do
      %{"attachment_id" => Ecto.UUID.generate(), "size_bytes" => 10}
      |> Oban.Job.new(worker: VerifyAttachment, queue: VerifyLane.queue())
      |> Ecto.Changeset.put_change(:state, "available")
      |> Ecto.Changeset.put_change(
        :scheduled_at,
        DateTime.add(DateTime.utc_now(), -(VerifyLane.default_age_s() + 60))
      )
      |> Repo.insert!()

      assert {:ok, [{:error, {:format_unsupported, :backpressure}}]} =
               start(user, vault, item(big(), "a.csv"))

      # A small file never enters that lane.
      assert {:ok, [{:ok, _}]} = start(user, vault, item("small", "b.csv"))
    end

    test "small seals not drained: a new small start is told to retry, nothing opens",
         %{user: user, vault: vault} do
      cid = Ecto.UUID.generate()
      open = start!(user, vault, "first", "a.csv", %{"client_upload_id" => cid})
      waiting_small_seal!(VerifyLane.small_wait_limit_s() + 60)
      # The start above cached the drained reading; the poller replaces it.
      VerifyLane.refresh()

      assert {:ok, [{:error, :sealing_busy}]} = start(user, vault, item("small", "b.csv"))
      assert Repo.aggregate(Upload, :count, skip_tenant_check: true) == 1

      # An open session is replayed, and a large file has its own lane.
      again = start!(user, vault, "first", "a.csv", %{"client_upload_id" => cid})
      assert again.upload_id == open.upload_id
      assert {:ok, [{:ok, _}]} = start(user, vault, item(big(), "c.csv"))

      # Drained: small starts work again.
      Repo.delete_all(Oban.Job)
      VerifyLane.refresh()
      assert {:ok, [{:ok, _}]} = start(user, vault, item("small", "b.csv"))
    end

    test "a small seal waiting under the limit, or already running, refuses nothing",
         %{user: user, vault: vault} do
      waiting_small_seal!(VerifyLane.small_wait_limit_s() - 30)
      waiting_small_seal!(VerifyLane.small_wait_limit_s() * 10, "executing")
      assert {:ok, [{:ok, _}]} = start(user, vault, item("small", "b.csv"))
    end

    defp waiting_small_seal!(age_s, state \\ "available") do
      %{"upload_id" => Ecto.UUID.generate(), "size_bytes" => 10}
      |> Oban.Job.new(worker: SealAttachment, queue: VerifyLane.small_queue())
      |> Ecto.Changeset.put_change(:state, state)
      |> Ecto.Changeset.put_change(:scheduled_at, DateTime.add(DateTime.utc_now(), -age_s))
      |> Repo.insert!()
    end

    test "a retried start replays the session; another size conflicts",
         %{user: user, vault: vault} do
      bytes = big()
      cid = Ecto.UUID.generate()
      first = start!(user, vault, bytes, "a.csv", %{"client_upload_id" => cid})
      again = start!(user, vault, bytes, "a.csv", %{"client_upload_id" => cid})
      assert again.upload_id == first.upload_id
      assert first.upload_id == cid
      assert Repo.aggregate(Upload, :count, skip_tenant_check: true) == 1

      other = random_text(2 * @part + 1)

      assert {:ok, [{:error, :upload_id_conflict}]} =
               start(user, vault, item(other, "a.csv", %{"client_upload_id" => cid}))
    end

    test "quota counts plaintext size, and staged sessions take the cap of 4",
         %{user: user, vault: vault} do
      bytes = big()
      _ = start!(user, vault, bytes, "a.csv")

      assert %{server: 1, direct: 0, pending_bytes: pending} = Uploads.open_sessions(user)
      assert pending == byte_size(bytes)

      for p <- ~w(b c d), do: start!(user, vault, bytes, "#{p}.csv")

      assert {:ok, [{:error, :too_many_uploads}]} = start(user, vault, item(bytes, "e.csv"))
    end

    test "over the quota at plaintext size is refused", %{user: user, vault: vault} do
      insert(:user_limit_override,
        user: user,
        key: "attachment_bytes_cap",
        value: %{"v" => 2 * @part}
      )

      assert {:ok, [{:error, {:storage_cap_reached, _, _}}]} =
               start(user, vault, item(big(), "a.csv"))
    end
  end

  # The shared plan gates (`Attachments.plan_gate/2`) run in `Direct.start/4`
  # for the staged kind too, derived from the user, never from the caller.
  describe "plan gates" do
    defp limit!(user, key) do
      insert(:user_limit_override,
        user: user,
        key: key,
        value: %{"v" => false},
        reason: "plan gate test",
        set_by: "test"
      )

      Engram.Billing.with_subscription(Engram.Repo.reload!(user))
    end

    test "a text-only user cannot stage an MP4", %{user: user, vault: vault} do
      user = limit!(user, "attachments_all_types")

      assert {:ok, [{:error, :attachment_must_be_text}]} =
               start(user, vault, item(big(), "clip.mp4"))
    end

    test "a text-only user may stage text", %{user: user, vault: vault} do
      user = limit!(user, "attachments_all_types")
      assert {:ok, [{:ok, %{upload_id: _}}]} = start(user, vault, item(big(), "notes.txt"))
    end

    test "attachments off refuses the staged start", %{user: user, vault: vault} do
      user = limit!(user, "attachments_enabled")
      assert {:error, :attachments_disabled} = start(user, vault, item(big(), "notes.txt"))
    end
  end

  describe "parts" do
    test "a short, long or altered part is refused by its signed pins", %{
      user: user,
      vault: vault
    } do
      bytes = big()
      session = start!(user, vault, bytes, "a.csv")
      [%{url: url} | _] = session.urls
      [p1 | _] = parts(bytes)

      assert {:error, :signature_does_not_match} =
               InMemory.put_presigned(url, binary_part(p1, 0, @part - 1))

      assert {:error, :signature_does_not_match} = InMemory.put_presigned(url, p1 <> "x")

      <<b, rest::binary>> = p1

      assert {:error, :bad_digest} =
               InMemory.put_presigned(url, <<Bitwise.bxor(b, 1), rest::binary>>)
    end

    test "a part never PUT is missing at complete", %{user: user, vault: vault} do
      bytes = big()
      session = start!(user, vault, bytes, "a.csv")
      [first | _] = session.urls
      ps = parts(bytes)
      assert {:ok, _} = InMemory.put_presigned(first.url, hd(ps))

      assert {:error, {:missing_parts, [2, 3]}} =
               Direct.complete_staged(user, vault, session.upload_id)

      assert {:ok, %{urls: urls}} =
               Direct.part_urls(
                 user,
                 vault,
                 session.upload_id,
                 [
                   %{"n" => 2, "sha256" => b64sum(Enum.at(ps, 1))},
                   %{"n" => 3, "sha256" => b64sum(Enum.at(ps, 2))}
                 ],
                 kind: :staged
               )

      for %{n: n, url: url} <- urls,
          do: {:ok, _} = InMemory.put_presigned(url, Enum.at(ps, n - 1))

      :ok = complete!(user, vault, session.upload_id)
    end

    test "staged part URLs are refused on the client-sealed route and vice versa",
         %{user: user, vault: vault} do
      bytes = big()
      session = start!(user, vault, bytes, "a.csv")
      req = [%{"n" => 1, "sha256" => b64sum(hd(parts(bytes)))}]

      assert {:error, :not_found} = Direct.part_urls(user, vault, session.upload_id, req)
      assert {:ok, _} = Direct.part_urls(user, vault, session.upload_id, req, kind: :staged)
    end

    test "past 12 hours a session gets no part URL and no complete", %{user: user, vault: vault} do
      bytes = big()
      session = start!(user, vault, bytes, "a.csv")
      :ok = put_all!(session, bytes)
      :ok = ago!(session.upload_id, Direct.staged_max_age_seconds() + 60)
      req = [%{"n" => 1, "sha256" => b64sum(hd(parts(bytes)))}]

      assert {:error, :upload_too_old} =
               Direct.part_urls(user, vault, session.upload_id, req, kind: :staged)

      assert {:error, :upload_too_old} = Direct.complete_staged(user, vault, session.upload_id)
    end
  end

  # ── Complete ───────────────────────────────────────────────────────

  describe "complete" do
    test "a retried complete answers the status and enqueues nothing", %{user: user, vault: vault} do
      id = stage!(user, vault, big(), "a.csv")

      assert {:ok, {:staged, %{status: "sealing"}}} = Direct.complete_staged(user, vault, id)
      assert length(all_enqueued(worker: SealAttachment)) == 1
    end

    test "the same bytes as the live row adopt it: no seal job, staging gone",
         %{user: user, vault: vault} do
      bytes = big()
      first = stage!(user, vault, bytes, "a.csv")
      assert :ok = seal(first)
      att = live(vault, session(first).path_hmac)

      session = start!(user, vault, bytes, "a.csv")
      :ok = put_all!(session, bytes)

      assert {:ok, {:committed, %Attachment{id: id}}} =
               Direct.complete_staged(user, vault, session.upload_id)

      assert id == att.id
      assert all_enqueued(worker: SealAttachment, args: %{"upload_id" => session.upload_id}) == []
      up = session(session.upload_id)
      assert up.completed_at && is_nil(up.staging_key)
      refute staging_mpu_open?(up)
      refute InMemory.staged?(up.storage_key)
    end
  end

  # ── Ordering ───────────────────────────────────────────────────────

  describe "ordering" do
    test "a newer write during sealing supersedes the staged upload", %{user: user, vault: vault} do
      id = stage!(user, vault, big(), "a.csv")

      {:ok, newer} =
        Attachments.upsert_attachment(user, vault, %{path: "a.csv", content: "plugin"})

      assert :ok = seal(id)

      up = session(id)
      assert up.superseded_at
      assert is_nil(up.completed_at)
      assert is_nil(up.staging_key)
      refute InMemory.staged?(staged_key(user, id))
      # Its sealed object is ciphertext nothing references: deleted.
      refute InMemory.exists?(up.sealed_key)
      assert live(vault, up.path_hmac).id == newer.id
      assert {:ok, %{status: "superseded"}} = Uploads.status(user, vault, id)
    end

    test "writing the same file twice: a verdict on the base mid-seal does not supersede",
         %{user: user, vault: vault} do
      a = stage!(user, vault, big(), "a.csv")
      assert :ok = seal(a)
      base = live(vault, session(a).path_hmac)
      assert is_nil(base.verified)

      second = big()
      b = stage!(user, vault, second, "a.csv")
      # The first write's verdict lands while the second seals: it moves the
      # row's seq, not its storage_key.
      assert :ok = run_verify(base)
      moved = Repo.get!(Attachment, base.id, skip_tenant_check: true)
      assert moved.seq != base.seq and moved.storage_key == base.storage_key

      assert :ok = seal(b)
      assert session(b).completed_at
      att = live(vault, session(b).path_hmac)
      assert att.storage_key == session(b).sealed_key
      assert :ok = run_verify(att)
      assert read!(user, vault, "a.csv") == second
    end

    test "staged B completing before A seals wins; A ends superseded", %{user: user, vault: vault} do
      a = stage!(user, vault, big(), "a.csv")
      second = big()
      b = stage!(user, vault, second, "a.csv")
      assert session(a).superseded_at

      assert :ok = seal(a)
      assert :ok = seal(b)

      assert session(b).completed_at
      refute session(a).completed_at
      assert is_nil(session(a).staging_key)
      att = live(vault, session(b).path_hmac)
      assert att.storage_key == session(b).sealed_key
    end

    test "a duplicate seal job is a no-op", %{user: user, vault: vault} do
      id = stage!(user, vault, big(), "a.csv")
      args = seal_job!(id).args
      assert :ok = perform_job(SealAttachment, args)
      att = live(vault, session(id).path_hmac)

      assert :ok = perform_job(SealAttachment, args)
      assert live(vault, session(id).path_hmac) == att

      # Unique while one is pending: a second insert conflicts.
      up = session(id)
      {:ok, %Oban.Job{conflict?: false}} = Oban.insert(Seal.job(%{up | id: Ecto.UUID.generate()}))
      {:ok, j1} = Oban.insert(Seal.job(up))
      {:ok, j2} = Oban.insert(Seal.job(up))
      assert j2.conflict? and j2.id == j1.id
    end
  end

  # ── Seal failures ──────────────────────────────────────────────────

  describe "seal failures" do
    test "a tampered staging object of equal length ends hash_mismatch with no row",
         %{user: user, vault: vault} do
      bytes = big()
      id = stage!(user, vault, bytes, "a.csv")
      key = InMemory.ns(staged_key(user, id), bucket: @bucket)
      <<b, rest::binary>> = bytes
      {:ok, _} = InMemory.put(key, <<Bitwise.bxor(b, 1), rest::binary>>)

      assert :ok = seal(id)

      up = session(id)
      assert up.seal_error == "hash_mismatch"
      refute up.completed_at
      assert is_nil(up.staging_key)
      refute InMemory.exists?(key)
      refute live(vault, up.path_hmac)
      refute InMemory.multipart_open?(up.sealed_key)

      assert {:ok, %{status: "failed", seal_error: "hash_mismatch"}} =
               Uploads.status(user, vault, id)
    end

    # The digest compare alone would also end this hash_mismatch, but only
    # after sealing and uploading every segment; this pins the per-part
    # check (fail fast, before any sealed byte leaves the worker).
    test "a tampered first part fails before any segment is sealed and uploaded",
         %{user: user, vault: vault} do
      HookedStorage.install()
      bytes = big()
      id = stage!(user, vault, bytes, "a.csv")
      key = InMemory.ns(staged_key(user, id), bucket: @bucket)
      <<b, rest::binary>> = bytes
      {:ok, _} = InMemory.put(key, <<Bitwise.bxor(b, 1), rest::binary>>)

      test_pid = self()

      HookedStorage.hook({:upload_part, 5}, fn [_key, _mpu, n | _] ->
        send(test_pid, {:final_part, n})
        :pass
      end)

      assert :ok = seal(id)
      HookedStorage.unhook({:upload_part, 5})

      assert session(id).seal_error == "hash_mismatch"
      refute_received {:final_part, _}
    end

    test "a staging object gone under a sealing session ends staging_expired",
         %{user: user, vault: vault} do
      id = stage!(user, vault, big(), "a.csv")
      :ok = InMemory.delete(staged_key(user, id), bucket: @bucket)

      assert :ok = seal(id)
      assert session(id).seal_error == "staging_expired"
      refute live(vault, session(id).path_hmac)
    end

    test "a crash after the final object assembled, a rotation at the commit: the next run commits without a reseal",
         %{user: user, vault: vault} do
      HookedStorage.install()
      bytes = big()
      id = stage!(user, vault, bytes, "a.csv")

      # A rotation lands right after the final CompleteMultipartUpload: the
      # session's key is rewrapped (same file key, new wrap) and the user is
      # held, so the commit refuses and the job snoozes.
      HookedStorage.hook({:complete_multipart_upload, 3}, fn [key, mpu, parts] ->
        result = InMemory.complete_multipart_upload(key, mpu, parts)
        :ok = rewrap!(user, id)
        lock!(user)
        result
      end)

      assert {:snooze, _} = seal(id)
      HookedStorage.unhook({:complete_multipart_upload, 3})
      up = session(id)
      assert up.assembled_at && up.sealed_key && is_nil(up.completed_at)
      rewrapped = up.wrapped_file_key

      unlock!(user)
      sealed_key = up.sealed_key
      assert :ok = seal(id)

      up = session(id)
      assert up.completed_at
      assert up.sealed_key == sealed_key
      att = live(vault, up.path_hmac)
      assert att.storage_key == sealed_key
      assert att.wrapped_file_key == rewrapped
      assert :ok = run_verify(att)
      assert read!(user, vault, "a.csv") == bytes
    end

    test "a rotation holding the user snoozes the seal", %{user: user, vault: vault} do
      id = stage!(user, vault, big(), "a.csv")
      lock!(user)
      assert {:snooze, _} = seal(id)
      assert is_nil(session(id).sealed_key)
    end
  end

  # ── Cleanup ────────────────────────────────────────────────────────

  describe "cleanup (storage first)" do
    test "abort of an open session aborts the staging MPU, then clears the pointer",
         %{user: user, vault: vault} do
      bytes = big()
      session = start!(user, vault, bytes, "a.csv")
      :ok = put_all!(session, bytes)
      up = session(session.upload_id)
      assert staging_mpu_open?(up)

      assert :ok = Uploads.abort(user, vault, session.upload_id)

      up = session(session.upload_id)
      refute staging_mpu_open?(up)
      assert up.seal_error == "aborted"
      assert is_nil(up.staging_key)
      assert %{server: 0, pending_bytes: 0} = Uploads.open_sessions(user)
    end

    # One abort helper for every session kind and the seal's final upload:
    # an upload that is already gone is done, not a logged storage error.
    test "aborting a multipart upload that is already gone is done", %{user: user} do
      key = Storage.staging_key(user.id, Ecto.UUID.generate())
      assert :ok = Uploads.abort_storage(key, "gone", Storage.staging_opts())
    end

    test "an S3 delete error keeps the row and its pointer; the sweep retries",
         %{user: user, vault: vault} do
      HookedStorage.install()
      id = stage!(user, vault, big(), "a.csv")

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :attachments, :staged_cleanup_failed]
        ])

      HookedStorage.hook({:delete, 2}, fn _ -> {:error, :boom} end)
      assert :ok = Uploads.abort(user, vault, id)

      up = session(id)
      assert up.seal_error == "aborted"
      assert up.staging_key
      assert InMemory.staged?(up.storage_key)
      assert_received {[:engram, :attachments, :staged_cleanup_failed], ^ref, %{count: 1}, _}
      # Terminal: out of the cap and pending bytes, still in the v3 budget.
      assert %{server: 0, pending_bytes: 0, v3_hour_bytes: v3} =
               Uploads.open_sessions(user, v3_hour: true)

      assert v3 == up.size_bytes

      HookedStorage.unhook({:delete, 2})
      assert :ok = perform_job(AttachmentUploadExpiry, %{})

      up = session(id)
      assert up
      assert is_nil(up.staging_key)
      refute InMemory.staged?(up.storage_key)
    end

    test "the sweep drops an open session at 12 h and an uncommitted one at 24 h",
         %{user: user, vault: vault} do
      bytes = big()
      open = start!(user, vault, bytes, "open.csv")
      :ok = put_all!(open, bytes)
      sealing = stage!(user, vault, big(), "sealing.csv")
      young = start!(user, vault, bytes, "young.csv")

      :ok = ago!(open.upload_id, 13 * 3600)
      :ok = ago!(sealing, 13 * 3600)
      open_up = session(open.upload_id)

      assert :ok = perform_job(AttachmentUploadExpiry, %{})
      refute session(open.upload_id)
      refute staging_mpu_open?(open_up)
      assert session(sealing).staging_key
      assert session(young.upload_id)

      :ok = ago!(sealing, 25 * 3600)
      assert :ok = perform_job(AttachmentUploadExpiry, %{})
      refute session(sealing)
      refute InMemory.staged?(staged_key(user, sealing))

      # Its seal job then finds no row: it deletes the staging key, done.
      assert :ok = seal(sealing)
    end

    test "vault delete drops staged plaintext in the staging bucket, never the attachments bucket",
         %{user: user, vault: vault} do
      bytes = big()
      open = start!(user, vault, bytes, "open.csv")
      :ok = put_all!(open, bytes)
      sealing = stage!(user, vault, big(), "sealing.csv")
      open_up = session(open.upload_id)

      {1, _} =
        Repo.update_all(
          from(v in Engram.Vaults.Vault, where: v.id == ^vault.id),
          [set: [deleted_at: DateTime.add(DateTime.utc_now(:second), -31, :day)]],
          skip_tenant_check: true
        )

      bypass = Bypass.open()
      Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
      on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

      Bypass.expect(bypass, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": {"status": "acknowledged"}}))
      end)

      assert :ok = Engram.Workers.CleanupVault.perform_cleanup(vault.id, user.id)

      refute staging_mpu_open?(open_up)
      refute InMemory.staged?(staged_key(user, sealing))
      refute InMemory.exists?(staged_key(user, sealing))
      assert Repo.aggregate(Upload, :count, skip_tenant_check: true) == 0

      # The seal job finds no row and ends.
      assert :ok = seal(sealing)
    end

    test "account delete drops staged plaintext", %{user: user, vault: vault} do
      bytes = big()
      open = start!(user, vault, bytes, "open.csv")
      :ok = put_all!(open, bytes)
      sealing = stage!(user, vault, big(), "sealing.csv")
      open_up = session(open.upload_id)

      assert :ok = Uploads.drop_staged(user, :all)

      refute staging_mpu_open?(open_up)
      refute InMemory.staged?(staged_key(user, sealing))
      assert is_nil(session(open.upload_id).staging_key)
      assert is_nil(session(sealing).staging_key)
    end
  end

  describe "the lane" do
    test "seal jobs count in VerifyLane bytes", %{user: user, vault: vault} do
      bytes = big()
      _ = stage!(user, vault, bytes, "a.csv")
      assert %{bytes: n} = VerifyLane.refresh()
      assert n >= byte_size(bytes)
    end

    test "a 32x file of 8 segments seals under 64 MiB of binary memory",
         %{user: user, vault: vault} do
      size = 8 * @part
      bytes = for i <- 0..7, into: <<>>, do: ratio_27x(i, @part)
      id = stage!(user, vault, bytes, "zeros.bin")
      {:ok, held} = InMemory.get(InMemory.ns(staged_key(user, id), bucket: @bucket))

      {result, peak} =
        Engram.Test.HeldBinaries.peak(fn -> seal(id) end,
          skip: Engram.Test.HeldBinaries.ids(self())
        )

      _ = byte_size(held)
      assert :ok = result
      assert session(id).completed_at
      assert live(vault, session(id).path_hmac).sealed_size < div(size, 20)
      assert peak < 64 * @mib, "seal binary peak #{div(peak, @mib)} MiB"
    end
  end

  # 150 random bytes in every 4 KiB block: about 27x under zstd.
  defp ratio_27x(i, len) do
    :rand.seed(:exsss, {i, 1, 2})

    for _ <- 1..div(len, 4096), into: <<>> do
      <<:rand.bytes(150)::binary, 0::size(3946 * 8)>>
    end
  end

  # ── Rotation fixtures ──────────────────────────────────────────────

  defp lock!(user), do: set_user!(user, dek_rotation_locked_at: DateTime.utc_now())
  defp unlock!(user), do: set_user!(user, dek_rotation_locked_at: nil)

  defp set_user!(user, set) do
    {1, _} =
      Repo.update_all(from(u in Engram.Accounts.User, where: u.id == ^user.id), [set: set],
        skip_tenant_check: true
      )

    Engram.Cache.evict(:user, user.id)
    :ok
  end

  # A rotation's rewrap of the session: the same file key under a new wrap.
  defp rewrap!(user, id) do
    up = session(id)
    {:ok, dek} = Crypto.get_dek(Crypto.fresh_user(user))
    {:ok, file_key} = Uploads.file_key(user, up, up.attachment_id)
    {wrapped, nonce} = Attachments.SegmentedCipher.wrap_key(file_key, dek, up.attachment_id)

    {1, _} =
      Repo.update_all(
        from(u in Upload, where: u.id == ^id),
        [set: [wrapped_file_key: wrapped, file_key_nonce: nonce]],
        skip_tenant_check: true
      )

    :ok
  end

  describe "a re-seal of the file an upload is waiting to replace" do
    setup %{user: user, vault: vault} do
      :ok = HookedStorage.install()
      old = Engram.Fixtures.v1_attachment!(user, vault, "a.csv", "old bytes")
      %{old: old, bytes: big()}
    end

    test "before the seal: the upload still wins", ctx do
      %{user: user, vault: vault, old: old, bytes: bytes} = ctx
      id = stage!(user, vault, bytes, "a.csv")
      assert :ok = Reseal.convert(old.id, user.id)

      assert :ok = seal(id)
      assert %{completed_at: %DateTime{}, superseded_at: nil} = session(id)
      assert :ok = run_verify(Repo.get!(Attachment, old.id, skip_tenant_check: true))
      assert read!(user, vault, "a.csv") == bytes
    end

    test "undone before the seal: the upload still wins", ctx do
      %{user: user, vault: vault, old: old, bytes: bytes} = ctx
      assert :ok = Reseal.convert(old.id, user.id)

      rec =
        Repo.get_by!(ResealRecord, [attachment_id: old.id], skip_tenant_check: true)

      id = stage!(user, vault, bytes, "a.csv")
      assert :ok = Reseal.revert(rec.id, user.id)

      assert :ok = seal(id)
      assert %{completed_at: %DateTime{}, superseded_at: nil} = session(id)
      assert :ok = run_verify(Repo.get!(Attachment, old.id, skip_tenant_check: true))
      assert read!(user, vault, "a.csv") == bytes
    end

    test "between the seal's load and its commit: the upload still wins", ctx do
      %{user: user, vault: vault, old: old} = ctx
      id = stage!(user, vault, "new bytes", "a.csv")
      test = self()

      # A small file: its read-back, after the seal loaded its session.
      HookedStorage.hook({:get_range_version, 4}, fn _ ->
        HookedStorage.unhook({:get_range_version, 4})
        send(test, {:reseal, Reseal.convert(old.id, user.id)})
        :pass
      end)

      assert :ok = seal(id)
      assert_received {:reseal, :ok}
      assert %{completed_at: %DateTime{}, superseded_at: nil} = session(id)
      assert read!(user, vault, "a.csv") == "new bytes"
    end
  end
end
