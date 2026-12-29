defmodule Engram.Workers.ReconcileAttachmentBlobsTest do
  @moduledoc """
  #2159: a live row whose blob sits behind delete markers in a versioned
  bucket is restored by copying its newest data version back. The test
  storage (`InMemory`) keeps versions like S3 does.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Engram.RlsCase, only: [as_prod_role: 1]

  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Verify
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Storage.InMemory
  alias Engram.Vaults.Vault
  alias Engram.Workers.ReconcileAttachmentBlobs
  alias Engram.Workers.VerifyAttachment

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp put_att(user, vault, path, bytes) do
    {:ok, _} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64(bytes)
      })

    {:ok, att} = Engram.Fixtures.get_attachment(user, vault, path)
    Repo.get!(Attachment, att.id, skip_tenant_check: true)
  end

  defp reload(att), do: Repo.get!(Attachment, att.id, skip_tenant_check: true)

  defp set!(att, set) do
    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: set],
        skip_tenant_check: true
      )

    reload(att)
  end

  defp args(user, vault), do: %{"user_id" => user.id, "vault_id" => vault.id}

  test "restores a blob behind one delete marker and bumps the row's seq", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "original bytes")
    :ok = Storage.adapter().delete(att.storage_key)

    assert {:error, {:storage, :blob_missing}} =
             Engram.Fixtures.get_attachment(user, vault, "a.png")

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

    assert {:ok, %{content: "original bytes"}} =
             Engram.Fixtures.get_attachment(user, vault, "a.png")

    assert reload(att).seq > att.seq
  end

  # The old version expires after the bucket's noncurrent window. A row still
  # pinned to it would then refuse every direct download of a healthy object.
  test "the row is pinned to the restored version, not the old one", %{user: user, vault: vault} do
    att = put_att(user, vault, "a.png", "original bytes")
    key = att.storage_key
    {:ok, [%{version_id: old}], nil} = Storage.adapter().list_versions(key, [])

    set!(att, storage_version_id: old, storage_key_fp: Attachments.key_fp(key))
    :ok = Storage.adapter().delete(key)
    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

    {:ok, versions, nil} = Storage.adapter().list_versions(key, [])
    current = Enum.find(versions, & &1.latest?).version_id
    assert current != old
    assert Attachments.pinned_version(reload(att)) == current
  end

  test "the pinned version comes back, not a later overwrite", %{user: user, vault: vault} do
    att = put_att(user, vault, "a.png", "good bytes")
    key = att.storage_key
    {:ok, good} = Storage.adapter().get(key)
    assert is_binary(Attachments.pinned_version(att))
    {:ok, _} = Storage.adapter().put(key, "overwritten", [])
    :ok = Storage.adapter().delete(key)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

    assert {:ok, ^good} = Storage.adapter().get(key)
    pin = Attachments.pinned_version(reload(att))
    assert pin != att.storage_version_id
    assert {:ok, ^good} = Storage.adapter().get_range_version(key, pin, 0, byte_size(good))
  end

  test "the newest data version comes back when the pinned one has expired", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "good bytes")
    {:ok, good} = Storage.adapter().get(att.storage_key)
    set!(att, storage_version_id: "1")
    :ok = Storage.adapter().delete(att.storage_key)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
    assert {:ok, ^good} = Storage.adapter().get(att.storage_key)
  end

  test "a restore does not revive the verdict an older release's rewrite outdated", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "old")
    {:ok, sealed} = Storage.adapter().get(put_att(user, vault, "b.png", "new").storage_key)
    key = Storage.object_key(user.id, vault.id, Ecto.UUID.generate())
    {:ok, _} = Storage.adapter().put(key, sealed, [])
    att = set!(att, verified: false, verify_failure: :hash_mismatch, storage_key: key)
    assert Attachments.servable(att) == :ok
    :ok = Storage.adapter().delete(key)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

    assert {:ok, ^sealed} = Storage.adapter().get(key)
    assert Attachments.servable(reload(att)) == :ok
  end

  # The old job is still queued, so the new one must not count as its duplicate.
  test "a pending row's read-back is queued again for the restored version", %{
    user: user,
    vault: vault
  } do
    att =
      user
      |> put_att(vault, "a.png", "bytes")
      |> set!(verified: nil, verify_requested_at: DateTime.utc_now())

    {:ok, _} = Oban.insert(Verify.job(att))
    :ok = Storage.adapter().delete(att.storage_key)
    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

    jobs = all_enqueued(worker: VerifyAttachment)
    versions = Enum.map(jobs, & &1.args["storage_version_id"])
    pin = Attachments.pinned_version(reload(att))
    assert Enum.sort(versions) == Enum.sort([att.storage_version_id, pin])

    for job <- jobs, do: assert(:ok = perform_job(VerifyAttachment, job.args))
    assert reload(att).verified == true
  end

  # A restore copies, then pins (#3453). `att` as it is left when the node
  # stops in between, or by a release from before the pin (#3450).
  defp unpinned_copy!(att) do
    :ok = Storage.adapter().delete(att.storage_key)
    {:ok, copy} = Storage.adapter().restore_version(att.storage_key, att.storage_version_id)
    copy
  end

  defp reconcile!(user, vault),
    do: assert(:ok = perform_job(ReconcileAttachmentBlobs, args(user, vault)))

  defp page_size!(entries) do
    prev = Application.get_env(:engram, :reconcile_versions_page)
    Application.put_env(:engram, :reconcile_versions_page, entries)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:engram, :reconcile_versions_page, prev),
        else: Application.delete_env(:engram, :reconcile_versions_page)
    end)
  end

  # Runs the queued checks, as Oban would, and returns how many there were.
  defp run_checks! do
    jobs = all_enqueued(worker: VerifyAttachment)
    for job <- jobs, do: assert(:ok = perform_job(VerifyAttachment, job.args))
    Repo.delete_all(from(j in Oban.Job, where: j.id in ^Enum.map(jobs, & &1.id)))
    length(jobs)
  end

  describe "a row pinned to a version that is not the current one" do
    test "is pinned to the current one once its bytes are read back", ctx do
      att = put_att(ctx.user, ctx.vault, "a.png", "original bytes")
      copy = unpinned_copy!(att)

      reconcile!(ctx.user, ctx.vault)
      reconcile!(ctx.user, ctx.vault)

      # Served all along, and not pinned before the bytes are checked.
      assert Attachments.servable(reload(att)) == :ok
      assert Attachments.pinned_version(reload(att)) == att.storage_version_id

      assert run_checks!() == 1
      row = reload(att)
      assert Attachments.pinned_version(row) == copy
      assert row.verified == true
      # The run that copied it may have died before the seq too.
      assert row.seq > att.seq

      reconcile!(ctx.user, ctx.vault)
      assert run_checks!() == 0
    end

    test "is left alone, and reported, when the current bytes are not its own", ctx do
      att = put_att(ctx.user, ctx.vault, "a.png", "original bytes")
      other = put_att(ctx.user, ctx.vault, "b.png", "other bytes")
      {:ok, foreign} = Storage.adapter().get(other.storage_key)
      {:ok, _} = Storage.adapter().put(att.storage_key, foreign, [])

      reconcile!(ctx.user, ctx.vault)
      log = capture_log(fn -> assert run_checks!() == 1 end)

      assert log =~ "current attachment version does not hold its row's bytes"
      assert reload(att) == att
    end

    # Neither hash can be recomputed: the key it was made under is gone, or it
    # is over the plain bytes. The segments still open under the row's own key.
    for {name, set} <- [
          {"an older key version", [content_hash_key_version: 0]},
          {"the v1 hash", [content_hash_version: 1]}
        ] do
      test "is pinned when its hash is of #{name}", ctx do
        att =
          ctx.user
          |> put_att(ctx.vault, "a.png", "original bytes")
          |> set!([content_hash: "not comparable"] ++ unquote(set))

        copy = unpinned_copy!(att)
        reconcile!(ctx.user, ctx.vault)
        assert run_checks!() == 1
        assert Attachments.pinned_version(reload(att)) == copy
        assert reload(att).content_hash == "not comparable"
      end
    end

    test "is found when its versions are split across two pages", ctx do
      # Three entries each, so the second file's go on on the second page.
      page_size!(4)

      for p <- ["a.png", "b.png"],
          do: ctx.user |> put_att(ctx.vault, p, "bytes of " <> p) |> unpinned_copy!()

      reconcile!(ctx.user, ctx.vault)
      assert run_checks!() == 2
    end

    test "is left alone when its bytes open but do not match its hash", ctx do
      att =
        ctx.user
        |> put_att(ctx.vault, "a.png", "original bytes")
        |> set!(content_hash: "another hash")

      unpinned_copy!(att)
      reconcile!(ctx.user, ctx.vault)
      log = capture_log(fn -> assert run_checks!() == 1 end)

      assert log =~ "current attachment version does not hold its row's bytes"
      assert reload(att) == att
    end

    for {name, set} <- [
          {"went pending", [verified: nil]},
          {"was refused", [verified: false, verify_failure: :hash_mismatch]},
          {"was deleted", [deleted_at: ~U[2026-12-01 00:00:00.000000Z]]}
        ] do
      test "is not decided when it #{name} while its bytes were read", ctx do
        att = put_att(ctx.user, ctx.vault, "a.png", "original bytes")
        unpinned_copy!(att)
        reconcile!(ctx.user, ctx.vault)
        use_mock_storage()
        test_pid = self()

        Mox.stub(Engram.MockStorage, :get_range_version, fn key, version, first, last ->
          send(test_pid, {:meanwhile, set!(att, unquote(Macro.escape(set)))})
          InMemory.get_range_version(key, version, first, last)
        end)

        capture_log(fn -> assert run_checks!() == 1 end)
        assert_received {:meanwhile, changed}
        assert reload(att) == changed
      end
    end

    test "is not touched by a check queued for a key it has left", ctx do
      att = put_att(ctx.user, ctx.vault, "a.png", "original bytes")
      unpinned_copy!(att)
      reconcile!(ctx.user, ctx.vault)

      moved =
        set!(att,
          storage_key: Storage.object_key(ctx.user.id, ctx.vault.id, Ecto.UUID.generate())
        )

      assert run_checks!() == 1
      assert reload(att) == moved
    end

    test "a run queues at most its limit, the next run the rest", ctx do
      Application.put_env(:engram, :reconcile_checks_per_run, 2)
      on_exit(fn -> Application.delete_env(:engram, :reconcile_checks_per_run) end)

      for i <- 1..3, do: ctx.user |> put_att(ctx.vault, "#{i}.png", "b#{i}") |> unpinned_copy!()

      for expected <- [2, 1, 0] do
        reconcile!(ctx.user, ctx.vault)
        assert run_checks!() == expected
      end
    end
  end

  test "healthy rows cost the listing request and nothing else", %{user: user, vault: vault} do
    for i <- 1..3, do: put_att(user, vault, "#{i}.png", "bytes #{i}")
    use_mock_storage()
    test_pid = self()

    Mox.stub(Engram.MockStorage, :list_versions, fn prefix, opts ->
      send(test_pid, :listed)
      InMemory.list_versions(prefix, opts)
    end)

    for {fun, arity} <- [get: 1, get_range: 3, get_range: 4, head: 1] do
      Mox.stub(
        Engram.MockStorage,
        fun,
        case arity do
          1 -> fn _ -> flunk("#{fun} on a healthy row") end
          3 -> fn _, _, _ -> flunk("#{fun} on a healthy row") end
          4 -> fn _, _, _, _ -> flunk("#{fun} on a healthy row") end
        end
      )
    end

    reconcile!(user, vault)
    assert_received :listed
    refute_received :listed
    assert all_enqueued(worker: VerifyAttachment) == []
  end

  describe "a restored version that is a guess (the pinned one is not listed)" do
    test "is pinned only after its bytes are read back", %{user: user, vault: vault} do
      att = user |> put_att(vault, "a.png", "good bytes") |> set!(storage_version_id: "1")
      :ok = Storage.adapter().delete(att.storage_key)

      reconcile!(user, vault)
      assert Attachments.pinned_version(reload(att)) == "1"
      assert reload(att).seq > att.seq

      assert run_checks!() == 1
      {:ok, %{version_id: current}} = Storage.adapter().head(att.storage_key)
      assert Attachments.pinned_version(reload(att)) == current
    end

    test "is never pinned when it is something else", %{user: user, vault: vault} do
      att = user |> put_att(vault, "a.png", "good bytes") |> set!(storage_version_id: "1")
      {:ok, _} = Storage.adapter().put(att.storage_key, "something else", [])
      :ok = Storage.adapter().delete(att.storage_key)

      reconcile!(user, vault)
      capture_log(fn -> assert run_checks!() == 1 end)
      assert Attachments.pinned_version(reload(att)) == "1"
    end
  end

  describe "a row whose check gave up because its object was missing" do
    setup %{user: user, vault: vault} do
      att =
        user
        |> put_att(vault, "a.png", "original bytes")
        |> set!(verified: false, verify_failure: :s3_missing)

      assert Attachments.servable(att) == {:error, :unverified}
      %{att: att}
    end

    test "is checked again in the run that restores the object", %{att: att} = ctx do
      :ok = Storage.adapter().delete(att.storage_key)
      reconcile!(ctx.user, ctx.vault)
      assert Attachments.servable(reload(att)) == {:error, :unverified}

      EngramWeb.Endpoint.subscribe("sync:#{ctx.user.id}:#{ctx.vault.id}")
      assert run_checks!() == 1

      row = reload(att)
      assert Attachments.servable(row) == :ok
      assert row.verify_failure == nil
      {:ok, %{version_id: current}} = Storage.adapter().head(att.storage_key)
      assert Attachments.pinned_version(row) == current

      seq = row.seq

      assert_receive %Phoenix.Socket.Broadcast{
        payload: %{"event_type" => "upsert", "path" => "a.png", "seq" => ^seq}
      }
    end

    test "is checked again when an earlier run restored the object", %{att: att} = ctx do
      copy = unpinned_copy!(att)
      reconcile!(ctx.user, ctx.vault)
      assert run_checks!() == 1
      assert Attachments.servable(reload(att)) == :ok
      assert Attachments.pinned_version(reload(att)) == copy
    end

    test "takes the real reason when the bytes are wrong, and is not read again", ctx do
      {:ok, _} = Storage.adapter().put(ctx.att.storage_key, "something else, long enough", [])
      reconcile!(ctx.user, ctx.vault)
      capture_log(fn -> assert run_checks!() == 1 end)

      row = reload(ctx.att)
      assert {row.verified, row.verify_failure} == {false, :open_failed}
      assert row.storage_version_id == ctx.att.storage_version_id

      reconcile!(ctx.user, ctx.vault)
      assert run_checks!() == 0
    end

    test "asks for a new upload when its hash is of an older key version", %{att: att} = ctx do
      set!(att, content_hash_key_version: 0)
      reconcile!(ctx.user, ctx.vault)
      capture_log(fn -> assert run_checks!() == 1 end)
      assert reload(att).verify_failure == :needs_reupload
    end

    test "waits while its object is still missing", %{att: att} = ctx do
      set!(att, storage_key: Storage.object_key(ctx.user.id, ctx.vault.id, Ecto.UUID.generate()))
      capture_log(fn -> reconcile!(ctx.user, ctx.vault) end)
      assert run_checks!() == 0
    end
  end

  test "a run that dies mid-page keeps the pin and seq of the files it restored", %{
    user: user,
    vault: vault
  } do
    atts = for p <- ["a.png", "b.png"], do: put_att(user, vault, p, "bytes of " <> p)
    for att <- atts, do: :ok = Storage.adapter().delete(att.storage_key)
    use_mock_storage()
    test_pid = self()

    Mox.stub(Engram.MockStorage, :restore_version, fn key, version ->
      if Process.put(:restored_one, key), do: raise("the node stops here")
      send(test_pid, {:restored, key})
      InMemory.restore_version(key, version)
    end)

    assert_raise RuntimeError, fn ->
      perform_job(ReconcileAttachmentBlobs, args(user, vault))
    end

    assert_received {:restored, key}
    att = Enum.find(atts, &(&1.storage_key == key))
    assert reload(att).seq > att.seq
    {:ok, %{version_id: current}} = InMemory.head(key)
    assert Attachments.pinned_version(reload(att)) == current
  end

  test "restores the newest DATA version from under two stacked markers", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "original bytes")
    :ok = Storage.adapter().delete(att.storage_key)
    :ok = Storage.adapter().delete(att.storage_key)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

    assert {:ok, %{content: "original bytes"}} =
             Engram.Fixtures.get_attachment(user, vault, "a.png")
  end

  test "a tombstoned row with a markered key stays deleted, its blob stays gone", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "gone.png", "deleted bytes")
    :ok = Attachments.delete_attachment(user, vault, "gone.png")
    :ok = Storage.adapter().delete(att.storage_key)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

    assert reload(att).deleted_at
    assert Storage.presence(att.storage_key) == :missing
  end

  test "a healthy row is left alone", %{user: user, vault: vault} do
    att = put_att(user, vault, "a.png", "bytes")
    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
    assert reload(att).seq == att.seq
  end

  # engram-infra alert rules match this literal line; renaming it silences them.
  test "logs `attachment blob unrecoverable` when no data version is left", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "bytes")
    lost = "#{user.id}/#{vault.id}/objects/#{Ecto.UUID.generate()}"

    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: [storage_key: lost]],
        skip_tenant_check: true
      )

    log =
      capture_log(fn -> assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault)) end)

    assert log =~ "attachment blob unrecoverable"
    assert reload(att).seq == att.seq
  end

  test "an unversioned backend makes it a no-op", %{user: user, vault: vault} do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
    Mox.stub(Engram.MockStorage, :list_versions, fn _, _ -> {:error, :unsupported} end)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
  end

  test "pages the listing; a key split across pages is still restored", %{
    user: user,
    vault: vault
  } do
    page_size!(1)

    atts = for p <- ["a.png", "b.png"], do: put_att(user, vault, p, "bytes of " <> p)
    # Each key: data version + two markers, so every key spans three pages.
    for att <- atts, _ <- 1..2, do: :ok = Storage.adapter().delete(att.storage_key)

    log =
      capture_log(fn -> assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault)) end)

    refute log =~ "attachment blob unrecoverable"

    for p <- ["a.png", "b.png"] do
      assert {:ok, %{content: content}} = Engram.Fixtures.get_attachment(user, vault, p)
      assert content == "bytes of " <> p
    end
  end

  test "makes no copy while the account is being deleted", %{user: user, vault: vault} do
    att = put_att(user, vault, "a.png", "bytes")

    # hard_delete's window: soft-deleted, prefix wiped, rows not yet gone.
    {1, _} =
      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [deleted_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

    {:ok, _} = Storage.adapter().delete_prefix("#{user.id}/")

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
    assert Storage.presence(att.storage_key) == :missing
  end

  test "makes no copy for a vault being purged", %{user: user, vault: vault} do
    att = put_att(user, vault, "a.png", "bytes")
    :ok = Storage.adapter().delete(att.storage_key)

    {1, _} =
      Repo.update_all(
        from(v in Vault, where: v.id == ^vault.id),
        [set: [purge_started_at: DateTime.utc_now(:second)]],
        skip_tenant_check: true
      )

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
    assert Storage.presence(att.storage_key) == :missing
  end

  test "an upload landing after the listing is not called unrecoverable", %{
    user: user,
    vault: vault
  } do
    put_att(user, vault, "a.png", "bytes")

    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
    Mox.stub_with(Engram.MockStorage, InMemory)

    Mox.stub(Engram.MockStorage, :list_versions, fn prefix, opts ->
      listed = InMemory.list_versions(prefix, opts)
      # Commits between the listing and the decision.
      put_att(user, vault, "late.png", "late bytes")
      listed
    end)

    log =
      capture_log(fn -> assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault)) end)

    refute log =~ "attachment blob unrecoverable"
  end

  defp use_mock_storage do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
    Mox.stub_with(Engram.MockStorage, InMemory)
  end

  test "a key change (client heal) between listing and copy makes no copy", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "bytes")
    :ok = Storage.adapter().delete(att.storage_key)
    use_mock_storage()

    old_key = att.storage_key

    # The client re-pushes its copy AFTER the reconciler read the row and
    # right before its copy: the row moves to a fresh key, the old one stays
    # gone.
    Mox.stub(Engram.MockStorage, :get_range, fn
      ^old_key, _, _ ->
        healed = "#{user.id}/#{vault.id}/objects/#{Ecto.UUID.generate()}"
        {:ok, _} = InMemory.put(healed, "sealed")

        {1, _} =
          Repo.update_all(
            from(a in Attachment, where: a.id == ^att.id),
            [set: [storage_key: healed]],
            skip_tenant_check: true
          )

        {:error, :not_found}

      key, offset, len ->
        InMemory.get_range(key, offset, len)
    end)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
    refute InMemory.exists?(old_key)
  end

  test "an account deletion that starts mid-page stops the remaining copies", %{
    user: user,
    vault: vault
  } do
    atts = for p <- ["a.png", "b.png"], do: put_att(user, vault, p, "bytes of " <> p)
    for att <- atts, do: :ok = Storage.adapter().delete(att.storage_key)
    use_mock_storage()
    test_pid = self()

    Mox.stub(Engram.MockStorage, :restore_version, fn key, vid ->
      send(test_pid, {:restored, key})
      {:ok, _} = InMemory.restore_version(key, vid)

      # Account deletion begins after the first copy.
      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [deleted_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

      :ok
    end)

    assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
    assert_received {:restored, _}
    refute_received {:restored, _}
  end

  test "a transient storage error is not reported as unrecoverable", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "bytes")
    lost = "#{user.id}/#{vault.id}/objects/#{Ecto.UUID.generate()}"

    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: [storage_key: lost]],
        skip_tenant_check: true
      )

    use_mock_storage()
    Mox.stub(Engram.MockStorage, :get_range, fn _, _, _ -> {:error, :timeout} end)

    log =
      capture_log(fn -> assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault)) end)

    refute log =~ "attachment blob unrecoverable"
    # Not silent: a persistent error (an IAM change) must be visible.
    assert log =~ "attachment blob probe failed, retrying on the next run"
    assert log =~ "vault_id=#{vault.id}"
    refute log =~ lost
  end

  # A 0-byte object answers a ranged GET with 416 InvalidRange: it exists.
  test "a 416 on the probe counts as present: no copy, no warning", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "bytes")
    :ok = Storage.adapter().delete(att.storage_key)
    use_mock_storage()
    test_pid = self()

    Mox.stub(Engram.MockStorage, :get_range, fn _, _, _ ->
      {:error, {:http_error, 416, %{body: "InvalidRange"}}}
    end)

    Mox.stub(Engram.MockStorage, :restore_version, fn key, _ ->
      send(test_pid, {:restored, key})
      :ok
    end)

    log =
      capture_log(fn -> assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault)) end)

    refute_received {:restored, _}
    refute log =~ "probe failed"
  end

  describe "bucket versions unavailable (no grant, no versioning)" do
    # Self-host and staging may lack ListBucketVersions, or run MinIO/S3 with
    # versioning off. That is a configuration, not a failure: the job must not
    # fail and retry forever, and the daily cron must not storm alerts.
    setup do
      :ok = ReconcileAttachmentBlobs.reset_unavailable()
      on_exit(&ReconcileAttachmentBlobs.reset_unavailable/0)

      handler = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler,
        [:engram, :attachments, :reconcile_unavailable],
        fn _, m, meta, _ -> send(test_pid, {:unavailable, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      previous_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_level) end)
      :ok
    end

    test "AccessDenied on the listing is a no-op, logged once, counted per job", %{
      user: user,
      vault: vault
    } do
      att = put_att(user, vault, "a.png", "bytes")
      :ok = Storage.adapter().delete(att.storage_key)
      use_mock_storage()
      test_pid = self()

      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ ->
        {:error, {:unsupported, :access_denied}}
      end)

      Mox.stub(Engram.MockStorage, :restore_version, fn key, _ ->
        send(test_pid, {:restored, key})
        :ok
      end)

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
          assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
        end)

      refute_received {:restored, _}
      assert length(String.split(log, "bucket versions unavailable")) == 2
      assert_received {:unavailable, %{count: 1}, %{reason: :access_denied}}
      assert_received {:unavailable, %{count: 1}, %{reason: :access_denied}}
    end

    test "a latched node's daily cron enqueues exactly one probe, not the fan-out", %{
      user: user,
      vault: vault
    } do
      put_att(user, vault, "a.png", "bytes")
      other = insert(:vault, user: user)
      put_att(user, other, "b.png", "bytes")
      use_mock_storage()
      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ -> {:error, :unsupported} end)

      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
      assert :ok = perform_job(ReconcileAttachmentBlobs, %{})

      assert [%{args: %{"probe" => true}}] = all_enqueued(worker: ReconcileAttachmentBlobs)
    end

    test "a successful probe clears the latch: the next cron fans out", %{
      user: user,
      vault: vault
    } do
      put_att(user, vault, "a.png", "bytes")
      use_mock_storage()
      test_pid = self()
      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ -> {:error, :unsupported} end)
      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

      # The grant lands. The probe lists ONE page.
      Mox.stub(Engram.MockStorage, :list_versions, fn prefix, opts ->
        send(test_pid, {:listed, opts[:max_keys]})
        InMemory.list_versions(prefix, opts)
      end)

      assert :ok =
               perform_job(ReconcileAttachmentBlobs, Map.put(args(user, vault), "probe", true))

      assert_received {:listed, 1}
      refute_received {:listed, _}

      assert :ok = perform_job(ReconcileAttachmentBlobs, %{})
      assert_enqueued(worker: ReconcileAttachmentBlobs, args: args(user, vault))
    end

    test "a failed probe keeps the latch", %{user: user, vault: vault} do
      put_att(user, vault, "a.png", "bytes")
      use_mock_storage()

      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ ->
        {:error, {:unsupported, :access_denied}}
      end)

      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

      assert :ok =
               perform_job(ReconcileAttachmentBlobs, Map.put(args(user, vault), "probe", true))

      assert :ok = perform_job(ReconcileAttachmentBlobs, %{})
      # Still latched: the cron queued a probe again, not the fan-out.
      assert [%{args: %{"probe" => true}}] = all_enqueued(worker: ReconcileAttachmentBlobs)
    end

    # Versioning off is read from ONE vault's listing, so it says nothing
    # about the bucket: counted for that vault, never latched node-wide.
    test "an all-null vault does not stop other vaults from being reconciled", %{
      user: user,
      vault: vault
    } do
      put_att(user, vault, "a.png", "bytes")
      other = insert(:vault, user: user)
      broken = put_att(user, other, "b.png", "original bytes")
      :ok = Storage.adapter().delete(broken.storage_key)
      use_mock_storage()

      Mox.stub(Engram.MockStorage, :list_versions, fn prefix, opts ->
        if String.contains?(prefix, vault.id) do
          {:ok,
           [
             %{
               key: "#{prefix}x",
               version_id: "null",
               last_modified: "2026-10-23T00:00:00.000Z",
               latest?: true,
               delete_marker?: false
             }
           ], nil}
        else
          InMemory.list_versions(prefix, opts)
        end
      end)

      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
      assert_received {:unavailable, _, %{reason: :versioning_off}}

      assert :ok = perform_job(ReconcileAttachmentBlobs, %{})
      assert_enqueued(worker: ReconcileAttachmentBlobs, args: args(user, other))

      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, other))

      assert {:ok, %{content: "original bytes"}} =
               Engram.Fixtures.get_attachment(user, other, "b.png")
    end

    test "a bucket with versioning off (only null version ids) is a no-op, not unrecoverable",
         %{user: user, vault: vault} do
      att = put_att(user, vault, "a.png", "bytes")
      lost = "#{user.id}/#{vault.id}/objects/#{Ecto.UUID.generate()}"
      use_mock_storage()

      {1, _} =
        Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: [storage_key: lost]],
          skip_tenant_check: true
        )

      other = put_att(user, vault, "b.png", "bytes")

      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ ->
        {:ok,
         [
           %{
             key: other.storage_key,
             version_id: "null",
             last_modified: "2026-10-23T00:00:00.000Z",
             latest?: true,
             delete_marker?: false
           }
         ], nil}
      end)

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
        end)

      refute log =~ "attachment blob unrecoverable"
      assert_received {:unavailable, _, %{reason: :versioning_off}}
    end

    test "an empty listing does not latch versions off", %{user: user, vault: vault} do
      put_att(user, vault, "a.png", "bytes")
      use_mock_storage()
      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ -> {:ok, [], nil} end)

      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))
      refute_received {:unavailable, _, _}
      assert :ok = perform_job(ReconcileAttachmentBlobs, %{})
      assert_enqueued(worker: ReconcileAttachmentBlobs, args: args(user, vault))
    end

    test "a 5xx on the listing still fails the job so Oban retries", %{user: user, vault: vault} do
      put_att(user, vault, "a.png", "bytes")
      use_mock_storage()

      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ ->
        {:error, {:http_error, 503, %{body: "SlowDown"}}}
      end)

      assert {:error, {:http_error, 503, _}} =
               perform_job(ReconcileAttachmentBlobs, args(user, vault))

      refute_received {:unavailable, _, _}
    end

    test "a later successful listing clears the latch and restores", %{user: user, vault: vault} do
      att = put_att(user, vault, "a.png", "original bytes")
      :ok = Storage.adapter().delete(att.storage_key)
      use_mock_storage()
      Mox.stub(Engram.MockStorage, :list_versions, fn _, _ -> {:error, :unsupported} end)
      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

      # The grant lands: back to the real (versioned) listing.
      Mox.stub(Engram.MockStorage, :list_versions, &InMemory.list_versions/2)
      assert :ok = perform_job(ReconcileAttachmentBlobs, args(user, vault))

      assert {:ok, %{content: "original bytes"}} =
               Engram.Fixtures.get_attachment(user, vault, "a.png")

      assert :ok = perform_job(ReconcileAttachmentBlobs, %{})
      assert_enqueued(worker: ReconcileAttachmentBlobs, args: args(user, vault))
    end
  end

  test "a read of a missing blob enqueues a reconcile for the vault", %{
    user: user,
    vault: vault
  } do
    att = put_att(user, vault, "a.png", "bytes")
    :ok = Storage.adapter().delete(att.storage_key)

    {:error, {:storage, :blob_missing}} = Engram.Fixtures.get_attachment(user, vault, "a.png")

    assert_enqueued(worker: ReconcileAttachmentBlobs, args: args(user, vault))
  end

  describe "the daily fan-out" do
    test "enqueues one job per vault holding live attachments", %{user: user, vault: vault} do
      put_att(user, vault, "a.png", "bytes")
      empty = insert(:vault, user: user)

      assert :ok = perform_job(ReconcileAttachmentBlobs, %{})

      assert_enqueued(worker: ReconcileAttachmentBlobs, args: args(user, vault))
      refute_enqueued(worker: ReconcileAttachmentBlobs, args: args(user, empty))
    end

    test "control: the dropped role sees zero attachment rows", %{user: user, vault: vault} do
      put_att(user, vault, "a.png", "bytes")

      assert {:returned, []} =
               as_prod_role(fn -> Repo.all(Attachment, skip_tenant_check: true) end)
    end

    test "refuses under enforced RLS with no maintenance pool", %{user: user, vault: vault} do
      put_att(user, vault, "a.png", "bytes")

      assert {:returned, {:error, :tenancy_unsafe}} =
               as_prod_role(fn -> perform_job(ReconcileAttachmentBlobs, %{}) end)
    end
  end
end
