defmodule Engram.Crypto.DekRotationResumeTest do
  @moduledoc """
  A rotation that stops can be run again (#3198): the new key is saved before
  the first row is converted, and the rerun uses it instead of making another.
  """
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Attachments.Uploads
  alias Engram.Crypto

  alias Engram.Crypto.{
    Envelope,
    RotationLock,
    RotationProgress,
    RotationTakenOverError,
    UserDekRotation
  }

  alias Engram.Indexing
  alias Engram.Indexing.VectorCache
  alias Engram.Links.NoteLink
  alias Engram.Notes

  alias Engram.Notes.{
    ChunkPoint,
    FlatFields,
    FrontmatterKeys,
    VaultIndexState,
    VaultIndexUpdateLog
  }

  alias Engram.Repo
  alias Engram.Workers.ExtractNoteLinks

  setup do
    Engram.ServiceConfig.put_override(:legacy_filter_fields, false)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture(dek_version: 1)
    vault = Engram.Fixtures.insert_vault!(user, "Resume")

    {:ok, _note} =
      Notes.upsert_note(
        user,
        vault,
        %{"path" => "Folder/Kept.md", "content" => "# Kept\n\nstill readable"},
        actor: "api"
      )

    {:ok, user: user, vault: vault}
  end

  defp row(user), do: Repo.get!(User, user.id, skip_tenant_check: true)

  defp progress(user) do
    Repo.with_tenant!(user.id, fn ->
      %{rows: rows} =
        Repo.query!(
          "SELECT slice, heartbeat_at FROM dek_rotation_progress WHERE user_id = $1",
          [Ecto.UUID.dump!(user.id)]
        )

      rows
    end)
  end

  defp set_heartbeat!(user, ago_seconds) do
    at = DateTime.add(DateTime.utc_now(), -ago_seconds, :second)

    Repo.with_tenant!(user.id, fn ->
      %{num_rows: 1} =
        Repo.query!(
          "UPDATE dek_rotation_progress SET heartbeat_at = $2 WHERE user_id = $1",
          [Ecto.UUID.dump!(user.id), at]
        )
    end)
  end

  defp start!(user) do
    {:ok, sealed, dek} =
      Crypto.KeyProvider.Local.rotate_dek(user.encrypted_dek, %{user_id: user.id})

    {:ok, run} = RotationLock.acquire(user.id, sealed)
    {run, sealed, dek}
  end

  defp assert_finished_and_readable(user, vault) do
    fresh = row(user)
    assert fresh.dek_rotation_locked_at == nil
    assert fresh.encrypted_dek_pending == nil
    assert fresh.dek_version == user.dek_version + 1
    assert fresh.encrypted_dek != user.encrypted_dek
    assert progress(user) == []

    assert {:ok, %{content: "# Kept\n\nstill readable"}} =
             Notes.get_note(fresh, vault, "Folder/Kept.md")
  end

  defp stale_heartbeat?(user) do
    [[_slice, at]] = progress(user)
    DateTime.diff(DateTime.utc_now(), at, :second) > 600
  end

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end

  # A row in every table the sweeps write, sealed or keyed under the old key.
  defp seed_every_table!(user, vault) do
    {:ok, dek} = Crypto.get_dek(user)
    {:ok, target} = Notes.get_note(user, vault, "Folder/Kept.md")

    {:ok, _} =
      Notes.upsert_note(
        user,
        vault,
        %{"path" => "Links.md", "content" => "---\nmood: calm\n---\n\nsee [[Kept]]"},
        actor: "api"
      )

    {:ok, source} = Notes.get_note(user, vault, "Links.md")
    :ok = Oban.Testing.perform_job(ExtractNoteLinks, %{"note_id" => source.id}, repo: Repo)
    _ = Engram.Fixtures.v1_attachment!(user, vault, "file.bin", "file bytes")
    {:ok, _} = Uploads.start(user, vault, %{path: "up.txt", size_bytes: 10, mtime: 1.0})

    digest = :crypto.strong_rand_bytes(32)
    key = VectorCache.key_for_digest(Crypto.dek_content_hash_key_from_bytes(dek), digest)
    vector = <<0.5::float-32-little, 0.25::float-32-little>>
    :ok = VectorCache.put_many(user.id, target.id, dek, [{key, digest, vector}])

    # What the indexing pass writes: the key dictionary, and one chunk row
    # whose checksum is that of an empty slice.
    {:ok, filter_key} = Crypto.dek_filter_key(user)
    flat = FlatFields.extract("---\nmood: calm\n---\n", filter_key)
    {_ids, 0} = FrontmatterKeys.resolve(user.id, dek, flat.names)

    _ = Engram.Fixtures.insert_chunk!(user, target, Ecto.UUID.generate())
    floor = Indexing.text_sum(Crypto.dek_content_hash_key_from_bytes(dek), "")

    {1, _} =
      Repo.update_all(
        from(c in ChunkPoint, where: c.note_id == ^target.id),
        [set: [slice_sum: floor]],
        skip_tenant_check: true
      )

    {state_ct, state_nonce} =
      Envelope.encrypt("state", dek, Crypto.aad_for_row(:vault_index_states, :state, vault.id))

    log_id = Ecto.UUID.generate()

    {log_ct, log_nonce} =
      Envelope.encrypt("tail", dek, Crypto.aad_for_row(:vault_index_update_log, :update, log_id))

    Repo.with_tenant!(user.id, fn ->
      Repo.insert!(
        %VaultIndexState{
          vault_id: vault.id,
          user_id: user.id,
          state_ciphertext: state_ct,
          state_nonce: state_nonce
        },
        on_conflict: :replace_all,
        conflict_target: :vault_id
      )

      Repo.insert!(%VaultIndexUpdateLog{
        id: log_id,
        vault_id: vault.id,
        user_id: user.id,
        update_ciphertext: log_ct,
        update_nonce: log_nonce,
        inserted_at: DateTime.utc_now()
      })
    end)
  end

  defp links(user) do
    Repo.with_tenant!(user.id, fn ->
      [_ | _] =
        Repo.all(
          from(l in NoteLink, order_by: l.id, select: {l.id, l.dek_version, l.target_text_nonce})
        )
    end)
  end

  defp assert_seeded_readable(user, vault) do
    {:ok, dek} = Crypto.get_dek(row(user))

    {state, logs} =
      Repo.with_tenant!(user.id, fn ->
        {Repo.get!(VaultIndexState, vault.id), Repo.all(VaultIndexUpdateLog)}
      end)

    aad = Crypto.aad_for_row(:vault_index_states, :state, vault.id)
    assert {:ok, "state"} = Envelope.decrypt(state.state_ciphertext, state.state_nonce, dek, aad)

    for log <- logs do
      aad = Crypto.aad_for_row(:vault_index_update_log, :update, log.id)
      assert {:ok, _} = Envelope.decrypt(log.update_ciphertext, log.update_nonce, dek, aad)
    end

    {sums, keys} =
      Repo.with_tenant!(user.id, fn ->
        {Repo.all(from(c in ChunkPoint, select: c.slice_sum)), FrontmatterKeys.all(user.id)}
      end)

    assert sums == [Indexing.text_sum(Crypto.dek_content_hash_key_from_bytes(dek), "")]
    assert {:ok, "mood"} in Enum.map(keys, &FrontmatterKeys.name(&1, dek))

    assert {:ok, %{content: content}} = Notes.get_note(row(user), vault, "Links.md")
    assert content =~ "see [[Kept]]"

    assert {:ok, %{content: "file bytes"}} =
             Engram.Fixtures.get_attachment(row(user), vault, "file.bin")
  end

  describe "stopped after the start" do
    test "the rerun finishes under the saved key", %{user: user, vault: vault} do
      {_run, sealed, dek} = start!(user)
      set_heartbeat!(user, 11 * 60)

      assert :ok = UserDekRotation.rotate_user(user.id)

      assert_finished_and_readable(user, vault)
      assert row(user).encrypted_dek == sealed
      assert {:ok, ^dek} = Crypto.get_dek(row(user))
    end

    test "a live run is not taken over, a silent one is", %{user: user} do
      {%{slice: 1}, _sealed, _dek} = start!(user)
      assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, "other key")

      set_heartbeat!(user, 9 * 60)
      assert {:error, :rotation_in_progress} = RotationLock.acquire(user.id, "other key")

      set_heartbeat!(user, 11 * 60)
      saved = row(user).encrypted_dek_pending
      assert {:ok, %{slice: 2, user: resumed}} = RotationLock.acquire(user.id, "other key")
      assert resumed.encrypted_dek_pending == saved
      assert row(user).encrypted_dek_pending == saved
    end
  end

  # One stop per swept table: a trigger fails the first write to it, so every
  # table swept before it is under the new key. `on` is the write the sweep makes.
  describe "stopped halfway through the sweeps" do
    setup %{user: user, vault: vault} do
      seed_every_table!(user, vault)

      Repo.query!("""
      CREATE FUNCTION stop_rotation() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN RAISE EXCEPTION 'stopped by the test'; END $$
      """)

      :ok
    end

    for {table, on} <- [
          {"folders", "UPDATE"},
          {"notes", "UPDATE"},
          {"vaults", "UPDATE"},
          {"vault_index_states", "UPDATE"},
          {"vault_index_update_log", "UPDATE"},
          {"attachments", "UPDATE"},
          {"attachment_uploads", "UPDATE"},
          {"note_links", "UPDATE"},
          {"chunk_points", "UPDATE"},
          {"embedding_cache", "INSERT"},
          {"frontmatter_keys", "UPDATE"},
          {"note_attrs", "INSERT OR DELETE OR UPDATE"},
          {"name_terms", "INSERT OR DELETE OR UPDATE"}
        ] do
      test "at #{table}: the rerun reads the converted rows and finishes", ctx do
        %{user: user, vault: vault} = ctx

        Repo.query!(
          "CREATE TRIGGER stop_rotation BEFORE #{unquote(on)} ON #{unquote(table)} " <>
            "FOR EACH ROW EXECUTE FUNCTION stop_rotation()"
        )

        assert_raise Postgrex.Error, ~r/stopped by the test/, fn ->
          UserDekRotation.rotate_user(user.id)
        end

        stopped = row(user)
        assert stopped.dek_rotation_locked_at
        assert stopped.encrypted_dek == user.encrypted_dek

        Repo.query!("DROP TRIGGER stop_rotation ON #{unquote(table)}")
        # At once: a run that reported its own failure is known to be over.
        assert :ok = UserDekRotation.rotate_user(user.id)

        assert_finished_and_readable(user, vault)
        assert row(user).encrypted_dek == stopped.encrypted_dek_pending
        assert_seeded_readable(user, vault)
      end
    end
  end

  describe "a trashed attachment" do
    setup %{user: user, vault: vault} do
      att = Engram.Fixtures.v1_attachment!(user, vault, "t.bin", "file bytes")
      op = Ecto.UUID.generate()
      :deleted = Engram.Attachments.delete_attachment_reporting(user, vault, "t.bin", op_id: op)
      {:ok, att: att, op: op}
    end

    test "still opens when its delete is undone after a rotation", ctx do
      assert :ok = UserDekRotation.rotate_user(ctx.user.id)
      user = row(ctx.user)

      assert {:ok, %{attachments: 1}} = Engram.Folders.restore_op(user, ctx.vault, ctx.op)

      assert {:ok, %{content: "file bytes"}} =
               Engram.Fixtures.get_attachment(user, ctx.vault, "t.bin")
    end

    test "whose file is gone does not stop the rotation", ctx do
      {1, _} =
        Repo.update_all(
          from(a in Engram.Attachments.Attachment, where: a.id == ^ctx.att.id),
          [set: [storage_key: nil]],
          skip_tenant_check: true
        )

      assert :ok = UserDekRotation.rotate_user(ctx.user.id)
      assert_finished_and_readable(ctx.user, ctx.vault)
    end
  end

  test "a renamed attachment: the row left at the old path does not stop the rotation",
       %{user: user, vault: vault} do
    attachments = Engram.Attachments
    {:ok, _} = attachments.upsert_attachment(user, vault, %{path: "a.bin", content: "file bytes"})
    {:ok, _} = attachments.move_attachment(user, vault, "a.bin", "b.bin")

    left = fn ->
      Repo.one!(
        from(a in Engram.Attachments.Attachment,
          where: a.user_id == ^user.id and not is_nil(a.deleted_at)
        ),
        skip_tenant_check: true
      )
    end

    before = left.()
    assert before.wrapped_file_key

    assert :ok = UserDekRotation.rotate_user(user.id)
    assert_finished_and_readable(user, vault)

    assert {:ok, %{content: "file bytes"}} =
             Engram.Fixtures.get_attachment(row(user), vault, "b.bin")

    # Its copy of the live file's key, under the old DEK, is gone.
    assert left.().wrapped_file_key != before.wrapped_file_key
  end

  # A row already converted is made unreadable before the rerun: a sweep that
  # went over it again would raise, so finishing proves it did not.
  describe "in slices" do
    test "a rotation cut after every batch reads the same at the end", ctx do
      seed_every_table!(ctx.user, ctx.vault)

      slices =
        Enum.reduce_while(1..500, 0, fn n, _ ->
          case UserDekRotation.rotate_user(ctx.user.id, slice_ms: 0) do
            :slice_over -> {:cont, n}
            :ok -> {:halt, n}
          end
        end)

      # One per table at least, and it ended by itself.
      assert slices in 13..499
      assert_finished_and_readable(ctx.user, ctx.vault)
      assert_seeded_readable(ctx.user, ctx.vault)
    end

    test "a slice that ends leaves the lock and frees the run at once", %{user: user} do
      assert :slice_over = UserDekRotation.rotate_user(user.id, slice_ms: 0)
      assert row(user).encrypted_dek_pending
      assert row(user).dek_rotation_locked_at
      assert [[1, nil]] = progress(user)
    end
  end

  describe "the saved position" do
    setup do
      prev = Application.get_env(:engram, UserDekRotation, [])
      Application.put_env(:engram, UserDekRotation, Keyword.put(prev, :chunk_bytes, 1))
      on_exit(fn -> Application.put_env(:engram, UserDekRotation, prev) end)

      Repo.query!("""
      CREATE FUNCTION stop_rotation() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN RAISE EXCEPTION 'stopped by the test'; END $$
      """)

      :ok
    end

    defp stop_at_row!(user, table, id) do
      Repo.query!(
        "CREATE TRIGGER stop_rotation BEFORE UPDATE ON #{table} FOR EACH ROW " <>
          "WHEN (OLD.id = '#{id}') EXECUTE FUNCTION stop_rotation()"
      )

      catch_error(UserDekRotation.rotate_user(user.id))
      Repo.query!("DROP TRIGGER stop_rotation ON #{table}")
      :ok
    end

    defp cursor(user) do
      Repo.with_tenant!(user.id, fn -> Repo.get!(RotationProgress, user.id).cursor end)
    end

    defp garble!(table, id) do
      %{num_rows: 1} =
        Repo.query!("UPDATE #{table} SET title_ciphertext = $2 WHERE id = $1", [
          Ecto.UUID.dump!(id),
          :crypto.strong_rand_bytes(32)
        ])
    end

    test "covers exactly the converted notes, and the rerun starts after them",
         %{user: user, vault: vault} do
      for i <- 1..3 do
        attrs = %{"path" => "N#{i}.md", "content" => "n#{i}"}
        {:ok, _} = Notes.upsert_note(user, vault, attrs, actor: "api")
      end

      [first, second, third | _] =
        Repo.with_tenant!(user.id, fn ->
          Repo.all(from(n in Engram.Notes.Note, order_by: n.id, select: n.id))
        end)

      :ok = stop_at_row!(user, "notes", third)

      assert %{"done" => ["folders"], "sweep" => "notes", "after" => ^second} = cursor(user)

      garble!("notes", first)
      assert :ok = UserDekRotation.rotate_user(user.id)
      assert progress(user) == []
    end

    test "covers exactly the converted attachments: no file is moved twice",
         %{user: user, vault: vault} do
      ids =
        for i <- 1..3,
            do: Engram.Fixtures.v1_attachment!(user, vault, "f#{i}.bin", "file #{i}").id

      [first, second, third] = Enum.sort(ids)
      :ok = stop_at_row!(user, "attachments", second)

      assert %{"sweep" => "attachments", "after" => ^first, "done" => done} = cursor(user)
      assert "notes" in done

      Repo.query!("UPDATE attachments SET path_ciphertext = $2 WHERE id = $1", [
        Ecto.UUID.dump!(first),
        :crypto.strong_rand_bytes(32)
      ])

      assert :ok = UserDekRotation.rotate_user(user.id)

      for id <- [second, third] do
        att =
          Repo.get!(Engram.Attachments.Attachment, id, skip_tenant_check: true)

        assert {:ok, %{path: "f" <> _}} =
                 Crypto.maybe_decrypt_attachment_fields(att, row(user))
      end
    end

    # The stored file is replaced in place, before its row says how to open it.
    test "a file replaced right before the stop still opens", %{user: user, vault: vault} do
      id = Engram.Fixtures.v1_attachment!(user, vault, "f.bin", "file bytes").id
      stored = fn -> Repo.get!(Engram.Attachments.Attachment, id, skip_tenant_check: true) end
      {:ok, before} = Engram.Storage.adapter().get(stored.().storage_key)

      # Only the write after the upload clears the mark.
      stop = fn ->
        Repo.query!(
          "CREATE TRIGGER stop_rotation BEFORE UPDATE ON attachments FOR EACH ROW WHEN " <>
            "(OLD.dek_version_pending IS NOT NULL AND NEW.dek_version_pending IS NULL) " <>
            "EXECUTE FUNCTION stop_rotation()"
        )

        catch_error(UserDekRotation.rotate_user(user.id))
        Repo.query!("DROP TRIGGER stop_rotation ON attachments")
      end

      stop.()
      {:ok, replaced} = Engram.Storage.adapter().get(stored.().storage_key)
      assert replaced != before

      # Stopped there again: the rerun must not lose what opens it either.
      stop.()

      assert :ok = UserDekRotation.rotate_user(user.id)
      assert_finished_and_readable(user, vault)

      assert {:ok, %{content: "file bytes"}} =
               Engram.Fixtures.get_attachment(row(user), vault, "f.bin")
    end

    test "is refused to a run that was taken over", %{user: user} do
      {%{slice: 1}, _sealed, _dek} = start!(user)
      :ok = RotationLock.pause(user.id, 1)
      {:ok, %{slice: 2, cursor: %{}}} = RotationLock.acquire(user.id, nil)

      assert_raise RotationTakenOverError, fn ->
        Repo.with_tenant!(user.id, fn ->
          RotationLock.save_position!(user.id, 1, %{"done" => ["folders"]})
        end)
      end

      assert cursor(user) == %{}
    end
  end

  describe "a run that was taken over" do
    test "writes nothing more and leaves the rotation to the other run", ctx do
      %{user: user, vault: vault} = ctx
      {%{slice: 1}, _sealed, _dek} = start!(user)
      :ok = RotationLock.pause(user.id, 1)
      {:ok, %{slice: 2}} = RotationLock.acquire(user.id, nil)

      assert_raise RotationTakenOverError, fn ->
        RotationLock.hold(user.id, 1, fn ->
          Repo.with_tenant!(user.id, fn -> flunk("the transaction must not run") end)
        end)
      end

      # The block is over: this process's own later transactions are not checked.
      assert :ok = Repo.with_tenant!(user.id, fn -> :ok end)

      :ok = RotationLock.pause(user.id, 2)
      assert :ok = UserDekRotation.rotate_user(user.id)
      assert_finished_and_readable(user, vault)
    end

    test "in the middle of its sweeps: stops, and another run finishes", ctx do
      %{user: user, vault: vault} = ctx
      seed_every_table!(user, vault)
      links = links(user)

      # Moves the slice on once `vaults` is swept and its position saved, as a
      # takeover that commits before the next transaction would.
      Repo.query!("""
      CREATE FUNCTION take_over() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN
        UPDATE dek_rotation_progress SET slice = slice + 1, heartbeat_at = NULL
        WHERE user_id = NEW.user_id;
        RETURN NULL;
      END $$
      """)

      Repo.query!(
        "CREATE TRIGGER take_over AFTER UPDATE OF cursor ON dek_rotation_progress " <>
          "FOR EACH ROW WHEN (NEW.cursor->>'sweep' = 'vaults') EXECUTE FUNCTION take_over()"
      )

      assert {:error, :rotation_taken_over} = UserDekRotation.rotate_user(user.id)
      assert row(user).encrypted_dek == user.encrypted_dek
      assert [[2, nil]] = progress(user)
      # Swept after `vaults`: the refused flip alone would leave these changed.
      assert links(user) == links

      Repo.query!("DROP TRIGGER take_over ON dek_rotation_progress")
      assert :ok = UserDekRotation.rotate_user(user.id)
      assert_finished_and_readable(user, vault)
    end
  end

  describe "heartbeat" do
    setup do
      Application.put_env(:engram, :dek_rotation_heartbeat_ms, 10)
      on_exit(fn -> Application.delete_env(:engram, :dek_rotation_heartbeat_ms) end)
    end

    test "is renewed while the sweeps run, and stops with them", %{user: user} do
      {%{slice: 1}, _sealed, _dek} = start!(user)
      set_heartbeat!(user, 11 * 60)

      RotationLock.hold(user.id, 1, fn ->
        assert eventually(fn -> not stale_heartbeat?(user) end)
      end)

      set_heartbeat!(user, 11 * 60)
      Process.sleep(50)
      assert stale_heartbeat?(user)
    end

    test "of a run taken over does not touch the other run's", %{user: user} do
      {%{slice: 1}, _sealed, _dek} = start!(user)
      :ok = RotationLock.pause(user.id, 1)
      {:ok, %{slice: 2}} = RotationLock.acquire(user.id, nil)
      set_heartbeat!(user, 11 * 60)

      refute RotationLock.beat(user.id, 1)
      assert stale_heartbeat?(user)
    end
  end

  describe "a lock without a saved key (an older release's run)" do
    test "is never taken over, however old", %{user: user} do
      stale = DateTime.add(DateTime.utc_now(), -24 * 3600, :second)

      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [dek_rotation_locked_at: stale]],
        skip_tenant_check: true
      )

      assert {:error, :half_state_pending} = UserDekRotation.rotate_user(user.id)
      assert %{encrypted_dek_pending: nil, dek_rotation_locked_at: ^stale} = row(user)
    end
  end

  test "the database refuses a saved key on an unlocked user", %{user: user} do
    assert_raise Postgrex.Error, ~r/users_dek_pending_locked/, fn ->
      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [encrypted_dek_pending: "x"]],
        skip_tenant_check: true
      )
    end
  end

  test "the key generation moves at the start and at the flip", %{user: user} do
    before = row(user).dek_generation
    start!(user)
    assert row(user).dek_generation == before + 1
    set_heartbeat!(user, 11 * 60)
    assert :ok = UserDekRotation.rotate_user(user.id)
    assert row(user).dek_generation == before + 2
  end
end
