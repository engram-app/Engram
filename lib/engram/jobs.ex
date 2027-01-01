defmodule Engram.Jobs do
  @moduledoc """
  Helpers shared by every bulk enqueue site.

  `Oban.insert_all/2` ignores `unique` (bulk uniqueness is an Oban Pro
  feature), so a bulk caller must drop ids that already have a pending job
  itself. Without that, a sweep that runs while its jobs are still queued
  stacks one more job per id per tick: 61,536 pending jobs for 4,266 notes in
  dev on 2026-08-25.
  """

  import Ecto.Query

  alias Engram.Batch
  alias Engram.Logger.Metadata
  alias Engram.Repo

  require Logger

  # Ids per lookup query. Postgres plans `args->>'note_id' = ANY($1)` as an
  # index probe up to ~50 ids and flips to a scan of `oban_jobs` above that
  # (measured on a 40k-row table: 0.4-2.8 ms vs 23-31 ms). Ten small probes
  # beat one scan that grows with the backlog.
  @chunk 50

  # The one definition of a job that has not started and so can still absorb
  # a newer edit: an enqueue for the same note joins it instead of adding one.
  # A running job is not in it, because it may already have read the previous
  # content. Module attributes, not parameters, so the queries below stay
  # literal for `oban_jobs_pending_note_id_index`'s partial predicate.
  @pending_states ~w(scheduled available retryable)
  @pending_or_executing ["executing" | @pending_states]

  @doc "Oban states of a job that has not started yet. See `@pending_states`."
  @spec pending_states() :: [String.t()]
  def pending_states, do: @pending_states

  # ---------------------------------------------------------------------------
  # Job options: the ONE home of every `unique:` policy, the oban_jobs
  # retention and reindex settings, and suspended-job handling. Workers and
  # enqueue sites call `unique/2`; JobsOptionsSourceTest fails on an inline
  # `unique:` anywhere else in lib/.
  # ---------------------------------------------------------------------------

  # Completed, cancelled and discarded jobs are deleted this long after they
  # finish. Every retained row is read by the queue polls and unique checks;
  # ObanRetentionTest holds every unique period below this unless a table
  # dedupes it. Oban's Pruner never deletes `suspended`: see `suspend_copy/2`.
  @retention_seconds 24 * 3600

  # EmbedNote's debounced dedup: every incomplete state but `executing`. A
  # running pass may already have read the previous content, so a newer edit
  # needs its own job (the rule `reject_pending/3` applies to bulk enqueues).
  # The two passes are safe together: `Indexing` re-checks `content_hash`
  # under `FOR UPDATE` and the stale one rolls back `:superseded` (#2294).
  @embed_pending Enum.map(@pending_states, &String.to_atom/1)

  # Every unique policy, by worker (its `use Oban.Worker` default) or by
  # `{worker, call_site}`. `unique/2` adds `:queue` to a narrowed `fields:`.
  @unique %{
    Engram.Billing.Workers.OverrideExpirySweep => [period: 60, fields: [:worker]],
    Engram.Billing.Workers.PaddleReconcile => [period: 60, fields: [:worker, :args]],
    Engram.Workers.AccountExport => [fields: [:args], period: :infinity],
    # One run a day; the boot insert and the daily cron share it.
    Engram.Workers.AnalyticsPartitions => [period: 86_400, fields: [:worker]],
    Engram.Workers.BackfillLinkKeys => [
      keys: [:user_id],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # One attachment re-seal (or undo) chain at a time; a hop inserts its own
    # successor while executing.
    Engram.Workers.ResealAttachments => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # One paced name-terms backfill chain at a time; a hop inserts its own
    # successor while executing.
    Engram.Workers.BackfillNameTerms => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # One fleet-wide chain: a hop inserts its own successor while executing.
    Engram.Workers.BackfillNoteNames => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # One run fleet-wide, `executing` included: its hops are one snoozed job.
    Engram.Workers.BodyDriftAuditRun => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.BodyRepairRun => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    # Not `executing`: an armed run queues its own next one. The worker's
    # stored state, not this, is what makes the drop run once.
    Engram.Workers.DropKeywordVectors => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.DropDenseVectors => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # One run fleet-wide each, its hops one snoozed job.
    Engram.Workers.FillDense4 => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.CheckDense4 => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.PurgeEmptyPoints => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.RebuildReport => [period: 600, states: :incomplete],
    # As the audit: one run fleet-wide, its hops one snoozed job.
    Engram.Workers.BodyKeepRun => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.BodyStampBackfillRun => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.ToolFolderCleanup => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.BookkeepingCanary => [period: 3000, states: :incomplete],
    Engram.Workers.BookkeepingDrain => [period: 600, states: :incomplete],
    Engram.Workers.CancelReasonMarker => [
      keys: [:user_id, :effective_at],
      states: [:available, :scheduled],
      period: :infinity
    ],
    Engram.Workers.CheckpointNote => [keys: [:note_id], states: :incomplete],
    Engram.Workers.CleanupDeviceAuthWorker => [
      period: 600,
      states: [:available, :scheduled, :executing]
    ],
    Engram.Workers.ConnectionCreated => [keys: [:user_id, :client_id], period: 30 * 24 * 3600],
    Engram.Workers.DailySnapshot => [period: 3000],
    # One shared email per user while it waits. Once it runs, newer access
    # needs its own.
    {Engram.Workers.NewAccessEmail, :more} => [
      keys: [:user_id, :kind],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # OrphanSweep's re-enqueue of a stranded trashed-note delete only
    # (`DeleteNoteIndex.job(note, dedupe: true)`): one open job per note. A
    # completed or discarded one does not block it.
    Engram.Workers.DeleteNoteIndex => [keys: [:note_id], period: :infinity, states: :incomplete],
    Engram.Workers.DataMigrationsRunner => [period: 3000, states: :incomplete],
    Engram.Workers.DrainStrandedTails => [period: 600, states: :incomplete],
    # The daily sweep; one waiting at a time.
    Engram.Workers.TrashPurge => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # A trashed note whose strip raised inside a TrashPurgeOwner batch: one job
    # per note while it is live or discarded, so the batch hands a note off
    # once and Oban's attempts, backoff and discard are its only bookkeeping.
    # A discarded job holds the note until the Pruner deletes it (a day), then
    # the next run tries it again.
    Engram.Workers.TrashPurgeNote => [
      keys: [:note_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :discarded]
    ],
    # A second press in the same second joins the first. Later presses are jobs
    # of their own: each has its own cutoff, and a run that finds nothing is cheap.
    Engram.Workers.EmptyTrash => [
      keys: [:vault_id, :before],
      period: :infinity,
      states: :incomplete
    ],
    # One trim chain: each run schedules the next 5 min out, the hourly cron
    # restarts a lost one.
    Engram.Workers.TrimKeywordFeed => [period: 240, states: [:available, :scheduled]],
    # One reconcile walk queued at a time, whatever its args (a hop inserts
    # its own successor while executing; a second running copy exits on the
    # worker's advisory lock). Review M7.
    Engram.Workers.ReconcileKeywordIndex => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.EmbedNote => [period: 60, keys: [:note_id], states: :incomplete],
    # Period is the caller's settle window (`EmbedNote.job/3`).
    {Engram.Workers.EmbedNote, :debounced} => [keys: [:note_id], states: @embed_pending],
    # The dense pass of a typed edit (`EmbedNoteDense.schedule/3`, which
    # passes its window as the period). Pending only, as above.
    Engram.Workers.EmbedNoteDense => [period: 2_100, keys: [:note_id], states: @embed_pending],
    {Engram.Workers.ExtractNoteLinks, :debounced} => [
      period: 60,
      keys: [:note_id],
      states: [:available, :scheduled]
    ],
    {Engram.Workers.FinalizeRevision, :debounced} => [
      period: 60,
      keys: [:note_id],
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.HealKeyAliases => [
      keys: [:user_id],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.MigrateUserProvider => [
      keys: [:user_id, :target_provider],
      states: :incomplete
    ],
    {Engram.Workers.PersonOriginSync, :backfill_head} => [
      fields: [:worker, :args],
      keys: [:backfill],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ],
    {Engram.Workers.PersonOriginSync, :user} => [period: 300, fields: [:worker, :args]],
    {Engram.Workers.PersonOriginSync, :chain_next} => [
      fields: [:worker, :args],
      keys: [:chain, :after],
      period: 7200,
      states: :all
    ],
    # One normalization chain at a time, whatever its args: a page inserts its
    # own successor while executing, and a retried page must not fork it.
    Engram.Workers.NormalizeFrontmatter => [
      fields: [:worker],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # A start by hand, `executing` included: queued beside a running page it
    # would take the place of that page's successor and end its chain.
    {Engram.Workers.NormalizeFrontmatter, :start} => [
      fields: [:worker],
      period: :infinity,
      states: :incomplete
    ],
    Engram.Workers.ProjectVaultIndex => [keys: [:vault_id], states: :incomplete],
    # Pending only: see `CrdtIndexPersistence` (a running pass already read
    # the older snapshot).
    {Engram.Workers.ProjectVaultIndex, :pending} => [
      keys: [:vault_id],
      states: [:available, :scheduled, :retryable]
    ],
    # Pending only: a running recheck schedules the next one.
    Engram.Workers.RecheckIndexDuplicates => [
      keys: [:vault_id],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.RebuildDryRun => [
      period: :infinity,
      keys: [:user_id],
      states: [:available, :scheduled, :executing, :retryable]
    ],
    Engram.Workers.RebuildStaleNote => [
      period: 3600,
      keys: [:note_id],
      states: [:available, :scheduled]
    ],
    Engram.Workers.ReconcileAttachmentBlobs => [keys: [:vault_id], period: 600],
    Engram.Workers.ReconcileEmbeddings => [
      fields: [:worker, :queue],
      period: 900,
      states: [:available, :scheduled, :retryable]
    ],
    # `mode`: a heal (no mode) and an `n` backfill (`"n"`) never share a
    # slot, so a paused backfill cannot swallow a DEK rotation's heal.
    Engram.Workers.ReconcileNotePayloads => [
      keys: [:user_id, :mode],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.ReencodeEnvelopes => [
      keys: [:user_id],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.RefreshKeywordVectors => [
      period: 3600,
      keys: [:note_id],
      states: [:available, :scheduled]
    ],
    # Period is the caller's repair window (`ExtractNoteLinks`).
    {Engram.Workers.RewriteNoteLinks, :repair} => [
      keys: [:target_id, :old_basename_hmac, :old_path_hmac],
      states: [:available, :scheduled]
    ],
    # One late note's repair of a folder's rename, `repair_key` being a hash of
    # all it depends on. `completed` included: a repair that could change
    # nothing is not run again while the same links stand. Not `executing` (it
    # may lose to the edit that asks), `cancelled` (it did) or `discarded`.
    {Engram.Workers.RewriteNoteLinks, :folder_repair} => [
      keys: [:repair_key],
      states: [:available, :scheduled, :retryable, :completed]
    ],
    Engram.Workers.RotateUserDek => [keys: [:user_id], states: :incomplete],
    # The standby's: an `executing` job may be a dead one (`queue_resume/2`).
    {Engram.Workers.RotateUserDek, :resume} => [
      keys: [:user_id],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    Engram.Workers.RotateUserMasterKey => [keys: [:user_id, :target_version], states: :incomplete],
    Engram.Workers.RotationTextGuard => [
      keys: [:user_id, :dek_version],
      period: :infinity,
      states: [:available, :scheduled, :retryable]
    ],
    # One job per attachment row version (`Engram.Attachments.Verify`), with
    # no time window and `executing` included: a verify that runs or
    # retries for over a minute must not be duplicated and counted by the
    # sweep, or a transient S3 outage could give up on correct bytes.
    # `storage_version_id` is in the key because a restored blob keeps its
    # storage key: its read-back must not lose to the old version's job.
    # Across BOTH verify queues (spec 2026-12-16 section 6): `fields` leaves
    # out `queue`, so a v3 job wrongly inserted on `attachment_verify` still
    # conflicts with its `attachment_verify_v3` copy (`cross_queue: true`,
    # see `unique/2`). The check stays cheap without `queue`: its states
    # exclude `completed`, so `state` alone narrows it to unfinished jobs,
    # and `args @>` can use the GIN `oban_jobs_args_index`.
    Engram.Workers.VerifyAttachment => [
      fields: [:worker, :args],
      cross_queue: true,
      keys: [:attachment_id, :storage_key, :storage_version_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ],
    # One seal per staged session (spec 2026-12-18 section 5), as the verify
    # policy: no time window and `executing` included, so a seal that runs
    # for minutes is never duplicated; `completed` excluded, so a retried
    # staged complete never re-enqueues (it answers the session's status
    # before any insert).
    Engram.Workers.SealAttachment => [
      fields: [:worker, :args],
      keys: [:upload_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ],
    # One job per ChatGPT import link (spec 2026-12-18 section 7.2): no time
    # window and `executing` included, so a re-run of the tool while the job
    # runs adds nothing (the job re-reads the link's results before every
    # file); `completed` excluded, so a re-run after it finished starts one.
    # One copy job per download copy; the agent's repeat calls add none.
    Engram.Workers.CopyAttachment => [
      fields: [:worker, :args],
      keys: [:copy_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ],
    Engram.Workers.ImportRemoteAttachments => [
      fields: [:worker, :args],
      keys: [:link_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ],
    # One sweep chain: each run schedules the next 5 min out, the hourly
    # cron restarts a lost one.
    Engram.Workers.VerifyAttachmentSweep => [period: 240, states: [:available, :scheduled]],
    Engram.Workers.WarmCrdtHeads => [period: 3000, states: :incomplete],
    # Unique among held copies only: the running original is `executing` and
    # must not block its own hold, but a re-run of it (Lifeline rescue, a
    # retry of the completed original) must not hold a second copy, or both
    # are released at once (two DEK rotations overlapping).
    :suspended_copy => [period: :infinity, states: [:suspended]]
  }

  @doc """
  The `unique:` option for `key` (a worker, `{worker, call_site}`, or
  `:none` for an insert that must never dedup), with `overrides` (a
  caller's runtime `period`) merged in.

  A narrowed `fields:` always gets `:queue`, unless the policy sets
  `cross_queue: true` (`cross_queue_keys/0`). Oban's check is `WHERE state IN
  (..) AND inserted_at >= .. AND <one predicate per field>`, and the only
  btree it can use is `(state, queue, ...)`: without `queue` it seq-scans
  oban_jobs (3.8 s per check in prod on 2026-11-03, planner cost 11,016
  against 904 with it). A worker runs on one queue, so dedup is unchanged.
  """
  @spec unique(term(), keyword()) :: keyword() | false
  def unique(key, overrides \\ [])
  def unique(:none, []), do: false

  def unique(key, overrides) do
    {cross_queue?, opts} =
      @unique |> Map.fetch!(key) |> Keyword.merge(overrides) |> Keyword.pop(:cross_queue, false)

    case Keyword.fetch(opts, :fields) do
      {:ok, fields} ->
        if :queue in fields or cross_queue?,
          do: opts,
          else: Keyword.put(opts, :fields, fields ++ [:queue])

      :error ->
        opts
    end
  end

  @doc """
  The unique policies that dedupe across queues on purpose (`cross_queue:
  true`): their narrowed `fields` leave out `queue`. Each says why in
  `@unique`, and why its check stays cheap without the queue btree.
  """
  @spec cross_queue_keys() :: [term()]
  def cross_queue_keys,
    do: for({key, opts} <- @unique, Keyword.get(opts, :cross_queue, false), do: key)

  @doc "Every unique policy key (ObanRetentionTest walks them)."
  @spec unique_keys() :: [term()]
  def unique_keys, do: Map.keys(@unique)

  # `Oban.Plugins.Lifeline` puts a job still `executing` after this long back
  # to `available`. It must outlast every worker's `timeout/1`, or a run that
  # uses its whole budget is rescued while still running and started twice.
  # Seven workers used to sit at exactly 60 min, equal to this (AccountExport,
  # CleanupVault, RotateUserMasterKey, RotateUserDek, MigrateUserProvider,
  # BackfillCrdtState, BackfillCrdtHead); they now take `longest_timeout/0`.
  #
  # Kept at Oban's 60 min, not raised: it is also how long a job a deploy or
  # an OOM kill cut stays `executing`. Attachment verify calls a row stuck at
  # 75 min (`Verify.stuck_after_seconds/0`, and the prod Grafana alert at
  # 4500 s), so a later rescue pages on every deploy that cuts a verify, and
  # an orphaned embed waits that much longer for its vectors.
  # ObanLifelineTest holds both bounds.
  @lifeline_rescue_after :timer.minutes(60)

  # The longest `timeout/1` a worker may have: under the rescue by more than
  # Lifeline's 1 min interval plus the kill's ack.
  @longest_timeout :timer.minutes(55)

  @doc "The longest `timeout/1` any worker may return, in milliseconds."
  # No `@spec` on these two: constant bodies make pos_integer() a dialyzer
  # `contract_supertype` (as `retention_seconds/0`).
  def longest_timeout, do: @longest_timeout

  @doc "Milliseconds `Oban.Plugins.Lifeline` waits before rescuing an `executing` job."
  def lifeline_rescue_after, do: @lifeline_rescue_after

  @doc "Seconds a finished job is kept before the Pruner deletes it."
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Rebuild.build_versions/0`).
  def retention_seconds, do: @retention_seconds

  @doc """
  `Oban.Reindexer` options. oban_jobs is a queue table: every row is
  pruned within a day and VACUUM never shrinks a btree or GIN (prod
  2026-11-03: 73 MB of index for 17 MB of rows). `REINDEX INDEX
  CONCURRENTLY` blocks no insert, fetch or update.

    * `indexes`: every index oban_jobs has (ObanReindexerTest checks the
      migrated schema). Oban's default names `oban_jobs_meta_index`, which
      we dropped, so it would fail every run.
    * `schedule`: daily 10:37 UTC (weekly was too rare for a table that
      turns over every day), inside the 10:00-11:15 window, on a
      minute no cron uses (ObanReindexerTest).
    * `timeout`: per statement; Oban's 15 s default is short for the GIN.

  The list ends with `extra_reindex/0`, indexes of other churn tables.

  Needs MAINTAIN on every listed table for the runtime role (migrations
  20261103200000, 20261216120000). A run cut short leaves an invalid
  `*_ccnew` copy only the table owner can drop (Oban drops its own
  `oban_jobs*` ones, never another table's):
  `docs/context/oban-jobs-reindex.md`.
  """
  @spec reindexer() :: keyword()
  def reindexer do
    [
      schedule: "37 10 * * *",
      timeout: :timer.minutes(10),
      indexes: ~w(
        oban_jobs_pkey
        oban_jobs_args_index
        oban_jobs_state_queue_priority_scheduled_at_id_index
        oban_jobs_pending_note_id_index
        oban_jobs_state_cancelled_at_index
        oban_jobs_state_discarded_at_index
        oban_jobs_embed_note_note_id_index
        oban_jobs_rewrite_note_links_old_basename_hmac_index
        oban_jobs_trash_purge_owner_user_id_index
      ) ++ extra_reindex()
    ]
  end

  @doc """
  Indexes outside oban_jobs the daily run also rebuilds (SQL phase 2, C6).
  `embedding_cache` turns over every 72 h (prod 2026-12-12: 1.96M rows
  churned for 15.5k live, a 47 MB pkey), so a one-off REINDEX would regrow.
  """
  @spec extra_reindex() :: [String.t()]
  def extra_reindex, do: ~w(embedding_cache_pkey)

  @doc """
  `conf` (the `:engram, Oban` env) with the oban_jobs table plugins added:
  the Pruner (`retention_seconds/0`) and the Reindexer (`reindexer/0`), and
  Lifeline given its `rescue_after` (`lifeline_rescue_after/0`).
  A node with `plugins: false` (web) gets none of them.
  """
  @spec oban_config(keyword()) :: keyword()
  def oban_config(conf) do
    case Keyword.get(conf, :plugins) do
      plugins when is_list(plugins) ->
        table_plugins = [
          {Oban.Plugins.Pruner, max_age: @retention_seconds},
          {Oban.Reindexer, reindexer()}
        ]

        plugins = Enum.map(plugins, &lifeline_with_rescue_after/1)

        Keyword.put(conf, :plugins, plugins ++ table_plugins)

      _false ->
        conf
    end
  end

  # Both names: Oban 2.24 deprecates `Oban.Plugins.Lifeline` for
  # `Oban.Lifeline`, and a config moved to the new name must keep the value.
  @lifelines [Oban.Plugins.Lifeline, Oban.Lifeline]

  defp lifeline_with_rescue_after(mod) when mod in @lifelines,
    do: {mod, rescue_after: @lifeline_rescue_after}

  defp lifeline_with_rescue_after({mod, opts}) when mod in @lifelines,
    do: {mod, Keyword.put_new(opts, :rescue_after, @lifeline_rescue_after)}

  defp lifeline_with_rescue_after(other), do: other

  @doc """
  Parks a copy of `job` as `suspended`, tagged `meta.held = tag`, and returns
  `:ok`. Oban never stages or fetches a suspended job, so it writes nothing
  while it waits (a snooze rewrites the row every wake, a non-HOT UPDATE).
  `release_suspended/1` frees it. Not pruned: a held job is real work, so the
  holder must release it (the count is
  `engram_prom_ex_oban_queue_length_count{state="suspended"}`).
  """
  @spec suspend_copy(Oban.Job.t(), String.t()) :: :ok
  def suspend_copy(%Oban.Job{} = job, tag) do
    changeset =
      Oban.Job.new(job.args,
        worker: job.worker,
        queue: job.queue,
        priority: job.priority,
        max_attempts: job.max_attempts,
        meta: Map.put(job.meta || %{}, "held", tag),
        tags: job.tags || [],
        unique: unique(:suspended_copy)
      )

    # `state` is a permitted field but not in `Oban.Job.new/2`'s option
    # typespec, so it is set on the changeset (dialyzer read the option as
    # a call that never returns).
    _job = Oban.insert!(Ecto.Changeset.put_change(changeset, :state, "suspended"))
    :ok
  end

  @doc "Deletes the `tag` copy of `job` (same worker and args) `suspend_copy/2` parked."
  @spec drop_suspended(Oban.Job.t(), String.t()) :: non_neg_integer()
  def drop_suspended(%Oban.Job{worker: worker, args: args}, tag) do
    {count, _} =
      from(j in suspended_query(tag), where: j.worker == ^worker and j.args == ^args)
      |> Repo.delete_all()

    count
  end

  # Held copies one release makes available. Prod once had 801 held copies:
  # all at once is a burst of Qdrant writes and DB updates. The hourly
  # release drains the rest over the next runs.
  @release_per_run 200

  @doc """
  Makes up to `limit` `tag` copies available now, oldest first. Returns how
  many. The holder's cron calls it each run until it returns 0.
  """
  @spec release_suspended(String.t(), pos_integer()) :: non_neg_integer()
  def release_suspended(tag, limit \\ @release_per_run) do
    ids = from(j in suspended_query(tag), order_by: j.id, limit: ^limit, select: j.id)

    # The outer query re-checks `suspended`: Postgres re-evaluates only the
    # outer predicate on a row a concurrent release just changed, so two
    # overlapping releases never free (and run) one job twice.
    {count, _} =
      from(j in suspended_query(tag), where: j.id in subquery(ids))
      |> Repo.update_all(set: [state: "available", scheduled_at: DateTime.utc_now()])

    count
  end

  @doc """
  Releases every job `suspend_copy/2` (or an operator) parked under `tag`, as
  `scheduled` from `start` at `per_second` jobs a second (job n at
  `start + n * 1000 / per_second` ms, by id), each with its attempts (and
  `attempted_at`) reset.
  For held work that was failing on a provider limit rather than on itself,
  such as legal notices (`LegalNoticeEmail.release_held/1`). One statement.
  Returns the rows released.
  """
  @spec release_suspended_paced(String.t(), DateTime.t(), pos_integer()) :: non_neg_integer()
  def release_suspended_paced(tag, %DateTime{} = start, per_second)
      when is_integer(per_second) and per_second > 0 do
    ranked =
      from(j in suspended_query(tag),
        select: %{id: j.id, slot: over(row_number(), order_by: j.id)}
      )

    # The outer `suspended` re-check: as `release_suspended/2`.
    {count, _} =
      from(j in Oban.Job,
        join: r in subquery(ranked),
        on: r.id == j.id,
        where: j.state == "suspended",
        update: [
          set: [
            state: "scheduled",
            attempt: 0,
            # Unattempted again, so `LegalNoticeEmail.next_slot/0` counts
            # these slots and a later fan-out queues behind them.
            attempted_at: nil,
            scheduled_at:
              fragment(
                "?::timestamp + ((? - 1) * 1000 / ?) * interval '1 millisecond'",
                # oban_jobs timestamps are UTC `timestamp`, no zone.
                ^DateTime.to_naive(start),
                r.slot,
                ^per_second
              )
          ]
        ]
      )
      |> Repo.update_all([])

    count
  end

  defp suspended_query(tag),
    do:
      from(j in Oban.Job,
        where: j.state == "suspended" and fragment("?->>'held' = ?", j.meta, ^tag)
      )

  @doc """
  Lower to `priority` every job in `query` ranked worse than it, so a live
  enqueue is not swallowed by a backfill job queued earlier (Oban fetches
  `priority ASC`). A nil `priority` is a no-op. Returns the rows updated.
  """
  @spec promote(Ecto.Queryable.t(), non_neg_integer() | nil) :: non_neg_integer()
  def promote(_query, nil), do: 0

  def promote(query, priority) do
    {count, _} =
      query |> where([j], j.priority > ^priority) |> Repo.update_all(set: [priority: priority])

    count
  end

  @doc """
  `Oban.insert/1` that, when a unique conflict keeps an earlier pending job
  ranked worse than this one, promotes that job (`promote/2`) instead of
  leaving a live write behind a bulk one. A job that already started is
  left alone.
  """
  @spec insert_promoting(Ecto.Changeset.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def insert_promoting(changeset) do
    case Oban.insert(changeset) do
      {:ok, %Oban.Job{conflict?: true, id: id} = job} when is_integer(id) ->
        {:ok, promote_job(job, Ecto.Changeset.get_field(changeset, :priority))}

      other ->
        other
    end
  end

  @doc """
  Runs `queue`, which announces something already done (a token minted, a key
  created), so it may never fail the caller: a raise, exit or throw is logged
  as `event`.
  """
  @spec never_fail(String.t(), (-> term())) :: :ok
  def never_fail(event, queue) when is_function(queue, 0) do
    _ = queue.()
    :ok
  catch
    kind, reason ->
      Logger.error(
        event,
        Metadata.with_category(:error, :auth,
          kind: kind,
          reason: Metadata.safe_reason(reason)
        )
      )

      :ok
  end

  @doc "Job `id` while it has not started (`pending_states/0`)."
  @spec pending_job(pos_integer()) :: Ecto.Query.t()
  def pending_job(id), do: from(j in Oban.Job, where: j.id == ^id and j.state in ^@pending_states)

  @doc """
  Lowers a unique conflict's `job` to `priority` when it ranks worse and has
  not started (`promote/2`); returns the job as it now stands. Skips the
  UPDATE when the held rank is already as good.
  """
  @spec promote_job(Oban.Job.t(), non_neg_integer() | nil) :: Oban.Job.t()
  def promote_job(%Oban.Job{id: id, priority: held} = job, priority) do
    if is_integer(priority) and priority < held and promote(pending_job(id), priority) == 1,
      do: %{job | priority: priority},
      else: job
  end

  @doc """
  `note_ids` minus those with a pending job of `worker`. Order kept.

  Options:
    * `:executing` — whether a running job counts as pending (default true).
      `EmbedNote` passes false: a running embed may be reading content that
      has since changed, so the new job is not a duplicate.
    * `:promote_to` — lower the priority of matching pending jobs ranked
      worse than this, so a live enqueue is not swallowed by a backfill job
      queued earlier at priority 9. Oban fetches `priority ASC`.

  Backed by `oban_jobs_pending_note_id_index` on `((args->>'note_id'),
  worker)`. The key and the states are SQL literals here, not parameters, or
  the planner cannot match the index's expression and partial predicate.

  Not a uniqueness guarantee: two callers racing between this read and their
  inserts can both insert. That is a bounded duplicate, not a ratchet.
  """
  @spec reject_pending(module(), [term()], keyword()) :: [term()]
  def reject_pending(worker, note_ids, opts \\ [])

  def reject_pending(_worker, [], _opts), do: []

  def reject_pending(worker, note_ids, opts) do
    executing? = Keyword.get(opts, :executing, true)
    promote_to = Keyword.get(opts, :promote_to)

    pending =
      note_ids
      |> Enum.map(&to_string/1)
      |> Enum.chunk_every(@chunk)
      |> Enum.flat_map(&pending_ids(pending_query(inspect(worker), &1, executing?), promote_to))
      |> MapSet.new()

    Enum.reject(note_ids, &MapSet.member?(pending, to_string(&1)))
  end

  @doc """
  `note_ids` minus those with a `worker` job that is pending, running or
  discarded and not yet pruned: `reject_pending/3` plus the `discarded`
  rows, for a worker whose `unique` policy also dedupes on `:discarded`
  (`Engram.Workers.TrashPurgeNote`). Order kept.
  """
  @spec reject_held(module(), [term()]) :: [term()]
  def reject_held(worker, note_ids) do
    case reject_pending(worker, note_ids) do
      [] ->
        []

      left ->
        discarded =
          left
          |> Enum.map(&to_string/1)
          |> Enum.chunk_every(@chunk)
          |> Enum.flat_map(&pending_ids(discarded_query(inspect(worker), &1), nil))
          |> MapSet.new()

        Enum.reject(left, &MapSet.member?(discarded, to_string(&1)))
    end
  end

  @doc """
  Puts `user_id`'s `worker` job at `at`, or moves a pending one EARLIER
  (`LEAST`), never later. One plain UPDATE, then an INSERT if it matched
  nothing, never Oban's unique insert (its advisory lock would last to the end
  of a caller's transaction). The UPDATE comes first and always writes: it
  locks the pending job, so Oban cannot start it before a caller's transaction
  commits what that job must see.

  Two callers racing past the UPDATE insert two jobs, so `worker` must
  tolerate a second run. A running job does not count: it schedules its own
  successor.
  """
  @spec schedule_for_user(module(), Ecto.UUID.t(), DateTime.t()) :: :ok
  def schedule_for_user(worker, user_id, %DateTime{} = at) do
    {moved, _} =
      worker
      |> pending_for_user(user_id)
      |> update([j], set: [scheduled_at: fragment("LEAST(?, ?)", j.scheduled_at, ^at)])
      |> Repo.update_all([])

    _ =
      if moved == 0, do: {:ok, _} = Oban.insert(worker.new(%{user_id: user_id}, scheduled_at: at))

    :ok
  end

  @doc "`worker`'s jobs for `user_id` that have not started (`pending_states/0`)."
  @spec pending_for_user(module(), Ecto.UUID.t()) :: Ecto.Query.t()
  def pending_for_user(worker, user_id) do
    from(j in Oban.Job,
      where:
        j.worker == ^inspect(worker) and j.state in ^@pending_states and
          fragment("? @> ?", j.args, type(^%{"user_id" => user_id}, :map))
    )
  end

  @doc """
  Inserts `changesets` with `Oban.insert_all/1`, `Engram.Batch.insert_rows/0`
  per statement. Raises on a database error, so a caller inside a transaction
  rolls the jobs back with its other writes. Like `reject_pending/3`'s
  callers, it ignores `unique` (bulk uniqueness is Oban Pro): drop
  already-pending ids first. Returns the number of changesets inserted.
  """
  @spec insert_chunked([Ecto.Changeset.t()]) :: non_neg_integer()
  def insert_chunked(changesets) do
    changesets
    |> Enum.chunk_every(Batch.insert_rows())
    |> Enum.each(&Oban.insert_all/1)

    length(changesets)
  end

  @doc """
  The `note_id` arg of every `worker` job for `vault_id` in one of `states`
  (Oban state names, e.g. `~w(available executing retryable)`), as
  `{ids, capped?}`. Reads at most `limit` ids (default
  `Engram.Batch.quiescence_cap/0`), lowest job id first so the subset is
  stable between calls; a storm backlog is 10k+ ids. `capped?` is true when
  more existed than were returned: the caller must then treat the answer as
  "not settled", because the unread jobs may be owed.
  """
  @spec pending_note_ids_for_vault(module(), String.t(), [String.t()], pos_integer()) ::
          {[String.t()], boolean()}
  def pending_note_ids_for_vault(worker, vault_id, states, limit \\ Batch.quiescence_cap()) do
    ids =
      from(j in Oban.Job,
        where: j.worker == ^inspect(worker),
        where: j.state in ^states,
        where: fragment("? ->> 'vault_id'", j.args) == ^to_string(vault_id),
        order_by: [asc: j.id],
        limit: ^(limit + 1),
        select: fragment("? ->> 'note_id'", j.args)
      )
      |> Repo.all()

    {Enum.take(ids, limit), length(ids) > limit}
  end

  @doc """
  The vault's `worker` jobs that are pending or running, as `%{id, state,
  args}`, oldest first.
  """
  @spec unfinished_for_vault(module(), String.t()) ::
          [%{id: pos_integer(), state: String.t(), args: map()}]
  def unfinished_for_vault(worker, vault_id) do
    Repo.all(
      from(j in for_vault(worker, vault_id),
        where: j.state in ^["executing" | @pending_states],
        order_by: [asc: j.id],
        select: map(j, [:id, :state, :args])
      )
    )
  end

  @doc "The state of the vault's newest `worker` job, nil when there is none."
  @spec last_state_for_vault(module(), String.t()) :: String.t() | nil
  def last_state_for_vault(worker, vault_id) do
    # No LIMIT: it can make the planner walk every job by id instead.
    from(j in for_vault(worker, vault_id), order_by: j.id, select: j.state)
    |> Repo.all()
    |> List.last()
  end

  # `@>` so the GIN `oban_jobs_args_index` serves it.
  defp for_vault(worker, vault_id) do
    from(j in Oban.Job,
      where: j.worker == ^inspect(worker),
      where: fragment("? @> ?", j.args, ^%{vault_id: vault_id})
    )
  end

  @doc """
  How many `worker` jobs are pending (scheduled, available, executing or
  retryable), counted up to `cap` (the scan stops there).
  """
  @spec pending_count(module(), pos_integer()) :: non_neg_integer()
  def pending_count(worker, cap) do
    jobs =
      from(j in Oban.Job,
        where: j.worker == ^inspect(worker),
        where: j.state in ~w(scheduled available executing retryable),
        limit: ^cap,
        select: j.id
      )

    from(j in subquery(jobs), select: count()) |> Repo.one()
  end

  @doc false
  def pending_query_for_test(worker, wanted, executing?),
    do: pending_query(worker, wanted, executing?)

  # The states stay literals in each clause (not a parameter), so the planner
  # can match `oban_jobs_pending_note_id_index`'s partial predicate.
  defp pending_query(worker, wanted, true),
    do: where(note_jobs_query(worker, wanted), [j], j.state in @pending_or_executing)

  defp pending_query(worker, wanted, false),
    do: where(note_jobs_query(worker, wanted), [j], j.state in @pending_states)

  defp discarded_query(worker, wanted),
    do: where(note_jobs_query(worker, wanted), [j], j.state == "discarded")

  # `worker`'s jobs whose `args.note_id` is in `wanted`, any state.
  defp note_jobs_query(worker, wanted) do
    from(j in Oban.Job,
      where: j.worker == ^worker,
      where: fragment("? ->> 'note_id'", j.args) in ^wanted
    )
  end

  defp pending_ids(query, promote_to) do
    rows = query |> select([j], {fragment("? ->> 'note_id'", j.args), j.priority}) |> Repo.all()

    # The UPDATE only runs when something pending is ranked worse; the common
    # case stays one query.
    _ =
      if promote_to && Enum.any?(rows, fn {_, priority} -> priority > promote_to end),
        do: promote(query, promote_to)

    Enum.map(rows, &elem(&1, 0))
  end

  @doc """
  The one capped exponential wait: `base` doubled `step` times, capped at
  `cap`, plus up to a `jitter` share more (`Oban.Backoff.jitter/2`, only
  ever adding). Used for Oban backoffs and growing snoozes alike.
  """
  @spec capped_backoff(pos_integer(), non_neg_integer(), pos_integer(), float()) ::
          pos_integer()
  def capped_backoff(base, step, cap, jitter \\ 0.0) do
    # Past 2^32 every base is over any cap; bound it before Integer.pow.
    (base * Integer.pow(2, min(step, 32)))
    |> min(cap)
    |> Oban.Backoff.jitter(mode: :inc, mult: jitter)
    # Oban specs jitter/2 as number(); it returns an integer for an integer
    # input, so this is a no-op that keeps our pos_integer() contract honest.
    |> trunc()
  end
end
