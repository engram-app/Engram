defmodule Engram.Workers.ReconcileEmbeddings do
  @moduledoc """
  Oban cron worker: finds notes with stale or missing embeddings and re-queues them.

  A BACKSTOP (R6). Every content write inserts its `NoteCommitted` job in its
  own transaction, a failed embed schedules its own retry at its cooldown's
  end, and a budget park schedules a per-user `WakeBudgetParked`. This sweep
  catches what those missed: every 3 hours via Oban.Plugins.Cron, at boot on
  a queue-running node, and whenever something marks notes for re-indexing
  (`kick/0`). A note it finds that no event explains is counted as
  `[:engram, :reconcile, :found]` with `missed: true`.

  It runs more often only while there is work only it can do, by queueing
  its own successor in 5 minutes (`@chain_seconds`):

    * while `IndexVersions` is open (a version rollout): as the old 5-minute
      cron did, so a rollout keeps its pace;
    * the daily re-verify (`mode: "reverify"`, 10:02), up to `@reverify_hops`
      hops while a page comes back full (`@version_check_hops` while a fleet
      version check is pending).

  Per-note Qdrant work (`RebuildStaleNote`, `RefreshKeywordVectors`) is
  queued only while `Engram.Rebuild.qdrant_open?/0` holds: a job queued
  into a shut gate only snoozes (prod 2026-10-30: 1.4M snoozes a day). A
  shut gate skips that work for the run; the chain asks again in 5 minutes.

  A note needs embedding when:
  - embed_hash IS NULL (never embedded)
  - embed_hash != content_hash (content changed since last embed)
  - not soft-deleted
  - embed_retry_after IS NULL or elapsed (not inside a poison cooldown — see
    EmbedNote: a note that exhausts its attempts is parked for a cooldown window
    so it can't re-bill Voyage every tick)

  Uses the partial index notes_reconcile_due_v3 (its predicate is this filter
  once IndexVersions is done, less the unchanged budget parks; v2 also held
  every floor-tier note and is dropped in SQL phase 2 T2). Every stale
  note is queued in one tick, a page at a time; nothing caps a tick. The embed
  queue's concurrency and priority are the throttle: backfill runs at
  priority 9, behind every live edit, and Voyage 429s snooze.
  """

  use Oban.Worker,
    queue: :maintenance,
    # A failed or timed-out run is retried (`backoff/1`), so one bad run never
    # ends a rollout chain for the 3 hours until the next cron.
    max_attempts: 5,
    # One sweep at a time. Two at once stamp the same rows (the stamp's
    # subquery is not re-checked under a row lock) and, on the maintenance
    # pool where the stamp commits before the enqueue, queue them twice.
    #
    # At most ONE queued sweep, whatever its args: `fields` leaves `args` out,
    # so a re-verify (`mode`/`hop` args) and a plain sweep dedupe against each
    # other (a re-verify arriving on a queued plain sweep takes it over,
    # `replace_args/1`). `executing` is not in `states`: a running sweep is
    # excluded at its start instead (`defer_if_running/1`), so a kick or the
    # re-verify cron during a run is deferred, never dropped.
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Backfill.IdWindows
  alias Engram.Backfill.TenantScan
  alias Engram.Batch
  alias Engram.Billing
  alias Engram.Billing.LimitKeys
  alias Engram.Billing.Subscription
  alias Engram.DataMigrations.IndexVersions
  alias Engram.DataMigrations.NoteSizes
  alias Engram.EmbedAllowance
  alias Engram.Indexing
  alias Engram.KeywordStore.SparseGap
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.{ChunkPoint, IndexState, Note, NoteIndexState}
  alias Engram.Parsers.Markdown
  alias Engram.Rebuild
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.UsageMeters
  alias Engram.Vector.Qdrant

  alias Engram.Workers.{
    EmbedNote,
    ExtractNoteLinks,
    RebuildDryRun,
    RebuildStaleNote,
    RefreshKeywordVectors,
    WakeBudgetParked
  }

  require Logger

  # Notes stamped and enqueued per statement (`Engram.Batch.reconcile_page/0`).
  # Tests pass a smaller `"page"` arg to exercise the loop.
  @page Batch.reconcile_page()

  # Notes `wake_system_parks/1` queues per run (a day has up to
  # `@reverify_hops` runs); the token ceiling is the real limit.
  @system_parks_per_run 200

  # The index points budget (`index_points_cap`): users per tick, and notes
  # per user per tick.
  @budget_users 20
  @budget_notes 200

  # The fleet version walk waits while this many `RebuildStaleNote` jobs are
  # pending. The walk reads every notes window and stamps every version-stale
  # note whose backoff lapsed, queued or not: with ~220k notes queued for a
  # two-day pass, that was 332 windows every 5 minutes and ~434k row rewrites
  # an hour that queued nothing (prod 2026-12-25). Below it the walk tops the
  # queue up and finds any lost job. At the pass's ~300 jobs a minute this
  # many outlast three hops. Tests pass a smaller `"rebuild_backlog"` arg.
  @rebuild_backlog 5_000

  # A chained run's delay, and the daily re-verify's hop limit: the cadence
  # and the throughput of the old 5-minute cron, only while work remains.
  @chain_seconds 300
  # Capped low (Job Load Audit 2026-11-03): the re-verify no longer walks the
  # notes table (see `gates/1`), so its hops only page the budget and note-cap
  # sweeps, and four 5-minute hops end inside the off-peak window. A fleet
  # version check pages stale notes: the old daily walk's 12.
  @reverify_hops 4
  @version_check_hops 12
  @version_check_pending "reconcile:version_check"
  @version_stamp "reconcile:version_stamp"

  @doc """
  Queues a sweep now. Called where notes are marked for re-indexing (index
  cap changes, orphan repair, plan upgrades) and at boot, so that work starts
  immediately instead of on the next cron tick. Deduplicated while pending;
  a chained run already scheduled is pulled forward to now. `meta.kick`
  marks the notes it finds as explained by an event (never `missed`).
  """
  def kick(meta \\ %{"kick" => true}) do
    # `scheduled_at` explicitly: Oban's replace copies only changed fields.
    Oban.insert(
      new(%{},
        scheduled_at: DateTime.utc_now(),
        meta: meta,
        replace: [scheduled: [:scheduled_at, :meta], retryable: [:scheduled_at, :meta]]
      )
    )
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  # A retry is the chain's survival: 5, 10, 20, 40 min (jittered), then the
  # 3-hour cron. A scheduled retry, never a snooze.
  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}),
    do: Engram.Jobs.capped_backoff(@chain_seconds, max(attempt - 1, 0), 3_600, 0.25)

  @doc """
  Requests one version re-check: the re-verify with the version term on, so
  it pages through notes left on an older index version once `IndexVersions`
  has closed. For the events that put such notes back without reopening the
  ledger: a restored trashed vault (`Vaults` calls this in the restore
  transaction) and an index-version change at boot
  (`version_check_on_version_change/1`). Event-driven, not daily: the daily
  walk was the 04:02 slow statement.

  `vault_id` scopes the check to that vault's notes (a restore); nil checks
  the fleet (a version change at boot). The request is a persisted cursor, not
  job args, so a later re-verify that
  replaces the queued job's args cannot drop it. It is cleared only by a run
  that ran the version term to the end and saw no newer request; a shut
  Qdrant gate leaves it for the next re-verify.
  """
  @spec version_check(Ecto.UUID.t() | nil) :: {:ok, Oban.Job.t()} | {:error, term()}
  def version_check(vault_id \\ nil) do
    :ok = request_version_check(vault_id)
    queue_version_check(vault_id)
  end

  @doc """
  `version_check/1`'s request row alone: one row, so a caller can write it
  inside its own transaction and the request commits with the change that
  needs it. Any later re-verify or sweep reads it; `queue_version_check/1`
  after the commit only starts it sooner.

  `not_before`: the request is not cleared before then, though runs still
  sweep (notes inside an embed cooldown are skipped until it ends). A
  repeated request keeps the later of the two.
  """
  @spec request_version_check(Ecto.UUID.t() | nil, DateTime.t() | nil) :: :ok
  def request_version_check(vault_id \\ nil, not_before \\ nil) do
    # One request row per vault (a repeated restore of one vault rewrites the
    # same row), or one fleet-wide row for an index-version change.
    name = if vault_id, do: "#{@version_check_pending}:#{vault_id}", else: @version_check_pending

    request =
      case latest(not_before, not_before(Cursor.get(name))) do
        nil -> %{"id" => Ecto.UUID.generate()}
        at -> %{"id" => Ecto.UUID.generate(), "not_before" => DateTime.to_iso8601(at)}
      end

    Cursor.put(name, request)
  end

  defp not_before(%{"not_before" => at}) do
    {:ok, at, _} = DateTime.from_iso8601(at)
    at
  end

  defp not_before(_request), do: nil

  defp latest(nil, b), do: b
  defp latest(a, nil), do: a
  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)

  @doc "The job that runs a requested version check now (`request_version_check/2`)."
  @spec queue_version_check(Ecto.UUID.t() | nil) :: {:ok, Oban.Job.t()} | {:error, term()}
  # A vault's check rides the next plain sweep (scoped, cheap); only the
  # fleet check needs the re-verify chain's hops.
  def queue_version_check(vault_id \\ nil)
  def queue_version_check(vault_id) when is_binary(vault_id), do: kick()

  def queue_version_check(nil) do
    args = %{"mode" => "reverify"}
    Oban.insert(new(args, replace: replace_args(args)))
  end

  @doc """
  At boot: a `version_check/0` when the index versions (`IndexVersions.name/0`:
  chunker, keyword encoding, embed model) differ from the last ones booted, so
  a rollback then roll-forward self-heals with no operator step, while a
  deploy that keeps the versions (most, and every staging auto-bump) queues
  nothing. The first boot of this code only records the stamp.
  """
  @spec version_check_on_version_change(String.t()) :: :ok | :skipped
  def version_check_on_version_change(stamp) do
    case Cursor.get(@version_stamp) do
      %{"stamp" => ^stamp} ->
        :skipped

      previous ->
        _ = if previous, do: {:ok, _} = version_check()
        Cursor.put(@version_stamp, %{"stamp" => stamp})
    end
  end

  @doc """
  The `replace` option for a sweep with `args`: a re-verify takes over a
  queued plain sweep's args (it does everything a plain sweep does); a plain
  sweep never downgrades a queued re-verify.
  """
  @spec replace_args(map()) :: keyword()
  def replace_args(%{"mode" => "reverify"}),
    do: [scheduled: [:args], available: [:args], retryable: [:args]]

  def replace_args(_args), do: []

  defp enqueue(args, opts) do
    {:ok, _} =
      Oban.insert(new(args, Keyword.merge([replace: replace_args(args)], opts)))

    :ok
  end

  # Another sweep is running: run later instead of concurrently. Only one
  # sweep is ever queued (`unique`), so two cannot both start and both defer.
  # An `executing` row older than the timeout is a killed node's leftover
  # (Lifeline rescues it) and does not count.
  defp defer_if_running(%Oban.Job{id: id, args: args, meta: meta}) do
    since = DateTime.add(DateTime.utc_now(), -div(timeout(nil), 1_000), :second)

    running =
      from(j in Oban.Job,
        where:
          j.worker == ^inspect(__MODULE__) and j.state == "executing" and
            j.attempted_at > ^since
      )

    running = if id, do: where(running, [j], j.id != ^id), else: running

    if Repo.exists?(running) do
      :ok =
        enqueue(args,
          schedule_in: @chain_seconds,
          meta: Map.take(meta || %{}, ["kick", "boot"])
        )

      :deferred
    else
      :run
    end
  end

  # T3.7 — NO rotation gate needed here. This worker only queries note IDs and
  # enqueues `EmbedNote` jobs — it never decrypts or re-encrypts any payload.
  # The enqueued EmbedNote workers are individually gated via `RotationGate`.
  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    case defer_if_running(job) do
      :deferred -> :ok
      :run -> sweep(job)
    end
  end

  defp sweep(%Oban.Job{args: args} = job) do
    page_size = Map.get(args, "page", @page)
    reverify? = args["mode"] == "reverify"

    # Pages through every tenant's stale notes: one pass on the maintenance
    # pool, or one transaction per page per tenant without it (see scan/3).
    # Never per VAULT, which is what this used to be: one stale-notes query
    # per vault per tick, O(total vaults).
    now = DateTime.utc_now()
    backoff_until = DateTime.add(now, backoff_seconds(), :second)

    # One page of eligible stale notes, oldest-first (fleet-wide once
    # IndexVersions is done; within one id window while it is open, where
    # the cooldown stamp, not the order, keeps any note from starving), kept
    # as a subquery so the whole select-and-stamp is ONE statement (see the
    # UPDATE below).
    # The SQL proxy for "unmetered": a paid, entitled subscription. Used to
    # let an embed-budget park lapse once the user upgrades (see below).
    # `entitled_statuses/0` rather than a hand-rolled subset: dropping
    # `past_due` stalled the backfill for users who were still paying. The
    # `tier` filter is load-bearing: `subscriptions.tier` accepts "free" while
    # `status` DEFAULTS to "trialing", so matching on status alone would treat
    # a Free user as paying.
    paid = IndexVersions.owner_paid()

    # 3. indexed at its current content by an older chunker, or with dense
    #    vectors from another embed model. #1620 kept this cron off
    #    chunker_version ("never start a mass re-embed"); reversed 2026-10-04:
    #    every index version reaches existing notes automatically, as
    #    unmetered maintenance at backfill priority.
    #
    # Once IndexVersions is done no content-current note is on an old
    # version: skip the version term and the keyword scan (an unindexed
    # per-tenant scan). A version bump renames the migration, which reopens
    # both. Except in the daily re-verify: a rollback then roll-forward, or a
    # restored soft-deleted vault, puts version-stale notes back after the
    # migration closed, and nothing would reopen it.
    #
    # And never while the Qdrant gate is shut: both terms only queue per-note
    # Qdrant writes, which would snooze in a shut gate. One gate read per run.
    #
    # The versions are the rebuild switch's (`Rebuild.target_versions/0`),
    # read once for both sweeps. `done?/0` reads them again through the
    # migration name; a halt between the two reads only makes this run
    # skip rebuilds, never queue extra ones.
    versions = Rebuild.target_versions()

    # Sparse keyword writes back on after a stop: ask for the check read next.
    :ok = SparseGap.heal()

    # Pending version-check requests (`version_check/1`): one indexed read of a
    # tiny table, every run, so a restore's plain kick sees its request.
    pending = Cursor.family(@version_check_pending)

    %{
      open?: open?,
      qdrant_open?: qdrant_open?,
      backlog?: backlog?,
      version_term?: version_term?
    } = gates(reverify?, pending, Map.get(args, "rebuild_backlog", @rebuild_backlog))

    version_stale =
      if version_term?, do: IndexVersions.stale_dynamic(versions), else: dynamic(false)

    # `:fleet` (a rollout, or an index-version change at boot) or the vault ids
    # of pending restores, which never walk the fleet's id windows.
    scope = if version_term?, do: version_scope(open?, pending), else: :fleet

    # One sweep: `stale` is the version term; `vaults` (nil = all) limits it to
    # those vaults through a vault-leading index.
    sweep_for = fn stale, vaults ->
      fn repo, ids, remaining ->
        eligible =
          IndexVersions.live_notes(ids)
          |> in_vaults(vaults)
          # Two ways a note is stale:
          #   1. content changed since it was indexed (or was never indexed)
          #   2. it is indexed but has NO dense vectors. That is the backfill for
          #      notes indexed sparse-only (every Free note from before semantic
          #      search was every tier's, and any note a spent embed budget left
          #      sparse) AND the self-heal for notes the removed search-coverage
          #      cap skipped: those were stamped with no chunk rows and no dense
          #      hash, and this is the only path that re-opens them. Every pass
          #      now either writes dense vectors, stamps a no-chunks note as
          #      dense-complete, or parks it on the embed budget, so (2) no
          #      longer needs narrowing to avoid a forever-loop.
          #
          # A note whose embed budget is spent is kept out by the cooldown filter
          # below: EmbedNote parks it with a future `embed_retry_after`.
          #
          # A floor note (`index_tier` set) has no dense leg by design, so (2)
          # skips it; it would otherwise come back every tick. (1) and the
          # version term still reach it: an edit or a version bump re-floors it,
          # unmetered.
          |> where(
            ^dynamic(
              [n],
              is_nil(n.embed_hash) or n.embed_hash != n.content_hash or
                ^stale or (is_nil(n.dense_indexed_hash) and is_nil(n.index_tier))
            )
          )
          # Poison-loop guard: a note that exhausts its EmbedNote attempts gets an
          # embed_retry_after cooldown stamp. Skip it until the cooldown elapses so a
          # permanently-failing note re-bills Voyage at most once per window, not
          # every tick. NULL = no cooldown = eligible now. This same filter is what
          # preserves a longer (poison) cooldown from the UPDATE below — a note
          # inside any cooldown isn't selected, so it isn't re-stamped.
          #
          # Except a BUDGET park for a user who has since upgraded: the budget
          # that parked it no longer applies, and waiting out the 24h would make
          # a paying user's search worse than it needs to be. A poison cooldown
          # (`embed_budget_parked` not true) still holds for everyone.
          #
          # And a too-long park (keyword-only, `EmbedNote.parked_until_edited/0`)
          # ends when the content changes, not on a clock.
          #
          # And a budget park on an old index version, whoever owns it (#2197):
          # left to wait, a Free note stays on the old layout until its bucket
          # refills or it is edited (1,101 notes of 5 Free users in the v5
          # rollout). EmbedNote rebuilds it without spending the bucket and
          # keeps it parked. Only the park's own sentinel lets it through, so
          # the #897 backoff stamped below still holds after a crash.
          |> where(
            ^dynamic(
              [n],
              is_nil(n.embed_retry_after) or n.embed_retry_after <= ^now or
                (n.embed_budget_parked == true and exists(paid)) or
                (n.embed_retry_after == ^EmbedNote.parked_until_edited() and
                   n.embed_hash != n.content_hash) or
                (n.embed_budget_parked == true and
                   n.embed_retry_after == ^EmbedNote.parked_until_edited() and ^stale)
            )
          )
          |> due_only(ids, vaults)
          |> oldest_ids(remaining)

        # #897 — crash-independent backoff, done ATOMICALLY. EmbedNote's poison
        # cooldown only fires on a GRACEFUL terminal `{:error, _}` (maybe_mark_poison);
        # an OOM/node kill kills the BEAM mid-embed, so the cooldown is never stamped
        # and this worker would re-enqueue the same poison note every tick →
        # self-sustaining crash loop (the 2026-07-03 incident). So instead of a
        # read-only SELECT we UPDATE the eligible notes' embed_retry_after to a short
        # future cooldown and RETURN their ids in one statement — no select→stamp
        # race, and still a single `notes` query regardless of vault count. A
        # successful EmbedNote clears the stamp back to NULL; a graceful terminal
        # failure extends it to the full poison cooldown. The window MUST outlast the
        # 5-min chain hop so a crash-poison note skips at least one run.
        # `kind == "note"` is redundant with the subquery (which already filters it)
        # but kept explicit so this bulk UPDATE is self-evidently note-scoped — a
        # folder marker can never get an embed cooldown stamped even if the subquery
        # changed. Also satisfies NotesScopeLintTest (kind filter on the from/Note).
        # The eligible ids are a MATERIALIZED CTE, read once. As an `IN
        # (subquery ... LIMIT)` the plan hinged on row estimates: with stale
        # statistics (a fresh install's first big import, or the extended
        # (user_id, vault_id) statistics on an unanalyzed table) Postgres chose a
        # nested-loop semi join that re-ran the sorted subquery per outer row,
        # O(N^2): 15 s for 1,205 notes, past the checkout deadline, every tick.
        {_count, rows} =
          IndexState.mirror(
            repo,
            fn ->
              from(n in Note, as: :note)
              |> with_cte("reconcile_eligible", as: ^eligible, materialized: true)
              |> join(:inner, [n], e in "reconcile_eligible", on: field(e, :id) == n.id)
              |> where([n], n.kind == "note")
              # The columns `EmbedNote.version_stale?/2` reads, to route each note,
              # and the owner's plan for its model term.
              |> select([n], %{
                id: n.id,
                user_id: n.user_id,
                embed_hash: n.embed_hash,
                content_hash: n.content_hash,
                dense_indexed_hash: n.dense_indexed_hash,
                chunker_version: n.chunker_version,
                embed_model: n.embed_model,
                updated_at: n.updated_at,
                chunk_count: n.chunk_count,
                paid: exists(paid)
              })
              # Clears the budget-park flag with it: the #897 backoff must hold for
              # this note even for a paying user, or a crash mid-embed re-selects it
              # every tick. Except a Free park let through only for its version
              # (#2197, content unchanged): it keeps its flag, so it stays in the
              # queue; the backoff stamp alone keeps the version arm from
              # re-selecting it. A paid owner's park is cleared just below.
              |> update([n],
                set: [
                  embed_retry_after: ^backoff_until,
                  embed_budget_parked:
                    fragment(
                      "CASE WHEN ? IS DISTINCT FROM ? THEN NULL ELSE ? END",
                      n.embed_hash,
                      n.content_hash,
                      n.embed_budget_parked
                    )
                ]
              )
              |> repo.update_all([])
            end,
            fn {_, rows} -> Enum.map(rows, & &1.id) end
          )

        :ok = clear_paid_parks(repo, rows)
        rows
      end
    end

    # The version term defeats the `notes_reconcile_due_v3` partial index,
    # so while it is on the sweep asks one id window at a time (#2276); once
    # IndexVersions is done the index serves it (with `due_only/3`), one
    # statement per page.
    found = %{now: now, kick?: get_in(job.meta, ["kick"]) == true, qdrant_open?: qdrant_open?}

    sweep = fn stale, vaults, windowed? ->
      tenant = sweep_for.(stale, vaults)
      scan(&tenant.(&1, &2, page_size), page_size, &enqueue_page(&1, found), windowed?)
    end

    counts =
      case scope do
        # The fleet version term, one id window at a time.
        :fleet ->
          sweep.(version_stale, nil, version_term?)

        # A restore: the usual unwindowed sweep with no version term, then the
        # version term over those vaults alone.
        vault_ids ->
          sweep.(dynamic(false), nil, false) ++ sweep.(version_stale, vault_ids, false)
      end

    eligible = Enum.sum(Enum.map(counts, &elem(&1, 0)))
    queued = Enum.sum(Enum.map(counts, &elem(&1, 1)))

    # A zero-row sweep logs too. Without it, "nothing is stale" and "the
    # statement was filtered to zero rows by RLS" share one observable —
    # silence plus a green job — and that ambiguity is exactly what hid the
    # unscoped UPDATE this function used to run. `:info`: prod logs at info.
    Logger.info(
      "reconcile_embeddings: swept",
      Metadata.with_category(:info, :search,
        eligible_count: eligible,
        total_count: queued,
        already_queued_count: eligible - queued
      )
    )

    finish(args, %{
      now: now,
      backoff_until: backoff_until,
      paid: paid,
      page_size: page_size,
      versions: versions,
      open?: open?,
      reverify?: reverify?,
      qdrant_open?: qdrant_open?,
      backlog?: backlog?,
      version_term?: version_term?,
      pending: pending,
      scope: scope
    })
  end

  # Whether a version rollout is open, whether the Qdrant gate lets per-note
  # Qdrant work through (read only when this run would queue any), whether the
  # rebuild queue is still full (read only for a fleet walk), and so whether
  # the version term and keyword top-up run.
  defp gates(reverify?, pending, rebuild_backlog) do
    version_check? = pending != []
    open? = not IndexVersions.done?()
    qdrant_open? = not (open? or reverify? or version_check?) or qdrant_open?()

    # The version term walks every notes window, so it runs while a rollout is
    # open, and once per event that can put version-stale notes back after the
    # ledger closed: a restored vault (that vault only) and an index-version
    # change at boot (`version_check/1`).
    # Not daily: that walk was the 04:02 slow statement (Job Load Audit
    # 2026-11-03).
    walk? = (open? or version_check?) and qdrant_open?

    # A restore's check reads its own vault alone, so it never waits.
    backlog? =
      walk? and version_scope(open?, pending) == :fleet and
        Engram.Jobs.pending_count(RebuildStaleNote, rebuild_backlog) >= rebuild_backlog

    %{
      open?: open?,
      qdrant_open?: qdrant_open?,
      backlog?: backlog?,
      version_term?: walk? and not backlog?
    }
  end

  # Everything after the main sweep: the daily re-verify's sweeps, the
  # budget-park backstop, the dry run, the keyword top-up, and the chain.
  defp finish(args, run) do
    # All daily: the backlog is a one-off, new notes are capped and
    # budget-checked as they are indexed (`Indexing`), and a promotion after
    # deletes can wait a day. All queue RebuildStaleNote, so not into a
    # shut Qdrant gate. `true` = a page came back full: more remains.
    reverify_more? =
      run.reverify? and run.qdrant_open? and
        Enum.any?([
          sweep_over_note_cap(run.now),
          wake_system_parks(run.now) == @system_parks_per_run,
          elem(budget_sweep(@budget_users, run.now), 1).users == @budget_users
        ])

    :ok = wake_budget_parked(run.backoff_until)
    :ok = maybe_dry_run()

    # The keyword sweep is fleet-wide (per tenant, unindexed): not for a
    # restore request scoped to a vault.
    keyword_more? =
      run.version_term? and run.scope == :fleet and
        sweep_keyword_stale(run.now, run.paid, run.page_size, run.versions)

    # A requested check held back by the backlog is work left. An open
    # rollout chains anyway.
    held_check? = run.backlog? and run.pending != [] and not run.open?
    more? = reverify_more? or keyword_more? or not run.qdrant_open? or held_check?
    :ok = settle_version_check(run, more?)
    chain(args, run.open?, more?, run.pending != [])
  end

  # `:fleet` while a rollout is open or a fleet request is pending, else the
  # vault ids of the pending restore requests.
  defp version_scope(true = _open?, _pending), do: :fleet

  defp version_scope(false, pending) do
    if Enum.any?(pending, fn {name, _} -> name == @version_check_pending end),
      do: :fleet,
      else:
        for(
          {name, _} <- pending,
          do: String.replace_prefix(name, @version_check_pending <> ":", "")
        )
  end

  # A requested version check is done once a run with the version term found
  # nothing more. Compare-and-delete: a request made after this run read it
  # stays, and gets its own run now. A request still before its `not_before`
  # stays for a later run (cron), which sweeps what its cooldowns held back.
  defp settle_version_check(%{pending: [_ | _] = pending, version_term?: true} = run, false) do
    due = Enum.reject(pending, fn {_name, value} -> waiting?(value, run.now) end)

    if Enum.all?(due, fn {name, value} -> Cursor.reset_if(name, value) end) do
      :ok
    else
      enqueue(%{"mode" => "reverify"}, schedule_in: @chain_seconds)
    end
  end

  defp settle_version_check(_run, _more?), do: :ok

  defp waiting?(request, now) do
    case not_before(request) do
      nil -> false
      at -> DateTime.after?(at, now)
    end
  end

  # The successor, in `@chain_seconds`, while there is work only this sweep
  # does: the re-verify while a page came back full or the gate was shut (up
  # to `@reverify_hops`), else a version rollout (as often as the old cron).
  # A shut gate is retried by the next run, never by a snoozing job.
  defp chain(args, open?, more?, version_check?) do
    hop = Map.get(args, "hop", 0) + 1
    reverify? = args["mode"] == "reverify"
    # A version check pages the stale notes: the old daily walk's 12 hops.
    hops = if version_check?, do: @version_check_hops, else: @reverify_hops

    next =
      cond do
        reverify? and more? and hop < hops ->
          %{"mode" => "reverify", "hop" => hop}

        open? ->
          %{}

        true ->
          nil
      end

    _ =
      if reverify? and more? and hop >= hops do
        Logger.warning(
          "reconcile_embeddings: re-verify stopped with work left",
          Metadata.with_category(:warning, :search, attempt: hop)
        )
      end

    if next, do: enqueue(next, schedule_in: @chain_seconds), else: :ok
  end

  # The Qdrant half of the rebuild gate (`Rebuild.qdrant_open?/0`).
  # `:reconcile_qdrant_gate` false skips the check (config/test.exs, where no
  # Qdrant answers and the gate would always read shut).
  defp qdrant_open? do
    not Application.get_env(:engram, :reconcile_qdrant_gate, true) or Rebuild.qdrant_open?()
  end

  # `exists/1` is not allowed in an UPDATE's SET, so the sweep's stamp
  # keeps every content-current park and a paid owner's are cleared here:
  # a statement only when there are any.
  defp clear_paid_parks(repo, rows) do
    case for %{paid: true, id: id} <- rows, do: id do
      [] ->
        :ok

      ids ->
        {_, _} =
          IndexState.update_all(
            from(n in Note, where: n.kind == "note" and n.id in ^ids),
            [set: [embed_budget_parked: nil]],
            repo
          )

        :ok
    end
  end

  # `dry_run` plans the pass instead of running it: the dry run coordinator
  # (unique while pending) queues per-user planners and seals. Once a budget
  # is sealed there is nothing left for it to do, so it is not queued again.
  defp maybe_dry_run do
    _ =
      if Rebuild.mode() == :dry_run and not Rebuild.sealed?() do
        {:ok, _job} = Oban.insert(RebuildDryRun.new(%{}))
      end

    :ok
  end

  # Notes rebuilt per run by `sweep_over_note_cap/1`: up to 1,200 a day over
  # the re-verify's twelve hops.
  @recap_batch 100

  # Notes per id window when a sweep's predicate has no index to serve it
  # (`scan/4`, `sweep_over_note_cap/1`): one primary-key range per statement.
  @window 1_000

  # Notes indexed before the per-note cap (or on a plan since downgraded)
  # that hold more chunks than their tier's `note_points_cap`. They go to
  # RebuildStaleNote with `recap: true`, which re-merges them unmetered. One
  # bounded batch per run, and only in the daily re-verify: the probe
  # touches every dense note (one id window per statement), the backlog is a
  # one-off (641 notes in prod on 2026-10-18, under a day of hops), new notes
  # are capped as they are indexed, and a downgrade can wait a day.
  #
  # "More than `cap` chunks" is read as "a chunk at position >= cap": positions
  # are unique per note and start at 0, so a note over the cap always has one,
  # and the (note_id, position) index answers it per note.
  #
  # The cap is each user's effective one, resolved in SQL the way
  # `Billing.effective_limit/2` resolves it: a per-user override, else the
  # tier's (plan env override, else default). A note under a raised override
  # is never selected; a non-integer or non-positive cap selects nothing, as
  # `Indexing` then applies no cap.
  #
  # Dense notes only: a sparse-only note reaches the dense backfill (term 2 of
  # the main sweep), whose pass caps it.
  #
  # Only over notes at THIS BUILD's versions: a note behind them is the
  # v5 pass's, which re-embeds it capped anyway, and a recap first would pay
  # for it twice. Before and during the pass that leaves the recap nothing
  # but notes the pass already wrote; after it, downgrades and lowered
  # overrides.
  # Returns whether a full batch was found (more may remain).
  defp sweep_over_note_cap(now) do
    tier_caps = by_tier(:note_points_cap)

    # Every tier `:unlimited` is enforcement off (self-host): nothing to do.
    if Enum.all?(Map.values(tier_caps), &(&1 == :unlimited)) do
      false
    else
      backoff_until = DateTime.add(now, backoff_seconds(), :second)
      over_cap = over_note_cap_dynamic(tier_caps, Billing.active_overrides(:note_points_cap))

      page = fn repo, ids, limit ->
        eligible =
          IndexVersions.content_current_notes(ids)
          |> where([n], n.dense_indexed_hash == n.content_hash and is_nil(n.index_tier))
          |> where(^dynamic([n], not (^IndexVersions.stale_dynamic(Rebuild.build_versions()))))
          |> where([n], is_nil(n.embed_retry_after) or n.embed_retry_after <= ^now)
          |> where(^over_cap)
          |> oldest_ids(limit)

        {_count, found} =
          IndexState.mirror(
            repo,
            fn ->
              from(n in Note, where: n.kind == "note" and n.id in subquery(eligible))
              |> select([n], {n.id, n.user_id})
              |> repo.update_all(set: [embed_retry_after: backoff_until])
            end,
            fn {_, found} -> Enum.map(found, &elem(&1, 0)) end
          )

        found
      end

      # One id window at a time (#2276): the over-cap probe is per note and
      # no index serves the predicate, so "the next 100 over the cap" walked
      # every dense note in one statement. The 100 are now the first found in
      # id order, oldest-first only within a window; the backoff stamp moves
      # a picked note out of the next tick's way, so every note is reached.
      {:ok, rows} =
        IdWindows.reduce_all(
          Note,
          [],
          fn ids, %{repo: repo}, acc ->
            acc = acc ++ page.(repo, ids, @recap_batch - length(acc))
            if length(acc) < @recap_batch, do: {:cont, acc}, else: {:halt, acc}
          end,
          batch_size: @window
        )

      fresh = rows |> reject_pending(RebuildStaleNote) |> within_ceilings(now)

      _ =
        Oban.insert_all(
          Enum.map(fresh, fn {note_id, user_id, args} ->
            RebuildStaleNote.new(
              Map.merge(args, %{note_id: to_string(note_id), user_id: user_id, recap: true}),
              priority: EmbedNote.backfill_priority()
            )
          end)
        )

      Logger.info(
        "reconcile_embeddings: swept notes over the per-note cap",
        Metadata.with_category(:info, :search,
          eligible_count: length(rows),
          total_count: length(fresh)
        )
      )

      length(rows) >= @recap_batch
    end
  end

  # The "rolling day" every Voyage ceiling below reads back from `oban_jobs`
  # (`inserted_at` newer than this). The pruner deletes a completed job once
  # its `scheduled_at` is older than its `max_age` (config.exs, 24 h), and
  # `scheduled_at` is set when the changeset is built, a hair BEFORE
  # `inserted_at`, so a job leaves the table no earlier than it leaves this
  # window, give or take the build-to-insert gap (milliseconds). Raising the
  # window above the pruner's `max_age` would under-count, which
  # `ReconcileEmbeddingsLedgerWindowTest` guards.
  @ledger_window_seconds 86_400

  @doc "Seconds the unmetered-spend ledger looks back; at most the Oban pruner's `max_age`."
  @spec ledger_window_seconds() :: 86_400
  def ledger_window_seconds, do: @ledger_window_seconds

  # ponytail: at most 2,000 unmetered promoted points per user per rolling
  # day, read back from the jobs this sweep enqueued (`budget_points`, kept
  # for `ledger_window_seconds/0` by Oban's pruner), so delete-and-promote
  # cycles cannot spend unbounded Voyage.
  @unmetered_points_per_day 2_000

  # Recaps are unmetered maintenance (review L3): each job carries its
  # `budget_points` (the note's per-note cap, what it re-embeds into) and
  # `budget_tokens`, so it counts against the user's daily ceiling below and
  # the global one. A note past either waits for a later day (its backoff
  # stamp is already set).
  defp within_ceilings(rows, now) do
    room = maintenance_token_room(now)

    {kept, _room} =
      rows
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Enum.flat_map_reduce(room, fn {user_id, note_ids}, room ->
        user = Engram.Accounts.get_user_with_subscription!(user_id)
        cap = Billing.effective_limit(user, :note_points_cap)
        sizes = Repo.with_tenant!(user_id, fn -> chunk_sizes(note_ids) end)

        spent = unmetered_points(budget_jobs(user_id, now))

        {picked, {_spent, room}} =
          Enum.flat_map_reduce(note_ids, {spent, room}, fn id, {spent, room} ->
            # `shrink`: this recap merges, so its points are not added to a
            # projection the way a queued promotion's are (`budget_user/2`).
            args = %{
              budget_points: cap,
              budget_tokens: elem(Map.get(sizes, id, {0, 0}), 1),
              unmetered: true,
              shrink: true
            }

            if is_integer(cap) and spent + cap <= @unmetered_points_per_day and
                 args.budget_tokens <= room,
               do: {[{id, user_id, args}], {spent + cap, room - args.budget_tokens}},
               else: {[], {spent, room}}
          end)

        {picked, room}
      end)

    kept
  end

  defp unmetered_points(jobs),
    do: for(j <- jobs, j.unmetered, reduce: 0, do: (acc -> acc + j.points))

  # Each note's chunk rows, and the Voyage tokens a full re-embed costs: rows at
  # a full chunk each (`Markdown.max_chunk/1` bytes / 4, an upper bound for
  # most text; 512 at the v5 sizes). By the note's own stamp: a note at 6
  # keeps its larger rows after `chunk_2x` goes off.
  defp chunk_sizes(note_ids) do
    from(c in ChunkPoint,
      join: n in Note,
      on: n.id == c.note_id,
      where: c.note_id in ^note_ids and n.kind == "note",
      group_by: [c.note_id, n.chunker_version],
      select: {c.note_id, n.chunker_version, count()}
    )
    |> Repo.all()
    |> Map.new(fn {id, chunker, rows} ->
      {id, {rows, rows * UsageMeters.estimate_tokens(Markdown.max_chunk(chunker))}}
    end)
  end

  # Review M4: both daily (10:02) sweeps together enqueue at most this many
  # estimated unmetered Voyage tokens a rolling day: 150k a minute over the
  # hour, the maintenance bucket the v5 pass uses, so they cannot saturate
  # Voyage's TPM and starve query embeds. Read back from the jobs' own
  # `budget_tokens` (Oban prunes completed jobs after the same day).
  @maintenance_tokens_per_day 9_000_000

  defp maintenance_token_ceiling,
    do: Application.get_env(:engram, :maintenance_tokens_per_day, @maintenance_tokens_per_day)

  defp maintenance_token_room(now) do
    day_ago = DateTime.add(now, -@ledger_window_seconds, :second)

    used =
      from(j in Oban.Job,
        where:
          j.worker == ^inspect(RebuildStaleNote) and j.inserted_at > ^day_ago and
            not is_nil(j.args["budget_tokens"]) and j.args["unmetered"] == true,
        select: coalesce(sum(type(j.args["budget_tokens"], :integer)), 0)
      )
      |> Repo.one()

    # `sum` over a cast comes back as a Decimal.
    max(maintenance_token_ceiling() - Decimal.to_integer(Decimal.new(used)), 0)
  end

  # What first promotions may still take: they stop at half the ceiling.
  defp first_promotion_room(%DateTime{} = now),
    do: now |> maintenance_token_room() |> first_promotion_room()

  defp first_promotion_room(room) when is_integer(room),
    do: room - div(maintenance_token_ceiling(), 2)

  @doc """
  Queues the dense pass of notes the system parked on a Free bucket
  (`EmbedAllowance.system_park?/1`: before #3403 the daily sweep promoted
  notes on the user's allowance and parked what did not fit; a version
  rebuild or re-read of a keyword-only note parks it too). Ours to pay, so it
  shares the first promotions' half of the daily token ceiling and the
  per-user points limit. Oldest park first. Returns how many it queued.

  The park itself stays until the pass commits, so a lost job costs a day. A
  user with no bucket (paid, self-host), or a bucket of 0, is left to
  `WakeBudgetParked`.
  """
  @spec wake_system_parks(DateTime.t()) :: non_neg_integer()
  def wake_system_parks(now \\ DateTime.utc_now()) do
    room = first_promotion_room(now)

    # Users only while there is room: a spent day reads nothing.
    users = if room > 0, do: parked_user_ids(EmbedAllowance.system_park()), else: []

    {_room, queued} =
      Enum.reduce_while(users, {room, 0}, fn user_id, {room, queued} ->
        {tokens, count} = wake_system_parks(user_id, room, @system_parks_per_run - queued, now)
        acc = {room - tokens, queued + count}

        if elem(acc, 0) > 0 and elem(acc, 1) < @system_parks_per_run,
          do: {:cont, acc},
          else: {:halt, acc}
      end)

    queued
  end

  defp wake_system_parks(user_id, room, limit, now) do
    with %{} = user <- Engram.Accounts.get_user_with_subscription(user_id),
         {:bucket, cap} when cap > 0 <- EmbedAllowance.of(user) do
      Repo.with_tenant!(user_id, fn ->
        jobs = pick_system_parks(user_id, room, limit, now)
        _ = Oban.insert_all(jobs)
        {Enum.sum(Enum.map(jobs, & &1.changes.args.budget_tokens)), length(jobs)}
      end)
    else
      _ -> {0, 0}
    end
  end

  # No term on the hashes: `system_park/0` already says nothing was written
  # since the park, and either may be NULL (index points lost, or a row never
  # checkpointed), a park nothing else would ever wake.
  defp pick_system_parks(user_id, room, limit, now) do
    jobs = budget_jobs(user_id, now)
    # One try per note and day, whatever came of it: every try may be paid.
    tried = for j <- jobs, uniq: true, do: j.note_id

    parks =
      IndexVersions.live_notes()
      |> where([n], n.user_id == ^user_id and n.embed_budget_parked == true)
      |> where([n], n.id not in ^tried)
      |> where(^EmbedAllowance.system_park())
      |> order_by([n], asc: n.embed_budget_parked_at, asc: n.id)
      |> limit(^limit)
      |> select([n], {n.id, n.content_hash, n.embed_budget_need, is_nil(n.embed_hash)})
      |> Repo.all()

    fresh =
      MapSet.new(Engram.Jobs.reject_pending(RebuildStaleNote, Enum.map(parks, &elem(&1, 0))))

    sizes = chunk_sizes(MapSet.to_list(fresh))

    {picked, _} =
      parks
      |> Enum.filter(&(elem(&1, 0) in fresh))
      |> Enum.flat_map_reduce({unmetered_points(jobs), room}, fn {id, hash, need, lost?},
                                                                 {spent, room} ->
        {points, all_tokens} = Map.get(sizes, id, {0, 0})
        # A need may be only what a partial pass left over; a note whose points
        # were lost embeds every chunk again.
        tokens = if lost?, do: max(need || 0, all_tokens), else: need || all_tokens
        # At least 1: a job of 0 would never count against the ceiling.
        tokens = max(tokens, 1)

        if spent + points <= @unmetered_points_per_day and tokens <= room do
          # `shrink`: the note's points are in the index already, so they are
          # not added to a projection (`budget_user/2`).
          args = %{
            note_id: to_string(id),
            user_id: user_id,
            system_park: true,
            content_hash: hash,
            budget_points: points,
            budget_tokens: tokens,
            unmetered: true,
            shrink: true
          }

          job = RebuildStaleNote.new(args, priority: EmbedNote.backfill_priority())
          {[job], {spent + points, room - tokens}}
        else
          {[], {spent, room}}
        end
      end)

    picked
  end

  # A promotion costs the note's `chunk_count` (stamped by the pass that
  # floored or merged it), at most its per-note cap: exact for a note under
  # the cap, an upper bound for one that merges. A note with no stamp falls
  # back to its span over 1,024 characters (half the chunker's 2 KB
  # MAX_CHUNK). Either way a pass that would pass 100% is floored by
  # `Indexing.points_budget_ok?/3`, and 90% to 100% keeps that from flapping.
  @chars_per_point 1_024

  @doc """
  Keeps every account within its `index_points_cap`: the cap resolved per
  user, overrides included, and never applied with billing disabled.

  Over 100% of the cap, the oldest full notes are demoted to the floor (one
  keyword point per MiB of body, `Indexing.floor_plan/2`): `"floor_paid"` if they had
  dense vectors, else `"floor"`. Below 90%, floor notes are promoted back,
  newest first, while the projected count stays under 90%, and merged notes
  whose per-note cap has since risen are rebuilt at it.
  All of it is unmetered: the user asked for none of it. `"floor"` notes,
  which never had vectors, may fill only half of the day's token ceiling, so
  a backlog of them never holds up the others.

  Users are selected on `Repo.maintenance/0` (at most `limit_users`); each is
  counted and written inside its own tenant. The tier is written here with a
  compare-and-set and the rows by a job; a pass that read the old tier
  refuses to commit (`Indexing.commit_index/2`). Does nothing while the
  collection is red.
  """
  @spec budget_sweep(pos_integer(), DateTime.t()) ::
          {:ok,
           %{demoted: non_neg_integer(), promoted: non_neg_integer(), users: non_neg_integer()}}
  def budget_sweep(limit_users, now \\ DateTime.utc_now()) do
    with caps when caps != :off <- budget_caps(),
         [_ | _] = users <- budget_users(caps, limit_users, now),
         false <- collection_red?() do
      totals =
        Enum.reduce(users, %{demoted: 0, promoted: 0}, fn user, acc ->
          Map.merge(acc, budget_user(user, now), fn _k, a, b -> a + b end)
        end)

      Logger.info(
        "reconcile_embeddings: swept index points budget",
        :info
        |> Metadata.with_category(:search,
          user_count: length(users),
          demoted_count: totals.demoted,
          promoted_count: totals.promoted
        )
        |> Metadata.ship_to_loki()
      )

      {:ok, Map.put(totals, :users, length(users))}
    else
      _ -> {:ok, %{demoted: 0, promoted: 0, users: 0}}
    end
  end

  # `key`'s plan limit per tier: env override, else default.
  defp by_tier(key),
    do: Map.new(LimitKeys.tiers(), &{&1, Billing.tier_limit(&1, key)})

  defp budget_caps do
    index = by_tier(:index_points_cap)

    if Enum.all?(Map.values(index), &(&1 == :unlimited)),
      do: :off,
      else: %{
        index: {index, Map.new(Billing.active_overrides(:index_points_cap))},
        note: {by_tier(:note_points_cap), Map.new(Billing.active_overrides(:note_points_cap))}
      }
  end

  # `effective_limit/2`'s chain, from `Billing.tier_limit/2` and
  # `Billing.active_overrides/1`. nil: no cap. A
  # zero index cap is a ceiling (as in `points_budget_ok?/3`), a zero note
  # cap none (as in `Indexing`).
  defp user_cap({by_tier, overrides}, user_id, tier, min) do
    case Map.get(overrides, user_id, by_tier[tier]) do
      cap when is_integer(cap) and cap >= min -> cap
      _ -> nil
    end
  end

  # Cross-tenant on the maintenance pool: users over their cap first, then
  # users with something that can promote under today's caps: a floor note
  # that fits below 90%, or a merged note whose chunks now fit its per-note
  # cap. The second group is ordered by a hash of the user and the 5-minute
  # bucket of `now` (each re-verify hop is 5 min apart), so a user whose
  # promotion keeps not fitting (the ledger, a large note) cannot hold a slot
  # on every hop.
  #
  # ponytail: one `IN ^ids` subscriptions read over every chunk-owning user;
  # batch it past tens of thousands of users.
  defp budget_users(caps, limit, now) do
    repo = Repo.maintenance()
    tick = div(DateTime.to_unix(now), 300)
    # Daily GROUP BYs over every note (the re-verify only): the
    # maintenance pool's ceiling, explicit so self-host (where this is
    # `Engram.Repo`, 15 s) gets it too (#2276).
    per_user = fn query ->
      Repo.cross_tenant(fn ->
        repo.all(query, timeout: Engram.RuntimeConfig.maintenance_timeout())
      end)
    end

    # The per-note counters summed per user (`Indexing.points_by_user/0`),
    # not a GROUP BY over every chunk row; users with no points have
    # nothing to budget.
    counts =
      Indexing.points_by_user()
      |> per_user.()
      |> Enum.reject(fn {_id, points} -> points == 0 end)

    # A floor note's promotion cost, and a merged note's natural chunk count
    # (`chunk_count` is set on a full-tier note only when it merged): the
    # smallest per user is the one that could promote first.
    smallest = fn where ->
      live_per_user_notes()
      |> group_by([n], n.user_id)
      |> select([n], {n.user_id, min(coalesce(n.chunk_count, 1))})
      |> where(^where)
      |> per_user.()
      |> Map.new()
    end

    # With under 1% of the ceiling left for first promotions, a user with only
    # "floor" notes has nothing to do today and would only hold a slot.
    tiers =
      if 100 * first_promotion_room(now) <= maintenance_token_ceiling(),
        do: ["floor_paid"],
        else: Note.index_tiers()

    floors = smallest.(dynamic([n], n.index_tier in ^tiers))
    merged = smallest.(dynamic([n], is_nil(n.index_tier) and not is_nil(n.chunk_count)))

    # Users with an indexed note the version pass can still reach and has not
    # rebuilt: the pass re-embeds those capped anyway, and demoting first
    # would pay Voyage twice (the old `INDEX_BUDGET_ENABLED` gate existed for
    # this). Their chunk counts are v3-sized, so they are not budgeted until
    # the pass has caught up.
    #
    # Same versions the pass rebuilds to (`Rebuild.target_versions/0`): with
    # the rebuild `off` or `dry_run` that is the pins, so the guard never
    # waits on a rebuild that is not running. Notes the pass skips do not
    # count: parked until edited or on a cooldown longer than the pass's own
    # backoff (a poison note that will never rebuild, and budget-parked ones,
    # which wait on THIS sweep to free room).
    {chunker, _keyword} = Rebuild.target_versions()

    # The version pass stamps its own `backoff_seconds()` on a note it just
    # queued, so a retry time within that window is a rebuild in flight and
    # still counts. Only a later one (a poison cooldown, or a park, which
    # `EmbedNote` sets to `parked_until_edited/0`) is a note it will skip.
    reachable_until = DateTime.add(now, backoff_seconds(), :second)

    behind =
      live_notes_in_live_vaults()
      |> where([n], not is_nil(n.embed_hash))
      |> where([n], is_nil(n.chunker_version) or n.chunker_version < ^chunker)
      |> where([n], is_nil(n.embed_retry_after) or n.embed_retry_after <= ^reachable_until)
      |> distinct(true)
      |> select([n], n.user_id)
      |> per_user.()
      |> MapSet.new()

    counts = Enum.reject(counts, fn {id, _} -> id in behind end)
    ids = Enum.map(counts, &elem(&1, 0))

    # `Billing.tier/1` in SQL: the highest entitled plan, else Free.
    tiers =
      from(s in Subscription,
        where:
          s.user_id in ^ids and s.status in ^Billing.entitled_statuses() and
            s.tier in ^LimitKeys.paid_tier_names(),
        select: {s.user_id, s.tier}
      )
      |> per_user.()
      |> Enum.sort_by(fn {_id, tier} ->
        Enum.find_index(LimitKeys.paid_tier_names(), &(&1 == tier))
      end)
      |> Map.new(fn {id, tier} -> {id, String.to_existing_atom(tier)} end)

    counts
    |> Enum.flat_map(fn {id, points} ->
      tier = Map.get(tiers, id, :free)
      cap = user_cap(caps.index, id, tier, 0)
      note_cap = user_cap(caps.note, id, tier, 1)
      user = %{id: id, cap: cap, note_cap: note_cap}
      fits? = &(is_nil(cap) or 10 * (points + &1) < 9 * cap)
      unmerges? = &(is_nil(note_cap) or not Indexing.merges?(&1, note_cap, true))
      floor = Map.get(floors, id)
      unmerge = Map.get(merged, id)

      cond do
        cap && points > cap ->
          [{0, cap - points, user}]

        (floor && fits?.(min(floor, note_cap || floor))) ||
            (unmerge && unmerges?.(unmerge) && fits?.(unmerge)) ->
          [{1, :erlang.phash2({id, tick}), user}]

        true ->
          []
      end
    end)
    |> Enum.sort_by(fn {group, rank, _user} -> {group, rank} end)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 2))
  end

  # The live notes the daily budget sweep aggregates over. Once `NoteSizes` has
  # filled `note_index_state.note_live` (kept by the `note_index_state_sync` upsert)
  # the sweep reads that narrow table, whose embed columns are mirrored from
  # `notes` by trigger; until then it aggregates the wide `notes` heap (Job Load
  # Audit 2026-11-03, item 5: these GROUP BYs read every notes row daily).
  # Both shapes expose user_id, index_tier, chunk_count, embed_hash,
  # chunker_version and embed_retry_after under the same names.
  defp live_per_user_notes do
    if NoteSizes.done?(),
      do: from(s in NoteIndexState, where: s.note_live),
      else: from(n in Note, where: n.kind == "note" and is_nil(n.deleted_at))
  end

  defp live_notes_in_live_vaults do
    if NoteSizes.done?() do
      from(s in NoteIndexState,
        join: v in Engram.Vaults.Vault,
        on: v.id == s.vault_id and is_nil(v.deleted_at),
        where: s.note_live
      )
    else
      IndexVersions.live_notes()
    end
  end

  # The collection status the Qdrant health poller reads. Unreachable counts as red: nothing
  # this sweep queues could write.
  defp collection_red? do
    case Qdrant.collection_info(
           Application.get_env(:engram, :qdrant_collection, "obsidian_notes")
         ) do
      {:ok, %{"status" => "red"}} -> true
      {:ok, _} -> false
      {:error, _} -> true
    end
  end

  defp budget_user(user, now) do
    Repo.with_tenant!(user.id, fn ->
      notes = budget_notes(user.id, now)
      jobs = budget_jobs(user.id, now)
      pending = for j <- jobs, j.pending, not j.shrink, into: %{}, do: {j.note_id, j.points}

      # The user's real chunk count (`exact: true`, not the per-note
      # counters: one drifted too high would demote on phantom points and
      # drop dense vectors; only users this sweep acts on pay the count),
      # with each note at what it will
      # hold: a floor note its floor points (one per MiB, `floor_points/1`), a
      # full note at most its per-note cap,
      # and a queued promotion at its estimate.
      projected =
        Enum.reduce(notes, Indexing.point_count(user.id, exact: true), fn n, acc ->
          cond do
            floored?(n) -> acc
            n.tier != nil -> acc - max(n.rows - Indexing.floor_points(n.span), 0)
            user.note_cap -> acc - max(n.rows - user.note_cap, 0)
            true -> acc
          end
        end) + Enum.sum(Map.values(pending))

      if user.cap && projected > user.cap,
        do: %{demoted: demote(user, notes, projected, now), promoted: 0},
        else: %{demoted: 0, promoted: promote(user, notes, projected, pending, jobs, now)}
    end)
  end

  defp budget_notes(user_id, now) do
    # A crash-guard stamp older than EmbedNote's timeout belongs to no live
    # attempt (CrashGuard clears it on the note's next pass).
    stale_before = DateTime.add(now, -div(EmbedNote.timeout(nil), 1_000), :second)

    # The user's live notes (named: RLS alone left the planner guessing,
    # 108 notes for a 39,544-note tenant in prod), each with one LATERAL
    # aggregate of its own rows by `(note_id, position)`: linear in the
    # user's rows whatever the planner estimates. A per-user aggregate
    # joined back to the notes planned as a nested loop filtering the whole
    # aggregate once per note (prod 0.107.0).
    per_note =
      from(c in ChunkPoint,
        where: c.note_id == parent_as(:note).id,
        select: %{
          rows: count(),
          # Floor rows: no length and no reuse fingerprint (a merged row has
          # the fingerprint).
          floor_rows: filter(count(), is_nil(c.token_count) and is_nil(c.context_hmac)),
          span: max(c.char_end)
        }
      )

    IndexVersions.live_notes()
    |> where([n], n.user_id == ^user_id)
    |> join(:inner_lateral, [n], c in subquery(per_note), on: true)
    |> where([n, c], c.rows > 0)
    |> select([n, c], %{
      id: n.id,
      tier: n.index_tier,
      embed_hash: n.embed_hash,
      updated_at: n.updated_at,
      dense: n.dense_indexed_hash == n.embed_hash,
      # A pass is running, or the note sits out a cooldown: left alone.
      busy:
        coalesce(n.embed_started_at > ^stale_before, false) or
          coalesce(n.embed_retry_after > ^now, false),
      rows: c.rows,
      floor_rows: c.floor_rows,
      span: c.span,
      chunk_count: n.chunk_count
    })
    |> order_by([n], desc: n.updated_at, desc: n.id)
    |> Repo.all()
  end

  # This sweep's jobs for the user: queued ones (their points are not in
  # `chunks` yet) and the last day's unmetered ones (the daily ceiling).
  defp budget_jobs(user_id, now) do
    day_ago = DateTime.add(now, -@ledger_window_seconds, :second)
    pending = ~w(scheduled available executing retryable)

    from(j in Oban.Job,
      where:
        j.worker == ^inspect(RebuildStaleNote) and
          fragment("? @> ?", j.args, type(^%{"user_id" => user_id}, :map)) and
          not is_nil(j.args["budget_points"]) and
          (j.inserted_at > ^day_ago or j.state in ^pending),
      select: %{
        note_id: j.args["note_id"],
        points: j.args["budget_points"],
        unmetered: j.args["unmetered"] == true,
        shrink: j.args["shrink"] == true,
        inserted_at: j.inserted_at,
        pending: j.state in ^pending
      }
    )
    |> Repo.all()
  end

  # Newest first, every full note kept while the account, with every note
  # after it at its floor points, stays within the cap. The rest demote,
  # oldest first.
  defp demote(user, notes, projected, now) do
    full = Enum.filter(notes, &is_nil(&1.tier))
    cost = &min(&1.rows, user.note_cap || &1.rows)
    floor = &Indexing.floor_points(&1.span)
    fixed = projected - Enum.sum(Enum.map(full, cost)) + Enum.sum(Enum.map(full, floor))

    {_kept, over} =
      Enum.reduce(full, {fixed, []}, fn n, {acc, over} ->
        if over == [] and acc + cost.(n) - floor.(n) <= user.cap,
          do: {acc + cost.(n) - floor.(n), over},
          else: {acc, [n | over]}
      end)

    ids = for n <- over, not n.busy, do: n.id

    # Compare-and-set: only a note still full, with no pass running, is
    # stamped. "floor_paid" when it had dense vectors.
    {_count, stamped} =
      from(n in Note,
        where:
          n.id in ^Enum.take(ids, @budget_notes) and n.kind == "note" and is_nil(n.index_tier) and
            (is_nil(n.embed_started_at) or
               n.embed_started_at <=
                 ^DateTime.add(now, -div(EmbedNote.timeout(nil), 1_000), :second)),
        select: n.id,
        update: [
          set: [
            index_tier:
              fragment(
                "CASE WHEN ? = ? THEN 'floor_paid' ELSE 'floor' END",
                n.dense_indexed_hash,
                n.embed_hash
              )
          ]
        ]
      )
      |> Repo.update_all([])

    _ = IndexState.sync!(stamped)

    # Floor-tier notes still holding full rows: this tick's, and any whose
    # job was lost.
    unfloored =
      for n <- notes, n.tier != nil and not n.busy and not floored?(n), do: n.id

    (stamped ++ unfloored)
    |> Enum.uniq()
    |> Enum.take(@budget_notes)
    |> then(&Engram.Jobs.reject_pending(RebuildStaleNote, &1))
    |> enqueue_budget(user.id, fn id -> %{note_id: id, index_budget: "demote"} end)

    length(stamped)
  end

  # Newest first while the projection stays under 90% of the cap.
  defp promote(user, notes, projected, pending, jobs, now) do
    day_ago = DateTime.add(now, -@ledger_window_seconds, :second)

    spent =
      for j <- jobs,
          j.unmetered,
          DateTime.compare(j.inserted_at, day_ago) == :gt,
          reduce: 0,
          do: (acc -> acc + j.points)

    room = maintenance_token_room(now)
    first_room = first_promotion_room(room)

    {_acc, _spent, _tokens, picked} =
      notes
      |> Enum.reject(&(&1.busy or Map.has_key?(pending, to_string(&1.id))))
      |> Enum.flat_map(&promotion(&1, user.note_cap))
      |> Enum.reduce_while({projected, spent, 0, []}, fn {n, args},
                                                         {acc, spent, tokens, picked} ->
        cond do
          tokens + args.budget_tokens > if(n.tier == "floor", do: first_room, else: room) ->
            {:cont, {acc, spent, tokens, picked}}

          length(picked) == @budget_notes ->
            {:halt, {acc, spent, tokens, picked}}

          user.cap && 10 * (acc + args.budget_points) >= 9 * user.cap ->
            {:halt, {acc, spent, tokens, picked}}

          spent + args.budget_points > @unmetered_points_per_day ->
            {:cont, {acc, spent, tokens, picked}}

          true ->
            {:cont,
             {acc + args.budget_points, spent + args.budget_points, tokens + args.budget_tokens,
              [{n.id, args} | picked]}}
        end
      end)

    args = Map.new(picked)
    fresh = Engram.Jobs.reject_pending(RebuildStaleNote, Map.keys(args))
    enqueue_budget(fresh, user.id, &Map.put(args[&1], :note_id, &1))
    length(fresh)
  end

  # Holds only floor rows (`Indexing.floor_plan/2`): however many a large
  # note took, none has a length or a fingerprint.
  defp floored?(n), do: n.tier != nil and n.floor_rows == n.rows

  # A floor note (fully floored: its keyword rows), or a merged note whose
  # natural chunk count now un-merges under its per-note cap (an upgrade or
  # a raised override; at or below 0.75 x cap, `Indexing.merges?/3`), which a
  # recap pass unmerges.
  #
  # Not a floor note with more text than its cap can hold
  # (`Indexing.never_fits_note_cap?/2`): the promotion's own pass would
  # floor it again, every day. A raised cap makes it eligible again. A
  # parked note never gets here (`busy`).
  defp promotion(n, note_cap) when is_integer(note_cap) and n.tier != nil do
    if Indexing.never_fits_note_cap?(n.span, note_cap),
      do: [],
      else: promotion_args(n, note_cap)
  end

  defp promotion(n, note_cap), do: promotion_args(n, note_cap)

  defp promotion_args(n, note_cap) do
    est = n.chunk_count || max(div(n.span + @chars_per_point - 1, @chars_per_point), 1)
    est = if note_cap, do: min(est, note_cap), else: est
    # A promotion re-embeds the note's whole text: its byte span / 4.
    tok = UsageMeters.estimate_tokens(n.span)

    cond do
      floored?(n) ->
        # `indexed_hash`: the content these numbers are for
        # (`EmbedNote.load_promotion/2`).
        [
          {n,
           %{
             index_budget: "promote",
             indexed_hash: n.embed_hash,
             budget_points: est,
             unmetered: true,
             budget_tokens: tok
           }}
        ]

      is_nil(n.tier) and n.dense == true and n.chunk_count != nil and
          (is_nil(note_cap) or not Indexing.merges?(n.chunk_count, note_cap, true)) ->
        [{n, %{recap: true, budget_points: est, unmetered: true, budget_tokens: tok}}]

      true ->
        []
    end
  end

  # Same #897 backoff stamp as every sweep: a job that dies mid-pass is not
  # re-queued every tick.
  defp enqueue_budget([], _user_id, _args), do: :ok

  defp enqueue_budget(ids, user_id, args) do
    backoff_until = DateTime.add(DateTime.utc_now(), backoff_seconds(), :second)

    {_, _} =
      IndexState.update_all(from(n in Note, where: n.id in ^ids and n.kind == "note"),
        set: [embed_retry_after: backoff_until]
      )

    _ =
      Oban.insert_all(
        Enum.map(ids, fn id ->
          id
          |> args.()
          |> Map.merge(%{note_id: to_string(id), user_id: user_id})
          |> RebuildStaleNote.new(priority: EmbedNote.backfill_priority())
        end)
      )

    :ok
  end

  # Over its user's cap: an override's cap for users who have one, else the
  # tier's. `tier/1` order: an entitled paid subscription, else Free.
  defp over_note_cap_dynamic(tier_caps, overrides) do
    entitled = fn tiers ->
      from(s in Subscription,
        where:
          s.user_id == parent_as(:note).user_id and
            s.status in ^Billing.entitled_statuses() and s.tier in ^tiers,
        select: 1
      )
    end

    overridden = Enum.map(overrides, &elem(&1, 0))

    free =
      dynamic([n], not exists(entitled.(LimitKeys.paid_tier_names())) and ^over(tier_caps.free))

    any_tier =
      Enum.reduce(LimitKeys.paid_tiers(), free, fn tier, acc ->
        dynamic(
          [n],
          ^acc or (exists(entitled.([Atom.to_string(tier)])) and ^over(tier_caps[tier]))
        )
      end)

    by_tier = dynamic([n], n.user_id not in ^overridden and ^any_tier)

    overrides
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.reduce(by_tier, fn {cap, user_ids}, acc ->
      dynamic([n], ^acc or (n.user_id in ^user_ids and ^over(cap)))
    end)
  end

  defp over(cap) when is_integer(cap) and cap > 0 do
    dynamic(
      exists(
        from(c in ChunkPoint,
          where: c.note_id == parent_as(:note).id and c.position >= ^cap,
          select: 1
        )
      )
    )
  end

  defp over(_no_cap), do: dynamic(false)

  # The backstop for `WakeBudgetParked`, which wakes a user's budget-parked
  # notes at the time their bucket can pay (scheduled by the park itself).
  # Here every parked user is woken (and gets a scheduled wake if notes stay
  # parked), so a lost or old-release job costs a delay, never a stuck note.
  defp wake_budget_parked(backoff_until) do
    Enum.each(parked_user_ids(), &wake_user(&1, backoff_until))
  end

  defp parked_user_ids(where \\ true) do
    parked =
      from(n in Note, where: n.kind == "note" and n.embed_budget_parked == true, where: ^where)

    case Repo.maintenance() do
      # No cross-tenant pool (self-host): the per-user scan the sweep uses.
      Repo ->
        Enum.filter(TenantScan.stream_user_ids(), fn user_id ->
          Repo.with_tenant!(user_id, fn -> Repo.exists?(parked) end)
        end)

      maintenance ->
        maintenance.all(from(n in parked, distinct: true, select: n.user_id))
    end
  end

  defp wake_user(user_id, backoff_until) do
    case Engram.Accounts.get_user_with_subscription(user_id) do
      nil -> :ok
      user -> WakeBudgetParked.wake(user, backoff_until)
    end
  end

  # Runs `page.(repo, ids)` over every tenant until each page comes back
  # short: once on the maintenance pool (which sees every tenant) where one
  # is configured, as prod does; else once per user inside that user's
  # tenant.
  #
  # `windowed` asks one id window at a time (`ids`, `IdWindows`), for a
  # predicate no index serves: each statement then reads one window, not
  # the table (#2276). Without it `ids` is nil and the pages page the whole
  # tenant, which only an index-served predicate may do.
  #
  # Never one cross-tenant statement on the app pool. `notes` carries FORCE
  # ROW LEVEL SECURITY, so with no `app.current_tenant` that UPDATE is
  # FILTERED to zero rows and still reports success: the sweep stamps nothing
  # and enqueues nothing on a database full of stale notes, with a green Oban
  # job. That is the #1349 trap — see `Engram.Backfill.TenantScan`. Inside
  # each tenant's context `eligible` needs no `user_id` filter: RLS scopes it.
  # On the per-user path each page is stamped and enqueued in the tenant's
  # transaction; on the maintenance path the stamp commits first, and a lost
  # enqueue costs that note one cooldown window.
  defp scan(page, page_size, handle, windowed?, max_queued \\ nil)

  defp scan(page, page_size, handle, false, _max_queued) do
    case TenantScan.pool() do
      :per_user ->
        Enum.flat_map(TenantScan.stream_user_ids(), fn user_id ->
          sweep_pages(page_size, page_in(user_id, Repo, nil, page, handle))
        end)

      {:fleet, maintenance} ->
        sweep_pages(page_size, page_in(nil, maintenance, nil, page, handle))
    end
  end

  # Windowed. `max_queued`: stop after the window that queued that many jobs.
  defp scan(page, page_size, handle, true, max_queued) do
    {:ok, {counts, _queued}} =
      IdWindows.reduce_all(
        Note,
        {[], 0},
        fn ids, %{repo: repo, user_id: user_id}, {acc, queued} ->
          window = sweep_pages(page_size, page_in(user_id, repo, ids, page, handle))
          queued = queued + Enum.sum(Enum.map(window, &elem(&1, 1)))
          step = if max_queued && queued >= max_queued, do: :halt, else: :cont
          {step, {[window | acc], queued}}
        end,
        batch_size: @window,
        # Each page owns its transaction, as on the unwindowed path.
        fun_in_tenant: false
      )

    counts |> Enum.reverse() |> Enum.concat()
  end

  # One page. Per user: one transaction PER PAGE, inside the user's tenant,
  # so stamp and enqueue stay atomic and no transaction holds a whole
  # backlog (one per user ran past the 15 s checkout deadline on a large
  # backlog, rolled back, and stalled every user after it on every tick).
  # On the maintenance pool the stamp commits on its own, first.
  defp page_in(nil, repo, ids, page, handle),
    do: fn -> page_counts(page.(repo, ids), handle) end

  defp page_in(user_id, repo, ids, page, handle),
    do: fn -> Repo.with_tenant!(user_id, fn -> page_counts(page.(repo, ids), handle) end) end

  # The eligible notes' ids, oldest `updated_at` first. Unwindowed,
  # `notes_reconcile_due_v3` serves it (with `due_only/3`) once IndexVersions
  # is done; over an id window the rows were read by primary key
  # (`IndexVersions.live_notes/1`).
  defp oldest_ids(eligible, limit),
    do: eligible |> order_by([n], asc: n.updated_at) |> limit(^limit) |> select([n], n.id)

  # The fleet sweep with no id window reads `notes_reconcile_due_v3`, which
  # leaves out a budget-parked note whose content is unchanged:
  # `WakeBudgetParked` owns it (a job at the time its bucket can pay, and
  # `wake_budget_parked/1` below, which wakes a paying user's parks in this
  # same run). Without it every sweep read and rejected each parked note
  # (prod: 1,662). The clause is the index predicate's, verbatim, so a generic
  # plan can prove it. A window (a version rollout) or a restore's vault list
  # keeps every park: their version arm rebuilds them.
  defp due_only(query, nil = _ids, nil = _vaults) do
    where(
      query,
      [n],
      fragment(
        "(? IS NOT TRUE OR ? IS DISTINCT FROM ?)",
        n.embed_budget_parked,
        n.embed_hash,
        n.content_hash
      )
    )
  end

  defp due_only(query, _ids, _vaults), do: query

  defp in_vaults(query, nil), do: query
  defp in_vaults(query, vault_ids), do: where(query, [n], n.vault_id in ^vault_ids)

  defp page_counts(rows, handle), do: {length(rows), handle.(rows)}

  # Runs `page` (which returns {rows_found, jobs_queued}) until a page comes
  # back short. Returns the counts of every page.
  defp sweep_pages(page_size, page) do
    {found, _queued} = counts = page.()

    if found < page_size,
      do: [counts],
      else: [counts | sweep_pages(page_size, page)]
  end

  # A version rebuild (content current, older chunker or embed model) goes to
  # RebuildStaleNote, a worker the previous release lacks, so a rolling
  # deploy's old nodes cannot run it metered. Everything else is EmbedNote's.
  # Returns how many jobs were queued. With the Qdrant gate shut a version
  # rebuild is not queued: the note keeps this run's backoff stamp and a later
  # run picks it up.
  defp enqueue_page([], _found), do: 0

  defp enqueue_page(rows, found) do
    {rebuild_rows, embed_rows} = Enum.split_with(rows, &version_rebuild?/1)
    rebuilt = if found.qdrant_open?, do: enqueue_rebuilds(rebuild_rows), else: 0
    user_by_note = Map.new(embed_rows, &{&1.id, &1.user_id})

    # reject_already_queued/2 is what keeps this worker from being a ratchet.
    # The eligibility query filters on content/cooldown and NOT on "is a job
    # already pending" — insert_all disables `unique`. So a note whose job was
    # stuck collected one more job per backoff window: 61,536 jobs for 4,266
    # notes in dev on 2026-08-25, which is what kept the queue from draining.
    #
    # Backfill priority unconditionally: everything this worker finds is
    # catch-up with no user waiting on it, so none of it may outrank a live
    # edit.
    fresh =
      embed_rows
      |> Enum.map(& &1.id)
      |> EmbedNote.reject_already_queued(EmbedNote.backfill_priority())

    _ =
      Oban.insert_all(
        Enum.map(
          fresh,
          &EmbedNote.new_debounced(&1, Map.fetch!(user_by_note, &1),
            priority: EmbedNote.backfill_priority(),
            reason: :reconcile
          )
        )
      )

    # Backstop for the link graph. ExtractNoteLinks is the only note_links
    # writer and is enqueued beside EmbedNote after the write commits, so a
    # note whose embed enqueue was lost most likely lost its link extraction
    # too. Only for notes whose CONTENT changed: a dense-only backfill or a
    # version rebuild leaves the links as they are.
    queued = MapSet.new(fresh)

    relink =
      for r <- embed_rows,
          MapSet.member?(queued, r.id),
          r.embed_hash != r.content_hash,
          do: r.id

    _ =
      Oban.insert_all(
        Enum.map(relink, &ExtractNoteLinks.new_debounced(&1, Map.fetch!(user_by_note, &1)))
      )

    :ok = report_found(rebuild_rows, embed_rows, queued, length(relink), found)
    rebuilt + length(fresh)
  end

  # `[:engram, :reconcile, :found]`, `%{count}`, by `reason` and `missed`:
  # how often the backstop is needed. `missed: true` is a note the event path
  # should have queued and did not: its content changed (or was never
  # indexed), no job is pending for it, its last write is older than the
  # embed debounce can hold that note's job back (`EmbedNote.settle_window_seconds/1`),
  # and no `kick/0` explains this run. Version rebuilds, the dense backfill
  # (`dense_missing`) and the link re-extraction (`relink`) are expected work,
  # never missed. `relink` counts the same notes as `content_stale` and
  # `never_embedded` a second time, so sum notes without it. A boot sweep
  # (`meta.boot`) is not a kick: what it finds can be missed.
  defp report_found(rebuild_rows, embed_rows, queued, relinked, found) do
    missed? = fn row, reason ->
      grace = EmbedNote.settle_window_seconds(Map.get(row, :chunk_count))
      settled_before = DateTime.add(found.now, -grace, :second)

      reason in [:content_stale, :never_embedded] and not found.kick? and
        MapSet.member?(queued, row.id) and
        DateTime.compare(row.updated_at, settled_before) == :lt
    end

    counts =
      Enum.frequencies(
        for(_ <- rebuild_rows, do: {:version, false}) ++
          for(row <- embed_rows, reason = found_reason(row), do: {reason, missed?.(row, reason)}) ++
          List.duplicate({:relink, false}, relinked)
      )

    for {{reason, missed}, count} <- counts do
      :telemetry.execute([:engram, :reconcile, :found], %{count: count}, %{
        reason: reason,
        missed: missed
      })
    end

    :ok
  end

  defp found_reason(%{embed_hash: nil}), do: :never_embedded
  defp found_reason(%{embed_hash: hash, content_hash: hash}), do: :dense_missing
  defp found_reason(_row), do: :content_stale

  defp version_rebuild?(%{embed_hash: hash, content_hash: hash} = row) when hash != nil,
    do: EmbedNote.version_stale?(struct(Note, row), Map.get(row, :paid))

  defp version_rebuild?(_row), do: false

  defp enqueue_rebuilds([]), do: 0

  # In `Rebuild.rebuild_order/1` order, at its per-user priority (paid
  # first, whales last). ponytail: "smallest first" holds within a page;
  # across pages only the priority classes order the queue.
  #
  # A note stale by its model alone (a plan upgrade, `Engram.EmbedModels`)
  # goes last: `upgrade: true` at backfill priority, paced by the rebuild's
  # gate even when the pass is not `on`.
  defp enqueue_rebuilds(rows) do
    upgrades =
      for r <- rows,
          EmbedNote.model_only_stale?(struct(Note, r), Map.get(r, :paid)),
          into: MapSet.new(),
          do: r.id

    # Pending under EITHER worker: an EmbedNote for a version-stale note (a
    # DEK rotation's text guard queues those) rebuilds it too, and two jobs
    # would pay Voyage twice for one note.
    fresh =
      rows
      |> Enum.map(&{&1.id, &1.user_id})
      |> reject_pending(RebuildStaleNote)
      |> reject_pending(EmbedNote)

    {upgrade, version} = Enum.split_with(fresh, &MapSet.member?(upgrades, elem(&1, 0)))
    by_user = Enum.group_by(version, &elem(&1, 1), &elem(&1, 0))

    _ =
      Oban.insert_all(
        for {user_id, priority} <- Rebuild.rebuild_order(Map.keys(by_user)),
            note_id <- Map.fetch!(by_user, user_id) do
          RebuildStaleNote.new(%{note_id: to_string(note_id), user_id: user_id},
            priority: priority
          )
        end ++
          for {note_id, user_id} <- upgrade do
            RebuildStaleNote.new(%{note_id: to_string(note_id), user_id: user_id, upgrade: true},
              priority: EmbedNote.backfill_priority()
            )
          end
      )

    length(fresh)
  end

  # Notes indexed at their current content whose keyword vectors predate the
  # target keyword version (`Rebuild.target_versions/0`): a keyword-encoding change (tokenizer, stemmer,
  # what text is encoded) reaches them here with no operator step, on SaaS and
  # every self-host install. They go to RefreshKeywordVectors, which rewrites only the
  # sparse vectors and never calls the embedder. NOT to EmbedNote: most of
  # these notes also carry a stale `chunker_version`, and EmbedNote would
  # answer that with a full re-embed (see the chunker test in this module's
  # suite).
  #
  # Content-stale notes are left to the sweep above: EmbedNote's full pass
  # stamps the keyword version itself. Same cooldown filter and stamp as above.
  #
  # ponytail: `keyword_version` is unindexed, so this walks every note in id
  # windows each tick while IndexVersions is open (one window per statement,
  # #2276). A partial index on keyword_version would let it page instead.
  #
  # Bounded by `:keyword_refresh_backlog` (default 10,000) pending
  # RefreshKeywordVectors jobs: a keyword bump makes the whole corpus stale at
  # once, and without the cap one tick queued every note (~648k points in
  # prod). Each run tops the backlog up to the cap and stops; notes it did
  # not reach are not stamped, so a later run picks them up (the rollout
  # chain, every 5 min). ponytail: it halts between id windows, so a run can
  # overshoot by up to one window. Returns whether more may remain.
  #
  # `:keyword_refresh` false (a runtime override, else env `KEYWORD_REFRESH`;
  # `RefreshKeywordVectors.enabled?/0`)
  # skips the sweep: nothing queued, nothing stamped, so the next tick after it
  # is back on picks every note up.
  defp sweep_keyword_stale(now, paid, page_size, versions) do
    cap = ServiceConfig.get(:keyword_refresh_backlog, 10_000)

    case RefreshKeywordVectors.enabled?() and
           cap - Engram.Jobs.pending_count(RefreshKeywordVectors, cap) do
      room when is_integer(room) and room > 0 ->
        sweep_keyword_stale(now, paid, page_size, versions, room)

      # The backlog is at its cap: more remains once it drains.
      room when is_integer(room) ->
        true

      false ->
        false
    end
  end

  defp sweep_keyword_stale(now, paid, page_size, versions, room) do
    backoff_until = DateTime.add(now, backoff_seconds(), :second)

    page = fn repo, ids ->
      eligible =
        IndexVersions.content_current_notes(ids)
        |> where(^IndexVersions.keyword_stale_dynamic(versions))
        # A version-stale note gets a full rebuild above, which stamps the
        # keyword version itself.
        |> where(^dynamic([n], not (^IndexVersions.stale_dynamic(versions))))
        # A too-long park (`EmbedNote.parked_until_edited/0`) is keyword-only
        # by design, so its keyword vectors still refresh. ponytail: the stamp
        # below replaces the park with the backoff, so each keyword bump costs
        # such a note one unbilled 400 before it parks again; keep the park
        # in the stamp if those notes ever exist in numbers.
        |> where(
          [n],
          is_nil(n.embed_retry_after) or n.embed_retry_after <= ^now or
            (n.embed_budget_parked == true and exists(paid)) or
            n.embed_retry_after == ^EmbedNote.parked_until_edited()
        )
        |> oldest_ids(page_size)

      # Select-and-stamp in one statement, as the embed sweep does (#897): a
      # note whose resparse keeps failing (a lost Qdrant point 404s
      # `update_vectors`) skips the cooldown window instead of re-entering
      # every tick once its job is discarded. Success stamps
      # `keyword_version`, so a healthy note never comes back.
      {_count, found} =
        IndexState.mirror(
          repo,
          fn ->
            from(n in Note, where: n.kind == "note" and n.id in subquery(eligible))
            |> select([n], {n.id, n.user_id})
            # Clears the budget-park flag too, as the embed sweep's stamp does: a
            # parked note of a paying user stays eligible through the cooldown
            # filter otherwise, and every page would return it again.
            |> repo.update_all(set: [embed_retry_after: backoff_until, embed_budget_parked: nil])
          end,
          fn {_, found} -> Enum.map(found, &elem(&1, 0)) end
        )

      found
    end

    counts = scan(page, page_size, &enqueue_refresh/1, true, room)
    queued = Enum.sum(Enum.map(counts, &elem(&1, 1)))

    Logger.info(
      "reconcile_embeddings: swept keyword-stale notes",
      Metadata.with_category(:info, :search,
        eligible_count: Enum.sum(Enum.map(counts, &elem(&1, 0))),
        total_count: queued
      )
    )

    # Filled the room: more may remain.
    queued >= room
  end

  defp enqueue_refresh(rows) do
    fresh = reject_pending(rows, RefreshKeywordVectors)

    _ =
      Oban.insert_all(
        Enum.map(fresh, fn {note_id, user_id} ->
          RefreshKeywordVectors.new_for_note(note_id, user_id)
        end)
      )

    length(fresh)
  end

  # insert_all ignores `unique`, so without this every tick would stack one
  # more job per note while the queue is behind (the ratchet).
  defp reject_pending(rows, worker) do
    fresh =
      rows
      |> Enum.map(&elem(&1, 0))
      |> then(&Engram.Jobs.reject_pending(worker, &1))
      |> MapSet.new()

    Enum.filter(rows, &MapSet.member?(fresh, elem(&1, 0)))
  end

  # #897 — preemptive cooldown window stamped on every enqueued note (see
  # perform/1), so a crash-poison note is not re-enqueued by the very next
  # run. A healthy note is unaffected: its EmbedNote clears the stamp on
  # success, typically within seconds. A crashed embed is recovered by
  # `Oban.Plugins.Lifeline` and `EmbedNote.CrashGuard` first; this sweep is a
  # third line. Env-driven via `EMBED_RECONCILE_BACKOFF_SECONDS`
  # (runtime.exs); default 30 min. Floored at 6 min, past the rollout chain's
  # 5-minute hop: at or below `now` the stamp no longer removes a note from
  # the next page's query, and the page loop never ends.
  @doc false
  # Also read by `RebuildStaleNote`, which releases this backoff on a note a
  # halted pass skipped.
  @spec backoff_seconds() :: pos_integer()
  def backoff_seconds,
    do: max(Application.get_env(:engram, :embed_reconcile_backoff_seconds, 1_800), 360)
end
