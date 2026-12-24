defmodule Engram.Workers.ProjectVaultIndex do
  @moduledoc """
  Oban worker: project a vault's `filemeta_v0` index onto the `notes` path
  columns (#1151 step 2).

  This is what keeps everything that is NOT the CRDT working against a
  client-owned index: REST, search and MCP all answer "what is this note's
  path" from `notes.path_*`, never from Yjs state — exactly as `CrdtCheckpoint`
  projects note CONTENT for the same reason.

  ## Additive-corrective, and never acting on absence

  Projection walks the INDEX ENTRIES and corrects the row each one names. It
  does not walk the notes and ask whether the index still mentions them.

  A reconcile-by-absence implementation would read an empty index as "this
  vault has no files" and delete the vault. Being additive-corrective means
  projection can never delete a note, and never touches one the index does not
  mention.

  Note what this does NOT claim. An earlier version of this doc argued the
  feature was inert "because no client writes the index yet". That is a
  statement about the client we ship, not about what the server accepts —
  `crdt_channel.ex`'s `crdt_index_msg` handler relays any well-formed frame
  from any authenticated socket on the vault. Inertness here is a property of
  the WORKER (empty in, nothing out), not of the system.

  ## It iterates to a fixpoint, because one pass is not enough

  Entries interact through the unique `(user, vault, path_hmac)` constraint.
  A CHAIN — note A wants the path note B currently holds, while B is moving
  elsewhere — converges in one pass only if B is processed first.

  That is not a coin flip. `Yex.Map.to_map/1` returns a plain map, and Erlang
  small maps (<= 32 keys) iterate in TERM order, so entries are visited sorted
  by target path — which for a chain is reliably the losing order. Small vaults
  hit the bad case every time, reproducibly.

  So a pass that applied something AND still has conflicts is re-run, up to
  `#{5}` passes. A SWAP (A wants B's path, B wants A's) cannot converge at all:
  `rename_note/4` has no temp-path staging, so both sides collide on every
  pass. The loop halts on a pass with zero progress and reports `unresolved`,
  rather than re-logging the same two warnings forever.

  ## Why a worker, not the checkpoint

  `CrdtIndexPersistence.unbind/3` runs inside `terminate/2` against a shutdown
  budget. A projection pass is N renames, and `Notes.rename_note/4` re-encrypts
  the path, rewrites `path_hmac` and enqueues link
  rewrites. Doing that in a terminating process during a deploy stampede loses
  the checkpoint AND the projection.

  Per-vault `unique` collapses a room-exit storm into one job **within Oban's
  default 60s window** — not forever. Do not "fix" that to `period: :infinity`:
  a later checkpoint enqueueing a fresh pass is what heals a chain the previous
  run left one rename short.

  ## Consistency it actually provides

  Eventually consistent with the last PERSISTED snapshot. The job may execute
  after a new room has bound that snapshot and moved on, in which case it
  applies paths the live room has already superseded; the next checkpoint's run
  corrects that. It is NOT a claim that the worker sees the newest doc.

  ## Why it goes through `rename_note/4`

  Writing `path_ciphertext`/`path_nonce`/`path_hmac` directly would be a second
  path writer, and this repo has an exactly-one-rewriter invariant.
  `rename_note/4` pre-checks the unique constraint and answers
  `{:error, :conflict}` rather than crashing, and carries the Qdrant repath and
  link-rewrite legs with it.
  """
  use Oban.Worker,
    queue: :crdt_checkpoint,
    max_attempts: 3,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.{Accounts, Cache, Crypto, Notes, Repo}
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata
  alias Engram.Notes.{CrdtIndexDoc, Enqueue, VaultIndexState}
  alias Engram.Workers.{RecheckIndexDuplicates, ReleaseIndexEntries}

  require Logger

  # Bounds the fixpoint loop. A chain of N renames needs at most N passes, so a
  # chain longer than this is left PARTIALLY applied and resumes on the next
  # checkpoint's run — which is legitimate, and is the same property the
  # per-vault `unique` window relies on. The cap is here so a swap (which cannot
  # converge at all) stops churning, not because 6 rounds means failure.
  @max_passes 5

  # #1550: a client can claim a path before `crdt_create` is acked. If the
  # create never lands, the claim outlives it and names a note that will never
  # exist — projection then reports the same entry unresolved on every run
  # forever, which is the "permanently wedged" bug. Four of six creates in the
  # incident that filed #1550 self-healed within 8 minutes; the two that didn't
  # were still unresolved 16+ hours later. An hour is comfortably past any
  # observed legitimate delay and comfortably short of "permanent", so treat an
  # entry as abandoned (never seen a matching row, id older than this) rather
  # than in flight. Tunable — raise it if a slower create path proves 1h too
  # eager.
  @stale_claim_grace_ms :timer.hours(1)

  @event [:engram, :crdt, :index_projection]

  # See `Engram.Cache.Registry` for the window and its per-node ceiling.
  @released_cache :released_index_claims
  # {vault_id, note_id} => how many times this node released the id (24 h).
  # The release that brings an id to @reclaim_loop_releases is a re-claim loop:
  # a client re-publishing a claim the server keeps taking back.
  @release_counts :released_index_claim_counts
  @reclaim_loop_releases 3

  # A rename shows as a second path until its `crdt_create` moves the row, and
  # a device that loses its connection there can leave it for a while. Only a
  # duplicate seen unchanged for this long is healed.
  @duplicate_cache :index_duplicate_first_seen
  @duplicate_grace_ms :timer.hours(1)
  # Past the grace, so the recheck finds every sighting it carries old enough.
  @recheck_margin_ms :timer.minutes(1)
  # Sightings one recheck carries (~120 B each in `oban_jobs.args`). The rest
  # are carried by the recheck that one schedules.
  @recheck_max_notes 500

  # Ids named in the one summary line per run. Bounded so a 15k-id storm is
  # one short line, not a 15k-element list.
  @log_sample 5

  # BEST-EFFORT here, unlike every other worker. Oban implements `timeout/1`
  # with `:timer.exit_after/2`, and an exit signal is only handled when the
  # process yields. This worker replays Yjs updates through y_ex, whose 131
  # NIFs are all plain `#[rustler::nif]` — none dirty-scheduled — so a process
  # inside `Yex.apply_update/2` cannot be preempted and will hold its slot past
  # the deadline until the NIF returns. The timeout still covers everything
  # around the replay (the DB reads, the encrypt, the commit), which is where
  # the queue's blocking work otherwise lives. See #1496.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id, "vault_id" => vault_id}} = job) do
    case Accounts.get_user(user_id) do
      nil ->
        # Purged mid-flight. Expected, not exceptional (#954) — but counted, so
        # a spike is visible rather than inferred.
        emit(:user_gone)
        :ok

      user ->
        # Decrypts the index snapshot, so it must not run mid-rotation against a
        # key the sweep is moving underneath it (#1341). `check/1`: `user` is
        # the cached row, which may not have seen another node's lock yet.
        case RotationGate.check(user.id) do
          {:error, :rotation_in_progress} ->
            emit(:snoozed_rotation)
            {:snooze, 30}

          _ ->
            project_or_snooze(user, vault_id, job)
        end
    end
  end

  # A rename can shed with SeqGate.BusyError when the vault's write queue is
  # saturated. That is load, not a bug: snooze instead of crashing the job
  # (which would report to Sentry). The projection is re-run safe.
  #
  # Bounded by job age, not by attempts: Oban's snooze decrements `attempt`, so
  # `max_attempts` never caps a snoozing job. Past @busy_give_up_s it errors
  # (counted toward max_attempts); `unique` lets the next checkpoint enqueue a
  # fresh one. A vault whose gate is already contended snoozes BEFORE the
  # snapshot decrypt and replay, so a busy cycle costs one gate call.
  @busy_snooze_s 5
  @busy_give_up_s 600

  defp project_or_snooze(user, vault_id, job) do
    if Engram.Vaults.SeqGate.contended?(vault_id),
      do: busy(job),
      else: project_shedding(user, vault_id, job)
  end

  defp project_shedding(user, vault_id, job) do
    project(user, vault_id, Map.get(job.args, "first_seen", %{}))
  rescue
    Engram.Vaults.SeqGate.BusyError -> busy(job)
  end

  # A recheck is inserted an hour before it may run, so its age counts from
  # `due`: from `inserted_at` it would give up on the first busy moment.
  defp busy(%Oban.Job{args: %{"due" => due}} = job) when is_integer(due),
    do: busy(%{job | args: %{}, inserted_at: DateTime.from_unix!(due)})

  defp busy(%Oban.Job{inserted_at: %DateTime{} = at}) do
    if DateTime.diff(DateTime.utc_now(), at) > @busy_give_up_s do
      emit(:busy_gave_up)
      {:error, :vault_write_queue_saturated}
    else
      busy(nil)
    end
  end

  defp busy(_job) do
    emit(:snoozed_busy)
    {:snooze, @busy_snooze_s}
  end

  defp project(user, vault_id, first_seen) do
    case load_entries(user, vault_id) do
      {:ok, entries} ->
        run(user, vault_id, entries, first_seen)

      :none ->
        emit(:no_snapshot)
        :ok

      # PERMANENT: a snapshot that will not decrypt, or that decrypts to bytes
      # Yjs rejects, will not fix itself. Retrying burns attempts to reach the
      # same place, and the rows are untouched either way.
      {:error, permanent} when permanent in [:decrypt_failed, :corrupt_snapshot] ->
        emit(permanent)

        Logger.error(
          "vault index projection cannot read the snapshot: #{inspect(permanent)}",
          Metadata.with_category(:error, :sync, user_id: user.id, vault_id: vault_id)
        )

        :ok

      # TRANSIENT until proven otherwise. get_dek/1 fails this way for a KMS
      # outage or a cache miss under load; the original catch-all classified
      # those as permanent and discarded a vault's projection over a blip.
      {:error, reason} ->
        Logger.error(
          "vault index projection failed to load, will retry: #{Metadata.safe_reason(reason)}",
          Metadata.with_category(:error, :sync, user_id: user.id, vault_id: vault_id)
        )

        {:error, reason}
    end
  end

  defp load_entries(user, vault_id) do
    row = Repo.with_tenant!(user.id, fn -> Repo.get(VaultIndexState, vault_id) end)

    case row do
      nil -> :none
      row -> with {:ok, snapshot} <- Crypto.decrypt_index_state(row, user), do: decode(snapshot)
    end
  end

  # NOT `:ok = Yex.apply_update(...)`. A snapshot that decrypts but is corrupt
  # raised a bare MatchError — burning all three attempts, landing in
  # `discarded`, carrying no vault_id — while the LESS corrupt case (would not
  # decrypt at all) was handled cleanly. That had the severity backwards.
  defp decode(snapshot) do
    doc = Yex.Doc.new()

    case Yex.apply_update(doc, snapshot) do
      :ok -> {:ok, doc |> Yex.Doc.get_map(CrdtIndexDoc.map_name()) |> Yex.Map.to_map()}
      _ -> {:error, :corrupt_snapshot}
    end
  end

  defp run(user, vault_id, entries, first_seen) do
    {entries, duplicates} = split_duplicates(entries)
    left = heal_duplicates(user, vault_id, duplicates, first_seen)

    # `scoped/2` is specced to take a struct OR a bare id and pattern-matches
    # `%{id: vault_id}`, so this bare map is a supported shape, not a stand-in
    # for a Vault we failed to load. That clause is the load-bearing contract:
    # anything added to the rename path that reads another vault field breaks
    # this at runtime, in a background job.
    vault = %{id: vault_id}

    case pass(
           user,
           vault,
           vault_id,
           entries,
           @max_passes,
           %{
             applied: 0,
             passes: 0,
             unknown_note: 0,
             malformed: 0,
             released: 0,
             release_skipped: 0,
             reclaim_loop: 0,
             foreign_vault: 0,
             conflict: 0,
             stale: []
           }
         ) do
      {:error, reason} ->
        Logger.error(
          "vault index projection failed to read notes, will retry: " <>
            Metadata.safe_reason(reason),
          Metadata.with_category(:error, :sync, user_id: user.id, vault_id: vault_id)
        )

        {:error, reason}

      totals ->
        totals = release_stale_claims(user, vault_id, totals)
        report(vault_id, user.id, totals, left, map_size(duplicates) - left)
        :ok
    end
  end

  # Two entries naming the SAME note_id cannot both be satisfied, and applying
  # them in sequence makes the note oscillate: each pass moves it twice, minting
  # two tombstones, two seq bumps, two Qdrant repaths, two link rewrites and
  # four `delete`/`upsert` broadcasts to every connected device — forever, on
  # every checkpoint. Projection cannot pick a winner and must not guess, so
  # every entry for a duplicated id is dropped, and `heal_duplicates/3` removes
  # the extras from the index when the row says which one is right.
  defp split_duplicates(entries) do
    duplicates =
      entries
      |> Enum.flat_map(fn
        {path, %{"note_id" => id}} when is_binary(id) -> [{id, path}]
        _ -> []
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.filter(fn {_id, paths} -> length(paths) > 1 end)

    kept =
      Enum.reject(entries, fn
        {_path, %{"note_id" => id}} -> is_map_key(duplicates, id)
        _ -> false
      end)

    {kept, duplicates}
  end

  @doc "Kill switch for removing a note's extra index paths (#3216): `index_duplicate_heal`."
  @spec heal_enabled?() :: boolean()
  def heal_enabled?, do: Engram.ServiceConfig.get(:index_duplicate_heal, false) == true

  # Returns how many duplicated notes are LEFT. Only the index changes: no row,
  # no note content. A note with no entry at its row path stays as it is, since
  # nothing says which path is right. Healed or not, this run projects none of
  # them: a healed note's kept entry already agrees with its row.
  defp heal_duplicates(_user, vault_id, duplicates, _first_seen) when duplicates == %{} do
    # Emptied, not evicted: "seen clean" makes the next duplicate a new one,
    # and "not seen" leaves that to a recheck's `first_seen`.
    if heal_enabled?() and match?({:ok, _}, Cache.get(@duplicate_cache, vault_id)),
      do: Cache.put(@duplicate_cache, vault_id, %{})

    0
  end

  defp heal_duplicates(user, vault_id, duplicates, first_seen) do
    healed =
      if heal_enabled?(),
        do: remove_extra_paths(user, %{id: vault_id}, duplicates, first_seen),
        else: 0

    left = map_size(duplicates) - healed
    log_duplicates(user.id, vault_id, left, healed)
    left
  end

  # `{standing, waiting}`. The fingerprint covers the row's path and the whole
  # path set, so a note that moved or got another claim starts a new hour. The
  # vault's entry is REPLACED, so a note that stopped being a duplicate is
  # forgotten: a later rename that brings the same two paths back is a new one.
  #
  # The cache is per node and lost on a deploy. `first_seen` (a recheck's args)
  # fills that gap only: it dates a sighting this node could not date itself,
  # never one this node saw begin.
  defp split_standing(vault_id, fingerprints, first_seen) do
    now = System.system_time(:millisecond)

    before =
      case Cache.get(@duplicate_cache, vault_id) do
        {:ok, %{} = seen} -> seen
        _ -> :unknown
      end

    seen =
      Map.new(fingerprints, fn {note_id, print} ->
        {since, dated?} = own_sighting(before, note_id, print, now)

        case first_seen do
          %{^note_id => [^print, at]} when not dated? and is_integer(at) ->
            {note_id, {print, min(at, since), true}}

          _ ->
            {note_id, {print, since, dated?}}
        end
      end)

    :ok = Cache.put(@duplicate_cache, vault_id, seen)

    Map.split_with(seen, fn {_id, {_print, since, _dated?}} ->
      now - since >= @duplicate_grace_ms
    end)
  end

  # `dated?`: this node knows when the duplicate began, because it had looked
  # at the vault before and the duplicate was not there.
  defp own_sighting(:unknown, _note_id, _print, now), do: {now, false}

  defp own_sighting(before, note_id, print, now) do
    case before do
      %{^note_id => {^print, since, dated?}} -> {since, dated?}
      _ -> {now, true}
    end
  end

  # Keyed, because it is stored in `oban_jobs.args` too.
  defp fingerprint(filter_key, row_path, paths) do
    value = :erlang.term_to_binary({row_path, Enum.sort(paths)}, [:deterministic])
    Base.encode64(Crypto.hmac_field(filter_key, value))
  end

  # Unique per vault over pending jobs, so a run that finds one waiting adds
  # nothing. That recheck schedules the next one for what is too new for it.
  defp schedule_recheck(_user, _vault_id, waiting) when waiting == %{}, do: :ok

  defp schedule_recheck(user, vault_id, waiting) do
    carried =
      waiting
      |> Enum.sort_by(fn {_id, {_print, since, _dated?}} -> since end)
      |> Enum.take(@recheck_max_notes)

    {_id, {_print, newest, _dated?}} = List.last(carried)
    due = div(newest + @duplicate_grace_ms + @recheck_margin_ms, 1000)

    args = %{
      user_id: user.id,
      vault_id: vault_id,
      due: due,
      first_seen: Map.new(carried, fn {id, {print, since, _dated?}} -> {id, [print, since]} end)
    }

    _ =
      Enqueue.enqueue(
        RecheckIndexDuplicates.new(args, scheduled_at: DateTime.from_unix!(due)),
        "recheck_index_duplicates"
      )

    :ok
  end

  # The count comes from this read, not from re-reading the index: with a live
  # room the removal is in the room and its tail, not in the snapshot this
  # worker reads. The index step reads the rows again and has the last word, so
  # a note that moved in between is skipped there and seen by the next run.
  # It is what the step was ASKED to heal, so check `duplicate_note_ids` over
  # later runs before calling a vault healed.
  defp remove_extra_paths(user, vault, duplicates, first_seen) do
    with {:ok, notes} <- Notes.get_note_meta_by_ids(user, vault, Map.keys(duplicates)),
         {:ok, key} <- Crypto.dek_filter_key(user),
         settled =
           Map.filter(duplicates, fn {id, paths} -> notes[id] && notes[id].path in paths end),
         prints = Map.new(settled, fn {id, ps} -> {id, fingerprint(key, notes[id].path, ps)} end),
         {standing, waiting} = split_standing(vault.id, prints, first_seen),
         :ok = schedule_recheck(user, vault.id, waiting),
         :ok <- Notes.dedupe_index(user, vault, Map.take(settled, Map.keys(standing))) do
      map_size(standing)
    else
      # `Identity` logged why. The next run retries.
      _ -> 0
    end
  rescue
    # The heal reads rows the projection never reads (a path that does not
    # decrypt raises). It must not stop the vault's other renames.
    e ->
      Logger.error(
        "vault index projection could not heal duplicate paths: #{Metadata.safe_reason(e)}",
        Metadata.with_category(:error, :sync, user_id: user.id, vault_id: vault.id)
      )

      0
  end

  defp log_duplicates(user_id, vault_id, left, healed) do
    metadata = [user_id: user_id, vault_id: vault_id]

    if healed > 0 do
      Logger.info(
        "vault index projection removed the extra paths of #{healed} note(s)",
        Metadata.with_category(:info, :sync, metadata)
      )
    end

    if left > 0 do
      Logger.warning(
        "vault index projection dropped #{left} note(s) claimed by more than one path",
        Metadata.with_category(:warning, :sync, metadata)
      )
    end
  end

  # ONE metadata read per pass, not one full-row fetch + content decrypt per
  # entry: prod ran this ~640 times a day at ~900 ms each, almost all no-ops,
  # and only the path is ever read. Re-read per pass because the previous pass
  # moved rows. A DEK failure here used to read as "unknown note" per entry;
  # now it fails the job so Oban retries it.
  defp pass(user, vault, vault_id, entries, passes_left, acc) do
    ids = for {_path, %{"note_id" => id}} when is_binary(id) <- entries, do: id

    # Ids with no row here that name a note of ANOTHER vault of this user are
    # marked `:foreign` (one by-id read, only when something is missing).
    # Another user's ids stay invisible (tenant-scoped) and read as unknown.
    with {:ok, notes} <- Notes.get_note_meta_by_ids(user, vault, ids) do
      missing = Enum.reject(ids, &Map.has_key?(notes, &1))
      foreign = Notes.ids_in_other_vaults(user, vault_id, missing)
      notes = Enum.reduce(foreign, notes, &Map.put(&2, &1, :foreign))
      pass(user, vault, vault_id, entries, notes, passes_left, acc)
    end
  end

  defp pass(user, vault, vault_id, entries, notes, passes_left, acc) do
    {outcome, retry, stale} =
      Enum.reduce(entries, {blank_outcome(), [], []}, fn entry, {o, retry, stale} ->
        case apply_entry(user, vault, vault_id, entry, notes) do
          :conflict = result -> {tally(o, result), [entry | retry], stale}
          {:stale, note_id} -> {o, retry, [note_id | stale]}
          {:foreign, note_id} -> {tally(o, :foreign_vault), retry, [note_id | stale]}
          result -> {tally(o, result), retry, stale}
        end
      end)

    # `unknown_note`/`malformed`/`stale` are terminal per entry — an entry
    # classified as one of them is never retried, so it can only ever appear in
    # THIS pass's outcome and must be summed in, not overwritten. `conflict` is
    # the opposite: it means "still stuck as of the pass that just ran", so the
    # latest value is the right one — an entry that conflicted in pass 1 and
    # then applied in pass 2 must stop counting as unresolved.
    acc = %{
      acc
      | applied: acc.applied + outcome.applied,
        unknown_note: acc.unknown_note + outcome.unknown_note,
        malformed: acc.malformed + outcome.malformed,
        foreign_vault: acc.foreign_vault + outcome.foreign_vault,
        stale: stale ++ acc.stale,
        conflict: outcome.conflict,
        passes: acc.passes + 1
    }

    # Re-run only the entries still stuck (`:conflict`), and only while a pass
    # BOTH made progress and left something stuck: that is the chain case, and
    # the next pass can place what was blocked. Zero progress means a swap or a
    # genuine disagreement, and another identical pass would only churn.
    #
    # Retrying the full `entries` list here used to re-run every already-
    # settled entry too, on every pass. Harmless for a :noop or :malformed, and
    # it would double-collect a stale id — re-running only what's still stuck
    # fixes that and every other redundant-reprocessing case at once. That is
    # also exactly why the counters above must accumulate: a terminal outcome
    # from an EARLIER pass would otherwise vanish the moment its entry drops out
    # of the retry list.
    if outcome.applied > 0 and outcome.conflict > 0 and passes_left > 1 do
      pass(user, vault, vault_id, Enum.reverse(retry), passes_left - 1, acc)
    else
      acc
    end
  end

  defp blank_outcome,
    do: %{applied: 0, noop: 0, conflict: 0, unknown_note: 0, malformed: 0, foreign_vault: 0}

  defp tally(outcome, key), do: Map.update!(outcome, key, &(&1 + 1))

  defp apply_entry(user, vault, vault_id, {path, %{"note_id" => note_id}}, notes)
       when is_binary(path) and is_binary(note_id) do
    case Map.fetch(notes, note_id) do
      {:ok, :foreign} ->
        # Another vault's note, published into THIS vault's index (prod
        # 2026-11-29: 1,338 of them). Never projected here, released at once
        # whatever its age: no create for it can ever land in this vault.
        {:foreign, note_id}

      {:ok, note} when is_binary(note.path) ->
        # This `==` is what makes the fixpoint loop terminate: without it every
        # already-correct entry counts as progress and the loop always runs to
        # @max_passes. rename_note/4 would no-op anyway — the LOOP needs to know.
        #
        # An index key outside the vault (`file:/Users/a/n.md`, claimed by a
        # plugin that enrolled a file Obsidian opened from outside the vault)
        # is never projected: `rename_note/5` refuses it anyway, and as a
        # :conflict it would re-log and re-try on every run. Counted as
        # malformed instead. Checked only here, on a would-be rename: a stored
        # path is always a vault path, so a :noop key needs no check, and the
        # run reads the WHOLE index (~17 us per check, 170 ms on 10k notes).
        cond do
          note.path == path -> :noop
          not Notes.PathSanitizer.vault_path?(path) -> malformed_entry(user, vault_id)
          true -> rename(user, vault, note, path, vault_id)
        end

      {:ok, _note} ->
        # A row whose path is not a binary is a decrypt anomaly, not a stale id.
        # It used to fall into the same silent branch as an unknown note.
        Logger.error(
          "vault index projection found a note with no readable path",
          Metadata.with_category(:error, :sync,
            user_id: user.id,
            vault_id: vault_id,
            note_id: note_id
          )
        )

        :malformed

      _ ->
        # The index names a note this vault does not have — wrong vault, soft
        # deleted, a create still in flight, or (#1550) a create that never
        # will land. NOT ours to invent: creating one would make projection a
        # writer of identity, which is the client's job. Age is the only signal
        # available to tell "still in flight" from "never coming" apart — see
        # `@stale_claim_grace_ms`.
        if stale_claim?(note_id) do
          # Collected, not released here: the whole run's stale ids go out as
          # ONE job after the loop (`release_stale_claims/3`).
          {:stale, note_id}
        else
          # Logged, unlike before. An index naming rows we do not have IS the
          # drift class #167 exists to eliminate; making it the one outcome
          # with no signal at all had it exactly backwards.
          Logger.warning(
            "vault index projection skipped an entry naming an unknown note",
            Metadata.with_category(:warning, :sync,
              user_id: user.id,
              vault_id: vault_id,
              note_id: note_id
            )
          )

          :unknown_note
        end
    end
  end

  defp apply_entry(user, _vault, vault_id, {_path, _other}, _notes),
    do: malformed_entry(user, vault_id)

  defp malformed_entry(user, vault_id) do
    # The path is NOT logged, in the message or the metadata. Interpolating it
    # into the message body would ship a plaintext note path to Loki and
    # CloudWatch in the clear — RedactFilter deliberately does not touch
    # `event.msg`. Putting it in metadata instead is safe (`:path` is a
    # sensitive key, so it gets scrubbed) but then carries no information, and
    # it reads as a banned `path:` arg key to NoPlaintextArgsTest's line lint.
    # The count is in telemetry; the value is client-controlled and unbounded.
    Logger.warning(
      "vault index projection skipped a malformed entry",
      Metadata.with_category(:warning, :sync, user_id: user.id, vault_id: vault_id)
    )

    :malformed
  end

  # UUIDv7 encodes its own mint time, so an entry's age needs no extra state.
  # `false` for anything that isn't a v7 UUID — never guess an id we can't
  # read, and a v4 id (the shape a pre-#431 client or a test double might send)
  # must fall through to the existing unknown-note path unaffected.
  defp stale_claim?(note_id) do
    case Ecto.UUID.dump(note_id) do
      {:ok, <<ms::48, 7::4, _::76>>} ->
        System.system_time(:millisecond) - ms > @stale_claim_grace_ms

      _ ->
        false
    end
  end

  # Async and uniform with every other release (`ReleaseIndexEntries`) — never
  # inline, so a DEK rotation in progress retries the release instead of
  # losing it. Nothing else ever releases this claim: a create that never
  # lands is not a delete, so `Notes.delete_note`'s release never fires for it.
  #
  # ONE job per run, carrying every stale id, and ONE summary log line. The
  # 2026-10-23 storm (vault f4cd93e6, a first sync whose creates died in a DB
  # pool exhaustion) enqueued one job and logged one line PER id: 4,792 jobs,
  # then 14,437+, each its own notes read, index-room edit (a full map copy)
  # and encrypted tail append. It pinned a web task, then a worker.
  #
  # The job works through its ids `Engram.Batch.release_index_entries/0` at a
  # time, in series, one index-room change per chunk, handing the rest to a
  # successor only past its time budget. So a storm holds one queue slot, not
  # all of them. The args stay bounded by the index itself: every id here is
  # an entry in a snapshot capped at 16 MB (`CrdtIndexPersistence`), at ~40 B
  # per id.
  # `ReleaseIndexEntries` owns the chunk size and the chain.
  #
  # Backoff for re-claims: the grace is measured from the UUIDv7 MINT time, not
  # from when the claim was written, so a client that re-claims an id older
  # than an hour is "stale" again immediately and would be released on every
  # checkpoint. An id is remembered (`@released_cache`) once its release is
  # ENQUEUED, never before, so an enqueue failure cannot suppress the retry;
  # a job that later fails is retried by Oban itself (`max_attempts: 5`), and
  # one that is discarded gets a fresh release once the window passes.
  defp release_stale_claims(_user, _vault_id, %{stale: []} = totals), do: totals

  defp release_stale_claims(user, vault_id, %{stale: stale} = totals) do
    {repeat, fresh} = Enum.split_with(stale, &recently_released?(vault_id, &1))

    case ReleaseIndexEntries.enqueue(user.id, vault_id, fresh) do
      {:ok, _job_or_skipped} ->
        Enum.each(fresh, &Cache.put(@released_cache, {vault_id, &1}, true))
        looped = Enum.count(fresh, &(count_release(vault_id, &1) >= @reclaim_loop_releases))

        Logger.warning(
          "vault index projection released #{length(fresh)} stale claim(s) for notes that " <>
            "never arrived or belong to another vault (#{totals.foreign_vault}), " <>
            "skipped #{length(repeat)} released within the last hour, " <>
            "#{looped} released #{@reclaim_loop_releases}+ times (re-claim loop)",
          Metadata.with_category(:warning, :sync,
            user_id: user.id,
            vault_id: vault_id,
            note_ids: Enum.take(fresh ++ repeat, @log_sample)
          )
        )

        %{
          totals
          | released: length(fresh),
            release_skipped: length(repeat),
            reclaim_loop: looped
        }

      {:error, reason} ->
        # Enqueue.enqueue/2 already logged its own generic failure line, but
        # without a vault_id. Reporting these as released would tell a
        # dashboard the claims are resolved when the job to resolve them was
        # never queued, so they count as unresolved and the next run retries.
        Logger.warning(
          "vault index projection could not enqueue a release of #{length(fresh)} stale " <>
            "claim(s): #{Metadata.safe_reason(reason)}",
          Metadata.with_category(:warning, :sync,
            user_id: user.id,
            vault_id: vault_id,
            note_ids: Enum.take(fresh, @log_sample)
          )
        )

        %{
          totals
          | unknown_note: totals.unknown_note + length(fresh),
            release_skipped: length(repeat)
        }
    end
  end

  defp recently_released?(vault_id, note_id),
    do: match?({:ok, _}, Cache.get(@released_cache, {vault_id, note_id}))

  # Per node, like `@released_cache`: a loop that alternates nodes counts
  # slower, never falsely. Read-then-put is not atomic, but one projection run
  # per vault holds the `unique` slot, so two writers for one key do not race.
  defp count_release(vault_id, note_id) do
    key = {vault_id, note_id}

    n =
      case Cache.get(@release_counts, key) do
        {:ok, n} when is_integer(n) -> n + 1
        _ -> 1
      end

    :ok = Cache.put(@release_counts, key, n)
    n
  end

  defp rename(user, vault, note, path, vault_id) do
    # `note_id:`: `note.path` is from this pass's snapshot. If the note moved
    # and another note took that path since, renaming by path alone would move
    # the other note. Pinned to the id, that race is a :not_found instead.
    case Notes.rename_note(user, vault, note.path, path, index: :skip, note_id: note.id) do
      {:ok, _note} ->
        :applied

      {:error, reason} ->
        # :conflict means the target path is held by a DIFFERENT note — the
        # index and the rows disagree, and the client owns identity.
        # :not_found means the row moved between the id lookup and this call
        # (TOCTOU); the next run sees the new state.
        Logger.warning(
          "vault index projection could not move a note: #{Metadata.safe_reason(reason)}",
          Metadata.with_category(:warning, :sync,
            user_id: user.id,
            vault_id: vault_id,
            note_id: note.id
          )
        )

        :conflict
    end
  end

  # One event per run carrying what actually happened. Without it an empty index
  # and an index where all 40 entries failed to apply are byte-identical to
  # logs, metrics, Oban and Sentry simultaneously.
  defp report(
         vault_id,
         user_id,
         %{
           applied: applied,
           passes: passes,
           conflict: conflict,
           unknown_note: unknown_note,
           malformed: malformed,
           released: released,
           release_skipped: release_skipped,
           reclaim_loop: reclaim_loop,
           foreign_vault: foreign_vault
         },
         duplicates,
         healed
       ) do
    unresolved = conflict + unknown_note + malformed + duplicates

    :telemetry.execute(
      @event,
      %{
        applied: applied,
        unresolved: unresolved,
        conflict: conflict,
        unknown_note: unknown_note,
        malformed: malformed,
        duplicate_note_ids: duplicates,
        duplicates_healed: healed,
        released: released,
        release_skipped: release_skipped,
        reclaim_loop: reclaim_loop,
        foreign_vault: foreign_vault,
        passes: passes
      },
      %{phase: if(unresolved == 0, do: :converged, else: :unresolved)}
    )

    if foreign_vault > 0 do
      Logger.warning(
        "vault index projection found #{foreign_vault} entr(ies) naming notes of another vault; " <>
          "releasing them",
        Metadata.with_category(:warning, :sync, user_id: user_id, vault_id: vault_id)
      )
    end

    if unresolved > 0 do
      Logger.warning(
        "vault index projection did not converge: applied=#{applied} " <>
          "unresolved=#{unresolved} passes=#{passes}",
        Metadata.with_category(:warning, :sync, user_id: user_id, vault_id: vault_id)
      )
    end

    :ok
  end

  # Every measurement a PromEx metric reads off @event, as 0: Peep records 1
  # for an ABSENT key, so a missing `released` reported one released claim per
  # no-op run.
  defp emit(phase) do
    :telemetry.execute(
      @event,
      %{
        applied: 0,
        unresolved: 0,
        duplicates_healed: 0,
        released: 0,
        release_skipped: 0,
        reclaim_loop: 0,
        foreign_vault: 0,
        passes: 0
      },
      %{phase: phase}
    )

    :ok
  end
end
