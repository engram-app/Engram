defmodule Engram.Attachments.DownloadCopiesTest do
  @moduledoc """
  Direct MCP downloads (spec
  `docs/superpowers/specs/2026-12-24-mcp-direct-downloads.md`): a worker
  decrypts the file into the private staging bucket, the agent GETs the
  copy with a presigned URL, and the copy is deleted soon after. The agent
  is the in-memory adapter's presigned GET; the staging bucket is its own
  namespace there.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Engram.Test.RandomText

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.DownloadCopies
  alias Engram.Attachments.DownloadCopy
  alias Engram.Fixtures
  alias Engram.MCP.Handlers
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory
  alias Engram.Test.AttachmentsV3
  alias Engram.Test.HookedStorage
  alias Engram.Workers.AttachmentUploadExpiry
  alias Engram.Workers.CopyAttachment
  alias Engram.Workers.DropDownloadCopy

  @part 8 * 1024 * 1024
  @bucket "engram-test-upload-staging"
  @path "Docs/private name.pdf"

  setup do
    ServiceConfig.put_override(:mcp_direct_downloads, true)
    prev = Application.get_env(:engram, :storage_staging_bucket)
    Application.put_env(:engram, :storage_staging_bucket, @bucket)
    on_exit(fn -> Application.put_env(:engram, :storage_staging_bucket, prev) end)

    {:ok, user} = Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = Fixtures.insert_vault!(user, "Copies")
    %{user: user, vault: vault}
  end

  defp upload!(ctx, bytes, path \\ @path, mime \\ "application/pdf") do
    {:ok, _} =
      Attachments.upsert_attachment(ctx.user, ctx.vault, %{
        path: path,
        content: bytes,
        mime_type: mime
      })

    meta!(ctx, path)
  end

  defp meta!(ctx, path) do
    {:ok, %Attachment{} = att} = Attachments.get_attachment_meta(ctx.user, ctx.vault, path)
    att
  end

  defp request(ctx, att), do: DownloadCopies.request(ctx.user, ctx.vault, att)

  defp copies,
    do: Repo.all(from(c in DownloadCopy, order_by: c.id), skip_tenant_check: true)

  defp set!(id, set),
    do:
      Repo.update_all(from(c in DownloadCopy, where: c.id == ^id), [set: set],
        skip_tenant_check: true
      )

  defp jobs(worker),
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(worker)))

  defp args(copy), do: %{"copy_id" => copy.id, "user_id" => copy.user_id}

  defp run_copy(copy),
    do: perform_job(CopyAttachment, Map.put(args(copy), "size_bytes", copy.size_bytes))

  defp drop(copy), do: perform_job(DropDownloadCopy, args(copy))

  # Asked, copied by the worker, asked again: `{url, copy}`.
  defp ready!(ctx, att) do
    assert {:preparing, _} = request(ctx, att)
    copy = List.last(copies())
    assert :ok = run_copy(copy)
    assert {:ready, %{url: url}} = request(ctx, att)
    {url, Repo.reload!(copy, skip_tenant_check: true)}
  end

  defp ago(s), do: DateTime.add(DateTime.utc_now(:second), -s)

  describe "a download" do
    test "is copied by the worker, served by a presigned GET, then deleted", ctx do
      bytes = random_text(2 * @part + 77)
      att = upload!(ctx, bytes)
      {url, copy} = ready!(ctx, att)

      assert {:ok, ^bytes} = InMemory.get_presigned(url)
      assert copy.object_key =~ ~r"^#{ctx.user.id}/downloads/[\w-]{43}$"
      refute InMemory.exists?(copy.object_key)
      refute InMemory.multipart_open?(copy.object_key, bucket: @bucket)

      set!(copy.id, expires_at: ago(DownloadCopies.grace_seconds() + 1))
      assert :ok = drop(copy)
      refute InMemory.staged?(copy.object_key)
      assert [%{object_key: nil, dropped_at: %DateTime{}}] = copies()
    end

    test "opens formats 1 and 3 through the same read", ctx do
      v1 = Fixtures.v1_attachment!(ctx.user, ctx.vault, "old.bin", "format one bytes")
      {url, _} = ready!(ctx, meta!(ctx, v1.path))
      assert {:ok, "format one bytes"} = InMemory.get_presigned(url)

      bytes = AttachmentsV3.text(@part + 10)
      upload!(ctx, bytes, "new.txt", "text/plain")
      row = Repo.get_by!(Attachment, [id: meta!(ctx, "new.txt").id], skip_tenant_check: true)
      _ = AttachmentsV3.v3_row!(ctx.user, row, bytes)
      {url, _} = ready!(ctx, meta!(ctx, "new.txt"))
      assert {:ok, ^bytes} = InMemory.get_presigned(url)
    end

    test "the URL forces a download, carries the stored type and no file name", ctx do
      test_pid = self()
      :ok = HookedStorage.install()

      HookedStorage.hook({:sign_url, 2}, fn [_key, opts] ->
        send(test_pid, {:signed, opts})
        :pass
      end)

      ready!(ctx, upload!(ctx, "<script>1</script>", "evil name.html", "text/html"))
      assert_received {:signed, opts}

      assert opts[:method] == :get
      assert opts[:bucket] == @bucket
      assert opts[:ttl] == 600

      assert Map.new(opts[:query]) == %{
               "response-content-disposition" => "attachment",
               "response-content-type" => "text/html",
               "response-cache-control" => "private, no-store"
             }
    end

    test "a second request reuses the copy and moves its expiry", ctx do
      att = upload!(ctx, "bytes")
      {_url, copy} = ready!(ctx, att)
      set!(copy.id, expires_at: ago(10))

      assert {:ready, %{expires_at: later}} = request(ctx, att)
      assert [%{id: id, expires_at: ^later}] = copies()
      assert id == copy.id
      # Its delete job waits for the later URL.
      assert {:snooze, s} = drop(copy)
      assert_in_delta s, 600 + DownloadCopies.grace_seconds(), 5
      assert InMemory.staged?(copy.object_key)
    end

    test "a copy past its reuse window is replaced and deleted", ctx do
      att = upload!(ctx, "bytes")
      {_url, copy} = ready!(ctx, att)
      set!(copy.id, ready_at: ago(DownloadCopies.reuse_seconds() + 1))

      assert {:preparing, _} = request(ctx, att)
      assert [%{dropped_at: %DateTime{}}, %{ready_at: nil, dropped_at: nil}] = copies()
      assert_enqueued(worker: DropDownloadCopy, args: args(copy))
    end

    test "polling while it is prepared queues one copy", ctx do
      att = upload!(ctx, "bytes")
      for _ <- 1..3, do: assert({:preparing, 5} = request(ctx, att))
      assert [_] = copies()
      assert [_] = all_enqueued(worker: CopyAttachment)
    end

    test "a request waits for the worker up to its deadline", ctx do
      att = upload!(ctx, "bytes")
      assert {:preparing, _} = request(ctx, att)
      assert :ok = run_copy(hd(copies()))
      until = System.monotonic_time(:millisecond) + 5_000

      assert {:ready, _} =
               DownloadCopies.request(ctx.user, ctx.vault, att, wait_until: until)
    end
  end

  describe "the version" do
    test "an overwritten file is never served from the old copy", ctx do
      {_url, old} = ready!(ctx, upload!(ctx, "version one"))
      {url, new} = ready!(ctx, upload!(ctx, "version two"))

      assert {:ok, "version two"} = InMemory.get_presigned(url)
      refute new.id == old.id
      assert %{dropped_at: %DateTime{}} = Repo.reload!(old, skip_tenant_check: true)
      assert :ok = drop(old)
      refute InMemory.staged?(old.object_key)
      assert InMemory.staged?(new.object_key)
    end

    # The caller read the row before the overwrite; the copy is of the new one.
    test "a request holding the old row keeps and serves the new version's copy", ctx do
      old = upload!(ctx, "version one")
      {_url, copy} = ready!(ctx, upload!(ctx, "version two, longer"))

      assert {:ready, %{url: url, size_bytes: 19}} = request(ctx, old)
      assert {:ok, "version two, longer"} = InMemory.get_presigned(url)
      assert %{dropped_at: nil} = Repo.reload!(copy, skip_tenant_check: true)
    end

    test "a file overwritten before the job ran is not copied", ctx do
      assert {:preparing, _} = request(ctx, upload!(ctx, "version one"))
      [copy] = copies()
      upload!(ctx, "version two")

      assert :ok = run_copy(copy)
      refute InMemory.staged?(copy.object_key)
      assert [%{ready_at: nil, dropped_at: %DateTime{}, object_key: nil}] = copies()
    end
  end

  describe "tenant checks" do
    test "the job refuses a copy whose owner does not own the file", ctx do
      assert {:preparing, _} = request(ctx, upload!(ctx, "mine"))
      [copy] = copies()
      {:ok, other} = Fixtures.user_with_dek_fixture()
      set!(copy.id, user_id: other.id)

      assert :ok = run_copy(%{copy | user_id: other.id})
      refute InMemory.staged?(copy.object_key)
      assert [%{ready_at: nil, dropped_at: %DateTime{}}] = copies()
    end

    test "a job naming another user's copy does nothing", ctx do
      assert {:preparing, _} = request(ctx, upload!(ctx, "mine"))
      [copy] = copies()
      {:ok, other} = Fixtures.user_with_dek_fixture()

      assert :ok = run_copy(%{copy | user_id: other.id})
      assert [%{ready_at: nil, dropped_at: nil}] = copies()
    end

    test "the job refuses a file in a deleted vault", ctx do
      assert {:preparing, _} = request(ctx, upload!(ctx, "mine"))
      [copy] = copies()

      Repo.update_all(
        from(v in Engram.Vaults.Vault, where: v.id == ^ctx.vault.id),
        [set: [deleted_at: DateTime.utc_now(:second)]],
        skip_tenant_check: true
      )

      assert :ok = run_copy(copy)
      assert [%{ready_at: nil, dropped_at: %DateTime{}}] = copies()
    end
  end

  describe "deletion" do
    test "a deleted file's copy goes at once, not at its expiry", ctx do
      {_url, copy} = ready!(ctx, upload!(ctx, "bytes"))
      :ok = Attachments.delete_attachment(ctx.user, ctx.vault, @path)

      assert %{dropped_at: %DateTime{}} = Repo.reload!(copy, skip_tenant_check: true)
      assert Enum.any?(all_enqueued(worker: DropDownloadCopy), &(&1.state == "available"))
      assert :ok = drop(copy)
      refute InMemory.staged?(copy.object_key)
    end

    test "a batch delete drops them too", ctx do
      {_url, copy} = ready!(ctx, upload!(ctx, "bytes"))
      {:ok, %{deleted: 1}} = Attachments.batch_delete(ctx.user, ctx.vault, [@path])
      assert %{dropped_at: %DateTime{}} = Repo.reload!(copy, skip_tenant_check: true)
    end

    test "a vault delete drops them", ctx do
      {_url, copy} = ready!(ctx, upload!(ctx, "bytes"))
      {:ok, _} = Engram.Vaults.delete_vault(ctx.user, ctx.vault.id)
      assert %{dropped_at: %DateTime{}} = Repo.reload!(copy, skip_tenant_check: true)
    end

    test "purge deletes the bytes now, for one vault or the whole user", ctx do
      {_url, copy} = ready!(ctx, upload!(ctx, "bytes"))
      other = Fixtures.insert_vault!(ctx.user, "Other")
      assert :ok = DownloadCopies.purge(ctx.user, other)
      assert InMemory.staged?(copy.object_key)
      assert :ok = DownloadCopies.purge(ctx.user, ctx.vault)
      refute InMemory.staged?(copy.object_key)

      {_url, copy} = ready!(ctx, upload!(ctx, "bytes", "b.pdf"))
      assert :ok = DownloadCopies.purge(ctx.user, :all)
      refute InMemory.staged?(copy.object_key)
    end

    test "a copy dropped while the job writes leaves nothing behind", ctx do
      :ok = HookedStorage.install()
      att = upload!(ctx, random_text(@part + 5))
      assert {:preparing, _} = request(ctx, att)
      [copy] = copies()

      # The delete lands after the last liveness check, before "ready".
      HookedStorage.hook({:complete_multipart_upload, 4}, fn _ ->
        set!(copy.id, dropped_at: DateTime.utc_now(:second), object_key: nil)
        :pass
      end)

      assert :ok = run_copy(copy)
      refute InMemory.staged?(copy.object_key)
      assert [%{ready_at: nil, object_key: nil}] = copies()
    end

    test "a failed delete keeps the pointer for the sweep", ctx do
      :ok = HookedStorage.install()
      {_url, copy} = ready!(ctx, upload!(ctx, "bytes"))
      set!(copy.id, expires_at: ago(DownloadCopies.grace_seconds() + 1))
      HookedStorage.hook({:delete, 2}, fn _ -> {:error, :timeout} end)

      log = capture_log(fn -> assert {:error, _} = drop(copy) end)
      refute log =~ copy.object_key
      assert [%{object_key: key}] = copies()
      assert key == copy.object_key

      HookedStorage.unhook({:delete, 2})
      assert :ok = perform_job(AttachmentUploadExpiry, %{})
      refute InMemory.staged?(copy.object_key)
      assert [%{object_key: nil}] = copies()
    end

    test "the sweep keeps live copies, reports the oldest and purges spent rows", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), [DownloadCopies.age_event()])
      {_url, live} = ready!(ctx, upload!(ctx, "bytes"))
      set!(live.id, inserted_at: ago(500))
      {_url, spent} = ready!(ctx, upload!(ctx, "more", "b.pdf"))
      set!(spent.id, expires_at: ago(9_000), inserted_at: ago(9_000))

      assert :ok = perform_job(AttachmentUploadExpiry, %{})
      assert InMemory.staged?(live.object_key)
      refute InMemory.staged?(spent.object_key)
      assert [%{id: id}] = copies()
      assert id == live.id
      event = DownloadCopies.age_event()
      assert_received {^event, ^ref, %{age_s: age}, _}
      assert_in_delta age, 500, 10
    end
  end

  describe "failures" do
    test "a storage error retries, and the last one sends the agent to the server", ctx do
      :ok = HookedStorage.install()
      att = upload!(ctx, random_text(@part + 5))
      assert {:preparing, _} = request(ctx, att)
      [copy] = copies()
      HookedStorage.hook({:upload_part, 5}, fn _ -> {:error, :timeout} end)
      job = Map.put(args(copy), "size_bytes", copy.size_bytes)

      assert {:error, _} = perform_job(CopyAttachment, job, attempt: 1)
      assert [%{dropped_at: nil}] = copies()
      assert {:error, reason} = perform_job(CopyAttachment, job, attempt: 4, max_attempts: 4)
      refute inspect(reason) =~ copy.object_key

      assert [%{failed_at: %DateTime{}, object_key: nil}] = copies()
      refute InMemory.multipart_open?(copy.object_key, bucket: @bucket)
      assert :server = request(ctx, att)
      # Later it is tried again.
      set!(copy.id, failed_at: ago(3_000))
      assert {:preparing, _} = request(ctx, att)
    end

    test "giving up while deletes fail too keeps the pointer", ctx do
      :ok = HookedStorage.install()
      att = upload!(ctx, random_text(@part + 5))
      assert {:preparing, _} = request(ctx, att)
      [copy] = copies()
      HookedStorage.hook({:upload_part, 5}, fn _ -> {:error, :timeout} end)
      HookedStorage.hook({:delete, 2}, fn _ -> {:error, :timeout} end)
      job = Map.put(args(copy), "size_bytes", copy.size_bytes)

      assert {:error, _} = perform_job(CopyAttachment, job, attempt: 4, max_attempts: 4)
      assert [%{failed_at: %DateTime{}, object_key: key}] = copies()
      assert key == copy.object_key
      assert :server = request(ctx, att)

      HookedStorage.unhook({:delete, 2})
      assert :ok = drop(copy)
      assert [%{object_key: nil}] = copies()
    end

    test "a retry starts over and leaves no open upload", ctx do
      :ok = HookedStorage.install()
      bytes = random_text(@part + 5)
      att = upload!(ctx, bytes)
      assert {:preparing, _} = request(ctx, att)
      [copy] = copies()
      HookedStorage.hook({:complete_multipart_upload, 4}, fn _ -> {:error, :timeout} end)
      assert {:error, _} = run_copy(copy)
      HookedStorage.unhook({:complete_multipart_upload, 4})
      assert :ok = run_copy(copy)
      assert {:ready, %{url: url}} = request(ctx, att)
      assert {:ok, ^bytes} = InMemory.get_presigned(url)
      refute InMemory.multipart_open?(copy.object_key, bucket: @bucket)
    end

    # A raise or a kill on the last attempt never reaches `give_up/1`.
    test "a crash on the last attempt sends the agent to the server at once", ctx do
      :ok = HookedStorage.install()
      att = upload!(ctx, random_text(@part + 5))
      assert {:preparing, _} = request(ctx, att)

      HookedStorage.hook({:upload_part, 5}, fn _ -> raise DBConnection.ConnectionError, "gone" end)

      for _ <- 1..4, do: Oban.drain_queue(queue: :attachment_copy, with_scheduled: true)
      assert [%{state: "discarded"}] = jobs(CopyAttachment)

      assert :server = request(ctx, att)
      assert [%{failed_at: %DateTime{}}] = copies()
    end

    # The other run finishes at whichever storage call this one makes first.
    test "a duplicate run leaves the ready copy's object", ctx do
      :ok = HookedStorage.install()
      bytes = random_text(@part + 5)
      att = upload!(ctx, bytes)
      assert {:preparing, _} = request(ctx, att)
      [copy] = copies()

      other_run = fn _ ->
        for call <- [{:delete, 2}, {:start_multipart, 2}], do: HookedStorage.unhook(call)
        assert :ok = run_copy(copy)
        :pass
      end

      HookedStorage.hook({:delete, 2}, other_run)
      HookedStorage.hook({:start_multipart, 2}, other_run)

      assert :ok = run_copy(copy)
      assert {:ready, %{url: url}} = request(ctx, att)
      assert {:ok, ^bytes} = InMemory.get_presigned(url)
      refute InMemory.multipart_open?(copy.object_key, bucket: @bucket)
    end

    # An upload another run aborted must not take the finished object with it.
    test "a run whose upload was aborted leaves the ready copy's object", ctx do
      :ok = HookedStorage.install()
      bytes = random_text(@part + 5)
      att = upload!(ctx, bytes)
      assert {:preparing, _} = request(ctx, att)
      [copy] = copies()

      HookedStorage.hook({:upload_part, 5}, fn _ ->
        HookedStorage.unhook({:upload_part, 5})
        assert :ok = run_copy(copy)
        :pass
      end)

      _ = run_copy(copy)
      assert {:ready, %{url: url}} = request(ctx, att)
      assert {:ok, ^bytes} = InMemory.get_presigned(url)
    end

    test "a copy no worker made in time is given up", ctx do
      att = upload!(ctx, "bytes")
      assert {:preparing, _} = request(ctx, att)
      set!(hd(copies()).id, expires_at: ago(1))
      assert :server = request(ctx, att)
    end
  end

  describe "when the server route answers" do
    test "the flag off, no staging bucket, an empty file, one being verified", ctx do
      att = upload!(ctx, "bytes")
      assert :server = request(ctx, upload!(ctx, "", "empty.txt"))
      assert :server = request(ctx, %{att | verified: nil})

      ServiceConfig.put_override(:mcp_direct_downloads, false)
      assert :server = request(ctx, att)
      ServiceConfig.put_override(:mcp_direct_downloads, true)
      Application.put_env(:engram, :storage_staging_bucket, nil)
      assert :server = request(ctx, att)
      assert copies() == []
    end

    test "past the hourly bytes or copies", ctx do
      att = upload!(ctx, "bytes")
      {_url, copy} = ready!(ctx, att)
      next = upload!(ctx, "next", "b.pdf")

      set!(copy.id, size_bytes: Engram.Attachments.Direct.v3_hourly_plaintext_bytes())
      assert :server = request(ctx, next)
      # The hour is rolling, and another user's budget is their own.
      set!(copy.id, inserted_at: ago(3_700))
      assert {:preparing, _} = request(ctx, next)
    end

    test "with too many in the making it waits without queueing more", ctx do
      atts =
        for i <- 0..DownloadCopies.max_preparing(), do: upload!(ctx, "b#{i}", "f#{i}.pdf")

      for att <- atts, do: assert({:preparing, _} = request(ctx, att))
      assert length(copies()) == DownloadCopies.max_preparing()
    end
  end

  describe "sharing the slots" do
    defp age_jobs!(copy_id, seconds) do
      Repo.update_all(
        from(j in Oban.Job, where: fragment("?->>'copy_id'", j.args) == ^copy_id),
        set: [scheduled_at: DateTime.add(DateTime.utc_now(), -seconds)]
      )
    end

    defp running!(copy, at) do
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker == "Engram.Workers.CopyAttachment" and
              fragment("?->>'copy_id'", j.args) == ^copy.id
        ),
        set: [state: "executing", attempted_at: at]
      )
    end

    test "with every slot taken the server route answers, queueing nothing", ctx do
      waiting = upload!(ctx, "waiting")
      assert {:preparing, _} = request(ctx, waiting)
      [copy] = copies()
      next = upload!(ctx, "next", "b.pdf")

      age_jobs!(copy.id, 3)
      assert {:preparing, _} = request(ctx, waiting)
      age_jobs!(copy.id, 10)
      assert :server = request(ctx, next)
      assert :server = request(ctx, waiting)
      assert [_] = copies()

      # Running is not waiting.
      running!(copy, DateTime.utc_now())
      assert {:preparing, _} = request(ctx, waiting)
      assert {:preparing, _} = request(ctx, next)
    end

    test "a user's second copy waits its turn without holding a slot", ctx do
      for p <- ["a.pdf", "b.pdf"], do: request(ctx, upload!(ctx, p, p))
      [first, second] = copies()
      now = DateTime.utc_now()
      running!(first, DateTime.add(now, -1))

      assert {:snooze, 2} = run_copy(second)
      assert [_, %{ready_at: nil, dropped_at: nil}] = copies()
      # The one that started first is not held up by the later one.
      refute DownloadCopies.wait_turn?(args(first), DateTime.add(now, -1))
      # A run a deploy cut hours ago holds nobody up.
      running!(first, DateTime.add(now, -7_200))
      assert :ok = run_copy(second)
    end

    test "another user's copy does not hold it up", ctx do
      assert {:preparing, _} = request(ctx, upload!(ctx, "bytes"))
      [copy] = copies()
      running!(copy, DateTime.add(DateTime.utc_now(), -1))

      args = %{"copy_id" => Ecto.UUID.generate(), "user_id" => Ecto.UUID.generate()}
      refute DownloadCopies.wait_turn?(args, DateTime.utc_now())
    end
  end

  test "a delete of many files queues its drop jobs in one statement", ctx do
    paths = for i <- 1..5, do: "f#{i}.pdf"
    for p <- paths, do: request(ctx, upload!(ctx, p, p))

    {_, inserts} =
      Engram.ObanInsertCount.count(fn ->
        Repo.with_tenant!(ctx.user.id, fn -> DownloadCopies.drop_vault(ctx.vault.id) end)
      end)

    assert inserts == 1
    assert Enum.all?(copies(), & &1.dropped_at)
  end

  describe "the tools" do
    defp target(ctx, path \\ @path),
      do:
        Handlers.handle("get_attachment_download_target", ctx.user, ctx.vault, %{"path" => path})

    test "the download target answers preparing, then the direct URL", ctx do
      att = upload!(ctx, "bytes")
      assert {:error, {:attachment_preparing, msg, meta}} = target(ctx)
      assert msg =~ "Make the same call again in 5 seconds"
      assert msg =~ "/api/attachments/"
      assert Map.values(meta) == [5]

      assert :ok = run_copy(hd(copies()))
      assert {:ok, text, payload} = target(ctx)
      assert {:ok, "bytes"} = InMemory.get_presigned(payload["url"])
      assert payload["size_bytes"] == att.size_bytes
      # The published output schema's fields, no more.
      {:ok, tool} = Engram.MCP.Tools.get("get_attachment_download_target")
      assert Map.keys(payload) -- Map.keys(tool.outputSchema["properties"]) == []
      assert text =~ "/api/attachments/Docs/private%20name.pdf?raw=1"
      assert text =~ "NO authorization header"
      assert text =~ payload["url"]
    end

    test "read_notes shows a file being prepared as found", ctx do
      upload!(ctx, "bytes")
      args = %{"paths" => [@path]}
      assert {:ok, _, %{"notes" => [entry]}} = read_notes(ctx, args)
      assert %{"found" => true, "attachment" => %{"status" => "preparing"}} = entry

      assert :ok = run_copy(hd(copies()))
      assert {:ok, _, %{"notes" => [entry]}} = read_notes(ctx, args)
      assert %{"found" => true, "attachment" => %{"credential" => "none"} = target} = entry
      assert {:ok, "bytes"} = InMemory.get_presigned(target["url"])
      assert target["fallback_url"] =~ "/api/attachments/Docs/private%20name.pdf?raw=1"
      assert {:ok, _, 0} = DateTime.from_iso8601(target["expires_at"])
    end

    defp read_notes(ctx, args), do: Handlers.handle("read_notes", ctx.user, ctx.vault, args)
  end

  test "no key, URL or name reaches a job arg or a log line", ctx do
    log =
      capture_log(fn ->
        {url, copy} = ready!(ctx, upload!(ctx, "bytes"))
        jobs = Repo.all(from(j in Oban.Job, select: j.args))
        dump = inspect(jobs, limit: :infinity)
        refute dump =~ "downloads/"
        refute dump =~ copy.source_key
        refute dump =~ "private name"
        send(self(), {:secrets, [url, copy.object_key, "private name"]})
      end)

    assert_received {:secrets, secrets}
    for s <- secrets, do: refute(log =~ s)
  end
end
