defmodule Engram.Rebuild do
  @moduledoc """
  The one-time v5 index rebuild: its switch, the dry-run manifest and the
  spend ledger (chunker v5 plan, Task 16.1).

  ## The switch

  `INDEX_REBUILD` (`:index_rebuild`) is `off` (default), `dry_run` or `on`.

    * `off`: nothing here runs and nothing here is queried. Every index
      version check (`target_versions/0`) uses the pinned versions, which
      equal today's build, so main behaves exactly as before. A later stamp
      bump (PR-17) rebuilds nothing until the operator says so.
    * `dry_run`: `Engram.Workers.RebuildDryRun` plans every stale note into
      `rebuild_manifest`, then seals: the per-vault pinned `avgdl` and the
      ledger budget. No Voyage call, no Qdrant call. Version rebuilds stay
      gated as under `off`.
    * `on`: version checks target the build's versions, every keyword encode
      reads the pinned `avgdl`, and every version rebuild's Voyage tokens are
      debited against the ledger (`spend/2`). A debit past the budget halts
      the pass: `mode/0` then reads `:off`, so queued rebuilds skip, until an
      operator sets a new budget (`set_budget/1`). With no budget at all,
      `on` reads `:off` too.

  ## One ledger per chunker version

  The ledger names the build's chunker version it was sealed for. A ledger
  of an older pass is not a budget: `mode/0` reads `:off` until a dry run at
  the new version seals one (or `set_budget/1` does). So with `INDEX_REBUILD`
  left `on` after a pass, as prod does, turning on `:chunk_2x` (chunker 6)
  spends nothing on what that pass left over. The dry run first drops the
  old pass's manifest, pins and ledger (`drop_old_pass/0`): it would
  otherwise skip every note they name and keep their budget.

  Resuming is `on` plus a budget (`set_budget/1`) plus
  `Engram.Workers.ReconcileEmbeddings.kick/0`: the per-note version stamps
  say what is left, and the kick queues it within about a minute. The jobs
  a halted pass skipped released their notes' sweep backoff
  (`Engram.Workers.RebuildStaleNote`), and one caught mid-flight retries
  after 60 s. Without the kick the next reconcile run (the rollout chain
  every 5 minutes while IndexVersions is open) picks the notes up. Either
  way a note the halt released is queued only once fewer than 5,000 rebuild
  jobs are pending (`ReconcileEmbeddings`); until then the queue is full.

  ## Pricing by plan

  The manifest records each note's plan doc model (`Engram.EmbedModels`),
  and the budget and every debit count cost in voyage-4-large tokens: a
  Free note's voyage-4-lite tokens weigh a sixth (`EmbedModels.large_tokens/2`).
  So `budget_tokens` times $0.12/M is the pass's budget in dollars. The
  drift park and the token bucket count raw tokens.

  ## Other writers while `on` (Task 16.4)

  A DEK rotation (`RotateUserDek`) is held (`hold/1`) and writes nothing
  until the switch leaves `on` (`holding?/0`, a budget halt still holds).
  A rename makes no Qdrant write at all (R3a). The recap cron (`IndexCapMaintenance`)
  is already a no-op.

  ## Pacing (Task 16.2)

  While `on`, each `RebuildStaleNote` job waits (`gate/1`) for two things:
  room in the maintenance token bucket (`:rebuild_tokens_per_minute`,
  default 150,000 Voyage tokens a minute, debited by each response's
  `usage.total_tokens`), and a Qdrant that is
  keeping up (green, optimizer ok, at most 100 queued updates,
  `:rebuild_max_queued_points` points awaiting optimization, and disk under
  `:rebuild_max_disk_percent`, `qdrant_pace/1`). The keyword sweep's
  in-place rewrite (`RefreshKeywordVectors`) waits on `qdrant_pace/1` too,
  in every mode. A job gated again snoozes longer (`gate_snooze/1`). The
  reconcile sweep queues the pass by `rebuild_order/1`: paid users first,
  then active Free users smallest first, then inactive Free, and the users
  in `:rebuild_last_users` (the whales) last.
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Backfill.TenantScan
  alias Engram.Billing
  alias Engram.Cache
  alias Engram.EmbedModels
  alias Engram.KeywordIndex
  alias Engram.KeywordStore.SparseGap
  alias Engram.Logger.Metadata
  alias Engram.Notes.IndexState
  alias Engram.Notes.Note
  alias Engram.Parsers.Markdown
  alias Engram.Rebuild.{Manifest, ManifestVault}
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.{Flags, Overrides}
  alias Engram.UsageMeters
  alias Engram.Vector.Qdrant
  alias EngramWeb.RateLimiter

  require Logger

  # The last versions every install rebuilds automatically, without the
  # switch: the stamps prod notes carry before the v5 pass (chunker 3,
  # keyword 2). The build is at 5 / 5 (PR-17, phrase pairs, then dropped); that waits
  # for `on`. Once a pass has completed, `off` targets the newest one
  # (`newest_completed/0`); the pins only serve installs that never ran v5.
  # `:rebuild_pinned_versions` is a test seam only (no env var, set by
  # `test_helper.exs` to the build's versions so the suite runs pins == build).
  @pinned {3, 2}

  # Spec guards: the budget is 1.15x the manifest, and a note parks once it
  # costs over 1.5x its estimate AND over 50,000 tokens.
  @budget_pct 115
  @drift_pct 150
  @drift_floor 50_000

  @meter_key {__MODULE__, :tokens}
  @paced_key {__MODULE__, :paced}

  # The maintenance token bucket (spec pass guard): Voyage tokens a minute.
  @tpm_key "voyage_maintenance_tpm"
  @tpm_tokens 150_000

  # The chunker of a ledger row written before it named one.
  @unnamed_ledger 5
  # A pass over notes stamped below this writes every point fresh (the v5
  # payload), so an edit's reused points must not lift the stamp past it.
  @fresh_below 5
  @tpm_window_ms 60_000
  # A gated job's first snooze, the ceiling its growing snooze reaches, and
  # the Qdrant update-queue ceiling.
  @gate_snooze 30
  @gate_snooze_max 600
  @max_update_queue 100
  # The maintenance disk gate's lead over the user-write preflight (`disk_full?/0`).
  @user_headroom_points 5
  # `:rebuild_max_disk_percent` at this value pauses, whatever the disk reads.
  @pause_percent 1
  # "Active" Free users for the order: seen within this many days.
  @active_days 30

  # `meta.held` of the jobs `hold/1` parks (`Engram.Jobs.suspend_copy/2`).
  @held_tag "rebuild"

  @type mode :: :off | :dry_run | :on
  # A note or any map naming one and its owner (a `%Note{}` qualifies).
  @type note_ref :: %{
          required(:id) => Ecto.UUID.t(),
          required(:user_id) => Ecto.UUID.t(),
          optional(atom()) => any()
        }

  @spec mode() :: mode()
  def mode do
    case switch() do
      "dry_run" -> :dry_run
      "on" -> on_mode()
      _off -> :off
    end
  end

  defp on_mode, do: if(halted?(), do: :off, else: :on)

  # The setting. Where a flags file owns it, `on` counts at the 2x chunker only
  # when that file says `on`: a file that turns on `chunk_2x` without
  # `index_rebuild` would otherwise fall back to the env's `on` (prod's, left
  # from the v5 pass) and could start a paid pass nobody approved.
  defp switch do
    value = ServiceConfig.get(:index_rebuild, "off")

    if value == "on" and Markdown.two_x?() and Overrides.managed?(:index_rebuild) and
         Flags.fetch(:index_rebuild) != {:ok, "on"},
       do: "off",
       else: value
  end

  @doc "`{chunker, keyword}` floor `off` and `dry_run` target before any newer pass completes: prod's pre-v5 stamps."
  # No `@spec`, as `build_versions/0`.
  def pinned_versions, do: @pinned

  @doc "`{chunker, keyword}` versions of this build."
  # No `@spec`: the versions are literals, so any integer spec
  # is a dialyzer `contract_supertype` (as `Repo.tenant_tables/0`).
  def build_versions, do: {Markdown.chunker_version(), KeywordIndex.version()}

  @doc """
  `{chunker, keyword}` versions every index version check rebuilds up to:
  the build's while `on`, else the newest completed pass, never below the
  pins (and never above the build: a rollback build older than a pin keeps
  its own). The ONE accessor: the reconcile
  sweep, `EmbedNote.version_stale?/1`, `RefreshKeywordVectors` and
  `IndexVersions` all read it.
  """
  @spec target_versions() :: {pos_integer(), pos_integer()}
  def target_versions do
    {chunker, keyword} = build_versions()

    if mode() == :on do
      {chunker, keyword}
    else
      {pin_chunker, pin_keyword} = ServiceConfig.get(:rebuild_pinned_versions, pinned_versions())
      pins = {min(chunker, pin_chunker), min(keyword, pin_keyword)}

      case newest_completed() do
        nil ->
          pins

        {done_chunker, done_keyword} ->
          {max(done_chunker, elem(pins, 0)), max(done_keyword, elem(pins, 1))}
      end
    end
  end

  # The newest completed pass (`IndexVersions.newest_completed/1`), so `off`
  # is the steady state after a pass and stays so across the next bump: an
  # edit is stamped with the versions the last pass proved, never back down
  # to the pins. An install that never ran the v5 pass has only pre-v5 rows
  # (or none) and keeps the pins, so its old notes stay current and nothing
  # re-embeds. Cached as the halt flag (`:rebuild`, 30 s): every embed reads it.
  defp newest_completed do
    Cache.fetch(:rebuild, :newest_completed, fn ->
      Engram.DataMigrations.IndexVersions.newest_completed(build_versions())
    end)
  end

  @doc """
  True when a `chunker_version` or `keyword_version` stamp is behind `target`.
  NULL predates the stamp (or was cleared to force a rebuild), so it is
  behind; a NEWER stamp is current, so a rollback rebuilds nothing.
  """
  @spec behind?(integer() | nil, pos_integer()) :: boolean()
  def behind?(nil, _target), do: true
  def behind?(version, target), do: version < target

  @doc """
  The `{chunker, keyword}` stamp a full index pass of `note` writes: the
  target, except where the pass kept points in place (`reused?`) while that
  stamp was behind (#2199). A reused point still holds the vectors it was
  built with, so its stamp stays behind and that version's own heal runs:

    * keyword: `Engram.Workers.RefreshKeywordVectors` re-encodes every point
      in place, with no embedder call.
    * chunker, only while `on` and below v5: the v5 rebuild rewrites the
      note, copying dense vectors from the old points, on the ledger. Under
      `off`, and from v5 up, the target is stamped: a reused point's text
      already matches the current chunker by fingerprint, and staying behind
      would loop the version rebuild.

  `how` says what the pass did, by name:

    * `:laid_out`: the chunker version it cut its chunks at. When the target
      moved to other sizes during the pass, it wins: readers of stored points
      cut the note at its stamp (`Markdown.sizes/1`).
    * `:sparse?`: false when it skipped the sparse store, which the keyword
      stamp records (`Engram.KeywordStore.SparseGap`).
  """
  @spec pass_stamp(map(), boolean(), laid_out: integer() | nil, sparse?: boolean()) ::
          {integer() | nil, integer() | nil}
  def pass_stamp(note, reused?, how \\ []) do
    how = Keyword.validate!(how, laid_out: nil, sparse?: true)
    laid_out = how[:laid_out]
    {target, keyword} = target_versions()

    chunker =
      if laid_out && Markdown.sizes(laid_out) != Markdown.sizes(target),
        do: laid_out,
        else: target

    old_chunker = Map.get(note, :chunker_version)
    old_keyword = Map.get(note, :keyword_version)

    {if(reused? and mode() == :on and behind?(old_chunker, min(chunker, @fresh_below)),
       do: old_chunker,
       else: chunker
     ),
     if(reused? and behind?(old_keyword, keyword),
       do: old_keyword,
       else: SparseGap.stamp(keyword, how[:sparse?])
     )}
  end

  @doc """
  The vault's `avgdl` pinned by the dry run, or nil. Cached per node: every
  keyword encode reads it while `on`.
  """
  @spec pinned_avgdl(Ecto.UUID.t(), Ecto.UUID.t()) :: float() | nil
  def pinned_avgdl(user_id, vault_id) do
    Cache.fetch(:rebuild, {:avgdl, vault_id}, fn ->
      Repo.with_tenant!(user_id, fn ->
        from(v in ManifestVault, where: v.vault_id == ^vault_id, select: v.avgdl)
        |> Repo.one()
      end)
    end)
  end

  @doc """
  Records `tokens` the pass has spent, in one atomic statement. `:halt` once
  the total passes the budget (or with no budget at all); the halt is
  stamped in the same UPDATE, so concurrent debits never overspend unseen.
  `[:engram, :rebuild, :halted]` fires once, on the debit that halts.
  """
  @spec debit(non_neg_integer()) :: :ok | :halt
  def debit(tokens) when is_integer(tokens) and tokens >= 0 do
    {_n, rows} =
      from(l in "rebuild_ledger",
        where: l.id == true,
        update: [
          inc: [spent_tokens: ^tokens],
          set: [
            # SET reads the OLD row: halts when this debit crosses the budget.
            halted_at:
              fragment(
                "CASE WHEN ? + ? > ? THEN coalesce(?, now()) ELSE ? END",
                l.spent_tokens,
                ^tokens,
                l.budget_tokens,
                l.halted_at,
                l.halted_at
              ),
            updated_at: fragment("now()")
          ]
        ],
        # PG18 `RETURNING old.*`: halted now and not before is the off
        # transition, seen by exactly one debit.
        select: {l.spent_tokens, not is_nil(l.halted_at), fragment("old.halted_at IS NULL")}
      )
      |> Repo.update_all([])

    case rows do
      [{_spent, false, _}] ->
        :ok

      [{spent, true, transition?}] ->
        if transition? == true do
          :telemetry.execute([:engram, :rebuild, :halted], %{count: 1, spent_tokens: spent}, %{})
          :ok = evict_halted()
        end

        :halt

      # No ledger row: no sealed budget, nothing may be spent.
      [] ->
        :halt
    end
  end

  @doc """
  Runs one version rebuild's indexing `fun` and charges what it sent Voyage
  (`usage.total_tokens`, from `[:engram, :voyage, :embed, :tokens]` in this
  process) to the ledger. Each response is debited the moment it is
  reported (`handle_tokens/4`), not when `fun` returns: Oban kills a job
  past its timeout and a node can die, and neither runs an `after`. Then
  the drift check: a note that cost over its limit is parked until edited.
  """
  @spec spend(Note.t(), (-> result)) :: result | {:error, :rebuild_paused}
        when result: term()
  def spend(%Note{} = note, fun) do
    # No meter, no Voyage: an unmetered rebuild would never halt.
    if attach() in [:ok, {:error, :already_exists}],
      do: metered(note, fun),
      else: {:error, :rebuild_paused}
  end

  defp metered(note, fun) do
    Process.put(@meter_key, {0, 0})

    try do
      fun.()
    after
      {total, undebited} = Process.delete(@meter_key) || {0, 0}
      _ = if undebited > 0, do: debit(undebited)
      if check_note(note, total) != :ok, do: park_drift(note, total)
    end
  end

  @doc false
  # Attached at boot, and again by `spend/2` if it went missing (`:telemetry`
  # detaches a handler that raises). Handlers run in the emitting process,
  # so this counts only the tokens of the process inside `spend/2`.
  @spec attach() :: :ok | {:error, :already_exists}
  def attach do
    :telemetry.attach(
      "engram-rebuild-token-meter",
      [:engram, :voyage, :embed, :tokens],
      &__MODULE__.handle_tokens/4,
      nil
    )
  end

  @doc false
  # The ledger debits cost, in voyage-4-large tokens (`EmbedModels.large_tokens/2`):
  # a Free note's lite tokens cost a sixth. The drift check and the token
  # bucket count raw tokens.
  def handle_tokens(_event, %{total_tokens: tokens}, meta, _config) when is_integer(tokens) do
    case Process.get(@meter_key) do
      nil ->
        _ = if Process.get(@paced_key), do: paced_debit(tokens)
        :ok

      {total, undebited} ->
        # A malformed (negative) count stays as is, so `debit/1` refuses it.
        cost = if tokens >= 0, do: EmbedModels.large_tokens(tokens, meta[:model]), else: tokens
        Process.put(@meter_key, {total + tokens, undebited + meter(tokens, cost)})
    end

    :ok
  end

  def handle_tokens(_event, _measurements, _meta, _config), do: :ok

  # The tokens left for `spend/2` to debit: 0 once this debit landed. A
  # handler that raises or exits is detached by `:telemetry` for good, and
  # every later rebuild on the node would go unmetered, so NOTHING escapes
  # here: a failed debit is logged, counted (`[:engram, :rebuild,
  # :meter_failed]`) and carried to `spend/2`'s own debit at the end, which
  # does raise.
  defp meter(tokens, cost) do
    _ = tpm_debit(tokens)
    _ = debit(cost)
    0
  rescue
    e -> meter_failed(cost, :error, Metadata.safe_reason(e))
  catch
    kind, reason -> meter_failed(cost, kind, Metadata.safe_reason(reason))
  end

  defp meter_failed(tokens, kind, reason) do
    :telemetry.execute([:engram, :rebuild, :meter_failed], %{count: 1, tokens: tokens}, %{})

    Logger.error(
      "rebuild_meter_debit_failed",
      Metadata.with_category(:error, :oban, kind: kind, reason: reason, total_count: tokens)
    )

    # A malformed (negative) count carries nothing.
    max(tokens, 0)
  end

  @doc """
  `:ok`, or a snooze (`gate_snooze/1`) while the pass must wait: the
  maintenance token bucket is spent for this minute, or `qdrant_pace/1` says
  Qdrant is behind. Only while `on`: off and `dry_run` never gate, and never
  call Qdrant here.
  """
  @spec gate(Oban.Job.t()) :: :ok | {:snooze, pos_integer()}
  def gate(job), do: if(mode() == :on, do: pace(job), else: :ok)

  @doc """
  Runs `fun` with its Voyage tokens debited from the maintenance token
  bucket, as a metered rebuild's are, but not from the ledger: a plan
  upgrade's re-embed outside `on` (`Engram.EmbedModels`), so a whale's
  upgrade cannot spike Voyage.
  """
  @spec paced((-> result)) :: result when result: term()
  def paced(fun) do
    _ = attach()
    prev = Process.put(@paced_key, true)

    try do
      fun.()
    after
      if prev, do: Process.put(@paced_key, prev), else: Process.delete(@paced_key)
    end
  end

  # Never raises: a raising handler is detached for good.
  defp paced_debit(tokens) do
    _ = tpm_debit(tokens)
    :ok
  rescue
    e -> meter_failed(tokens, :error, Metadata.safe_reason(e))
  catch
    kind, reason -> meter_failed(tokens, kind, Metadata.safe_reason(reason))
  end

  @doc """
  `gate/1`'s checks in any mode: a plan-upgrade re-embed
  (`Engram.EmbedModels`) is paced like the pass even when it is off.
  """
  @spec pace(Oban.Job.t()) :: :ok | {:snooze, pos_integer()}
  def pace(job), do: if(tpm_room?(), do: qdrant_pace(job), else: gated(:tokens, job))

  @doc """
  The Qdrant half of `pace/1`, for maintenance writes with no Voyage cost
  (`RefreshKeywordVectors`): a snooze (`gate_snooze/1`) while Qdrant cannot absorb a
  bulk rewrite. Every in-place rewrite leaves a dead copy until the
  optimizer vacuums the segment, so a corpus-wide pass must wait for it, or
  disk climbs into strict mode's write refusal and users' writes are
  refused too. Snoozes on, by `[:engram, :rebuild, :gated]` reason:

    * `:disk`: Qdrant volume use at or over the lower of
      `:rebuild_max_disk_percent` (default 75) and 5 points under the
      user-write preflight (`Qdrant.preflight_limit/2`). Unknown capacity
      (self-host has no `/sys_metrics`) blocks only at a setting of 1, the
      operator's pause. Reads the cached
      `Qdrant.pressure/0`.
    * `:queue`: more than 100 queued updates.
    * `:optimizer`: collection not green (yellow = optimizing), optimizer
      not ok, or more than `:rebuild_max_queued_points` (default 50,000)
      points awaiting optimization.
    * `:unavailable`: collection info unreadable.

  The verdict is cached per node for 30 s, the first snooze. Never gate a
  user's own write on this.
  """
  @spec qdrant_pace(Oban.Job.t()) :: :ok | {:snooze, pos_integer()}
  def qdrant_pace(job) do
    case qdrant_behind() do
      nil -> :ok
      reason -> gated(reason, job)
    end
  end

  @doc """
  Whether `qdrant_pace/1` would let a job through now, for a caller that
  QUEUES per-note Qdrant work (`ReconcileEmbeddings`): it queues nothing
  while this is false, instead of queueing jobs that only snooze. Same
  cached verdict; emits no gated event (no job was gated).
  """
  @spec qdrant_open?() :: boolean()
  def qdrant_open?, do: qdrant_behind() == nil

  @doc """
  Whether Qdrant's resident memory is at least #{@user_headroom_points} points
  under the user-write preflight (`Qdrant.preflight_limit/2`), for maintenance
  that ADDS memory: a rebuild replaces points and does not ask. Unknown is room.
  """
  @spec memory_room?() :: boolean()
  def memory_room? do
    %{heap: pct} = reading = Qdrant.pressure()
    pct == nil or pct < Qdrant.preflight_limit(reading, :heap) - @user_headroom_points
  end

  @doc """
  What a job gated for the `snoozed`+1-th time snoozes: 30 s at first, then
  doubling (jittered up to a quarter more) to a 600 s ceiling. A gated
  backlog is thousands of queued jobs (`:keyword_refresh_backlog`), each
  re-polling the gate, and every snooze is a Postgres UPDATE: at a fixed
  30 s a 10,000-job backlog was ~330 updates a second fleet-wide while the
  gate stayed shut (prod 2026-10-30: 133k snoozes in 15 minutes for ~7,800
  rewrites). At the ceiling it is ~15 a second, still more wakeups than
  Qdrant lets through once it reopens. The jitter spreads them so a
  reopened gate is not met by one wave. Counts every snooze the job took
  (Oban's `meta["snoozed"]`), including Qdrant backpressure ones.
  """
  @spec gate_snooze(non_neg_integer()) :: pos_integer()
  def gate_snooze(0), do: @gate_snooze

  def gate_snooze(snoozed),
    do: Engram.Jobs.capped_backoff(@gate_snooze, snoozed, @gate_snooze_max, 0.25)

  @doc """
  True while the switch reads `on`, halted or not, and this build's pass has
  not completed: the writers Task 16.4 keeps out of the pass (bulk repaths,
  DEK rotations) wait on this, not on `mode/0`. A budget halt only pauses the
  pass; raising the budget resumes it, so a DEK rotation let go during a halt
  could still be running then.

  A completed pass (`IndexVersions.done?/0`: versions, embed model and
  migration version) has nothing left to protect, so it stops holding even
  with the switch left `on` and the hourly release frees what it held. Prod
  2026-11-03: the 5/5 pass closed on 11-01, the switch stayed `on`, and 801
  bulk repaths sat `suspended` (stale search paths) with nothing to free
  them. A pass that reopens (`IndexVersions`) holds again.

  Before this node's flags are loaded it holds too: the hourly release
  landing in a boot would read the defaults (no 2x, so a finished pass) and
  free the rotations a running 2x pass keeps out.
  """
  @spec holding?() :: boolean()
  def holding?, do: not Flags.settled?() or (switch() == "on" and not pass_done?())

  # THIS build's pass: its chunker and keyword versions, the current embed
  # model and the migration version. Not `newest_completed/0` (it ignores the
  # model, and a model switch is a full re-embed), and not the target
  # versions (a budget halt falls back to the newest COMPLETED pass, which
  # would lift the hold mid-pass). Reviews of #2424. Cached like the halt
  # flag: every held job's run reads it.
  defp pass_done? do
    Cache.fetch(:rebuild, :pass_done, fn ->
      Engram.DataMigrations.IndexVersions.done?(build_versions())
    end)
  end

  @doc """
  Parks `job` until `holding?/0` is false (Task 16.4) and returns `:ok`
  for the worker to return. Queues a `suspended` copy, which Oban never
  stages or fetches, so a held job writes nothing while it waits;
  `release_held/0` frees it. A snooze instead rewrites the job row (a
  non-HOT UPDATE) every time it wakes: 801 bulk repaths snoozing hourly were
  ~800 updates an hour for as long as the flag stayed on (#2375).
  """
  @spec hold(Oban.Job.t()) :: :ok
  def hold(%Oban.Job{} = job), do: Engram.Jobs.suspend_copy(job, @held_tag)

  @doc """
  The gate for the writers Task 16.4 keeps out of the pass: `hold/1` while
  `holding?/0`, else run `fun`. Before running, drops any held copy of the
  same job: an original that re-runs after the switch goes off (a crash
  after its hold, a manual retry) does the work, and its held copy must not
  do it again on the next release (a second DEK rotation).
  """
  @spec run_or_hold(Oban.Job.t(), (-> result)) :: :ok | result when result: term()
  def run_or_hold(%Oban.Job{} = job, fun) do
    if holding?() do
      hold(job)
    else
      drop_held(job)
      fun.()
    end
  end

  defp drop_held(job), do: Engram.Jobs.drop_suspended(job, @held_tag)

  @doc """
  Makes every job `hold/1` parked available again once `holding?/0` is
  false. Returns how many it released. Run hourly by
  `Engram.Workers.ReleaseRebuildHeld`.
  """
  @spec release_held() :: non_neg_integer()
  def release_held do
    if holding?(), do: 0, else: Engram.Jobs.release_suspended(@held_tag)
  end

  # A check costs the bucket 1 token (Hammer has no read without a hit).
  defp tpm_room?,
    do:
      match?({:allow, _}, RateLimiter.hit(@tpm_key, @tpm_window_ms, tpm_tokens(), :voyage_embed))

  defp tpm_debit(0), do: :ok

  defp tpm_debit(tokens),
    do: RateLimiter.hit(@tpm_key, @tpm_window_ms, tpm_tokens(), :voyage_embed, tokens)

  defp tpm_tokens, do: ServiceConfig.get(:rebuild_tokens_per_minute, @tpm_tokens)

  # Cached per node for the snooze interval (`:rebuild` TTL 30 s): every
  # queued job runs this, and a backlog of thousands would otherwise ask
  # Qdrant for its health thousands of times a minute just to snooze.
  defp qdrant_behind do
    Cache.fetch(:rebuild, {:qdrant_behind, Qdrant.base_url()}, fn ->
      if disk_full?(), do: :disk, else: collection_behind(Qdrant.collection_name())
    end)
  end

  # The lower of `:rebuild_max_disk_percent` and 5 points under the user-write
  # preflight. The live strict-mode limit falls as dead copies grow the
  # collection (`QdrantLayout.strict_limits/2`, down to 70), so a fixed 75
  # could keep rewriting after users' own writes are held back. A setting of 1
  # is the operator's pause: shut whatever the disk reads, unknown included.
  defp disk_full? do
    max = ServiceConfig.get(:rebuild_max_disk_percent, 75)
    max <= @pause_percent or disk_over?(Qdrant.pressure(), max)
  end

  defp disk_over?(%{disk: pct} = reading, max) when is_integer(pct),
    do: pct >= min(max, Qdrant.preflight_limit(reading, :disk) - @user_headroom_points)

  defp disk_over?(_unknown, _max), do: false

  defp collection_behind(col) do
    case Qdrant.collection_info(col, :search) do
      {:ok, %{"status" => "green", "optimizer_status" => "ok"} = info} ->
        cond do
          (get_in(info, ["update_queue", "length"]) || 0) > @max_update_queue -> :queue
          not optimizer_caught_up?(col) -> :optimizer
          true -> nil
        end

      {:ok, _} ->
        :optimizer

      _ ->
        :unavailable
    end
  end

  defp optimizer_caught_up?(col) do
    case Qdrant.optimizations(col) do
      {:ok, %{"summary" => %{"queued_points" => queued}}} when is_integer(queued) ->
        queued <= ServiceConfig.get(:rebuild_max_queued_points, 50_000)

      # Before Qdrant 1.17 there is no endpoint: status and update queue gate.
      {:error, :unsupported} ->
        true

      _ ->
        false
    end
  end

  defp gated(reason, %Oban.Job{meta: meta}) do
    :telemetry.execute([:engram, :rebuild, :gated], %{count: 1}, %{reason: reason})
    {:snooze, gate_snooze(Map.get(meta || %{}, "snoozed", 0))}
  end

  @doc """
  The pass order of `user_ids`, each with the Oban priority its rebuild jobs
  get: 6 paid, 7 Free active within 30 days, 8 other Free, 9 the users in
  `:rebuild_last_users` (the whales, last whatever their plan). Within a
  class the smaller account (`usage_meters.notes_count`) goes first.
  """
  @spec rebuild_order([Ecto.UUID.t()]) :: [{Ecto.UUID.t(), 6..9}]
  def rebuild_order(user_ids) do
    user_ids = Enum.uniq(user_ids)
    whales = MapSet.new(ServiceConfig.get(:rebuild_last_users, []))
    since = DateTime.add(DateTime.utc_now(), -@active_days * 86_400, :second)

    # `usage_meters` is not a tenant table (`UsageMeters.last_active_at/1`).
    meters =
      from(m in UsageMeters.Meter,
        where: m.user_id in ^user_ids,
        select: {m.user_id, {m.last_active_at, m.notes_count}}
      )
      |> Repo.all(skip_tenant_check: true)
      |> Map.new()

    user_ids
    |> Enum.map(fn id ->
      {active_at, notes} = Map.get(meters, id, {nil, 0})
      {id, priority(id, whales, active_at, since), notes || 0}
    end)
    |> Enum.sort_by(fn {_id, priority, notes} -> {priority, notes} end)
    |> Enum.map(fn {id, priority, _notes} -> {id, priority} end)
  end

  defp priority(id, whales, active_at, since) do
    cond do
      MapSet.member?(whales, id) -> 9
      paid?(id) -> 6
      active_at != nil and DateTime.compare(active_at, since) != :lt -> 7
      true -> 8
    end
  end

  defp paid?(user_id) do
    case Accounts.get_user_with_subscription(user_id) do
      nil -> false
      user -> Billing.paid?(user)
    end
  end

  @doc """
  `{:park, :rebuild_drift}` when a note cost over 1.5x its manifest
  estimate and over 50,000 tokens. Takes the note (`id`, `user_id`), not
  just its id: the estimate is a tenant row. A note with no estimate counts
  as estimated at 0.
  """
  @spec check_note(note_ref(), non_neg_integer()) :: :ok | {:park, :rebuild_drift}
  def check_note(_note, actual) when actual <= @drift_floor, do: :ok

  def check_note(%{id: note_id, user_id: user_id}, actual) do
    est =
      Repo.with_tenant!(user_id, fn ->
        from(m in Manifest, where: m.note_id == ^note_id, select: m.est_tokens)
        |> Repo.one()
      end) || 0

    if 100 * actual > @drift_pct * est, do: {:park, :rebuild_drift}, else: :ok
  end

  # Parked like a too-long note: until its content changes. Tokens only in
  # the log: they are counts, not content.
  defp park_drift(note, tokens) do
    park_until_edited(note)

    :telemetry.execute([:engram, :rebuild, :drift_parked], %{count: 1, tokens: tokens}, %{})

    Logger.warning(
      "rebuild_drift_parked",
      Metadata.with_category(:warning, :oban, note_id: note.id, total_count: tokens)
    )
  end

  @doc """
  Parks a note whose rebuild was about to pay Voyage a second time for the
  same content (`notes.rebuild_paid_at` set, chunker v5 Task 16.3), until
  edited. Returns `{:error, :rebuild_double_pay}`.
  """
  @spec park_double_pay(note_ref()) :: {:error, :rebuild_double_pay}
  def park_double_pay(note) do
    park_until_edited(note)
    :telemetry.execute([:engram, :rebuild, :double_pay_parked], %{count: 1}, %{})

    Logger.warning(
      "rebuild_double_pay_parked",
      Metadata.with_category(:warning, :oban, note_id: note.id)
    )

    {:error, :rebuild_double_pay}
  end

  @doc """
  Parks `note` until its content changes (`EmbedNote.parked_until_edited/0`):
  no sweep re-queues it, and the edit's own pass clears the stamp. Only the
  content the caller loaded is parked: an edit that landed meanwhile has
  its own pass coming, and parking it would hide that content from the
  sweeps that back the pass up.
  """
  @spec park_until_edited(note_ref()) :: :ok
  def park_until_edited(note) do
    hash = Map.get(note, :content_hash)

    same_content =
      if is_nil(hash),
        do: dynamic([n], is_nil(n.content_hash)),
        else: dynamic([n], n.content_hash == ^hash)

    {:ok, _} =
      Repo.with_tenant(note.user_id, fn ->
        Note
        |> where([n], n.kind == "note" and n.id == ^note.id)
        |> where(^same_content)
        |> IndexState.update_all(
          set: [embed_retry_after: Engram.Workers.EmbedNote.parked_until_edited()]
        )
      end)

    :ok
  end

  @doc "Upserts one user's planned manifest rows (`note_id`, `vault_id`, counts)."
  @spec put_manifest(Ecto.UUID.t(), [map()]) :: :ok
  def put_manifest(_user_id, []), do: :ok

  def put_manifest(user_id, rows) do
    now = DateTime.utc_now()
    rows = Enum.map(rows, &Map.merge(&1, %{user_id: user_id, planned_at: now}))
    upsert(user_id, rows)
  end

  @doc """
  The planner's dead-man row: written right before a note is planned, and
  replaced by `put_manifest/2` when it is. One still pending (`planned_at`
  nil) on a later run is a note whose planning crashed the node: the dry run
  never plans it again and counts it as skipped.
  """
  @spec put_pending(Ecto.UUID.t(), %{
          required(:id) => Ecto.UUID.t(),
          required(:vault_id) => Ecto.UUID.t(),
          optional(atom()) => any()
        }) :: :ok
  def put_pending(user_id, note) do
    upsert(user_id, [
      %{
        note_id: note.id,
        vault_id: note.vault_id,
        user_id: user_id,
        est_tokens: 0,
        new_points: 0,
        reused_points: 0,
        mean_pooled_points: 0,
        dl_sum: 0,
        dl_count: 0,
        planned_at: nil
      }
    ])
  end

  @doc "Notes the dry run could not plan (`put_pending/2`): the budget counts them as free."
  # No @spec: dialyzer types `Enum.sum/1` as a number, float included.
  def unplanned_count do
    each_tenant(fn repo ->
      repo.aggregate(from(m in Manifest, where: is_nil(m.planned_at)), :count, timeout: 60_000)
    end)
    |> Enum.sum()
  end

  defp upsert(user_id, rows) do
    {_, _} =
      Repo.with_tenant!(user_id, fn ->
        Repo.insert_all(Manifest, rows,
          on_conflict:
            {:replace,
             [:vault_id, :est_tokens, :new_points, :reused_points, :mean_pooled_points] ++
               [:dl_sum, :dl_count, :planned_at, :model]},
          conflict_target: :note_id
        )
      end)

    :ok
  end

  @doc """
  Closes a dry run: pins each vault's `avgdl` from the manifest and sets the
  budget to 1.15x the manifest's estimated tokens. That is a ceiling, not a
  forecast: the per-user vector cache pays a text shared across notes once,
  and the manifest counts it per note (`Indexing.rebuild_estimate/2`), so a
  corpus with repeated text spends well under it. Only while the mode is
  still `dry_run`. The budget is set only when none exists (an operator's
  budget wins, and a halt is never cleared here), and once a budget exists
  the pins are never replaced, only added for vaults that had none, so a
  late seal cannot move a running pass's avgdl. Per tenant, as
  `ReconcileEmbeddings` scans.
  """
  @spec seal() :: {:ok, non_neg_integer()} | {:error, :not_dry_run}
  def seal, do: if(mode() == :dry_run, do: do_seal(), else: {:error, :not_dry_run})

  defp do_seal do
    pins_conflict =
      if ledger() == nil,
        do: {:replace, [:avgdl]},
        else: :nothing

    est =
      each_tenant(fn repo ->
        _ =
          repo.insert_all(
            ManifestVault,
            from(m in Manifest,
              where: m.dl_count > 0,
              group_by: [m.vault_id, m.user_id],
              select: %{
                vault_id: m.vault_id,
                user_id: m.user_id,
                avgdl: fragment("sum(?)::float8 / sum(?)", m.dl_sum, m.dl_count)
              }
            ),
            on_conflict: pins_conflict,
            conflict_target: :vault_id
          )

        # Priced per note at its plan's model (`EmbedModels.large_tokens/2`).
        from(m in Manifest, group_by: m.model, select: {m.model, coalesce(sum(m.est_tokens), 0)})
        |> repo.all()
        |> Enum.map(fn {model, tokens} -> EmbedModels.large_tokens(to_integer(tokens), model) end)
        |> Enum.sum()
      end)
      |> Enum.sum()

    budget = div(@budget_pct * est + 99, 100)
    :ok = pin_switch()

    {_, _} =
      Repo.insert_all(
        "rebuild_ledger",
        [%{id: true, budget_tokens: budget, spent_tokens: 0, chunker_version: build_chunker()}],
        on_conflict: :nothing,
        conflict_target: :id
      )

    :ok = Cache.evict_all(:rebuild)
    {:ok, ledger().budget_tokens}
  end

  # Before a budget exists: 0.124.0 and older read the switch from its DB row,
  # and prod's said `on`. With a budget sealed, a rollback to one of them would
  # start paying. The row says `dry_run` from here on, whatever the flags say
  # later, so such a rollback stops the pass instead.
  defp pin_switch, do: Overrides.pin_for_rollback(:index_rebuild, "dry_run")

  @doc """
  The operator's lever: sets the pass budget and clears a halt; what was
  spent stays, unless the ledger is an older pass's, which is dropped first.
  Never called by the pass itself.
  """
  @spec set_budget(non_neg_integer()) :: :ok
  def set_budget(tokens) when is_integer(tokens) and tokens >= 0 do
    :ok = drop_old_pass()
    :ok = pin_switch()

    {1, _} =
      Repo.insert_all(
        "rebuild_ledger",
        [%{id: true, budget_tokens: tokens, spent_tokens: 0, chunker_version: build_chunker()}],
        on_conflict: [
          set: [budget_tokens: tokens, halted_at: nil, updated_at: DateTime.utc_now()]
        ],
        conflict_target: :id
      )

    evict_halted()
  end

  @doc """
  Drops the manifest, the pinned `avgdl`s and the ledger of a pass for an
  older chunker than the build's; `:ok` with nothing to drop. They are plans
  and counters, never note data. Tenant rows first and the ledger last, so a
  run that dies midway starts over.
  """
  @spec drop_old_pass() :: :ok
  def drop_old_pass do
    old =
      from(l in "rebuild_ledger",
        where: l.id == true and coalesce(l.chunker_version, @unnamed_ledger) < ^build_chunker()
      )

    if Repo.exists?(old) do
      Enum.each(TenantScan.stream_user_ids(), fn user_id ->
        Repo.with_tenant!(user_id, fn ->
          Repo.delete_all(Manifest)
          Repo.delete_all(ManifestVault)
        end)
      end)

      Repo.delete_all(old)
      Cache.evict_all(:rebuild)
    end

    :ok
  end

  @doc "The ledger, or nil before any budget was set."
  @spec ledger() ::
          %{budget_tokens: integer(), spent_tokens: integer(), halted?: boolean()} | nil
  def ledger do
    from(l in "rebuild_ledger",
      where: l.id == true,
      select: %{
        budget_tokens: l.budget_tokens,
        spent_tokens: l.spent_tokens,
        halted?: not is_nil(l.halted_at)
      }
    )
    |> Repo.one()
  end

  @doc """
  What a pass with this budget is estimated to cost in dollars: the budget
  without its spare, at the voyage-4-large price it counts in.
  """
  @spec estimate_usd(non_neg_integer() | nil) :: float() | nil
  def estimate_usd(nil), do: nil

  def estimate_usd(budget),
    do: Float.round(budget * 100 / @budget_pct * EmbedModels.price("voyage-4-large") / 1.0e12, 2)

  @doc "Whether a budget was sealed for this build's chunker (or a newer one)."
  @spec sealed?() :: boolean()
  def sealed? do
    from(l in "rebuild_ledger",
      where: l.id == true and coalesce(l.chunker_version, @unnamed_ledger) >= ^build_chunker()
    )
    |> Repo.exists?()
  end

  # No ledger row is halted too, and so is one sealed for another chunker:
  # `on` without a budget sealed for this build spends nothing. The version is
  # in the cache key, so a flip of `:chunk_2x` never reads the other
  # version's cached verdict.
  defp halted? do
    build = build_chunker()

    Cache.fetch(:rebuild, {:halted, build}, fn ->
      from(l in "rebuild_ledger",
        where: l.id == true,
        select: is_nil(l.halted_at) and coalesce(l.chunker_version, @unnamed_ledger) == ^build
      )
      |> Repo.one() != true
    end)
  end

  defp evict_halted, do: Cache.evict(:rebuild, {:halted, build_chunker()})

  defp build_chunker, do: elem(build_versions(), 0)

  @doc """
  The chunker version one index pass of `note` cuts at: the target. An edit
  of a note stamped below v5 cuts at v5 at most, because `pass_stamp/3` may
  keep that old stamp and readers cut the note at its stamp; the rebuild pass
  (`rebuild?`) then takes it to the target. A note already past the target
  keeps its layout while the build still cuts it: a budget halt drops the
  target to the last completed pass, and an edit cut back to that would pay
  for the whole note now and again when the pass resumes.
  """
  @spec pass_chunker(map(), boolean()) :: pos_integer()
  def pass_chunker(note, rebuild?) do
    {target, _keyword} = target_versions()
    old = Map.get(note, :chunker_version)

    cond do
      is_nil(old) -> target
      old < @fresh_below and not rebuild? -> min(target, @fresh_below)
      true -> max(target, min(old, build_chunker()))
    end
  end

  @doc false
  # `fun.(repo)` once on the maintenance pool where configured (it sees every
  # tenant), else once per user inside that user's tenant. See
  # `ReconcileEmbeddings.scan/3` for why never cross-tenant on the app pool.
  @spec each_tenant((module() -> term())) :: [term()]
  def each_tenant(fun) do
    case TenantScan.pool() do
      :per_user ->
        Enum.map(TenantScan.stream_user_ids(), &Repo.with_tenant!(&1, fn -> fun.(Repo) end))

      {:fleet, maintenance} ->
        [fun.(maintenance)]
    end
  end

  defp to_integer(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_integer(n) when is_integer(n), do: n
end
