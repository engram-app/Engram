defmodule Engram.Attachments.ResealTest do
  # Format 1 attachments re-sealed as format 2: `Engram.Attachments.Reseal`,
  # its chain (`Engram.Workers.ResealAttachments`) and its ledger. The fleet
  # maintenance-pool read of the same pass runs in `MaintenancePoolRegistryTest`.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.Fixtures, only: [v1_attachment!: 4]

  alias Engram.{Attachments, Repo, ServiceConfig, Storage}
  alias Engram.Attachments.{Attachment, Direct, Reseal, ResealRecord}
  alias Engram.DataMigrations.AttachmentReseal
  alias Engram.Storage.InMemory
  alias Engram.Test.HookedStorage
  alias Engram.Workers.{DataMigrationsRunner, ResealAttachments}

  setup do
    HookedStorage.install()
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault, att: v1_attachment!(user, vault, "a/pic.png", "the bytes")}
  end

  defp row(id), do: Repo.get!(Attachment, id, skip_tenant_check: true)

  defp record(att_id),
    do: Repo.get_by(ResealRecord, [attachment_id: att_id], skip_tenant_check: true)

  defp format(id), do: row(id).encryption_version
  defp stored?(key), do: match?({:ok, _}, InMemory.get(key))

  defp read(user, vault, path) do
    {:ok, att} = Attachments.get_attachment(user, vault, path)

    case att.content do
      {:segments, stream} -> Enum.map_join(stream, fn {:ok, bytes} -> bytes end)
      bytes -> bytes
    end
  end

  # Runs `fun` once, right after the new object was stored: between the read
  # of the row and the swap.
  defp during(fun) do
    HookedStorage.hook({:put, 3}, fn [key, bytes, opts] ->
      HookedStorage.unhook({:put, 3})
      answer = InMemory.put(key, bytes, opts)
      fun.()
      answer
    end)
  end

  defp age(record, field, seconds) do
    at = DateTime.add(DateTime.utc_now(:second), -seconds)

    Repo.update_all(from(r in ResealRecord, where: r.id == ^record.id), [set: [{field, at}]],
      skip_tenant_check: true
    )
  end

  defp sweep, do: Reseal.sweep(DateTime.utc_now())

  describe "convert/2" do
    test "moves the content to format 2 and changes nothing a device sees", ctx do
      %{user: user, vault: vault, att: att} = ctx
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      assert format(att.id) == 1

      assert :ok = Reseal.convert(att.id, user.id)

      now = row(att.id)
      assert now.encryption_version == 2
      assert now.content_nonce == nil
      assert now.storage_key != att.storage_key

      same =
        [:content_hash, :content_hash_version, :content_hash_key_version, :version, :seq] ++
          [
            :updated_at,
            :size_bytes,
            :mime_type,
            :dek_version,
            :path_ciphertext,
            :path_nonce,
            :verified
          ]

      assert Map.take(now, same) == Map.take(att, same)
      assert read(user, vault, "a/pic.png") == "the bytes"
      refute_receive %Phoenix.Socket.Broadcast{}, 50

      # The old object stays for the undo.
      assert stored?(att.storage_key)
      assert %{swapped_at: %DateTime{}, old_key: old} = record(att.id)
      assert old == att.storage_key
    end

    test "every size keeps its bytes, the empty file and segment borders too", ctx do
      part = Engram.Attachments.SegmentedCipher.part_size()

      for {size, i} <- Enum.with_index([0, 1, part - 1, part, part + 1]) do
        bytes = :crypto.strong_rand_bytes(size)
        att = v1_attachment!(ctx.user, ctx.vault, "s#{i}.bin", bytes)
        assert :ok = Reseal.convert(att.id, ctx.user.id)
        assert format(att.id) == 2
        assert read(ctx.user, ctx.vault, "s#{i}.bin") == bytes
      end
    end

    test "a row from before key-bound paths still opens its path", ctx do
      %{user: user, vault: vault} = ctx
      att = v1_attachment!(user, vault, "old/legacy.png", "legacy")
      {:ok, dek} = Engram.Crypto.get_dek(user)
      {path_ct, path_n} = Engram.Crypto.Envelope.encrypt("old/legacy.png", dek, <<>>)
      {ct, nonce} = Engram.Crypto.Envelope.encrypt("legacy", dek, <<>>)
      {:ok, _} = Storage.written_version(InMemory.put(att.storage_key, ct, []))

      Repo.update_all(
        from(a in Attachment, where: a.id == ^att.id),
        [
          set: [
            dek_version: 1,
            path_ciphertext: path_ct,
            path_nonce: path_n,
            content_nonce: nonce
          ]
        ],
        skip_tenant_check: true
      )

      assert :ok = Reseal.convert(att.id, user.id)
      assert %{encryption_version: 2, dek_version: 1} = row(att.id)

      assert {:ok, %{path: "old/legacy.png"}} =
               Attachments.get_attachment_meta(user, vault, "old/legacy.png")

      assert read(user, vault, "old/legacy.png") == "legacy"
    end

    test "a client gets a direct link for it afterwards", ctx do
      ServiceConfig.put_override(:direct_attachments, true)
      ask = fn -> Direct.download_targets(ctx.user, ctx.vault, {:paths, ["a/pic.png"]}) end

      if Direct.enabled?() do
        assert {:ok, [:via_server]} = ask.()
        assert :ok = Reseal.convert(ctx.att.id, ctx.user.id)
        assert {:ok, [{:ok, %{file_key: <<_::256>>}}]} = ask.()
      else
        flunk("direct attachments are not available in this test environment")
      end
    end

    test "an edit in between wins, and no object is left over", ctx do
      %{user: user, vault: vault, att: att} = ctx
      test = self()

      during(fn ->
        send(test, {:new_key, record(att.id).new_key})

        {:ok, _} =
          Attachments.upsert_attachment(user, vault, %{path: "a/pic.png", content: "edited"})
      end)

      assert {:skip, :changed} = Reseal.convert(att.id, user.id)
      assert_received {:new_key, new_key}
      assert read(user, vault, "a/pic.png") == "edited"
      refute stored?(new_key)
      assert record(att.id) == nil
    end

    test "a delete in between wins", ctx do
      %{user: user, vault: vault, att: att} = ctx
      during(fn -> Attachments.delete_attachment(user, vault, "a/pic.png") end)

      assert {:skip, :changed} = Reseal.convert(att.id, user.id)
      assert %{encryption_version: 1, deleted_at: %DateTime{}} = row(att.id)
      assert record(att.id) == nil
    end

    test "a rename in between: skipped, and the next run takes it", ctx do
      %{user: user, vault: vault, att: att} = ctx

      during(fn ->
        {:ok, _} = Attachments.move_attachment(user, vault, "a/pic.png", "b/new.png")
      end)

      assert {:skip, :changed} = Reseal.convert(att.id, user.id)
      assert {format(att.id), record(att.id)} == {1, nil}
      assert read(user, vault, "b/new.png") == "the bytes"

      assert :ok = Reseal.convert(att.id, user.id)
      assert read(user, vault, "b/new.png") == "the bytes"
    end

    test "a key rotation holding the user leaves the file alone", ctx do
      %{user: user, att: att} = ctx

      during(fn ->
        Repo.update_all(from(u in Engram.Accounts.User, where: u.id == ^user.id),
          set: [dek_rotation_locked_at: DateTime.utc_now()]
        )
      end)

      assert {:skip, :rotation_in_progress} = Reseal.convert(att.id, user.id)
      assert format(att.id) == 1
      assert stored?(att.storage_key)
    end

    test "lost bytes, a wrong hash and a wrong size are skipped untouched", ctx do
      %{user: user, vault: vault} = ctx

      set = fn att, fields ->
        Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: fields],
          skip_tenant_check: true
        )
      end

      lost = v1_attachment!(user, vault, "lost.png", "x")
      :ok = InMemory.delete(lost.storage_key)
      hash = v1_attachment!(user, vault, "hash.png", "x")
      set.(hash, content_hash: String.duplicate("0", 64))
      size = v1_attachment!(user, vault, "size.png", "x")
      set.(size, size_bytes: 2)
      other = v1_attachment!(user, vault, "other.png", "x")
      {:ok, _} = Storage.written_version(InMemory.put(other.storage_key, "not sealed", []))

      for {att, reason} <- [
            {lost, :blob_missing},
            {hash, :hash_mismatch},
            {size, :size_mismatch},
            {other, :decrypt_failed}
          ] do
        assert {:skip, ^reason} = Reseal.convert(att.id, user.id)
        assert %{encryption_version: 1, storage_key: key} = row(att.id)
        assert key == att.storage_key
        assert record(att.id) == nil
      end
    end

    test "a new object that does not read back is deleted, not used", ctx do
      %{user: user, vault: vault, att: att} = ctx
      test = self()

      HookedStorage.hook({:put, 3}, fn [key, bytes, opts] ->
        send(test, {:key, key})
        <<first, rest::binary>> = bytes
        InMemory.put(key, <<Bitwise.bxor(first, 1), rest::binary>>, opts)
      end)

      assert {:skip, :read_back_failed} = Reseal.convert(att.id, user.id)
      assert_received {:key, key}
      refute stored?(key)
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "a run that died after the upload: the sweep cleans up, then it works", ctx do
      %{user: user, vault: vault, att: att} = ctx
      during(fn -> Process.exit(self(), :kill) end)
      {pid, ref} = spawn_monitor(fn -> Reseal.convert(att.id, user.id) end)
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), pid)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000

      left = record(att.id)
      assert %{swapped_at: nil} = left
      assert stored?(left.new_key)
      assert format(att.id) == 1

      # It may still be running: nothing touches it for an hour.
      sweep()
      assert {:skip, :in_progress} = Reseal.convert(att.id, user.id)
      assert stored?(left.new_key)

      age(left, :inserted_at, 7_200)
      sweep()
      refute stored?(left.new_key)
      assert :ok = Reseal.convert(att.id, user.id)
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "a second run on the same file leaves the first one's object alone", ctx do
      %{user: user, vault: vault, att: att} = ctx
      test = self()
      during(fn -> send(test, {:second, Reseal.convert(att.id, user.id)}) end)

      assert :ok = Reseal.convert(att.id, user.id)
      assert_received {:second, {:skip, :in_progress}}
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "a record the sweep claimed mid-run stops the swap", ctx do
      %{user: user, vault: vault, att: att} = ctx

      during(fn ->
        age(record(att.id), :inserted_at, 7_200)
        sweep()
      end)

      assert {:skip, :changed} = Reseal.convert(att.id, user.id)
      assert format(att.id) == 1
      assert read(user, vault, "a/pic.png") == "the bytes"
    end
  end

  describe "revert/2" do
    test "puts the file back on its old object", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      new_key = row(att.id).storage_key

      assert :ok = Reseal.revert(record(att.id).id, user.id)
      assert Map.drop(row(att.id), [:__meta__]) == Map.drop(%{att | path: nil}, [:__meta__])
      assert read(user, vault, "a/pic.png") == "the bytes"
      refute stored?(new_key)
      assert record(att.id) == nil
    end

    test "refuses when the old object no longer opens, or the file moved on", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      rec = record(att.id)
      :ok = InMemory.delete(att.storage_key)
      assert {:skip, :blob_missing} = Reseal.revert(rec.id, user.id)
      assert format(att.id) == 2

      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a/pic.png", content: "v2"})
      assert {:skip, :gone} = Reseal.revert(rec.id, user.id)
      assert read(user, vault, "a/pic.png") == "v2"
    end
  end

  describe "sweep/1" do
    test "keeps the old object 30 days, then deletes it", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)

      age(record(att.id), :swapped_at, 29 * 86_400)
      sweep()
      assert stored?(att.storage_key)

      age(record(att.id), :swapped_at, 31 * 86_400)
      sweep()
      refute stored?(att.storage_key)
      assert record(att.id) == nil
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "deletes it at once when the file moved on or the key was rotated", ctx do
      %{user: user, vault: vault, att: att} = ctx
      rotated = v1_attachment!(user, vault, "r.png", "r")
      assert :ok = Reseal.convert(att.id, user.id)
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a/pic.png", content: "v2"})
      sweep()
      refute stored?(att.storage_key)
      assert read(user, vault, "a/pic.png") == "v2"

      assert :ok = Reseal.convert(rotated.id, user.id)
      sweep()
      assert stored?(rotated.storage_key)

      Repo.update_all(from(u in Engram.Accounts.User, where: u.id == ^user.id),
        inc: [dek_version: 1]
      )

      sweep()
      refute stored?(rotated.storage_key)
    end

    test "never deletes an object a row still points at", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      rec = record(att.id)

      # A crash between the upload and the swap whose record is wrong: the
      # attachment does use the object.
      Repo.update_all(from(r in ResealRecord, where: r.id == ^rec.id), [set: [swapped_at: nil]],
        skip_tenant_check: true
      )

      age(rec, :inserted_at, 7_200)
      sweep()
      assert record(att.id) == nil
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "an undo that lands while the sweep deletes keeps the file", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      rec = record(att.id)
      age(rec, :swapped_at, 31 * 86_400)
      test = self()

      HookedStorage.hook({:delete_many, 1}, fn _ ->
        HookedStorage.unhook({:delete_many, 1})
        send(test, {:undo, Reseal.revert(rec.id, user.id)})
        :pass
      end)

      sweep()
      assert_received {:undo, {:skip, :gone}}
      assert format(att.id) == 2
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "a record claimed after the undo read it stops the undo", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      rec = record(att.id)
      age(rec, :swapped_at, 31 * 86_400)

      # The undo has read the record and now opens the old object.
      HookedStorage.hook({:get, 1}, fn [key] ->
        HookedStorage.unhook({:get, 1})
        answer = InMemory.get(key)
        sweep()
        answer
      end)

      assert {:skip, :changed} = Reseal.revert(rec.id, user.id)
      assert format(att.id) == 2
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    # Both sides past their reads: the sweep holds its claim and is about to
    # delete when the other one gets to its write.
    defp race_the_delete(name_arity, run) do
      test = self()

      HookedStorage.hook(name_arity, fn args ->
        HookedStorage.unhook(name_arity)
        answer = apply(InMemory, elem(name_arity, 0), args)
        send(test, :waiting)
        receive do: (:go -> answer)
      end)

      task = Task.async(run)
      assert_receive :waiting, 5_000

      fn ->
        HookedStorage.hook({:delete_many, 1}, fn _ ->
          HookedStorage.unhook({:delete_many, 1})
          send(task.pid, :go)
          send(test, {:lost, Task.await(task)})
          :pass
        end)

        sweep()
        assert_received {:lost, {:skip, :changed}}
      end
    end

    test "an undo that writes while the sweep deletes is refused", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      rec = record(att.id)
      finish = race_the_delete({:get, 1}, fn -> Reseal.revert(rec.id, user.id) end)
      age(rec, :swapped_at, 31 * 86_400)
      finish.()

      assert format(att.id) == 2
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "a swap that writes while the sweep deletes is refused", ctx do
      %{user: user, vault: vault, att: att} = ctx
      finish = race_the_delete({:put, 3}, fn -> Reseal.convert(att.id, user.id) end)
      age(record(att.id), :inserted_at, 7_200)
      finish.()

      assert format(att.id) == 1
      assert read(user, vault, "a/pic.png") == "the bytes"
    end

    test "while undoing, no old object expires by age", ctx do
      %{user: user, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      age(record(att.id), :swapped_at, 31 * 86_400)
      Reseal.sweep(DateTime.utc_now(), true)
      assert stored?(att.storage_key)
      assert :ok = Reseal.revert(record(att.id).id, user.id)
    end

    test "a file that moved on leaves neither object behind", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      new_key = row(att.id).storage_key
      # The edit's own delete of the object it replaced fails.
      HookedStorage.hook({:delete, 1}, fn _ -> {:error, :down} end)
      {:ok, _} = Attachments.upsert_attachment(user, vault, %{path: "a/pic.png", content: "v2"})
      HookedStorage.unhook({:delete, 1})
      assert stored?(new_key)

      sweep()
      refute stored?(new_key)
      refute stored?(att.storage_key)
      assert read(user, vault, "a/pic.png") == "v2"
    end

    test "a failed delete is tried again", ctx do
      %{user: user, att: att} = ctx
      assert :ok = Reseal.convert(att.id, user.id)
      age(record(att.id), :swapped_at, 31 * 86_400)

      HookedStorage.hook({:delete_many, 1}, fn _ -> {:error, :down} end)
      sweep()
      assert record(att.id)

      HookedStorage.unhook({:delete_many, 1})
      sweep()
      assert record(att.id) == nil
      refute stored?(att.storage_key)
    end
  end

  test "the walk for format 1 files reads the partial index, on a generic plan too", ctx do
    # One format 1 file among many others, as once the re-seal is nearly done:
    # with only format 1 files the primary key costs the same.
    for _ <- 1..1000,
        do: insert(:attachment, user: ctx.user, vault: ctx.vault, encryption_version: 2)

    Engram.QueryPlan.fresh!("attachments")

    query =
      from(a in Engram.Attachments.Format.live_whole_rows(),
        where: a.id > ^"00000000-0000-0000-0000-000000000000",
        order_by: a.id,
        limit: 20,
        select: a.id
      )

    {sql, params} = Repo.to_sql(:all, query)

    for role <- ["engram_app", "engram_maintenance"],
        {_kind, plan} <- Engram.QueryPlan.rls_plans(ctx.user.id, sql, params, role: role) do
      assert plan =~ "attachments_whole_live"
    end
  end

  describe "the chain" do
    setup ctx do
      ServiceConfig.put_override(:attachment_reseal, true)
      ServiceConfig.put_override(:attachment_reseal_scope, "all")
      ServiceConfig.put_override(:attachment_reseal_per_s, 20)
      more = for i <- 1..4, do: v1_attachment!(ctx.user, ctx.vault, "m#{i}.png", "m#{i}")
      %{ids: [ctx.att.id | Enum.map(more, & &1.id)]}
    end

    defp run(args \\ %{}) do
      args = Map.merge(%{"mode" => "convert", "pause_ms" => 0}, args)
      perform_job(ResealAttachments, args)
    end

    defp formats(ids), do: ids |> Enum.map(&format/1) |> Enum.uniq()

    test "converts every file and closes the ledger", %{ids: ids} do
      assert {:more, chain: 1} = AttachmentReseal.run_pass()
      assert_enqueued(worker: ResealAttachments, args: %{"mode" => "convert"})
      Repo.delete_all(Oban.Job)

      assert :ok = run()
      assert formats(ids) == [2]
      assert :done = AttachmentReseal.run_pass()
      refute_enqueued(worker: ResealAttachments)
    end

    test "a stopped hop resumes where it stopped", %{ids: ids} do
      assert :ok = run(%{"hop_ms" => -1, "batch_size" => 2})
      assert Enum.count(ids, &(format(&1) == 2)) == 2
      assert [%{args: next}] = all_enqueued(worker: ResealAttachments)
      assert is_binary(next["after"])

      assert :ok = perform_job(ResealAttachments, %{next | "hop_ms" => 60_000})
      assert formats(ids) == [2]
    end

    test "off it converts nothing, and runs no pass", %{ids: ids} do
      ServiceConfig.put_override(:attachment_reseal, false)
      refute AttachmentReseal.enabled?()
      assert :ok = run()
      assert formats(ids) == [1]
      assert :skipped = DataMigrationsRunner.run(AttachmentReseal)
    end

    test "by default it takes admin users' files only", %{ids: ids, user: user} do
      ServiceConfig.put_override(:attachment_reseal_scope, "admins")
      assert :done = AttachmentReseal.run_pass()
      assert :ok = run()
      assert formats(ids) == [1]

      Repo.update_all(from(u in Engram.Accounts.User, where: u.id == ^user.id),
        set: [role: "admin"]
      )

      ServiceConfig.put_override(:attachment_reseal_scope, "all")
      ServiceConfig.put_override(:attachment_reseal_scope, "admins")
      assert :ok = run()
      assert formats(ids) == [2]
    end

    test "files that cannot be converted do not keep it running", %{ids: ids} do
      for id <- ids, do: :ok = InMemory.delete(row(id).storage_key)
      assert {:more, chain: 1} = AttachmentReseal.run_pass()
      Repo.delete_all(Oban.Job)
      assert :ok = run()
      assert formats(ids) == [1]
      assert :done = AttachmentReseal.run_pass()
    end

    test "undo holds the re-seal and puts every file back", %{ids: ids, user: user, vault: vault} do
      assert :ok = run()
      assert formats(ids) == [2]
      ServiceConfig.put_override(:attachment_reseal_undo, true)
      assert :ok = ResealAttachments.start_undo()
      assert_enqueued(worker: ResealAttachments, args: %{"mode" => "undo"})

      assert :ok = run(%{"mode" => "undo"})
      assert formats(ids) == [1]
      assert read(user, vault, "a/pic.png") == "the bytes"

      assert :ok = run()
      assert formats(ids) == [1]
    end

    test "undo keeps the ledger quiet, and turned off the re-seal starts again", %{ids: ids} do
      assert :ok = run()
      # A second walk converts nothing, and the ledger closes on that.
      assert :ok = run()
      assert :done = DataMigrationsRunner.run(AttachmentReseal)

      ServiceConfig.put_override(:attachment_reseal_undo, true)
      assert :ok = run(%{"mode" => "undo"})
      assert formats(ids) == [1]
      assert :skipped = DataMigrationsRunner.run(AttachmentReseal)
      refute_enqueued(worker: ResealAttachments)

      ServiceConfig.put_override(:attachment_reseal_undo, false)
      assert :more = DataMigrationsRunner.run(AttachmentReseal)
      assert_enqueued(worker: ResealAttachments, args: %{"mode" => "convert"})
      assert :ok = run()
      assert formats(ids) == [2]
    end
  end
end
