defmodule Engram.Workers.ExtractNoteLinksTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query

  alias Engram.{Crypto, Links, Notes, Repo}
  alias Engram.Notes.{CrdtBridge, CrdtCheckpoint}
  alias Engram.Workers.{ExtractNoteLinks, RewriteNoteLinks}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  test "extracts edges from current note content", %{user: user, vault: vault} do
    {:ok, target} =
      Notes.upsert_note(user, vault, %{"path" => "Target.md", "content" => "# t"}, actor: "api")

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "S.md", "content" => "see [[Target]]"},
        actor: "api"
      )

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: note.id})

    assert [%{target_text: "Target", target_note_id: tid, dangling: false}] =
             Links.links_for_note(user, note.id)

    assert tid == target.id
  end

  # `[[Gamma\|G]]` is how a table cell writes an aliased link. It stored
  # `Gamma\`, which resolved to nothing (MCP listed it as unresolved).
  test "a table-escaped alias resolves to its note", %{user: user, vault: vault} do
    {:ok, gamma} =
      Notes.upsert_note(user, vault, %{"path" => "Gamma.md", "content" => "# g"}, actor: "api")

    content = "| a | b |\n|---|---|\n| [[Gamma\\|G]] | x |\n"

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "T.md", "content" => content}, actor: "api")

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: note.id})

    assert [%{target_text: "Gamma", alias: "G", target_note_id: id, dangling: false}] =
             Links.links_for_note(user, note.id)

    assert id == gamma.id
  end

  test "a note emptied to \"\" clears its stale edges (:no_chunks class)",
       %{user: user, vault: vault} do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "S.md", "content" => "see [[X]]"}, actor: "api")

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: note.id})
    assert [_] = Links.links_for_note(user, note.id)

    {:ok, _} = Notes.upsert_note(user, vault, %{"path" => "S.md", "content" => ""}, actor: "api")
    assert :ok = perform_job(ExtractNoteLinks, %{note_id: note.id})
    assert [] == Links.links_for_note(user, note.id)
  end

  test "reads the note row once: the fetch carries the tail", %{user: user, vault: vault} do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "One.md", "content" => "see [[Z]]"},
        actor: "api"
      )

    {result, qs} =
      Engram.QueryRecorder.record(fn ->
        perform_job(ExtractNoteLinks, %{note_id: note.id, user_id: user.id})
      end)

    assert result == :ok

    by_id = Enum.filter(qs, &(&1.source == "notes" and &1.sql =~ ~s{n0."id" = $1}))
    assert length(by_id) == 1, Engram.QueryRecorder.format(qs)
    assert [_] = Links.links_for_note(user, note.id)
  end

  describe "reads one copy of the note" do
    # Envelope sealed under the wrong AAD: decrypts as an error, so any read
    # of the column it lands in fails the job.
    defp unreadable(user) do
      {:ok, dek} = Crypto.get_dek(user)
      Engram.Crypto.Envelope.encrypt("junk", dek, "wrong-aad")
    end

    defp put_body!(user, note_id, values),
      do:
        {:ok, _} =
          Repo.with_tenant(user.id, fn -> Engram.Fixtures.write_note_body!(note_id, values) end)

    # A real tail row whose update changes nothing: the text with and without
    # it is the same.
    defp append_noop_tail!(user, vault, note_id) do
      {:ok, %{state: update}} = CrdtBridge.merge_plaintext(nil, "")
      {:ok, dek} = Crypto.get_dek(user)
      aad = Crypto.aad_for_row(:notes, :crdt_state, note_id)
      {ct, nonce} = Engram.Crypto.Envelope.encrypt(update, dek, aad)

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Repo.insert!(%Engram.Notes.CrdtUpdateLog{
            note_id: note_id,
            user_id: user.id,
            vault_id: vault.id,
            update_ciphertext: ct,
            update_nonce: nonce,
            inserted_at: DateTime.utc_now()
          })
        end)
    end

    defp extract!(user, note_id) do
      assert :ok = perform_job(ExtractNoteLinks, %{note_id: note_id, user_id: user.id})
      user |> Links.links_for_note(note_id) |> Enum.map(& &1.target_text) |> Enum.sort()
    end

    setup %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "One.md", "content" => "[[A]] and [[B]]"},
          actor: "api"
        )

      %{note: note}
    end

    test "the same links with and without a tail", %{user: user, vault: vault, note: note} do
      without = extract!(user, note.id)
      append_noop_tail!(user, vault, note.id)
      assert extract!(user, note.id) == without
      assert without == ["A", "B"]
    end

    # An empty tail: the stored body IS the doc's text, so the state is never
    # decrypted or rebuilt. An unreadable state proves it is not read.
    test "an empty tail never reads the CRDT state", %{user: user, note: note} do
      {ct, nonce} = unreadable(user)
      put_body!(user, note.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
      assert extract!(user, note.id) == ["A", "B"]
    end

    # A tail: the doc is the text, so the stored body is never decrypted.
    test "a tail never reads the stored body", %{user: user, vault: vault, note: note} do
      {ct, nonce} = unreadable(user)
      put_body!(user, note.id, content_ciphertext: ct, content_nonce: nonce)
      append_noop_tail!(user, vault, note.id)
      assert extract!(user, note.id) == ["A", "B"]
    end

    # A row with no CRDT state (pre-CRDT, or wiped): its body is the text and
    # must be decrypted, never read as "" (which would drop every link).
    test "a row with no CRDT state keeps its links", %{user: user, note: note} do
      put_body!(user, note.id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
      assert extract!(user, note.id) == ["A", "B"]
    end
  end

  test "missing note discards", %{user: _user} do
    assert {:discard, _} = perform_job(ExtractNoteLinks, %{note_id: Ecto.UUID.generate()})
  end

  test "soft-deleted note discards", %{user: user, vault: vault} do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "D.md", "content" => "x [[Y]]"}, actor: "api")

    :ok = Notes.delete_note(user, vault, "D.md")
    assert {:discard, _} = perform_job(ExtractNoteLinks, %{note_id: note.id})
  end

  test "new_debounced dedups per note over available/scheduled", %{user: user, vault: vault} do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "S.md", "content" => "a"}, actor: "api")

    {:ok, _} = Oban.insert(ExtractNoteLinks.new_debounced(note.id, user.id))
    {:ok, _} = Oban.insert(ExtractNoteLinks.new_debounced(note.id, user.id))

    assert [job] = all_enqueued(worker: ExtractNoteLinks)
    assert job.args["note_id"] == note.id
    # Leading-edge: ~2s out, never immediate.
    assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt
  end

  describe "wiring" do
    # A content write queues one NoteCommitted (R6 outbox); it enqueues this.
    defp dispatch, do: Engram.Test.NoteCommittedDispatch.run()

    test "REST upsert enqueues extraction on content change, not on no-op",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "W.md", "content" => "v1"}, actor: "api")

      dispatch()
      assert [%{args: %{"note_id" => id}}] = all_enqueued(worker: ExtractNoteLinks)
      assert id == note.id

      Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.ExtractNoteLinks"))

      # Idempotent re-push of identical content: no version/seq persisted → no job.
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "W.md", "content" => "v1"}, actor: "api")

      dispatch()
      assert [] == all_enqueued(worker: ExtractNoteLinks)
    end

    test "CRDT checkpoint content change enqueues extraction",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "C.md", "content" => "old"}, actor: "api")

      dispatch()
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.ExtractNoteLinks"))

      {:ok, raw_note} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note!(note.id) end)
      {:ok, raw_state} = Crypto.decrypt_crdt_state(raw_note, user)
      {:ok, doc} = CrdtBridge.doc_from_state(raw_state)

      :ok =
        CrdtBridge.diff_into_text(
          Yex.Doc.get_text(doc, CrdtBridge.text_name()),
          "new [[Linked]]"
        )

      :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, doc)

      # Through the checkpoint's one dispatcher job.
      assert [job] = all_enqueued(worker: Engram.Workers.NoteCommitted)
      :ok = perform_job(Engram.Workers.NoteCommitted, job.args)

      assert [%{args: %{"note_id" => id}}] = all_enqueued(worker: ExtractNoteLinks)
      assert id == note.id
    end

    test "REST moved leg (rename resurrect) enqueues extraction, with or without a content change",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "M1.md", "content" => "before"}, actor: "api")

      dispatch()

      :ok = Notes.delete_note(user, vault, "M1.md")
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.ExtractNoteLinks"))

      # Id-keyed rename resurrect (upsert_pathless -> move_note) with DIFFERENT
      # content: hash changes, job enqueued.
      assert {:ok, moved} =
               Notes.upsert_note(
                 user,
                 vault,
                 %{
                   "id" => note.id,
                   "path" => "M2.md",
                   "content" => "after"
                 },
                 actor: "api"
               )

      dispatch()
      assert [%{args: %{"note_id" => id}}] = all_enqueued(worker: ExtractNoteLinks)
      assert id == moved.id

      Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.ExtractNoteLinks"))
      :ok = Notes.delete_note(user, vault, "M2.md")
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.ExtractNoteLinks"))

      # Same rename resurrect shape, SAME content as the tombstoned note: the
      # delete dropped its index, so the revival queues its jobs anyway (R6,
      # review H1: before, only the reconcile sweep found it).
      assert {:ok, _} =
               Notes.upsert_note(
                 user,
                 vault,
                 %{
                   "id" => note.id,
                   "path" => "M3.md",
                   "content" => "after"
                 },
                 actor: "api"
               )

      dispatch()
      assert [%{args: %{"note_id" => ^id}}] = all_enqueued(worker: ExtractNoteLinks)
    end
  end

  describe "bind-time rename repair (lever 2)" do
    import Ecto.Query

    defp clear_jobs!(worker) do
      Repo.delete_all(from(j in Oban.Job, where: j.worker == ^worker))
    end

    test "late dangling edge re-enqueues the rename's rewrite as an immediate sweep",
         %{user: user, vault: vault} do
      {:ok, _note} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# t"}, actor: "api")

      {:ok, renamed} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")
      # The rename's own chain "already ran": leave its job ROW (the repair
      # evidence) but no pending sweep, simulating rename+60s having passed.
      [rename_job] = all_enqueued(worker: RewriteNoteLinks)
      clear_jobs!("Engram.Workers.RewriteNoteLinks")
      {:ok, _} = Oban.insert(RewriteNoteLinks.new(rename_job.args))
      # Park the evidence row out of available state so drain-style helpers
      # can't run it; the repair query matches any state within the window.
      Repo.update_all(
        from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
        set: [state: "completed", completed_at: DateTime.utc_now()]
      )

      # Offline device's note arrives NOW, still referencing the old name.
      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[Old]]"},
          actor: "api"
        )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})

      assert [repair] =
               all_enqueued(worker: RewriteNoteLinks)

      assert repair.args["sweep"] == true
      assert repair.args["cursor"] == "00000000-0000-0000-0000-000000000000"
      assert repair.args["target_id"] == renamed.id
      assert repair.args["old_basename_hmac"] == rename_job.args["old_basename_hmac"]
    end

    test "repair converges: performing the repair rewrites the source and a re-extract enqueues nothing (loop-breaker)",
         %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# t"}, actor: "api")

      # Written before the rename, indexed after it.
      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[Old]]"},
          actor: "api"
        )

      {:ok, _renamed} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")
      [rename_job] = all_enqueued(worker: RewriteNoteLinks)
      clear_jobs!("Engram.Workers.RewriteNoteLinks")
      {:ok, _} = Oban.insert(RewriteNoteLinks.new(rename_job.args))

      Repo.update_all(
        from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
        set: [state: "completed", completed_at: DateTime.utc_now()]
      )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})
      [repair] = all_enqueued(worker: RewriteNoteLinks)

      # Run the repair chain: the source note's text gets rewritten [[Old]]→[[Fresh]].
      assert :ok = perform_job(RewriteNoteLinks, repair.args)
      clear_jobs!("Engram.Workers.RewriteNoteLinks")

      # Re-extraction (as the rewrite's own persistence hooks would trigger):
      # edges now carry the NEW basename hmac → no prior-job match → NO repair.
      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})
      assert [] == all_enqueued(worker: RewriteNoteLinks)
      assert [%{dangling: false}] = Links.links_for_note(user, late.id)
    end

    test "a note that arrives after the rename keeps the old name as typed", %{
      user: user,
      vault: vault
    } do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# t"}, actor: "api")

      {:ok, _renamed} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")

      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[Old]]"},
          actor: "api"
        )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})
      repair = Enum.find(all_enqueued(worker: RewriteNoteLinks), & &1.args["sweep"])
      assert :ok = perform_job(RewriteNoteLinks, repair.args)

      assert [%{dangling: true}] = Links.links_for_note(user, late.id)
    end

    test "repair dedups against the rename's still-pending sweep",
         %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# t"}, actor: "api")

      {:ok, _} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")
      # Keep the rename's enqueued job AS the pending work (scheduled/available).
      assert [_pending] = all_enqueued(worker: RewriteNoteLinks)

      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[Old]]"},
          actor: "api"
        )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})

      # Still exactly one job: the repair insert deduped via unique keys
      # [target_id, old_basename_hmac] over available/scheduled.
      assert [_only] = all_enqueued(worker: RewriteNoteLinks)
    end

    test "many danglers: one oban_jobs lookup per evidence shape, newest per hmac wins",
         %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "OldA.md", "content" => "# a"}, actor: "api")

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "OldB.md", "content" => "# b"}, actor: "api")

      {:ok, a2} = Notes.rename_note(user, vault, "OldA.md", "FreshA.md")
      {:ok, b2} = Notes.rename_note(user, vault, "OldB.md", "FreshB.md")
      jobs = all_enqueued(worker: RewriteNoteLinks)
      job_a = Enum.find(jobs, &(&1.args["target_id"] == a2.id))
      clear_jobs!("Engram.Workers.RewriteNoteLinks")
      Enum.each(jobs, &Oban.insert!(RewriteNoteLinks.new(&1.args)))

      # An OLDER evidence row for OldA's hmac pointing elsewhere: must lose.
      stale = Map.put(job_a.args, "target_id", Ecto.UUID.generate())
      %{id: stale_id} = Oban.insert!(RewriteNoteLinks.new(stale))

      Repo.update_all(
        from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
        set: [state: "completed", completed_at: DateTime.utc_now()]
      )

      Repo.update_all(from(j in Oban.Job, where: j.id == ^stale_id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -100, :second)]
      )

      {:ok, late} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Late.md",
            "content" => "[[OldA]] [[OldB]] [[Nope1]] [[Nope2]] [[Nope3]]"
          },
          actor: "api"
        )

      lookups =
        Engram.TenantQueryCounter.count_matching_queries(
          fn -> assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id}) end,
          &(&1 =~ "oban_jobs" and &1 =~ "->> 'old_basename_hmac'")
        )

      # One lookup per evidence shape (per-note rows, folder chains), never
      # one per dangler.
      assert length(lookups) == 2

      repairs = all_enqueued(worker: RewriteNoteLinks)
      assert Enum.sort(Enum.map(repairs, & &1.args["target_id"])) == Enum.sort([a2.id, b2.id])
      assert Enum.all?(repairs, &(&1.args["sweep"] == true))
    end

    test "dangling edge with NO recent rename enqueues nothing",
         %{user: user, vault: vault} do
      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "L.md", "content" => "see [[NeverExisted]]"},
          actor: "api"
        )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})
      assert [] == all_enqueued(worker: RewriteNoteLinks)
    end

    test "rename evidence for a name that RESOLVES (a new note took it) is not repaired",
         %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# t"}, actor: "api")

      {:ok, _renamed} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")
      [rename_job] = all_enqueued(worker: RewriteNoteLinks)
      clear_jobs!("Engram.Workers.RewriteNoteLinks")
      {:ok, _} = Oban.insert(RewriteNoteLinks.new(rename_job.args))

      Repo.update_all(
        from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
        set: [state: "completed", completed_at: DateTime.utc_now()]
      )

      # A new note takes the old name, so [[Old]] is no dangler: the
      # evidence matches its basename but there is nothing to repair.
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# new"}, actor: "api")

      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[Old]]"},
          actor: "api"
        )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})
      assert [] == all_enqueued(worker: RewriteNoteLinks)
      assert [%{dangling: false}] = Links.links_for_note(user, late.id)
    end

    test "rename evidence OLDER than the 10-minute repair window is not repaired",
         %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# t"}, actor: "api")

      {:ok, _renamed} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")
      [rename_job] = all_enqueued(worker: RewriteNoteLinks)
      clear_jobs!("Engram.Workers.RewriteNoteLinks")
      {:ok, _} = Oban.insert(RewriteNoteLinks.new(rename_job.args))

      # Evidence row is real (completed) but backdated past the 600s window —
      # this is a stale rename, not a recent one; the +60s sweep already had
      # its shot, and re-running it now would be an unbounded resurrection of
      # arbitrarily old renames, not the late-index race lever 2 targets.
      Repo.update_all(
        from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
        set: [
          state: "completed",
          completed_at: DateTime.utc_now(),
          inserted_at: DateTime.add(DateTime.utc_now(), -601, :second)
        ]
      )

      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[Old]]"},
          actor: "api"
        )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})
      assert [] == all_enqueued(worker: RewriteNoteLinks)
    end

    test "CRDT-origin rename (ciphertext args, no tombstone) is repairable — args ride verbatim",
         %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "# t"}, actor: "api")

      {:ok, _} = Notes.genesis_crdt_note(user, vault, note.id, "Fresh.md", origin: "web")
      [crdt_job] = all_enqueued(worker: RewriteNoteLinks)
      assert Map.has_key?(crdt_job.args, "old_path_ciphertext")

      Repo.update_all(
        from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
        set: [state: "completed", completed_at: DateTime.utc_now()]
      )

      {:ok, late} =
        Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[Old]]"},
          actor: "api"
        )

      assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})

      assert [repair] = all_enqueued(worker: RewriteNoteLinks)
      assert repair.args["old_path_ciphertext"] == crdt_job.args["old_path_ciphertext"]
      assert repair.args["sweep"] == true
    end
  end
end
