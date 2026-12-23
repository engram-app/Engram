defmodule Engram.NotesBatchTest do
  use Engram.DataCase, async: true

  alias Engram.Notes

  setup do
    user = insert(:user)
    other_user = insert(:user)

    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    insert(:user_limit_override, user: other_user, key: "vaults_cap", value: %{"v" => -1})

    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, other_user} = Engram.Crypto.ensure_user_dek(other_user)

    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    {:ok, other_vault, _} = Engram.Vaults.register_vault(other_user, "Test", Ecto.UUID.generate())

    %{user: user, other_user: other_user, vault: vault, other_vault: other_vault}
  end

  describe "batch_delete_notes/3" do
    test "soft-deletes all listed notes in one transaction", %{user: user, vault: vault} do
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")
      {:ok, n2} = Notes.upsert_note(user, vault, %{path: "b.md"}, actor: "api")

      assert {:ok, %{deleted: 2}} = Notes.batch_delete_notes(user, vault, [n1.id, n2.id])
      assert {:error, :not_found} = Notes.get_note_by_id(user, vault, n1.id)
      assert {:error, :not_found} = Notes.get_note_by_id(user, vault, n2.id)
    end

    test "rolls back if any id belongs to another vault", %{
      user: user,
      vault: vault,
      other_user: other_user,
      other_vault: other_vault
    } do
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")

      {:ok, foreign_note} =
        Notes.upsert_note(other_user, other_vault, %{path: "f.md"}, actor: "api")

      assert {:error, {:not_found, foreign_id}} =
               Notes.batch_delete_notes(user, vault, [n1.id, foreign_note.id])

      assert foreign_id == foreign_note.id

      # Atomicity: n1 must still be readable (prior successful delete rolled back).
      assert {:ok, _} = Notes.get_note_by_id(user, vault, n1.id)

      # And the foreign note untouched for its owner.
      assert {:ok, _} = Notes.get_note_by_id(other_user, other_vault, foreign_note.id)
    end

    test "empty list → {:ok, %{deleted: 0}}", %{user: user, vault: vault} do
      assert {:ok, %{deleted: 0}} = Notes.batch_delete_notes(user, vault, [])
    end
  end

  describe "batch_move_notes/4" do
    test "moves all listed notes to target folder, single transaction", %{
      user: user,
      vault: vault
    } do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Archive")
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")
      {:ok, n2} = Notes.upsert_note(user, vault, %{path: "b.md"}, actor: "api")

      assert {:ok, %{moved: 2}} =
               Notes.batch_move_notes(user, vault, [n1.id, n2.id], target_marker.id)

      {:ok, n1_after} = Notes.get_note_by_id(user, vault, n1.id)
      assert n1_after.path == "Archive/a.md"

      {:ok, n2_after} = Notes.get_note_by_id(user, vault, n2.id)
      assert n2_after.path == "Archive/b.md"
    end

    test "rolls back on path collision", %{user: user, vault: vault} do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Archive")
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")
      {:ok, _conflict} = Notes.upsert_note(user, vault, %{path: "Archive/a.md"}, actor: "api")

      assert {:error, {:conflict, conflict_id}} =
               Notes.batch_move_notes(user, vault, [n1.id], target_marker.id)

      assert conflict_id == n1.id

      # Atomicity: n1 untouched.
      {:ok, untouched} = Notes.get_note_by_id(user, vault, n1.id)
      assert untouched.path == "a.md"
    end

    test "rolls back on cross-vault id", %{
      user: user,
      vault: vault,
      other_user: other_user,
      other_vault: other_vault
    } do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Archive")
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")

      {:ok, foreign_note} =
        Notes.upsert_note(other_user, other_vault, %{path: "f.md"}, actor: "api")

      assert {:error, {:not_found, foreign_id}} =
               Notes.batch_move_notes(user, vault, [n1.id, foreign_note.id], target_marker.id)

      assert foreign_id == foreign_note.id

      # Atomicity: n1's prior successful move rolled back.
      {:ok, untouched} = Notes.get_note_by_id(user, vault, n1.id)
      assert untouched.path == "a.md"

      # Foreign note untouched for its owner.
      {:ok, foreign_after} = Notes.get_note_by_id(other_user, other_vault, foreign_note.id)
      assert foreign_after.path == "f.md"
    end

    test "rolls back when target folder marker is missing", %{user: user, vault: vault} do
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")
      missing_id = Ecto.UUID.generate()

      assert {:error, {:not_found, ^missing_id}} =
               Notes.batch_move_notes(user, vault, [n1.id], missing_id)

      {:ok, untouched} = Notes.get_note_by_id(user, vault, n1.id)
      assert untouched.path == "a.md"
    end

    test "empty list returns {:ok, %{moved: 0}}", %{user: user, vault: vault} do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Archive")
      assert {:ok, %{moved: 0}} = Notes.batch_move_notes(user, vault, [], target_marker.id)
    end

    test "moves a note in a folder to the vault root via the \"root\" sentinel", %{
      user: user,
      vault: vault
    } do
      {:ok, _marker} = Notes.create_folder_marker(user, vault, "Archive")
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "Archive/a.md"}, actor: "api")

      assert {:ok, %{moved: 1}} = Notes.batch_move_notes(user, vault, [n1.id], "root")

      {:ok, moved} = Notes.get_note_by_id(user, vault, n1.id)
      assert moved.path == "a.md"
      assert moved.folder in ["", nil]
    end

    test "moving a root note to root is a no-op move (still ok)", %{user: user, vault: vault} do
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")
      assert {:ok, %{moved: 1}} = Notes.batch_move_notes(user, vault, [n1.id], "root")
      {:ok, moved} = Notes.get_note_by_id(user, vault, n1.id)
      assert moved.path == "a.md"
    end

    test "moves notes into a folder by PATH with no marker (derived target)", %{
      user: user,
      vault: vault
    } do
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")
      {:ok, n2} = Notes.upsert_note(user, vault, %{path: "b.md"}, actor: "api")

      # No create_folder_marker — "Derived/Sub" exists only as a path. Notes
      # should still move into it (derived folders need no marker).
      assert {:ok, %{moved: 2}} =
               Notes.batch_move_notes(user, vault, [n1.id, n2.id], {:path, "Derived/Sub"})

      {:ok, n1_after} = Notes.get_note_by_id(user, vault, n1.id)
      assert n1_after.path == "Derived/Sub/a.md"
      assert n1_after.folder == "Derived/Sub"
    end

    test "path target \"\" moves a note to the vault root", %{user: user, vault: vault} do
      {:ok, _m} = Notes.create_folder_marker(user, vault, "Archive")
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "Archive/a.md"}, actor: "api")

      assert {:ok, %{moved: 1}} = Notes.batch_move_notes(user, vault, [n1.id], {:path, ""})

      {:ok, moved} = Notes.get_note_by_id(user, vault, n1.id)
      assert moved.path == "a.md"
    end

    test "path move rolls back on a cross-vault id", %{
      user: user,
      vault: vault,
      other_user: other_user,
      other_vault: other_vault
    } do
      {:ok, n1} = Notes.upsert_note(user, vault, %{path: "a.md"}, actor: "api")
      {:ok, foreign} = Notes.upsert_note(other_user, other_vault, %{path: "f.md"}, actor: "api")

      assert {:error, {:not_found, id}} =
               Notes.batch_move_notes(user, vault, [n1.id, foreign.id], {:path, "Derived"})

      assert id == foreign.id
      # Atomic: n1 stayed put.
      {:ok, n1_after} = Notes.get_note_by_id(user, vault, n1.id)
      assert n1_after.path == "a.md"
    end
  end

  describe "batch_delete_folders/2" do
    # `Folders.batch_delete/4`, the entry point the API calls: the notes leg
    # alone (`Notes.batch_delete_folders/3`) leaves the folder rows live.
    test "a batch delete takes each folder and the notes in it",
         %{user: user, vault: vault} do
      {:ok, m1} = Notes.create_folder_marker(user, vault, "A")
      {:ok, m2} = Notes.create_folder_marker(user, vault, "B")
      {:ok, _} = Notes.create_folder_marker(user, vault, "Kept")

      {:ok, _} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "B/b.md"}, actor: "api")

      assert {:ok, %{notes: 2}} = Engram.Folders.batch_delete(user, vault, [m1.id, m2.id])

      assert {:error, :not_found} = Notes.get_note(user, vault, "A/a.md")
      assert {:error, :not_found} = Notes.get_note(user, vault, "B/b.md")
      assert Engram.Fixtures.explicit_folders(user, vault) == ["Kept"]
      assert user |> Engram.FolderRows.tree() |> Map.keys() == ["Kept"]
    end

    test "rolls back if any id is missing/cross-vault", %{
      user: user,
      vault: vault,
      other_user: other_user,
      other_vault: other_vault
    } do
      {:ok, m1} = Notes.create_folder_marker(user, vault, "Keep")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "Keep/a.md"}, actor: "api")

      {:ok, foreign_marker} =
        Notes.create_folder_marker(other_user, other_vault, "Foreign")

      assert {:error, {:not_found, fid}} =
               Notes.batch_delete_folders(user, vault, [m1.id, foreign_marker.id])

      assert fid == foreign_marker.id

      # Atomicity: m1's prior cascade rolled back.
      assert {:ok, _} = Notes.get_note(user, vault, "Keep/a.md")

      # Foreign marker untouched for its owner.
      {:ok, folders} = Notes.list_folders_with_counts(other_user, other_vault)
      assert "Foreign" in Enum.map(folders, & &1.folder)
    end

    # A room stopped before the REAL commit can be re-bound while the tombstone
    # is still uncommitted and survive on a deleted note. The stop must wait
    # for the commit of the transaction that deleted the note, for this entry
    # point and Folders' (which, since #2159, commits chunk by chunk, so later
    # commits rightly see the room gone).
    test "stops the deleted notes' rooms only after the outer commit", ctx do
      %{user: user, vault: vault} = ctx

      for {entry, folder} <- [
            {&Notes.batch_delete_folders/3, "R1"},
            {&Engram.Folders.batch_delete/3, "R2"}
          ] do
        {:ok, marker} = Notes.create_folder_marker(user, vault, folder)
        {:ok, note} = Notes.upsert_note(user, vault, %{path: "#{folder}/n.md"}, actor: "api")

        room = spawn(fn -> Process.sleep(:infinity) end)
        :yes = :global.register_name({:crdt_doc, note.id}, room)
        test = self()
        handler = {__MODULE__, folder}

        :telemetry.attach(
          handler,
          [:engram, :repo, :query],
          fn _, _, %{query: q}, _ ->
            # The handler is global: count only this test's own queries.
            cond do
              self() != test -> :ok
              q == "commit" -> send(test, {:commit, Process.alive?(room)})
              q =~ ~r/^UPDATE "notes"/ -> send(test, :note_write)
              true -> :ok
            end
          end,
          nil
        )

        try do
          assert {:ok, _} = entry.(user, vault, [marker.id])
        after
          :telemetry.detach(handler)
        end

        events = flush_commits()
        # The first commit after the note's soft delete is the one that made
        # the delete durable; the room must still be alive at it.
        after_write = Enum.drop_while(events, &(&1 != :note_write))

        assert [{:commit, alive_at_delete_commit?} | _] =
                 Enum.reject(after_write, &(&1 == :note_write))

        assert alive_at_delete_commit?,
               "#{folder}: room stopped before a commit #{inspect(events)}"

        refute Process.alive?(room)
      end
    end

    test "empty list → {:ok, %{deleted: 0}}", %{user: user, vault: vault} do
      assert {:ok, %{deleted: 0}} = Notes.batch_delete_folders(user, vault, [])
    end

    test "batch_delete_folders reports the resolved folder paths it touched", %{
      user: user,
      vault: vault
    } do
      {:ok, marker} = Notes.create_folder_marker(user, vault, "Docs")

      assert {:ok, %{deleted: _, folders: folders}} =
               Notes.batch_delete_folders(user, vault, [marker.id])

      assert folders == ["Docs"]
    end

    test "scans the vault once for the whole batch, not once per marker", %{
      user: user,
      vault: vault
    } do
      # Each folder cascade used to re-fetch and re-decrypt EVERY live row
      # in the vault per marker id — a 10-folder batch in a 10k-note vault
      # meant 10 full-vault decrypt passes inside one transaction.
      cost = fn prefix, notes_each ->
        ids =
          for i <- 1..3 do
            {:ok, folder} = Notes.create_folder_marker(user, vault, "#{prefix}#{i}")

            for n <- 1..notes_each do
              path = "#{prefix}#{i}/n#{n}.md"
              {:ok, _} = Notes.upsert_note(user, vault, %{path: path}, actor: "api")
            end

            folder.id
          end

        deleted = 3 * notes_each

        {result, queries} =
          with_notes_query_count(fn -> Notes.batch_delete_folders(user, vault, ids) end)

        assert {:ok, %{deleted: ^deleted}} = result
        queries
      end

      # 3 fixed statements for the batch, and one UPDATE per note. The
      # per-marker shape adds 2 fixed ones per further folder.
      small = cost.("S", 1)
      large = cost.("L", 5)
      assert small == 3 + 3

      # Today's cost, not the goal: a tombstone must store the path its live
      # note does not, and each is written on its own. The follow-up is
      # "Folder delete runs two statements per note on prod's schema"
      # (Engram#3288); it makes the two sizes cost the same.
      assert large - small == 3 * (5 - 1)
    end

    test "a folder delete costs two statements per note (Engram#3288)", %{
      user: user,
      vault: vault
    } do
      notes = 20

      for n <- 1..notes do
        {:ok, _} = Notes.upsert_note(user, vault, %{path: "Big/n#{n}.md"}, actor: "api")
      end

      {result, queries} =
        Engram.QueryRecorder.record(fn ->
          Engram.Folders.delete(user, vault, "Big", recursive: true)
        end)

      assert {:ok, %{notes: ^notes}} = result

      # Statements that ran at least once per note. Not the total of two
      # sizes: the `:note_split` cache is node-wide and lives 60 s, so either
      # run can pay one more read (`DataCase.clear_request_caches/0`).
      me = self()

      per_note =
        queries
        |> Enum.filter(&(&1.pid == me))
        |> Enum.frequencies_by(& &1.sql)
        |> Enum.filter(fn {_sql, runs} -> runs >= notes end)

      # Pinned at today's cost; the fix empties this list.
      assert [{_, ^notes}, {_, ^notes}] = per_note
    end
  end

  describe "batch_move_folders/3" do
    test "moves each folder into target folder, single transaction",
         %{user: user, vault: vault} do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Parent")
      {:ok, m1} = Notes.create_folder_marker(user, vault, "A")
      {:ok, m2} = Notes.create_folder_marker(user, vault, "B")

      {:ok, _} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")

      assert {:ok, %{moved: 2}} =
               Notes.batch_move_folders(user, vault, [m1.id, m2.id], target_marker.id)

      assert {:ok, %{path: "Parent/A/a.md"}} =
               Notes.get_note(user, vault, "Parent/A/a.md")

      {:ok, folders} = Notes.list_folders_with_counts(user, vault)
      names = Enum.map(folders, & &1.folder)
      assert "Parent/A" in names
      assert "Parent/B" in names
      refute "A" in names
      refute "B" in names
    end

    test "moves a folder into a derived target by PATH (no marker)", %{
      user: user,
      vault: vault
    } do
      {:ok, m1} = Notes.create_folder_marker(user, vault, "A")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")

      # "Derived" has no marker — the folder still moves into it by path.
      assert {:ok, %{moved: 1}} =
               Notes.batch_move_folders(user, vault, [m1.id], {:path, "Derived"})

      assert {:ok, %{path: "Derived/A/a.md"}} = Notes.get_note(user, vault, "Derived/A/a.md")
    end

    test "rolls back on conflict (target already has a same-named child)",
         %{user: user, vault: vault} do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Parent")
      {:ok, _conflict} = Notes.create_folder_marker(user, vault, "Parent/A")

      {:ok, m1} = Notes.create_folder_marker(user, vault, "A")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")

      assert {:error, {:conflict, mid}} =
               Notes.batch_move_folders(user, vault, [m1.id], target_marker.id)

      assert mid == m1.id

      # Atomicity: A/a.md still readable at original path.
      assert {:ok, %{path: "A/a.md"}} = Notes.get_note(user, vault, "A/a.md")
    end

    test "rolls back on cross-vault id", %{
      user: user,
      vault: vault,
      other_user: other_user,
      other_vault: other_vault
    } do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Parent")
      {:ok, m1} = Notes.create_folder_marker(user, vault, "A")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")

      {:ok, foreign_marker} =
        Notes.create_folder_marker(other_user, other_vault, "Foreign")

      assert {:error, {:not_found, fid}} =
               Notes.batch_move_folders(user, vault, [m1.id, foreign_marker.id], target_marker.id)

      assert fid == foreign_marker.id

      # Atomicity: m1's prior move rolled back.
      assert {:ok, %{path: "A/a.md"}} = Notes.get_note(user, vault, "A/a.md")
    end

    # A cycle in a LATER marker must not leave earlier ones moved. This batch
    # can no longer be wrapped in one transaction — each folder's cascade claims
    # its paths in the CRDT authority first, and a claim cannot be rolled back,
    # so a batch-wide transaction would revert rows while the claims stood and
    # the next projection run would re-apply the moves the API rejected. The
    # guarantee is preserved instead by pre-flighting every marker.
    test "a cycle in a later marker moves nothing", %{user: user, vault: vault} do
      {:ok, target} = Notes.create_folder_marker(user, vault, "Parent")
      {:ok, m1} = Notes.create_folder_marker(user, vault, "A")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")

      # Moving "Parent" into "Parent" is the cycle; it sits AFTER a marker that
      # would otherwise move successfully.
      assert {:error, {:cycle, cycle_id}} =
               Notes.batch_move_folders(user, vault, [m1.id, target.id], target.id)

      assert cycle_id == target.id

      assert {:ok, %{path: "A/a.md"}} = Notes.get_note(user, vault, "A/a.md"),
             "an earlier folder moved before a later one was rejected"
    end

    test "rolls back when target folder marker is missing", %{user: user, vault: vault} do
      {:ok, m1} = Notes.create_folder_marker(user, vault, "A")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")
      missing_id = Ecto.UUID.generate()

      assert {:error, {:not_found, ^missing_id}} =
               Notes.batch_move_folders(user, vault, [m1.id], missing_id)

      assert {:ok, %{path: "A/a.md"}} = Notes.get_note(user, vault, "A/a.md")
    end

    test "empty list → {:ok, %{moved: 0}}", %{user: user, vault: vault} do
      {:ok, target_marker} = Notes.create_folder_marker(user, vault, "Parent")
      assert {:ok, %{moved: 0}} = Notes.batch_move_folders(user, vault, [], target_marker.id)
    end

    test "moves a nested folder to the vault root via the \"root\" sentinel", %{
      user: user,
      vault: vault
    } do
      {:ok, _parent} = Notes.create_folder_marker(user, vault, "A")
      {:ok, child} = Notes.create_folder_marker(user, vault, "A/B")
      {:ok, note} = Notes.upsert_note(user, vault, %{path: "A/B/x.md"}, actor: "api")

      assert {:ok, %{moved: 1}} = Notes.batch_move_folders(user, vault, [child.id], "root")

      {:ok, moved} = Notes.get_note_by_id(user, vault, note.id)
      assert moved.path == "B/x.md"
    end

    test "batch_move_folders reports {old, new} folder pairs", %{user: user, vault: vault} do
      {:ok, src} = Notes.create_folder_marker(user, vault, "Docs")
      {:ok, _dst} = Notes.create_folder_marker(user, vault, "Archive")

      assert {:ok, %{moved: 1, pairs: pairs}} =
               Notes.batch_move_folders(user, vault, [src.id], {:path, "Archive"})

      assert pairs == [{"Docs", "Archive/Docs"}]
    end

    test "moving a parent and its child in one batch tracks the child's post-move path", %{
      user: user,
      vault: vault
    } do
      # After "A" moves under Parent, its subtree (incl. the "A/B" marker and
      # its note) lives at "Parent/A/..." — the second move must operate on
      # THAT state, not the pre-batch snapshot, ending with "A/B" extracted to
      # "Parent/B".
      {:ok, _target} = Notes.create_folder_marker(user, vault, "Parent")
      {:ok, a} = Notes.create_folder_marker(user, vault, "A")
      {:ok, ab} = Notes.create_folder_marker(user, vault, "A/B")
      {:ok, na} = Notes.upsert_note(user, vault, %{path: "A/a.md"}, actor: "api")
      {:ok, nb} = Notes.upsert_note(user, vault, %{path: "A/B/b.md"}, actor: "api")

      assert {:ok, %{moved: 2, pairs: pairs}} =
               Notes.batch_move_folders(user, vault, [a.id, ab.id], {:path, "Parent"})

      assert pairs == [{"A", "Parent/A"}, {"Parent/A/B", "Parent/B"}]

      {:ok, moved_a} = Notes.get_note_by_id(user, vault, na.id)
      assert moved_a.path == "Parent/A/a.md"

      {:ok, moved_b} = Notes.get_note_by_id(user, vault, nb.id)
      assert moved_b.path == "Parent/B/b.md"
    end

    test "scans the vault once for the whole batch, not once per marker", %{
      user: user,
      vault: vault
    } do
      # Same N+1 class as batch_delete_folders above: each marker's
      # rename_folder cascade used to re-fetch + re-decrypt EVERY live row in
      # the vault (fetch_decrypted_live_rows per marker id).
      {:ok, target} = Notes.create_folder_marker(user, vault, "Parent")
      {:ok, m1} = Notes.create_folder_marker(user, vault, "F1")
      {:ok, m2} = Notes.create_folder_marker(user, vault, "F2")
      {:ok, m3} = Notes.create_folder_marker(user, vault, "F3")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "F1/a.md"}, actor: "api")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "F2/b.md"}, actor: "api")
      {:ok, _} = Notes.upsert_note(user, vault, %{path: "F3/c.md"}, actor: "api")

      {result, scans} =
        with_vault_scan_count(fn ->
          Notes.batch_move_folders(user, vault, [m1.id, m2.id, m3.id], target.id)
        end)

      assert {:ok, %{moved: 3}} = result

      assert scans == 1,
             "expected ONE shared full-vault scan for the whole batch, saw #{scans}"
    end
  end

  # Counts Repo queries against the notes table emitted while `fun` runs,
  # scoped to this test's pid (same shape as billing_test's helper).
  defp with_notes_query_count(fun) do
    count_notes_queries(fun, fn _sql -> true end)
  end

  # Counts only FULL-VAULT scans: a SELECT over live rows with no id /
  # folder_hmac / path_hmac narrowing, or the cascade's one pass over the
  # vault, grouped by folder_hmac (fetch_decrypted_live_rows/3). Marker
  # lookups, conflict checks, content-by-id fetches and the cascade's fetch
  # of the matching folders' rows don't match, so the count pins exactly the
  # O(vault) N+1 the shared-scan restructure removed.
  defp with_vault_scan_count(fun) do
    count_notes_queries(fun, fn sql ->
      where_clause = sql |> String.split(" WHERE ", parts: 2) |> Enum.at(1, "")
      grouped? = where_clause =~ ~s(GROUP BY n0."folder_hmac")

      String.starts_with?(sql, "SELECT") and where_clause =~ ~s("deleted_at" IS NULL) and
        not (where_clause =~ ~s("id")) and (grouped? or not (where_clause =~ "folder_hmac")) and
        not (where_clause =~ "path_hmac")
    end)
  end

  defp count_notes_queries(fun, matcher) do
    test_pid = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:engram, :repo, :query],
      fn _event, _measurements, %{source: src} = meta, _config ->
        if src == "notes" and self() == test_pid and matcher.(meta[:query] || "") do
          Agent.update(counter, &(&1 + 1))
        end
      end,
      nil
    )

    try do
      result = fun.()
      {result, Agent.get(counter, & &1)}
    after
      :telemetry.detach(handler_id)
      Agent.stop(counter)
    end
  end

  defp flush_commits(acc \\ []) do
    receive do
      {:commit, _} = m -> flush_commits([m | acc])
      :note_write = m -> flush_commits([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end

defmodule Engram.NotesBatchSetBasedTest do
  @moduledoc """
  Set-based batch semantics (#863): one shared seq per delete batch (the
  per-id next_seq! held the vault row lock as a serialization point for the
  whole tenant), and NO broadcasts for batches that fail — the per-id
  composition leaked note_changed events for rolled-back work (documented
  caveat in the old moduledoc; this is the promised fix).
  """
  # async: false: one test arms the global interleave hook.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Notes

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  test "batch delete stamps ONE shared seq across all tombstones", %{
    user: user,
    vault: vault
  } do
    {:ok, n1} =
      Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "# A"}, actor: "api")

    {:ok, n2} =
      Notes.upsert_note(user, vault, %{"path" => "b.md", "content" => "# B"}, actor: "api")

    {:ok, n3} =
      Notes.upsert_note(user, vault, %{"path" => "c.md", "content" => "# C"}, actor: "api")

    assert {:ok, %{deleted: 3}} = Notes.batch_delete_notes(user, vault, [n1.id, n2.id, n3.id])

    seqs = for id <- [n1.id, n2.id, n3.id], do: Engram.Fixtures.raw_note_row!(user, id).seq
    assert [_] = Enum.uniq(seqs)
    assert hd(seqs) > n3.seq
  end

  test "failed batch delete emits NO delete broadcasts", %{user: user, vault: vault} do
    {:ok, n1} =
      Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "# A"}, actor: "api")

    EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

    assert {:error, {:not_found, _}} =
             Notes.batch_delete_notes(user, vault, [n1.id, Ecto.UUID.generate()])

    refute_receive %Phoenix.Socket.Broadcast{event: "note_changed"}, 100

    # And nothing was deleted.
    assert {:ok, _} = Notes.get_note_by_id(user, vault, n1.id)
  end

  test "successful batch delete still broadcasts one delete per note", %{
    user: user,
    vault: vault
  } do
    {:ok, n1} =
      Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "# A"}, actor: "api")

    {:ok, n2} =
      Notes.upsert_note(user, vault, %{"path" => "b.md", "content" => "# B"}, actor: "api")

    EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

    assert {:ok, %{deleted: 2}} = Notes.batch_delete_notes(user, vault, [n1.id, n2.id])

    assert_receive %Phoenix.Socket.Broadcast{event: "note_changed", payload: p1}
    assert_receive %Phoenix.Socket.Broadcast{event: "note_changed", payload: p2}
    assert Enum.sort([p1["path"], p2["path"]]) == ["a.md", "b.md"]
    assert p1["event_type"] == "delete"
  end

  test "batch delete decrements the notes meter by the batch size", %{
    user: user,
    vault: vault
  } do
    {:ok, n1} =
      Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "# A"}, actor: "api")

    {:ok, n2} =
      Notes.upsert_note(user, vault, %{"path" => "b.md", "content" => "# B"}, actor: "api")

    before = Engram.UsageMeters.notes_count(user.id)

    assert {:ok, %{deleted: 2}} = Notes.batch_delete_notes(user, vault, [n1.id, n2.id])
    assert Engram.UsageMeters.notes_count(user.id) == before - 2
  end

  # A batch that rolls back after its renames ran must announce none of them
  # (the rename broadcasts wait for the batch's own commit).
  test "a batch move that rolls back broadcasts nothing", %{user: user, vault: vault} do
    {:ok, n1} =
      Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "# A"}, actor: "api")

    {:ok, n2} =
      Notes.upsert_note(user, vault, %{"path" => "b.md", "content" => "# B"}, actor: "api")

    EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

    Application.put_env(:engram, :checkpoint_interleave_hook, fn
      :batch_move_applied -> raise "late failure"
      _ -> :ok
    end)

    try do
      assert_raise RuntimeError, "late failure", fn ->
        Notes.batch_move_notes(user, vault, [n1.id, n2.id], {:path, "Z"})
      end
    after
      Application.delete_env(:engram, :checkpoint_interleave_hook)
    end

    refute_receive %Phoenix.Socket.Broadcast{event: "note_changed"}, 300
    assert {:ok, %{path: "a.md"}} = Notes.get_note_by_id(user, vault, n1.id)

    # The claim is undone with the rows: projection must not move the notes
    # later for a batch that answered an error.
    {:ok, doc} = Engram.Notes.CrdtIndexPersistence.load_doc(user, vault.id)
    entries = doc |> Yex.Doc.get_map(Engram.Notes.CrdtIndexDoc.map_name()) |> Yex.Map.to_map()
    refute Map.has_key?(entries, "Z/a.md"), inspect(entries)
    assert entries["a.md"]["note_id"] == n1.id

    :ok = perform_job(Engram.Workers.ProjectVaultIndex, %{user_id: user.id, vault_id: vault.id})
    assert {:ok, %{path: "a.md"}} = Notes.get_note_by_id(user, vault, n1.id)
  end

  # The common failure is not a raise: a row refused mid-batch (here, deleted
  # after the claim) rolls the rows back and returns an error. Its claim must
  # be undone too, or projection moves the rest of the batch later.
  test "a batch move refused mid-batch undoes its claim", %{user: user, vault: vault} do
    {:ok, n1} = Notes.upsert_note(user, vault, %{"path" => "a.md"}, actor: "api")
    {:ok, n2} = Notes.upsert_note(user, vault, %{"path" => "b.md"}, actor: "api")

    Application.put_env(:engram, :checkpoint_interleave_hook, fn
      :batch_move_claimed ->
        Engram.Fixtures.trash_notes!(n2.id)

      _ ->
        :ok
    end)

    try do
      assert {:error, _} = Notes.batch_move_notes(user, vault, [n1.id, n2.id], {:path, "Z"})
    after
      Application.delete_env(:engram, :checkpoint_interleave_hook)
    end

    {:ok, doc} = Engram.Notes.CrdtIndexPersistence.load_doc(user, vault.id)
    entries = doc |> Yex.Doc.get_map(Engram.Notes.CrdtIndexDoc.map_name()) |> Yex.Map.to_map()
    refute Map.has_key?(entries, "Z/a.md"), inspect(entries)

    :ok = perform_job(Engram.Workers.ProjectVaultIndex, %{user_id: user.id, vault_id: vault.id})
    assert {:ok, %{path: "a.md"}} = Notes.get_note_by_id(user, vault, n1.id)
  end

  test "batch move resolves every id in one query, not one per id", %{user: user, vault: vault} do
    notes =
      for i <- 1..3 do
        {:ok, n} = Notes.upsert_note(user, vault, %{"path" => "m#{i}.md"}, actor: "api")
        n
      end

    test = self()
    handler = {__MODULE__, :resolve_count}

    :telemetry.attach(
      handler,
      [:engram, :repo, :query],
      fn _, _, %{query: q, source: src}, _ ->
        # fetch_note_by_id's single-id lookup: `WHERE ... n0."id" = $k`, with
        # no path_hmac in the WHERE (rename_note's own lookup pins both).
        where = q |> String.split(" WHERE ", parts: 2) |> Enum.at(1, "")

        if self() == test and src == "notes" and String.starts_with?(q, "SELECT") and
             where =~ ~r/n0\."id" = \$\d/ and where =~ "'note'" and
             not (where =~ "path_hmac") do
          send(test, {:single_id_select, q})
        end
      end,
      nil
    )

    try do
      assert {:ok, %{moved: 3}} =
               Notes.batch_move_notes(user, vault, Enum.map(notes, & &1.id), {:path, "Q"})
    after
      :telemetry.detach(handler)
    end

    refute_received {:single_id_select, _}
  end

  describe "batch size limits (context boundary)" do
    # Rows may share one timestamp: the seq feed orders by (seq, id), so
    # same-stamp runs are harmless (the distinct-stamp invariant died with
    # the legacy `updated_at >= since` feed, retired in #1215).
    # One request is one transaction under the vault lock, so its size is
    # capped (Engram.Batch.batch_request_max/0); the e2e harness chunks to 500.
    test "batch_delete_notes refuses 501 ids and deletes nothing", %{user: user, vault: vault} do
      ids = Engram.Fixtures.insert_built!(build_list(501, :note, user: user, vault: vault))

      assert {:error, :batch_too_large} = Notes.batch_delete_notes(user, vault, ids)
      assert is_nil(Engram.Fixtures.raw_note_row!(user, hd(ids)).deleted_at)
      assert {:ok, %{deleted: 500}} = Notes.batch_delete_notes(user, vault, Enum.take(ids, 500))
    end

    test "batch_move_notes refuses 501 ids", %{user: user, vault: vault} do
      ids = for _ <- 1..501, do: Ecto.UUID.generate()
      assert {:error, :batch_too_large} = Notes.batch_move_notes(user, vault, ids, {:path, "X"})
    end

    test "rename_folder handles >500-row cascades (rows + tombstones)", %{
      user: user,
      vault: vault
    } do
      entries = for i <- 1..501, do: %{path: "BigStamp/n#{i}.md", content: "x"}
      Engram.Fixtures.insert_notes!(user, vault, entries)

      {:ok, _marker} = Notes.create_folder_marker(user, vault, "BigStamp")

      assert {:ok, _} = Notes.rename_folder(user, vault, "BigStamp", "BigStampMoved")

      # Every note row in the vault was touched by the cascade:
      # 501 renamed rows + 501 tombstones. A folder is no notes row.
      {:ok, ids} =
        Repo.with_tenant(user.id, fn ->
          import Ecto.Query

          Repo.all(from(n in Engram.Notes.Note, where: n.vault_id == ^vault.id, select: n.id))
        end)

      assert length(ids) == 1002
    end
  end
end
