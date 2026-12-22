defmodule Engram.PromEx.Indexing do
  @moduledoc """
  PromEx plugin for index-maintenance telemetry. The rename repath metrics
  went with the repath (R3a: a rename makes no Qdrant write).

  Metrics:

    * `engram_prom_ex_indexing_rebuild_halted_total` and
      `engram_prom_ex_indexing_rebuild_drift_parked_total`: the v5 rebuild
      ledger halt (once per off transition) and drift parks (`Engram.Rebuild`).
    * `engram_prom_ex_indexing_rebuild_double_pay_parked_total`: rebuild
      notes parked before a second Voyage payment for the same content.
    * `engram_prom_ex_indexing_rebuild_meter_failed_total`: live ledger debits
      that failed and were carried to the end of the rebuild job.
    * `engram_prom_ex_indexing_rebuild_ledger_{budget,spent}_tokens`: the
      ledger (`Engram.Rebuild.ledger/0`), polled every 60 s on every node
      (aggregate with `max`, never `sum`). Absent until a dry run seals a
      budget. Spend past 1.1x the manifest is `spent > 1.1 * budget / 1.15`.
    * `engram_prom_ex_indexing_rebuild_gated_total{reason}`: rebuild and
      keyword-refresh jobs snoozed by `Engram.Rebuild.pace/1` /
      `qdrant_pace/1`: `tokens` (the maintenance bucket is spent for the
      minute), `disk` (Qdrant volume over `:rebuild_max_disk_percent`),
      `queue` (update queue over 100), `optimizer` (not green or points
      awaiting optimization) or `unavailable` (collection info unreadable).
    * `engram_prom_ex_indexing_link_rewrite_failures_total` — sum (of `count`) of
      per-source-note link-rewrite failures from `RewriteNoteLinks`
      (rename propagation, #648/#1231), tagged by `:reason`.
    * `engram_prom_ex_indexing_stale_points_leaked_total` — Qdrant points a
      re-index failed to delete after its chunk rows stopped naming them
      (#1592). Each one is deleted content that stays searchable until
      `OrphanSweep`'s weekly point pass reaps it, so a sustained non-zero rate
      is a correctness signal, not a performance one. Expected flat zero.

    * `engram_prom_ex_indexing_maintenance_embed_tokens_total` — embed tokens
      sent by version rebuilds (a chunker or embed-model bump on unchanged
      content). That spend is ours, never charged to a user's embed cap, so
      this is the only place it is counted. Untagged.

    * `engram_prom_ex_indexing_maintenance_refused_total{reason}`: keep-dense
      maintenance passes (a recap, a version rebuild) that could not index the
      note dense and left it as it was, parked until edited (`EmbedNote`).
      `reason`: `per_note_cap` (still over the per-note cap after merging),
      `oversized_chunk` (one chunk over the 7,500-token merge ceiling) or
      `account_budget` (the account's points budget). Each note counts once
      per content: a steady rate means new over-cap notes, not a loop.

    * `engram_prom_ex_indexing_points_written_total`: Qdrant points written
      by a commit (reused points excluded), tagged by `:kind` (`prose | data |
      frontmatter | drawing | canvas | base`) and `:dense` (`"true" | "false"`).
      Sizes each embed-less lever. `drawing` stays 0 while drawing data is
      dropped; canvas and base are labelled from the note path.

    * `engram_prom_ex_indexing_lang_detect_total{lang}`: note language
      detections at index time (`Indexing.note_languages/1`), tagged with the
      stemmer code (`en`, `de`, ... the 23 in `lang_detect.rs` LANGS) or `raw`
      (no stemmer: non-Latin, no prose, or under the confidence floor). The
      real language mix of indexed notes. Search queries do not count. A
      retried pass counts again.

    * `engram_prom_ex_indexing_chunks_total`: chunks per committed pass, tagged
      by `:outcome` (`embedded | reused | legacy`); the reuse ratio is
      `(reused + legacy) / (embedded + reused + legacy)`. `legacy`: reused
      only by its pre-R3c inputs (`Indexing.legacy_reuse/6`); the R3c
      contract deletes that candidate once it reads 0 for 30 days.
    * `engram_prom_ex_indexing_rename_embed_{chunks,tokens}_total{deferred}`:
      rename-attributed embed spend (Engram#2655): chunks (and their estimated
      tokens) whose text is unchanged but whose title or heading prefix moved,
      counted once per burst. `deferred="true"` is a typed edit's keyword
      pass (its dense bill follows at settle), `"false"` an immediate pass.
      An estimate: counts cache hits and undone renames, misses a rename
      made after another edit in the same settle window. PromQL: `docs/context/embed-cost-metrics.md`.
    * `engram_prom_ex_indexing_embed_passes_total{outcome, trigger, actor, merged}`: one per
      committed `EmbedNote` pass. `outcome`: `embedded` (sent Voyage tokens),
      `deferred` (a typed edit's keyword-only pass, dense waits for the note
      to settle) or `none` (nothing to send, or the budget refused it).
      `trigger`: the token metric's enum (`Embedders.UsageLabels`), where
      `settle` / `max_wait` are the settled dense pass
      (`Workers.EmbedNoteDense`). PromQL: `docs/context/embed-cost-metrics.md`.
    * `engram_prom_ex_indexing_frontmatter_keys_skipped_total`: new
      user-added frontmatter keys left out of the payload and `note_attrs`
      because the user is at the per-user key cap (`FrontmatterKeys.cap/0`).
      Untagged. Expected flat zero; a sustained rate means a user (or a
      generator) is minting keys.
    * `engram_prom_ex_indexing_vector_cache_{hits,misses,written_bytes}_total`:
      the vector cache (`Engram.Indexing.VectorCache`). Hit rate is
      hits / (hits + misses); written bytes sizes the table. Untagged.
    * `engram_prom_ex_indexing_vector_cache_skipped_rows_total`: rows the cache
      refused to write, tagged by `:reason` (`rotation | note_deleted`). A
      sustained rate means the cache is not saving the retries it exists for.
    * `engram_prom_ex_indexing_payload_reconcile_total`: notes handled by
      `ReconcileNotePayloads`, tagged by `:outcome` (`checked`: notes the
      heal stamped or the `n` backfill checked; `n_points`: POINTS the `n`
      backfill wrote; `legacy_v3`: notes with legacy v3 points, with those
      points in `legacy_v3_points`; the backfill merges the identity
      `u v n` onto them and stamps the note, so each is counted once). The
      heal rewrites no point (R3a).
    * `engram_prom_ex_indexing_payload_reconcile_cancelled_total`: reconcile
      jobs cancelled on a 4xx Qdrant refusal, tagged by `:http_status`
      (100..599, bounded). Any increase means a request Qdrant refuses on
      every attempt (#2138): the hourly re-check would cancel it forever.

    * `engram_prom_ex_indexing_reconcile_found_total{reason, missed}`: notes
      the `ReconcileEmbeddings` backstop queued, by `reason`
      (`content_stale | never_embedded | dense_missing | version | relink`)
      and `missed` (`true`: a content change no event queued, see
      `ReconcileEmbeddings`). The event path is healthy while
      `sum(increase(...{missed="true"}[7d]))` stays near zero.

    * The daily embed ceiling (`Engram.EmbedCeiling`), all untagged: polled
      every 60 s on every node (aggregate with `max`, never `sum`),
      `engram_prom_ex_indexing_embed_ceiling_max_user_tokens` (most tokens one
      user spent today, UTC), `..._max_user_share` (that over the default
      ceiling; alert at 0.5) and `..._users_over` (users at or over it); and
      counters `engram_prom_ex_indexing_embed_ceiling_parked_total` (passes
      parked keyword-only), `..._hits_total` (user-days that reached it) and
      `..._keyword_searches_total` (searches run keyword-only). No per-user
      series, by design.

  `engram_prom_ex_indexing_queue_oldest_age_seconds` (polled, `max`) is the
  oldest due `:indexing` job's wait, and
  `engram_prom_ex_indexing_link_rewrite_held_total{reason}` counts rewrite pages
  held by database pressure.
  `engram_prom_ex_indexing_link_rewrite_reused_name_left_total` counts links a
  rename left as typed because another note took the old name since (#3155).

  Cardinality contract: only `:outcome`/`:reason`/`:kind`/`:dense`/`:missed`/`:trigger`
  (closed enums) and `:http_status` (an HTTP status). NEVER add note_id, user_id, or vault_id.
  """

  use PromEx.Plugin

  require Logger

  @link_rewrite_failed_event [:engram, :links, :rewrite, :failed]
  @link_rewrite_held_event [:engram, :links, :rewrite, :held]
  @link_rewrite_reused_event [:engram, :links, :rewrite, :reused_name_left]
  @queue_age_event [:engram, :indexing, :queue_age]
  @stale_points_leaked_event [:engram, :indexing, :stale_points_leaked]
  @rebuild_halted_event [:engram, :rebuild, :halted]
  @rebuild_drift_event [:engram, :rebuild, :drift_parked]
  @rebuild_double_pay_event [:engram, :rebuild, :double_pay_parked]
  @rebuild_meter_failed_event [:engram, :rebuild, :meter_failed]
  @rebuild_gated_event [:engram, :rebuild, :gated]
  @rebuild_ledger_event [:engram, :rebuild, :ledger]
  @maintenance_embed_event [:engram, :embed, :maintenance]
  @maintenance_refused_event [:engram, :indexing, :maintenance_refused]
  @points_written_event [:engram, :indexing, :points_written]
  @lang_detect_event [:engram, :indexing, :lang_detect]
  @chunks_event [:engram, :indexing, :chunks]
  @rename_embed_event [:engram, :indexing, :rename_embed]
  @embed_pass_event [:engram, :embed, :pass]
  @keys_skipped_event [:engram, :frontmatter_keys, :skipped]
  @vector_cache_lookup_event [:engram, :vector_cache, :lookup]
  @vector_cache_write_event [:engram, :vector_cache, :write]
  @vector_cache_skipped_event [:engram, :vector_cache, :skipped]
  @reconcile_found_event [:engram, :reconcile, :found]
  @embed_ceiling_event [:engram, :embed_ceiling, :today]
  @embed_ceiling_parked_event [:engram, :embed, :ceiling_parked]
  @embed_ceiling_hit_event [:engram, :abuse, :embed_ceiling_hit]
  @embed_ceiling_search_event [:engram, :embed, :ceiling_search]

  @impl true
  def polling_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    prefix = PromEx.metric_prefix(otp_app, :indexing)

    [
      Polling.build(
        :engram_rebuild_ledger_polling_metrics,
        Keyword.get(opts, :rebuild_ledger_poll_rate, :timer.seconds(60)),
        {__MODULE__, :execute_rebuild_ledger, []},
        [
          last_value(prefix ++ [:rebuild, :ledger, :budget_tokens],
            event_name: @rebuild_ledger_event,
            measurement: :budget_tokens,
            description:
              "v5 rebuild ledger budget: 1.15x the dry-run manifest's estimated tokens."
          ),
          last_value(prefix ++ [:rebuild, :ledger, :spent_tokens],
            event_name: @rebuild_ledger_event,
            measurement: :spent_tokens,
            description: "Voyage tokens the v5 rebuild pass has debited to its ledger."
          )
        ]
      ),
      Polling.build(
        :engram_embed_ceiling_polling_metrics,
        Keyword.get(opts, :embed_ceiling_poll_rate, :timer.seconds(60)),
        {__MODULE__, :execute_embed_ceiling, []},
        [
          last_value(prefix ++ [:embed_ceiling, :max_user_tokens],
            event_name: @embed_ceiling_event,
            measurement: :max_user_tokens,
            description: "Most embed tokens any one user spent today (UTC), no user label."
          ),
          last_value(prefix ++ [:embed_ceiling, :max_user_share],
            event_name: @embed_ceiling_event,
            measurement: :max_user_share,
            description:
              "That maximum as a share of the default daily embed ceiling (1.0 = at it)."
          ),
          last_value(prefix ++ [:embed_ceiling, :users_over],
            event_name: @embed_ceiling_event,
            measurement: :users_over,
            description: "Users at or over the default daily embed ceiling today (UTC)."
          )
        ]
      )
    ] ++ queue_age_polling(prefix, opts)
  end

  # Off in the test suite (`config/test.exs`): the poller has no sandbox
  # owner, so it would query on whichever test's connection is shared, and be
  # cut off mid-query when that test ends.
  defp queue_age_polling(prefix, opts) do
    if Application.get_env(:engram, :queue_age_poll, true) do
      [
        Polling.build(
          :engram_indexing_queue_age_polling_metrics,
          Keyword.get(opts, :queue_age_poll_rate, :timer.seconds(30)),
          {__MODULE__, :execute_queue_age, []},
          [
            last_value(prefix ++ [:queue_oldest_age_seconds],
              event_name: @queue_age_event,
              measurement: :oldest_age_s,
              description:
                "Seconds the oldest available :indexing job has been due; 0 when none. " <>
                  "Same DB value on every node: max."
            )
          ]
        )
      ]
    else
      []
    end
  end

  # One probe per priority: the index is (state, queue, priority, scheduled_at),
  # so a bare `min(scheduled_at)` reads every waiting job. `clock_timestamp/0`,
  # not `now()`: the age is at read time.
  @queue_age_sql """
  SELECT COALESCE(GREATEST(EXTRACT(EPOCH FROM
    (clock_timestamp() AT TIME ZONE 'utc') - min(j.scheduled_at)), 0), 0)::int
  FROM generate_series(0, 9) AS p(priority)
  CROSS JOIN LATERAL (
    SELECT scheduled_at FROM oban_jobs
    WHERE state = 'available' AND queue = 'indexing' AND priority = p.priority
    ORDER BY scheduled_at
    LIMIT 1
  ) AS j
  """

  @doc false
  # #3060 S5 gate 6: how long other work has waited on `:indexing`. 0 is
  # emitted when nothing waits, so `last_value` never freezes on an old age.
  # Ten short index descents; a failed read is skipped, as the ledger poll's is.
  @spec execute_queue_age() :: :ok
  def execute_queue_age do
    %{rows: [[age]]} = Engram.Repo.query!(@queue_age_sql)
    :telemetry.execute(@queue_age_event, %{oldest_age_s: age}, %{})
  rescue
    e -> poll_skipped("indexing queue age", inspect(e.__struct__))
  catch
    kind, _ -> poll_skipped("indexing queue age", Atom.to_string(kind))
  end

  @doc false
  # Today's ceiling numbers (`Engram.EmbedCeiling.stats/0`), one aggregate
  # read per tick on every node (aggregate with `max`, never `sum`). Nothing
  # while the ceiling is off or limits are not enforced. A failed read is
  # skipped, as the ledger poll's is.
  @spec execute_embed_ceiling() :: :ok
  def execute_embed_ceiling do
    case Engram.EmbedCeiling.stats() do
      %{max: max, share: share, over: over} ->
        :telemetry.execute(
          @embed_ceiling_event,
          %{max_user_tokens: max, max_user_share: share, users_over: over},
          %{}
        )

      nil ->
        :ok
    end

    :ok
  rescue
    e -> poll_skipped("embed ceiling", inspect(e.__struct__))
  catch
    kind, _ -> poll_skipped("embed ceiling", Atom.to_string(kind))
  end

  @doc false
  # One ledger read per tick, on every node. telemetry_poller drops a
  # measurement that raises for good, so a failed read is skipped here; the
  # next tick retries. No ledger (before the dry run seals) emits nothing.
  @spec execute_rebuild_ledger() :: :ok
  def execute_rebuild_ledger do
    case Engram.Rebuild.ledger() do
      %{budget_tokens: budget, spent_tokens: spent} ->
        :telemetry.execute(
          @rebuild_ledger_event,
          %{budget_tokens: budget, spent_tokens: spent},
          %{}
        )

      nil ->
        :ok
    end

    :ok
  rescue
    e -> poll_skipped("rebuild ledger", inspect(e.__struct__))
  catch
    kind, _ -> poll_skipped("rebuild ledger", Atom.to_string(kind))
  end

  defp poll_skipped(what, why) do
    Logger.warning("#{what} poll skipped: #{why}")
    :ok
  end

  @payload_reconcile_event [:engram, :indexing, :payload_reconcile]
  @payload_reconcile_cancelled_event [:engram, :indexing, :payload_reconcile_cancelled]

  @impl true
  def event_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :indexing)

    Event.build(
      :engram_indexing_event_metrics,
      [
        sum(
          metric_prefix ++ [:embed_ceiling, :parked, :total],
          event_name: @embed_ceiling_parked_event,
          measurement: :count,
          description:
            "Embed passes that ran keyword-only and parked until the next UTC day " <>
              "because the user reached the daily embed ceiling."
        ),
        sum(
          metric_prefix ++ [:embed_ceiling, :hits, :total],
          event_name: @embed_ceiling_hit_event,
          measurement: :count,
          description: "User-days that reached the daily embed ceiling (once per user per day)."
        ),
        sum(
          metric_prefix ++ [:embed_ceiling, :keyword_searches, :total],
          event_name: @embed_ceiling_search_event,
          measurement: :count,
          description:
            "Searches run keyword-only because the user is over the daily embed ceiling."
        ),
        sum(
          metric_prefix ++ [:reconcile_found, :total],
          event_name: @reconcile_found_event,
          measurement: :count,
          description:
            "Notes the reconcile backstop queued, by reason; missed=true is a content " <>
              "change no event queued (expected near zero).",
          tags: [:reason, :missed]
        ),
        # A sum of `count`, not a counter: a folder chain reports all of a
        # page's skipped entries in one event. Same exported name and type.
        sum(
          metric_prefix ++ [:link_rewrite, :failures, :total],
          event_name: @link_rewrite_failed_event,
          measurement: :count,
          description:
            "Per-source-note link-rewrite failures (rename propagation, #648/#1231). " <>
              ":reason is a closed set — known pipeline error atoms plus " <>
              ":exception/:other buckets (RewriteNoteLinks.telemetry_failure_reason/1).",
          tags: [:reason]
        ),
        sum(
          metric_prefix ++ [:link_rewrite, :held, :total],
          event_name: @link_rewrite_held_event,
          measurement: :count,
          description:
            "Link-rewrite pages snoozed because the database was under pressure, by " <>
              "Throttle.pressure/0 reason.",
          tags: [:reason]
        ),
        sum(
          metric_prefix ++ [:link_rewrite, :reused_name_left, :total],
          event_name: @link_rewrite_reused_event,
          measurement: :count,
          description: "Links newer than a rename, left as typed: another note holds the name."
        ),
        sum(
          metric_prefix ++ [:stale_points_leaked, :total],
          event_name: @stale_points_leaked_event,
          measurement: :count,
          description:
            "Qdrant points a re-index could not delete once its chunk rows stopped " <>
              "naming them (#1592) — deleted content still searchable until OrphanSweep " <>
              "reaps it. Untagged by design; per-note detail is in the log line."
        ),
        sum(
          metric_prefix ++ [:maintenance_embed_tokens, :total],
          event_name: @maintenance_embed_event,
          measurement: :tokens,
          description:
            "Embed tokens sent by version rebuilds (chunker or embed-model bump, content " <>
              "unchanged): our maintenance spend, never charged to a user's embed cap."
        ),
        sum(
          metric_prefix ++ [:maintenance_refused, :total],
          event_name: @maintenance_refused_event,
          measurement: :count,
          description:
            "Keep-dense maintenance passes (recap, version rebuild) refused and parked " <>
              "until edited, by reason: per_note_cap, oversized_chunk or account_budget.",
          tags: [:reason]
        ),
        sum(
          metric_prefix ++ [:points_written, :total],
          event_name: @points_written_event,
          measurement: :count,
          description:
            "Qdrant points written by a commit (reused excluded), by chunk kind and " <>
              "whether the point carries a dense vector.",
          tags: [:kind, :dense]
        ),
        counter(
          metric_prefix ++ [:lang_detect, :total],
          event_name: @lang_detect_event,
          description:
            "Note language detections at index time, by stemmer code (en, de, ...) or raw " <>
              "(no stemmer: non-Latin, no prose, or under the confidence floor).",
          tags: [:lang]
        ),
        sum(
          metric_prefix ++ [:chunks, :total],
          event_name: @chunks_event,
          measurement: :count,
          description:
            "Chunks a committed indexing pass wrote, by outcome: embedded (new point), reused (kept in place), or legacy (kept, matched by its pre-R3c inputs). (reused + legacy) / all is the reuse ratio.",
          tags: [:outcome]
        ),
        sum(
          metric_prefix ++ [:rename_embed, :chunks, :total],
          event_name: @rename_embed_event,
          measurement: :chunks,
          description:
            "Chunks re-embedded only because their title or heading prefix changed (text " <>
              "unchanged), counted once per burst by the pass that first sees it. `deferred`: " <>
              "a typed edit's keyword pass, the dense bill follows at settle.",
          tags: [:deferred]
        ),
        sum(
          metric_prefix ++ [:rename_embed, :tokens, :total],
          event_name: @rename_embed_event,
          measurement: :tokens,
          description:
            "Estimated tokens (bytes/4) of the title/heading-rename re-embeds above: an estimate " <>
              "of paid Voyage tokens (counts cache hits, misses a rename after an earlier edit).",
          tags: [:deferred]
        ),
        counter(
          metric_prefix ++ [:embed_passes, :total],
          event_name: @embed_pass_event,
          description:
            "Committed EmbedNote passes, by outcome (embedded: sent Voyage tokens; deferred: " <>
              "keyword-only, dense waits for the note to settle; none: nothing to send or refused) " <>
              "and trigger (edit, settle, max_wait, rebuild, upgrade, retry, reconcile, or a priority-9 " <>
              "reason: first_sync, budget_wake, restore, dek_guard, poison_retry), actor (mcp, plugin, " <>
              "web, rest, system) and merged (the pass sent a merged chunk group).",
          tags: [:outcome, :trigger, :actor, :merged]
        ),
        sum(
          metric_prefix ++ [:frontmatter_keys_skipped, :total],
          event_name: @keys_skipped_event,
          measurement: :count,
          description:
            "New user-added frontmatter keys skipped at the per-user key cap " <>
              "(left out of the payload and note_attrs, never an indexing error)."
        ),
        sum(
          metric_prefix ++ [:vector_cache, :hits, :total],
          event_name: @vector_cache_lookup_event,
          measurement: :hits,
          description: "Dense texts served from the vector cache: Voyage tokens not paid."
        ),
        sum(
          metric_prefix ++ [:vector_cache, :misses, :total],
          event_name: @vector_cache_lookup_event,
          measurement: :misses,
          description: "Dense texts the vector cache did not hold, so Voyage embeds them."
        ),
        sum(
          metric_prefix ++ [:vector_cache, :written_bytes, :total],
          event_name: @vector_cache_write_event,
          measurement: :bytes,
          description: "Ciphertext bytes written to embedding_cache (table growth)."
        ),
        sum(
          metric_prefix ++ [:vector_cache, :skipped_rows, :total],
          event_name: @vector_cache_skipped_event,
          measurement: :rows,
          description:
            "Vector cache rows not written (DEK rotation running or DEK moved on, " <>
              "or the note was deleted mid-embed): vectors a retry pays for again.",
          tags: [:reason]
        ),
        sum(
          metric_prefix ++ [:rebuild, :halted, :total],
          event_name: @rebuild_halted_event,
          measurement: :count,
          description:
            "v5 rebuild ledger halts: once per off transition, when a debit passes the budget."
        ),
        counter(
          metric_prefix ++ [:rebuild, :drift_parked, :total],
          event_name: @rebuild_drift_event,
          description:
            "v5 rebuild notes parked for costing over 1.5x their estimate and 50k tokens."
        ),
        sum(
          metric_prefix ++ [:rebuild, :double_pay_parked, :total],
          event_name: @rebuild_double_pay_event,
          measurement: :count,
          description: "v5 rebuild notes parked before paying Voyage twice for the same content."
        ),
        sum(
          metric_prefix ++ [:rebuild, :meter_failed, :total],
          event_name: @rebuild_meter_failed_event,
          measurement: :count,
          description:
            "v5 rebuild ledger debits that failed live and were carried to the job's end."
        ),
        counter(
          metric_prefix ++ [:rebuild, :gated, :total],
          event_name: @rebuild_gated_event,
          description:
            "Rebuild and keyword-refresh jobs snoozed by pacing: tokens, disk, queue, optimizer or unavailable.",
          tags: [:reason]
        ),
        sum(
          metric_prefix ++ [:payload_reconcile, :total],
          event_name: @payload_reconcile_event,
          measurement: :count,
          description:
            "Notes handled by ReconcileNotePayloads, by outcome (checked, legacy_v3); " <>
              "n_points counts points given n, " <>
              "legacy_v3_points the v3 points of legacy_v3 notes.",
          tags: [:outcome]
        ),
        sum(
          metric_prefix ++ [:payload_reconcile_cancelled, :total],
          event_name: @payload_reconcile_cancelled_event,
          measurement: :count,
          description: "ReconcileNotePayloads jobs cancelled on a 4xx Qdrant refusal, by status.",
          tags: [:http_status]
        )
      ]
    )
  end
end
