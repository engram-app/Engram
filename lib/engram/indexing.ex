defmodule Engram.Indexing do
  @moduledoc """
  Orchestrates the parse → embed → upsert pipeline.

  Called from EmbedNote worker (async, after note upsert).
  Uses the configured embedder adapter and Qdrant client.
  """

  import Ecto.Query

  alias Engram.Billing
  alias Engram.Crypto
  alias Engram.DataMigrations.NoteIndexState, as: NoteIndexStateLedger
  alias Engram.Embedders.UsageLabels
  alias Engram.EmbedModels
  alias Engram.Indexing.ChunkRows
  alias Engram.Indexing.EmptyPoints
  alias Engram.Indexing.PayloadV6
  alias Engram.Indexing.PointId
  alias Engram.Indexing.RetainedVectors
  alias Engram.Indexing.VectorCache
  alias Engram.KeywordIndex
  alias Engram.KeywordStore
  alias Engram.KeywordStore.FeedKey
  alias Engram.Logger.Metadata
  alias Engram.Notes.ChunkPoint
  alias Engram.Notes.FieldCatalog
  alias Engram.Notes.FlatFields
  alias Engram.Notes.FrontmatterKeys
  alias Engram.Notes.IndexState
  alias Engram.Notes.Note
  alias Engram.Notes.NoteAttr
  alias Engram.Notes.OkfFields
  alias Engram.Parsers.Markdown
  alias Engram.Rebuild
  alias Engram.Repo
  alias Engram.UsageMeters
  alias Engram.Vaults.WelcomeNote
  alias Engram.Vector.FilterId
  alias Engram.Vector.PayloadKeys
  alias Engram.Vector.Qdrant

  require Logger

  @default_dims 1024

  # Chunked against Postgres' 65,535 bind-parameter cap — one bind per id in
  # `in ^batch`. A whole vault, or a sweep's candidate set, can exceed that in a
  # single statement.
  @id_query_batch 5_000

  # A path the chunker can read (`with_path/2`): nil or "" is derived first.
  defguardp is_path(path) when is_binary(path) and path != ""

  defp collection, do: Qdrant.collection_name()
  defp embedder, do: Application.get_env(:engram, :embedder, Engram.Embedders.Voyage)

  @doc """
  Full pipeline for a note: parse → diff against the chunks already indexed →
  embed only the ones whose text changed → apply. Returns `{:ok, chunk_count}`
  (the note's total chunk count, reused or not) or `{:error, reason}`.

  Takes the note's vault for Qdrant tenant scoping. Phase B.4: payload
  encryption is mandatory and unconditional — every Qdrant point's
  `text/title/heading_path` is replaced with `*_ciphertext + *_nonce`.

  Internally calls `prepare_index/2` (HTTP/CPU only, no DB writes) followed by
  `commit_index/1` (DB + Qdrant writes). Workers that need to keep the slow
  embedding call outside a transaction can call those two directly and run the
  commit step inside a per-note `Repo.with_tenant/2`.
  """
  def index_note(note, %Engram.Vaults.Vault{} = vault, user \\ nil) do
    with {:ok, count, _embedded_bytes, _dense?} <- index_note_with_usage(note, vault, user, []),
         do: {:ok, count}
  end

  @doc """
  `index_note/3`, plus the bytes this pass actually sent to the embedder
  (#1618). Chunk reuse makes that a small part of most edits, and a
  sparse-only pass sends nothing. Returns
  `{:ok, chunk_count, embedded_bytes, dense?}`, where `dense?` says whether
  the pass wrote dense vectors.

  Options:
    * `:dense` (default `true`) — `false` builds the sparse (BM25) leg only and
      never calls the embedder.
    * `:reserve_tokens` — `fn tokens -> boolean end`, called with the tokens
      this pass would actually send to the embedder, AFTER chunk reuse is
      planned (so a one-section edit asks for one section, not the note).
      `false` does NOT drop the note's dense vectors: reused dense chunks
      stay dense, the new chunks that fit `:budget_available` are embedded,
      and only the rest are indexed keyword-only (`deferred_tokens` names
      what they still need). `EmbedNote` passes the Free embed bucket here.
    * `:budget_available`: `fn -> non_neg_integer end`, the tokens the caller
      can still spend; asked only after `:reserve_tokens` refuses the whole
      pass. Default 0.
    * `:release_tokens` — `fn tokens -> any end`, called when the embed call
      fails after a reservation, so a failed attempt is not charged.
    * `:in_commit`: `fn chunk_count, dense?, pass -> any end`, run on success
      INSIDE the tenant transaction that writes the chunk rows (or, on the
      no-chunks path, in one opened after the purge). `pass` is a map of what
      the pass did that both budgets' stamps need: `index_tier`, `held_model`
      (`held_model/2`), `deferred_tokens` (what a partial pass still needs)
      and `next_deferred_tokens` (the first deferred chunk's tokens, nil when
      none). `EmbedNote` stamps its
      hashes here, so the stamp shares the index write's transaction instead
      of opening its own. `index_tier` is the tier this pass used: `floor_tier/2`,
      or a floor tier when a full pass would overrun `points_budget_ok?/3`.
    * `:defer_dense`: a keyword-only pass that keeps the note's dense
      vectors. Reused dense chunks stay dense; every chunk that would be
      sent to the embedder is indexed keyword-only instead, and nothing is
      reserved or sent (`dense?` is false when any was deferred). Vectors a
      failed attempt retained are still used: they are paid for.
    * `:keep_dense`: a maintenance pass. If the plan would floor a note
      that has dense vectors now (over a budget, not a forced floor), return
      `{:error, :over_budget}` and leave its index as it is. Counted in
      `[:engram, :indexing, :maintenance_refused]` by `reason`
      (`per_note_cap | oversized_chunk | account_budget`).
    * `:index_tier`: overrides the note's own `index_tier` (see
      `floor_tier/2`). `"floor"` / `"floor_paid"` take the floor path
      (`floor_plan/2`); an explicit `nil` asks for a full pass, which still
      floors if it would overrun `points_budget_ok?/3`. Either way the
      note row ends up stamped with the tier the pass used.
  """
  def index_note_with_usage(note, %Engram.Vaults.Vault{} = vault, user \\ nil, opts \\ []) do
    # Resolve identity ONCE for the whole call. This function and
    # prepare_index/3 below both need the same `%User{}`, and both used to
    # fetch it independently — on the embed path that made four `get_user!`
    # round trips for one note (here, prepare_index, and twice more in
    # EmbedNote). Measured 2.1 users/job in prod on 2026-08-28. The argument is
    # optional so the six test modules and any future caller can keep passing
    # two args; the hot path passes the user it already has.
    #
    # `_with_subscription`: everything downstream asks about a limit (the
    # embed budget resolves the tier), and on a bare `get_user!/1` struct that
    # is one `subscriptions` query. The join folds it into this fetch. See #1502.
    user = user || Engram.Accounts.get_user_with_subscription!(note.user_id)

    # One re-resolve when the reaper deleted a key id mid-pass
    # (`hold_key_ids!/2`); the retained vectors make the retry Voyage-free.
    # The labels Voyage's token telemetry carries (`Embedders.UsageLabels`).
    tier = if Billing.tier(user) == :free, do: :free, else: :paid

    UsageLabels.with_labels(
      tier,
      Keyword.get(opts, :embed_trigger, :edit),
      [actor: Keyword.get(opts, :embed_actor, :system)],
      fn ->
        with_pass_chunker(Rebuild.pass_chunker(note, opts[:rebuild] == true), fn ->
          with_pass_model(user, opts, fn ->
            case index_once(note, vault, user, opts) do
              {:error, :frontmatter_keys_gone} -> index_once(note, vault, user, opts)
              other -> other
            end
          end)
        end)
      end
    )
  end

  @pass_model_key {__MODULE__, :pass_model}
  @pass_chunker_key {__MODULE__, :pass_chunker}

  # The chunker version this pass cuts at, read once so a setting that moves
  # mid-pass cannot split one note over two layouts.
  defp with_pass_chunker(version, fun) do
    prev = Process.put(@pass_chunker_key, version)

    try do
      fun.()
    after
      if prev, do: Process.put(@pass_chunker_key, prev), else: Process.delete(@pass_chunker_key)
    end
  end

  # The version a note's chunks are cut at: the pass's inside one, else the
  # note's own stamp, which is what its stored points were cut at. NULL (a
  # forced rebuild) reads as the target.
  defp chunker_of(note) do
    Process.get(@pass_chunker_key) || Map.get(note, :chunker_version) ||
      elem(Rebuild.target_versions(), 0)
  end

  defp parse_chunks(note, opts \\ []),
    do:
      Markdown.parse(
        note.content || "",
        note.path,
        Keyword.put(opts, :chunker, chunker_of(note))
      )

  # The doc model of this pass, by the owner's plan (`Engram.EmbedModels`):
  # `opts[:doc_model]` (EmbedNote stamps the same one) or resolved here.
  # Held in the process for the pass, so every reuse key (retained vectors,
  # vector cache, fingerprints) and the Voyage request name the same model.
  # Off per-plan nothing is set and `embed_model/0` applies, as before.
  defp with_pass_model(user, opts, fun) do
    if EmbedModels.per_plan?() do
      model = opts[:doc_model] || EmbedModels.doc_model(user)
      prev = Process.put(@pass_model_key, {model, EmbedModels.reuse_models(user, model)})

      try do
        fun.()
      after
        if prev, do: Process.put(@pass_model_key, prev), else: Process.delete(@pass_model_key)
      end
    else
      fun.()
    end
  end

  # The model this pass embeds with: the plan's, else the build's.
  defp pass_model do
    case Process.get(@pass_model_key) do
      {model, _reuse} -> model
      nil -> embed_model()
    end
  end

  # Higher-tier models whose stored vectors this pass may keep (a Free note's
  # voyage-4-large vectors): tried after the pass model's fingerprint, by
  # chunk reuse, mean pooling and the vector cache. [] off per-plan.
  defp reuse_models do
    case Process.get(@pass_model_key) do
      {_model, reuse} -> reuse
      nil -> []
    end
  end

  defp index_once(note, vault, user, opts) do
    case prepare_index(note, vault, user, opts) do
      {:ok, :no_chunks} ->
        case Crypto.get_dek(user) do
          {:ok, _dek} ->
            # `:no_chunks` means this note must end up with ZERO index
            # artifacts: the note was emptied, so the PREVIOUS artifacts must
            # go, or stale content stays searchable.
            #
            # Errors PROPAGATE. Swallowing a failed Qdrant delete here would
            # let the caller stamp `embed_hash` and never revisit the note, so
            # the points it failed to remove would stay searchable forever.
            # Returning the error costs one Oban retry.
            #
            # No `note_links` write here or in commit_index/1: ExtractNoteLinks
            # owns them (see its moduledoc), reading the authoritative CRDT
            # content rather than this facade.
            #
            # The 4th element says whether the dense leg is complete. A note
            # with nothing to index (empty, or only base64 blobs) has all of
            # the dense vectors it ever will, so `true`: leaving it `false`
            # keeps `dense_indexed_hash` nil and ReconcileEmbeddings re-selects
            # it every tick.
            #
            # An emptied note has no floor point either, so its tier clears.
            with :ok <- purge_stale_index(note) do
              Repo.with_tenant!(note.user_id, fn ->
                {_, _} =
                  IndexState.update_all(
                    from(n in Note,
                      where:
                        n.id == ^note.id and n.kind == "note" and
                          (not is_nil(n.index_tier) or not is_nil(n.chunk_count))
                    ),
                    set: [index_tier: nil, chunk_count: nil]
                  )

                run_in_commit(note, user, opts, 0, true, pass_info(%{}))
              end)

              {:ok, 0, 0, true}
            end

          {:error, :no_dek} = err ->
            emit_no_dek_telemetry(note)
            err

          # A transient load failure (`:dek_load_timeout`): the pass's error,
          # so the job retries; nothing was cleared or stamped.
          {:error, _reason} = err ->
            err
        end

      {:ok, prepared} ->
        # Retained BEFORE the commit, not on a refusal: any failure after the
        # embed (Qdrant backpressure, a Qdrant error, a raise in the chunk
        # write) must not make the retry pay Voyage and the meter again.
        # 2026-10-19: a 7,304-chunk note crashed the row insert 5 times and
        # each attempt re-embedded the whole note (3-4 full paid passes).
        retain(prepared.retain)

        commit =
          &run_in_commit(note, prepared.user, opts, &1, prepared.dense?, pass_info(prepared))

        case commit_index(prepared, commit) do
          {:ok, count} ->
            forget_retained(prepared.retain)
            {:ok, count, prepared.embedded_bytes, prepared.dense?}

          # No retry will reuse them: the note is gone (#2800).
          {:error, :note_deleted} = err ->
            forget_retained(prepared.retain)
            err

          {:error, _} = err ->
            err
        end

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Phase 1 of the indexing pipeline. Parses the note, calls the embedder, and
  builds the Qdrant points + chunk row inserts in memory.

  Writes no index rows. Its one DB write is the frontmatter
  key dictionary (`FrontmatterKeys.resolve/3`), committed in its own short
  transaction, so this must NOT run inside a caller's transaction: the
  dictionary's advisory lock would then be held across the slow Voyage AI
  HTTP call, which is meant to run outside any Postgres connection.

  Returns:
    * `{:ok, :no_chunks}` — note has no parseable chunks; caller must still
      purge the previous index
    * `{:ok, prepared}` — ready to hand to `commit_index/1`
    * `{:error, reason}` — embed failed, encryption failed, etc.
  """
  def prepare_index(note, vault, user \\ nil, opts \\ [])

  def prepare_index(note, %Engram.Vaults.Vault{} = vault, user, opts) do
    # A keyless note needs its owner to derive its path; any other note
    # loads the owner only where the pass needs it (below).
    owner =
      user ||
        if(match?(%{path: p} when is_path(p), note),
          do: nil,
          else: Engram.Accounts.get_user_with_subscription!(note.user_id)
        )

    case with_path(note, owner) do
      {:ok, note} -> prepare_located(note, vault, user, opts)
      error -> error
    end
  end

  defp prepare_located(note, _vault, user, opts) do
    # The frontmatter is split and parsed ONCE for the chunk lead, the
    # timestamp heal and the filter fields (`build_prepared/6`); each used to
    # parse it again.
    frontmatter = FlatFields.frontmatter(note.content)
    chunks = parse_chunks(note, frontmatter: frontmatter)

    # An empty note needs no identity at all, so that branch stays ahead of the
    # fetch. Everything past it does: the embed below wants the `%User{}`,
    # and resolving it once here is what keeps this path at one `users` query
    # per note. See #1502.
    if chunks == [] do
      {:ok, :no_chunks}
    else
      user = user || Engram.Accounts.get_user_with_subscription!(note.user_id)
      {note, okf_healed?} = heal_okf_timestamp(note, frontmatter)
      opts = Keyword.put(opts, :frontmatter, frontmatter)

      # The resolved user rides along for the commit's name-terms write.
      with {:ok, %{} = prepared} <- prepare_chunks(note, user, chunks, opts, okf_healed?),
           do: {:ok, Map.put(prepared, :user, user)}
    end
  end

  @doc """
  Ensures the notes collection and its payload indexes for the current flag
  state (`Qdrant.ensure_collection/2`, memoised per node). Every index calls
  it; so does `Engram.Vector.EnsureCollectionAtBoot`, so a node that never
  indexes (a dry run, a web node) still has the indexes its filters need.
  """
  @spec ensure_collection() :: :ok | {:error, term()}
  def ensure_collection, do: Qdrant.ensure_collection(collection(), embed_dims())

  @doc "The collection's vector width: `EMBED_DIMS`, else 1024."
  @spec embed_dims() :: pos_integer()
  def embed_dims, do: Application.get_env(:engram, :embed_dims, @default_dims)

  defp prepare_chunks(note, user, chunks, opts, okf_healed? \\ false) do
    dims = embed_dims()
    # Counted up front so nothing after planning holds the raw chunks: on a
    # merged note the plan has its own copies (Task 9.2).
    n = length(chunks)

    # A sparse-only pass (`dense: false`, or the embed budget refused the
    # reservation) never calls Voyage. `nil` vectors flow through
    # build_prepared/8, which emits a sparse-only named vector: the BM25
    # leg is computed locally from the chunk text, so keyword search works
    # with zero embedding spend. A floor pass is sparse-only too, and asks no
    # budget at all: it is maintenance, never metered.
    #
    # No O(note) work while a pooled connection is held (#2532). The tier
    # check, the chunk rows and the points count are one short tenant
    # transaction (`planning_reads/3`); planning (capping, fingerprints, the
    # vector cache digests) runs after it, outside any transaction. Its DB
    # steps then run in this order, each its own short transaction or
    # statement: the cache lookup (`VectorCache.get_many/3`, batched), then
    # the token reservation, so the reservation charges only the misses. A
    # 10 MB note's digests held the old single planning transaction past the
    # 15 s checkout limit in prod (2026-10-24).
    #
    # ONE DEK fetch for everything the pass derives from it (filter and
    # content keys, vector cache, frontmatter key ids). A second fetch that
    # missed (an eviction) and failed while this one had succeeded used to be
    # swallowed, committing a pass built from half its inputs. The payload
    # encryption still fetches its own, and fails the pass on an error.
    with :ok <- ensure_collection(),
         {:ok, dek} <- Crypto.get_dek(user),
         content_key = Crypto.dek_content_hash_key_from_bytes(dek),
         {:ok, opts} <- with_vector_cache(user, note, dek, content_key, dims, opts),
         {:ok, rows, points} <- planning_reads(note, user, opts),
         {tier, dense?, plan, retained} <-
           plan_index(note, user, chunks, {rows, points}, content_key, opts),
         {:ok, dense?, plan, retained} <-
           rebuild_sources(note, dense?, plan, retained, content_key, opts),
         :ok = collect_garbage(n),
         texts = embed_texts(plan),
         :ok = UsageLabels.set_merged(sent_merged?(plan)),
         {:ok, vectors} <- paid_once(note, retained, dense?, plan, texts, opts),
         :ok <- ensure_one_vector_per_text(vectors, texts, note),
         :ok = collect_garbage(n),
         avgdl = avgdl(note.user_id, note.vault_id),
         {:ok, prepared} <-
           build_prepared(note, plan, vectors, dek, avgdl, frontmatter(note, opts)) do
      # What the embedder was actually sent (#1618): reused chunks and
      # sparse-only passes cost nothing, so the meter must not bill them.
      # Retained vectors were paid for by the attempt that kept them.
      # With the vector cache on, only its misses were sent (`:embed_bytes`).
      embedded_bytes =
        if dense? and is_nil(retained),
          do: Map.get_lazy(plan, :embed_bytes, fn -> text_bytes(texts) end),
          else: 0

      # A note holding fewer points than its chunks (floored or merged)
      # records how many a full pass would write: the index budget sweep
      # promotes from it.
      chunk_count = if tier != nil or merged?(plan), do: n

      {:ok,
       Map.merge(prepared, %{
         embedded_bytes: embedded_bytes,
         # Complete only when nothing was deferred: a partial pass leaves the
         # note dense-missing, so it is parked and finished as tokens refill.
         dense?: dense? and not Map.get(plan, :partial?, false),
         deferred_tokens: Map.get(plan, :deferred_tokens, 0),
         next_deferred_tokens: Map.get(plan, :next_deferred_tokens),
         index_tier: tier,
         chunker: Process.get(@pass_chunker_key),
         okf_healed?: okf_healed?,
         # Every pass writes before it deletes (review L1): purging by path
         # filter first let a stale pass, about to roll back as superseded,
         # wipe the newer edit's points.
         write_first: true,
         retain: if(dense?, do: retention(note, plan, texts, vectors)),
         chunk_count: chunk_count,
         merged?: sent_merged?(plan),
         held_model: held_model(plan.entries, dense?)
       })}
    else
      {:error, :no_dek} = err ->
        emit_no_dek_telemetry(note)
        err

      other ->
        other
    end
  end

  # OKF v0.2 `generated.at` is read since #2066, but `fm_timestamp` is set
  # on write, so a note saved before then holds nil until edited. Re-derived
  # here, so its next index (the v5 rebuild reaches every note) heals the
  # payload (the payload hash moves, so reused points are refreshed) and the
  # row (`stamp_okf_timestamp/1`). Reads the pass's one frontmatter parse.
  # Only a block naming `generated` heals, as before the parse was shared.
  defp heal_okf_timestamp(%{fm_timestamp: nil} = note, {block, parsed}) do
    with true <- String.contains?(block, "generated"),
         %{fm_timestamp: %DateTime{} = ts} <- OkfFields.from_parse(parsed) do
      {%{note | fm_timestamp: ts}, true}
    else
      _ -> {note, false}
    end
  end

  defp heal_okf_timestamp(note, _frontmatter), do: {note, false}

  # `prepare_index/4` parsed it already; other passes (a refloor) parse here.
  defp frontmatter(note, opts),
    do: Keyword.get_lazy(opts, :frontmatter, fn -> FlatFields.frontmatter(note.content) end)

  # Inside the chunk-row transaction; guarded on the content it was derived
  # from and on the column still being nil, so an edit in between wins.
  defp stamp_okf_timestamp(%{okf_healed?: true, note: note}) do
    {_, _} =
      Repo.update_all(
        from(n in Note,
          where:
            n.kind == "note" and n.id == ^note.id and n.content_hash == ^note.content_hash and
              is_nil(n.fm_timestamp)
        ),
        set: [fm_timestamp: note.fm_timestamp]
      )

    :ok
  end

  defp stamp_okf_timestamp(_prepared), do: :ok

  @floor_tiers Note.index_tiers()

  # Whether a text this pass sends to the embedder is a merged chunk group.
  defp sent_merged?(plan) do
    Enum.any?(plan.entries, fn
      {:embed, chunk} -> Map.get(chunk, :merged, false) and sent?(chunk, plan.dense?)
      _ -> false
    end)
  end

  defp merged?(plan), do: Enum.any?(plan.entries, &Map.get(entry_chunk(&1), :merged, false))

  # The DB reads planning needs, in ONE short tenant transaction that holds
  # no O(note) work: the tier check, the note's chunk rows (none for a forced
  # floor, which reuses nothing and checks no budget), and the counter-based
  # points count for `points_budget_ok?/5` (its own-note share is the rows
  # just read).
  defp planning_reads(note, user, opts) do
    forced? = floor_tier(note, opts) != nil
    # Read once a pass: the points check below takes it with the counts.
    cap = if !forced?, do: index_points_cap(user)

    Repo.with_tenant!(note.user_id, fn ->
      with :ok <- tier_unchanged(note) do
        rows = if forced?, do: [], else: indexed_rows(note)
        counted = if cap, do: {point_count(user.id), length(rows)}
        {:ok, rows, {cap, counted}}
      end
    end)
  end

  # The index budget sweep may have demoted or promoted the note since it was
  # loaded. Checked before any Voyage call or Qdrant write, so a lost race
  # spends nothing; `stamp_index_tier/3` re-checks at commit.
  defp tier_unchanged(note) do
    expected = Map.get(note, :index_tier)

    case Repo.one(
           from(n in Note, where: n.id == ^note.id and n.kind == "note", select: {n.index_tier})
         ) do
      {tier} when tier != expected -> {:error, :index_tier_changed}
      _ -> :ok
    end
  end

  # `chunks.position` is a smallint.
  @max_positions 32_767

  @doc """
  Chunks a note can store: past #{@max_positions} (`chunks.position` is a
  smallint) they merge to fit, budget or not. A 30 MB self-host note of tiny
  sections crashed its row insert on every attempt (CI huge-notes). Under
  the limit the list comes back unchanged.
  """
  @spec fit_positions([map()], boolean()) :: [map()]
  def fit_positions(chunks, merged?) when length(chunks) > @max_positions,
    do: cap_chunks(chunks, @max_positions, merged?)

  def fit_positions(chunks, _merged?), do: chunks

  defp merged_rows?(rows), do: Enum.any?(rows, &(elem(&1, 3) != nil))

  # The per-note cap, then the position limit: what every plan stores.
  defp fit_note(chunks, cap, merged?),
    do: chunks |> cap_chunks(cap, merged?) |> fit_positions(merged?)

  # A keep-dense pass `refusal/5` turned away, by reason (`Engram.PromEx.Indexing`).
  @maintenance_refused_event [:engram, :indexing, :maintenance_refused]

  # The per-note cap runs first, so the points budget below counts the points
  # a full pass would actually write.
  defp plan_index(note, user, chunks, {rows, points}, content_key, opts) do
    forced = floor_tier(note, opts)
    cap = note_points_cap(user)

    capped =
      if forced,
        do: chunks,
        else: fit_note(chunks, cap, merged_rows?(rows))

    case forced || refusal(note, user, capped, cap, points) do
      nil ->
        dense_opt = Keyword.get(opts, :dense, true)

        {dense?, plan, retained} =
          plan_within_budget(note, rows, capped, content_key, dense_opt, opts)

        {nil, dense?, plan, retained}

      tier when is_binary(tier) ->
        {tier, false, floor_plan(note, chunks), nil}

      reason ->
        if Keyword.get(opts, :keep_dense, false) and dense_now?(note) do
          :telemetry.execute(@maintenance_refused_event, %{count: 1}, %{reason: reason})
          {:error, :over_budget}
        else
          {demoted_tier(note), false, floor_plan(note, chunks), nil}
        end
    end
  end

  # Review M2: a maintenance pass (`keep_dense: true`, a version rebuild or a
  # recap) over budget keeps a note's dense points instead of flooring it:
  # the floor deletes vectors a later promotion pays to rebuild. The note
  # keeps its old index; the budget sweep decides demotions.
  defp dense_now?(note) do
    dense = Map.get(note, :dense_indexed_hash)
    dense != nil and dense == Map.get(note, :embed_hash)
  end

  # Dense bytes one pass may send Voyage (chunker v5 Task 9.2). The pass must
  # finish inside EmbedNote's 10 minute timeout, or Oban kills it after it
  # paid and every retry pays again. 12 MiB is ~107 requests of 118 KB: at
  # the slowest measured ~3 s a full batch that is ~5.3 min, which leaves
  # the rest for the local work (bounded at 6 s/MB, 3 min at 30 MB). At
  # Voyage's 3M TPM a pass is >= ~1.4 min even for CJK at a token a char.
  #
  # Only a note over ~12 MB of prose reaches it: a paid 30 MB note (1,024
  # groups x 30 KB) or a self-host one. The budget binds on vector cache
  # MISSES (`with_cache_lookup/3`): a pass embeds up to it, caches what it
  # paid and snoozes, and the next pass finds those as hits. So every prose
  # byte goes dense, over as many passes as it takes. Free cannot reach it
  # (128 x 30 KB is ~3.8 MB).
  @max_pass_embed_bytes 12 * 1024 * 1024

  defp max_pass_embed_bytes,
    do: Application.get_env(:engram, :max_pass_embed_bytes, @max_pass_embed_bytes)

  # Decided BEFORE any token reservation, so a floored pass reserves nothing.
  # A full plan writes one point per chunk, reused or not.
  #
  # The note a pass indexes is the one the user is working on (review M1):
  # it may overshoot the cap by `@inline_overshoot_pct` rather than floor,
  # and the daily (10:02) budget sweep brings the account back under by demoting the
  # least recently edited notes. Past that it floors.
  @inline_overshoot_pct 5

  # Why a full pass cannot index the note dense, or nil when it can: still
  # over the per-note cap after merging (every group at the ceiling), a
  # single chunk over the ceiling, or the account's points budget. Any of
  # them floors the note, or refuses a keep-dense maintenance pass.
  defp refusal(note, user, chunks, cap, points) do
    cond do
      is_integer(cap) and length(chunks) > cap ->
        :per_note_cap

      Enum.any?(chunks, &oversized_chunk?/1) ->
        :oversized_chunk

      not points_budget_ok?(user, note.id, length(chunks), @inline_overshoot_pct, points) ->
        :account_budget

      true ->
        nil
    end
  end

  # ponytail: 7,500 estimated tokens (bytes / 4, as the reservation counts)
  # per merged point, so ~30 KB. At the densest content measured, 1.39
  # bytes/token, that is ~21,600 real tokens: under Voyage's 32,000 input
  # limit with room for the prefix. Not a density guess: even at one byte
  # per token 30 KB stays under 32,000. A group closes before it would pass
  # this, so a note only floors when it needs more than its cap of such
  # groups: over ~3.8 MB at a 128 cap. Raise the cap for that tier if real
  # notes ever do.
  @max_merged_tokens 7_500

  defp oversized_chunk?(chunk),
    do: UsageMeters.estimate_tokens(IO.iodata_length(chunk.embed_text)) > @max_merged_tokens

  @doc """
  Whether `bytes` of note text can never fit a per-note cap of `cap` points:
  even `cap` merged groups at the #{@max_merged_tokens}-token ceiling hold
  less. A lower bound on what a pass refuses (`refusal/5` also counts each
  chunk's context prefix, and a group closes before the ceiling), so a note
  it clears may still floor, but one it flags always does.
  """
  @spec never_fits_note_cap?(non_neg_integer(), pos_integer()) :: boolean()
  def never_fits_note_cap?(bytes, cap),
    do: UsageMeters.estimate_tokens(bytes) > cap * @max_merged_tokens

  # "floor_paid" when the floor takes dense vectors away (the note's indexed
  # content has them) or the note already carries it, so its promotion is
  # never charged again; else "floor".
  defp demoted_tier(note) do
    dense = Map.get(note, :dense_indexed_hash)

    if Map.get(note, :index_tier) == "floor_paid" or
         (dense != nil and dense == Map.get(note, :embed_hash)),
       do: "floor_paid",
       else: "floor"
  end

  # nil: no cap (billing disabled, or a non-positive override).
  defp note_points_cap(user) do
    case Engram.Billing.effective_limit(user, :note_points_cap) do
      cap when is_integer(cap) and cap > 0 -> cap
      _ -> nil
    end
  end

  @doc """
  Merges ADJACENT chunks of the SAME kind so a note holds at most `cap`
  points, with content-defined group boundaries so an edit moves only the
  groups around it. A group never mixes kinds (chunker v5 Task 9.1): a data,
  frontmatter or drawing chunk never joins a prose group, so it never gets a
  dense vector, and a prose chunk never joins a keyword-only group, so it
  never loses one.

  Merges when `n > cap`, or when `merged?` (the note's stored points are
  already merged) and `n > 0.75 * cap`: hysteresis, so an edit moving `n`
  back and forth across the cap regroups the note once, not on every
  crossing. A note un-merges only at or below 0.75 x cap.

  `g` is the smallest power of two >= `1.25 * n / cap`, and at least 2,
  aiming at 0.4 to 0.8 x cap groups. A group closes after each chunk whose
  hash is `0 mod g`, before a chunk of another kind, or before a chunk that
  would take it past the merged-point ceiling. The hash is an UNKEYED
  SHA-256 of the chunk's `text` (C12): keyed on the DEK, a key rotation
  regrouped every capped note, and a regroup is a re-embed. A boundary says
  only that two adjacent chunks were cut apart, which leaks little. Powers of two nest (`0 mod 2g`
  implies `0 mod g`), so growth regroups the whole note only when `g`
  steps, i.e. when `n` doubles. More than `cap` groups doubles `g` and
  redoes it, up to `g >= n`; still over the cap there (the ceiling alone
  forces more groups) and the caller floors the note. Contiguous, in order,
  no text dropped. A group of one is its chunk unchanged (same fingerprint,
  so it reuses the unmerged point). Every other group is a merged chunk:

    * `text`: the members' `text` joined with "\n\n"
    * `context_text` / `embed_text`: its first member's prefix + that text,
      exactly what the chunker gives a single chunk with that text
    * `heading_path` and `headings`: nil. It spans sections, so its first
      member's heading would label a hit wrongly (review L5). Instead a
      member under other parents than the one before it opens with a
      breadcrumb line, `A > B` (its path without the title), as the
      chunker's min512 merge does
    * `kind`: "prose" if any member is, else its first member's
    * `char_start` of its first member to the largest `char_end` (a
      frontmatter chunk has `char_end` 0)
    * `token_count`: the members' `UsageMeters.estimate_tokens/1` sum
    * `merged: true`: its row stays out of `avgdl` and its keyword vector
      uses length `min(len, avgdl)`, as a floor point's does
    * `members`: the chunks it was merged from

  Positions are renumbered from 0. Not merging (or with a nil cap) the list
  comes back unchanged.
  """
  @spec cap_chunks([map()], pos_integer() | nil, boolean()) :: [map()]
  def cap_chunks(chunks, cap, merged? \\ false)

  def cap_chunks(chunks, cap, merged?) when is_integer(cap) and cap > 0 do
    n = length(chunks)

    if merges?(n, cap, merged?) do
      chunks
      |> hashed()
      |> content_groups(cap, pow2_at_least(max(2, div(5 * n + 4 * cap - 1, 4 * cap))), n)
      |> merge_groups()
    else
      chunks
    end
  end

  def cap_chunks(chunks, _cap, _merged?), do: chunks

  @doc """
  Whether a note of `n` chunks merges under a per-note `cap`, given whether
  its stored points are merged now. `ReconcileEmbeddings` unmerges a note
  (an upgrade, a raised override) only where this says false.
  """
  def merges?(n, cap, merged?), do: n > cap or (merged? and 4 * n > 3 * cap)

  # ponytail: `:crypto` over the text in place, not a new NIF: no copy, no
  # key, ~2 KB a chunk. 48 bits is plenty for `rem(hash, g)` with g <= 2n.
  defp hashed(chunks),
    do:
      Enum.map(
        chunks,
        &{&1, :binary.decode_unsigned(binary_part(:crypto.hash(:sha256, &1.text), 0, 6))}
      )

  defp merge_groups(groups),
    do:
      Enum.with_index(groups, fn members, position ->
        %{merge_group(members) | position: position}
      end)

  defp pow2_at_least(x, g \\ 1), do: if(g >= x, do: g, else: pow2_at_least(x, g * 2))

  # Past `g >= n` doubling cannot lower the count: what is left is forced by
  # the ceiling.
  defp content_groups(pairs, cap, g, n) do
    groups = close_groups(pairs, g)

    if length(groups) > cap and g < n,
      do: content_groups(pairs, cap, g * 2, n),
      else: groups
  end

  # The merged chunks a note's stored points were built from, whatever cap
  # built them: `m` points from `n` chunks can only come from a power-of-two
  # `g` whose groups number `m`. nil if none does (not a merged note).
  defp merged_like(chunks, m) do
    case Enum.find(groupings(chunks), &(length(&1) == m)) do
      nil -> nil
      groups -> merge_groups(groups)
    end
  end

  # `chunks` grouped the way `planned` (a plan's chunks, merged or not)
  # are: the power-of-two `g` whose groups share the most spans with them.
  # Text hashes, so `g`'s boundaries, are the same in every chunker mode,
  # so for the legacy parse of the content a plan was built from this is
  # the plan's own `g` (`cap_chunks/3`), whatever the stored row count: an
  # edit that adds or removes a group boundary moves only the groups
  # around it. Each group still closes on the members' own sizes
  # (`close_groups/2`), as the points stored from that parse were built.
  defp grouped_like(chunks, planned) do
    want = MapSet.new(planned, &span/1)

    chunks
    |> groupings()
    |> Enum.max_by(fn groups -> Enum.count(groups, &(group_span(&1) in want)) end, fn -> [] end)
    |> merge_groups()
  end

  # Every grouping `close_groups/2` can give `chunks`, smallest `g` first.
  defp groupings(chunks) do
    pairs = hashed(chunks)

    Stream.iterate(1, &(&1 * 2))
    |> Stream.take_while(&(&1 <= 2 * length(chunks)))
    |> Stream.map(&close_groups(pairs, &1))
  end

  # `span/1` of the chunk `merge_group/1` makes of `members`.
  defp group_span([one]), do: span(one)

  defp group_span([first | _] = members), do: {first.char_start, group_end(members), true}

  # Where a group of `members` ends (a frontmatter chunk ends at 0, so not
  # simply the last one's): one rule for every chunk built from a group.
  defp group_end(members), do: members |> Enum.map(& &1.char_end) |> Enum.max()

  # Bytes of the members' `embed_text`s bound the merged one's from above
  # (each carries its own prefix plus "\n\n"), so a group that fits by this
  # sum fits the ceiling. Frontmatter never shares a group with the body:
  # `acc` is reversed, so its head is the group's last chunk. Other kinds do
  # share (review H1): closing on every kind change gave a note one group
  # per kind run, so 129 prose/table runs floored a 55 KB Free note.
  defp close_groups(pairs, g) do
    Enum.chunk_while(
      pairs,
      {[], 0},
      fn {chunk, hash}, {acc, bytes} ->
        size = byte_size(chunk.embed_text)

        {emit, acc, bytes} =
          if acc != [] and
               (frontmatter?(hd(acc)) != frontmatter?(chunk) or
                  UsageMeters.estimate_tokens(bytes + size) > @max_merged_tokens),
             do: {Enum.reverse(acc), [chunk], size},
             else: {nil, [chunk | acc], bytes + size}

        cond do
          rem(hash, g) == 0 and emit -> {:cont, [emit, Enum.reverse(acc)], {[], 0}}
          rem(hash, g) == 0 -> {:cont, [Enum.reverse(acc)], {[], 0}}
          emit -> {:cont, [emit], {acc, bytes}}
          true -> {:cont, {acc, bytes}}
        end
      end,
      fn
        {[], _} -> {:cont, []}
        {acc, _} -> {:cont, [Enum.reverse(acc)], {[], 0}}
      end
    )
    |> Enum.concat()
  end

  # Never a group member: frontmatter, and the chunks whose dense input is
  # not their text (property notes, canvas cards).
  defp frontmatter?(chunk), do: chunk.kind in ~w(frontmatter frontmatter_dense canvas_dense)

  defp merge_group([single]), do: single

  # A group is "prose" if any member is (then it is dense), else its first
  # member's kind. Its keyword input (`context_text`) and payload `text`
  # hold every member; its dense input (`embed_text`) only the prose ones,
  # so a table or a drawing inside a prose group never reaches Voyage.
  defp merge_group([first | _] = members) do
    members = with_crumbs(members)
    text = Enum.map_join(members, "\n\n", & &1.crumbed)
    prose? = Enum.any?(members, &(&1.kind == "prose"))

    embed =
      if prose?,
        do: members |> Enum.filter(&(&1.kind == "prose")) |> Enum.map_join("\n\n", & &1.crumbed),
        else: text

    # iodata, prefix + text: binaries, the two inputs were two more copies
    # of the merged text, ~2x the note on the job (Task 9.2). Each consumer
    # (fingerprint, keyword encode, Voyage batch) flattens one slice at a
    # time.
    Map.merge(first, %{
      kind: if(prose?, do: "prose", else: first.kind),
      heading_path: nil,
      headings: nil,
      # The sections it joins, so keyword scoring sees a merged point
      # (plan Task 14.1); a member may itself be a min512 chunk.
      section_count: members |> Enum.map(&Map.get(&1, :section_count, 1)) |> Enum.sum(),
      text: text,
      context_text: [prefix(first.context_text, first.text), text],
      embed_text: [prefix(first.embed_text, first.text), embed],
      char_end: group_end(members),
      token_count: members |> Enum.map(&UsageMeters.estimate_tokens(&1.text)) |> Enum.sum(),
      merged: true,
      members: Enum.map(members, &Map.delete(&1, :crumbed))
    })
  end

  # Review M2: each member's text, opened by its breadcrumb when its path
  # (title dropped) is deeper than its own heading and differs from the one
  # before. The first member has none: the group's prefix is its path.
  # Capped at the member's own prefix, so the group still fits the ceiling
  # `close_groups/2` sums from the members' inputs.
  defp with_crumbs([first | _] = members) do
    {out, _} =
      Enum.map_reduce(members, Map.get(first, :headings), fn m, prev ->
        hs = Map.get(m, :headings)

        crumbed =
          case hs do
            [_title, _, _ | _] when hs != prev ->
              room = byte_size(m.embed_text) - byte_size(m.text) - 2
              crumb = hs |> tl() |> Enum.join(" > ") |> valid_prefix(room)
              if crumb == "", do: m.text, else: crumb <> "\n" <> m.text

            _ ->
              m.text
          end

        {Map.put(m, :crumbed, crumbed), hs}
      end)

    out
  end

  defp valid_prefix(s, max) when byte_size(s) <= max, do: s
  defp valid_prefix(_s, max) when max <= 0, do: ""
  defp valid_prefix(s, max), do: s |> binary_part(0, max) |> String.chunk(:valid) |> hd()

  # The chunker builds each input as `prefix <> "\n\n" <> text`.
  # A copy, so the member's whole input is not kept alive by its prefix.
  defp prefix(input, text),
    do: :binary.copy(binary_part(input, 0, byte_size(input) - byte_size(text)))

  # A floor point and a merged one both keep their length out of `avgdl`
  # (NULL `token_count`) and encode with `cap_doc_len`.
  defp capped_length?(chunk), do: Map.get(chunk, :floor, false) or Map.get(chunk, :merged, false)

  @doc """
  Whether a full index of `planned_points` points for `note_id` fits the
  user's `index_points_cap`. The note's own rows are about to be replaced, so
  they do not count. True when the cap does not apply (billing disabled, or an
  unlimited plan). Counts inside `Repo.with_tenant/2`: unscoped, RLS filters
  the count to 0 and every pass would fit.

  `overshoot_pct` lets the count pass the cap by that share (the inline
  pass, see `refusal/5`).

  No lock: two concurrent passes can both fit on one reading, so the cap can
  be overshot by one note's chunks. Accepted.

  `prefetched`: `{cap, {all, own} | nil}`, the cap and counter-based counts
  already read by the caller (the index pass reads them with its chunk rows,
  `planning_reads/3`), so the cap is read once and the first check costs no
  query.
  """
  @spec points_budget_ok?(
          map(),
          Ecto.UUID.t(),
          non_neg_integer(),
          non_neg_integer(),
          {non_neg_integer() | nil, {non_neg_integer(), non_neg_integer()} | nil} | nil
        ) :: boolean()
  def points_budget_ok?(user, note_id, planned_points, overshoot_pct \\ 0, prefetched \\ nil) do
    {cap, counted} = prefetched || {index_points_cap(user), nil}

    case cap do
      cap when is_integer(cap) ->
        # All the user's points minus this note's rows (at most its point
        # cap). The counters first; a refusal floors the note and drops its
        # dense vectors, so it is re-checked on the real chunk count, which
        # only a user at the cap pays.
        fits? = fn opts ->
          {:ok, {all, own}} =
            if counted && opts == [],
              do: {:ok, counted},
              else:
                Repo.with_tenant(user.id, fn ->
                  {point_count(user.id, opts), note_point_count(note_id)}
                end)

          all - own + planned_points <= cap + div(cap * overshoot_pct, 100)
        end

        fits?.([]) or fits?.(exact: true)

      # nil / :unlimited / a negative sentinel: no ceiling.
      nil ->
        true
    end
  end

  # The note's `chunk_points` rows.
  defp note_point_count(note_id) do
    Repo.one(from(o in ChunkPoint, where: o.note_id == ^note_id, select: count()))
  end

  # nil: no ceiling.
  defp index_points_cap(user) do
    case Engram.Billing.effective_limit(user, :index_points_cap) do
      cap when is_integer(cap) and cap >= 0 -> cap
      _ -> nil
    end
  end

  @doc """
  The account's search points: its live notes' `chunk_points` rows, one per
  Qdrant point. A trashed note's do not count, however long it keeps them
  (`Engram.Indexing.TrashedVectors`).
  Once every note is counted (`DataMigrations.NoteIndexState.counted?/0`) a SUM of its notes'
  `note_index_state.points` by vault, else the `count(*)` over its chunks.
  `exact: true` always counts the rows: for a caller that drops dense
  vectors on the answer, where a counter drifted too high must never act.
  """
  @spec point_count(Ecto.UUID.t(), keyword()) :: non_neg_integer()
  def point_count(user_id, opts \\ []) do
    {:ok, n} =
      Repo.with_tenant(user_id, fn ->
        points_by_user(opts) |> where([owner: o], o.user_id == ^user_id) |> Repo.one()
      end)

    case n do
      nil -> 0
      {_user_id, points} -> points
    end
  end

  @doc """
  `{user_id, points}` per user with any points: the one source of the point
  count (`point_count/1`, the index budget sweep). The binding named
  `:owner` carries the `user_id` to filter on. The exact count reaches
  `chunk_points` through `notes` (indexed on `user_id`; `chunk_points` is
  not), one LATERAL count per note on `(note_id, position)`: linear in the
  rows whatever the planner estimates. A plain join planned under RLS as a
  hash of the whole `chunk_points` index filtered by tenant.

  `min: n` leaves out users with fewer points (default 1).
  """
  @spec points_by_user(keyword()) :: Ecto.Query.t()
  def points_by_user(opts \\ []) do
    min = Keyword.get(opts, :min, 1)

    if not Keyword.get(opts, :exact, false) and NoteIndexStateLedger.counted?() do
      from(v in Engram.Vaults.Vault,
        as: :owner,
        join: s in Engram.Notes.NoteIndexState,
        on: s.vault_id == v.id and coalesce(s.note_live, true),
        group_by: v.user_id,
        having: sum(s.points) >= ^min,
        select: {v.user_id, type(sum(s.points), :integer)}
      )
    else
      from(n in Note,
        as: :owner,
        where: n.kind == "note" and is_nil(n.deleted_at),
        inner_lateral_join: c in subquery(ChunkRows.note_count(:owner)),
        on: true,
        group_by: n.user_id,
        having: sum(c.n) >= ^min,
        select: {n.user_id, type(sum(c.n), :integer)}
      )
    end
  end

  @doc "How many of the account's notes are on keyword-only search (a floor tier)."
  @spec floor_note_count(Ecto.UUID.t()) :: non_neg_integer()
  def floor_note_count(user_id) do
    {:ok, n} =
      Repo.with_tenant(user_id, fn ->
        Repo.one(
          from(n in Note,
            where:
              n.user_id == ^user_id and n.kind == "note" and is_nil(n.deleted_at) and
                n.index_tier in @floor_tiers,
            select: count()
          )
        )
      end)

    n
  end

  @doc """
  The floor tier a pass over `note` uses, or nil for a full pass.
  `opts[:index_tier]` wins over the note's own `index_tier`, so a caller can
  floor a note (or, with an explicit `nil`, promote it) in the same pass that
  stamps it.
  """
  @spec floor_tier(map(), keyword()) :: String.t() | nil
  def floor_tier(note, opts \\ []) do
    tier = Keyword.get(opts, :index_tier, Map.get(note, :index_tier))
    if tier in @floor_tiers, do: tier
  end

  # Body bytes one floor point covers. One vector for a whole note grew with
  # the note: a 3 MB CJK note (every bigram a term) was an 11.8 MB upsert
  # and a 213 MB encode peak, so 10 MB passed Qdrant's 32 MiB request cap
  # and 30 MB the worker's RAM. 1 MiB of body keeps a point near 5 MB of
  # JSON at that density. Its keyword text can be far more (a breadcrumb
  # repeats per member: a deep heading tree measured 24 MiB a point), but
  # the repeats add few terms, so the vector stays near the body's.
  @floor_span 1_048_576

  @doc """
  Floor points a note whose body spans `span` bytes takes (`floor_plan/2`):
  about one per MiB, at least one. Exact as an upper bound for the body; a
  large frontmatter block can add a point. The index budget sweep projects
  a floor's cost with it.
  """
  @spec floor_points(non_neg_integer()) :: pos_integer()
  def floor_points(span), do: div(span, @floor_span - Markdown.max_chunk()) + 1

  @doc """
  The plan for a note over the Free index budget: one sparse-only point per
  MiB of the note's body (`floor_points/1`, so ONE for every note under
  1 MiB), keeping it keyword-searchable for the fewest points of budget.

  A point's keyword input is its chunks' `context_text` joined, so the
  vectors hold the union of the note's terms (headings and title prefix
  included). Chunks are packed in order, a point closing before the body its
  chunks cover would pass 1 MiB (`floor_body_bytes/1`).
  It has no dense vector and no display text: its payload text is `""`, and a
  hit's snippet is the note's title and path from `notes`. The row's
  `token_count` is nil, so a whole-note length never enters the vault's
  `avgdl`, and the encoder normalizes it as if it were at most `avgdl` long
  (`cap_doc_len`). No `context_hmac`: nothing may reuse a floor point, and a
  later full pass deletes it as stale.
  """
  def floor_plan(note, chunks) do
    entries =
      chunks
      |> Enum.chunk_while(
        {[], 0},
        fn chunk, {acc, bytes} ->
          size = floor_body_bytes(chunk)

          if acc != [] and bytes + size > @floor_span,
            do: {:cont, Enum.reverse(acc), {[chunk], size}},
            else: {:cont, {[chunk | acc], bytes + size}}
        end,
        fn
          {[], _} -> {:cont, {[], 0}}
          {acc, _} -> {:cont, Enum.reverse(acc), {[], 0}}
        end
      )
      |> Enum.with_index(fn members, position ->
        {:embed,
         floor_keyword_text(members, %{
           position: position,
           char_start: members |> Enum.map(& &1.char_start) |> Enum.min(),
           char_end: group_end(members),
           heading_path: nil,
           text: "",
           embed_text: "",
           context_text: Enum.map_join(members, "\n\n", & &1.context_text),
           context_hmac: nil,
           kind: "prose",
           floor: true
         })}
      end)

    %{
      entries: entries,
      dense?: false,
      reused_point_ids: [],
      stale_point_ids: point_ids_for_note(note),
      # The floor chunk has no text to detect a language from.
      languages: note_languages(chunks)
    }
  end

  # A floor point holding a Welcome template section (security F3) feeds
  # the keyword index only its other members' text (`keyword_entry/3`);
  # "" when every member is one. One `seed_chunk?/1` per member; a floor
  # point holding none gets no key and feeds its whole text as before.
  defp floor_keyword_text(members, point) do
    case Enum.reject(members, &WelcomeNote.seed_chunk?/1) do
      ^members -> point
      own -> Map.put(point, :keyword_text, Enum.map_join(own, "\n\n", & &1.context_text))
    end
  end

  # The body bytes a chunk covers, what `floor_points/1` counts. Not its
  # text: a merged chunk repeats each member's breadcrumb (`A > B`), so on
  # tiny sections its text is ~2x the body and a 3 MB note took 6 floor
  # points against floor_points/1's 4. Split pieces of one section all carry
  # the section's span, so each counts at most its own text; the frontmatter
  # chunk (span 0) counts its text.
  defp floor_body_bytes(%{char_start: s, char_end: e, text: text}) when e > s,
    do: min(byte_size(text), e - s)

  defp floor_body_bytes(chunk), do: byte_size(chunk.text)

  # Re-entrant inside commit_index/2's chunk transaction; on the purge path it
  # opens one of its own.
  # `pass` (`pass_info/1`): what the pass did, for the caller's stamp.
  #
  # The pass's one `name_terms` write (`NameTerms.on_note_written/2`, the
  # shared note-write hook): a content edit can change the note's title.
  defp run_in_commit(note, user, opts, chunk_count, dense?, pass) do
    :ok = Engram.Search.NameTerms.on_note_written(user || note.user_id, note)

    case Keyword.get(opts, :in_commit) do
      nil ->
        :ok

      fun ->
        Repo.with_tenant!(note.user_id, fn -> fun.(chunk_count, dense?, pass) end)
    end
  end

  defp pass_info(prepared) do
    %{
      index_tier: Map.get(prepared, :index_tier),
      chunker: Map.get(prepared, :chunker),
      held_model: Map.get(prepared, :held_model),
      merged?: Map.get(prepared, :merged?, false),
      deferred_tokens: Map.get(prepared, :deferred_tokens, 0),
      next_deferred_tokens: Map.get(prepared, :next_deferred_tokens),
      # Points kept in place: they keep the vectors they were built with,
      # so the caller's version stamp must not vouch for them (#2199).
      reused: length(Map.get(prepared, :reused_point_ids, [])),
      # False when a new point's sparse keyword vector was skipped.
      sparse?: Map.get(prepared, :keyword_sparse?, true)
    }
  end

  # Guarded on chunk rows existing so the overwhelmingly common case (a note
  # that never had chunks) does not pay a Qdrant round trip on every index.
  # The cheap Postgres existence check gates the expensive remote delete.
  defp purge_stale_index(note) do
    # Tenant-scoped: `chunks` carries FORCE ROW LEVEL SECURITY, so unscoped this
    # gate reads false for a note that HAS chunks, `delete_note_index/1` is
    # skipped, and the previous pass's points survive the re-index as stale
    # duplicates. Scoping only the gate, deliberately: `delete_note_index/1`
    # opens its own scope and makes a Qdrant call, which must not run inside a
    # transaction.
    {:ok, has_chunks?} =
      Repo.with_tenant(note.user_id, fn -> has_rows?(note.id) end)

    if has_chunks? do
      delete_note_index(note)
    else
      :ok
    end
  end

  @doc """
  Whether `note_id` has any `chunk_points` row. In the
  caller's tenant: unscoped, RLS reads false for a note that has rows.
  """
  @spec has_rows?(Ecto.UUID.t()) :: boolean()
  def has_rows?(note_id) do
    Repo.exists?(from(c in ChunkPoint, where: c.note_id == ^note_id))
  end

  # Shared with index_note/2's no_chunks branch: same [:engram, :indexing,
  # :encrypt_failed] counter either way, so "DEK missing at index time"
  # doesn't undercount just because the note happened to have no chunks.
  defp emit_no_dek_telemetry(note) do
    :telemetry.execute(
      [:engram, :indexing, :encrypt_failed],
      %{count: 1},
      %{
        user_id: note.user_id,
        vault_id: note.vault_id,
        note_id: note.id,
        reason: :no_dek
      }
    )
  end

  # Rows per `chunk_points` / `note_attrs` insert. A chunk row binds 10 parameters
  # (`chunk_row/4`) and a `chunk_points` row 10 against the protocol's
  # 65535 cap, which leaves room for 6553; 3000 keeps a margin (as Links'
  # @insert_chunk) so a new column cannot silently re-arm the overflow.
  # Prod hit it at 73040 params (7,304 chunks, one note). The update batch
  # binds one array per column, so its size is bytes, not parameters.
  @insert_batch 3000

  @doc """
  Phase 2 of the indexing pipeline. Applies the prepared structure: upserts the
  points for chunks that changed, PATCHes the note-level payload onto the ones
  being reused, rewrites the chunk rows, and deletes the points nothing names
  any more.

  Tenant context is handled internally: the chunk rewrite below opens its own
  `Repo.with_tenant/2`, so this is
  safe to call with or without an enclosing tenant (`with_tenant/2` is
  re-entrant for the same tenant, so a scoped caller pays nothing).

  This used to read "non-tenant-scoped callers run as the superuser role and
  bypass RLS". That was true of every environment and true of nothing in this
  code: under any role without SUPERUSER or BYPASSRLS the chunk insert raises
  42501. Scoping each write removes the dependency on how the app happens to
  connect.

  `in_commit` runs with the chunk count inside the chunk-row transaction, so
  a caller's own bookkeeping commits atomically with the rows.

  Returns `{:ok, chunk_count}` or `{:error, reason}`.
  """
  def commit_index(prepared, in_commit \\ fn _count -> :ok end)

  def commit_index(
        %{
          note: note,
          chunk_rows: chunk_rows,
          qdrant_points: qdrant_points,
          reused_point_ids: reused_point_ids,
          stale_point_ids: stale_point_ids,
          payload_hash: payload_hash
        } = prepared,
        in_commit
      ) do
    # Ordered so that every failure leaves STRAY points (which OrphanSweep
    # reaps) rather than a chunk row naming a point that is already gone —
    # which nothing self-heals and which reads as silently missing content.
    # That means the stale delete goes LAST, after the rows stop naming those
    # points. Deleting first and crashing before the row write would leave the
    # next attempt happily "reusing" ids that no longer exist in Qdrant.
    #
    # A floor plan reuses nothing, yet it skips the purge: its points are
    # written first and the dense points deleted only after the rows name them
    # (`drop_replaced_points/4`). A refused write (strict mode) then leaves the
    # old index whole, and a refused delete leaves both, still searchable.
    # A regroup (a merged plan, or a note leaving a floor or a merge) does the
    # same (review M4): merged fingerprints never reuse, so it used to purge
    # first and a refused upsert left the note with no points at all.
    floor? = Map.get(prepared, :index_tier) != nil or Map.get(prepared, :write_first, false)

    with :ok <-
           if(floor?,
             do: :ok,
             else: purge_before_rebuild(note, reused_point_ids, stale_point_ids)
           ),
         # A reused point keeps its payload: it is the note's identity
         # (`identity_payload/1`), which no edit, tag, date or move changes
         # (R3a, the immutable chunk payload). No payload write, ever.
         :ok <- upsert_points_batched(qdrant_points) do
      # The note's rows in one transaction,
      # so OrphanSweep can never scroll a live point during the window where
      # its row is momentarily absent.
      #
      # `with_tenant` rather than a bare `Repo.transaction`: chunk rows carry
      # FORCE ROW LEVEL SECURITY with a `WITH CHECK` on
      # `current_setting('app.current_tenant', true)`, and `skip_tenant_check`
      # suppresses only Engram's own `prepare_query/3` guard — it sets nothing
      # in Postgres. Unscoped, the INSERT raises 42501 and the DELETE silently
      # matches zero rows. It has never bitten because every environment
      # connects as a superuser, which bypasses RLS even when FORCED; that is
      # an accident of deployment, not a property of this code.
      #
      # `with_tenant/2` opens the transaction itself and is re-entrant for the
      # same tenant, so a tenant-scoped caller pays nothing and the atomicity
      # the comment above depends on is unchanged.
      committed =
        Repo.with_tenant(note.user_id, fn ->
          # Lock order (`ChunkRows`): the note, its `chunk_points`
          # rows, then its note_index_state row. The tier stamp writes that row (through
          # the notes trigger), so it follows the chunk writes.
          content_current!(note)
          write_point_rows(note, prepared)
          # After the rows, before the tier stamp takes the state row.
          _ = ChunkRows.recount!([note.id])

          # The kwsearch feed's rows commit with the chunk rows (a no-op while
          # the feed is off). `keep` is the note's full point set.
          :ok =
            KeywordStore.in_commit(
              %{user_id: note.user_id, vault_id: note.vault_id, note_id: note.id},
              for(%{qdrant_point_id: id} <- chunk_rows, id != nil, do: id),
              Map.get(prepared, :keyword_pending)
            )

          case Map.fetch(prepared, :index_tier) do
            {:ok, tier} -> :ok = stamp_index_tier(note, tier, Map.get(prepared, :chunk_count))
            :error -> :ok
          end

          # The version only when every point was written this pass (none
          # reused): a reused point may predate `n`, and is the backfill's.
          stamp_identity_hash(note, payload_hash, reused_point_ids == [])
          clear_rebuild_paid(prepared)
          stamp_okf_timestamp(prepared)
          stamp_flat_fields(prepared)
          in_commit.(length(chunk_rows))
        end)

      with {:ok, _} <- drop_written_if_deleted(committed, note, qdrant_points),
           :ok <-
             if(floor?,
               do: drop_replaced_points(note, stale_point_ids, qdrant_points, kept_ids(prepared)),
               else: drop_stale_points(reused_point_ids, stale_point_ids, note)
             ) do
        # Only once the rows are committed: a failed attempt is retried, and
        # counting its upsert too would count the same points twice.
        emit_points_written(prepared)
        emit_chunks(prepared)
        emit_rename_embed(prepared)
        {:ok, length(chunk_rows)}
      end
    end
  end

  # The note is gone (`content_current!/1`): delete the points this pass
  # upserted, which may have landed after the account's PurgeUserVectors.
  # Reused points predate the pass, so the purge or the note delete covers
  # them: `DeleteNoteIndex` drops every point its rows name and every point
  # filed under the note id. A failed delete leaves them for OrphanSweep.
  #
  # A trashed note can be restored before this delete, and point ids are a
  # function of the content, so a new pass writes the same ids. An EmbedNote
  # pass cannot overlap this one (its `CrashGuard` stamp stands until this
  # returns), but `RefreshKeywordVectors` takes no stamp. So, as in
  # `delete_note_index/2`: a note found live after the delete is re-embedded.
  # Not closed: beside an unstamped pass's cleanup, a restored note's EmbedNote
  # can write before this delete and commit after this flag, which stamps
  # `embed_hash` over missing points. OrphanSweep's missing-point pass finds it.
  defp drop_written_if_deleted({:error, :note_deleted} = err, _note, []), do: err

  defp drop_written_if_deleted({:error, :note_deleted} = err, note, points) do
    _ = delete_points(note.user_id, Enum.map(points, & &1.id))

    {:ok, _} =
      Repo.with_tenant(note.user_id, fn ->
        :ok = ChunkRows.lock_notes!([note.id])
        if live_note?(note.id), do: flag_notes_for_rebuild([note.id], Repo)
      end)

    err
  end

  defp drop_written_if_deleted(committed, _note, _points), do: committed

  # Delete-then-insert per note; nil (text off) leaves the note's
  # `chunk_points` as they are. ponytail: wholesale, unlike `chunks`: its
  # primary key is the point id, so a position diff would collide when a
  # kept point moves; off in prod until the v5 pass, diff it by point id then.
  #
  # A bulk load can mark a row (`ChunkRows.mark_covered!/3`) after this pass
  # planned. Unless the pass fed its kept points again (`refed?`), such a row
  # keeps the mark: its keyword doc still holds covering text, and the mark is
  # all that tells the next pass. Read off the delete, under the note's lock.
  # So does a kept row `Engram.Workers.PurgeEmptyPoints` marked `no_point`
  # meanwhile: its point is gone, and unmarked it would read as lost (a paid
  # re-index).
  defp write_point_rows(note, %{point_rows: rows} = prepared) when is_list(rows) do
    {_, old} =
      from(p in ChunkPoint,
        where: p.note_id == ^note.id,
        select: {p.point_id, p.slice_sum, p.no_point}
      )
      |> Repo.delete_all(skip_tenant_check: true)

    kept = MapSet.new(prepared.reused_point_ids, &to_string/1)
    unfed = if Map.get(prepared, :refed?, false), do: MapSet.new(), else: kept
    covered = ChunkRows.covered_sum()
    marked = for {id, ^covered, _absent} <- old, id in unfed, into: MapSet.new(), do: id
    absent = for {id, _sum, true} <- old, id in kept, into: MapSet.new(), do: id

    rows
    |> Enum.map(fn row ->
      id = to_string(row.point_id)
      row = if id in marked, do: %{row | slice_sum: covered}, else: row
      if id in absent, do: %{row | no_point: true}, else: row
    end)
    |> Enum.chunk_every(@insert_batch)
    |> Enum.each(&Repo.insert_all(ChunkPoint, &1, skip_tenant_check: true))
  end

  defp write_point_rows(_note, _prepared), do: :ok

  # The note's index is committed, so a Voyage payment for it is spent:
  # a later rebuild pass may pay again. Unconditional: the loaded row can
  # predate a rebuild's stamp (an edit planned before it), and a stamp left
  # set parks the note's next rebuild as a double pay. One PK lookup that
  # matches nothing in the common case.
  defp clear_rebuild_paid(%{note: note}) do
    {_, _} =
      IndexState.update_all(
        from(n in Note,
          where: n.kind == "note" and n.id == ^note.id and not is_nil(n.rebuild_paid_at)
        ),
        set: [rebuild_paid_at: nil]
      )

    :ok
  end

  # The identity payload is a function of the note's ids alone, so its hash
  # is the same for every writer and needs no compare-and-set: stamped
  # unconditionally (the drain and the ledger select on a NULL). The payload
  # version only when every point was written this pass (`all_written?`).
  defp stamp_identity_hash(note, hash, all_written?) do
    {_, _} =
      IndexState.update_all(
        from(n in Note,
          where: n.kind == "note" and n.id == ^note.id,
          where: is_nil(n.payload_hash) or n.payload_hash != ^hash
        ),
        set: [payload_hash: hash]
      )

    if all_written?, do: PayloadV6.stamp(note.id, hash: hash), else: :ok
  end

  # One event per (kind, dense) pair, never per point. Only points written in
  # this commit: reused points have no `:point_kinds` entry.
  defp emit_points_written(%{point_kinds: point_kinds}) do
    for {{kind, dense?}, count} <- Enum.frequencies(point_kinds) do
      :telemetry.execute(
        [:engram, :indexing, :points_written],
        %{count: count},
        %{kind: kind, dense: to_string(dense?)}
      )
    end

    :ok
  end

  # One event per outcome per committed pass: `point_kinds` holds the points
  # this commit wrote (a chunk whose point was left out was built all the
  # same), `reused_point_ids` the ones kept in place, of which
  # `legacy_reused` matched only their pre-R3c inputs (`legacy_reuse/6`).
  defp emit_chunks(%{point_kinds: kinds, reused_point_ids: reused} = prepared) do
    legacy = Map.get(prepared, :legacy_reused, 0)
    left_out = Map.get(prepared, :left_out_point_ids, [])

    for {outcome, count} <- [
          embedded: length(kinds) + length(left_out),
          reused: length(reused) - legacy,
          legacy: legacy
        ],
        count > 0 do
      :telemetry.execute([:engram, :indexing, :chunks], %{count: count}, %{outcome: outcome})
    end

    :ok
  end

  # Rename-attributed embed demand (`retitled_chunks/5`): chunks and estimated
  # tokens, once per committed pass that saw the change. `deferred` is a typed
  # edit's keyword pass, whose dense bill follows at settle (one bill for the
  # whole burst). An estimate: a vector-cache hit or a rename undone before
  # settle costs nothing, and a rename after an earlier edit in the same
  # settle window is not seen (that pass reads keyword-only rows).
  # A rebuild sources its vectors from the old points (or the cache): what
  # it re-fingerprints is a version move, not a rename, and mostly unpaid.
  defp emit_rename_embed(%{rebuild?: true}), do: :ok

  defp emit_rename_embed(%{retitled: [_ | _] = chunks} = prepared) do
    bytes = chunks |> Enum.map(&IO.iodata_length(&1.embed_text)) |> Enum.sum()

    :telemetry.execute(
      [:engram, :indexing, :rename_embed],
      %{chunks: length(chunks), tokens: UsageMeters.estimate_tokens(bytes)},
      %{deferred: to_string(Map.get(prepared, :deferred_dense?, false))}
    )

    :ok
  end

  defp emit_rename_embed(_prepared), do: :ok

  # A pass planned from content a newer edit has since replaced (a recap or
  # version rebuild running beside the edit's own EmbedNote) rolls back
  # rather than write its rows over the newer ones: the edit's pass already
  # stamped `embed_hash`, so nothing would re-select the note and its index
  # would stay stale. Its new points become strays for OrphanSweep. The row
  # lock holds off the edit until this commit. A struct with no hash (built
  # by hand) is not compared.
  #
  # A note deleted since the pass loaded it (its account hard-deleted while
  # Voyage embedded, #2800) rolls back with `:note_deleted`, and
  # `commit_index/2` removes the points this pass just wrote: the account's
  # PurgeUserVectors may already have run, so nothing else would before the
  # daily OrphanSweep. A note trashed meanwhile counts as deleted: its
  # `DeleteNoteIndex` may have run too, and this commit would bring its rows,
  # points and keyword docs back. A restore queues a new pass. The lock is
  # also the note lock `ChunkRows` takes first.
  defp content_current!(note) do
    current =
      Repo.one(
        from(n in Note,
          where: n.id == ^note.id and n.kind == "note",
          select: {n.content_hash, n.deleted_at},
          lock: "FOR UPDATE"
        )
      )

    case {current, note.content_hash} do
      {nil, _} -> Repo.rollback(:note_deleted)
      {{_, trashed_at}, _} when trashed_at != nil -> Repo.rollback(:note_deleted)
      {{db, _}, hash} when is_binary(hash) and db not in [nil, hash] -> Repo.rollback(:superseded)
      _ -> :ok
    end
  end

  # With the chunk rows, so the tier always names the rows that exist, and
  # compare-and-set on the tier this pass was planned from: if the index
  # budget demoted or promoted the note meanwhile (`ReconcileEmbeddings`), the
  # pass rolls back with `{:error, :index_tier_changed}` instead of
  # re-stamping it, and its retry plans from the new tier. The row lock holds
  # off a sweep stamp until commit. Writes only on a change.
  #
  # `tier_unchanged/1` already refused a race lost before planning; this one
  # can only lose to a sweep stamp landing during the Voyage and Qdrant
  # calls, which the sweep avoids for a note with a pass running.
  defp stamp_index_tier(note, tier, chunk_count) do
    expected = Map.get(note, :index_tier)

    case Repo.one(
           from(n in Note,
             where: n.id == ^note.id and n.kind == "note",
             select: {n.index_tier, n.chunk_count},
             lock: "FOR UPDATE"
           )
         ) do
      {^tier, ^chunk_count} when expected == tier ->
        :ok

      {^expected, _} ->
        {_, _} =
          IndexState.update_all(from(n in Note, where: n.id == ^note.id and n.kind == "note"),
            set: [index_tier: tier, chunk_count: chunk_count]
          )

        :ok

      nil ->
        :ok

      {_changed, _} ->
        Repo.rollback(:index_tier_changed)
    end
  end

  # After a floor plan committed: the points its rows no longer name, then
  # anything else under the note's path but the new floor point (strays a
  # refused delete left behind). Returns an error so the job retries: the
  # rows already name the floor point, and an `index_budget: "demote"`
  # retry (or the next edit) re-floors and finishes the delete.
  defp drop_replaced_points(note, stale, points, kept) do
    with :ok <- delete_point_ids(note, stale),
         do: delete_note_points_except(note, Enum.map(points, & &1.id) ++ kept, :replaced)
  end

  # The ids the note's rows name and this pass did not write: the reused
  # points, and the ones left out, whose keyword docs are filed under them.
  defp kept_ids(prepared),
    do: prepared.reused_point_ids ++ Map.get(prepared, :left_out_point_ids, [])

  # An index pass's own stale points (`KeywordStore.delete_pass_points/2`:
  # the feed's rows for them are the pass's in-commit `delete_note_except`).
  defp delete_point_ids(note, ids) do
    both_legs(Qdrant.delete_points(collection(), ids), fn ->
      KeywordStore.delete_pass_points(note.user_id, ids)
    end)
  end

  # Every index delete goes through `delete_points/2`, `delete_user_points/2`,
  # `delete_vault_points/2` and this one, so the keyword store
  # (`Engram.KeywordStore`) sees each one beside the dense delete.
  defp delete_note_points_except(note, keep, reason) do
    user_id = to_string(note.user_id)
    vault_id = to_string(note.vault_id)

    both_legs(
      Qdrant.delete_by_note_except(collection(), user_id, vault_id, note.id, keep),
      fn -> KeywordStore.delete_note(user_id, vault_id, note.id, keep, reason) end
    )
  end

  # Bounded upsert bodies: thousands of 1024-dim float vectors as one JSON PUT
  # is tens of MB; Qdrant handles batches fine but the single request does not.
  # 64, not 256: JSON-encoding a batch is this process's heap peak (each float
  # becomes a list cell plus a formatted binary), and at 256 it measured ~54 MB
  # on its own. 64 keeps it ~4x lower for a few more round trips per big note.
  # Declared in Qdrant so the strict-mode limits are checked against it.
  @upsert_batch Qdrant.max_write_batch()

  # And bytes: 64 merged points of dense CJK (30 KB of text and ~10k terms
  # each) were an 8.75 MB request at 3 MB of note. A quarter of Qdrant's
  # 32 MiB request cap, so no note shape gets near it.
  @upsert_batch_bytes 8 * 1_048_576

  defp upsert_points_batched(points) do
    n = length(points)

    points
    |> point_batches()
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case Qdrant.upsert_points(collection(), batch) do
        :ok -> {:cont, collect_garbage(n)}
        other -> {:halt, other}
      end
    end)
  end

  # Per-job memory on a huge note (chunker v5 Task 9.2). A pass allocates
  # several times the note in short-lived binaries (the parse, request JSON,
  # ciphertext), and a refc binary is freed only when the process that saw
  # it collects, so between collections that garbage piled up on top of
  # the live set: measured at 3 MB, ~10 MB of job memory per MB of note
  # before, ~8 after. A full sweep at each phase and after each Qdrant batch
  # caps it at the live set plus one batch. Costs a few ms a sweep, so only
  # a pass over more than `@collect_above` chunks or points pays it.
  # ponytail: explicit sweeps, not a restructure; build and upsert one batch
  # at a time (prepare/commit hand off the whole point list today) if the
  # live set itself ever outgrows the per-job budget.
  @collect_above 512

  defp collect_garbage(n) when n > @collect_above do
    :erlang.garbage_collect()
    :ok
  end

  defp collect_garbage(_n), do: :ok

  # At most `@upsert_batch` points and `@upsert_batch_bytes` of JSON each. A
  # point bigger than the byte budget goes alone (a floor point's terms are
  # bounded by the `@floor_span` of body it covers).
  defp point_batches(points) do
    Enum.chunk_while(
      points,
      {[], 0, 0},
      fn point, {batch, count, bytes} ->
        size = point_json_bytes(point)

        if batch != [] and (count == @upsert_batch or bytes + size > @upsert_batch_bytes),
          do: {:cont, Enum.reverse(batch), {[point], 1, size}},
          else: {:cont, {[point | batch], count + 1, bytes + size}}
      end,
      fn
        {[], _, _} -> {:cont, {[], 0, 0}}
        {batch, _, _} -> {:cont, Enum.reverse(batch), {[], 0, 0}}
      end
    )
  end

  # An upper bound on a point's JSON, from what it holds before encoding: a
  # packed f32 (4 bytes) prints in at most 15 (`-1.2345678e-38,`), a packed
  # sparse entry (u32 index + f64 value, 12 bytes) in at most 36, a payload
  # string in its own bytes plus quotes and key.
  # A keyword store entry (`resparse/3`) is sized as its one vector.
  defp point_json_bytes(%{sparse: sparse}), do: vector_json_bytes(sparse) + 256

  defp point_json_bytes(%{vector: named} = point) do
    vectors = Enum.reduce(named, 0, fn {_name, v}, acc -> acc + vector_json_bytes(v) end)
    vectors + payload_json_bytes(Map.get(point, :payload, %{})) + 256
  end

  defp vector_json_bytes(v) do
    case v do
      v when is_binary(v) -> div(byte_size(v), 4) * 15
      %{indices: i} when is_binary(i) -> div(byte_size(i), 4) * 36
      v when is_list(v) -> length(v) * 26
      %{indices: i} when is_list(i) -> length(i) * 36
    end
  end

  defp payload_json_bytes(payload) do
    for {_key, v} <- payload, reduce: 0 do
      acc ->
        case v do
          v when is_binary(v) -> acc + byte_size(v) + 32
          v when is_list(v) -> acc + Enum.sum(Enum.map(v, &element_json_bytes/1)) + 32
          _ -> acc + 48
        end
    end
  end

  # A v5 long-tail entry (`%{"k" => id, "v" => id}`) is a small object: two
  # 32-char ids and framing, under 80 B.
  defp element_json_bytes(e) when is_map(e), do: 80
  defp element_json_bytes(e), do: byte_size(to_string(e)) + 4

  # Nothing reusable — every chunk is being rebuilt, so keep the belt-and-
  # braces purge this path has always run: by point id, AND by the note-id
  # filter, which is the only thing that reaches points whose chunk rows were
  # lost (a Postgres restore rolled back past the embed that wrote them).
  #
  # The reuse path cannot run that filter: it matches the note's points
  # wholesale, including the ones being kept. It relies on `OrphanSweep`'s
  # point pass for that class instead, which is the same reconciliation on a
  # weekly tick rather than per index.
  # Nothing reused, so the plan's stale ids are every point the chunk rows
  # name: `plan_chunks/4` already read them, and `delete_note_points/1` would
  # read them again in a tenant transaction of its own. The by-filter delete
  # still follows as the belt.
  defp purge_before_rebuild(note, [], stale_point_ids) do
    with :ok <- delete_point_ids(note, stale_point_ids),
         do: delete_points_by_filter(note, :rebuild)
  end

  defp purge_before_rebuild(_note, _reused, _stale), do: :ok

  # Already handled wholesale by `purge_before_rebuild/3`.
  defp drop_stale_points([], _stale, _note), do: :ok

  defp drop_stale_points(_reused, stale, note) do
    case delete_point_ids(note, stale) do
      :ok ->
        :ok

      other ->
        # The index itself is correct; what survives is a stray carrying
        # deleted content, still searchable until OrphanSweep reaps it. Do NOT
        # return an error: the rows are already committed and no longer name
        # these ids, so a retry cannot find them again — it would only redo
        # correct work. Count it so a rising rate is visible.
        # No ids in the metadata: `Engram.PromEx.Indexing` turns this into a
        # metric, and that module's cardinality contract forbids note/user/
        # vault tags. Per-note detail belongs in the log line below.
        :telemetry.execute(
          [:engram, :indexing, :stale_points_leaked],
          %{count: length(stale)},
          %{}
        )

        Logger.warning(
          "indexing_stale_points_leaked",
          Metadata.with_category(:warning, :search,
            user_id: note.user_id,
            vault_id: note.vault_id,
            note_id: note.id,
            total_count: length(stale),
            reason: Metadata.safe_reason(other)
          )
        )

        :ok
    end
  end

  @doc """
  Delete index points by id: the dense points, then their keyword data
  (`Engram.KeywordStore`). `user_id` is nil when the tenant is unknown
  (OrphanSweep's point pass).
  """
  @spec delete_points(term(), [String.t()]) :: :ok | {:error, term()}
  def delete_points(user_id, ids) do
    both_legs(Qdrant.delete_points(collection(), ids), fn ->
      KeywordStore.delete_points(user_id, ids)
    end)
  end

  @doc """
  Delete every index point of a user, dense then keyword. `purpose` picks the
  Qdrant retry profile. `kind` (`Engram.KeywordStore.kind/0`): `:purge` for
  the account hard delete, `:soft` for a reversible drop (inactivity soft
  delete), which leaves the keyword feed no tombstone.
  """
  @spec delete_user_points(term(), atom(), KeywordStore.kind()) :: :ok | {:error, term()}
  def delete_user_points(user_id, purpose \\ :indexing, kind \\ :purge) do
    both_legs(Qdrant.delete_by_user(nil, user_id, purpose), fn ->
      KeywordStore.delete_user(user_id, kind)
    end)
  end

  @doc "Delete every index point of one vault, dense then keyword (`kind` as above)."
  @spec delete_vault_points(term(), term(), KeywordStore.kind()) :: :ok | {:error, term()}
  def delete_vault_points(user_id, vault_id, kind \\ :purge) do
    {user_id, vault_id} = {to_string(user_id), to_string(vault_id)}

    both_legs(Qdrant.delete_by_vault(collection(), user_id, vault_id), fn ->
      KeywordStore.delete_vault(user_id, vault_id, kind)
    end)
  end

  # The keyword delete runs whatever the dense one returned: several callers
  # never retry (CleanupVault, the inactivity drop) and OrphanSweep finds its
  # targets by scanning Qdrant, so a keyword delete skipped after a dense
  # failure would never be issued again. The first error wins; when both
  # fail, the keyword error is logged so it is not lost behind the dense one.
  defp both_legs(dense, keyword) do
    case {dense, keyword.()} do
      {:ok, keyword} ->
        keyword

      {dense, :ok} ->
        dense

      {dense, keyword} ->
        Logger.warning(
          "keyword_store_delete_failed",
          Metadata.with_category(:warning, :search, reason: Metadata.safe_reason(keyword))
        )

        dense
    end
  end

  @doc """
  Delete the note's Qdrant points ahead of a re-index, for an `EmbedNote`
  job queued with an `old_path_hmac` (nothing queues one since R3a). R3b:
  the delete matches the note's id `n`, so `_path_hmac` is no longer read.

  Also drops the note's chunk-reuse markers. This filter deletes points that
  the note's chunk rows still name, and a same-folder rename of a note with a
  heading leaves every `context_text` identical — so the re-index that follows
  would happily "reuse" the ids this call just removed and leave the note
  silently unsearchable. Forgetting the markers costs one full re-embed of a
  note that was about to pay for one anyway.
  """
  # ponytail: the arg and name go with EmbedNote's `old_path_hmac` arg, once
  # the rename-path cleanup lands (sql-lane, after #2600).
  def delete_points_by_path_hmac(note, _path_hmac) do
    with :ok <- delete_points_by_filter(note, :rebuild) do
      forget_chunk_reuse(note)
      :ok
    end
  end

  @doc """
  Clears every chunk-reuse fingerprint owned by a user, forcing a full rebuild
  on the next index of each of their notes.

  The invariant behind `context_hmac` is that a marker only survives while the
  point it names does. Any path that removes a user's Qdrant points **without**
  removing their chunk rows breaks it, and the break is silent: the next index
  reuses ids that are no longer in Qdrant and the note goes unsearchable with
  no error anywhere.

  `Accounts.Lifecycle.soft_delete/2` is such a path — it drops the points and
  leaves the rows for the later hard-delete sweep. No code today un-soft-deletes
  an account, so this is a guard rather than a live fix, but the cost is one
  UPDATE on a path that runs once per account and the failure it prevents is
  invisible.
  """
  def forget_chunk_reuse_for_user(user_id) do
    # Tenant-scoped: same filtered-UPDATE class as `forget_chunk_reuse/1`. The
    # tenant is the argument, so there is nothing to discover.
    {:ok, _} =
      Repo.with_tenant(user_id, fn -> ChunkRows.clear_fingerprints!({:user, user_id}) end)

    :ok
  end

  @doc """
  Flags `note_ids` so their next index rebuilds every chunk from scratch.

  Two clears, in this order, and both are load-bearing:

    * `chunks.context_hmac` — chunk reuse (#1595) matches on it, so a surviving
      marker makes the "rebuild" reuse the very points it meant to replace. The
      reuse branch of `build_entry/3` does no embed, no tokenizer pass and no
      encryption, and discards the `avgdl` it is handed, so a stale BM25 weight
      and `token_count` would survive verbatim (#1477). Its `chunk_points`
      copy is cleared with it (`ChunkRows.clear_fingerprints!/2`).
    * `notes.embed_hash`: `EmbedNote` skips a note whose `embed_hash` still
      equals its `content_hash`, which is every already-indexed note (#1607).
      `dense_indexed_hash` is KEPT: it is how `EmbedNote` tells this rebuild
      (our maintenance, unmetered) from new content (charged to a Free
      user's embed bucket).

  Clearing only one of the two is a silent no-op, which is why this is one
  function rather than a step each caller remembers.

  Markers first: a failure between the two leaves a note that is still skipped
  but whose points are still named by its rows, so nothing becomes
  unsearchable. The reverse order strands a note that skips while naming points
  meant to be rebuilt.

  Callers must scope `note_ids` themselves — this applies to exactly the ids it
  is given.

  Callers must ALSO already be inside `Repo.with_tenant/2`. The two writes run
  under `Repo.cross_tenant/1`, which suppresses only Engram's application-level
  tripwire and sets no Postgres session state, so where RLS is enforced both
  `update_all`s are FILTERED by the policy — they report rows affected of zero
  and no error, and this function returns 0 having cleared nothing. An earlier
  version of this docstring said "with RLS bypassed", which is exactly
  backwards: `cross_tenant/1` bypasses the guard, not the policy.

  Returns the number of `notes` rows updated.

  `repo` is required, with no default, because the pool must match the caller
  and getting it wrong is silent in the dangerous direction. `OrphanSweep`,
  the only production caller, passes note_ids spanning every tenant by
  construction, so no `with_tenant` is possible: it must pass
  `Repo.maintenance()`.

  Both writes below are `update_all` against tables carrying FORCE ROW LEVEL
  SECURITY. An `update_all` the policy filters does not raise: it reports
  `{0, nil}` and the caller logs success having changed nothing. `cross_tenant/1`
  does NOT prevent that — it only suppresses the app-level `prepare_query/3`
  tripwire and sets no Postgres session state. See engram-app/Engram#1746.
  """
  @spec flag_notes_for_rebuild([Ecto.UUID.t()], module()) :: non_neg_integer()
  def flag_notes_for_rebuild(note_ids, repo)

  def flag_notes_for_rebuild([], _repo), do: 0

  def flag_notes_for_rebuild(note_ids, repo) do
    note_ids
    |> Enum.uniq()
    |> Enum.chunk_every(@id_query_batch)
    |> Enum.reduce(0, fn batch, acc ->
      # One block over both writes, rather than the option on each: they are a
      # single ordered unit (markers before hashes, per the moduledoc above),
      # and the ordering only means anything if both run under the same intent.
      #
      # The wrapper stays on `Engram.Repo` whichever pool `repo` is: the flag is
      # process-local and `Engram.Repo.Maintenance` has no `prepare_query/3` to
      # suppress, so it is a no-op there and load-bearing here.
      Repo.cross_tenant(fn ->
        # `not is_nil` keeps a re-run from rewriting rows that are already NULL
        # — dead tuples and WAL for no change.
        _ = ChunkRows.clear_fingerprints!({:notes, batch}, repo)

        {n, _} =
          Note
          |> where([n], n.id in ^batch)
          |> IndexState.update_all([set: [embed_hash: nil]], repo)

        acc + n
      end)
    end)
  end

  # Clears the reuse fingerprints for a note, forcing its next index to rebuild
  # every chunk. `nil` is the same "cannot be matched" state a row written
  # before the column existed is in.
  # Takes the note rather than an id because it needs the tenant. `chunks`
  # carries FORCE ROW LEVEL SECURITY and an UPDATE is FILTERED by the policy
  # rather than rejected, so unscoped this clears NOTHING and still returns
  # `:ok` — which breaks the invariant in the moduledoc above in the silent
  # direction: the Qdrant points are already gone, the markers survive, and the
  # next index reuses point ids that no longer exist.
  defp forget_chunk_reuse(note) do
    {:ok, _} =
      Repo.with_tenant(note.user_id, fn -> ChunkRows.clear_fingerprints!({:notes, [note.id]}) end)

    :ok
  end

  @doc """
  Remove all indexed data for a note (Qdrant points first, then Postgres
  chunks). The Qdrant filter keys off the note id `n`, never a path.
  """
  #
  # `trashed_only: true` (`Engram.Workers.DeleteNoteIndex`) re-checks under
  # the note's row lock, in the transaction that drops the chunk rows, that
  # the note is still trashed. A restore that landed after the caller's own
  # unlocked check (during the Qdrant delete) finds the note live: its chunk
  # rows stay and it is flagged for re-embed, so it can never end up live
  # with no points, no rows and `embed_hash` stamped. A restore after this
  # commits finds `embed_hash` already NULL (the trash cleared it) and is
  # re-embedded by `ReconcileEmbeddings`. The Qdrant call stays outside the
  # lock: holding a notes row lock across it would make a restore wait on a
  # Qdrant brownout.
  def delete_note_index(note, opts \\ []) do
    with :ok <- delete_note_points(note) do
      # Tenant-scoped: a DELETE is FILTERED by the policy rather than rejected,
      # so unscoped this removes nothing and reports success, leaving orphan
      # chunk rows naming points that are already gone from Qdrant.
      #
      # `note` may be a synthetic map here, not a Note struct (see
      # `Engram.Workers.DeleteNoteIndex.perform/1`) - it carries `:user_id`,
      # which is all this needs.
      drop_chunk_rows(note.user_id, [note.id], Keyword.get(opts, :trashed_only, false))
    end
  end

  # The rows of notes whose points are gone, under the notes' locks. With
  # `trashed_only?` a note that is live again keeps its rows and is flagged
  # for a rebuild instead.
  defp drop_chunk_rows(user_id, note_ids, trashed_only?) do
    Repo.with_tenant!(user_id, fn ->
      :ok = ChunkRows.lock_notes!(note_ids)
      live = if trashed_only?, do: live_ids(note_ids), else: []
      gone = note_ids -- live

      _ = flag_notes_for_rebuild(live, Repo)
      _ = Repo.delete_all(from(p in ChunkPoint, where: p.note_id in ^gone))
      _ = ChunkRows.recount!(gone)
      :ok
    end)
  end

  @doc """
  The half of a trashed note's delete that never waits, for a note that keeps
  its vectors for now (`Engram.Indexing.TrashedVectors`): its keyword docs go,
  and its chunk rows are marked so that the first index pass after a restore
  feeds them again (`ChunkRows.mark_unfed!/1`). No Qdrant call.

  One transaction under the note's row lock, as every index pass commits: a
  note restored before this runs keeps its docs.
  """
  @spec unlist_trashed_note(map()) :: :ok
  def unlist_trashed_note(%{id: id, user_id: user_id, vault_id: vault_id}) do
    Repo.with_tenant!(user_id, fn ->
      :ok = ChunkRows.lock_notes!([id])

      if live_note?(id) do
        :ok
      else
        :ok = KeywordStore.delete_note(user_id, vault_id, id, [], :deleted)
        if KeywordStore.feed?(), do: ChunkRows.mark_unfed!([id]), else: :ok
      end
    end)
  end

  # Ids per delete call.
  @trashed_delete_ids 1_000

  @doc """
  Removes the points and chunk rows of a page of `user_id`'s notes trashed at
  or before `cutoff`, by point id: a few Qdrant calls for the page, then one
  transaction. Their keyword docs went when they were trashed
  (`unlist_trashed_note/1`). Returns how many notes it was for.

  A note restored, or restored and trashed again after `cutoff`, is left
  alone. One restored while the points are being deleted keeps its rows and is
  flagged for a rebuild, as in `delete_note_index/2`. A failed call leaves the
  rows, so the page can be run again. Points no row names are `OrphanSweep`'s.
  """
  @spec delete_trashed_index(Ecto.UUID.t(), [Ecto.UUID.t()], DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def delete_trashed_index(user_id, note_ids, cutoff) do
    rows =
      Repo.with_tenant!(user_id, fn ->
        Repo.all(
          from(p in ChunkPoint,
            join: n in Note,
            on: n.id == p.note_id,
            where:
              p.note_id in ^note_ids and n.user_id == ^user_id and n.kind == "note" and
                n.deleted_at <= ^cutoff,
            select: {p.note_id, p.point_id}
          )
        )
      end)

    due = rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    deleted =
      for({_note, id} <- rows, id != nil, do: id)
      |> Enum.chunk_every(@trashed_delete_ids)
      |> Enum.reduce_while(:ok, fn ids, :ok ->
        case delete_point_ids(%{user_id: user_id}, ids) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)

    with :ok <- deleted,
         :ok <- drop_chunk_rows(user_id, due, true),
         do: {:ok, length(due)}
  end

  defp live_note?(note_id), do: live_ids([note_id]) != []

  defp live_ids(note_ids) do
    Repo.all(
      from(n in Note,
        where: n.id in ^note_ids and n.kind == "note" and is_nil(n.deleted_at),
        select: n.id
      )
    )
  end

  # Every Qdrant point a note could own, removed two ways.
  #
  # By id first, while the chunk rows still name them (a point that predates
  # `n` matches no filter). See `delete_points_for_note/1`. The note-id filter
  # then catches the reverse case: points whose rows are already gone.
  defp delete_note_points(note) do
    with :ok <- delete_points_for_note(note), do: delete_points_by_filter(note, :deleted)
  end

  defp delete_points_by_filter(note, reason), do: delete_note_points_except(note, [], reason)

  # Delete a note's Qdrant points by the ids recorded on its chunk rows.
  #
  # Runs BEFORE the chunk rows are dropped — once they are gone, nothing names
  # those points, and one that predates `n` matches no filter. This is
  # the delete that closes that hole; `delete_by_note/4` stays as the belt for
  # points whose rows were already lost.
  # Takes the note rather than an id because it needs the tenant. Unscoped this
  # read is filtered to [], so the by-id delete silently removes nothing and
  # the whole point of running it before the rows are dropped is lost — the
  # note-id filter is only the belt, and it misses points that predate `n`.
  #
  # Only the READ is scoped; the Qdrant call stays outside, so no transaction
  # is held across a network round trip.
  @doc """
  Qdrant point ids recorded on `note`'s chunk rows, in chunk order.
  Tenant-scoped: unscoped, RLS filters this read to [] silently.
  """
  @spec point_ids_for_note(map()) :: [String.t()]
  def point_ids_for_note(note) do
    {:ok, point_ids} =
      Repo.with_tenant(note.user_id, fn ->
        ChunkPoint
        |> where([c], c.note_id == ^note.id)
        |> order_by([c], c.position)
        |> select([c], c.point_id)
        |> Repo.all()
      end)

    Enum.reject(point_ids, &is_nil/1)
  end

  @doc """
  `point_ids_for_note/1` narrowed to the points Qdrant holds a dense vector
  for. Frontmatter, data, canvas and base points are sparse-only.
  """
  @spec dense_point_ids_for_note(map()) :: {:ok, [String.t()]} | {:error, term()}
  def dense_point_ids_for_note(note) do
    Qdrant.dense_point_ids(collection(), point_ids_for_note(note))
  end

  defp delete_points_for_note(note), do: delete_point_ids(note, point_ids_for_note(note))

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp doc_embed_model, do: Application.get_env(:engram, :doc_embed_model)

  # `do_embed_batch/1` passes `:doc_embed_model` only when it is set, and the
  # embedder falls back to `:embed_model` otherwise. The reuse fingerprint has
  # to name the model actually used, or changing EMBED_MODEL with
  # DOC_EMBED_MODEL unset leaves every hmac identical and the collection
  # silently mixes two models' embedding spaces (#1606).
  defp effective_embed_model, do: doc_embed_model() || Application.get_env(:engram, :embed_model)

  @doc """
  The model this build embeds documents with, stamped on `notes.embed_model`
  by every dense pass. A note stamped with anything else is re-embedded by
  `ReconcileEmbeddings`.
  """
  #
  # Falls back to the embedder's own default, which is what it sends when
  # `EMBED_MODEL` is unset (the common self-host case), so a switch between
  # defaults is still a model change. nil only for an embedder with no
  # declared default (the test mock); model tracking is then off.
  @spec embed_model() :: String.t() | nil
  def embed_model do
    effective_embed_model() ||
      if Code.ensure_loaded?(embedder()) and function_exported?(embedder(), :default_model, 0),
        do: embedder().default_model()
  end

  # Voyage caps a request two ways: 1,000 texts AND 120,000 tokens summed over
  # them. Blowing either is a 400 no retry can fix, so the job churns through
  # ReconcileEmbeddings forever.
  #
  # A count alone does not bound the token sum, because tokens per byte vary
  # with the content. 128 chunks of ~2KB is ~269KB, which is ~67K tokens of
  # English (fine) but ~134K of base64 or minified text (over the limit) — and
  # dense, space-free content is exactly what the chunker's size cap now slices
  # into full-width chunks. So bound the bytes too.
  #
  # The byte ceiling is 120KB, and it is NOT a density estimate. A previous
  # version of this comment picked 200KB as "100K tokens at 2 bytes/token, the
  # worst density we expect" — prod disproved it within a day. Six notes from
  # one import kept failing with `batch has 143526 tokens after truncation`
  # against the 120,000 ceiling; a batch of at most 200,000 bytes producing
  # 143,526 tokens is 1.39 bytes/token, well under the assumed floor of 2.
  #
  # So do not guess the density. A token never spans less than one byte, so a
  # byte ceiling bounds the token sum for any content and any tokenizer.
  #
  # 118KB rather than a flush 120KB because `tokens <= bytes` covers tokens
  # DERIVED from content, not ones the tokenizer INSERTS: BERT-family models add
  # ~2 per input ([CLS]/[SEP]), which at 128 inputs is 120,256 — over the line
  # by a hair that only opens at 1.0 bytes/token. Prod's worst measured is 1.39,
  # so this is margin against a case we have never seen rather than one we have.
  # It costs nothing to be actually correct instead of nearly correct.
  #
  # The ceiling only binds because `Markdown.enforce_size_cap/1` bounds
  # `context_text` — text AND prefix. Do not weaken that to a `text`-only cap:
  # `batch_texts/1` lets a single over-budget input through alone, so one
  # unbounded `context_text` bypasses this ceiling entirely.
  #
  # Cost is requests, not money — Voyage bills tokens. But they are not free:
  # the byte cap now closes a batch whenever the average chunk exceeds ~937
  # bytes (120,000/128), which is ordinary prose, not just the base64 case
  # above; under 200KB that threshold was ~1,562. Prod runs `VOYAGE_RPM=1600`
  # through the client-side throttle in `Embedders.Voyage.throttle_check/1`,
  # which synthesizes a 429 that `EmbedNote` answers with a 60s snooze
  # (`EMBED_429_SNOOZE_SECONDS`). So a bulk import trades wall-clock for
  # correctness here. That is the right trade against a permanent poison loop,
  # and the RPM is the knob if it ever bites.
  @embed_batch_size 128
  @embed_batch_bytes 118_000

  # Plans a dense pass, then asks the caller's budget for exactly what that
  # pass would send (reused chunks cost nothing). Refused → re-plan sparse:
  # the fingerprints differ, so a dense plan cannot be reused for a sparse pass.
  #
  # The re-plan reuses the rows the dense plan read (`planning_reads/3`). No
  # transaction is open here: the reservation is one autocommit statement, so
  # it holds the meter row only for itself.
  #
  # Third element: dense vectors an earlier attempt already paid for but did
  # not commit (`retain/1`, held across the commit). A hit skips the
  # reservation AND the embed, so a retry after any post-embed failure is
  # charged once. A partial pass is retained under the FULL plan's key, with
  # `<<>>` for each chunk it deferred, so its retry finds it and rebuilds the
  # same partial plan (`partial_from_retained/5`).
  #
  # A v5 rebuild (`rebuild: true`, chunker v5 Task 16.3) only plans here:
  # its vectors are sourced after it (`rebuild_sources/6`), since the copy
  # reads Qdrant.
  defp plan_within_budget(note, rows, chunks, content_key, dense?, opts) do
    if Keyword.get(opts, :rebuild, false),
      do:
        {dense?,
         chunks
         |> plan_chunks(rows, content_key, dense?, note)
         |> Map.put(:rebuild, {rows, chunks}), nil},
      else: budget_plan(note, rows, chunks, content_key, dense?, opts)
  end

  defp budget_plan(note, rows, chunks, content_key, false, _opts),
    do: {false, plan_chunks(chunks, rows, content_key, false, note), nil}

  #
  # The user is charged for the chunks whose content changed, not for how we
  # grouped them (adversarial V3): a re-embedded merged group meters only its
  # members whose own fingerprint no stored row or member has. The rest of
  # what Voyage is sent is our maintenance, `[:engram, :embed, :maintenance]`.
  defp budget_plan(note, rows, chunks, content_key, true, opts),
    do:
      price(
        note,
        rows,
        chunks,
        content_key,
        plan_chunks(chunks, rows, content_key, true, note),
        opts
      )

  defp price(note, rows, chunks, content_key, plan, opts) do
    texts = embed_texts(plan)
    reserve = Keyword.get(opts, :reserve_tokens, fn _tokens -> true end)
    defer_dense? = Keyword.get(opts, :defer_dense, false)

    case retained(note, texts) do
      {:ok, vectors} ->
        if <<>> in vectors,
          do: partial_from_retained(note, rows, chunks, content_key, plan, vectors),
          else: {true, plan, vectors}

      # A typed edit's keyword pass (`EmbedNote`'s `defer_dense`): nothing is
      # sent, not even uncharged maintenance texts. Reused dense chunks keep
      # their points; every text it would send goes keyword-only, for the
      # note's settled dense pass (`EmbedNoteDense`) to embed.
      :miss when defer_dense? ->
        none = List.duplicate(0, length(sent_entry_indexes(plan)))
        {true, flag_partial(note, rows, chunks, content_key, plan, MapSet.new(), none), nil}

      :miss ->
        {plan, charged, total} = with_charge(plan, rows, opts)

        cond do
          charged == 0 or reserve.(charged) ->
            maintenance_tokens(total - charged)
            {true, plan, nil}

          # A refused rebuild: `priced_rebuild/6` keeps what it already
          # sourced dense and re-plans only the texts it would send.
          Keyword.get(opts, :rebuild, false) ->
            {false, {:refused, plan}, nil}

          true ->
            partial_plan(note, rows, chunks, content_key, plan, opts)
        end
    end
  end

  # Cache hits are free: only what Voyage will be sent is reserved. With the
  # cache, the user's share is summed over exactly the texts this pass sends
  # (`:charge_bytes`): a hit or a miss deferred past the pass budget costs
  # nothing until it is actually sent. Returns the plan (cache lookup and
  # `:charge` on it), the tokens to reserve, and the tokens sent.
  defp with_charge(plan, rows, opts) do
    texts = embed_texts(plan)
    cache = Keyword.get(opts, :vector_cache)
    user_bytes = if cache, do: changed_bytes_per_text(plan, rows)
    plan = with_cache_lookup(plan, texts, cache, user_bytes)
    sent = Map.get_lazy(plan, :embed_bytes, fn -> text_bytes(texts) end)
    total = UsageMeters.estimate_tokens(sent)

    # Without the cache's `:charge_bytes`, changed members only (adversarial
    # V3 rides with the merge).
    charged =
      if Map.has_key?(plan, :charge_bytes),
        do: min(UsageMeters.estimate_tokens(plan.charge_bytes), total),
        else: min(changed_tokens(plan, rows), total)

    {Map.put(plan, :charge, {charged, total - charged}), charged, total}
  end

  # The whole pass did not fit. Never drop a dense vector the note already has
  # for that: reused dense chunks keep their points, the new texts that fit
  # `:budget_available` are embedded (in note order; the first that does not
  # fit leaves only uncharged ones to follow), and only the rest are planned
  # sparse-only. Their fingerprints differ (sparse), so the next pass re-plans
  # them dense. `deferred_tokens` is what they still need, for the park. A
  # refused reservation for what fits (a race for the bucket) defers every
  # sent text.
  defp partial_plan(note, rows, chunks, content_key, plan, opts) do
    available = Keyword.get(opts, :budget_available, fn -> 0 end).()
    reserve = Keyword.get(opts, :reserve_tokens, fn _tokens -> true end)
    costs = text_charges(plan, rows)

    {fit, _left} =
      plan
      |> sent_entry_indexes()
      |> Enum.zip(costs)
      |> Enum.reduce({MapSet.new(), available}, fn {i, need}, {fit, left} ->
        if need <= left, do: {MapSet.put(fit, i), left - need}, else: {fit, 0}
      end)

    {partial, charged, total} =
      with_charge(flag_partial(note, rows, chunks, content_key, plan, fit, costs), rows, opts)

    if charged == 0 or reserve.(charged) do
      maintenance_tokens(total - charged)
      {true, partial, nil}
    else
      none = flag_partial(note, rows, chunks, content_key, plan, MapSet.new(), costs)
      {true, none, nil}
    end
  end

  # A retry of a partial pass: the retained vectors (full plan order, `<<>>`
  # for a deferred chunk) say which chunks it embedded. Already paid for, so
  # no reservation and no embed.
  defp partial_from_retained(note, rows, chunks, content_key, plan, retained) do
    fit =
      plan
      |> sent_entry_indexes()
      |> Enum.zip(retained)
      |> Enum.reject(fn {_i, vector} -> vector == <<>> end)
      |> MapSet.new(&elem(&1, 0))

    {true, flag_partial(note, rows, chunks, content_key, plan, fit, text_charges(plan, rows)),
     Enum.reject(retained, &(&1 == <<>>))}
  end

  # `plan`'s sent texts outside `fit` are re-planned sparse-only (`chunks` and
  # `plan.entries` are 1:1, in order).
  defp flag_partial(note, rows, chunks, content_key, plan, fit, costs) do
    sent = sent_entry_indexes(plan)
    deferred = for {i, cost} <- Enum.zip(sent, costs), not MapSet.member?(fit, i), do: {i, cost}
    skip = MapSet.new(deferred, &elem(&1, 0))

    chunks
    |> Enum.with_index()
    |> Enum.map(fn {chunk, i} ->
      if MapSet.member?(skip, i), do: Map.put(chunk, :sparse_only, true), else: chunk
    end)
    |> plan_chunks(rows, content_key, true, note)
    |> Map.merge(%{
      partial?: deferred != [],
      deferred_tokens: deferred |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
      next_deferred_tokens:
        case deferred do
          [{_i, cost} | _] -> cost
          [] -> nil
        end,
      retain_texts: embed_texts(plan),
      retain_mask: Enum.map(sent, &MapSet.member?(fit, &1))
    })
  end

  # Indexes into `plan.entries` of the chunks `embed_texts/1` sends, in order.
  defp sent_entry_indexes(plan) do
    for {{:embed, chunk}, i} <- Enum.with_index(plan.entries),
        sent?(chunk, plan.dense?),
        do: i
  end

  # The tokens each sent text charges the user, in `embed_texts/1` order: its
  # changed bytes; a vector cache hit charges nothing.
  defp text_charges(plan, rows) do
    bytes = changed_bytes_per_text(plan, rows)

    Enum.zip_with(bytes, cache_hits(plan), fn b, hit ->
      if hit, do: 0, else: UsageMeters.estimate_tokens(b)
    end)
  end

  # Per sent text, in `embed_texts/1` order: whether the vector cache holds
  # it (all false without the cache).
  defp cache_hits(%{cache: %{keys: keys, hits: hits}}),
    do: Enum.map(keys, &Map.has_key?(hits, &1))

  defp cache_hits(plan), do: Enum.map(sent_entry_indexes(plan), fn _ -> false end)

  # What `retain/1` holds for a pass: the vectors under the key its retry will
  # look up. A partial pass is keyed by the full plan, `<<>>` marking each
  # deferred chunk.
  defp retention(_note, _plan, [], _vectors), do: nil

  defp retention(note, %{retain_mask: mask, retain_texts: full}, _texts, vectors) do
    {spread, []} =
      Enum.map_reduce(mask, vectors, fn
        true, [v | rest] -> {v, rest}
        false, rest -> {<<>>, rest}
      end)

    {retained_key(note, full), spread}
  end

  defp retention(note, _plan, texts, vectors), do: {retained_key(note, texts), vectors}

  defp retained_or_embed(nil, dense?, plan, texts, opts),
    do: embed_or_release(dense?, plan, texts, opts)

  defp retained_or_embed(vectors, _dense?, _plan, _texts, _opts), do: {:ok, vectors}

  # ---------------------------------------------------------------------------
  # v5 rebuild of one note (chunker v5 Task 16.3)
  # ---------------------------------------------------------------------------

  # Every point is written fresh (a UUIDv5 id, the v5 payload): nothing is
  # reused in place, and every old id is deleted after the new rows commit
  # (`write_first`). Each dense vector comes from, in order: the old point
  # with the same fingerprint (the old `chunks.context_hmac`); the vector
  # cache; the normalized mean of a capped group's members' old points, when
  # every member has one (C13); else Voyage. Sparse vectors are local.
  defp rebuild_sources(note, dense?, %{rebuild: {rows, chunks}} = plan, _retained, ck, opts) do
    old = for {hmac, id, _tokens, _members, _sum, _absent} <- rows, id != nil, do: {hmac, id}
    by_member = for {hmac, id} <- old, hmac != nil, into: %{}, do: {short_hmac(hmac), id}
    sources = Enum.map(plan.entries, &old_sources(&1, dense?, by_member))

    with {:ok, found} <- old_dense(Enum.uniq(List.flatten(sources)), dense?) do
      plan =
        plan
        |> Map.delete(:rebuild)
        |> Map.merge(%{
          entries: Enum.zip_with(plan.entries, sources, &fresh_entry(&1, &2, found)),
          reused_point_ids: [],
          stale_point_ids: Enum.map(old, &elem(&1, 1)),
          rebuild?: true
        })

      if dense?,
        do: priced_rebuild(note, rows, chunks, ck, plan, opts),
        else: {:ok, false, plan, nil}
    end
  end

  defp rebuild_sources(_note, dense?, plan, retained, _ck, _opts),
    do: {:ok, dense?, plan, retained}

  # Priced like any pass (the reservation is maintenance for a dense note),
  # over only what is left to send. A refusal (a Free note parked on its
  # bucket, #2197) keeps every vector it sourced: only the chunks it would
  # send are re-planned keyword-only, the rebuild runs again over that (now
  # sending nothing), and the deferred tokens are its park's need. It used
  # to re-plan the whole note sparse, which deleted the dense vectors the
  # rebuild had just copied for free.
  defp priced_rebuild(note, rows, chunks, ck, plan, opts) do
    # No transaction around it: pricing is O(note) CPU (#2532), and its DB
    # steps (cache lookup, reservation) scope themselves.
    case price(note, rows, chunks, ck, plan, opts) do
      {false, {:refused, priced}, nil} ->
        # A vector cache hit costs nothing and stays dense; every other
        # sent text waits, so the re-run sends Voyage nothing.
        deferred =
          for {i, cost, false} <-
                Enum.zip([
                  sent_entry_indexes(priced),
                  text_charges(priced, rows),
                  cache_hits(priced)
                ]),
              do: {i, cost}

        costs = Enum.map(deferred, &elem(&1, 1))
        skip = MapSet.new(deferred, &elem(&1, 0))

        kept =
          chunks
          |> Enum.with_index()
          |> Enum.map(fn {c, i} ->
            if MapSet.member?(skip, i), do: Map.put(c, :sparse_only, true), else: c
          end)

        replan = kept |> plan_chunks(rows, ck, true, note) |> Map.put(:rebuild, {rows, kept})

        with {:ok, dense?, plan, retained} <- rebuild_sources(note, true, replan, nil, ck, opts) do
          {:ok, dense?,
           Map.merge(plan, %{
             partial?: deferred != [],
             deferred_tokens: Enum.sum(costs),
             next_deferred_tokens: List.first(costs)
           }), retained}
        end

      {dense?, plan, retained} ->
        {:ok, dense?, plan, retained}
    end
  end

  # The old point ids a planned entry's dense vector can come from.
  defp old_sources({:reuse, chunk, id, _tokens}, dense?, _by_member),
    do: if(dense_chunk?(chunk, dense?), do: [id], else: [])

  defp old_sources({:embed, %{merged: true, member_hmacs: _} = chunk}, dense?, by_member) do
    ids = member_lookup(chunk, by_member)
    if dense_chunk?(chunk, dense?) and nil not in ids, do: ids, else: []
  end

  defp old_sources(_entry, _dense?, _by_member), do: []

  defp old_dense([], _dense?), do: {:ok, %{}}
  defp old_dense(_ids, false), do: {:ok, %{}}

  # Paged like an upsert, so a response stays a few MB of vectors.
  defp old_dense(ids, true) do
    ids
    |> Enum.chunk_every(Qdrant.max_write_batch())
    |> Enum.reduce_while({:ok, %{}}, fn page, {:ok, acc} ->
      case Qdrant.retrieve(collection(), page, with_vector: true) do
        {:ok, points} ->
          {:cont,
           {:ok, for(%{qdrant_id: id, vector: [_ | _] = d} <- points, into: acc, do: {id, d})}}

        other ->
          {:halt, other}
      end
    end)
  end

  defp fresh_entry({:reuse, chunk, _id, _tokens}, ids, found),
    do: fresh_entry({:embed, chunk}, ids, found)

  defp fresh_entry({:embed, chunk}, [], _found), do: {:embed, chunk}

  defp fresh_entry({:embed, chunk}, ids, found) do
    vectors = Enum.map(ids, &Map.get(found, &1))

    vector =
      case vectors do
        [single] -> single
        _ -> if nil not in vectors, do: unit_mean(vectors)
      end

    if vector, do: {:embed, Map.put(chunk, :vector, pack_vector(vector))}, else: {:embed, chunk}
  end

  # ponytail: Elixir floats over a group's members (a few to a few hundred
  # 1024-dim vectors); move to a NIF if it shows in a rebuild profile.
  defp unit_mean(vectors) do
    sum = Enum.zip_with(vectors, &Enum.sum/1)
    norm = :math.sqrt(Enum.reduce(sum, 0.0, &(&1 * &1 + &2)))
    if norm > 0, do: Enum.map(sum, &(&1 / norm))
  end

  # A rebuild pays Voyage at most once per note until its index commits
  # (`notes.rebuild_paid_at`, cleared by `clear_rebuild_paid/1`). A retry
  # whose vectors were retained or cached sends nothing and is not checked.
  defp paid_once(note, retained, dense?, %{rebuild?: true} = plan, texts, opts) do
    to_send = if match?(%{cache: _}, plan), do: plan.cache.send, else: texts
    sends? = dense? and is_nil(retained) and to_send != []

    cond do
      not sends? ->
        retained_or_embed(retained, dense?, plan, texts, opts)

      Map.get(note, :rebuild_paid_at) != nil ->
        Rebuild.park_double_pay(note)

      true ->
        with {:ok, _vectors} = ok <- retained_or_embed(retained, dense?, plan, texts, opts) do
          {:ok, _} =
            Repo.with_tenant(note.user_id, fn ->
              IndexState.update_all(from(n in Note, where: n.kind == "note" and n.id == ^note.id),
                set: [rebuild_paid_at: DateTime.utc_now()]
              )
            end)

          ok
        end
    end
  end

  defp paid_once(_note, retained, dense?, plan, texts, opts),
    do: retained_or_embed(retained, dense?, plan, texts, opts)

  # ponytail: node-local, 30 min TTL, byte-capped (RetainedVectors). A retry on
  # another node, after the TTL, or after a cap eviction re-pays Voyage for that
  # note. Oban's default backoff puts all five attempts inside the TTL. Persist
  # them (chunks table) if failures get common.
  # Over iodata, length-prefixed: `term_to_binary` built a copy of every
  # text (30 MB at 30 MB) just to hash it.
  defp retained_key(note, texts) do
    lengths = Enum.map(texts, &[Integer.to_string(IO.iodata_length(&1)), ":", &1])
    {note.id, :crypto.hash(:sha256, [to_string(pass_model()), "\n" | lengths])}
  end

  defp retained(_note, []), do: :miss
  defp retained(note, texts), do: RetainedVectors.get(retained_key(note, texts))

  defp retain(nil), do: :ok
  defp retain({key, vectors}), do: RetainedVectors.put(key, vectors)

  defp forget_retained(nil), do: :ok
  defp forget_retained({key, _vectors}), do: RetainedVectors.forget(key)

  # Estimated tokens of the embed entries' chunks, or of a merged one's
  # members, whose fingerprint (leading 16 hex chars) the stored rows do
  # not hold, as a point's own or among a merged point's members.
  defp changed_tokens(plan, rows),
    do: plan |> changed_bytes_per_text(rows) |> Enum.sum() |> UsageMeters.estimate_tokens()

  # The changed bytes of each dense text, in `embed_texts/1` order: what the
  # user is charged for when that text is sent. Only what Voyage is sent
  # counts, so a keyword-only chunk or group has no entry.
  defp changed_bytes_per_text(plan, rows) do
    known = Map.new(known_hmacs(rows), &{&1, true})
    new? = &(not Map.has_key?(known, &1))

    for {:embed, chunk} <- plan.entries,
        sent?(chunk, plan.dense?),
        do: chunk |> changed_bytes(new?, known) |> Enum.sum()
  end

  # Every short fingerprint the stored rows hold, a point's own or a merged
  # point's members'.
  defp known_hmacs(rows),
    do:
      MapSet.new(
        for {hmac, _point_id, _tokens, members, _sum, _absent} <- rows,
            h <- [hmac && short_hmac(hmac) | members || []],
            h != nil,
            do: h
      )

  # A member known under a higher-tier fingerprint is not new either.
  defp changed_bytes(%{merged: true, member_bytes: bytes} = chunk, _new?, known),
    do: for({b, nil} <- Enum.zip(bytes, member_lookup(chunk, known)), do: b)

  defp changed_bytes(chunk, new?, _known),
    do: if(new?.(short_hmac(chunk.context_hmac)), do: [byte_size(chunk.embed_text)], else: [])

  defp short_hmac(hmac), do: binary_part(hmac, 0, min(16, byte_size(hmac)))

  defp maintenance_tokens(0), do: :ok

  defp maintenance_tokens(tokens),
    do: :telemetry.execute([:engram, :embed, :maintenance], %{tokens: tokens}, %{})

  # Anything but a successful embed gives its reservation back, exactly once:
  # an `{:error, _}`, a raise, a throw or an exit. The `catch` re-raises with
  # the original stacktrace, so callers see the same failure. A failure AFTER
  # the embed (the Qdrant commit) keeps the charge: Voyage billed those tokens.
  #
  # Not covered: a hard node kill (or a brutal kill of the job process, e.g. an
  # Oban timeout) between the reservation and the embed returning — no code
  # runs, so that pass's tokens stay charged. Accepted: rare, and bounded to one
  # note's worth of tokens per kill.
  # `{bytes, user_bytes}` of the dense texts this pass has sent Voyage so far
  # (`embed_misses/1`), the second being the user-chargeable part.
  # Process-scoped so the release can read it after a raise as well as after
  # an `{:error, _}`. Always `{0, 0}` without the cache.
  @paid_bytes_key {__MODULE__, :vector_cache_paid_bytes}

  defp embed_or_release(false, _plan, texts, _opts), do: maybe_embed(false, texts)

  defp embed_or_release(true, plan, texts, opts) do
    {charged, maintenance} = Map.get(plan, :charge, {0, 0})

    # Gives back only what Voyage was NOT sent. With the vector cache, the
    # batches that returned before the failure were paid and cached: the
    # retry finds them as hits and reserves nothing for them, so they stay
    # charged here, exactly once. The user keeps the charge for the changed
    # bytes those batches carried, never for our maintenance texts in them.
    # A batch whose cache write was skipped (rotation, deleted note) still
    # stays charged: Voyage was paid for it, and its retry pays again.
    release = fn ->
      {paid_bytes, paid_user_bytes} = Process.get(@paid_bytes_key, {0, 0})
      paid = UsageMeters.estimate_tokens(paid_bytes)
      keep_charged = min(charged, UsageMeters.estimate_tokens(paid_user_bytes))
      keep_maintenance = min(maintenance, max(paid - keep_charged, 0))
      refund = charged - keep_charged

      if refund > 0, do: Keyword.get(opts, :release_tokens, fn _tokens -> :ok end).(refund)
      maintenance_tokens(-(maintenance - keep_maintenance))
    end

    Process.put(@paid_bytes_key, {0, 0})

    result =
      try do
        embed_dense(plan, texts, opts)
      catch
        kind, reason ->
          release.()
          Process.delete(@paid_bytes_key)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    # `:embed_continues` embedded (and cached) exactly what it reserved.
    with {:error, reason} when reason != :embed_continues <- result, do: release.()
    Process.delete(@paid_bytes_key)
    result
  end

  # ---------------------------------------------------------------------------
  # Vector cache (chunker v5 Task 12, `Engram.Indexing.VectorCache`)
  # ---------------------------------------------------------------------------

  # A sparse-only pass (`dense: false`) embeds nothing: `opts` unchanged.
  defp with_vector_cache(user, note, dek, content_key, dims, opts) do
    if Keyword.get(opts, :dense, true) do
      cache = %{
        user_id: note.user_id,
        note_id: note.id,
        dek: dek,
        dek_version: user.dek_version || 1,
        content_key: content_key,
        key_opts: [model: pass_model(), dims: dims, dtype: "float", input_type: "document"]
      }

      # A higher-tier model's cached vector is as good (`reuse_models/0`).
      cache =
        Map.put(
          cache,
          :reuse_key_opts,
          Enum.map(reuse_models(), &Keyword.put(cache.key_opts, :model, &1))
        )

      {:ok, Keyword.put(opts, :vector_cache, cache)}
    else
      {:ok, opts}
    end
  end

  # ONE lookup (`VectorCache.get_many/3`, batched) for every dense text of
  # the pass. Misses are deduplicated by
  # key (a note repeating a section embeds it once) and taken in note order up
  # to the pass byte budget; any left over make the pass `:continues`.
  defp with_cache_lookup(plan, _texts, nil, _user_bytes), do: plan

  # `user_bytes`: each text's chargeable bytes (cap on), or nil for
  # "all of it" (cap off: the user pays for everything sent).
  defp with_cache_lookup(plan, texts, cache, user_bytes) do
    user_bytes = user_bytes || Enum.map(texts, &IO.iodata_length/1)

    # Every text's digest under the pass model and each higher-tier one, in
    # one batched NIF call: the text is normalized once, not once per model.
    {pairs, alt_digests} =
      [
        VectorCache.digests_many(texts, [cache.key_opts | Map.get(cache, :reuse_key_opts, [])]),
        texts,
        user_bytes
      ]
      |> Enum.zip_with(fn [[digest | alts], text, ub] ->
        {{VectorCache.key_for_digest(cache.content_key, digest), digest, text, ub}, alts}
      end)
      |> Enum.unzip()

    keys = Enum.map(pairs, &elem(&1, 0))

    hits =
      cache.user_id
      |> VectorCache.get_many(cache.dek, keys)
      |> with_higher_tier_hits(pairs, alt_digests, cache)

    budget = max_pass_embed_bytes()

    # A text repeated in the note is sent once and charged once, at the
    # largest share any of its copies carries.
    {send, deferred?, bytes} =
      pairs
      |> Enum.reject(fn {key, _d, _t, _ub} -> Map.has_key?(hits, key) end)
      |> Enum.group_by(&elem(&1, 0))
      |> then(fn groups ->
        pairs
        |> Enum.map(&elem(&1, 0))
        |> Enum.uniq()
        |> Enum.flat_map(fn key ->
          case groups do
            %{^key => [{k, d, t, _} | _] = copies} ->
              [{k, d, t, copies |> Enum.map(&elem(&1, 3)) |> Enum.max()}]

            _hit ->
              []
          end
        end)
      end)
      |> Enum.reduce({[], false, 0}, fn {_k, _d, text, _ub} = miss, {acc, deferred?, used} ->
        size = IO.iodata_length(text)

        if acc != [] and used + size > budget,
          do: {acc, true, used},
          else: {[miss | acc], deferred?, used + size}
      end)

    send = Enum.reverse(send)

    Map.merge(plan, %{
      cache:
        Map.merge(cache, %{
          keys: keys,
          hits: hits,
          send: send,
          continues: deferred?
        }),
      embed_bytes: bytes,
      charge_bytes: send |> Enum.map(&elem(&1, 3)) |> Enum.sum()
    })
  end

  # Misses under the pass model, looked up under each higher-tier model and
  # filed under the pass-model key. Hits are never re-written, so the cache
  # keeps every vector under the model that made it.
  # `alt_digests`: per text, its digest under each `reuse_key_opts` model.
  defp with_higher_tier_hits(hits, pairs, alt_digests, cache) do
    alt_digests
    |> Enum.zip_with(& &1)
    |> Enum.reduce(hits, fn digests, acc ->
      wanted =
        for {{key, _digest, _text, _ub}, alt} <- Enum.zip(pairs, digests),
            not Map.has_key?(acc, key),
            do: {key, VectorCache.key_for_digest(cache.content_key, alt)}

      found = VectorCache.get_many(cache.user_id, cache.dek, Enum.map(wanted, &elem(&1, 1)))

      Enum.reduce(wanted, acc, fn {key, alt}, a ->
        case found do
          %{^alt => vector} -> Map.put(a, key, vector)
          _ -> a
        end
      end)
    end)
  end

  defp embed_dense(%{cache: cache}, _texts, opts) do
    with {:ok, fresh} <- embed_misses(cache, opts) do
      if cache.continues,
        do: {:error, :embed_continues},
        else: {:ok, Enum.map(cache.keys, &(Map.get(cache.hits, &1) || Map.fetch!(fresh, &1)))}
    end
  end

  defp embed_dense(_plan, texts, opts), do: embed_for_indexing(texts, opts)

  # Each Voyage batch is cached the moment it returns, before Qdrant or the
  # chunk rows: a 429 on batch 3, a crash before commit or a retry on another
  # node pays only for the batches not yet cached.
  defp embed_misses(cache, opts) do
    cache.send
    |> batch_texts(fn {_key, _digest, text, _ub} -> IO.iodata_length(text) end)
    |> Enum.reduce_while({:ok, %{}}, fn batch, {:ok, acc} ->
      with {:ok, vectors} <- do_embed_batch(Enum.map(batch, &elem(&1, 2)), opts),
           :ok <- same_count(vectors, batch) do
        entries =
          Enum.zip_with(batch, vectors, fn {key, digest, _text, _ub}, v ->
            {key, digest, pack_vector(v)}
          end)

        :ok =
          VectorCache.put_many(
            cache.user_id,
            cache.note_id,
            cache.dek,
            entries,
            cache.dek_version
          )

        {paid, paid_user} = Process.get(@paid_bytes_key, {0, 0})

        sent =
          batch |> Enum.map(fn {_k, _d, text, _ub} -> IO.iodata_length(text) end) |> Enum.sum()

        user = batch |> Enum.map(&elem(&1, 3)) |> Enum.sum()
        Process.put(@paid_bytes_key, {paid + sent, paid_user + user})
        {:cont, {:ok, Enum.into(entries, acc, fn {key, _digest, v} -> {key, v} end)}}
      else
        other -> {:halt, other}
      end
    end)
  end

  defp same_count(vectors, batch) when length(vectors) == length(batch), do: :ok

  defp same_count(vectors, batch),
    do: {:error, {:embed_count_mismatch, length(vectors), length(batch)}}

  defp text_bytes(texts), do: texts |> Enum.map(&IO.iodata_length/1) |> Enum.sum()

  # `false` yields a nil vector per chunk. Kept as an explicit list (not a bare
  # nil) so build_prepared/8 can zip chunks with vectors either way.
  defp maybe_embed(false, texts), do: {:ok, Enum.map(texts, fn _ -> nil end)}

  # A dense vector is held as packed float32 between the embed call and the
  # Qdrant upsert, not as the embedder's float list. As a list each element
  # costs a cons cell plus a boxed float (~32 bytes on the process heap); packed
  # it is 4 bytes in an off-heap binary. The whole note's vectors live until
  # commit, so for a 2,000-chunk note that is ~65 MB of heap versus ~8 MB
  # off-heap (prod worker OOM, 2026-10-03). Lossless: Voyage's floats ARE
  # float32. Unpacked one upsert batch at a time in `upsert_points_batched/1`.
  # An embedder may already return packed float32 (Voyage does, for indexing).
  defp pack_vector(packed) when is_binary(packed), do: packed
  defp pack_vector(vector), do: Engram.Native.pack_f32(vector)

  defp embed_for_indexing(texts, opts) do
    n = length(texts)

    texts
    |> batch_texts()
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      case do_embed_batch(batch, opts) do
        {:ok, vectors} ->
          :ok = collect_garbage(n)
          {:cont, {:ok, [Enum.map(vectors, &pack_vector/1) | acc]}}

        other ->
          {:halt, other}
      end
    end)
    |> case do
      {:ok, reversed_batches} ->
        {:ok, reversed_batches |> Enum.reverse() |> Enum.concat()}

      other ->
        other
    end
  end

  # Close a batch on whichever ceiling comes first, count or bytes. A single
  # text wider than the byte budget still goes out alone rather than looping,
  # because dropping it would silently unindex the content.
  #
  # That escape hatch is a REAL hole, not a formality, and the only thing
  # closing it is `Markdown.enforce_size_cap/1` bounding `context_text` to
  # ~2.5KB. An earlier version of this comment claimed "the chunker caps it long
  # before here" while the chunker capped only `text` — so a 200KB heading
  # prefix rode straight past this ceiling, one oversized batch per chunk. If
  # that cap ever loosens, this line stops being a safety valve and becomes the
  # bypass.
  defp batch_texts(texts, size_of \\ &IO.iodata_length/1) do
    Enum.chunk_while(
      texts,
      {[], 0, 0},
      fn text, {batch, count, bytes} ->
        size = size_of.(text)

        if batch != [] and
             (count + 1 > @embed_batch_size or bytes + size > @embed_batch_bytes) do
          {:cont, Enum.reverse(batch), {[text], 1, size}}
        else
          {:cont, {[text | batch], count + 1, bytes + size}}
        end
      end,
      fn
        {[], _count, _bytes} -> {:cont, {[], 0, 0}}
        {batch, _count, _bytes} -> {:cont, Enum.reverse(batch), {[], 0, 0}}
      end
    )
  end

  # A merged input is iodata until its batch goes out. `:embed_purpose`
  # (`:maintenance` for a RebuildStaleNote pass) picks the embedder's request
  # defaults; with neither it nor a doc model the call is the bare one.
  defp do_embed_batch(texts, opts) do
    texts = Enum.map(texts, &IO.iodata_to_binary/1)

    case Enum.reject(
           [
             model: if(Process.get(@pass_model_key), do: pass_model(), else: doc_embed_model()),
             purpose: opts[:embed_purpose]
           ],
           &is_nil(elem(&1, 1))
         ) do
      [] -> embedder().embed_texts(texts)
      embed_opts -> embedder().embed_texts(texts, embed_opts)
    end
  end

  # Decides, per chunk, whether it can keep the point it already has (#1592).
  #
  # The fingerprint is over `context_text` ("title > heading\n\ntext", the
  # keyword input) and `embed_text` (the dense input), NOT the bare chunk
  # text. Neither holds the path since R3c, so a rename or a move keeps every
  # fingerprint. That distinction is the whole correctness argument: an equal pair
  # means the dense vector, the sparse vector, `token_count`, and all three
  # encrypted payload fields (`text`, `title`, `heading_path`, all of which are
  # inside it) are reusable verbatim. Hashing the bare text instead would
  # preserve a vector built under a stale title or folder.
  #
  # `position` and the char offsets are deliberately NOT in the hash. Inserting
  # a paragraph shifts every later chunk's offsets while leaving its text
  # identical, and that is exactly the case reuse exists to catch.
  #
  # Matched by multiplicity, not by set membership: a note with two identical
  # sections has two rows under one hmac and must consume one point each, or
  # the second chunk silently adopts the first one's point.
  #
  # A chunk with no match under the pass model's fingerprint may keep a point
  # made by a higher-tier model (`reuse_models/0`): its `context_hmac` then
  # names THAT model, so the row stays truthful about the vector it holds.
  # Last, a point indexed before R3c may match the chunk's pre-R3c inputs
  # (`legacy_reuse/6`). `note` is decrypted: the source of `chunks`.
  defp plan_chunks(chunks, rows, content_key, dense?, note) do
    alts =
      reuse_models()
      |> Enum.map(&plan_fingerprints(content_key, chunks, dense?, &1))
      |> transpose(length(chunks))

    chunks =
      Enum.zip_with(chunks, plan_fingerprints(content_key, chunks, dense?), fn chunk, hmac ->
        Map.put(chunk, :context_hmac, hmac)
      end)
      |> with_member_hmacs(content_key, dense?)
      |> Enum.map(&drop_members/1)

    existing =
      for {hmac, point_id, tokens, _members, _sum, _absent} <- rows,
          point_id != nil,
          do: {hmac, point_id, tokens}

    absent = for {_h, id, _t, _m, _s, true} <- rows, into: MapSet.new(), do: id
    unusable = unusable_absent(absent, existing, chunks, dense?)

    # A nil hmac is a row written before the column existed, or one whose key
    # a DEK rotation invalidated. It names a real point that still has to be
    # cleaned up, so it stays in `existing` — it just can never be matched.
    by_hmac =
      existing
      |> Enum.reject(fn {hmac, point_id, _tokens} -> is_nil(hmac) or point_id in unusable end)
      |> Enum.group_by(
        fn {hmac, _point_id, _tokens} -> hmac end,
        fn {_hmac, point_id, tokens} -> {point_id, tokens} end
      )

    models = [nil | reuse_models()]

    {entries, left} =
      Enum.map_reduce(Enum.zip(chunks, alts), by_hmac, fn {chunk, others}, acc ->
        candidates = Enum.zip([chunk.context_hmac | others], models)

        case Enum.find(candidates, fn {hmac, _} -> match?([_ | _], Map.get(acc, hmac)) end) do
          nil -> {{:embed, chunk}, acc}
          {hmac, model} -> reuse_row(chunk, acc, hmac, hmac, model)
        end
      end)

    sums =
      for {_hmac, id, _tokens, _members, sum, _absent} <- rows,
          id != nil,
          into: %{},
          do: {id, sum}

    {entries, legacy} =
      legacy_reuse(entries, alts, {left, sums}, note, content_key, dense?)

    reused = for {:reuse, _chunk, point_id, _tokens} <- entries, do: point_id

    %{
      entries: entries,
      dense?: dense?,
      reused_point_ids: reused,
      absent_point_ids: Enum.filter(reused, &(&1 in absent)),
      legacy_reused: legacy,
      refeed?: legacy > 0 or maybe_covered?(rows),
      retitled: retitled_chunks(entries, rows, reused, content_key, note, dense?),
      stale_point_ids: Enum.map(existing, fn {_h, id, _t} -> id end) -- reused
    }
  end

  # The rows of `absent` (`no_point`: Qdrant holds nothing for them) that no
  # chunk may take. A keyword-only chunk may while such points are left out: it
  # needs none. Once they are written again it gets its point back, which costs
  # no embedding. A dense chunk never may: there is no vector to keep.
  defp unusable_absent(absent, existing, chunks, dense?) do
    if MapSet.size(absent) == 0 or not EmptyPoints.skip?() do
      absent
    else
      keyword_only =
        for c <- chunks, not dense_chunk?(c, dense?), into: MapSet.new(), do: c.context_hmac

      for {hmac, id, _tokens} <- existing,
          id in absent and hmac not in keyword_only,
          into: MapSet.new(),
          do: id
    end
  end

  # Whether a bulk load may have fed one of `rows` text other than its own
  # (`cover_rows/3`): only a row it could not tie to a chunk, so one of a note
  # with a row missing its checksum (or, in `plan_chunks/5`, matched by pre-R3c
  # inputs). A covered row reads as one without: the bulk load marked it
  # (`ChunkRows.mark_covered!/3`). The reused points are then fed again. Once
  # per note: this pass writes every row's checksum and today's fingerprint. Not by the chunker
  # stamp: checksums came with chunker 5, so a row an older one cut has none,
  # and while a rebuild is `on` a pass keeps an old stamp (`Rebuild.pass_stamp/3`),
  # which would feed the whole note on every edit.
  defp maybe_covered?(rows),
    do:
      Enum.any?(rows, fn {_hmac, id, _tokens, _members, sum, _absent} ->
        id != nil and sum == nil
      end)

  # The chunks this pass re-embeds ONLY because their title or heading prefix
  # moved (Engram#2655, by design): the text is the text a stored row was
  # built from, the fingerprint is not. Rename-attributed spend, counted by
  # `emit_rename_embed/1`.
  #
  # Only against dense-held rows: when the note's last dense pass is its last
  # pass (`embed_hash == dense_indexed_hash`). A typed burst's later keyword
  # passes read keyword-only rows, whose text always matches, so counting
  # there would charge the burst once per save and a dense backfill once more.
  # The first pass of a burst (or an immediate agent write) sees the dense
  # rows and counts the change once. Merged groups are skipped: their text
  # is the members' join, which a row's checksum cannot attribute.
  #
  # Only when the title is the one input that can have moved
  # (`rename_comparable?/2`): a fingerprint also moves with the pass model,
  # the chunker, or a keyword-only (floor) pass, and none of those is a
  # rename. Without the guard a model or chunker migration reported every
  # unchanged chunk of the corpus as rename spend.
  defp retitled_chunks(entries, rows, reused, content_key, note, dense?) do
    if rename_comparable?(note, dense?),
      do: retitled_chunks(entries, rows, reused, content_key),
      else: []
  end

  defp rename_comparable?(%{embed_hash: hash, dense_indexed_hash: hash} = note, true)
       when is_binary(hash) do
    {chunker, _keyword} = Rebuild.target_versions()

    Map.get(note, :embed_model) in [pass_model() | reuse_models()] and
      not Rebuild.behind?(Map.get(note, :chunker_version), chunker)
  end

  defp rename_comparable?(_note, _dense?), do: false

  defp retitled_chunks(entries, rows, reused, content_key) do
    taken = MapSet.new(reused)

    stale_sums =
      for {_hmac, id, _tokens, _members, sum, _absent} <- rows,
          id != nil,
          sum != nil,
          not MapSet.member?(taken, id),
          into: MapSet.new(),
          do: sum

    if MapSet.size(stale_sums) == 0 do
      []
    else
      for {:embed, chunk} <- entries,
          Markdown.dense_kind?(chunk.kind),
          not Map.get(chunk, :merged, false),
          MapSet.member?(stale_sums, text_sum(content_key, chunk.text)),
          do: chunk
    end
  end

  # Takes one of the rows stored under `stored` for `chunk`, which writes
  # `hmac` (the stored fingerprint itself, or its R3c successor): a reuse
  # entry and the rows left. `model`: the higher-tier model the point's
  # vector is from, nil for the pass model.
  defp reuse_row(chunk, rows, stored, hmac, model) do
    [{point_id, tokens} | rest] = Map.fetch!(rows, stored)
    chunk = if model, do: Map.put(chunk, :vector_model, model), else: chunk
    {{:reuse, %{chunk | context_hmac: hmac}, point_id, tokens}, Map.put(rows, stored, rest)}
  end

  # R3c expand: a point indexed before R3c is fingerprinted under the old
  # inputs (the folder, the file-name title, aliases in every prefix), so
  # every chunk of an unrenamed note misses above, and R3c alone would
  # re-embed the fleet on its next edits. Each chunk still unmatched tries
  # its `legacy_twins/2` fingerprints (under each model, as above) against
  # the rows still unmatched; a hit keeps the point, 0 Voyage and 0 Qdrant,
  # and writes the chunk's NEW fingerprint, so the note is rename-free from
  # this pass on. The twin is built at the note's CURRENT path: a note
  # renamed before R3c and not edited since misses and re-embeds once.
  #
  # Lazy: only when a chunk is left unmatched while stored rows are left
  # over, so a re-index with nothing changed pays no legacy parse. Not
  # "only when nothing matched": some chunks have the same fingerprint in
  # both modes (a heading path long enough that the 512 B prefix already
  # cut the folder), so a legacy note can match a few chunks and still
  # need the candidate for the rest. ponytail: an edit pays one extra
  # chunk call (the same order as the pass's own parse) until the
  # contract, which deletes this and `Markdown.parse/3`'s `:legacy` once
  # `outcome="legacy"` of `[:engram, :indexing, :chunks]` reads 0 for 30
  # days.
  #
  # Gated on the text checksums too (`legacy_possible?/4`): a twin keeps
  # its chunk's text, so a legacy row can only be one whose point was built
  # from the text of a chunk still unmatched. An edit of a migrated note
  # leaves over only the rows of the text it replaced, and pays no second
  # parse (prod: ~0.2% of chunks came out legacy, the parse ran on most edits).
  defp legacy_reuse(entries, alts, {left, sums}, note, content_key, dense?) do
    missed = for {{:embed, _chunk}, i} <- Enum.with_index(entries), do: i

    if missed == [] or Enum.all?(left, &(elem(&1, 1) == [])) or
         not legacy_possible?(entries, missed, {left, sums}, content_key) do
      {entries, 0}
    else
      twins =
        entries |> Enum.map(&entry_chunk/1) |> legacy_twins(note) |> List.to_tuple()

      alts = List.to_tuple(alts)
      chunks = List.to_tuple(entries)

      tried =
        for i <- missed,
            twin = elem(twins, i),
            twin != nil,
            do: {i, twin, [entry_chunk(elem(chunks, i)).context_hmac | elem(alts, i)]}

      models = [nil | reuse_models()]
      twin_list = Enum.map(tried, &elem(&1, 1))

      olds =
        models
        |> Enum.map(&plan_fingerprints(content_key, twin_list, dense?, &1))
        |> transpose(length(tried))

      pairs =
        Map.new(Enum.zip(tried, olds), fn {{i, _twin, news}, olds} ->
          {i, Enum.zip([olds, news, models])}
        end)

      {entries, {_left, hits}} =
        entries
        |> Enum.with_index()
        |> Enum.map_reduce({left, 0}, fn {entry, i}, {acc, hits} ->
          with {:embed, chunk} <- entry,
               {:ok, cands} <- Map.fetch(pairs, i),
               {old, new, model} <-
                 Enum.find(cands, fn {old, _, _} -> match?([_ | _], Map.get(acc, old)) end) do
            {reused, acc} = reuse_row(chunk, acc, old, new, model)
            {reused, {acc, hits + 1}}
          else
            _ -> {entry, {acc, hits}}
          end
        end)

      {entries, hits}
    end
  end

  # Whether any unmatched chunk could pair with a row left over through its
  # legacy twin. A plain twin has the chunk's own text (`twin_of/2`), and a
  # row's `slice_sum` is `text_sum/2` of the text its point was built from,
  # so a plain chunk whose text no leftover row was built from cannot match.
  # Conservative everywhere else: a merged chunk (its twin is paired by
  # members, not text), or a leftover row with no checksum (no
  # `chunk_points` row), keeps the candidate on. A checksum collision only
  # costs the parse.
  defp legacy_possible?(entries, missed, {left, sums}, content_key) do
    left_sums = for {_hmac, ids} <- left, {id, _tokens} <- ids, do: Map.get(sums, id)

    if nil in left_sums do
      true
    else
      left_sums = MapSet.new(left_sums)
      entries = List.to_tuple(entries)

      Enum.any?(missed, fn i ->
        {:embed, chunk} = elem(entries, i)

        Map.get(chunk, :merged, false) or
          MapSet.member?(left_sums, text_sum(content_key, chunk.text))
      end)
    end
  end

  # Per chunk, its twin with the pre-R3c inputs (`Markdown.parse/3`
  # `legacy: true`) at the note's current path, or nil: a chunk the legacy
  # plan has no counterpart for, or one whose inputs did not move (a root
  # note with an H1 and no aliases: its fingerprint is the same already).
  #
  # A merged note (the largest ones, over the per-note cap) is regrouped the
  # way `chunks` were (`grouped_like/2`): the same `g`, so a group the edit
  # left alone pairs with the legacy group its point was built from. Not by
  # the stored row count: an edit that adds or removes one group boundary
  # moves that count, no `g` gives it, and every chunk of the note missed.
  # When the grouping moved since (another cap, another size) a group
  # misses, as it would today.
  #
  # Paired in document order by span: a merged group by its offsets and
  # member count (its crumbs may differ by prefix room), a plain chunk by
  # offsets and text. The twin is the new chunk with the legacy inputs (a
  # merged one: the legacy group, keeping the new chunk's `sparse_only`).
  defp legacy_twins(chunks, note) do
    old = parse_chunks(note, legacy: true)

    old =
      if Enum.any?(chunks, &Map.get(&1, :merged, false)),
        do: grouped_like(old, chunks),
        else: old

    {twins, _left} =
      Enum.map_reduce(chunks, Enum.group_by(old, &span/1), fn chunk, by_span ->
        case Map.get(by_span, span(chunk), []) do
          [] -> {nil, by_span}
          [twin | rest] -> {twin_of(chunk, twin), Map.put(by_span, span(chunk), rest)}
        end
      end)

    twins
  end

  defp span(chunk), do: {chunk.char_start, chunk.char_end, Map.get(chunk, :merged, false)}

  # A planned group holds `member_bytes`, not its members (`drop_members/1`).
  defp twin_of(%{merged: true} = chunk, twin) do
    if length(chunk[:members] || chunk[:member_bytes] || []) == length(twin.members),
      do: Map.put(twin, :sparse_only, Map.get(chunk, :sparse_only, false))
  end

  defp twin_of(chunk, twin) do
    if twin.text == chunk.text and
         {twin.context_text, twin.embed_text} != {chunk.context_text, chunk.embed_text},
       do: %{chunk | context_text: twin.context_text, embed_text: twin.embed_text}
  end

  # Tenant-scoped: unscoped this read is filtered to [], so reuse never
  # matches. That is not a correctness break but a cost one: every index
  # pays a full re-embed, and the prior pass's points are left orphaned in
  # Qdrant rather than being reused or replaced.
  #
  # From `chunk_points` once readers moved, with the twin agreement check
  # (`ChunkRows.note_rows/1`). Each row also carries its point's
  # `chunk_points.slice_sum` (nil when it has none), in the same read: the
  # legacy candidate's gate (`legacy_possible?/4`).
  defp indexed_rows(note) do
    {:ok, rows} = Repo.with_tenant(note.user_id, fn -> ChunkRows.note_rows(note.id) end)

    Enum.map(
      rows,
      &{&1.context_hmac, &1.point_id, &1.token_count, &1.member_hmacs, &1.slice_sum, &1.no_point}
    )
  end

  # What a point HOLDS is part of the fingerprint, not just its text (#1606).
  # A sparse-only point has no dense vector: matching it on a dense pass
  # stamped the note densely indexed with nothing behind the stamp, and a
  # sparse-only pass kept vectors it had decided not to pay for. The model is in it for
  # the same reason, since another model's vector is not reusable either.
  #
  # One NIF call for the whole note (`Engram.Native.hmac_hex_many/3`): the same
  # hex HMAC as `Crypto.hmac_content_hash/2` over `prefix <> context_text`,
  # without building each prefixed copy or hex-encoding in Elixir.
  #
  # Per chunk on a dense pass: only prose gets a dense vector, so the rest are
  # fingerprinted as the sparse-only points they become, and a chunk whose kind
  # changes never reuses a point of the other shape.
  defp plan_fingerprints(content_key, chunks, dense?, model \\ nil) do
    {dense, sparse} = Enum.split_with(chunks, &dense_chunk?(&1, dense?))

    {hmacs, {[], []}} =
      Enum.map_reduce(
        chunks,
        {fingerprints(content_key, dense, true, model), fingerprints(content_key, sparse, false)},
        fn chunk, {d, s} ->
          if dense_chunk?(chunk, dense?), do: {hd(d), {tl(d), s}}, else: {hd(s), {d, tl(s)}}
        end
      )

    hmacs
  end

  defp dense_chunk?(chunk, dense?),
    do: dense? and Markdown.dense_kind?(chunk.kind) and not Map.get(chunk, :sparse_only, false)

  # A dense chunk Voyage (or the vector cache) must supply: not one whose
  # vector a v5 rebuild already sourced from Qdrant (`rebuild_sources/6`).
  defp sent?(chunk, dense?), do: dense_chunk?(chunk, dense?) and not Map.has_key?(chunk, :vector)

  # A merged chunk's point holds a length-capped keyword vector and no
  # `avgdl` length, so it never matches an unmerged chunk with the same
  # text, or the reverse: `merged/` in front, decided per chunk. A group of
  # one is an unmerged chunk and keeps the plain fingerprint, so it reuses.
  defp fingerprints(content_key, chunks, dense?, model \\ nil) do
    prefix = fingerprint_prefix(dense?, model)
    merged? = &Map.get(&1, :merged, false)
    {merged, plain} = Enum.split_with(chunks, merged?)

    hmacs = &hmac_inputs(content_key, &1, Enum.map(&2, fn c -> {:input, c} end))

    restitch(chunks, merged?, hmacs.("merged/" <> prefix, merged), hmacs.(prefix, plain))
  end

  # Each merged chunk's members' own fingerprints (the ones they would have
  # unmerged), leading 16 hex chars: what `chunks.member_hmacs` stores. A
  # member is dense (dense prefix) when its group is and it is prose: a
  # table inside a prose group would be a keyword-only point on its own.
  #
  # `:member_hmac_alts`: per member, its fingerprints under each
  # `reuse_models/0` model, so a member's higher-tier stored vector still
  # counts. Planning only; never persisted.
  defp with_member_hmacs(chunks, content_key, dense?) do
    members =
      for %{merged: true, members: ms} = c <- chunks,
          m <- ms,
          do: {m, dense_chunk?(c, dense?) and m.kind == "prose"}

    {dense, sparse} = Enum.split_with(members, &elem(&1, 1))

    under = fn model ->
      hmacs =
        &hmac_inputs(
          content_key,
          fingerprint_prefix(&2, model),
          for({m, _} <- &1, do: {:input, m})
        )

      members
      |> restitch(&elem(&1, 1), hmacs.(dense, true), hmacs.(sparse, false))
      |> Enum.map(&short_hmac/1)
    end

    all = under.(nil)
    alts = transpose(Enum.map(reuse_models(), under), length(all))

    {chunks, {[], []}} =
      Enum.map_reduce(chunks, {all, alts}, fn
        %{merged: true, members: ms} = chunk, {left, left_alts} ->
          {mine, rest} = Enum.split(left, length(ms))
          {mine_alts, rest_alts} = Enum.split(left_alts, length(ms))

          {chunk |> Map.put(:member_hmacs, mine) |> Map.put(:member_hmac_alts, mine_alts),
           {rest, rest_alts}}

        chunk, acc ->
          {chunk, acc}
      end)

    chunks
  end

  # Lists of per-item values (one list per model) -> per item, its values.
  defp transpose([], n), do: List.duplicate([], n)
  defp transpose(lists, _n), do: Enum.zip_with(lists, & &1)

  # Per member, the first of its fingerprints (pass model, then each
  # higher-tier one) that `found` maps, or nil.
  defp member_lookup(%{member_hmacs: hmacs} = chunk, found) do
    alts = Map.get(chunk, :member_hmac_alts) || List.duplicate([], length(hmacs))

    Enum.zip_with(hmacs, alts, fn hmac, others ->
      Enum.find_value([hmac | others], &Map.get(found, &1))
    end)
  end

  # A planned merged chunk keeps only what metering reads of its members
  # (`changed_bytes/2`): holding the member chunks kept every original
  # text, context_text and embed_text alive next to the merged copies, ~3x
  # the note on the job until commit (Task 9.2).
  defp drop_members(%{members: members} = chunk) do
    chunk
    |> Map.delete(:members)
    |> Map.put(:member_bytes, Enum.map(members, &member_bytes/1))
  end

  defp drop_members(chunk), do: chunk

  # What a member adds to its group's dense input: nothing unless prose.
  defp member_bytes(%{kind: "prose", embed_text: e}), do: byte_size(e)
  defp member_bytes(_member), do: 0

  # `hmac_hex_many/3` over each chunk's `fingerprint_input/1`, 256 at a time:
  # the inputs are copies (context + embed text), so building them for a
  # whole 30 MB note at once held ~60 MB extra on the job (Task 9.2).
  @hmac_slice 256

  defp hmac_inputs(key, prefix, inputs) do
    inputs
    |> Enum.chunk_every(@hmac_slice)
    |> Enum.flat_map(fn slice ->
      Engram.Native.hmac_hex_many(
        key,
        prefix,
        for({:input, c} <- slice, do: fingerprint_input(c))
      )
    end)
  end

  # Results computed separately for the chunks `pred` holds for (`yes`) and
  # the rest (`no`), each in `chunks` order, merged back into that order.
  defp restitch(chunks, pred, yes, no) do
    {out, {[], []}} =
      Enum.map_reduce(chunks, {yes, no}, fn chunk, {y, n} ->
        if pred.(chunk), do: {hd(y), {tl(y), n}}, else: {hd(n), {y, tl(n)}}
      end)

    out
  end

  # One encode call per distinct `sparse_opts/1` (plain chunks, merged
  # groups, floor points), results back in `chunks` order. The plain group
  # calls the /4 arity: test doubles implement only that one.
  # `key` (a `FeedKey` while the kwsearch feed is written) asks the encoder
  # for each chunk's feed terms from the same tokenizing pass (review #13):
  # the elements are then `{sparse, doc_len, terms}`.
  defp encode_sparse(chunks, filter_key, avgdl, language, key) do
    # A key whose generations tokenize with different stemmers (gen 2's
    # script stems for a note with no language) leaves the feed's columns
    # to `Tantivy.feed_terms/2`, one encode per stemmer, from the text.
    feed =
      if match?(%FeedKey{}, key) and FeedKey.one_language?(key),
        do: [feed: FeedKey.feed_mode(key)],
        else: []

    chunks
    |> Enum.with_index()
    |> Enum.group_by(fn {chunk, _i} -> sparse_opts(chunk) ++ feed end)
    |> Enum.flat_map(fn {opts, group} ->
      texts = Enum.map(group, fn {chunk, _i} -> chunk.context_text end)

      vectors =
        if opts == [],
          do: KeywordIndex.module().encode_documents(texts, filter_key, avgdl, language),
          else: KeywordIndex.module().encode_documents(texts, filter_key, avgdl, language, opts)

      Enum.zip_with(group, vectors, fn {_chunk, i}, vector -> {i, vector} end)
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  @doc """
  Keyword encoder options for a chunk (plan Task 14.1). Floor and capped
  groups encode length-capped (`cap_doc_len`). A chunk joining more than one
  section (`section_count > 1`: a v5 min512 chunk or a capped group) scores
  with BM25 `b` = `ServiceConfig.get(:bm25_b_merged, 0.25)`; everything else
  keeps the encoder's 0.75.
  """
  @spec sparse_opts(map()) :: keyword()
  def sparse_opts(chunk) do
    cap = if capped_length?(chunk), do: [cap_doc_len: true], else: []

    if multi_section?(chunk),
      do: cap ++ [b: Engram.ServiceConfig.get(:bm25_b_merged, 0.25)],
      else: cap
  end

  @doc """
  Whether a chunk is merged for keyword length normalization: it joins more
  than one section (`section_count > 1`, the sparse encoder's `b` rule in
  `sparse_opts/1`), or it is a floor or capped group (length-capped in
  sparse). kwsearch v2 indexes a merged chunk's body in its own field,
  normalized against a stretched average (`Tantivy.Ranking`).
  """
  @spec merged_chunk?(map()) :: boolean()
  def merged_chunk?(chunk), do: multi_section?(chunk) or capped_length?(chunk)

  defp multi_section?(chunk), do: Map.get(chunk, :section_count, 1) > 1

  @doc """
  The vault's BM25 `avgdl`, the one source every keyword encode reads: the
  cached `KeywordIndex.Stats.avgdl/2`, except while the v5 rebuild is `on`,
  when it is the value the dry run pinned (`rebuild_manifest_vaults`, spec
  K2, H14), so a note indexed at the end of the pass is normalized like one
  indexed at its start. A vault with no pin keeps the live value.
  """
  @spec avgdl(Ecto.UUID.t(), Ecto.UUID.t()) :: float()
  def avgdl(user_id, vault_id) do
    pinned = if Engram.Rebuild.mode() == :on, do: Engram.Rebuild.pinned_avgdl(user_id, vault_id)

    case pinned do
      avgdl when is_float(avgdl) -> avgdl
      nil -> Engram.KeywordIndex.Stats.avgdl(user_id, vault_id)
    end
  end

  @doc """
  The v5 rebuild dry run's estimate for one note: what a rebuild pass would
  write and send Voyage, from the same parse, cap plan and reuse
  fingerprints as `prepare_index/4`, with no Voyage and no Qdrant call.

    * `est_tokens`: estimated tokens (bytes/4) of the dense texts this note
      alone would send Voyage. The pass runs with the per-user vector cache
      on, so a text several of a user's notes share is paid once, by the
      first: summed over a user, this is an upper bound on texts sent
      (staging 2026-10-22: 0.144x on a user with many duplicated notes).
      Per note it counts what the note sends on a cold cache, which is what
      the drift park compares.
    * `new_points`: points that need a new vector (or are keyword-only).
    * `reused_points`: points whose fingerprint is unchanged (vector copied).
    * `mean_pooled_points`: merged groups whose members all have a stored
      vector (C13, the normalized mean): no tokens.
    * `dl_sum`, `dl_count`: keyword lengths of the planned points that
      count toward `avgdl` (not merged, not floor).

  Planned with `version_rebuild_opts/1`, the opts the version rebuild
  runs with, so the estimate and the pass agree on what is dense. `note` is
  decrypted.
  """
  @spec rebuild_estimate(map(), map()) :: {:ok, %{atom() => non_neg_integer()}} | {:error, term()}
  def rebuild_estimate(note, user) do
    zero = %{
      est_tokens: 0,
      new_points: 0,
      reused_points: 0,
      mean_pooled_points: 0,
      dl_sum: 0,
      dl_count: 0
    }

    # The owner's plan model: the reuse fingerprints name it, as in the pass.
    with {:ok, note} <- with_path(note, user),
         {:ok, content_key} <- Crypto.dek_content_hash_key(user) do
      # At the BUILD's version: a dry run plans the pass before it is on.
      with_pass_chunker(Markdown.chunker_version(), fn ->
        case parse_chunks(note) do
          [] ->
            {:ok, zero}

          chunks ->
            with_pass_model(user, [], fn ->
              {:ok, estimate_chunks(note, user, chunks, content_key, zero)}
            end)
        end
      end)
    end
  end

  defp estimate_chunks(note, user, chunks, content_key, zero) do
    rows = indexed_rows(note)
    merged? = merged_rows?(rows)

    capped = fit_note(chunks, note_points_cap(user), merged?)

    # As `prepare_index/4` plans it: dense unless the opts say otherwise.
    dense? = Keyword.get(version_rebuild_opts(note), :dense, true)
    plan = plan_chunks(capped, rows, content_key, dense?, note)

    # C13 averages each member's OWN stored vector: a fingerprint that lives
    # only as a member of a merged point has none, so it is not counted, and
    # a note that never had dense vectors (nil hash) has none at all.
    known =
      if Map.get(note, :dense_indexed_hash) == nil,
        do: %{},
        else: Map.new(standalone_hmacs(rows), &{&1, true})

    Enum.reduce(plan.entries, zero, fn entry, acc ->
      chunk = entry_chunk(entry)
      acc = count_length(acc, chunk)

      case entry do
        {:reuse, _chunk, _point_id, _tokens} ->
          %{acc | reused_points: acc.reused_points + 1}

        {:embed, %{merged: true, member_hmacs: hmacs}} when hmacs != [] ->
          if dense_chunk?(chunk, dense?) and nil not in member_lookup(chunk, known),
            do: %{acc | mean_pooled_points: acc.mean_pooled_points + 1},
            else: embed_estimate(acc, chunk, dense?)

        {:embed, _chunk} ->
          embed_estimate(acc, chunk, dense?)
      end
    end)
  end

  @doc """
  The opts a version rebuild (`EmbedNote`, `RebuildStaleNote`) indexes a
  content-current note with, shared with `rebuild_estimate/2`: our
  maintenance (unmetered) when the note's dense vectors are for its current
  content, and its dense points are kept.
  """
  @spec version_rebuild_opts(map()) :: keyword()
  def version_rebuild_opts(note) do
    hash = Map.get(note, :content_hash)
    [maintenance: hash != nil and Map.get(note, :dense_indexed_hash) == hash, keep_dense: true]
  end

  defp standalone_hmacs(rows),
    do:
      MapSet.new(
        for {hmac, point_id, _tokens, nil, _sum, _absent} <- rows,
            hmac != nil and point_id != nil,
            do: short_hmac(hmac)
      )

  defp embed_estimate(acc, chunk, dense?) do
    tokens =
      if dense_chunk?(chunk, dense?),
        do: UsageMeters.estimate_tokens(IO.iodata_length(chunk.embed_text)),
        else: 0

    %{acc | new_points: acc.new_points + 1, est_tokens: acc.est_tokens + tokens}
  end

  # The same raw keyword length `chunks.token_count` stores (`build_entry/3`).
  defp count_length(acc, chunk) do
    if capped_length?(chunk) do
      acc
    else
      text = IO.iodata_to_binary(chunk.context_text)
      {_tokens, len} = Engram.KeywordIndex.Tokenizer.tokens_with_len(text)
      %{acc | dl_sum: acc.dl_sum + len, dl_count: acc.dl_count + 1}
    end
  end

  # Both inputs: `context_text` (keyword vector, payload) and `embed_text`
  # (dense vector). They are capped separately, so past 512 bytes of
  # "folder > title" a title change can leave `context_text` equal while
  # `embed_text` moves. Length-prefixed so the pair cannot be confused.
  defp fingerprint_input(chunk) do
    IO.iodata_to_binary([
      Integer.to_string(IO.iodata_length(chunk.context_text)),
      ":",
      chunk.context_text,
      chunk.embed_text
    ])
  end

  # Every model whose name a stored dense fingerprint may carry, for the
  # paths that run OUTSIDE an index pass (resparse, DEK rekey) and so have no
  # pass model. Per plan that is every plan model: a note's points can mix
  # models (a Free note keeps large vectors and embeds new chunks with lite),
  # so neither the owner's plan nor `notes.embed_model` (the cheapest model
  # held) names them all. [nil] off per-plan: the build's model.
  defp fingerprint_models,
    do: if(EmbedModels.per_plan?(), do: EmbedModels.acceptable(:free), else: [nil])

  # `/embed_text`: the dense input dropped the folder in chunker v3 (#1621),
  # so a vector fingerprinted before then came from another string.
  # `embed_model/0`, not the configured value alone: with EMBED_MODEL unset the
  # embedder sends its own default, and a reuse fingerprint that names no
  # model would reuse old-model vectors after a default change, under a new
  # model stamp. (Prod sets DOC_EMBED_MODEL, so its model part is unchanged.)
  defp fingerprint_prefix(true, model), do: "dense:#{model || pass_model()}/embed_text\n"
  defp fingerprint_prefix(false, _model), do: "sparse\n"

  # `embed_text`, not `context_text`: no folder, which is a filter key, not
  # meaning (#1621). The reuse fingerprint covers both (`fingerprint_input/1`).
  # Only the chunks that get a dense vector: this list is what is reserved,
  # metered and sent to Voyage.
  defp embed_texts(plan),
    do:
      for(
        {:embed, chunk} <- plan.entries,
        sent?(chunk, plan.dense?),
        do: chunk.embed_text
      )

  # One vector per :embed entry, in entry order: the embedder's in turn, nil
  # for a chunk that is sparse-only.
  defp entry_vectors(plan, vectors) do
    {spread, []} =
      Enum.flat_map_reduce(plan.entries, vectors, fn
        {:reuse, _chunk, _point_id, _tokens}, left ->
          {[], left}

        {:embed, %{vector: vector}}, left ->
          {[vector], left}

        {:embed, chunk}, left ->
          if dense_chunk?(chunk, plan.dense?),
            do: {[hd(left)], tl(left)},
            else: {[nil], left}
      end)

    spread
  end

  # `{gen 1 stemmer, gen 2 stemmer}` (`LangDetect.detect_gens/1`): the
  # first for the sparse store and kwsearch gen 1, the second for gen 2 on
  # (`FeedKey`).
  defp note_languages(chunks) do
    {language, _vnext} =
      languages =
      chunks
      |> Enum.filter(&(&1.kind == "prose"))
      |> Enum.take(3)
      |> Enum.map_join("\n\n", & &1.text)
      |> Engram.KeywordIndex.LangDetect.detect_gens()

    # The language mix of indexed notes (`Engram.PromEx.Indexing`).
    :telemetry.execute([:engram, :indexing, :lang_detect], %{count: 1}, %{
      lang: if(language, do: Atom.to_string(language), else: "raw")
    })

    languages
  end

  @doc """
  Sparse-only re-index: rebuild the keyword vector of every point this note
  still owns, in place (Qdrant update-vectors). No embedder call, no points
  added or removed, dense vectors and payloads untouched. This is how stored
  keyword vectors follow a tokenizer change without a Voyage bill.

  A chunk is rewritten only if it still matches a stored point by
  fingerprint (dense, sparse-only for points that never had a dense vector,
  or the legacy unprefixed form written before #1606), or by position and
  offsets: a row with no fingerprint needs nothing more, a fingerprinted one
  (a rename leaves the old path's fingerprints) also needs its
  `chunk_points.slice_sum` to equal the chunk's `text_sum/2`.

  Returns `{:ok, points_updated, points_unmatched}`. An unmatched point kept
  its old keyword vector: a boundary the current chunker no longer produces
  (a v1 chunk whose blob v2 strips), or a chunk edited since the last index.
  The first carries a stale `chunker_version`, so the chunker rebuild owns
  it; an edited note is EmbedNote's.
  """
  def resparse_note(note, user) do
    with {:ok, note} <- with_path(note, user) do
      chunks = parse_chunks(note)

      if floor_tier(note), do: refloor(note, user, chunks), else: resparse(note, user, chunks)
    end
  end

  # A floor point matches no chunk fingerprint, and on a one-section note it
  # can match chunk 0 by offsets, which would swap the whole-note vector for
  # one chunk's and give the row a length. Rebuild the floor instead: one
  # point, no embedder, same cost class as a resparse.
  defp refloor(_note, _user, []), do: {:ok, 0, 0}

  defp refloor(note, user, chunks) do
    with {:ok, prepared} <- prepare_chunks(note, user, chunks, []),
         {:ok, count} <- commit_index(prepared),
         do: {:ok, count, 0}
  end

  # A merged note is matched and encoded as the merged chunks its points
  # were built from, length-capped, with no lengths written back. Which
  # merge comes from the stored row count, not today's cap: the cap may have
  # moved since (an upgrade or an override), and until the next full pass the
  # points are still the old merge.
  defp resparse(note, user, chunks) do
    with {:ok, content_key} <- Crypto.dek_content_hash_key(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      rows = stored_rows(note)
      chunks = stored_shape(rows, chunks, content_key)

      case match_stored_points(rows, chunks, content_key, note) do
        {[], unmatched} ->
          {:ok, 0, unmatched}

        {matched, unmatched} ->
          avgdl = avgdl(note.user_id, note.vault_id)
          {language, _} = languages = note_languages(chunks)
          key = FeedKey.new(filter_key, languages)

          sparse =
            encode_sparse(Enum.map(matched, &elem(&1, 0)), filter_key, avgdl, language, key)

          {points, lengths} =
            Enum.zip_with(matched, sparse, fn {chunk, point_id}, encoded ->
              {vector, doc_len, terms} = with_terms(encoded)

              {feed_entry(%{id: point_id, sparse: vector}, chunk, key, terms),
               {point_id, if(capped_length?(chunk), do: nil, else: doc_len)}}
            end)
            |> Enum.unzip()

          # A merged point's length stays NULL; only unmerged rows write theirs.
          lengths = Enum.reject(lengths, &is_nil(elem(&1, 1)))

          with :ok <- update_vectors_batched(note, points, key),
               :ok <- if(lengths == [], do: :ok, else: persist_token_counts(note, lengths)),
               do: {:ok, length(points), unmatched}
      end
    end
  end

  # The chunks `rows` were built from: a merged note as its merge, grouped as
  # its rows say (`regrouped/3`), else by the stored row count (see
  # `resparse/3`).
  defp stored_shape(rows, chunks, content_key) do
    if length(rows) < length(chunks),
      do: regrouped(rows, chunks, content_key) || merged_like(chunks, length(rows)) || chunks,
      else: chunks
  end

  # `chunks` in the groups `rows` were built from, read off the rows' own
  # offsets, or nil when some row's group is not in this content (an edit).
  # `merged_like/2` recomputes the groups instead, and a group closes on its
  # members' `embed_text` sizes (`close_groups/2`), which R3c made smaller
  # (no file name in them): a big note indexed before R3c recomputes to other
  # groups, and none of its points matched.
  defp regrouped(rows, chunks, content_key) do
    rows
    |> Enum.sort_by(fn {_hmac, _id, {position, _, _}, _sum} -> position end)
    |> Enum.reduce_while({[], chunks}, fn row, {groups, left} ->
      case row_group(row, left, content_key) do
        nil -> {:halt, nil}
        n -> {:cont, {[Enum.take(left, n) | groups], Enum.drop(left, n)}}
      end
    end)
    |> case do
      {groups, []} -> groups |> Enum.reverse() |> merge_groups()
      _ -> nil
    end
  end

  # How many of the next chunks `row` was built from: the run that covers its
  # offsets. The pieces of one split section all carry the section's offsets,
  # so several runs can: then the one whose merged text has the row's
  # checksum. Runs stop at the merge ceiling, so this is bounded per row.
  defp row_group({_hmac, _id, {_position, from, to}, sum}, [first | _] = left, content_key)
       when first.char_start == from do
    fits =
      left
      |> Enum.reduce_while({0, 0, 0, []}, fn chunk, {n, bytes, reach, fits} ->
        bytes = bytes + byte_size(chunk.embed_text)
        reach = max(reach, chunk.char_end)

        cond do
          reach > to or frontmatter?(chunk) != frontmatter?(first) ->
            {:halt, {n, 0, 0, fits}}

          n > 0 and UsageMeters.estimate_tokens(bytes) > @max_merged_tokens ->
            {:halt, {n, 0, 0, fits}}

          reach == to ->
            {:cont, {n + 1, bytes, reach, [n + 1 | fits]}}

          true ->
            {:cont, {n + 1, bytes, reach, fits}}
        end
      end)
      |> elem(3)

    case fits do
      [n] ->
        n

      fits ->
        Enum.find(fits, &(text_sum(content_key, merge_group(Enum.take(left, &1)).text) == sum))
    end
  end

  defp row_group(_row, _left, _content_key), do: nil

  @doc """
  The kwsearch docs of `note` (decrypted) for a bulk load
  (`Engram.KeywordStore.Tantivy.Bulk`), matched to `rows` (its
  `stored_rows/1`, read under the note's lock) the way `resparse_note/2`
  matches them; a floored note's rows by its floor plan's offsets. Returns
  `{:ok, docs, key}`: `[%{id: point_id, text: context_text}]` for every row
  this content still matches (a seed section as `%{id, terms: ""}`,
  `keyword_entry/3`), and the note's `FeedKey`. Writes nothing.

  A row no chunk matches, of a note whose indexed content is its current one
  (`embed_hash`), is covered instead: the chunks no row matched are shared
  out over those rows by offset (`cover_rows/3`), marked `covered: true`. So
  every word of the note is in the keyword index, with no new vector. A row
  of an edited note gets no doc: its own index pass is due
  (`Tantivy.Unmatched` counts both).
  """
  @spec keyword_docs(map(), map(), list()) ::
          {:ok,
           [
             %{
               required(:id) => String.t(),
               optional(:text) => iodata(),
               optional(:terms) => binary(),
               optional(:merged) => boolean(),
               optional(:covered) => true
             }
           ], FeedKey.t() | nil}
          | {:error, term()}
  def keyword_docs(note, user, rows) do
    with {:ok, note} <- with_path(note, user), do: located_keyword_docs(note, user, rows)
  end

  defp located_keyword_docs(note, user, rows) do
    chunks = parse_chunks(note)

    with {:ok, content_key} <- Crypto.dek_content_hash_key(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      {chunks, languages} =
        if floor_tier(note) do
          plan = floor_plan(note, chunks)
          {for({:embed, c} <- plan.entries, do: c), plan.languages}
        else
          chunks = stored_shape(rows, chunks, content_key)
          {chunks, note_languages(chunks)}
        end

      {matched, _unmatched} = match_stored_points(rows, chunks, content_key, note)

      docs = for {chunk, id} <- matched, do: keyword_entry(%{id: id}, chunk, nil)

      covered =
        if content_indexed?(note),
          do: cover_rows(rows, chunks, matched),
          else: []

      {:ok, docs ++ covered, FeedKey.new(filter_key, languages)}
    end
  end

  @doc "Whether `note`'s chunk rows were built from its current content."
  @spec content_indexed?(Note.t()) :: boolean()
  def content_indexed?(%Note{content_hash: hash, embed_hash: indexed}),
    do: hash != nil and hash == indexed

  # A doc for every row outside `matched`, from the chunks outside it. The
  # content is the one the rows were indexed from, so the note's words are all
  # there; which row held which piece of a split section is a guess
  # (`shared_out/2`), corrected by the next index pass that keeps the row
  # (`maybe_covered?/1`). A row no chunk goes to gets an empty doc, as a seed
  # section does: kwsearch's point set has to equal the chunk rows.
  defp cover_rows(rows, chunks, matched) do
    {done_chunks, done_ids} = Enum.unzip(matched)
    done_ids = MapSet.new(done_ids)
    done = MapSet.new(done_chunks, & &1.position)

    case Enum.reject(rows, &MapSet.member?(done_ids, elem(&1, 1))) do
      [] ->
        []

      rows ->
        spans =
          rows
          |> Enum.map(fn {_hmac, id, {position, from, to}, _sum} -> {from, to, position, id} end)
          |> Enum.sort()

        members =
          chunks
          |> Enum.reject(&MapSet.member?(done, &1.position))
          # A group no row matched is not how the rows were cut: its pieces.
          |> Enum.flat_map(&Map.get(&1, :members, [&1]))
          |> shared_out(spans)

        for {_from, _to, _position, id} <- spans,
            do: %{id: id, covered: true} |> Map.merge(members_entry(Map.get(members, id, [])))
    end
  end

  # `%{row id => its chunks}`. A chunk goes to a row whose offsets hold it. The
  # pieces of a split section share its offsets, so several rows can: they get
  # the pieces in order, in even runs. Held by none, it goes to the last row
  # that starts at or before it, else to the first: no chunk is left out.
  defp shared_out(chunks, [{_, _, _, first} | _] = spans) do
    chunks
    |> Enum.chunk_by(&{&1.char_start, &1.char_end})
    |> Enum.flat_map(fn [%{char_start: s, char_end: e} | _] = pieces ->
      holders = for {from, to, _, id} <- spans, from <= s and e <= to, do: id

      holders =
        case {holders, spans |> Enum.take_while(&(elem(&1, 0) <= s)) |> List.last()} do
          {[_ | _], _} -> holders
          {[], {_, _, _, id}} -> [id]
          {[], nil} -> [first]
        end

      ids = List.to_tuple(holders)
      n = length(pieces)
      Enum.with_index(pieces, &{elem(ids, div(&2 * tuple_size(ids), n)), &1})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # What `members` feed as one doc: each its own `keyword_entry/3`, so a seed
  # section stays out here too.
  defp members_entry([chunk]), do: keyword_entry(%{}, chunk, nil)

  defp members_entry(members) do
    case for(%{text: text} <- Enum.map(members, &keyword_entry(%{}, &1, nil)), do: text) do
      [] -> %{terms: <<>>}
      texts -> %{text: Enum.intersperse(texts, "\n\n"), merged: true}
    end
  end

  # `chunk_points.token_count` is the only input to the vault's `avgdl`, so a
  # resparse that changes what is encoded must move the stored lengths with
  # it, or BM25 normalizes against lengths of a string it no longer encodes.
  # One statement for the whole note.
  defp persist_token_counts(note, lengths) do
    {ids, counts} = Enum.unzip(lengths)
    ids = Enum.map(ids, &Ecto.UUID.dump!/1)

    {:ok, {updated, _}} =
      Repo.with_tenant(note.user_id, fn ->
        :ok = ChunkRows.lock_notes!([note.id])

        updated =
          ChunkPoint
          |> join(
            :inner,
            [r],
            v in fragment("SELECT * FROM unnest(?::uuid[], ?::int[]) AS v(id, n)", ^ids, ^counts),
            on: r.point_id == v.id
          )
          |> where([r], r.note_id == ^note.id)
          |> update([r, v], set: [token_count: v.n])
          |> Repo.update_all([])

        _ = ChunkRows.recount!([note.id])
        updated
      end)

    # Fewer rows than points: a concurrent EmbedNote replaced the note's chunk
    # rows between the match and this update. Its own pass wrote lengths for
    # the new rows, so nothing is lost, but a persistent gap would mean
    # mis-scoped writes; leave a trail rather than fail the job.
    if updated != length(ids) do
      Logger.warning(
        "resparse token_count update matched fewer rows than points",
        Metadata.with_category(:warning, :search,
          note_id: note.id,
          expected: length(ids),
          updated: updated
        )
      )
    end

    :ok
  end

  defp stored_rows(note) do
    note.user_id |> stored_rows_by_note([note.id]) |> Map.get(note.id, [])
  end

  @doc """
  The stored `chunk_points` rows of `note_ids` (one tenant), by note id: what
  `resparse_note/2` and `keyword_docs/3` match chunks against, and what a DEK
  rotation re-sums. One query.
  """
  @spec stored_rows_by_note(term(), [term()]) :: %{term() => list()}
  def stored_rows_by_note(user_id, note_ids) do
    {:ok, rows} =
      Repo.with_tenant(user_id, fn ->
        ChunkPoint
        |> where([p], p.note_id in ^note_ids)
        |> select(
          [p],
          {p.note_id,
           {p.context_hmac, p.point_id, {p.position, p.char_start, p.char_end}, p.slice_sum}}
        )
        |> Repo.all()
      end)

    Enum.group_by(rows, &elem(&1, 0), &elem(&1, 1))
  end

  defp match_stored_points(rows, chunks, content_key, note) do
    by_hmac =
      for({hmac, id, _, _} <- rows, hmac != nil, do: {hmac, id})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    # Last candidate: rows written between #1595 (context_hmac) and #1606
    # (the pass-type prefix) hold an UNPREFIXED hmac of context_text. Reuse
    # must not accept them (they say nothing about which vectors the point
    # holds), but this rewrites only the keyword vector, so the text match is
    # all it needs.
    #
    # Dense candidates: one per plan model (`fingerprint_models/0`). This runs
    # outside an index pass, so a lone `fingerprints/4` would name the build's
    # model and miss every point a Free pass fingerprinted with lite.
    candidates =
      Enum.map(fingerprint_models(), &fingerprints(content_key, chunks, true, &1)) ++
        [
          fingerprints(content_key, chunks, false),
          Engram.Native.hmac_hex_many(
            content_key,
            "",
            Enum.map(chunks, &IO.iodata_to_binary(&1.context_text))
          )
        ]

    by_fingerprint = match_fingerprints(chunks, candidates, by_hmac)

    # Then, only when a chunk is left unmatched while a row is left over
    # (as `legacy_reuse/6` decides it), the same over the chunks' pre-R3c
    # inputs (`legacy_twins/2`; a chunk without a twin repeats its own), for
    # points indexed before R3c.
    matched = Enum.count(by_fingerprint, &(elem(&1, 1) != nil))

    by_fingerprint =
      if matched < length(chunks) and
           matched < Enum.sum(Enum.map(by_hmac, fn {_h, ids} -> length(ids) end)) do
        twins = Enum.zip_with(chunks, legacy_twins(chunks, note), &(&2 || &1))

        legacy =
          Enum.map(fingerprint_models(), &fingerprints(content_key, twins, true, &1)) ++
            [fingerprints(content_key, twins, false)]

        match_fingerprints(chunks, candidates ++ legacy, by_hmac)
      else
        by_fingerprint
      end

    # A chunk no fingerprint matched falls back to a row at its position and
    # offsets that no other chunk took. A row with NO fingerprint (written
    # before context_hmac existed, or cleared by a DEK rotation) needs nothing
    # more. A row WITH one also needs its stored text checksum to equal the
    # chunk's: a rename (no Qdrant write, never re-indexes)
    # leaves every row fingerprinted under the old path's context prefix
    # (#2345), while an equal checksum at equal offsets says the point holds
    # this text. The fingerprint is left as is: the dense vector still has
    # the old title in it.
    taken = MapSet.new(for {_, id} <- by_fingerprint, id != nil, do: id)

    by_offsets =
      rows
      |> Enum.reject(&MapSet.member?(taken, elem(&1, 1)))
      |> Enum.group_by(&elem(&1, 2))

    {matched, _left} =
      Enum.flat_map_reduce(by_fingerprint, by_offsets, fn
        {chunk, nil}, offsets ->
          key = {chunk.position, chunk.char_start, chunk.char_end}

          case Enum.find(Map.get(offsets, key, []), &same_text?(&1, chunk, content_key)) do
            nil ->
              {[], offsets}

            {_, id, _, _} = row ->
              {[{chunk, id}], Map.update!(offsets, key, &List.delete(&1, row))}
          end

        {chunk, id}, offsets ->
          {[{chunk, id}], offsets}
      end)

    {matched, length(rows) - length(matched)}
  end

  # Per chunk, `{chunk, id}` of the first candidate fingerprint (one list
  # per kind of candidate, in `chunks` order) with a stored row left, or
  # `{chunk, nil}`. Rows are taken by multiplicity.
  defp match_fingerprints(chunks, candidates, by_hmac) do
    chunks
    |> Enum.zip(Enum.zip_with(candidates, & &1))
    |> Enum.map_reduce(by_hmac, fn {chunk, hmac_candidates}, hmacs ->
      case Enum.find(hmac_candidates, &match?([_ | _], Map.get(hmacs, &1))) do
        nil ->
          {{chunk, nil}, hmacs}

        hmac ->
          [id | rest] = Map.fetch!(hmacs, hmac)
          {{chunk, id}, Map.put(hmacs, hmac, rest)}
      end
    end)
    |> elem(0)
  end

  defp same_text?({nil, _id, _offsets, _sum}, _chunk, _content_key), do: true
  defp same_text?({_hmac, _id, _offsets, nil}, _chunk, _content_key), do: false

  defp same_text?({_hmac, _id, _offsets, sum}, chunk, content_key),
    do: sum == text_sum(content_key, chunk.text)

  # Keyword-only rewrite of existing points, through the keyword store.
  defp update_vectors_batched(note, entries, key) do
    scope = keyword_scope(note)

    entries
    |> point_batches()
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case KeywordStore.upsert(scope, batch, key) do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  # The embedder contract (`Engram.Embedder.embed_texts/1`) promises a vector
  # list but not that it is the same length as the input, and the Voyage
  # adapter maps whatever `data` the API returned without counting it.
  #
  # This used to be absorbed silently: `Enum.zip(chunks, vectors)` truncated to
  # the shorter list, so a short response indexed only the leading chunks and
  # the caller still stamped `embed_hash` — a permanently half-indexed note
  # with nothing to signal it. Fail the attempt instead. Oban retries, and
  # `ReconcileEmbeddings` picks the note up if the retries run out.
  defp ensure_one_vector_per_text(vectors, texts, note) do
    got = length(vectors)
    want = length(texts)

    if got == want do
      :ok
    else
      Logger.error(
        "embed_vector_count_mismatch",
        Metadata.with_category(:error, :search,
          user_id: note.user_id,
          vault_id: note.vault_id,
          note_id: note.id,
          result: %{got: got, want: want}
        )
      )

      {:error, {:embed_count_mismatch, got, want}}
    end
  end

  defp entry_chunk({:reuse, chunk, _point_id, _tokens}), do: chunk
  defp entry_chunk({:embed, chunk}), do: chunk

  # The cheapest model among the dense vectors the pass leaves stored, for
  # `notes.embed_model`: a Free note that kept every voyage-4-large vector
  # stays stamped large, so a later upgrade re-embeds nothing. A kept or
  # copied vector names its model (`:vector_model`, set by `plan_chunks/4`
  # on a higher-tier match); anything else (fresh, cached, mean-pooled)
  # counts as the pass model, the conservative side. nil off per-plan or
  # with no dense vector: the caller's model applies.
  defp held_model(entries, dense?) do
    held =
      for entry <- entries,
          dense_chunk?(entry_chunk(entry), dense?),
          do: vector_model(entry)

    if EmbedModels.per_plan?() and held != [], do: Enum.min_by(held, &EmbedModels.price/1)
  end

  defp vector_model({:reuse, chunk, _point_id, _tokens}),
    do: Map.get(chunk, :vector_model) || pass_model()

  defp vector_model({:embed, %{vector: _} = chunk}),
    do: Map.get(chunk, :vector_model) || pass_model()

  defp vector_model({:embed, _chunk}), do: pass_model()

  # Builds every row, point and payload in memory BEFORE any mutation.
  defp build_prepared(note, plan, vectors, dek, avgdl, frontmatter) do
    filter_key = Crypto.dek_filter_key_from_bytes(dek)

    # Language is a property of the NOTE, not of each chunk. Detecting per chunk
    # meant one detection per chunk, 8-38x the work for a normal note, and it
    # was the single largest on-CPU frame in prod during a bulk vault upload
    # (then the hex lingua NIF, which also built a detector per call).
    #
    # Detecting once over the note body is also *more* accurate: lingua is far
    # more confident on a paragraph than on a one-line heading chunk. The
    # tradeoff is a mixed-language note now picks a single stemmer, which is
    # what the @floor confidence gate + raw-token fallback already assume.
    # Sample the CHUNKS, not `note.content`. `Markdown.parse/2` strips
    # frontmatter before chunking and re-appends the raw block as a synthetic
    # chunk at the END, so raw content can lead with a property block big enough
    # to fill detect/1's whole sample — and the language would then be decided by
    # YAML keys, for every chunk at once. Leading chunks are body prose.
    #
    # Bounded to a few chunks so a large note doesn't build a large throwaway
    # binary just to have detect/1 slice the front off it.
    # Keep prose chunks only, rather than trusting position: the frontmatter
    # chunk is appended last today, but a short note can have so few body chunks
    # that a positional take swallows it anyway (a one-section note has exactly
    # two), and data chunks (logs, number tables) can lead the note. A note with
    # no prose then yields no sample and falls back to raw token indexing, which
    # is the right answer: YAML keys or numbers should not pick a stemmer for
    # prose that doesn't exist. A floor plan carries its own (its one chunk has
    # no text to detect from).
    {language, _} =
      languages =
      Map.get_lazy(plan, :languages, fn ->
        note_languages(Enum.map(plan.entries, &entry_chunk/1))
      end)

    # The frontmatter filter fields go to `note_attrs` only (the source of
    # truth, written in the chunk-row transaction by `stamp_flat_fields/1`);
    # Postgres resolves every filter (R3a). User-added keys get their
    # per-user dictionary ids first (allocated here, committed on their own:
    # an id for a key whose pass then fails is harmless). Every point of the
    # note carries the same immutable identity payload.
    rebuild? = Map.get(plan, :rebuild?, false)
    flat = frontmatter |> FlatFields.from_frontmatter(filter_key) |> with_key_ids(note, dek)
    note_payload = identity_payload(note)
    ctx = {note, note_payload}
    point_ids = v5_point_ids(note, plan)

    # The whole note in one call so the encoder can share per-note work (the
    # token -> dim memo) across chunks. One sparse vector per :embed entry, in
    # the same order as `entry_vectors/2`. `context_text`, not `text`: the
    # folder, title and heading path live only in the prefix, and a note with
    # no H1 is otherwise unfindable by its own name on the keyword leg (#1615).
    # `resparse_note/2` must encode the same string.
    #
    # ponytail: a floor plan is the whole note as ONE document, so one NIF call
    # (dirty CPU scheduler) tokenizes all of it, unbounded by `@docs_per_call`.
    # Fine for notes of a few MB; split the text and merge term counts if a
    # floor encode ever shows up as a long dirty-scheduler hold.
    key = FeedKey.new(filter_key, languages)

    sparse =
      encode_sparse(
        for({:embed, chunk} <- plan.entries, do: chunk),
        filter_key,
        avgdl,
        language,
        key
      )

    {built, _spent} =
      plan.entries
      |> Enum.zip(point_ids)
      |> Enum.map_reduce(
        Enum.zip(entry_vectors(plan, vectors), sparse),
        fn {entry, point_id}, pending -> build_entry(entry, {ctx, point_id}, pending) end
      )

    refeed =
      if key != nil and Map.get(plan, :refeed?, false),
        do: for({:reuse, c, id, _tokens} <- plan.entries, do: keyword_entry(%{id: id}, c, nil)),
        else: []

    sparse? = built == [] or KeywordStore.sparse_written?()

    with {:ok, built, pending} <-
           keyword_index(note, built, key, refeed),
         built = leave_out_empty(built, plan.dense?),
         {:ok, prepared} <- prepared_map(note, plan, built, dek, note_payload, rebuild?, flat),
         do:
           {:ok,
            Map.merge(prepared, %{
              keyword_pending: pending,
              refed?: refeed != [],
              # Asked before and after: a flag flipped in between counts as skipped.
              keyword_sparse?: built == [] or (sparse? and KeywordStore.sparse_written?())
            })}
  end

  # A keyword-only chunk's point that holds no vector is not written while
  # `EmptyPoints.skip?/0`; its row says so (`no_point`). After
  # `keyword_index/4`, which feeds the chunk under its id either way. A dense
  # chunk with no vector is a fault, not a choice: written as before.
  defp leave_out_empty(built, dense?) do
    if EmptyPoints.skip?() do
      Enum.map(built, fn
        %{point: %{id: id, vector: vector}, chunk: chunk} = b when vector == %{} ->
          if dense_chunk?(chunk, dense?),
            do: b,
            else: Map.merge(b, %{point: nil, left_out: id})

        b ->
          b
      end)
    else
      built
    end
  end

  # The note's keyword docs go through the keyword store with their note's
  # user, vault and id. A colocated store (QdrantSparse) hands back the named
  # vectors to put on each dense point, so the one upsert writes both as before.
  #
  # `keyed` = {filter_key, language}: a store that keeps raw term counts
  # re-tokenizes the text under the same key. In memory only, never logged.
  # `refeed`: entries of reused points, for the feed alone (`maybe_covered?/1`).
  defp keyword_index(note, built, key, refeed) do
    entries =
      for %{point: %{id: id}, sparse: s, chunk: c} = b <- built,
          do: feed_entry(%{id: id, sparse: s}, c, key, Map.get(b, :terms))

    with {:ok, vectors, pending} <- KeywordStore.index(keyword_scope(note), entries, key, refeed) do
      {:ok, Enum.map(built, &merge_keyword_vectors(&1, vectors)), pending}
    end
  end

  defp keyword_scope(note),
    do: %{user_id: note.user_id, vault_id: note.vault_id, note_id: note.id}

  # While the feed is written (`key` non-nil) an entry carries the chunk's
  # feed terms, from the sparse encode's own pass; the sparse store never
  # sees them. Text only where no pass made its terms (`keyword_entry/3`).
  defp feed_entry(entry, _chunk, nil, _terms), do: entry
  defp feed_entry(entry, chunk, _key, terms), do: keyword_entry(entry, chunk, terms)

  # The one rule for what a chunk feeds to the keyword index, shared by the
  # index pass, a resparse and a bulk load (`keyword_docs/3`). A Welcome
  # template section is fed with EMPTY terms (security F3,
  # `WelcomeNote.seed_chunk?/1`); a floor point holding one feeds only its
  # other members' text (`floor_plan/2`); anything else feeds its terms
  # (`terms`, already counted by the sparse encode) or its text. It reads
  # only the chunk, so a reused point is never stale: no re-feed, except where
  # a bulk load covered its row with other text (`maybe_covered?/1`).
  #
  # Every non-empty entry also carries whether the chunk is merged
  # (`:merged`), which a v2 generation indexes in its own field. A v1 feed
  # (`Tantivy.feed_terms/3`) ignores it.
  defp keyword_entry(entry, %{keyword_text: ""}, _terms), do: Map.put(entry, :terms, <<>>)

  defp keyword_entry(entry, %{keyword_text: text} = chunk, _terms),
    do: entry |> Map.put(:text, text) |> with_fields(chunk)

  defp keyword_entry(entry, chunk, terms) do
    cond do
      WelcomeNote.seed_chunk?(chunk) -> Map.put(entry, :terms, <<>>)
      is_binary(terms) -> entry |> Map.put(:terms, terms) |> with_fields(chunk)
      true -> entry |> Map.put(:text, chunk.context_text) |> with_fields(chunk)
    end
  end

  defp with_fields(entry, chunk), do: Map.put(entry, :merged, merged_chunk?(chunk))

  defp with_terms({sparse, doc_len, terms}), do: {sparse, doc_len, terms}
  defp with_terms({sparse, doc_len}), do: {sparse, doc_len, nil}

  defp merge_keyword_vectors(%{point: %{id: id} = p} = built, vectors),
    do: %{built | point: %{p | vector: Map.merge(p.vector, Map.get(vectors, id, %{}))}}

  defp merge_keyword_vectors(built, _vectors), do: built

  defp prepared_map(note, plan, built, dek, note_payload, rebuild?, flat) do
    qdrant_points = for(%{point: p} <- built, p != nil, do: p)
    left_out = for %{left_out: id} <- built, do: id
    absent = MapSet.new(left_out ++ Map.get(plan, :absent_point_ids, []))

    {:ok,
     %{
       note: note,
       chunk_rows: Enum.map(built, & &1.row),
       point_rows: point_rows(plan.entries, built, dek, absent),
       qdrant_points: qdrant_points,
       left_out_point_ids: left_out,
       point_kinds: for(%{kind: k, dense?: d, point: %{}} <- built, do: {k, d}),
       # Straight from the plan, not re-derived from `built`. Two independent
       # derivations of the same list is how "reused" and "not deleted" drift
       # apart, and the drift is silent: an id in one list but not the other
       # is either a stray or a row pointing at nothing.
       reused_point_ids: plan.reused_point_ids,
       legacy_reused: Map.get(plan, :legacy_reused, 0),
       retitled: Map.get(plan, :retitled, []),
       deferred_dense?: Map.get(plan, :partial?, false),
       stale_point_ids: unrewritten(plan.stale_point_ids, qdrant_points),
       payload_hash: payload_hash(note_payload),
       rebuild?: rebuild?,
       attr_rows: FlatFields.attr_rows(flat, note),
       fm_dates: %{fm_updated: flat.fm_updated, fm_created_s: flat.fm_created}
     }}
  end

  # Past the per-user cap a new key is skipped (left out of the payload and
  # `note_attrs`, counted by `FrontmatterKeys`), never an indexing error.
  # Takes the pass's DEK rather than fetching one: a fetch here that failed
  # would leave the keys out of a pass that still commits and stamps.
  defp with_key_ids(flat, note, dek) do
    {ids, _skipped} = FrontmatterKeys.resolve(note.user_id, dek, flat.names)
    FlatFields.put_key_ids(flat, ids)
  end

  # Task 11.2, hybrid (notes-chunks-hyperopt 2.4/2.4b): every point also
  # gets a `chunk_points` row (written in the same transaction as its
  # `chunks` row, `commit_index/2`) carrying `slice_sum`, the checksum of its
  # chunk's display text; search derives the text from the note content
  # (`display_chunks/4`), for every note size. The old `display_ct` column
  # (a second encrypted copy, once kept for notes >= 32 KB) is neither
  # written, read nor named (SQL phase 2, C1); a contract release drops it.
  # ponytail: search re-chunks each distinct hit note serially over the
  # candidate pool (up to 4x the limit): ~145 ms at 1 MB, ~650 ms at 3 MB,
  # ~1.5 s at 10 MB. Slice by char_start/char_end (or Task.async_stream per
  # note) if big notes show up in search latency.
  # `absent`: the ids left out of Qdrant (`EmptyPoints`), here or by the pass
  # whose row is reused.
  defp point_rows(entries, built, dek, absent) do
    ck = Crypto.dek_content_hash_key_from_bytes(dek)

    Enum.zip_with(entries, built, fn entry, %{row: row} ->
      chunk = entry_chunk(entry)

      %{
        point_id: row.qdrant_point_id,
        note_id: row.note_id,
        user_id: row.user_id,
        char_start: row.char_start,
        char_end: row.char_end,
        token_count: row.token_count,
        context_hmac: row.context_hmac,
        slice_sum: text_sum(ck, chunk.text),
        position: row.position,
        member_fps: member_fps(row.member_hmacs),
        no_point: if(row.qdrant_point_id in absent, do: true)
      }
    end)
  end

  # The 16-hex member fingerprint prefixes as 8 raw bytes each, concatenated.
  defp member_fps(nil), do: nil
  defp member_fps(hexes), do: Enum.map_join(hexes, &Base.decode16!(&1, case: :mixed))

  @doc """
  A chunk's display-text checksum, as a signed int4 for the column: the
  first 4 bytes of HMAC-SHA256 under the user's content-hash subkey
  (`Crypto.dek_content_hash_key/1`, the key of every other fingerprint).
  Keyed, so someone reading the table cannot confirm a guessed short text;
  a DEK rotation re-sums every row (`UserDekRotation`).
  """
  @spec text_sum(binary(), iodata()) :: integer()
  def text_sum(content_key, text) do
    <<sum::signed-32, _rest::binary>> = :crypto.mac(:hmac, :sha256, content_key, text)
    sum
  end

  @doc """
  The chunks search shows for a note, by position: what the indexing pass
  built from this content, for a note holding `row_count` rows. A merged
  note is regrouped the way `resparse_note/2` does (`merged_like/2`, from
  the stored row count). A position missing from the map, or a chunk whose
  `text_sum/2` differs from the row's, means the note changed since it was
  indexed. `chunker` is the note's `chunker_version` stamp: its rows were
  cut at that version's sizes.
  """
  @spec display_chunks(binary(), String.t(), non_neg_integer(), integer() | nil) :: %{
          non_neg_integer() => %{text: binary(), heading_path: term()}
        }
  def display_chunks(content, path, row_count, chunker) do
    chunks = parse_chunks(%{content: content, path: path, chunker_version: chunker})

    chunks =
      (row_count < length(chunks) and merged_like(chunks, row_count)) || chunks

    Map.new(chunks, &{&1.position, Map.take(&1, [:text, :heading_path])})
  end

  @doc """
  The text of each stored point of a note, by position: `content` cut the way
  `rows` (all of the note's `stored_rows_by_note/2` rows) were built. Unlike
  `display_chunks/4`, which has only the row count, this reads a merged note's
  groups off the rows, so it also holds for groups an older release closed on
  other sizes. `content_key` is the key the rows' checksums are under, `chunker`
  the note's `chunker_version` stamp, as in `display_chunks/4`.
  """
  @spec stored_texts(binary(), String.t(), list(), binary(), integer() | nil) :: %{
          non_neg_integer() => iodata()
        }
  def stored_texts(content, path, rows, content_key, chunker) do
    rows
    |> stored_shape(
      parse_chunks(%{content: content, path: path, chunker_version: chunker}),
      content_key
    )
    |> Map.new(&{&1.position, &1.text})
  end

  # A reused chunk costs nothing but a row: no embed, no tokenizer pass, no
  # encryption. Its `token_count` rides along from the row it replaces rather
  # than being recomputed from text that has not changed.
  defp build_entry({:reuse, chunk, point_id, tokens}, {{note, _p}, _id}, pending) do
    {%{row: chunk_row(note, chunk, point_id, tokens), point: nil}, pending}
  end

  # `doc_len` is the raw token count from the same tokenization pass as the
  # sparse vector, also persisted as `chunks.token_count`.
  defp build_entry({:embed, chunk}, {ctx, point_id}, [{vector, encoded} | rest]) do
    {note, note_payload} = ctx
    {sparse, doc_len, terms} = with_terms(encoded)

    # A point carries its note's identity only (`identity_payload/1`): its
    # text, title and heading live in Postgres (Task 11) and so do its
    # filter fields (R3a), so there is nothing to encrypt and nothing an
    # edit could change.
    #
    # Omit the dense named vector entirely when there is none — Qdrant
    # rejects a null vector, and a partial named-vector upsert is the
    # supported way to store sparse-only points. The keyword store adds its
    # vectors after (`keyword_index/2`).
    named_vectors = if vector, do: %{"dense" => vector}, else: %{}

    # A floor or merged row's length stays out of `avgdl` (see
    # `floor_plan/2`, `cap_chunks/3`).
    token_count = if capped_length?(chunk), do: nil, else: doc_len

    built = %{
      row: chunk_row(note, chunk, point_id, token_count),
      point: %{id: point_id, vector: named_vectors, payload: note_payload},
      kind: metric_kind(note.path, chunk.kind),
      dense?: vector != nil,
      sparse: sparse,
      terms: terms,
      chunk: chunk
    }

    {built, rest}
  end

  @doc """
  `note` with the path the chunker reads (T2d, Engram#3047). The chunker
  picks data-file and canvas chunking by the extension
  (`Markdown.parse/3`, and `metric_kind/2` from the same note), so a note
  with no stored path (release N's keyless shape, or one `NotePathBlank`
  blanked) gets its derived path (`Location.with_keyless_path/3`). A note
  whose path still cannot be derived is `{:error, :no_derivable_path}`:
  a nil path crashed the parse (Engram#3021), and "" would chunk a
  `.canvas` or data note as markdown (other chunks, a paid re-embed).
  Every public index entry point (prepare, estimate, resparse, keyword
  docs, rekey) goes through this. `user` nil: no derive.
  """
  @spec with_path(map(), map() | nil) :: {:ok, map()} | {:error, :no_derivable_path}
  def with_path(%{path: path} = note, _user) when is_path(path),
    do: {:ok, note}

  def with_path(note, user) do
    note =
      if user, do: Engram.Notes.Location.with_keyless_path(user, %{note | path: nil}), else: note

    case note.path do
      path when is_path(path) -> {:ok, note}
      _ -> {:error, :no_derivable_path}
    end
  end

  # Canvas and base chunks are "data" to the chunker; the metric wants them
  # apart so each embed-less lever can be sized on its own. Closed enum.
  defp metric_kind(path, kind) do
    case Path.extname(path) do
      ".canvas" -> "canvas"
      ".base" -> "base"
      _ when kind == "frontmatter_dense" -> "frontmatter"
      _ when kind in ~w(prose data frontmatter drawing) -> kind
      _ -> "prose"
    end
  end

  defp chunk_row(note, chunk, point_id, token_count) do
    %{
      note_id: note.id,
      user_id: note.user_id,
      vault_id: note.vault_id,
      position: chunk.position,
      # No heading_path: the heading ("Title > H1 > H2") is note content and
      # lives encrypted in the Qdrant payload, which is where search reads it.
      # The Postgres column was nulled by the 20260926 migrate-data migration
      # and is dropped by the next contract release.
      char_start: chunk.char_start,
      char_end: chunk.char_end,
      token_count: token_count,
      qdrant_point_id: point_id,
      context_hmac: chunk.context_hmac,
      member_hmacs: Map.get(chunk, :member_hmacs)
    }
  end

  @doc """
  Maps every chunk fingerprint `note`'s current text produces under
  `old_key` to its twin under `new_key` (dense and sparse-only alike, as
  `plan_fingerprints/3` writes them). DEK rotation rekeys `chunks.context_hmac`
  with it: the content-hash key derives from the DEK, so without this every
  fingerprint goes stale and the next index re-embeds the whole note. `note`
  is decrypted.
  """
  @spec rekey_fingerprints(Note.t(), binary(), binary()) :: %{String.t() => String.t()}
  def rekey_fingerprints(note, old_key, new_key) do
    # The caller derives a keyless note's path first (the DEK rotation,
    # under its new key); chunking one without a path would rekey the
    # wrong chunks.
    note =
      case with_path(note, nil) do
        {:ok, note} -> note
        {:error, reason} -> raise ArgumentError, "rekey_fingerprints #{note.id}: #{reason}"
      end

    case parse_chunks(note) do
      [] ->
        %{}

      chunks ->
        # And the chunks' pre-R3c twins (`legacy_twins/2`): a row not yet
        # moved to its R3c fingerprint keeps its old-input one, rekeyed, or
        # the next index could no longer match it and would re-embed.
        twins = chunks |> legacy_twins(note) |> Enum.reject(&is_nil/1)

        for set <- [chunks, twins],
            set != [],
            model <- fingerprint_models(),
            dense? <- [true, false],
            reduce: %{} do
          acc ->
            fingerprints(old_key, set, dense?, model)
            |> Enum.zip(fingerprints(new_key, set, dense?, model))
            |> Map.new()
            |> Map.merge(acc)
        end
    end
  end

  # Deterministic ids for the :embed entries (nil for :reuse), in entry order.
  # Reuse matches by fingerprint, not by ordinal, so a reused point can
  # already hold `v5(F, k)` for the k an embed would get (review M7: two rows
  # naming one point). An id taken by a reused point, or earlier in this
  # pass, moves to the next free ordinal, which is still deterministic for
  # the same rows and content.
  defp v5_point_ids(note, plan) do
    taken = MapSet.new(plan.reused_point_ids)
    fps = Enum.map(plan.entries, &entry_chunk(&1).context_hmac)

    {ids, _} =
      plan.entries
      |> Enum.zip(PointId.ordinals(fps))
      |> Enum.map_reduce(taken, fn
        {{:reuse, _c, _id, _t}, _ord}, taken ->
          {nil, taken}

        {{:embed, chunk}, ord}, taken ->
          id = PointId.free_v5(note.id, chunk.context_hmac, ord, taken)
          {id, MapSet.put(taken, id)}
      end)

    ids
  end

  # A deterministic id can equal a stale id of the previous pass (same
  # fingerprint and ordinal, not reused because the plan regrouped). The point
  # was just rewritten, so deleting it as stale would delete the new point.
  defp unrewritten(stale, points) do
    written = MapSet.new(points, & &1.id)
    Enum.reject(stale, &MapSet.member?(written, &1))
  end

  # Inside the chunk-row transaction, from the same extraction as the payload.
  # The note's rows are replaced wholesale, like the chunk rows, so an absent
  # key leaves no row.
  #
  # Compared before writing: most passes leave the frontmatter alone, and
  # rewriting identical rows cost a delete and an insert per field (each
  # with its indexes) on every pass (notes-chunks-hyperopt 4.2). The check
  # is the rows themselves, not a stored hash of them: same read the delete
  # did, no new column, no collision.
  defp stamp_flat_fields(%{note: note, attr_rows: rows} = prepared) do
    old =
      from(a in NoteAttr,
        where: a.note_id == ^note.id,
        select: {a.key_id, a.ord, a.h, a.n, a.d}
      )
      |> Repo.all()
      |> MapSet.new()

    if old == MapSet.new(rows, &{&1.key_id, &1.ord, &1.h, &1.n, &1.d}) do
      :ok
    else
      :ok = hold_key_ids!(note, rows)
      _ = Repo.delete_all(from(a in NoteAttr, where: a.note_id == ^note.id))
      _ = rows |> Enum.chunk_every(@insert_batch) |> Enum.each(&Repo.insert_all(NoteAttr, &1))
      :ok = stamp_effective_dates(note, Map.get(prepared, :fm_dates))

      # The field catalog is cached on change_seq, which this pass does not
      # move, so a pass that changed the rows evicts it (after this
      # transaction commits).
      FieldCatalog.evict(note.vault_id)
    end
  end

  defp stamp_flat_fields(_prepared), do: :ok

  @doc """
  Rebuilds `note_attrs` of revived notes (a restore chunk, a resurrect) from
  their decrypted `content`, in the caller's tenant transaction (E-F5).
  Trashing a note drops its attrs (SQL phase 2, T3), so a revival must not
  wait for the re-embed pass: filters would miss the note until then.

  Same extraction as an index pass, batched: the frontmatter keys are
  resolved and locked once for the whole list, and the notes' rows are
  replaced with one delete and one insert, so the cost is constant in the
  list's length. A pass that follows finds the rows equal.
  A key the daily reaper deleted since it was resolved drops only that
  value from that note (logged by note id) instead of rolling the chunk back;
  the re-embed pass writes it. `{:error, _}` (no DEK) leaves all to the pass.
  """
  @spec rebuild_note_attrs(Engram.Accounts.User.t(), [map()]) :: :ok | {:error, term()}
  def rebuild_note_attrs(user, notes) when is_list(notes) do
    notes = Enum.filter(notes, &is_binary(Map.get(&1, :content)))

    if notes == [] do
      :ok
    else
      with {:ok, dek} <- Crypto.get_dek(user),
           {:ok, filter_key} <- Crypto.dek_filter_key(user) do
        flats = Enum.map(notes, &{&1, FlatFields.extract(&1.content, filter_key)})
        names = Enum.reduce(flats, %{}, fn {_, flat}, acc -> Map.merge(acc, flat.names) end)
        {key_ids, _skipped} = FrontmatterKeys.resolve(user.id, dek, names)

        rows_by_note =
          Map.new(flats, fn {note, flat} ->
            {note.id, FlatFields.attr_rows(FlatFields.put_key_ids(flat, key_ids), note)}
          end)

        write_attr_rows(user.id, notes, held_attr_rows(user.id, rows_by_note))
      end
    end
  end

  # Locks every user key the rows name (one statement) and drops the rows of
  # a key that is gone.
  @doc false
  def held_attr_rows(user_id, rows_by_note) do
    ids =
      for(
        {_, rows} <- rows_by_note,
        %{key_id: id} <- rows,
        id >= FrontmatterKeys.first_user_id(),
        uniq: true,
        do: id
      )
      |> Enum.sort()

    held =
      if ids == [],
        do: MapSet.new(),
        else:
          from(k in Engram.Notes.FrontmatterKey,
            where: k.user_id == ^user_id and k.key_id in ^ids,
            order_by: k.key_id,
            select: k.key_id,
            lock: "FOR KEY SHARE"
          )
          |> Repo.all()
          |> MapSet.new()

    Map.new(rows_by_note, fn {note_id, rows} ->
      {kept, gone} =
        Enum.split_with(rows, &(&1.key_id < FrontmatterKeys.first_user_id() or &1.key_id in held))

      if gone != [] do
        Logger.warning(
          "restore attrs: frontmatter key gone, value skipped",
          Metadata.with_category(:warning, :search,
            user_id: user_id,
            note_id: note_id,
            skipped: length(gone)
          )
        )
      end

      {note_id, kept}
    end)
  end

  # Not `ON CONFLICT DO NOTHING`: before T3 a trash keeps the rows, and a
  # resurrect can bring new frontmatter, so an existing row may be stale
  # (an old value at the same `key_id`/`ord`, or a key the new text dropped).
  defp write_attr_rows(_user_id, notes, rows_by_note), do: replace_note_attrs(notes, rows_by_note)

  @doc """
  Replaces the `note_attrs` of `notes` with `rows_by_note` (note id => rows;
  a missing id leaves that note with none): one DELETE for the whole list,
  then the inserts in `@insert_batch` chunks, so the cost is constant in the
  list's length. Evicts the field catalog of each touched vault when a row
  changed. Runs in the caller's tenant transaction. Shared by revivals and
  DEK rotation.
  """
  @spec replace_note_attrs([map()], %{optional(Ecto.UUID.t()) => [map()]}) :: :ok
  def replace_note_attrs([], _rows_by_note), do: :ok

  def replace_note_attrs(notes, rows_by_note) do
    ids = Enum.map(notes, & &1.id)
    {deleted, _} = Repo.delete_all(from(a in NoteAttr, where: a.note_id in ^ids))
    rows = Enum.flat_map(notes, &Map.get(rows_by_note, &1.id, []))

    inserted =
      rows
      |> Enum.chunk_every(@insert_batch)
      |> Enum.map(fn chunk -> elem(Repo.insert_all(NoteAttr, chunk), 0) end)
      |> Enum.sum()

    :ok =
      if deleted + inserted > 0,
        do: notes |> Enum.map(& &1.vault_id) |> Enum.uniq() |> Enum.each(&FieldCatalog.evict/1),
        else: :ok

    :ok
  end

  # The stored dates follow the frontmatter this pass indexed. A date
  # backfill that reached the note before its index pass (a previous
  # release's save, or a note never indexed) read stale or missing
  # note_attrs; this corrects it. Only when the rows changed and a date
  # differs (one non-HOT version, rarely), and only while the content and
  # file times are still the ones this pass read.
  defp stamp_effective_dates(_note, nil), do: :ok

  defp stamp_effective_dates(note, %{fm_updated: up, fm_created_s: cr} = dates) do
    %{eff_updated: eu, eff_created: ec} =
      Note.effective_dates(
        Map.merge(dates, Map.take(note, [:mtime, :ctime, :mtime_at, :ctime_at]))
      )

    {_, _} =
      Repo.update_all(
        from(n in Note,
          where:
            n.kind == "note" and n.id == ^note.id and n.content_hash == ^note.content_hash and
              fragment("? IS NOT DISTINCT FROM ?", n.mtime_at, ^note.mtime_at) and
              fragment("? IS NOT DISTINCT FROM ?", n.ctime_at, ^note.ctime_at) and
              (fragment("? IS DISTINCT FROM ?", n.fm_updated, ^up) or
                 fragment("? IS DISTINCT FROM ?", n.fm_created_s, ^cr) or
                 fragment("? IS DISTINCT FROM ?", n.eff_updated, ^eu) or
                 fragment("? IS DISTINCT FROM ?", n.eff_created, ^ec))
        ),
        set: [fm_updated: up, fm_created_s: cr, eff_updated: eu, eff_created: ec]
      )

    :ok
  end

  # The user-key ids this pass writes were resolved before the Voyage call, so
  # the daily reaper may have deleted one since (a key back after a day with no
  # note using it). FOR KEY SHARE holds every one until commit, which blocks
  # the reaper's FOR UPDATE; if one is already gone the pass rolls back and
  # `index_note_with_usage/4` re-resolves once (new id, never the dead one).
  defp hold_key_ids!(note, rows) do
    ids = for(%{key_id: id} <- rows, id >= FrontmatterKeys.first_user_id(), do: id) |> Enum.uniq()

    held =
      if ids == [],
        do: [],
        else:
          Repo.all(
            from(k in Engram.Notes.FrontmatterKey,
              where: k.user_id == ^note.user_id and k.key_id in ^ids,
              # One lock order everywhere, so two lockers never deadlock.
              order_by: k.key_id,
              select: k.key_id,
              lock: "FOR KEY SHARE"
            )
          )

    if length(held) < length(ids), do: Repo.rollback(:frontmatter_keys_gone), else: :ok
  end

  @doc """
  A point's whole payload (R3a, the immutable chunk payload): the tenant
  (`u`, `v`) and the note row (`n`), undashed. The same for every point of a
  note and never rewritten: filters resolve in Postgres to note ids.
  """
  @spec identity_payload(Note.t() | map()) :: %{String.t() => String.t()}
  def identity_payload(note) do
    %{
      PayloadKeys.short(:user_id) => FilterId.uuid(to_string(note.user_id)),
      PayloadKeys.short(:vault_id) => FilterId.uuid(to_string(note.vault_id)),
      PayloadKeys.short(:note) => FilterId.uuid(to_string(note.id))
    }
  end

  @doc "`notes.payload_hash` for `note`: the hash of `identity_payload/1`."
  @spec identity_hash(Note.t() | map()) :: binary()
  def identity_hash(note), do: payload_hash(identity_payload(note))

  # `:deterministic` so equal maps hash equal.
  defp payload_hash(payload),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(payload, [:deterministic]))
end
