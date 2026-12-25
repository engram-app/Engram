defmodule Engram.Workers.ReconcileEmbeddingsTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.DataMigrations
  alias Engram.DataMigrations.IndexVersions
  alias Engram.KeywordIndex
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.Note
  alias Engram.Parsers.Markdown
  alias Engram.QueryRecorder
  alias Engram.Vaults
  alias Engram.Workers.{EmbedNote, RebuildStaleNote, ReconcileEmbeddings, RefreshKeywordVectors}

  # The test embedder declares no model, which turns model tracking off; name
  # one so the embed-model sweep is exercised (and current_note/2 stamps it).
  setup do
    DataMigrations.reset_cache()
    Application.put_env(:engram, :embed_model, "test-embed-model")
    on_exit(fn -> Application.delete_env(:engram, :embed_model) end)
  end

  describe "perform/1" do
    test "queues jobs for notes with nil embed_hash" do
      user = insert(:user)
      note = note_for(user, embed_hash: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    test "queues jobs for notes with stale embed_hash" do
      user = insert(:user)

      note =
        note_for(user,
          content_hash: "new_hash",
          embed_hash: "old_hash"
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    # ExtractNoteLinks is the only note_links writer, and its enqueue sits next
    # to EmbedNote's after the write commits. A note this sweep finds is one
    # whose embed enqueue was lost, so its link extraction was most likely
    # lost with it. Re-extracting here is the backstop the embed pipeline used
    # to provide by rewriting links itself.
    test "re-extracts links for every note it re-embeds" do
      user = insert(:user)
      note = note_for(user, content_hash: "new_hash", embed_hash: "old_hash")

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      assert_enqueued(
        worker: Engram.Workers.ExtractNoteLinks,
        args: %{"note_id" => note.id, "user_id" => user.id}
      )
    end

    # #1620 deliberately kept this cron off chunker_version ("never start a
    # mass re-embed"). Reversed 2026-10-04: every index version must reach
    # existing notes automatically (self-hosters run no backfills), and a
    # version-driven re-embed is unmetered maintenance at backfill priority;
    # the embed queue's concurrency bounds the rate. A full rebuild covers keywords too, so the
    # keyword sweep leaves these notes alone.
    test "re-embeds a note whose chunker_version is stale" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      note = current_note(user, chunker_version: nil, keyword_version: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      # RebuildStaleNote, not EmbedNote: a worker the previous release lacks,
      # so a rolling deploy's old nodes cannot run the rebuild metered.
      assert_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})
    end

    # A DEK rotation's text guard requeues a note as an EmbedNote that takes
    # the version-rebuild route itself. A RebuildStaleNote for the same note
    # beside it would make two workers pay Voyage for one rebuild.
    test "a version-stale note with an EmbedNote pending gets no second rebuild job" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      note = current_note(user, chunker_version: nil, keyword_version: nil)
      {:ok, _} = Oban.insert(EmbedNote.new(%{"note_id" => note.id, "user_id" => user.id}))

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      refute_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
    end

    # Once IndexVersions is done, no content-current note is on an old
    # version, so the sweep stops looking for them, except in the daily
    # re-verify (`mode: "reverify"`, its own cron entry).
    test "once IndexVersions is done, a version-stale note is not swept" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      note = current_note(user, chunker_version: nil, keyword_version: nil)
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)

      assert :ok = perform_job(ReconcileEmbeddings, %{}, scheduled_at: tick(~T[03:57:00]))

      refute_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})
    end

    # The re-verify no longer walks every notes window once IndexVersions is
    # done (the 04:02 slow statement, Job Load Audit 2026-11-03): only an open
    # rollout runs the version term. Red before: the re-verify queued it.
    test "once IndexVersions is done, the daily re-verify does not walk for version-stale notes" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      note = current_note(user, chunker_version: nil, keyword_version: nil)
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)

      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify"})

      refute_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
    end

    # A restored trashed vault (IndexVersions skips deleted vaults) or a
    # rollback then roll-forward leaves version-stale notes after the ledger
    # closed. Red on 156c2fd94: nothing re-checked them.
    test "restoring a trashed vault re-checks versions, and the re-check heals it" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      note = current_note(user, chunker_version: nil, keyword_version: nil)
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)
      {:ok, _} = Vaults.delete_vault(user, note.vault_id)

      assert {:ok, _} = Vaults.restore_vault(user, note.vault_id)
      assert_enqueued(worker: ReconcileEmbeddings)

      # The next plain sweep (what the restore kicks) heals it.
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
    end

    # Red on daa914e6d: any restore turned the version term on for the whole
    # fleet, and restores are user-triggerable.
    test "a restore re-checks only that vault's notes" do
      [user, other_user] =
        for _ <- 1..2 do
          u = insert(:user)
          insert(:subscription, user: u, tier: "pro", status: "active")
          u
        end

      note = current_note(user, chunker_version: nil, keyword_version: nil)
      other = current_note(other_user, chunker_version: nil, keyword_version: nil)
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)

      {:ok, _} = ReconcileEmbeddings.version_check(note.vault_id)
      {:ok, _} = ReconcileEmbeddings.version_check(note.vault_id)
      assert length(Cursor.family("reconcile:version_check")) == 1

      {:ok, queries} =
        QueryRecorder.record(fn -> perform_job(ReconcileEmbeddings, %{}) end)

      assert_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
      refute_enqueued(worker: RebuildStaleNote, args: %{"note_id" => other.id})
      assert Cursor.family("reconcile:version_check") == []

      # Red on 671d1bafc: the scoped version term still walked every id window
      # of notes (`"id" = ANY(...)` windows). Now no window read, and the
      # vault-scoped sweep is an index read of notes.
      reconcile = Enum.filter(queries, &(&1.sql =~ "reconcile_eligible"))
      refute Enum.any?(reconcile, &(&1.sql =~ ~r/n\d\."id" = ANY|unnest\(/)), inspect(reconcile)

      [scoped | _] = Enum.filter(reconcile, &(&1.sql =~ ~r/"vault_id" = ANY/))

      {:ok, plan} =
        Repo.transaction(fn ->
          Repo.query!("SET LOCAL enable_seqscan = off")

          Repo.query!("EXPLAIN " <> scoped.sql, scoped.params).rows
          |> List.flatten()
          |> Enum.join("\n")
        end)

      refute plan =~ "Seq Scan on notes", plan
    end

    # The fleet sweep leaves an unchanged budget park to WakeBudgetParked
    # (`notes_reconcile_due_v2`), but a restore's version term must still
    # rebuild one (#2197): its bucket wait does not fix an old index layout.
    # Red with the park filter applied to the restore's vault-scoped sweep.
    test "a restore's version re-check still rebuilds an unchanged budget park" do
      user = insert(:user)

      parked =
        current_note(user,
          chunker_version: nil,
          keyword_version: nil,
          embed_budget_parked: true,
          embed_budget_parked_at: DateTime.utc_now(),
          embed_retry_after: EmbedNote.parked_until_edited()
        )

      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)
      {:ok, _} = ReconcileEmbeddings.version_check(parked.vault_id)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: RebuildStaleNote, args: %{"note_id" => parked.id})
    end

    # Red on 5be4a3373: the request rode in job args, and a later re-verify
    # insert (the daily cron, a chain hop) replaced them before it ran.
    test "a later re-verify replacing the queued job keeps the version check" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      note = current_note(user, chunker_version: nil, keyword_version: nil)
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)

      {:ok, _} = ReconcileEmbeddings.version_check()

      {:ok, _} =
        Oban.insert(
          ReconcileEmbeddings.new(%{"mode" => "reverify", "hop" => 2},
            replace: ReconcileEmbeddings.replace_args(%{"mode" => "reverify"})
          )
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify", "hop" => 2})
      assert_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
    end

    test "a request is not cleared before its not_before; a repeat keeps the later one" do
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)
      later = DateTime.add(DateTime.utc_now(), 3600, :second)
      :ok = ReconcileEmbeddings.request_version_check(nil, later)
      :ok = ReconcileEmbeddings.request_version_check(nil, DateTime.add(later, -1800, :second))
      :ok = ReconcileEmbeddings.request_version_check()
      assert %{"not_before" => kept} = Cursor.get("reconcile:version_check")
      assert {:ok, ^later, _} = DateTime.from_iso8601(kept)

      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify"})
      assert Cursor.get("reconcile:version_check")
    end

    test "the request clears only after a complete version-term run" do
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)
      {:ok, _} = ReconcileEmbeddings.version_check()
      assert Cursor.get("reconcile:version_check")
      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify"})
      refute Cursor.get("reconcile:version_check")
      # A plain re-verify with no request does not run the version term.
      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify"})
    end

    # Red on 5be4a3373: every new build queued the walk, so every deploy
    # (and every staging auto-bump) paid it.
    test "a boot re-checks only when the index versions changed" do
      assert :skipped != ReconcileEmbeddings.version_check_on_version_change("v1")
      refute_enqueued(worker: ReconcileEmbeddings)
      assert :skipped = ReconcileEmbeddings.version_check_on_version_change("v1")
      refute_enqueued(worker: ReconcileEmbeddings)
      assert :ok = ReconcileEmbeddings.version_check_on_version_change("v2")
      assert_enqueued(worker: ReconcileEmbeddings, args: %{"mode" => "reverify"})
    end

    test "once IndexVersions is done, the keyword sweep does not run, re-verify included" do
      user = insert(:user)
      note = current_note(user, keyword_version: nil)
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)

      assert :ok = perform_job(ReconcileEmbeddings, %{}, scheduled_at: tick(~T[05:02:00]))
      refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})

      assert :ok = perform_job(ReconcileEmbeddings, %{}, scheduled_at: tick(~T[03:57:00]))
      refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})

      # A plain run in the old 04:00 hour does not re-verify: the mode does.
      assert :ok = perform_job(ReconcileEmbeddings, %{}, scheduled_at: tick(~T[04:02:00]))
      refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})

      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify"})
      refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})
    end

    # While a rollout is open the version and keyword terms still run.
    test "an open rollout still sweeps keyword-stale notes" do
      user = insert(:user)
      note = current_note(user, keyword_version: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify", "hop" => 3})
      assert_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})
    end

    # A model switch (a self-hoster changing Ollama models) leaves old-model
    # vectors that search cannot compare with new queries.
    test "re-embeds a note whose dense vectors came from another embed model" do
      user = insert(:user)
      note = current_note(user, embed_model: "some-retired-model")
      unknown = current_note(user, embed_model: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      for n <- [note, unknown] do
        assert_enqueued(worker: RebuildStaleNote, args: %{"note_id" => n.id})
      end
    end

    # A keyword-encoding change must reach existing notes with no operator
    # step, on SaaS and self-host alike (#1615 needed a hand-run
    # reindex task). The sweep sends keyword-stale notes to
    # RefreshKeywordVectors, which rebuilds only the sparse vectors: no Voyage spend.
    test "rebuilds keyword vectors for a note whose keyword_version is stale" do
      user = insert(:user)
      note = current_note(user, keyword_version: nil)
      older = current_note(user, keyword_version: KeywordIndex.version() - 1)

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      for n <- [note, older] do
        assert_enqueued(
          worker: RefreshKeywordVectors,
          args: %{"note_id" => n.id, "user_id" => user.id}
        )

        refute_enqueued(worker: EmbedNote, args: %{"note_id" => n.id})
      end
    end

    # A keyword-version bump makes every indexed note stale at once (~648k
    # points in prod). One tick must not queue them all: the sweep stops once
    # the pending RefreshKeywordVectors backlog reaches its cap, and the rest
    # stay eligible for a later tick.
    test "the keyword sweep stops at its backlog cap" do
      Engram.ServiceConfig.put_override(:keyword_refresh_backlog, 1)
      [a, b] = for _ <- 1..2, do: current_note(insert(:user), keyword_version: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert length(all_enqueued(worker: RefreshKeywordVectors)) == 1

      # The backlog is still at the cap: the next tick queues nothing more.
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert length(all_enqueued(worker: RefreshKeywordVectors)) == 1

      # The note it skipped was not stamped, so it is still eligible.
      [queued] = all_enqueued(worker: RefreshKeywordVectors)
      skipped = if queued.args["note_id"] == a.id, do: b, else: a
      assert Engram.Fixtures.raw_note!(skipped.id).embed_retry_after == nil
    end

    # Prod 2026-12-25: with ~220k rebuilds queued, every 5-minute run walked
    # all of `notes` and re-stamped the queued notes whose backoff had lapsed.
    test "a full rebuild queue holds the version walk, which resumes once it drains" do
      user = insert(:user)
      lapsed = DateTime.add(DateTime.utc_now(), -60, :second)

      [queued, waiting] =
        for _ <- 1..2, do: current_note(user, chunker_version: nil, embed_retry_after: lapsed)

      job = Oban.insert!(RebuildStaleNote.new(%{note_id: queued.id, user_id: user.id}))
      edited = current_note(user, content_hash: "new")

      {_, queries} =
        QueryRecorder.record(fn ->
          assert :ok = perform_job(ReconcileEmbeddings, %{"rebuild_backlog" => 1})
        end)

      # No id-window walk, no stamp, no new rebuild.
      refute Enum.any?(queries, &(&1.sql =~ ~r/FROM "notes" AS n0 WHERE \(n0."id" > /))
      assert [%{id: id}] = all_enqueued(worker: RebuildStaleNote)
      assert id == job.id

      for n <- [queued, waiting] do
        stamp = Engram.Fixtures.raw_note!(n.id).embed_retry_after
        assert DateTime.before?(stamp, DateTime.utc_now())
      end

      # An edit whose embed was lost is still found, and the chain goes on.
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => edited.id})
      assert_enqueued(worker: ReconcileEmbeddings)

      Repo.delete!(job)
      assert :ok = perform_job(ReconcileEmbeddings, %{"rebuild_backlog" => 1})

      rebuilt = for j <- all_enqueued(worker: RebuildStaleNote), do: j.args["note_id"]
      assert Enum.sort(rebuilt) == Enum.sort([queued.id, waiting.id])
    end

    # Re-verify hops would repeat the note-cap walk and release nothing.
    test "a check held in an open rollout chains a plain run, not re-verify hops" do
      user = insert(:user)
      note = current_note(user, chunker_version: nil)
      Oban.insert!(RebuildStaleNote.new(%{note_id: note.id, user_id: user.id}))
      :ok = ReconcileEmbeddings.request_version_check(note.vault_id)

      args = %{"mode" => "reverify", "hop" => 3, "rebuild_backlog" => 1}
      assert :ok = perform_job(ReconcileEmbeddings, args)

      assert [%{args: next}] = all_enqueued(worker: ReconcileEmbeddings)
      assert next == %{}
      assert [_] = Cursor.family("reconcile:version_check")
    end

    test "a restore's check does not wait for the rebuild queue once the rollout closed" do
      user = insert(:user)
      [note, other] = for _ <- 1..2, do: current_note(user, chunker_version: nil)
      Oban.insert!(RebuildStaleNote.new(%{note_id: other.id, user_id: user.id}))
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)
      :ok = ReconcileEmbeddings.request_version_check(note.vault_id)

      assert :ok = perform_job(ReconcileEmbeddings, %{"rebuild_backlog" => 1})
      assert_enqueued(worker: RebuildStaleNote, args: %{"note_id" => note.id})
    end

    test "a fleet check held by the rebuild queue keeps its request and its hops" do
      user = insert(:user)
      note = current_note(user, chunker_version: nil)
      Oban.insert!(RebuildStaleNote.new(%{note_id: note.id, user_id: user.id}))
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)
      :ok = ReconcileEmbeddings.request_version_check()

      args = %{"mode" => "reverify", "rebuild_backlog" => 1}
      assert :ok = perform_job(ReconcileEmbeddings, args)
      assert Cursor.get("reconcile:version_check")

      assert_enqueued(
        worker: ReconcileEmbeddings,
        args: %{"mode" => "reverify", "hop" => 1}
      )
    end

    # The kill switch: off, the sweep queues nothing and stamps nothing, so
    # the notes are still eligible the tick after it is turned back on.
    test "keyword_refresh off stops the keyword sweep; on resumes it" do
      Engram.ServiceConfig.put_override(:keyword_refresh, false)
      note = current_note(insert(:user), keyword_version: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert all_enqueued(worker: RefreshKeywordVectors) == []
      assert Engram.Fixtures.raw_note!(note.id).embed_retry_after == nil

      Engram.ServiceConfig.put_override(:keyword_refresh, true)
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert [_] = all_enqueued(worker: RefreshKeywordVectors)
    end

    # Nodes on the previous release share the embed queue mid-deploy, and
    # their ResparseNote re-embedded unmatched notes. The sweep must enqueue a
    # worker name they do not have, so they fail the job instead of billing.
    test "the keyword sweep enqueues a worker the previous release does not have" do
      user = insert(:user)
      current_note(user, keyword_version: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      workers = all_enqueued() |> Enum.map(& &1.worker) |> Enum.uniq()
      assert "Engram.Workers.RefreshKeywordVectors" in workers
      refute "Engram.Workers.ResparseNote" in workers
    end

    # SQL three-valued logic: on a sparse-only note `dense_indexed_hash =
    # content_hash` is NULL, and NOT (NULL) excludes the row. The keyword
    # sweep's filter must still match it.
    #
    # In a real tick the dense sweep claims it first (every note with no dense
    # hash is eligible there), and that full pass stamps the keyword version
    # too. So the end-to-end assertion is "it is reached", and the keyword
    # filter is pinned directly.
    test "the keyword sweep reaches a sparse-only note" do
      import Ecto.Query, only: [where: 2, where: 3, dynamic: 2]

      user = insert(:user)
      note = current_note(user, keyword_version: nil, dense_indexed_hash: nil, embed_model: nil)

      keyword_eligible =
        IndexVersions.content_current_notes()
        |> where(^IndexVersions.keyword_stale_dynamic())
        |> where(^dynamic([n], not (^IndexVersions.stale_dynamic())))
        |> where([n], n.id == ^note.id)

      assert Repo.exists?(keyword_eligible, skip_tenant_check: true)

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    test "the keyword sweep skips current notes, content-stale notes and deleted ones" do
      user = insert(:user)
      current = current_note(user, keyword_version: KeywordIndex.version())
      # Content changed: EmbedNote's full pass stamps the keyword version itself.
      edited = current_note(user, keyword_version: nil, embed_hash: "old")
      deleted = current_note(user, keyword_version: nil, deleted_at: DateTime.utc_now())

      assert :ok = perform_job(ReconcileEmbeddings, %{})

      for n <- [current, edited, deleted] do
        refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => n.id})
      end
    end

    test "the keyword sweep does not stack a second job on a pending one" do
      user = insert(:user)
      note = current_note(user, keyword_version: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert :ok = perform_job(ReconcileEmbeddings, %{})

      assert [_one] = all_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})
    end

    # A note whose resparse keeps failing (a Qdrant 404 on a lost point) must
    # not be re-selected every tick once its job is discarded: same #897
    # cooldown as the embed sweep, stamped at selection.
    test "the keyword sweep stamps a cooldown, so a failing note is not re-swept" do
      user = insert(:user)
      note = current_note(user, keyword_version: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert Engram.Fixtures.raw_note!(note.id).embed_retry_after

      # The job is gone (discarded after its attempts), not pending.
      Repo.delete_all(Oban.Job)
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: RefreshKeywordVectors, args: %{"note_id" => note.id})
    end

    # A paying user's budget-parked note passes the cooldown filter, so the
    # stamp must clear the park or every page returns it again.
    test "the keyword sweep's stamp clears a budget park" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")

      note =
        current_note(user,
          keyword_version: nil,
          embed_budget_parked: true,
          embed_retry_after: DateTime.add(DateTime.utc_now(), 3600)
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute Engram.Fixtures.raw_note!(note.id).embed_budget_parked
    end

    # At or below `now` the stamp would not drop a note from the next page,
    # and the page loop would never end.
    test "a backoff configured at zero still stamps past the cron interval" do
      prior = Application.get_env(:engram, :embed_reconcile_backoff_seconds)
      Application.put_env(:engram, :embed_reconcile_backoff_seconds, 0)

      on_exit(fn ->
        if prior,
          do: Application.put_env(:engram, :embed_reconcile_backoff_seconds, prior),
          else: Application.delete_env(:engram, :embed_reconcile_backoff_seconds)
      end)

      note = note_for(insert(:user), embed_hash: nil)
      assert :ok = perform_job(ReconcileEmbeddings, %{})

      stamped = Engram.Fixtures.raw_note!(note.id).embed_retry_after
      assert DateTime.diff(stamped, DateTime.utc_now()) > 300
    end

    test "backfills dense vectors for every entitled status, past_due included" do
      # The subscription join is a SQL proxy for the real 4-layer entitlement
      # resolver. A hand-rolled subset that dropped `past_due` stranded the
      # dense backfill for users who were still paying and still entitled —
      # under-selecting here is silent, so it must track @entitled_statuses.
      # Hardcoded, not `entitled_statuses()` — re-deriving the list from the
      # same expression the query interpolates cannot catch a change to
      # @entitled_statuses itself.
      assert Enum.sort(Engram.Billing.entitled_statuses()) ==
               Enum.sort(["active", "trialing", "past_due"])

      for status <- ["active", "trialing", "past_due"] do
        user = insert(:user)
        insert(:subscription, user: user, tier: "pro", status: status)

        note =
          note_for(user,
            content_hash: "abc123",
            embed_hash: "abc123",
            dense_indexed_hash: nil
          )

        assert :ok = perform_job(ReconcileEmbeddings, %{})

        # Failure here means `status` is entitled but was not selected for the
        # dense backfill.
        assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      end
    end

    test "backfills dense vectors for a Free user's sparse-only note" do
      # Free was keyword-only until semantic search shipped for every tier, so
      # existing Free notes are indexed (chunks + embed_hash) with no dense leg.
      user = insert(:user)
      note = note_for(user, content_hash: "abc123", embed_hash: "abc123", dense_indexed_hash: nil)
      insert_chunk!(note)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    # A dense-only backfill leaves the content, and so the links, as they
    # are: re-extracting them is a wasted job per note.
    test "a dense-only backfill does not re-extract links" do
      user = insert(:user)
      note = note_for(user, content_hash: "abc123", embed_hash: "abc123", dense_indexed_hash: nil)
      insert_chunk!(note)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      refute_enqueued(worker: Engram.Workers.ExtractNoteLinks, args: %{"note_id" => note.id})
    end

    test "selects a Free note the removed index cap left with no chunk rows" do
      # The search-coverage cap (gone 2026-10-17) stamped skipped notes with
      # embed_hash and no chunks. Nothing re-opens them but this sweep, so it
      # must select them for every tier, or they stay unsearchable forever.
      user = insert(:user)

      note =
        note_for(user, content_hash: "abc123", embed_hash: "abc123", dense_indexed_hash: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    test "does not select a Free note parked for an exhausted embed budget" do
      # EmbedNote parks an over-budget note with a future embed_retry_after.
      user = insert(:user)

      note =
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: nil,
          embed_retry_after: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      insert_chunk!(note)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote)
    end

    # An input too long for the embed model: indexed keyword-only and parked
    # until its content changes. Not swept while unchanged (a re-send would
    # 400 again); swept as soon as an edit lands, even if the edit's own job
    # never ran, for every tier.
    test "a too-long park holds until the content changes, then is swept" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")

      held =
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: nil,
          embed_retry_after: EmbedNote.parked_until_edited()
        )

      edited =
        note_for(user,
          content_hash: "def456",
          embed_hash: "old",
          dense_indexed_hash: nil,
          embed_retry_after: EmbedNote.parked_until_edited()
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => held.id})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => edited.id})
    end

    test "a paying user's POISON cooldown still holds (only a budget park is skipped)" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")
      later = DateTime.add(DateTime.utc_now(), 3600, :second)

      poisoned =
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: nil,
          embed_retry_after: later
        )

      parked =
        note_for(user,
          content_hash: "def456",
          embed_hash: "def456",
          dense_indexed_hash: nil,
          embed_retry_after: later,
          embed_budget_parked: true
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => poisoned.id})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => parked.id})

      # The reconcile backoff replaces the park, so a crash mid-embed cannot
      # re-select it every tick.
      assert %Note{embed_budget_parked: nil} =
               Engram.Fixtures.raw_note!(parked.id)
    end

    test "a tier:free row, whose status defaults to entitled, does not skip a budget park" do
      # `subscriptions.tier` accepts "free" and `status` DEFAULTS to
      # "trialing", so a status-only join treats a user that `tier/1` resolves
      # to :free as paying, and re-runs their budget-parked notes every tick.
      user = insert(:user)
      insert(:subscription, user: user, tier: "free", status: "trialing")

      note =
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: nil,
          embed_retry_after: DateTime.add(DateTime.utc_now(), 3600, :second),
          embed_budget_parked: true
        )

      insert_chunk!(note)
      # Empty bucket: the queue's wake-up has nothing to hand out either.
      {:ok, _} = Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote)
    end

    # The backstop wake runs for every user with a parked note. An empty
    # bucket can wake nothing, and a user whose wake is already scheduled
    # (WakeBudgetParked, R6) needs nothing computed, so it must not open the
    # tenant transaction and read the queue at all. The full-bucket user is
    # the control: it proves the counter sees the queue read.
    test "the wake-up skips the queue read for a user whose bucket is empty" do
      empty = insert(:user)
      full = insert(:user)

      for user <- [empty, full] do
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: nil,
          embed_retry_after: DateTime.add(DateTime.utc_now(), 3600, :second),
          embed_budget_parked: true,
          embed_budget_need: 10
        )
      end

      {:ok, _} = Engram.UsageMeters.bucket_take(empty.id, 6_000_000, 6_000_000)

      :ok =
        Engram.Workers.WakeBudgetParked.schedule(
          empty.id,
          DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      reads = queue_reads(fn -> assert :ok = perform_job(ReconcileEmbeddings, %{}) end)

      assert reads[full.id] == 1
      refute Map.has_key?(reads, empty.id)
    end

    test "an unentitled subscription does not skip a budget park" do
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "canceled")

      note =
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: nil,
          embed_retry_after: DateTime.add(DateTime.utc_now(), 3600, :second),
          embed_budget_parked: true
        )

      insert_chunk!(note)
      # Empty bucket: the queue's wake-up has nothing to hand out either.
      {:ok, _} = Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote)
    end

    # The daily embed ceiling (`Engram.EmbedCeiling`): a paid user's park
    # waits while today's ceiling is spent, and the sweep's backstop wake
    # re-embeds it once the UTC day turns. Red if the sweep (or its wake)
    # frees a paid park regardless of the ceiling, and red if a parked note
    # never comes back.
    test "a ceiling park is re-embedded after the UTC day turns, not before" do
      # The steady-state sweep (no version term): `notes_reconcile_due_v2`.
      :ok = DataMigrations.mark_done(IndexVersions.name(), 1)
      user = insert(:user)
      insert(:subscription, user: user, tier: "pro", status: "active")

      note =
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: nil,
          embed_retry_after: EmbedNote.parked_until_edited(),
          embed_budget_parked: true,
          embed_budget_parked_at: DateTime.utc_now(),
          embed_budget_need: 10
        )

      insert_chunk!(note)
      {:ok, _} = Engram.UsageMeters.day_take(user.id, 20_000_000, 20_000_000)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      assert Engram.Fixtures.raw_note!(note.id).embed_budget_parked == true

      # The day turns: yesterday's counter was spent.
      Repo.update_all(from(m in Engram.UsageMeters.Meter, where: m.user_id == ^user.id),
        set: [embed_day: Date.add(Date.utc_today(), -1)]
      )

      # Just before this user's resume time the backstop (the 00:02 sweep)
      # wakes nothing: red when the wake spends the fresh 20M at once.
      resume =
        Engram.EmbedCeiling.resume_at(
          user.id,
          DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC") |> DateTime.add(-1)
        )

      Engram.ServiceConfig.put_override(:embed_ceiling_now, DateTime.add(resume, -1))
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      assert Engram.Fixtures.raw_note!(note.id).embed_budget_parked == true

      Engram.ServiceConfig.put_override(:embed_ceiling_now, DateTime.add(resume, 60))
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      assert Engram.Fixtures.raw_note!(note.id).embed_budget_parked == nil
    end

    test "skips notes where embed_hash matches content_hash" do
      user = insert(:user)

      _note =
        note_for(user, content_hash: "abc123", embed_hash: "abc123", dense_indexed_hash: "abc123")

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote)
    end

    test "skips soft-deleted notes" do
      user = insert(:user)

      _note =
        note_for(user,
          embed_hash: nil,
          deleted_at: DateTime.utc_now()
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote)
    end

    test "skips folder marker rows (kind='folder')", ctx do
      # Prod's old marker rows are of this kind; only a self-host still writes them.
      :ok = Engram.Fixtures.marker_rows(ctx)
      user = insert(:user)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())

      {:ok, marker} = Engram.Notes.create_folder_marker(user, vault, "Empty")
      # Sanity: marker has nil embed_hash, so the unfiltered query would pick it up.
      assert marker.kind == "folder"
      assert is_nil(marker.embed_hash)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => marker.id})
    end

    # No per-tick cap: the embed queue's concurrency and priority are the
    # throttle. A cap of 500 per 15 min held a 4,200-note rebuild to ~2 h
    # while each batch drained in ~2 min.
    test "queues every stale note in one tick, paging past 1,000" do
      user = insert(:user)
      vault_a = insert(:vault, user: user)
      vault_b = insert(:vault, user: user)

      for {vault, label, count} <- [{vault_a, "a", 700}, {vault_b, "b", 505}] do
        Engram.Fixtures.insert_notes!(
          user,
          vault,
          for(
            i <- 1..count,
            do: %{
              path: "batch-#{label}/note-#{i}.md",
              content: "# Note #{label} #{i}",
              embed_hash: nil
            }
          )
        )
      end

      # Off the re-verify hour, so the daily per-note cap sweep stays out.
      txns =
        count_tenant_txns(fn ->
          assert :ok = perform_job(ReconcileEmbeddings, %{}, scheduled_at: tick(~T[03:57:00]))
        end)

      assert length(all_enqueued(worker: EmbedNote)) == 1_205

      # One tenant transaction PER PAGE, not one per user: a transaction
      # holding a whole backlog runs past the 15 s checkout deadline, rolls
      # back, and stalls every later user. IndexVersions is open, so both
      # sweeps walk id windows of 1,000 (#2276), each window read its own
      # transaction: embed sweep 3 window reads (1,000, 205, then the empty
      # one that ends the walk) and 3 pages (1,000, 0, 205); keyword sweep 3
      # window reads and 2 empty pages. Plus the embed-bucket queue's one
      # per-tenant "anything parked?" check.
      assert txns == 12
    end

    # #2276: while IndexVersions is open the version and keyword terms defeat
    # every index, so each sweep statement must read one id window, never
    # "the next page of stale notes" across the table.
    test "while IndexVersions is open, the sweeps read notes one window at a time" do
      user = insert(:user)
      for _ <- 1..3, do: current_note(user, keyword_version: nil, chunker_version: nil)

      {_, queries} =
        QueryRecorder.record(fn ->
          assert :ok = perform_job(ReconcileEmbeddings, %{}, scheduled_at: tick(~T[03:57:00]))
        end)

      assert length(all_enqueued(worker: RebuildStaleNote)) == 3

      # The parked-user check is served by its own partial index
      # (`notes_embed_budget_parked_user_id_index`), not a sweep.
      parked_check =
        ~r/^SELECT TRUE FROM "notes" AS n0 WHERE \(\(n0."kind" = 'note'\) AND \(n0."embed_budget_parked" = TRUE\)\) LIMIT 1$/

      sweeps = Enum.reject(queries, &(&1.sql =~ parked_check))
      assert QueryRecorder.unwindowed(sweeps, "notes", 1_000) == []
    end

    # The keyword sweep pages to the end too, never "the first page".
    test "the keyword sweep queues every stale note, page by page" do
      user = insert(:user)
      for _ <- 1..5, do: current_note(user, keyword_version: nil)

      txns =
        count_tenant_txns(fn ->
          assert :ok =
                   perform_job(ReconcileEmbeddings, %{"page" => 2},
                     scheduled_at: tick(~T[03:57:00])
                   )
        end)

      assert length(all_enqueued(worker: RefreshKeywordVectors)) == 5
      # Each sweep walks id windows (#2276): one window of 5, then the empty
      # window that ends the walk, each read its own transaction. Embed sweep:
      # 2 window reads and one empty page. Keyword sweep: 2 window reads and
      # pages of 2, 2, then 1. Bucket queue: one "anything parked?" check.
      assert txns == 9
    end

    # A fixed number of notes queries per SWEEP per tenant, never one per
    # vault: the embed and keyword sweeps each read a window, run its page,
    # and read the empty window that ends the walk (#2276); the embed-bucket
    # queue's parked check is one.
    test "runs one notes query per sweep regardless of vault count" do
      user = insert(:user)

      for i <- 1..3 do
        vault = insert(:vault, user: user)

        Engram.Fixtures.insert_note!(user, vault,
          path: "v#{i}/note.md",
          content: "# v#{i}",
          embed_hash: nil
        )
      end

      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler_id,
        [:engram, :repo, :query],
        fn _e, _m, %{source: src}, _c ->
          if src in ["notes", "vaults"] and self() == test_pid,
            do: send(test_pid, {:query, src})
        end,
        nil
      )

      try do
        assert :ok = perform_job(ReconcileEmbeddings, %{}, scheduled_at: tick(~T[03:57:00]))
      after
        :telemetry.detach(handler_id)
      end

      queries = collect_queries()
      assert Enum.count(queries, &(&1 == "notes")) == 7
      refute Enum.any?(queries, &(&1 == "vaults"))
    end

    test "skips notes whose vault is soft-deleted" do
      user = insert(:user)
      vault = insert(:vault, user: user, deleted_at: DateTime.utc_now())
      note = insert(:note, user: user, vault: vault, embed_hash: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    test "skips poisoned notes still inside their embed cooldown" do
      user = insert(:user)

      note =
        note_for(user,
          embed_hash: nil,
          embed_retry_after: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    test "queues poisoned notes whose embed cooldown has elapsed" do
      user = insert(:user)

      note =
        note_for(user,
          embed_hash: nil,
          embed_retry_after: DateTime.add(DateTime.utc_now(), -3600, :second)
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    # #897 — crash-independent backoff. EmbedNote's poison cooldown only fires
    # on a GRACEFUL terminal {:error, _}; an OOM/node kill bypasses it entirely,
    # leaving embed_retry_after NULL, so reconcile re-enqueues the same poison
    # note every 15 min → self-sustaining crash loop (the 2026-07-03 incident).
    # Reconcile therefore preemptively stamps a short future cooldown on every
    # note it enqueues; a crash can no longer cause immediate re-enqueue, and a
    # successful EmbedNote clears the stamp back to NULL.
    test "stamps a future embed_retry_after on every note it enqueues" do
      user = insert(:user)
      note = note_for(user, embed_hash: nil, embed_retry_after: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})

      reloaded = Engram.Fixtures.raw_note!(note.id)

      refute is_nil(reloaded.embed_retry_after),
             "reconcile must stamp embed_retry_after so an OOM'd embed can't re-enqueue next tick"

      assert DateTime.compare(reloaded.embed_retry_after, DateTime.utc_now()) == :gt,
             "the preemptive cooldown must be in the future"
    end

    test "does not stamp notes it did not enqueue" do
      user = insert(:user)
      # up-to-date note — not enqueued, so it must not be collaterally cooled.
      # Current keyword stamp too, or the keyword sweep rightly picks it up.
      fresh =
        note_for(user,
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: "abc123",
          keyword_version: KeywordIndex.version()
        )

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => fresh.id})

      assert is_nil(Engram.Fixtures.raw_note!(fresh.id).embed_retry_after)
    end

    test "the stamped cooldown makes a poison note skip the next reconcile tick" do
      # End-to-end crash simulation: enqueue, DON'T run the embed job (mimics an
      # OOM kill — no success clear, no graceful poison stamp), then tick again.
      # The preemptive stamp alone must keep it out of the second batch.
      user = insert(:user)
      note = note_for(user, embed_hash: nil, embed_retry_after: nil)

      assert :ok = perform_job(ReconcileEmbeddings, %{})
      stamped = Engram.Fixtures.raw_note!(note.id).embed_retry_after
      refute is_nil(stamped)

      # Second tick, no embed ran. Note is inside its fresh cooldown → not
      # selected. (Its stamp is unchanged — we didn't re-stamp a skipped note.)
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert Engram.Fixtures.raw_note!(note.id).embed_retry_after == stamped
    end
  end

  # `insert(:note, user: user)` on its own is NOT enough here.
  #
  # `note_factory` builds `vault: build(:vault, user: user)` against its OWN
  # `build(:user)`, so overriding only `user:` leaves the note pointing at a
  # vault owned by somebody else. That state cannot occur in production — a
  # note always references its owner's vault — but this cron's eligibility
  # query INNER JOINs `vaults` and now runs inside each tenant's RLS context,
  # where another user's vault is invisible. Such a note is therefore skipped
  # by its own owner's sweep, which silently turned the `assert_enqueued`
  # tests red and every `refute_enqueued` test in this file VACUOUS.
  #
  # So always give the note a vault owned by the same user.
  # Indexed at its current content, by the current chunker, with dense vectors:
  # nothing for the embed sweep to do.
  defp current_note(user, attrs) do
    note_for(
      user,
      Keyword.merge(
        [
          content_hash: "abc123",
          embed_hash: "abc123",
          dense_indexed_hash: "abc123",
          chunker_version: Markdown.chunker_version(),
          embed_model: "test-embed-model",
          keyword_version: KeywordIndex.version()
        ],
        attrs
      )
    )
  end

  # Current version stamps by default, so a test about cooldowns, caps or
  # entitlement is not swept by the version predicates instead. Pass
  # `chunker_version: nil` (etc.) to test those.
  defp note_for(user, attrs) do
    defaults = [
      user: user,
      vault: insert(:vault, user: user),
      chunker_version: Markdown.chunker_version(),
      keyword_version: KeywordIndex.version(),
      embed_model: "test-embed-model"
    ]

    insert(:note, Keyword.merge(defaults, attrs))
  end

  # The note's one chunk row, on `chunk_points` (the shared fixture; the
  # legacy `chunks` table is gone from release R5).
  defp insert_chunk!(note) do
    user = Engram.Repo.get!(Engram.Accounts.User, note.user_id, skip_tenant_check: true)
    _ = Engram.Fixtures.insert_chunk!(user, note, Ecto.UUID.generate())
    :ok
  end

  defp collect_queries(acc \\ []) do
    receive do
      {:query, src} -> collect_queries([src | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Two sweeps at once stamp the same rows and, on the maintenance pool,
  # queue them twice. A kick while one runs queues ONE run (it defers at its
  # start while the other runs, ReconcileBackstopTest); a second kick joins it.
  test "a kick while a sweep is executing queues one run, never two" do
    {:ok, job} = Oban.insert(ReconcileEmbeddings.new(%{}))
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])

    assert {:ok, %Oban.Job{conflict?: false}} = ReconcileEmbeddings.kick()
    assert {:ok, %Oban.Job{conflict?: true}} = ReconcileEmbeddings.kick()
  end

  # Tenant transactions the sweep opens: one per page on the per-user path.
  defp count_tenant_txns(fun) do
    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:engram, :repo, :query],
      fn _e, _m, %{query: sql}, _c ->
        if self() == test_pid and sql =~ "set_config('app.current_tenant', $1",
          do: send(test_pid, :tenant_txn)
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    count_messages(:tenant_txn)
  end

  defp count_messages(msg, n \\ 0) do
    receive do
      ^msg -> count_messages(msg, n + 1)
    after
      0 -> n
    end
  end

  defp tick(time), do: DateTime.new!(Date.utc_today(), time)

  # Wake-up queue reads (the oldest-first page of parked notes), by tenant.
  defp queue_reads(fun) do
    test_pid = self()
    handler_id = "wake-queue-reads-#{System.unique_integer([:positive])}"
    {:ok, reads} = Agent.start_link(fn -> %{} end)

    :telemetry.attach(
      handler_id,
      [:engram, :repo, :query],
      fn _event, _measurements, meta, _config ->
        query = meta[:query] || ""

        if self() == test_pid and String.starts_with?(query, "SELECT") and
             String.contains?(query, "embed_budget_parked_at") and
             String.contains?(query, "ORDER BY") do
          tenant = Process.get(:engram_tenant)
          Agent.update(reads, &Map.update(&1, tenant, 1, fn n -> n + 1 end))
        end
      end,
      nil
    )

    try do
      fun.()
      Agent.get(reads, & &1)
    after
      :telemetry.detach(handler_id)
      Agent.stop(reads)
    end
  end
end
