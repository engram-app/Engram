defmodule Engram.Notes.IdentityTest do
  @moduledoc """
  The `filemeta_v0` map as the AUTHORITY for note paths
  (`docs/context/crdt-identity-authority.md`).

  These pin `Engram.Notes.Identity` directly, because reaching it only through
  rename/delete/folder-rename/batch-move left its most load-bearing behaviours
  untestable: an adversarial review found that the live-ROOM refusal path, the
  id-keyed removal and the `hash` carry could each be replaced with a naive
  implementation and the whole suite would stay green.

  The property that ties them together: **a claim is the commit.** So the
  failures that matter are not "the index is stale" — they are a claim that
  landed for an operation that did not happen, and a claim that was refused
  after the rows had already moved.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]

  alias Engram.{Crypto, Notes, Repo, Vaults}
  alias Engram.Notes.{CrdtIndexDoc, CrdtIndexPersistence, CrdtIndexRegistry, Identity}
  alias Yex.Sync.SharedDoc

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "IdentityTest", Ecto.UUID.generate())

    %{user: user, vault: vault}
  end

  defp note(ctx, path) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => "x"}, actor: "api")

    note
  end

  defp path_of(ctx, note_id) do
    case Notes.get_note_by_id(ctx.user, ctx.vault, note_id) do
      {:ok, %{path: path}} -> path
      _ -> nil
    end
  end

  # Seed the map the way a client eventually will, then stop the room so the
  # claim under test takes the SNAPSHOT path.
  defp seed_index(ctx, entries) do
    {:ok, room} = CrdtIndexRegistry.ensure_observed(ctx.user.id, ctx.vault.id)

    :ok =
      SharedDoc.update_doc(room, fn doc ->
        map = Yex.Doc.get_map(doc, CrdtIndexDoc.map_name())
        Enum.each(entries, fn {path, value} -> Yex.Map.set(map, path, value) end)
      end)

    ref = Process.monitor(room)
    :ok = SharedDoc.unobserve(room)
    assert_receive {:DOWN, ^ref, :process, ^room, _}, 5_000
    :ok
  end

  defp entry_for(id), do: %{"note_id" => id}

  # Releases run through Engram.Workers.ReleaseIndexEntries so they commit with
  # the caller's transaction and run after it — the folder-delete paths wrap
  # their cascade, and an inline release there either rolls back with a failing
  # attachment leg or, on the live-room path, does NOT roll back and strands
  # live notes with no entry. Draining here is what the Oban queue does in prod.
  defp drain_releases do
    jobs =
      Repo.all(
        from(j in Oban.Job,
          where: j.worker == "Engram.Workers.ReleaseIndexEntries" and j.state == "available"
        )
      )

    assert jobs != [], "no release job was enqueued"

    Enum.each(jobs, fn job ->
      assert :ok = perform_job(Engram.Workers.ReleaseIndexEntries, job.args)
    end)

    Repo.delete_all(from(j in Oban.Job, where: j.id in ^Enum.map(jobs, & &1.id)))
    :ok
  end

  defp index_entries(ctx) do
    {:ok, doc} = CrdtIndexPersistence.load_doc(ctx.user, ctx.vault.id)
    doc |> Yex.Doc.get_map(CrdtIndexDoc.map_name()) |> Yex.Map.to_map()
  end

  defp read_live(room, path) do
    test_pid = self()

    :ok =
      SharedDoc.update_doc(room, fn doc ->
        result = doc |> Yex.Doc.get_map(CrdtIndexDoc.map_name()) |> Yex.Map.fetch(path)
        send(test_pid, {:live_read, path, result})
      end)

    receive do
      {:live_read, ^path, {:ok, value}} -> value
      {:live_read, ^path, :error} -> nil
    after
      2_000 -> flunk("the live index room never answered a read of #{inspect(path)}")
    end
  end

  describe "a claim is refused rather than displacing" do
    # The map can only see collisions IT records. Every other refusal test here
    # seeds the map; this one proves the ROW check exists, because with an empty
    # map (which is every vault in production) the claim would otherwise
    # succeed, the row write would fail, and the target path would be left
    # permanently unclaimable.
    test "a rename onto a path held by a ROW with no index entry leaves no claim", ctx do
      a = note(ctx, "a.md")
      _b = note(ctx, "b.md")
      seed_index(ctx, [{"a.md", entry_for(a.id)}])

      assert {:error, :conflict} = Notes.rename_note(ctx.user, ctx.vault, "a.md", "b.md")

      entries = index_entries(ctx)

      assert entries["a.md"]["note_id"] == a.id,
             "the note lost its own claim to a rename that was rejected"

      refute Map.has_key?(entries, "b.md"),
             "a rejected rename left a durable claim — b.md is now unclaimable forever"
    end

    test "a claim onto a path another note holds in the MAP is refused", ctx do
      a = note(ctx, "a.md")
      squatter = note(ctx, "elsewhere.md")
      seed_index(ctx, [{"b.md", entry_for(squatter.id)}])

      assert {:error, :conflict} = Identity.claim(ctx.user, ctx.vault.id, [{"b.md", a.id}])

      assert index_entries(ctx)["b.md"]["note_id"] == squatter.id
    end

    # Two claims in ONE call naming one path. Checking each target only against
    # the pre-loop map lets both through, and the second set overwrites the
    # first — whose own entry was already deleted. The loser ends up unclaimed,
    # which is the permanent-deadlock state refusal exists to prevent, and the
    # row-level backstop cannot undo it because a claim is not transactional.
    test "two claims in one call naming the same path refuse the whole batch", ctx do
      a = note(ctx, "X/dup.md")
      b = note(ctx, "Y/dup.md")
      seed_index(ctx, [{"X/dup.md", entry_for(a.id)}, {"Y/dup.md", entry_for(b.id)}])

      assert {:error, :conflict} =
               Identity.claim(ctx.user, ctx.vault.id, [{"Dst/dup.md", a.id}, {"Dst/dup.md", b.id}])

      entries = index_entries(ctx)
      assert entries["X/dup.md"]["note_id"] == a.id
      assert entries["Y/dup.md"]["note_id"] == b.id
      refute Map.has_key?(entries, "Dst/dup.md")
    end

    test "a batch move whose targets collide with each other moves nothing", ctx do
      a = note(ctx, "X/dup.md")
      b = note(ctx, "Y/dup.md")
      seed_index(ctx, [{"X/dup.md", entry_for(a.id)}, {"Y/dup.md", entry_for(b.id)}])

      assert {:error, _} =
               Notes.batch_move_notes(ctx.user, ctx.vault, [a.id, b.id], {:path, "Dst"})

      assert path_of(ctx, a.id) == "X/dup.md"
      assert path_of(ctx, b.id) == "Y/dup.md"

      entries = index_entries(ctx)
      assert entries["X/dup.md"]["note_id"] == a.id
      assert entries["Y/dup.md"]["note_id"] == b.id
    end

    # A note ALREADY AT the target path is a no-op: it claims nothing and never
    # vacates. Counting it as a "mover" made it suppress the collision check for
    # a different note targeting its path, so that note's claim committed, its
    # row write hit the incumbent and rolled back, and the path was left
    # permanently unclaimable — with projection performing the move for real if
    # the incumbent was ever deleted.
    test "a no-op mover does not mask a collision for a real mover", ctx do
      a = note(ctx, "t/n.md")
      b = note(ctx, "y/n.md")
      seed_index(ctx, [{"t/n.md", entry_for(a.id)}, {"y/n.md", entry_for(b.id)}])

      assert {:error, {:conflict, _}} =
               Notes.batch_move_notes(ctx.user, ctx.vault, [a.id, b.id], {:path, "t"})

      assert path_of(ctx, a.id) == "t/n.md"
      assert path_of(ctx, b.id) == "y/n.md"

      entries = index_entries(ctx)

      assert entries["t/n.md"]["note_id"] == a.id,
             "the incumbent lost its own claim to a move that was rejected"

      assert entries["y/n.md"]["note_id"] == b.id
    end

    # Re-claiming a path this note already holds must NOT be read as a
    # collision with itself.
    test "re-claiming a path the same note already holds is a no-op", ctx do
      n = note(ctx, "same.md")
      seed_index(ctx, [{"same.md", entry_for(n.id)}])

      assert :ok = Identity.claim(ctx.user, ctx.vault.id, [{"same.md", n.id}])
      assert index_entries(ctx)["same.md"]["note_id"] == n.id
    end
  end

  describe "a rename shed by the vault write gate" do
    # The claim lands BEFORE the row waits on the gate. A shed is a raise, and
    # the caller is told the rename did not happen, so the index must not keep
    # saying it did: like every failed claimant (#2622), the shed settles the
    # entry back onto the committed row. Projection is NOT queued, because it
    # would execute the rename the caller was told failed.
    test "settles the claim back onto the row instead of queueing projection", ctx do
      n = note(ctx, "a.md")
      prev = Application.fetch_env!(:engram, :seq_gate_wait_ms)
      Application.put_env(:engram, :seq_gate_wait_ms, 50)
      on_exit(fn -> Application.put_env(:engram, :seq_gate_wait_ms, prev) end)

      parent = self()

      holder =
        Task.async(fn ->
          Engram.Vaults.SeqGate.with_vault(ctx.vault.id, fn ->
            send(parent, :held)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :held

      ExUnit.CaptureLog.capture_log(fn ->
        assert_raise Engram.Vaults.SeqGate.BusyError, fn ->
          Notes.rename_note(ctx.user, ctx.vault, "a.md", "b.md")
        end
      end)

      send(holder.pid, :release)
      Task.await(holder)

      entries = index_entries(ctx)
      refute Map.has_key?(entries, "b.md")
      assert entries["a.md"]["note_id"] == n.id
      assert path_of(ctx, n.id) == "a.md"

      refute_enqueued(
        worker: Engram.Workers.ProjectVaultIndex,
        args: %{user_id: ctx.user.id, vault_id: ctx.vault.id}
      )
    end
  end

  describe "removal is id-keyed, never path-keyed" do
    # Every rename test where the map agrees with the rows produces identical
    # output under both implementations. This is the case that separates them:
    # the entry at the old path belongs to a DIFFERENT note, so deleting by path
    # would clobber it. Projection triggers exactly this against itself on its
    # chain case.
    test "a rename does not delete another note's entry sitting at its old path", ctx do
      a = note(ctx, "a.md")
      b = note(ctx, "b.md")

      seed_index(ctx, [{"a.md", entry_for(b.id)}, {"stale/a.md", entry_for(a.id)}])

      assert :ok = Identity.claim(ctx.user, ctx.vault.id, [{"c.md", a.id}])

      entries = index_entries(ctx)
      assert entries["c.md"]["note_id"] == a.id

      assert entries["a.md"]["note_id"] == b.id,
             "path-keyed removal clobbered the entry of a different note"

      refute Map.has_key?(entries, "stale/a.md"),
             "the note's own stale entry should have been dropped"
    end

    test "releasing drops every entry naming the note, and is idempotent", ctx do
      n = note(ctx, "gone.md")
      other = note(ctx, "keep.md")
      seed_index(ctx, [{"gone.md", entry_for(n.id)}, {"keep.md", entry_for(other.id)}])

      assert :ok = Identity.release(ctx.user, ctx.vault.id, [n.id])
      assert :ok = Identity.release(ctx.user, ctx.vault.id, [n.id])

      entries = index_entries(ctx)
      refute Map.has_key?(entries, "gone.md")
      assert entries["keep.md"]["note_id"] == other.id
    end

    # A stale entry naming a dead note is not just `unresolved` noise: it makes
    # that path permanently unclaimable by any LIVE note. At batch/cascade scale
    # that is one reservation per deleted file.
    test "a batch delete releases every note it deleted", ctx do
      a = note(ctx, "bulk/a.md")
      b = note(ctx, "bulk/b.md")
      seed_index(ctx, [{"bulk/a.md", entry_for(a.id)}, {"bulk/b.md", entry_for(b.id)}])

      {:ok, _} = Notes.batch_delete_notes(ctx.user, ctx.vault, [a.id, b.id])
      :ok = drain_releases()

      assert index_entries(ctx) == %{},
             "deleted notes left path reservations nothing can ever claim"
    end

    test "a folder delete releases every note under it", ctx do
      a = note(ctx, "Doomed/a.md")
      b = note(ctx, "Doomed/nested/b.md")
      seed_index(ctx, [{"Doomed/a.md", entry_for(a.id)}, {"Doomed/nested/b.md", entry_for(b.id)}])

      {:ok, matches} = Notes.scan_folders(ctx.user, ctx.vault, ["Doomed"])
      {:ok, _} = Notes.delete_scanned(ctx.user, ctx.vault, matches)
      :ok = drain_releases()

      assert index_entries(ctx) == %{}
    end
  end

  describe "client-written fields survive a server move" do
    # Only `note_id` is the server's to assert. Synthesizing a fresh entry drops
    # whatever the client wrote — invisible today because nothing reads `hash`,
    # and a real regression the moment Engram-obsidian#362/#363 does.
    test "type and hash travel with the note to its new path", ctx do
      n = note(ctx, "old.md")

      seed_index(ctx, [
        {"old.md", %{"note_id" => n.id, "type" => "md", "hash" => "h1"}}
      ])

      assert :ok = Identity.claim(ctx.user, ctx.vault.id, [{"new.md", n.id}])

      assert index_entries(ctx)["new.md"] == %{
               "note_id" => n.id,
               "type" => "md",
               "hash" => "h1"
             }
    end

    # The fields come from the entry being RETIRED, not from whatever happens to
    # sit at the destination — a naive merge of the destination entry would keep
    # the wrong hash.
    test "the carried fields come from the old entry, not the destination", ctx do
      n = note(ctx, "src.md")

      seed_index(ctx, [
        {"src.md", %{"note_id" => n.id, "hash" => "correct"}},
        {"dst.md", %{"note_id" => n.id, "hash" => "stale"}}
      ])

      assert :ok = Identity.claim(ctx.user, ctx.vault.id, [{"dst.md", n.id}])

      assert index_entries(ctx)["dst.md"]["hash"] == "correct"
    end
  end

  describe "the live-room path" do
    # Every other test stops the room first, so they all exercise the snapshot
    # path. `update_doc/2` DISCARDS its fun's return value, so simplifying
    # via_room to ignore the result keeps those green while every conflicting
    # rename by a CONNECTED user silently half-applies — on the path that runs
    # most in prod.
    #
    # No on_exit unobserve: the test process IS the observer, so the room's
    # :DOWN fires auto_exit when it ends. An on_exit callback runs in a separate
    # process afterwards and would call unobserve on a room that has already
    # gone.
    test "a refused claim through a LIVE room fails the rename", ctx do
      n = note(ctx, "a.md")
      squatter = note(ctx, "elsewhere.md")

      {:ok, room} = CrdtIndexRegistry.ensure_observed(ctx.user.id, ctx.vault.id)

      :ok =
        SharedDoc.update_doc(room, fn doc ->
          doc
          |> Yex.Doc.get_map(CrdtIndexDoc.map_name())
          |> Yex.Map.set("b.md", %{"note_id" => squatter.id})
        end)

      assert {:error, :conflict} = Notes.rename_note(ctx.user, ctx.vault, "a.md", "b.md")

      assert path_of(ctx, n.id) == "a.md"
      assert read_live(room, "b.md")["note_id"] == squatter.id
    end

    # `mutate/2` wraps its writes in `Yex.Doc.transaction(doc, "engram_server", …)`
    # so a cascade reaches observers as ONE update instead of 2N. That origin is
    # threaded into SharedDoc's `broadcast_to_users`, which filters observers by
    # `pid != origin` — a binary never equals a pid, so nobody is filtered out.
    # Nothing asserted that, and it is the single most load-bearing property of
    # the change: if server claims stopped reaching devices, the authority would
    # be silently local-only and every other test here would still pass.
    test "a server claim is broadcast to observing clients", ctx do
      n = note(ctx, "old.md")

      # ensure_observed registers THIS process as an observer, so the frame
      # lands in our mailbox.
      {:ok, _room} = CrdtIndexRegistry.ensure_observed(ctx.user.id, ctx.vault.id)

      assert {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, "old.md", "new.md")

      assert_receive {:yjs, _message, _from}, 2_000

      assert path_of(ctx, n.id) == "new.md"
    end

    test "a claim through a LIVE room lands in the room", ctx do
      n = note(ctx, "old.md")
      {:ok, room} = CrdtIndexRegistry.ensure_observed(ctx.user.id, ctx.vault.id)

      assert {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, "old.md", "new.md")

      assert read_live(room, "new.md")["note_id"] == n.id
      refute read_live(room, "old.md")
    end
  end

  describe "a write that raises inside the live room" do
    # y_ex >= 0.13 returns a raise from `SharedDoc.update_doc/3` instead of
    # crashing the room. Read as `:mailbox_empty` it was mislabelled, and any
    # caller that ignored it reported success. Provoked for real: the live
    # room's doc is swapped for a non-doc, so `mutate/2` raises INSIDE the room
    # process while the persisted snapshot stays healthy.
    test "falls back to the snapshot, labelled room_raised", ctx do
      n = note(ctx, "old.md")
      {:ok, room} = CrdtIndexRegistry.ensure_observed(ctx.user.id, ctx.vault.id)
      real_doc = :sys.get_state(room).doc
      :sys.replace_state(room, &%{&1 | doc: :not_a_doc})

      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:engram, :crdt, :index_claim],
          fn _, _, meta, _ -> send(test_pid, {:index_claim, meta}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Identity.claim(ctx.user, ctx.vault.id, [{"new.md", n.id}])
        end)

      assert_received {:index_claim, %{route: :room, phase: :room_raised}}
      assert_received {:index_claim, %{route: :snapshot, phase: :ok}}
      assert log =~ "crdt room write raised inside the room"
      assert index_entries(ctx)["new.md"]["note_id"] == n.id

      # Hand the room its doc back so it drains normally when this observer
      # exits, like every other live-room test here.
      :sys.replace_state(room, &%{&1 | doc: real_doc})
    end
  end

  describe "a rotation refuses the claim outright" do
    test "a rename during a DEK rotation fails and moves nothing", ctx do
      n = note(ctx, "rot.md")
      seed_index(ctx, [{"rot.md", entry_for(n.id)}])

      {1, _} =
        Repo.update_all(
          from(u in Engram.Accounts.User, where: u.id == ^ctx.user.id),
          set: [dek_rotation_locked_at: DateTime.utc_now()]
        )

      user = Repo.get!(Engram.Accounts.User, ctx.user.id)

      assert {:error, :rotation_in_progress} =
               Notes.rename_note(user, ctx.vault, "rot.md", "moved.md")

      assert path_of(ctx, n.id) == "rot.md"
      assert index_entries(ctx)["rot.md"]["note_id"] == n.id
    end

    # A socket's user is read at connect time. A rotation that starts later
    # must still refuse the snapshot route, so the gate reads the lock fresh.
    test "a user struct read before the lock still refuses the snapshot route", ctx do
      n = note(ctx, "rot-stale.md")
      seed_index(ctx, [{"rot-stale.md", entry_for(n.id)}])

      stale_user = Repo.get!(Engram.Accounts.User, ctx.user.id)

      {1, _} =
        Repo.update_all(
          from(u in Engram.Accounts.User, where: u.id == ^ctx.user.id),
          set: [dek_rotation_locked_at: DateTime.utc_now()]
        )

      assert {:error, :rotation_in_progress} =
               Notes.rename_note(stale_user, ctx.vault, "rot-stale.md", "moved-stale.md")

      assert path_of(ctx, n.id) == "rot-stale.md"
    end

    # The test above has NO live room, so it only ever exercised the snapshot
    # route. The room route was deliberately ungated on the reasoning that it
    # "only mutates memory, and the room's own checkpoint is already gated" —
    # which the tail log falsified. With a room live, the claim mutated the
    # doc, `append_tail` skipped on the gate, the gated checkpoint wrote no
    # snapshot, and the claim died with the process. Silently: the caller got
    # :ok and committed the rename against a claim that no longer existed.
    test "a rename during a rotation is refused on the LIVE-ROOM route too", ctx do
      n = note(ctx, "rot-room.md")
      seed_index(ctx, [{"rot-room.md", entry_for(n.id)}])

      {:ok, room} = CrdtIndexRegistry.ensure_observed(ctx.user.id, ctx.vault.id)

      {1, _} =
        Repo.update_all(
          from(u in Engram.Accounts.User, where: u.id == ^ctx.user.id),
          set: [dek_rotation_locked_at: DateTime.utc_now()]
        )

      user = Repo.get!(Engram.Accounts.User, ctx.user.id)

      assert {:error, :rotation_in_progress} =
               Notes.rename_note(user, ctx.vault, "rot-room.md", "moved-room.md")

      assert path_of(ctx, n.id) == "rot-room.md"

      # The live doc must be untouched. Asserting only on the persisted state
      # would pass even if the room HAD been mutated, because nothing during a
      # rotation is allowed to write it down — which is the entire failure.
      assert read_live(room, "rot-room.md")["note_id"] == n.id
      refute read_live(room, "moved-room.md")

      ref = Process.monitor(room)
      :ok = SharedDoc.unobserve(room)
      assert_receive {:DOWN, ^ref, :process, ^room, _}, 5_000
    end
  end

  describe "projection never claims" do
    # Projection derives rows FROM the map. If it claimed, it would write paths
    # derived from a possibly-superseded snapshot back into the authority it
    # reads — overwriting the map with an older copy of itself. `mutate` is
    # idempotent, so no assertion about ROWS can catch this; only "the authority
    # was not written at all" can.
    test "a projection run does not write the index", ctx do
      n = note(ctx, "Old/p.md")
      seed_index(ctx, [{"New/p.md", entry_for(n.id)}])

      before =
        Repo.with_tenant(ctx.user.id, fn ->
          Repo.get(Engram.Notes.VaultIndexState, ctx.vault.id)
        end)
        |> elem(1)
        |> Map.get(:state_ciphertext)

      assert :ok =
               Engram.Workers.ProjectVaultIndex.perform(%Oban.Job{
                 args: %{"user_id" => ctx.user.id, "vault_id" => ctx.vault.id}
               })

      assert path_of(ctx, n.id) == "New/p.md"

      after_run =
        Repo.with_tenant(ctx.user.id, fn ->
          Repo.get(Engram.Notes.VaultIndexState, ctx.vault.id)
        end)
        |> elem(1)
        |> Map.get(:state_ciphertext)

      assert after_run == before,
             "projection wrote to the authority it derives from — that is a feedback loop"
    end
  end

  describe "the crdt_create relocate leg claims, like every other rename" do
    # The web app renames and moves EVERY note through `crdt_create`:
    # `queries.ts` `useRenameNote` calls `crdtCreateNote(id, new_path)` under
    # the comment "Replaces POST /notes/rename", and a folder drag-move sends
    # one `crdt_create` per id at its new path. That leg relocated the ROW and
    # claimed nothing, which is precisely the dual-write `claim_rename/5`
    # exists to prevent — its own comment says claiming after the row moves has
    # "the failure mode of projection silently REVERTING a completed rename".
    #
    # Latent until a client writes the map. `Engram-obsidian#362` is that
    # client, so these pin the leg before it ships.
    test "relocating a CLAIMED note moves the claim to the new path", ctx do
      a = note(ctx, "a.md")
      seed_index(ctx, [{"a.md", entry_for(a.id)}])

      assert {:ok, moved} = Notes.genesis_crdt_note(ctx.user, ctx.vault, a.id, "b.md")
      assert moved.path == "b.md", "the row did not relocate — this test proves nothing"

      entries = index_entries(ctx)
      note_id = a.id

      assert %{"note_id" => ^note_id} = entries["b.md"],
             "the row moved to b.md but the authority never followed — ProjectVaultIndex " <>
               "walks the entries and corrects the row each one names, so the next " <>
               "checkpoint drags this rename back to a.md"

      refute Map.has_key?(entries, "a.md"),
             "the old claim survived, so one note is named at two paths — the fixpoint " <>
               "ProjectVaultIndex cannot converge"
    end

    # The guard that keeps the fix from being worse than the bug. A claim is
    # durable and cannot be rolled back, so claiming a path the relocate then
    # REFUSES makes that path permanently unclaimable — every later claim on it
    # is refused even though the rows are free.
    test "a relocate onto an OCCUPIED path leaves no claim behind", ctx do
      a = note(ctx, "a.md")
      b = note(ctx, "b.md")
      seed_index(ctx, [{"a.md", entry_for(a.id)}, {"b.md", entry_for(b.id)}])

      assert {:error, :id_conflict, _} =
               Notes.genesis_crdt_note(ctx.user, ctx.vault, a.id, "b.md")

      entries = index_entries(ctx)
      a_id = a.id
      b_id = b.id

      assert %{"note_id" => ^b_id} = entries["b.md"],
             "a rejected relocate stole the occupant's claim"

      assert %{"note_id" => ^a_id} = entries["a.md"],
             "a rejected relocate dropped the mover's own claim"
    end

    # A plain create is NOT a relocate. Claiming here would be wrong in the one
    # case that matters: `classify_by_id` answering `:taken` makes genesis
    # re-mint a FRESH id, so a claim naming the id the client sent would name a
    # row that never exists — an orphan claim on a path nothing can ever hold.
    test "a first-time create does not claim under the client's id", ctx do
      fresh = Ecto.UUID.generate()

      assert {:ok, _} = Notes.genesis_crdt_note(ctx.user, ctx.vault, fresh, "new.md")

      refute Map.has_key?(index_entries(ctx), "new.md"),
             "genesis claimed for a create; projection never acts on absence, so an " <>
               "unclaimed new note is benign and claiming here only adds orphan risk"
    end
  end

  test "a rotation that starts after the check refuses the claim", ctx do
    n = note(ctx, "race.md")
    seed_index(ctx, [{"race.md", entry_for(n.id)}])

    locked? = Engram.RotationRace.lock_after_check(ctx.user)

    assert {:error, :rotation_in_progress} =
             Notes.rename_note(ctx.user, ctx.vault, "race.md", "race-moved.md")

    assert locked?.()
    assert path_of(ctx, n.id) == "race.md"
    assert index_entries(ctx)["race.md"]["note_id"] == n.id
  end
end
