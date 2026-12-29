defmodule Engram.PromEx.Crdt do
  @moduledoc """
  PromEx plugin for CRDT room-lifetime signals (#1152).

  Subscribes to:

    * `[:engram, :crdt, :room_start]`, `%{count: 1}`, metadata `%{source: atom}`. One event
      per room process actually created (`Engram.Notes.CrdtDoc.start_link/1`),
      so a lookup that resolves to an existing room does not count. The ARRIVAL
      counterpart to `room_drain` below; without it, room allocation over a
      bulk import was unobservable and only instantaneous residency could be
      sampled (#1409).

    * `[:engram, :crdt, :room_drain]` — `%{count: 1}`, metadata `%{phase: atom}`:

      * `:requested` — an idle room asked its observers to let go (first ask).
      * `:reasked` — a follow-up ask, because the previous one changed nothing.
        Emitted at a backed-off interval (`CrdtCheckpointTimer.drain_delay/1`).
      * `:request_failed` — the PubSub broadcast itself errored, so NO observer
        was asked. Kept out of `requested` so that count never reports an ask
        that did not go out.
      * `:released` — an observer actually unobserved, which is what lets the
        room's `auto_exit` fire and checkpoint.
      * `:skipped_dead` — the room was already gone, so there was nothing to
        release. Benign.
      * `:skipped_unresponsive` — **not** benign. The room is ALIVE but did not
        answer the liveness probe, so the observer still counts against its
        `auto_exit` and the room stays resident until a later re-ask succeeds.
      * `:lru_evicted` — `Engram.Notes.CrdtRoomLru` forced a drain because this
        node was over `max_resident`, i.e. the room was NOT idle and got
        evicted under memory pressure. Counts asks that were actually
        broadcast; a failed broadcast is logged and NOT counted.

  Metrics:

    * `engram_prom_ex_crdt_room_start_total`, tags `[:source]`.
    * `engram_prom_ex_crdt_unroomed_step2_total`, tags `[:outcome]`, from
      `[:engram, :crdt, :unroomed_step2]` (Engram-obsidian#658).
    * `engram_prom_ex_crdt_doc_update_dedup_total`, from
      `[:engram, :crdt, :doc_update_dedup]`: exact repeats of a room-free
      `crdt_doc_update` acked from memory, no room (`Engram.Notes.DocUpdateDedup`).
    * `engram_prom_ex_crdt_room_drain_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_delete_base_check_total` and
      `..._delete_base_check_duration_milliseconds`, tags `[:outcome]`, from
      `[:engram, :crdt, :delete_base_check]`: count and time of a delete's
      stale check (a full doc rebuild). `outcome` is `ok | stale_base |
      bad_base | unreadable | key_unavailable | exception` (`stale_base` is
      a refused delete; `unreadable` is a damaged doc, deleted unchecked;
      `key_unavailable` is a key that did not load, nothing deleted;
      `exception` is a raise mid-check, re-raised). A delete with no
      `base_sv` runs no check and emits nothing.
    * `engram_prom_ex_crdt_genesis_reply_total`, tags `[:outcome, :client]`.
      One per SUCCESSFUL `crdt_create` reply (error replies are not
      counted): `outcome` is `stored | absent | occupied | rival_lineage`,
      `client` is `web | obsidian_sync`. `occupied` on a duplicate create is
      the reply engram-app/Engram-obsidian#645 loses an edit on.
    * `engram_prom_ex_crdt_index_checkpoint_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_index_projection_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_index_projection_unresolved_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_index_projection_duplicates_healed_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_index_projection_released_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_index_projection_release_skipped_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_index_projection_reclaim_loop_total` — tags `[:phase]`.
    * `engram_prom_ex_crdt_index_projection_foreign_vault_total` — tags `[:phase]`.

  `[:engram, :crdt, :index_projection]` — one event per projection run
  (`Engram.Workers.ProjectVaultIndex`), `%{phase: :converged | :unresolved | …}`.

  **`unresolved` is the signal.** A run that applies nothing because the index
  is empty and a run that fails to apply all forty of its entries are otherwise
  identical to logs, metrics, Oban and Sentry at the same time. Sustained
  non-zero means a vault's index and its rows disagree in a way projection
  cannot fix — a path swap, an entry naming a note that is not there, or one
  note claimed by two paths.

  `[:engram, :crdt, :index_checkpoint]` — `%{count: 1}`, `%{phase: atom}`, from
  `CrdtIndexPersistence.unbind/3`:

    * `:ok` — the vault's index snapshot was written.
    * `:skipped_rotation` — a DEK rotation was in progress, so the checkpoint was
      deliberately skipped. Leaves the index stale, which is recoverable;
      writing under a doomed key would not be.
    * `:failed` — encode, size-cap, encrypt or DB failure. **There is no retry**:
      this runs in `terminate/2` on a `:temporary` room. Any sustained rate means
      vaults are losing index writes permanently, and it is the only signal that
      says so — the failure is otherwise just an absence of log lines.

  ## Reading it

  **`requested` and `released` are not directly comparable.** A request is
  emitted ONCE PER ROOM (one broadcast); a release is emitted once per
  OBSERVING CHANNEL. A healthy vault with 3 devices on a note yields roughly
  `3 × released` per `requested`, and the multiplier is unbounded and unknowable
  from this metric — `SharedDoc` keeps `observer_process` private, which is why
  the drain is a broadcast in the first place. Do not alert on their ratio.

  What IS readable:

    * `skipped_unresponsive` — should be ~zero. Any sustained rate means rooms
      are being pinned by observers that cannot let go. This is the
      unbounded-residency failure the drain exists to prevent.
    * `reasked` — should be ~zero. A sustained rate localises the same problem
      to observers that never act (netsplit, wedged channels).
    * `lru_evicted` — should normally be **zero**. Sustained non-zero means
      idle-exit alone is not keeping up and the node is running at its resident
      cap — a capacity signal, and the cue to re-tune `max_resident` (or
      `idle_exit_ms`) against real index-doc sizes.
    * `skipped_dead` — routine. Rooms die on their own all the time.

  Together with the BEAM memory gauges this is how #1152's "resident room count
  bounded under a soak" gets answered in production rather than in a test.

  ## Residency is polled, not evented (#1493)

  Every metric above is a COUNTER. Counters answer "how many arrived" and can
  never answer "how many are here NOW" — the only question a memory backstop is
  tuned against. The 2026-08-28 prod sync peaked at **314 resident rooms against
  a cap of 64** and the sole record of it is a `Logger.warning` line emitted by
  the LRU sweep, so nothing could alert and nothing could be graphed.

  `..._crdt_rooms_resident` / `..._crdt_rooms_cap` close that. Read them as a
  RATIO: the cap ships alongside the count precisely so a dashboard never
  hardcodes 64 and starts lying when the config moves.

  Two limits to know before trusting the number:

    * It counts **rooms, not bytes**. Each room holds its Yjs doc inside the
      `y_ex` NIF, which is off-heap and invisible to `:erlang.memory/0`, so no
      BEAM gauge — `beam_memory_allocated` included — counts the dominant cost
      of a room. This gauge is the closest available proxy, and the reason the
      cap is count-based in the first place. It is also why note rooms and index
      rooms (~50x heavier, per `CrdtRoomLru`'s moduledoc) weigh the same here.
    * It can **overcount**, never undercount. `resident_count/0` reads the raw
      ETS size. An exiting room normally removes its own entry promptly — its
      `CrdtCheckpointTimer` traps the room's `{:EXIT, …}` and calls
      `CrdtRoomLru.forget/1` — so this is close to live. What it misses is the
      case where that timer itself died abnormally, which the sweep's
      `prune_dead` reclaims within one interval (30s). Left as-is deliberately:
      for a memory alarm stale-high is the safe direction, and pruning on a 15s
      scrape would make a metrics read mutate the table the LRU is mid-decision
      on.

  Per-node by construction — memory is per-node and each node bounds its own
  residency — so aggregate with `max by (instance)`, never `sum`.

  Cardinality contract: the phase atoms listed above and nothing else. NEVER add
  note_id, vault_id, or user_id — there is one series per phase, and a room
  drains repeatedly.
  """

  use PromEx.Plugin

  alias Engram.Notes.CrdtRoomLru
  alias Engram.PromEx.Buckets

  @claim_event [:engram, :crdt, :index_claim]
  @rooms_event [:engram, :crdt, :rooms]
  @recheck_event [:engram, :crdt, :index_recheck]
  @in_transaction_event [:engram, :crdt, :index_in_transaction]
  @tail_event [:engram, :crdt, :index_tail]
  @drain_event [:engram, :crdt, :room_drain]
  @start_event [:engram, :crdt, :room_start]
  @unroomed_step2_event [:engram, :crdt, :unroomed_step2]
  @doc_update_dedup_event [:engram, :crdt, :doc_update_dedup]
  @genesis_reply_event [:engram, :crdt, :genesis_reply]
  @checkpoint_event [:engram, :crdt, :index_checkpoint]
  @abort_event [:engram, :crdt, :checkpoint_abort]
  @projection_event [:engram, :crdt, :index_projection]
  @doc_event [:engram, :crdt, :checkpoint_doc]
  @update_event [:engram, :crdt, :update_appended]
  @sweep_event [:engram, :crdt, :state_sweep]
  @fence_drift_event [:engram, :crdt, :checkpoint_fence_drift]
  @delete_base_event [:engram, :crdt, :delete_base_check]
  @server_clock_event [:engram, :crdt, :server_clock]

  @doc """
  Every `{outcome, client}` tag pair `EngramWeb.CrdtChannel` emits on
  `[:engram, :crdt, :genesis_reply]`. `Engram.PromEx.ZeroInit` seeds each at 0
  so the first `occupied` after a deploy shows in `increase()`. A channel test
  asserts every emitted pair is listed here. `rival_lineage` is answered
  `occupied` on the wire: a create whose frame matched the row's text under
  another lineage (the create-race doubling it now prevents).
  """
  def genesis_reply_tags do
    for outcome <- [:stored, :absent, :occupied, :rival_lineage],
        client <- [:web, :obsidian_sync],
        do: %{outcome: outcome, client: client}
  end

  @impl true
  def event_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :crdt)

    Event.build(
      :engram_crdt_event_metrics,
      [
        # The stale-delete check on a `crdt_delete` with a `base_sv`
        # (Notes.check_delete_base/4), always a full doc rebuild. Revisit a
        # cheaper check only if its p95 passes ~20 ms.
        counter(
          metric_prefix ++ [:delete_base_check, :total],
          event_name: @delete_base_event,
          tags: [:outcome],
          description: "Stale-delete checks run (each a full doc rebuild)."
        ),
        distribution(
          metric_prefix ++ [:delete_base_check, :duration, :milliseconds],
          event_name: @delete_base_event,
          measurement: :duration,
          tags: [:outcome],
          description: "Stale-delete check time (a full doc rebuild).",
          reporter_options: Buckets.opts(Engram.PromEx.Crdt.DeleteBaseCheckBuckets),
          unit: {:native, :millisecond}
        ),
        # Rooms ARRIVING, paired with room_drain below (rooms leaving). Rate of
        # this over a bulk import is the direct measure of the detached genesis
        # seed's headline claim: creating notes must not allocate a room each.
        # Tagged by the call path that allocated it, NOT by vault or note (which
        # would be unbounded cardinality). `source` is a small closed set of
        # atoms fixed in code.
        #
        # Count alone says how many rooms an import allocated; it cannot say
        # WHY. The 2026-08-19 staging import measured 406 rooms for 1,516 notes
        # and the remaining 27% could not be attributed to a path, which is the
        # question the routing rework has to answer.
        # A write fence miss (checkpoint or REST) on a row whose body and
        # `notes` CRDT nonce copies drifted apart: that row can never be written
        # through the fence until repaired. Expected 0; any increase is a row to
        # fix by hand. `writer` is a closed set: checkpoint | rest | move.
        # `outcome`: repaired_a (case A, `notes` kept a nonce the body has no
        # state for: repaired in place, the write went through) or unrepaired
        # (case B, the nonces differ: still refused).
        counter(
          metric_prefix ++ [:checkpoint_fence_drift, :total],
          event_name: @fence_drift_event,
          description:
            "Write fence misses on a row with drifted CRDT nonce copies, by writer and outcome.",
          tags: [:writer, :outcome]
        ),
        # A server write's client-id clock check (`CrdtBridge`). Expected 0.
        # `regressed`: a write refused because its state held the note's
        # server id at a lower clock than the stored one (a lost edit
        # prevented). `behind_tail`: the tail held server-id ops past the
        # snapshot, so the write minted under a fresh id instead.
        counter(
          metric_prefix ++ [:server_clock, :total],
          event_name: @server_clock_event,
          description:
            "Server CRDT writes caught by the server client-id clock check, by outcome.",
          tags: [:outcome]
        ),
        counter(
          metric_prefix ++ [:room_start, :total],
          event_name: @start_event,
          description: "CRDT note rooms started (process actually created), by call path.",
          tags: [:source]
        ),
        # Engram-obsidian#658: a STEP2 for a doc the socket just released. Covered
        # ones are dropped with no room; the rest apply room-free under
        # room_start{source="trailing_step2"}. Proves where the doubled
        # handshake starts went, and shows a client flooding them.
        counter(
          metric_prefix ++ [:unroomed_step2, :total],
          event_name: @unroomed_step2_event,
          description:
            "STEP2 frames for a doc the socket had released, by outcome " <>
              "(covered = dropped, no room | applied | failed).",
          tags: [:outcome]
        ),
        # Room-free doc updates acked from memory as exact repeats (same
        # update_id), so no room started. The request-storm fix's proof.
        counter(
          metric_prefix ++ [:doc_update_dedup, :total],
          event_name: @doc_update_dedup_event,
          description: "Exact-repeat crdt_doc_update frames acked without a room."
        ),
        # A sum of :count, not a counter: `Engram.PromEx.ZeroInit` seeds all six
        # outcome x client series with a 0 at boot so `increase()` sees the
        # first `occupied` after a deploy, and a counter would count the seed.
        sum(
          metric_prefix ++ [:genesis_reply, :total],
          event_name: @genesis_reply_event,
          measurement: :count,
          description:
            "Successful crdt_create replies by genesis outcome (stored | absent | occupied) " <>
              "and client.",
          tags: [:outcome, :client]
        ),
        counter(
          metric_prefix ++ [:room_drain, :total],
          event_name: @drain_event,
          description:
            "CRDT idle room-drain events by phase (requested | reasked | request_failed | " <>
              "released | skipped_dead | skipped_unresponsive | lru_evicted).",
          tags: [:phase]
        ),
        counter(
          metric_prefix ++ [:index_checkpoint, :total],
          event_name: @checkpoint_event,
          description:
            "Per-vault CRDT index checkpoint outcomes by phase (ok | skipped_rotation | failed).",
          tags: [:phase]
        ),
        # #959. A note whose stored crdt_state cannot be decrypted aborts its
        # checkpoint forever: content freezes at the last good checkpoint while
        # every tick appends another tail row.
        #
        # `quarantined` is a DIMENSION, not a separate phase. Escalation must not
        # move an abort off `phase="unreadable_state"`, or an alert written
        # against that phase resolves the moment a note gets bad enough to cross
        # the threshold — silence on the worst notes. Alert on the phase; use the
        # dimension to sort by urgency.
        #
        # No note_id label. This is a per-note condition, but note_id is
        # unbounded cardinality (2026-07-02 audit). The counter tells you to
        # look; the log line carries the note_id and the tail depth.
        #
        # No depth gauge, deliberately. Tagged by phase it would flap between
        # notes every tick, and the depth read is capped at the threshold, so it
        # could never show the unbounded growth such a gauge would imply. Depth
        # belongs on the log line, where it is per-note by construction.
        counter(
          metric_prefix ++ [:checkpoint_abort, :total],
          event_name: @abort_event,
          description:
            "CRDT checkpoint aborts on unreadable stored state, by quarantine status. " <>
              "Sustained non-zero means a note is frozen and its tail log is growing; " <>
              "quarantined=true means it has crossed the depth threshold.",
          tags: [:phase, :quarantined]
        ),
        # #1706. `crdt_state_ciphertext` is the largest column in the database
        # and it grows monotonically with edit count, but nothing ever measured
        # how far it runs ahead of the text it encodes. Untagged and
        # distribution-only: the whole question is the SHAPE across notes, and
        # note_id / vault_id are unbounded labels (2026-07-02 audit).
        distribution(
          metric_prefix ++ [:checkpoint_doc, :bloat_ratio],
          event_name: @doc_event,
          measurement: :bloat_ratio,
          description:
            "CRDT doc state bytes divided by projected content bytes, per markdown checkpoint. " <>
              "1.0 means the encoded doc costs what its text costs; high values are accumulated " <>
              "tombstones and stale client IDs. Notes under " <>
              "Engram.Notes.CrdtBloat.min_content_bytes/0 take NO sample — their Yjs framing " <>
              "divides to a large ratio that is not bloat. Its `_count` is therefore lower " <>
              "than the state_bytes/content_bytes counts, by design.",
          reporter_options: Buckets.opts(Engram.PromEx.Crdt.BloatRatioBuckets)
        ),
        distribution(
          metric_prefix ++ [:checkpoint_doc, :state_bytes],
          event_name: @doc_event,
          measurement: :state_bytes,
          description: "Encoded Yjs v1 state size per markdown checkpoint.",
          reporter_options: Buckets.opts(Engram.PromEx.Crdt.StateBytesBuckets)
        ),
        distribution(
          metric_prefix ++ [:checkpoint_doc, :content_bytes],
          event_name: @doc_event,
          measurement: :content_bytes,
          description: "Projected markdown size per checkpoint — the bloat_ratio denominator.",
          reporter_options: Buckets.opts(Engram.PromEx.Crdt.ContentBytesBuckets)
        ),
        # Every crdt_update_log append's update size (CrdtPersistence). The
        # table only holds the unfolded survivors, so their average said
        # nothing about the write stream. Untagged: note/vault ids are
        # unbounded labels.
        distribution(
          metric_prefix ++ [:update, :bytes],
          event_name: @update_event,
          measurement: :bytes,
          description: "Yjs update size per CRDT update-log append, before encryption.",
          reporter_options: Buckets.opts(Engram.PromEx.Crdt.UpdateBytesBuckets)
        ),
        # Distinct client IDs per doc: state-vector growth, which the checkpoint
        # no longer resets (#958).
        distribution(
          metric_prefix ++ [:checkpoint_doc, :client_count],
          event_name: @doc_event,
          measurement: :client_count,
          description: "Distinct client IDs in the doc state vector per markdown checkpoint.",
          reporter_options: Buckets.opts(Engram.PromEx.Crdt.ClientCountBuckets)
        ),
        # #1706, the sweep half. The distributions above sample notes that were
        # OPENED, re-counting a frequently synced note on every open; these
        # gauges are one pass over every stored note
        # (`Engram.Workers.CrdtBloatSweep`), so they answer "how big is the
        # database and how much of it is bloat" rather than "what did traffic
        # look like".
        #
        # last_value, not distribution: the sweep already computed the
        # percentiles server-side over the true population. Re-bucketing them
        # would only lose precision, and a histogram of a handful of samples per
        # day is not a distribution.
        #
        # STALENESS CONTRACT — read before writing a query against these.
        #
        # A `last_value` gauge never expires: the reporter re-serves its last
        # sample on every scrape until something overwrites it. That is the
        # #1497 failure class (`config/runtime.exs`, the web-node Oban poll
        # gauges that froze a 494-job backlog for 40 minutes). Two consequences
        # specific to an event-driven gauge written by a cron job:
        #
        #   * Only the node that RAN the sweep holds a series. `Oban.Cron` is
        #     leader-gated, and `maintenance` does not run on `web`, so most
        #     nodes never export these at all — absent, not stale. Good.
        #   * Across a multi-task worker tier, consecutive runs can land on
        #     DIFFERENT tasks, leaving the previous one serving its last reading
        #     forever. Aggregate with `max by (instance)` or pick one instance —
        #     NEVER `sum`, which double-counts the byte totals.
        #
        # The sweep runs hourly mostly for this: an ECS task replacement
        # clears the table, so a deploy leaves every panel at "No data" until
        # the next run.
        #
        # The reporter is `PromEx.Storage.Peep` (config/config.exs). Peep
        # records 1 for a MISSING measurement key rather than skipping it, so
        # an emitter meaning "no sample" passes nil instead: an omitted key
        # would file every sub-floor note as a perfect 1.0 bloat ratio, the
        # exact artifact `Engram.Notes.CrdtBloat` exists to keep out. See
        # `CrdtCheckpoint.emit_doc_stats/3`.
        # The freshness signal. `last_value` never expires, so a sweep that stops
        # running keeps serving its last reading and reads as healthy on every
        # panel below — `absent()` cannot catch it because the series is still
        # there. Alert and panel on `time() - this`, not on the values.
        last_value(
          metric_prefix ++ [:state_sweep, :measured_at_unix],
          event_name: @sweep_event,
          measurement: :measured_at_unix,
          description:
            "Unix seconds at which the last full sweep cycle on this instance completed. " <>
              "A cycle spans several hourly runs (one key window each), so this ages by " <>
              "up to a cycle; use `last_run_at_unix` to see a stalled sweep."
        ),
        # The per-run heartbeat: set on every run, cycle complete or not.
        # Alert on `time() - this`, not on `measured_at_unix`.
        last_value(
          metric_prefix ++ [:state_sweep, :last_run_at_unix],
          event_name: @sweep_event,
          measurement: :last_run_at_unix,
          description:
            "Unix seconds at which the last sweep run on this instance finished, whether " <>
              "or not it completed a cycle. Expect it under ~1h (the cron period) plus a " <>
              "scrape interval."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :cycle_rows_read],
          event_name: @sweep_event,
          measurement: :cycle_rows_read,
          description:
            "note_index_state rows read so far in the open sweep cycle (live or not); 0 on " <>
              "the run that completes a cycle. Against `notes`, the cycle's progress."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :notes],
          event_name: @sweep_event,
          measurement: :notes,
          description:
            "Live notes (kind='note') in the database at the last sweep. The denominator for " <>
              "storage questions; `notes_with_state` is the subset that actually carries a " <>
              "CRDT snapshot."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :notes_with_state],
          event_name: @sweep_event,
          measurement: :notes_with_state,
          description:
            "Notes carrying a CRDT state snapshot. Below `notes` by the cohort migration " <>
              "20260706210000 NULLed and nothing re-seeds — those notes cost content bytes " <>
              "and no state bytes, so excluding them would overstate the bloat ratio."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :notes_measured],
          event_name: @sweep_event,
          measurement: :notes_measured,
          description:
            "Notes with state AND enough content to divide by — the denominator of every " <>
              "percentile below. The gap against `notes_with_state` is what the size floor " <>
              "keeps out of the percentiles. It is NOT purely empty notes: structural " <>
              "(.canvas) rows keep their data in Y.Maps and leave `content` untouched, so a " <>
              "fully populated board also lands in that gap. The sweep reads column lengths " <>
              "and cannot tell the two apart. The content floor is applied to STORED bytes " <>
              "(after compression), so a highly compressible note can fall under it."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :bloat_ratio_p50],
          event_name: @sweep_event,
          measurement: :bloat_ratio_p50,
          description:
            "Median state/content ratio across every stored note. Ratio and floor are on STORED bytes (after compression), not the projected plaintext the checkpoint-stream bloat_ratio uses, so the two differ."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :bloat_ratio_p90],
          event_name: @sweep_event,
          measurement: :bloat_ratio_p90,
          description:
            "p90 state/content ratio across every stored note. Ratio and floor are on STORED bytes (after compression), not the projected plaintext the checkpoint-stream bloat_ratio uses, so the two differ."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :bloat_ratio_p99],
          event_name: @sweep_event,
          measurement: :bloat_ratio_p99,
          description:
            "p99 state/content ratio across every stored note. Ratio and floor are on STORED bytes (after compression), not the projected plaintext the checkpoint-stream bloat_ratio uses, so the two differ."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :bloat_ratio_max],
          event_name: @sweep_event,
          measurement: :bloat_ratio_max,
          description:
            "Worst state/content ratio among notes above the 100-byte content floor. NOT " <>
              "the worst ratio in the database — a fully emptied note scores higher and is " <>
              "excluded by that floor, deliberately, because its ratio is Yjs framing over " <>
              "nothing rather than tombstone accumulation. Ratio and floor are on STORED bytes " <>
              "(after compression), unlike the checkpoint-stream bloat_ratio, which is " <>
              "projected plaintext."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :notes_over_threshold],
          event_name: @sweep_event,
          measurement: :notes_over_threshold,
          description:
            "Notes whose state exceeds 5x their content AND is at least 64 KB stored (#2097: " <>
              "ratio alone flagged heavy editing that cost nothing). Counted " <>
              "over `notes_measured`, so notes under the 100-byte content floor are NOT " <>
              "included: a note written then fully emptied has tiny content and large " <>
              "tombstone state, and lands in the excluded cohort rather than here. Sizes are " <>
              "STORED bytes (after compression), unlike the checkpoint-stream ratio."
        ),
        # Save-loop signal (#2097). "Writes" are `notes.version` bumps: every
        # CRDT checkpoint plus every REST/MCP write. Absent until a node has a
        # baseline from its previous sweep; never reported as a fake 0.
        last_value(
          metric_prefix ++ [:state_sweep, :notes_save_rate_over_threshold],
          event_name: @sweep_event,
          measurement: :notes_save_rate_over_threshold,
          description:
            "Notes written more than 120 times in the hour since the previous sweep " <>
              "(checkpoints plus REST/MCP writes, from notes.version deltas). A machine edit " <>
              "loop shows here long before it shows in bytes. Aggregate with max."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :save_rate_max_per_hour],
          event_name: @sweep_event,
          measurement: :save_rate_max_per_hour,
          description:
            "Most writes any one note took per hour since the previous sweep " <>
              "(notes.version delta). Aggregate with max."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :state_bytes_total],
          event_name: @sweep_event,
          measurement: :state_bytes_total,
          description:
            "Total STORED bytes (after compression, minus the AEAD tag) of crdt_state across every live note. Paired " <>
              "with content_bytes_total this is the reclaimable-storage estimate the history " <>
              "epic (#609) needs before sizing anything. Aggregate with max, never sum."
        ),
        last_value(
          metric_prefix ++ [:state_sweep, :content_bytes_total],
          event_name: @sweep_event,
          measurement: :content_bytes_total,
          description:
            "Total STORED bytes (after compression, minus the AEAD tag) of note content across every live note, " <>
              "including those carrying no CRDT state. Aggregate with max, never sum."
        ),
        # The WRITE side of the authority the projection metrics below read from.
        # Emitted by `Engram.Notes.Identity` (and by `Engram.Notes` for the
        # `:orphan` route). Without this the module's own argument — that an
        # unobserved subsystem is indistinguishable from an idle one — was
        # unfulfilled: a vault where every rename is refused mid-rotation looked
        # exactly like a vault nobody renamed.
        #
        # Tagged by all three keys on purpose. `phase` alone would merge a room
        # `:conflict` with a snapshot `:conflict`, losing the only dimension
        # that tells them apart. 2 ops x 5 routes x 9 phases bounds the series.
        counter(
          metric_prefix ++ [:index_claim, :total],
          event_name: @claim_event,
          description:
            "Server-side filemeta_v0 writes by op (claim | release | settle | dedupe), route " <>
              "(gate | room | snapshot | orphan) and phase (ok | conflict | rotation | " <>
              "room_exit | mailbox_empty | room_raised | load_failed | persist_failed | orphan_claim). " <>
              "route=gate phase=rotation is a write REFUSED before routing because a DEK " <>
              "rotation is running — the caller got an error and did not commit.",
          tags: [:op, :route, :phase]
        ),
        sum(
          metric_prefix ++ [:index_claim, :entries, :total],
          event_name: @claim_event,
          measurement: :entries,
          description: "Index entries touched by server-side claims/releases.",
          tags: [:op, :route, :phase]
        ),
        # Deliberately its own series. Folding it into index_claim made one
        # logical claim register two to four times and report as both :ok and
        # :conflict simultaneously.
        counter(
          metric_prefix ++ [:index_recheck, :total],
          event_name: @recheck_event,
          description: "Re-applications through a room that appeared during a snapshot write.",
          tags: [:op, :phase]
        ),
        # A tripwire, not an outcome. Sustained non-zero means a caller is
        # claiming inside a transaction, where a snapshot write rolls back with
        # the caller but a live-room write does not.
        counter(
          metric_prefix ++ [:index_in_transaction, :total],
          event_name: @in_transaction_event,
          description: "filemeta_v0 writes made inside a caller's transaction (should be 0).",
          tags: [:op]
        ),
        # #1391 — the index tail. `ok` should track index writes closely; a
        # sustained `failed` means claims are living only in room memory, which
        # is exactly the state the tail exists to prevent and is otherwise
        # invisible until a room dies and the claims are simply gone.
        counter(
          metric_prefix ++ [:index_tail, :total],
          event_name: @tail_event,
          description:
            "filemeta_v0 tail-log operations by phase (ok | failed | pruned | " <>
              "corrupt_row (dropped at the next fold) | undecryptable_row | apply_failed (kept) | " <>
              "skipped_rotation | prune_failed). " <>
              "A sustained `failed` " <>
              "OR `skipped_rotation` both mean the same thing — claims are living only in " <>
              "room memory and die with the process.",
          tags: [:phase]
        ),
        counter(
          metric_prefix ++ [:index_projection, :total],
          event_name: @projection_event,
          description:
            "Per-vault index projection runs by phase (converged | unresolved | no_snapshot | " <>
              "decrypt_failed | corrupt_snapshot | snoozed_rotation | snoozed_busy | busy_gave_up | " <>
              "user_gone), and rechecks that remove a note's extra paths (rechecked).",
          tags: [:phase]
        ),
        sum(
          metric_prefix ++ [:index_projection, :unresolved, :total],
          event_name: @projection_event,
          measurement: :unresolved,
          description:
            "Index entries a projection run could not apply (conflict, unknown note, malformed, " <>
              "or a note claimed by two paths).",
          tags: [:phase]
        ),
        # #3216: only moves while the `index_duplicate_heal` switch is on.
        sum(
          metric_prefix ++ [:index_projection, :duplicates_healed, :total],
          event_name: @projection_event,
          measurement: :duplicates_healed,
          description: "Notes whose extra index paths a projection run removed (#3216).",
          tags: [:phase]
        ),
        # #1550: an entry naming a note that never arrived, released once its
        # UUIDv7 mint time clears the grace period. Distinct from `unresolved`
        # on purpose — a released claim is resolved, not stuck, and burying it
        # in the same series would make it look like the vault stayed broken.
        sum(
          metric_prefix ++ [:index_projection, :released, :total],
          event_name: @projection_event,
          measurement: :released,
          description:
            "Index entries naming a note that never arrived, released once stale (#1550).",
          tags: [:phase]
        ),
        # Stale claims NOT released because the same id was released within
        # the window (`:released_index_claims`): a client re-claiming it. The
        # mint-time grace makes every such re-claim stale on arrival.
        sum(
          metric_prefix ++ [:index_projection, :release_skipped, :total],
          event_name: @projection_event,
          measurement: :release_skipped,
          description:
            "Stale index claims skipped because the same id was released within the last hour.",
          tags: [:phase]
        ),
        # A third (or later) release of the same id within 24 h on one node:
        # a client re-claiming what the server keeps taking back (prod
        # 2026-11-29). No user or vault tags; the warn log carries the vault.
        sum(
          metric_prefix ++ [:index_projection, :reclaim_loop, :total],
          event_name: @projection_event,
          measurement: :reclaim_loop,
          description:
            "Stale index claims released for the third time or more in 24 h (re-claim loop).",
          tags: [:phase]
        ),
        # An entry naming a note of ANOTHER vault of the same user: a device
        # published one vault's claims into another vault's index room (prod
        # 2026-11-29). Released at once. No user or vault tags.
        sum(
          metric_prefix ++ [:index_projection, :foreign_vault, :total],
          event_name: @projection_event,
          measurement: :foreign_vault,
          description: "Index entries naming a note of another vault, released at once.",
          tags: [:phase]
        )
      ]
    )
  end

  @impl true
  def polling_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :crdt)
    poll_rate = Keyword.get(opts, :crdt_poll_rate, 15_000)

    Polling.build(
      :engram_crdt_polling_metrics,
      poll_rate,
      {__MODULE__, :execute_room_metrics, []},
      [
        last_value(
          metric_prefix ++ [:rooms, :resident],
          event_name: @rooms_event,
          measurement: :resident,
          description:
            "CRDT rooms resident on THIS node. Compare against rooms_cap — sustained overshoot " <>
              "means the LRU is not keeping up. Aggregate with max by (instance), never sum. " <>
              "Overcounts, never undercounts: a room whose checkpoint timer died abnormally " <>
              "lingers until the next sweep prunes it."
        ),
        last_value(
          metric_prefix ++ [:rooms, :cap],
          event_name: @rooms_event,
          measurement: :cap,
          description:
            "The max_resident ceiling this node is enforcing. Shipped with the count so " <>
              "dashboards and alerts read a ratio instead of hardcoding the default."
        )
      ]
    )
  end

  @doc """
  Polled emitter for room residency. Reports the count and the ceiling it is
  judged against in ONE event, so the two can never be scraped from different
  moments and compared as if they were simultaneous.

  Cheap by design: an `:ets.info(_, :size)` and a config read. It deliberately
  does NOT prune dead entries first — see the moduledoc on why a scrape must not
  mutate the LRU's table.
  """
  @spec execute_room_metrics() :: :ok
  def execute_room_metrics do
    :telemetry.execute(
      @rooms_event,
      %{resident: CrdtRoomLru.resident_count(), cap: CrdtRoomLru.max_resident()},
      %{}
    )
  end
end

defmodule Engram.PromEx.Crdt.BloatRatioBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [1, 2, 3, 5, 10, 25, 50, 100, 500]
end

defmodule Engram.PromEx.Crdt.StateBytesBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [
    1_000,
    5_000,
    10_000,
    50_000,
    100_000,
    500_000,
    1_000_000,
    5_000_000
  ]
end

defmodule Engram.PromEx.Crdt.ContentBytesBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [500, 1_000, 5_000, 10_000, 50_000, 100_000, 500_000]
end

defmodule Engram.PromEx.Crdt.DeleteBaseCheckBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [1, 5, 10, 20, 50, 100, 250, 1_000]
end

defmodule Engram.PromEx.Crdt.UpdateBytesBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [
    64,
    256,
    1_024,
    4_096,
    16_384,
    65_536,
    262_144,
    1_048_576,
    5_242_880
  ]
end

defmodule Engram.PromEx.Crdt.ClientCountBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [1, 2, 5, 10, 25, 50, 100, 500, 1_000, 2_500, 5_000, 10_000]
end
