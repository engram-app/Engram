defmodule Engram.PromEx.Search do
  @moduledoc """
  PromEx plugin for the search pipeline (`Engram.Search.search/4`).

  Subscribes to:

    * `[:engram, :search, :request, :stop]` — metadata `%{status: :ok | :error,
      cross_vault: boolean, rerank: :on | :off}`.
    * `[:engram, :search, :decrypt_failed]` — already registered as a
      Telemetry.Metrics counter in `EngramWeb.Telemetry`; mirroring it
      here so the metric also lands in the PromEx registry without
      double-emitting (telemetry_metrics is fan-out safe — same event
      can drive multiple registries).

  Metrics:

    * `engram_prom_ex_search_request_total` — tags `[:status,
      :cross_vault, :rerank, :filtered, :scope, :surface]` (#2697): `scope`
      is none / ids / exclude / too_wide, `surface` mcp /
      rest / web / plugin / internal. Latency is read from Tempo spans, not
      a histogram here.
    * `engram_prom_ex_search_empty_total` (tag `[:filtered]`): searches
      that returned nothing.
    * `engram_prom_ex_search_filter_page_total` (tags `[:status, :surface,
      :empty]`): filter-only listings (`Search.filter_page/4`), one per
      request. Not searches: no Qdrant, embedder or budget.
    * `engram_prom_ex_search_filter_resolve_milliseconds` (tags `[:scope,
      :path, :ids]`): Postgres resolving a search's filter (`[:engram,
      :search, :filter_resolve]`). `path` is how Qdrant got the scope (`ids`
      on `n`, or `post_filter`: the tenant, filtered in Postgres), `ids` the
      note-id count sent, bucketed (`0`, `1-99`, `100-1023`, `1024-10240`,
      `none`).
    * `engram_prom_ex_search_gate_total` (tags `[:outcome, :gate,
      :upstream]`: `ok` or `busy`; `admission`, `qdrant`, `pool` or `shadow`, a shadow
      compare's sample, never live traffic) and `engram_prom_ex_search_gate_wait_milliseconds`: every
      search through `Engram.Search.Gate`, `[:engram, :search, :gate]`.
    * `engram_prom_ex_search_hits_dropped_total`: sum of `count` from
      `[:engram, :search, :hit_dropped]`, tag `[:reason]`.
    * `engram_prom_ex_search_text_missing_total`: sum of `count` from
      `[:engram, :search, :text_missing]`.
    * `engram_prom_ex_search_hits_total`: sum of `count` from
      `[:engram, :search, :hits]`, every candidate on the Postgres read path
      (the ratio denominator for the two above).
    * `engram_prom_ex_search_post_filter_total`: `[:engram, :search,
      :post_filter]`, tags `[:rounds, :short]`.
    * `engram_prom_ex_search_phrase_checked_total` and
      `..._phrase_promoted_total`: `checked` / `promoted` of
      `[:engram, :search, :phrase_check]`.
    * `engram_prom_ex_search_name_terms_scan_capped_total`: sum of `count`
      from `[:engram, :search, :name_terms, :scan_capped]`, tag `[:kind]`
      (0 notes, 1 folders): query terms whose name-terms scan hit its cap
      before its live budget, i.e. dead rows outran the sweep.
    * Name-index self-heal outcomes (`@heal_events`), each a sum of `count`
      with tag `[:reason]`: `engram_prom_ex_search_name_terms_skipped_total`
      (`[:engram, :name_terms, :skipped]`: refs parked for good, a name that
      never decrypts or a key that never loads) and
      `engram_prom_ex_search_name_terms_deferred_total`
      (`[:engram, :name_terms, :deferred]`: refs left stale on a transient
      key error, `Engram.Crypto.key_outcome/1` `:later`, retried by the
      drain), and the same pair for the S2 name backfill
      (`engram_prom_ex_search_note_name_skipped_total` /
      `_deferred_total`, `[:engram, :note_name, :skipped | :deferred]`,
      `Engram.Workers.BackfillNoteNames`). A steady deferred rate is a user
      whose key keeps failing.

  Cardinality contract: only the booleans/atoms above. NEVER add
  user_id, vault_id, or the query string.
  """

  use PromEx.Plugin

  alias Engram.PromEx.Buckets

  alias Engram.PromEx.Search.{
    FilterResolveBuckets,
    GateWaitBuckets,
    OverlapBuckets,
    PhaseBuckets,
    RankBuckets,
    ShareBuckets,
    SimilarityBuckets
  }

  @stop_event [:engram, :search, :request, :stop]
  @degraded_event [:engram, :search, :degraded]
  @keyword_fallback_event [:engram, :search, :keyword_fallback]
  @keyword_read_event [:engram, :search, :keyword_read]
  @failed_event [:engram, :search, :failed]
  @keyword_shadow_event [:engram, :search, :keyword_shadow]
  @keyword_shadow_open_event [:engram, :search, :keyword_shadow_open]
  @dense4_shadow_event [:engram, :search, :dense4_shadow]
  @dense4_agreement_event [:engram, :search, :dense4_shadow_agreement]
  @dense4_similarity_event [:engram, :search, :dense4_shadow_similarity]
  @dense4_duration_event [:engram, :search, :dense4_shadow_duration]
  @dense4_open_event [:engram, :search, :dense4_shadow_open]
  @keyword_breaker_event [:engram, :search, :keyword_breaker]
  @keyword_reconcile_event [:engram, :keyword_reconcile, :run]
  @keyword_repair_event [:engram, :keyword_reconcile, :repair]
  @keyword_unmatched_event [:engram, :keyword_reconcile, :unmatched]
  @feed_trim_event [:engram, :keyword_feed, :trim]
  @feed_gen_lost_event [:engram, :keyword_feed, :gen_lost]
  @hit_dropped_event [:engram, :search, :hit_dropped]
  @text_missing_event [:engram, :search, :text_missing]
  @hits_event [:engram, :search, :hits]
  @text_stale_event [:engram, :search, :text_stale]
  @phrase_check_event [:engram, :search, :phrase_check]
  @post_filter_event [:engram, :search, :post_filter]
  @name_terms_capped_event [:engram, :search, :name_terms, :scan_capped]
  @gate_event [:engram, :search, :gate]
  @filter_resolve_event [:engram, :search, :filter_resolve]
  @filter_page_event [:engram, :search, :filter_page]
  @phase_event [:engram, :search, :phase]

  # Emitters that predate the filter labels (#2697) still count.
  @request_defaults %{filtered: false, scope: :none, surface: :internal}

  # Self-heal outcomes of the name indexes, one sum per event, tag `reason`:
  # `{metric, event, description}`. Add a name index's pair here.
  @heal_events [
    {:name_terms_skipped, [:engram, :name_terms, :skipped],
     "Name-terms refs parked for good (never decrypts, key never loads), by reason."},
    {:name_terms_deferred, [:engram, :name_terms, :deferred],
     "Name-terms refs left stale on a transient key error, retried by the drain, by reason."},
    {:note_name_skipped, [:engram, :note_name, :skipped],
     "Note/attachment/folder names parked for good (never decrypts, key never loads), by reason."},
    {:note_name_deferred, [:engram, :note_name, :deferred],
     "Note/attachment/folder names left for a later walk on a key that did not load, by reason."}
  ]

  @impl true
  def event_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :search)

    Event.build(
      :engram_search_event_metrics,
      [
        counter(
          metric_prefix ++ [:request, :total],
          event_name: @stop_event,
          description:
            "Search requests by status, cross-vault, rerank, filtered, scope, surface.",
          tags: [:status, :cross_vault, :rerank, :filtered, :scope, :surface],
          tag_values: &Map.merge(@request_defaults, &1)
        ),
        counter(
          metric_prefix ++ [:empty, :total],
          event_name: @stop_event,
          description: "Searches that returned no result, by filtered.",
          keep: &(&1[:empty] == true),
          tags: [:filtered],
          tag_values: &Map.merge(@request_defaults, &1)
        ),
        counter(
          metric_prefix ++ [:filter_page, :total],
          event_name: @filter_page_event,
          description: "Filter-only listings (no query), by status, surface and empty.",
          tags: [:status, :surface, :empty]
        ),
        distribution(
          metric_prefix ++ [:filter_resolve, :milliseconds],
          event_name: @filter_resolve_event,
          measurement: :duration,
          description:
            "Time Postgres took to resolve a search's filter, by scope, path and id-count bucket.",
          reporter_options: Buckets.opts(FilterResolveBuckets),
          tags: [:scope, :path, :ids],
          unit: {:native, :millisecond}
        ),
        # Where a search's time goes: retrieve (the Qdrant legs and their
        # fusion, with the query embed, except a post-filtered search's: that
        # one embeds once before its rounds, untimed here; the name leg's
        # Postgres recall is untimed too), post_filter (once per round),
        # note_fetch (Postgres rows), decrypt, rerank, build (scrub +
        # windowing). One label, `phase`: 6 values.
        distribution(
          metric_prefix ++ [:phase, :milliseconds],
          event_name: @phase_event,
          measurement: :duration,
          description: "Duration of each search phase, by phase.",
          reporter_options: Buckets.opts(PhaseBuckets),
          tags: [:phase],
          unit: {:native, :millisecond}
        ),
        # The per-node search concurrency cap (`Engram.Search.Gate`): every
        # search by `outcome` (`ok` got a slot, `busy` was refused), and how
        # long it waited. A busy rate is callers turned away; a rising ok wait
        # is the queue doing its job before it starts refusing.
        counter(
          metric_prefix ++ [:gate, :total],
          event_name: @gate_event,
          description:
            "Searches through the concurrency gates, by outcome (ok or busy), gate " <>
              "(admission, qdrant, pool) and pool upstream.",
          tags: [:outcome, :gate, :upstream]
        ),
        distribution(
          metric_prefix ++ [:gate, :wait, :milliseconds],
          event_name: @gate_event,
          measurement: :wait,
          description: "Time a search waited for a concurrency slot (or until refused).",
          reporter_options: Buckets.opts(GateWaitBuckets),
          # A pool-busy refusal never waited on a gate.
          keep: &(&1[:gate] != :pool),
          tags: [:outcome, :gate],
          unit: {:native, :millisecond}
        ),
        # Search silently fell back to keyword-only because the query embed
        # failed (`cause: :embed`) or the vector store was down while kwsearch
        # answered (`cause: :dense`). This is invisible in the metrics above — a
        # degraded search is still `status: :ok` with results — so without this
        # counter an operator whose embedder or vector store is slow or down
        # just gets quietly worse search. `reason` is `Search.error_label/1`,
        # deliberately bounded for cardinality.
        counter(
          metric_prefix ++ [:degraded, :total],
          event_name: @degraded_event,
          description: "Searches that degraded to a single leg, by what failed and why.",
          tags: [:leg, :cause, :reason]
        ),
        # A search that returned an error (the caller sees "Search
        # unavailable."), by the store it failed in and a bounded reason.
        counter(
          metric_prefix ++ [:failed, :total],
          event_name: @failed_event,
          description: "Searches that failed, by store and reason.",
          tags: [:store, :reason]
        ),
        # The kwsearch keyword leg (`KeywordStore.Tantivy`) failed, timed out
        # or was rebuilding: hybrid took the sparse store's keyword
        # leg (`outcome: :hybrid_sparse`) or went dense-only (`:dense_only`),
        # a keyword search read the sparse store instead (`:sparse`), or,
        # with sparse writes stopped, returned an error (`:keyword_degraded`,
        # a 503 to the caller). Bounded reasons (`status_503`, `:timeout`).
        counter(
          metric_prefix ++ [:keyword_fallback, :total],
          event_name: @keyword_fallback_event,
          description: "Searches whose kwsearch keyword leg failed, by outcome and reason.",
          tags: [:outcome, :reason]
        ),
        # Keyword reads by the store `KeywordStore.read/0` resolved to
        # (`sparse` or `tantivy`), per node: which store serves after a
        # `keyword_read` flip, and the denominator for the fallback rate.
        counter(
          metric_prefix ++ [:keyword_read, :total],
          event_name: @keyword_read_event,
          description: "Keyword reads by the store that served them.",
          tags: [:store]
        ),
        # The kwsearch circuit breaker (`KeywordStore.Tantivy.Breaker`):
        # transitions by state (`open`, `half_open`, `closed`) and bounded
        # reason, and this node's state (0 closed, 1 half-open, 2 open; a
        # node that never tripped has no series). Alert on state 2.
        counter(
          metric_prefix ++ [:keyword_breaker_transitions, :total],
          event_name: @keyword_breaker_event,
          description: "kwsearch circuit breaker state changes, by state and reason.",
          tags: [:state, :reason]
        ),
        last_value(
          metric_prefix ++ [:keyword_breaker_state],
          event_name: @keyword_breaker_event,
          measurement: :state,
          description: "kwsearch circuit breaker on this node: 0 closed, 1 half-open, 2 open."
        ),
        # Shadow compare (roadmap P2 task 8, `KeywordStore.Shadow`): sampled
        # searches whose keyword leg also ran on kwsearch, never served. The
        # parity gate reads the overlap percent; outcome `error` counts a
        # kwsearch that was down or rebuilding, `skipped` one behind an open
        # breaker.
        counter(
          metric_prefix ++ [:keyword_shadow, :total],
          event_name: @keyword_shadow_event,
          description: "Shadow compares of the kwsearch keyword leg, by outcome.",
          tags: [:outcome]
        ),
        # The kwsearch reconcile (`ReconcileKeywordIndex`): runs by outcome
        # (`halted` is a walk stopped on an error, rotation or kwsearch;
        # `crashed` a run that raised, its job discarded), and notes pushed
        # and skipped. A walk that skips notes never tells kwsearch it is
        # rebuilt: alert on skipped > 0 and on halted or crashed runs.
        counter(
          metric_prefix ++ [:keyword_reconcile_runs, :total],
          event_name: @keyword_reconcile_event,
          description: "kwsearch reconcile runs, by outcome and walk mode.",
          tags: [:outcome, :mode]
        ),
        sum(
          metric_prefix ++ [:keyword_reconcile_pushed, :total],
          event_name: @keyword_reconcile_event,
          measurement: :pushed,
          description: "Notes the kwsearch reconcile pushed through /bulk."
        ),
        # Notes a diff walk pushed: each one a write the keyword feed should
        # have made (a missing feed row or a race with one in flight).
        # Alert on any increase.
        sum(
          metric_prefix ++ [:keyword_reconcile_repaired, :total],
          event_name: @keyword_repair_event,
          measurement: :notes,
          description:
            "Notes the kwsearch reconcile's diff walk repaired (should be 0), " <>
              "live or gone (trashed or missing).",
          tags: [:mode, :note]
        ),
        # Pushed notes with a chunk row no current chunk matches, by outcome
        # (`Tantivy.Unmatched`): `covered` is healed by that push, `edited`
        # waits for the note's own index pass.
        sum(
          metric_prefix ++ [:keyword_reconcile_unmatched, :total],
          event_name: @keyword_unmatched_event,
          measurement: :notes,
          description:
            "Pushed notes with a stored chunk that matches no current one, by outcome.",
          tags: [:outcome]
        ),
        sum(
          metric_prefix ++ [:keyword_reconcile_skipped, :total],
          event_name: @keyword_reconcile_event,
          measurement: :skipped,
          description: "Notes the kwsearch reconcile skipped (unreadable or over the body cap)."
        ),
        distribution(
          metric_prefix ++ [:keyword_shadow_overlap, :percent],
          event_name: @keyword_shadow_event,
          measurement: :overlap_pct,
          description: "Share of the sparse top 10 kwsearch also returned, percent.",
          reporter_options: Buckets.opts(OverlapBuckets),
          keep: &(&1[:outcome] == :ok)
        ),
        distribution(
          metric_prefix ++ [:keyword_shadow_tantivy, :milliseconds],
          event_name: @keyword_shadow_event,
          measurement: :tantivy_ms,
          description: "kwsearch keyword leg latency in shadow compares.",
          reporter_options: Buckets.opts(FilterResolveBuckets),
          keep: &(&1[:outcome] == :ok)
        ),
        distribution(
          metric_prefix ++ [:keyword_shadow_sparse, :milliseconds],
          event_name: @keyword_shadow_event,
          measurement: :sparse_ms,
          description: "Sparse store keyword leg latency in shadow compares.",
          reporter_options: Buckets.opts(FilterResolveBuckets),
          keep: &(&1[:outcome] == :ok)
        ),
        # Shadow quality (`KeywordStore.Shadow`, docs/context/
        # keyword-shadow-quality.md). Agreement of the two top 10s on an ok
        # compare: the top 3 / top 5 overlap, the symmetric Jaccard, and
        # whether the first hit is the same.
        distribution(
          metric_prefix ++ [:keyword_shadow_overlap_top3, :percent],
          event_name: @keyword_shadow_event,
          measurement: :overlap_top3_pct,
          description: "Shared hits over the longer of the two top 3s, percent.",
          reporter_options: Buckets.opts(ShareBuckets),
          keep: &(&1[:outcome] == :ok)
        ),
        distribution(
          metric_prefix ++ [:keyword_shadow_overlap_top5, :percent],
          event_name: @keyword_shadow_event,
          measurement: :overlap_top5_pct,
          description: "Shared hits over the longer of the two top 5s, percent.",
          reporter_options: Buckets.opts(ShareBuckets),
          keep: &(&1[:outcome] == :ok)
        ),
        distribution(
          metric_prefix ++ [:keyword_shadow_jaccard, :percent],
          event_name: @keyword_shadow_event,
          measurement: :jaccard_pct,
          description: "Shared over the union of the two top 10s (Jaccard), percent.",
          reporter_options: Buckets.opts(ShareBuckets),
          keep: &(&1[:outcome] == :ok)
        ),
        counter(
          metric_prefix ++ [:keyword_shadow_top1, :total],
          event_name: @keyword_shadow_event,
          description: "Ok shadow compares by whether both legs ranked the same first hit.",
          tags: [:top1],
          keep: &(&1[:outcome] == :ok)
        ),
        # Implied relevance (`Shadow.Opens`): the note a user opened soon
        # after an ok compare, ranked in each leg (11 = that leg missed it,
        # lands in +Inf), and which leg(s) found it. Lower mean rank and more
        # tantivy-only finds mean kwsearch ranks better.
        distribution(
          metric_prefix ++ [:keyword_shadow_open_tantivy, :rank],
          event_name: @keyword_shadow_open_event,
          measurement: :tantivy_rank,
          description: "kwsearch rank of a note opened after a shadow compare (11 = absent).",
          reporter_options: Buckets.opts(RankBuckets)
        ),
        distribution(
          metric_prefix ++ [:keyword_shadow_open_sparse, :rank],
          event_name: @keyword_shadow_open_event,
          measurement: :sparse_rank,
          description: "Sparse rank of a note opened after a shadow compare (11 = absent).",
          reporter_options: Buckets.opts(RankBuckets)
        ),
        counter(
          metric_prefix ++ [:keyword_shadow_open, :total],
          event_name: @keyword_shadow_open_event,
          description: "Notes opened after a shadow compare, by the leg(s) that returned them.",
          tags: [:found_by]
        ),
        # keyword_feed trim (security F2): rows trimmed, those trimmed before
        # kwsearch applied them (a gap the index must rebuild past), and the
        # oldest row's age. Alert on the age at half `:feed_max_age_h`.
        sum(
          metric_prefix ++ [:keyword_feed_trimmed, :total],
          event_name: @feed_trim_event,
          measurement: :applied,
          description: "keyword_feed rows trimmed after kwsearch applied them."
        ),
        sum(
          metric_prefix ++ [:keyword_feed_trimmed_unapplied, :total],
          event_name: @feed_trim_event,
          measurement: :unapplied,
          description:
            "keyword_feed rows trimmed at the maximum age before kwsearch applied them."
        ),
        last_value(
          metric_prefix ++ [:keyword_feed_oldest_age_seconds],
          event_name: @feed_trim_event,
          measurement: :oldest_age_s,
          description: "Age of the oldest keyword_feed row at the last trim, seconds."
        ),
        # A generation's feed rows Postgres refused beside a write that went
        # on (`Tantivy.Feed`): kwsearch takes that generation out of service
        # and it reloads in full. Alert on any increase. `reason` is the
        # SQLSTATE name.
        counter(
          metric_prefix ++ [:keyword_feed_gen_lost, :total],
          event_name: @feed_gen_lost_event,
          description: "Writes whose kwsearch feed rows were lost for one generation.",
          tags: [:gen, :reason]
        ),
        # The name leg (`Search.NameTerms.hits/3`): a query term whose
        # bounded scan (2,000 postings) ended before 500 live ones. Zero in
        # steady state; a rate means dead rows outran the delete hooks and
        # the drain's orphan sweep, and a live name may be missed.
        sum(
          metric_prefix ++ [:name_terms_scan_capped, :total],
          event_name: @name_terms_capped_event,
          measurement: :count,
          description: "Name-leg query terms whose scan hit its cap before its live budget.",
          tags: [:kind]
        ),
        # A `:too_wide` filter (immutable chunk index): the search ran over
        # the whole tenant and post-filtered in Postgres. `rounds` 2 is the
        # one widen (16x); `short` true means the page came back under its
        # limit while Qdrant had more, i.e. the round cap cost recall.
        counter(
          metric_prefix ++ [:post_filter, :total],
          event_name: @post_filter_event,
          description: "Post-filtered (too-wide) searches, by Qdrant rounds and short page.",
          tags: [:rounds, :short]
        ),
        # Hits dropped, by `reason`: `no_chunk_row` (Qdrant upsert lands
        # before the rows commit; brief per edit, a sustained rate means
        # results are silently going missing), `text_undecryptable`,
        # `note_undecryptable`, `payload_undecryptable` (a pre-text-column
        # row whose payload fallback failed), `vault_inactive`.
        sum(
          metric_prefix ++ [:hits_dropped, :total],
          event_name: @hit_dropped_event,
          measurement: :count,
          description: "Search hits dropped, by reason.",
          tags: [:reason]
        ),
        # Task 11.3: hits shown with empty text because neither the chunk row
        # nor the payload carried any. Near zero once the v5 pass has written
        # every row; a rate means rows are missing their text.
        sum(
          metric_prefix ++ [:text_missing, :total],
          event_name: @text_missing_event,
          measurement: :count,
          description: "Search hits with no text in Postgres or the payload."
        ),
        # Hits whose note was edited since its index: the text re-derived
        # from the content no longer matches the row's checksum, so the hit
        # shows the current chunk at its position. A sustained rate means
        # notes are left unindexed after edits.
        sum(
          metric_prefix ++ [:text_stale, :total],
          event_name: @text_stale_event,
          measurement: :count,
          description: "Search hits shown with text re-derived after an edit since index."
        ),
        # Every Qdrant candidate search reads from Postgres, before any drop:
        # the denominator for the two counters above.
        sum(
          metric_prefix ++ [:hits, :total],
          event_name: @hits_event,
          measurement: :count,
          description: "Search hits read from Postgres, before drops."
        ),
        # Quoted-phrase check (`Search.PhraseCheck`): candidates whose text was
        # checked, and how many a match moved up. No query text, no tags.
        sum(
          metric_prefix ++ [:phrase_checked, :total],
          event_name: @phrase_check_event,
          measurement: :checked,
          description: "Search candidates checked for a quoted phrase."
        ),
        sum(
          metric_prefix ++ [:phrase_promoted, :total],
          event_name: @phrase_check_event,
          measurement: :promoted,
          description: "Search candidates a quoted-phrase match moved up."
        )
      ] ++ dense4_shadow_metrics(metric_prefix) ++ heal_metrics(metric_prefix)
    )
  end

  # The 4-bit vector against the 16-bit one (`Engram.Search.Dense4Shadow`;
  # how to read them: docs/context/qdrant-4bit-vectors.md, step 4).
  defp dense4_shadow_metrics(metric_prefix) do
    [
      counter(metric_prefix ++ [:dense4_shadow, :total],
        event_name: @dense4_shadow_event,
        description: "Compares of the 4-bit and the 16-bit vector, by outcome.",
        tags: [:source, :outcome, :failed, :reference, :size]
      ),
      distribution(metric_prefix ++ [:dense4_shadow_top5, :percent],
        event_name: @dense4_agreement_event,
        measurement: :top5_pct,
        description: "Hits shared with the reference's top 5, percent.",
        reporter_options: Buckets.opts(ShareBuckets),
        tags: [:source, :vector, :stage, :size, :reference]
      ),
      distribution(metric_prefix ++ [:dense4_shadow_top10, :percent],
        event_name: @dense4_agreement_event,
        measurement: :top10_pct,
        description: "Share of the reference's top 10 also returned, percent.",
        reporter_options: Buckets.opts(ShareBuckets),
        tags: [:source, :vector, :stage, :size, :reference]
      ),
      counter(metric_prefix ++ [:dense4_shadow_top1, :total],
        event_name: @dense4_agreement_event,
        description: "Compares by whether the first hit is the reference's.",
        tags: [:source, :vector, :stage, :size, :reference, :top1]
      ),
      distribution(metric_prefix ++ [:dense4_shadow_similarity, :per_10k],
        event_name: @dense4_similarity_event,
        measurement: :per_10k,
        description: "Mean exact similarity of the top 10 over the reference's (10000 = equal).",
        reporter_options: Buckets.opts(SimilarityBuckets),
        tags: [:source, :vector, :size, :reference]
      ),
      distribution(metric_prefix ++ [:dense4_shadow, :milliseconds],
        event_name: @dense4_duration_event,
        measurement: :ms,
        description: "Latency of each vector search of a compare, failed ones too.",
        reporter_options: Buckets.opts(FilterResolveBuckets),
        tags: [:source, :vector, :size, :status]
      ),
      distribution(metric_prefix ++ [:dense4_shadow_open_dense4, :rank],
        event_name: @dense4_open_event,
        measurement: :dense4_rank,
        description: "4-bit rank of a note opened after a compare (11 = absent).",
        reporter_options: Buckets.opts(RankBuckets)
      ),
      distribution(metric_prefix ++ [:dense4_shadow_open_dense, :rank],
        event_name: @dense4_open_event,
        measurement: :dense_rank,
        description: "16-bit rank of a note opened after a compare (11 = absent).",
        reporter_options: Buckets.opts(RankBuckets)
      ),
      counter(metric_prefix ++ [:dense4_shadow_open, :total],
        event_name: @dense4_open_event,
        description: "Notes opened after a compare, by the vector(s) that returned them.",
        tags: [:found_by]
      )
    ]
  end

  defp heal_metrics(metric_prefix) do
    for {name, event, description} <- @heal_events do
      sum(metric_prefix ++ [name, :total],
        event_name: event,
        measurement: :count,
        description: description,
        tags: [:reason]
      )
    end
  end
end

defmodule Engram.PromEx.Search.GateWaitBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [1, 10, 50, 100, 250, 500, 1_000, 2_500, 5_000]
end

defmodule Engram.PromEx.Search.OverlapBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [50, 80, 90, 95, 99, 100]
end

defmodule Engram.PromEx.Search.FilterResolveBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [1, 5, 10, 25, 50, 100, 250, 500, 1_000, 2_500]
end

defmodule Engram.PromEx.Search.PhaseBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [5, 25, 50, 100, 250, 1_000]
end

defmodule Engram.PromEx.Search.ShareBuckets do
  @moduledoc "Shadow compare agreement percents (top 3, top 5, Jaccard): 0 to 100."
  use Engram.PromEx.Buckets, [0, 10, 25, 50, 75, 90, 99, 100]
end

defmodule Engram.PromEx.Search.RankBuckets do
  @moduledoc "Rank of an opened note in a shadow compare leg: 1 to 10, absent (11) in +Inf."
  use Engram.PromEx.Buckets, [1, 2, 3, 5, 10]
end

defmodule Engram.PromEx.Search.SimilarityBuckets do
  @moduledoc "Similarity kept in a 4-bit shadow compare, in ten-thousandths (10000 is all of it)."
  use Engram.PromEx.Buckets, [9_000, 9_500, 9_800, 9_900, 9_950, 9_990, 10_000]
end
