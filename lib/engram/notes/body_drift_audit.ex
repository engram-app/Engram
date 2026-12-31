defmodule Engram.Notes.BodyDriftAudit do
  @moduledoc """
  Read-only drift audit for "store the note body once" (SQL phase 2, B0
  gate; spec `docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`
  section 3). For every note, live or trashed, it derives the text from the stored CRDT
  state (`Engram.Notes.CrdtText`, one native call) and compares it with the
  decrypted `content_ct`. Each mismatch is classified by
  `Engram.Notes.BodyDrift.classify/3` (the classifier the B1 read-path
  shadow uses too). Pass: `unexplained` is 0. An unexplained mismatch is a
  fail, root-caused before B2.

  Counted, never printed: no content, title or path leaves this module, and
  note ids appear only as `Engram.Crypto.HMAC.hash_id/1` digests (in logs
  and in `mismatch_ids`). The one raw id in the result is `last_id`, the
  resume cursor, which the operator passes back as `after_id:`.

  What it reports (`run/1`):

    * `kinds`: live notes and stored text bytes per kind (`:text` markdown,
      `:canvas`, `:other` for non-projectable paths, which keep `content_ct`).
    * `compared` / `matched` / `mismatched`: projectable notes with a state
      and no tail. `classes` counts the mismatches by class
      (`t:Engram.Notes.BodyDrift.class/0`).
    * `unexplained`: the gate metric, mismatches no known cause explains.
      `mismatches` breaks them down by kind and size bucket and
      `mismatch_ids` lists the first #{100} as HMAC digests.
    * `tail`: notes with state AND update-log rows. The stored body lags the
      tail by design, so these compare the state-only text and count apart
      (`matched`, `mismatched`, `unexplained`). A checkpoint writes both
      columns together, so `tail.unexplained` is drift too: it must be 0.
    * `canvas_blank_with_body`: notes, tail or not, whose board is only in
      `content_ct`. Explained, but dropping `content_ct` would lose the
      board, so it must be 0 too.
    * `canvas_board_only_in_body`: the canvases at risk, tail or not: no card
      or edge in the state, some in `content_ct` (`canvas_blank_with_body` and
      boards beside top-level keys). A write that takes the state's text
      drops the whole board.
    * `canvas_cards_only_in_body`: the state has cards, but not all that
      `content_ct` has. The next checkpoint, move or MCP edit drops the rest,
      unless the user deleted them there.
    * `canvas_board_beside_keys`: those of the first whose state holds
      top-level keys, so `canvas_blank_with_body` does not count them.
    * `property_only_in_body`: notes, tail or not, with a property that only
      `content_ct` shows, whatever else differs; `property_and_text_differ`:
      those of them whose other text differs too. `properties_only_in_body`
      sums the properties, `properties_unshown` those the state still holds a
      value of: the first less the second is gone for good with the next save.
      `properties_unreadable`: notes whose properties differ and cannot be read
      whole on both sides, so they are in none of these.
    * `canvas_shown_empty`: canvases with a card in either copy that a device
      shows with none: the state lacks them, or holds them only as the text the
      old REST path wrote. Counted whatever the class, or `:canvas_format_only`
      and `:canvas_never_stored` would hide the second kind. While the count is
      under #{200}, one that fails no gate logs `body drift audit canvas shown
      empty` with its `note_hmac`.
    * `at_risk`: every note a save may drop something of
      (`Engram.Notes.DriftReason`). At risk, not lost: what a user deleted
      before the body caught up looks the same.
    * None of these is a gate: each such note already fails one, but for a
      board only `canvas_shown_empty` counts.
    * `frontmatter_lost_comment`, `frontmatter_lost_repeated_key`,
      `frontmatter_lost_number_text`, `frontmatter_lost_other_text`: notes,
      tail or not, whose YAML comment, other value of a repeated key, number
      as written, or text the check cannot read is only in `content_ct`. Each
      must be 0 too.
    * `tail_only`: no state, tail rows and no stored body (genesis inserts,
      #1339): nothing to compare until a checkpoint, and nothing to lose.
    * `null_state_with_content`: live projectable notes with no state and a
      non-empty body, tail or not: the body may be the only copy. Must be 0
      before the read switch (item 6).
    * `not_projectable` / `empty`: live notes with nothing to compare (kept in
      `content_ct`, or no state and no body).
    * `state_only`: notes saved with no stored text (B3, `BodyStamp`), whose
      state was read: one copy, nothing to compare. One whose state gives no
      text is in `errors`.
    * `live`: every live note at the end of the walk (0 before). Each scanned
      note is in exactly one of `compared`, `tail`, `tail_only`, `state_only`,
      `not_projectable`, `empty`, `null_state_with_content` and `errors`.
    * `errors`: reason => count (`:decrypt`, `:unsafe`, `:undecodable`,
      `:owner_missing`, `:no_path` when neither path nor name gives one, so
      its kind is unknown, `:error` for a raise).
    * `trashed`: the same counts for soft-deleted notes, never mixed into the
      live ones. A restore reads that body, so every gate must be 0 here too.
      `no_body` counts those with no `content_ct` (stripped by the trash
      purge): nothing to lose, not in `scanned`. A rename's old-path tombstone
      holds an empty body: `empty`. `total`: every trashed note at the end.
    * `gone`: notes hard-deleted between their page and their read, live or
      trashed. No longer there to lose, so no error and not in `scanned` (a
      live one used to be both).
    * `total`, `met`, `unmet`: the coverage gate, below.
    * `leftovers`, only with `leftovers: true`: property values that neither the
      CRDT text nor, as far as it can be read, the stored body shows, in live
      markdown notes, read from the state WITH its tail
      (`Engram.Notes.LeftoverProperties`, #3139). One the stored body shows is in
      `properties_only_in_body` instead, never in both. No gate: a note whose
      tail it cannot read whole is `leftover_unreadable`, not an error. Without
      the option the key is absent and nothing more is read: not counted, not 0.
    * `decode`: per size bucket, derive time p50/p99/max (log2 bins, so the
      percentiles are bin upper bounds) and the largest native peak;
      `decode_by_clients` the same by client-id count (bloated states).

  ## One walk, and what proves it whole

  Every note row is met once, in id order, and counted as live or trashed by
  the row its body is read from. So a note that moves in or out of the trash
  during the run is still met, once, wherever it is then. Each met note is in
  exactly one of `scanned`, `trashed.scanned`, `trashed.no_body` and `gone`.

  `scanned` against `live`, and the trashed counts against `trashed.total`,
  compare notes as they were read with notes at the end: they differ by what
  moved, so they are for orientation. The gate is `unmet`: the notes that
  existed when the run began (`total`) less those of them the walk met. 0
  proves that every one was met. Nothing later can lower it: a note created
  since is in neither number (by `created_at`), and one deleted after it was
  met stays met. Any other number is a fail:

    * above `total` less `total_end` (the notes deleted for good since the
      start): a note was missed for certain. Find out why.
    * above 0 but not above that: deleted before the walk reached them, or
      missed. It cannot be told which: run it again.
    * below 0: a note was committed long after its `created_at`: run it again.

  The start count waits for a quiet database, 10 minutes at most. A run that
  gave up waiting has `counted_under_pressure` 1 (and logged `body drift audit
  counted under pressure`): such a late commit may hide a miss, so its `unmet`
  proves nothing. It must be 0 too; run it again.

  A note that fails a gate logs one `body drift audit mismatch` warning
  (`note_hmac`, `reason`: the gate, `trashed_` in front for a trashed note),
  the first #{20} per gate and run, and for `unexplained` the first 20 of each
  reason; a text note, or a canvas with cards only in the stored body, the
  first 200. A compared note's line also says why, in
  `drift_reason` and counts (`Engram.Notes.DriftReason`), and for a canvas
  whether a device shows it with no card today (`device_empty`: the doc holds
  its cards only in the old text, or not at all). `drift_reasons` counts
  every unexplained note, tail or not and past the logged ones too, as
  `kind.reason.age`: `before_2026_12` when it was created before 2026-12-01.
  An unexplained note's line also has `hash_of`, whose text the row's
  `content_hash` is (`state`, `body` or `neither`): the save that set the hash
  wrote that copy. `neither` is also what a hash under a rotated key reads as.
  For a text note, `changed_state` and `changed_body` count what differs on each
  side by kind (`Engram.Notes.DriftReason.changed/2`).

  Paced and gated: `batch:` notes per page (default #{100}), then
  `pause_ms:` (default #{50}), and before each page
  `Engram.Backfill.Throttle.pressure/0` (pool queue, long transactions)
  holds the run until the database is quiet. Writes nothing, starts no room
  or job. Run it on a WORKER node through the maintenance repo. Prod has no
  rpc access: there the `body_drift_audit` flag runs it
  (`Engram.Workers.BodyDriftAuditRun`, in hops through `advance/2`). Where
  there is a shell:

      bin/engram rpc 'Engram.Notes.BodyDriftAudit.run() |> IO.inspect(limit: :infinity)'
      bin/engram rpc 'Engram.Notes.BodyDriftAudit.run(limit: 5000, after_id: "<last_id>") |> IO.inspect()'

  `{:error, :no_maintenance_repo}` where RLS would hide every row.
  """
  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.DataMigration
  alias Engram.Logger.Metadata
  alias Engram.Notes.{BodyDrift, BodyShadow, BodyStamp, CanvasCodec, CrdtBridge}
  alias Engram.Notes.{CrdtPersistence, CrdtText}
  alias Engram.Notes.{CrdtUpdateLog, DriftedBody, DriftReason, LeftoverProperties}
  alias Engram.Notes.{Location, Note, NoteScan}
  alias Engram.Repo

  require Logger

  @batch 100
  @pause_ms 50
  @label "body drift audit"
  @progress_every 1_000
  @count_timeout_ms 60_000
  @settle_s 300
  @begin_wait_ms :timer.minutes(10)
  # Hashed ids kept (and logged) for root-causing; the count is exact anyway.
  @max_mismatch_ids 100
  # The counts go on past it; the log only has to name notes to look at.
  @max_logged_per_gate 20
  @max_logged_at_risk 200
  # Canvases are stored as structure, and so projected, since then (#2737).
  @ages [:before_2026_12, :since_2026_12]
  @age_cut ~U[2026-12-01 00:00:00Z]
  @only_stored BodyDrift.only_stored()
  @no_shown_empty_line [:match, :unexplained] ++ @only_stored
  @at_risk ~w(at_risk canvas_shown_empty canvas_board_only_in_body canvas_board_beside_keys canvas_cards_only_in_body
              property_only_in_body property_and_text_differ properties_unreadable
              properties_only_in_body properties_unshown)a

  @size_buckets [
    {4_096, "<4KB"},
    {65_536, "4-64KB"},
    {1_048_576, "64KB-1MB"},
    {10_485_760, "1-10MB"}
  ]
  @client_buckets [{1, "1"}, {9, "2-9"}, {99, "10-99"}, {999, "100-999"}]

  @doc """
  Scan every note, live and trashed, or one user's (`user_id:`). `after_id:`
  starts past an id and `limit:` caps the notes met, so `last_id` of one run
  resumes the next. Options: `settle_s:` (below), `batch:`, `pause_ms:`, `hold_ms:` (wait while the
  database is under pressure), `progress_every:`, `leftovers:` (count those too).
  """
  # No @spec: dialyzer's :underspecs flags `{:ok, map()}` against the result map.
  def run(opts \\ []) do
    with {:ok, {status, acc}} <- scan(opts, %{empty(opts) | last_id: opts[:after_id]}) do
      log_summary(snapshot(acc), if(status == :walked, do: :completed, else: :limited))
      {:ok, finish(acc)}
    end
  end

  defp scan(opts, acc) do
    with :ok <- NoteScan.guard() do
      # Every note is compared here; its reads are not shadow samples.
      :ok = BodyShadow.skip_in_this_process()
      handler = {__MODULE__, self()}
      me = self()

      :ok =
        :telemetry.attach(handler, [:engram, :nif, :call, :stop], &__MODULE__.peak_handler/4, me)

      try do
        case begin(opts, acc) do
          {:ok, acc} -> {:ok, walk(opts, acc, Keyword.get(opts, :limit))}
          {:stopped, acc} -> {:ok, {:stopped, acc}}
        end
      after
        _ = :telemetry.detach(handler)
      end
    end
  end

  @doc """
  The snapshot of a run that has scanned nothing, for `advance/2`. With
  `leftovers: true` the run counts those as well, to its end.
  """
  @spec new(keyword()) :: map()
  def new(opts \\ []), do: snapshot(empty(opts))

  @doc "Whether the run of `snapshot` counts leftovers."
  @spec leftovers?(map()) :: boolean()
  def leftovers?(snapshot), do: is_map_key(snapshot, "leftovers")

  @doc "The run of `snapshot` without its leftovers, everything else as it was."
  @spec drop_leftovers(map()) :: map()
  def drop_leftovers(snapshot), do: Map.delete(snapshot, "leftovers")

  @doc """
  One hop of a resumable run: scans on from `snapshot` (first `new/0`) and
  returns the new cumulative snapshot, a small JSON map of counts plus the raw
  `last_id` cursor (to store, never to log). `:walked` means the walk is past
  the last note; `:stopped` that a hook ended the hop first.

  Hooks, both 0-arity: `continue?:` is asked before each page, both after
  each NOTE (100 large notes can outlast a hop, a deploy's grace and the job
  timeout; a hop still scans at least one note), and both while the pressure
  gate holds. Otherwise the options of `run/1`.
  """
  @spec advance(map(), keyword()) ::
          {:walked | :stopped, map()} | {:error, :no_maintenance_repo}
  def advance(snapshot, opts \\ []) do
    acc = restore(snapshot)

    with {:ok, {status, acc}} <- scan(opts, acc), do: {status, snapshot(acc)}
  end

  @doc "The summary line of a run that walked every note."
  @spec log_completed(map(), keyword()) :: :ok
  def log_completed(snapshot, extra \\ []), do: log_summary(snapshot, :completed, extra)

  @doc false
  # Records the native peak of this process's crdt_text calls (telemetry
  # handlers run in the emitting process).
  def peak_handler(_event, %{native_peak_bytes: peak}, %{nif: :crdt_text}, pid)
      when pid == self(),
      do: Process.put({__MODULE__, :peak}, peak)

  def peak_handler(_event, _measurements, _meta, _pid), do: :ok

  defp empty do
    Map.merge(empty_tally(:live), %{
      live: 0,
      gone: 0,
      met: 0,
      # The notes created up to `cutoff` (nil before the run began): how many
      # there were then, how many the walk met, how many are left at its end.
      cutoff: nil,
      # Until when the start count waits for a quiet database.
      begin_by: nil,
      # 1 when it gave up waiting: `unmet` then proves nothing.
      counted_under_pressure: 0,
      total: 0,
      met_total: 0,
      total_end: 0,
      last_id: nil,
      trashed: Map.merge(empty_tally(:trashed), %{no_body: 0, total: 0})
    })
  end

  # The key is there only in a run that counts them, and never in the trashed
  # tally: what a user put in the trash is not lost.
  defp empty(opts) do
    if opts[:leftovers],
      do: Map.put(empty(), :leftovers, LeftoverProperties.new()),
      else: empty()
  end

  # What is counted alike for live and trashed notes (`scope`).
  defp empty_tally(scope) do
    %{
      scope: scope,
      scanned: 0,
      kinds: %{},
      compared: 0,
      matched: 0,
      mismatched: 0,
      unexplained: 0,
      classes: %{},
      mismatches: %{},
      mismatch_ids: [],
      tail: %{matched: 0, mismatched: 0, unexplained: 0},
      tail_only: 0,
      null_state_with_content: 0,
      not_projectable: 0,
      empty: 0,
      canvas_blank_with_body: 0,
      reasons: %{},
      frontmatter_lost_comment: 0,
      frontmatter_lost_repeated_key: 0,
      frontmatter_lost_number_text: 0,
      frontmatter_lost_other_text: 0,
      state_only: 0,
      errors: %{},
      decode: %{},
      decode_by_clients: %{}
    }
    |> Map.merge(Map.new(@at_risk, &{&1, 0}))
  end

  # Counted once, before the first page. Notes younger than `settle_s:`
  # (default #{300}) are walked but left out of the coverage numbers: one whose
  # insert was still uncommitted at the count, or stamped by a node whose
  # clock is behind, would be met without being in `total` and hide a gap.
  # So the count waits for the pressure gate, which holds on an app
  # transaction older than 120 s. It waits `begin_wait_ms:` (default 10
  # minutes, over any number of hops) at most, then counts all the same.
  defp begin(opts, %{cutoff: nil} = acc) do
    wait_ms = Keyword.get(opts, :begin_wait_ms, @begin_wait_ms)
    by = acc.begin_by || DateTime.add(DateTime.utc_now(), wait_ms, :millisecond)

    case NoteScan.hold(opts, @label, by) do
      :ok ->
        {:ok, count_start(opts, acc)}

      :stop ->
        {:stopped, %{acc | begin_by: by}}

      {:late, reason} ->
        Logger.warning(
          "body drift audit counted under pressure",
          Metadata.with_category(:warning, :data, reason: reason)
        )

        {:ok, %{count_start(opts, acc) | counted_under_pressure: 1}}
    end
  end

  defp begin(_opts, acc), do: {:ok, acc}

  defp count_start(opts, acc) do
    cutoff = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :settle_s, @settle_s), :second)
    old = where(notes(opts), [n], n.created_at <= ^cutoff)
    %{acc | cutoff: cutoff, total: count(select(old, [n], count(n.id)))}
  end

  # At the end, in one statement, so the three agree.
  defp ending(opts, acc) do
    counted =
      count(
        from(n in notes(opts),
          select: %{
            live: filter(count(n.id), is_nil(n.deleted_at)),
            trashed: filter(count(n.id), not is_nil(n.deleted_at)),
            total_end: filter(count(n.id), n.created_at <= ^acc.cutoff)
          }
        )
      )

    %{
      acc
      | live: counted.live,
        total_end: counted.total_end,
        trashed: %{acc.trashed | total: counted.trashed}
    }
  end

  # `{:walked, acc}` past the last note, `{:stopped, acc}` when the limit or
  # a hook of `advance/2` ended the walk first.
  defp walk(_opts, acc, 0), do: {:stopped, acc}

  defp walk(opts, acc, limit) do
    if NoteScan.asked?(opts, :continue?, true) and NoteScan.hold(opts, @label) == :ok,
      do: walk_page(opts, acc, limit),
      else: {:stopped, acc}
  end

  defp walk_page(opts, acc, limit) do
    batch = NoteScan.positive(opts, :batch, @batch)
    batch = if limit, do: min(batch, limit), else: batch

    case page(opts, acc, batch) do
      [] ->
        {:walked, ending(opts, acc)}

      rows ->
        case tally_page(rows, acc, opts) do
          {:stopped, acc} ->
            {:stopped, acc}

          {:page_done, acc} ->
            Process.sleep(Keyword.get(opts, :pause_ms, @pause_ms))
            walk(opts, acc, limit && limit - length(rows))
        end
    end
  end

  # `last_id` moves with every note, so stopping inside a page loses nothing.
  defp tally_page(rows, acc, opts) do
    Enum.reduce_while(rows, {:page_done, acc}, fn row, {_, acc} ->
      acc = tally(row, acc, opts)

      if NoteScan.go_on?(opts),
        do: {:cont, {:page_done, acc}},
        else: {:halt, {:stopped, acc}}
    end)
  end

  # Every note row, live or trashed: the primary key's own order, so a page
  # reads its `batch` rows and no others.
  defp notes(opts) do
    Enum.reduce(opts, from(n in Note, where: n.kind == "note"), fn
      {:user_id, id}, q when is_binary(id) -> where(q, [n], n.user_id == ^id)
      {:after_id, id}, q when is_binary(id) -> where(q, [n], n.id > ^id)
      _, q -> q
    end)
  end

  # One O(notes) count at each end of the run, never per page.
  defp count(query) do
    Repo.cross_tenant(fn -> Repo.maintenance().one(query, timeout: @count_timeout_ms) end)
  end

  # One keyset page of `{user, vault, note_id, has_tail, counts_in_total}` off
  # the maintenance pool (RLS would hide other tenants): owners
  # (`NoteScan.owned/1`) and tail presence in batched reads, never one per note.
  defp page(opts, acc, batch) do
    query =
      from(n in notes(opts),
        order_by: n.id,
        limit: ^batch,
        select: {n.user_id, n.vault_id, {n.id, n.created_at}}
      )

    query = if acc.last_id, do: where(query, [n], n.id > ^acc.last_id), else: query

    rows = NoteScan.owned(query)
    ids = Enum.map(rows, fn {_user, _vault, {id, _created}} -> id end)

    tails =
      Repo.cross_tenant(fn ->
        Repo.maintenance().all(
          from(l in CrdtUpdateLog, where: l.note_id in ^ids, distinct: true, select: l.note_id)
        )
      end)
      |> MapSet.new()

    Enum.map(rows, fn {user, vault, {id, created}} ->
      {user, vault, id, MapSet.member?(tails, id), DateTime.compare(created, acc.cutoff) != :gt}
    end)
  end

  defp tally({user, vault, note_id, tail?, in_total?}, acc, opts) do
    acc = met(acc, note_id, in_total?)

    # A raise is counted as `:error` for this note and the run goes on.
    acc =
      case NoteScan.safe(fn -> NoteScan.read_note(user, vault, note_id) end) do
        # Live or trashed as of the row that holds the body.
        %Note{deleted_at: nil} = note ->
          tally_note(acc, note, user, tail?)

        %Note{content_ciphertext: nil} ->
          %{acc | trashed: bump(acc.trashed, :no_body)}

        %Note{} = note ->
          %{acc | trashed: tally_note(acc.trashed, note, user, tail?)}

        # Whose it is cannot be told: a live error, so it fails a gate.
        {:error, reason} ->
          if NoteScan.gone?(note_id), do: bump(acc, :gone), else: unreadable(acc, reason, note_id)
      end

    every = NoteScan.positive(opts, :progress_every, @progress_every)
    if rem(acc.met, every) == 0, do: progress(acc)
    acc
  end

  defp met(acc, note_id, in_total?) do
    acc = %{bump(acc, :met) | last_id: note_id}
    if in_total?, do: bump(acc, :met_total), else: acc
  end

  defp tally_note(tally, note, user, tail?) do
    case NoteScan.safe(fn -> check(note, user, tail?, is_map_key(tally, :leftovers)) end) do
      {:ok, outcome} ->
        tally |> record(outcome, note.id) |> leftovers(outcome, note) |> bump(:scanned)

      {:error, reason} ->
        unreadable(tally, reason, note.id)
    end
  end

  defp unreadable(acc, reason, note_id) do
    seen = acc.errors |> Map.values() |> Enum.sum()
    :ok = warn_gate(seen, gate_name(acc, :unreadable), note_id, reason_label: reason)
    bump(%{acc | errors: Map.update(acc.errors, reason, 1, &(&1 + 1))}, :scanned)
  end

  defp check(note, user, tail?, leftovers?) do
    with {:ok, plain} <- decrypt(Crypto.decrypt_note_fields_stored(note, user)),
         {:ok, state} <- decrypt(Crypto.decrypt_crdt_state(note, user)),
         plain = Location.with_keyless_path(user, plain),
         {:ok, outcome} <- compare_note(plain, state, tail?),
         {:ok, outcome} <- cause_facts(outcome, plain, user) do
      # The text stops here: what is tallied runs outside `NoteScan.safe/1`,
      # and an error there is stored with its arguments.
      {text, outcome} = Map.pop(outcome, :text)

      if leftovers? and CrdtText.kind(plain.path) == :text and (is_binary(state) or tail?) do
        only_in_body = only_in_body(plain, outcome.class, text)
        found = find_leftovers(plain, state, tail?, user, only_in_body)
        {:ok, Map.put(outcome, :leftovers, found)}
      else
        {:ok, outcome}
      end
    end
  end

  # What tells the cause of an unexplained note, without a word of it.
  defp cause_facts(%{class: :unexplained, text: text} = outcome, plain, user) do
    with {:ok, key} <- decrypt(Crypto.dek_content_hash_key(user)) do
      stored = plain.content || ""

      hash_of =
        cond do
          DriftedBody.stored?(plain, text, key) -> :state
          DriftedBody.stored?(plain, stored, key) -> :body
          true -> :neither
        end

      facts = Map.put(changed(outcome.kind, text, stored), :hash_of, hash_of)
      {:ok, Map.update!(outcome, :why, &Map.merge(&1, facts))}
    end
  end

  defp cause_facts(outcome, _plain, _user), do: {:ok, outcome}

  defp changed(:text, text, stored) do
    %{state: state, body: body} = DriftReason.changed(text, stored)
    %{changed_state: labels(state), changed_body: labels(body)}
  end

  defp changed(:canvas, _text, _stored), do: %{}

  # Read apart from the compare, under its own rescue: a tail row this cannot
  # read must not fail the drift compare.
  defp find_leftovers(note, state, tail?, user, only_in_body) do
    found =
      NoteScan.safe(fn ->
        with {:ok, doc} <-
               CrdtPersistence.strict_doc(state, user, note.id, tail(note, tail?, user)),
             do: {:ok, LeftoverProperties.find(doc, only_in_body)}
      end)

    case found do
      {:ok, found} -> found
      {:error, _} -> :unreadable
    end
  end

  defp tail(_note, false, _user), do: []

  defp tail(note, true, user),
    do: Repo.with_tenant!(user.id, fn -> CrdtPersistence.tail_rows(note.id, note.vault_id) end)

  # The names the stored body shows and the state's text does not, which are
  # counted as `properties_only_in_body`.
  defp only_in_body(note, :unexplained, text),
    do: DriftReason.only_in_body(text, note.content || "")

  defp only_in_body(_note, _class, _text), do: []

  defp leftovers(acc, %{leftovers: found}, note),
    do:
      Map.update!(
        acc,
        :leftovers,
        &LeftoverProperties.add(&1, found, note.user_id, note.vault_id)
      )

  defp leftovers(acc, _outcome, _note), do: acc

  # No path, no kind: a markdown note would pass as "not projectable".
  defp compare_note(%Note{path: nil}, _state, _tail?), do: {:error, :no_path}

  defp compare_note(%Note{} = plain, state, tail?) do
    # B3: `content` came from the state too, so it would count as a match.
    state_only? = BodyStamp.stamped?(plain.content_ciphertext)
    content = plain.content || ""
    kind = CrdtText.kind(plain.path)

    base = %{
      kind: kind || :other,
      age: age(plain.created_at),
      bytes: byte_size(content),
      bucket: size_bucket(byte_size(content))
    }

    if state_only?,
      do: {:ok, Map.put(base, :class, :state_only)},
      else: compare(base, kind, state, tail?, plain)
  end

  defp age(created) do
    [before, since] = @ages
    if DateTime.compare(created, @age_cut) == :lt, do: before, else: since
  end

  defp decrypt({:ok, value}), do: {:ok, value}
  defp decrypt(_), do: {:error, :decrypt}

  defp compare(base, kind, state, tail?, plain) do
    case BodyDrift.uncompared(kind, state, tail?, plain.content || "") do
      nil -> derive_compare(base, kind, state, tail?, plain)
      class -> {:ok, Map.put(base, :class, class)}
    end
  end

  defp derive_compare(base, kind, state, tail?, plain) do
    content = plain.content || ""
    Process.delete({__MODULE__, :peak})
    t0 = System.monotonic_time(:microsecond)

    with {:ok, class, text, clients} <-
           BodyDrift.derive_classify(kind, state, content, plain.id, plain.version) do
      us = System.monotonic_time(:microsecond) - t0
      peak = Process.get({__MODULE__, :peak}, 0)

      why = why(class, text, content, kind, state)

      {:ok,
       Map.merge(base, %{
         class: class,
         why: why,
         text: text,
         tail?: tail?,
         us: us,
         peak: peak,
         clients: clients
       })}
    end
  end

  # Only for a mismatch, so its extra parses cost a run nothing.
  defp why(:match, _text, _content, _kind, _state), do: nil

  # Every character is in the state, so no save drops any.
  defp why(:frontmatter_quotes_only, text, content, kind, state),
    do: %{why(:unexplained, text, content, kind, state) | at_risk: false}

  defp why(_class, text, content, :text, state) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    {_order, values} = CrdtBridge.frontmatter_of(doc)
    held = Map.keys(values) ++ Map.keys(CrdtBridge.raw_frontmatter_of(doc))
    DriftReason.of(text, content, :text, held)
  end

  defp why(_class, text, content, :canvas, state) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)

    text
    |> DriftReason.of(content, :canvas)
    |> Map.put(:device_empty, CanvasCodec.empty?(doc))
  end

  defp record(acc, %{kind: kind, bytes: bytes} = o, note_id) do
    acc = %{
      acc
      | kinds: Map.update(acc.kinds, kind, {1, bytes}, fn {n, b} -> {n + 1, b + bytes} end)
    }

    case o.class do
      :other ->
        bump(acc, :not_projectable)

      :empty ->
        bump(acc, :empty)

      :tail_only ->
        %{acc | tail_only: acc.tail_only + 1}

      :state_only ->
        bump(acc, :state_only)

      :null_state_with_content ->
        gate(acc, :null_state_with_content, o, note_id)

      c ->
        # How many notes of its reason came before this one, for the log's cap.
        o = Map.put(o, :seen, reason_count(acc, o))

        acc
        |> timing(o)
        |> shown_empty(c, o, note_id)
        |> at_risk(o.why)
        |> reason(o)
        |> stored_only(c, o, note_id)
        |> outcome(c, o, note_id)
    end
  end

  # Why each unexplained note differs, with or without a tail: no cap, so the
  # reasons add up to `unexplained` plus `tail.unexplained`.
  defp reason(acc, %{class: :unexplained} = o) do
    label = reason_label(o.kind, o.why.drift_reason, o.age)
    %{acc | reasons: Map.update(acc.reasons, label, 1, &(&1 + 1))}
  end

  defp reason(acc, _explained), do: acc

  defp reason_count(acc, %{class: :unexplained, kind: kind, why: %{drift_reason: reason}}),
    do: Enum.sum(for age <- @ages, do: Map.get(acc.reasons, reason_label(kind, reason, age), 0))

  defp reason_count(_acc, _explained), do: 0

  # A string from the start: a hop restores it from JSON as one.
  defp reason_label(kind, reason, age), do: "#{kind}.#{reason}.#{age}"

  @doc "Every `{label, tags}` the reasons can be counted under, for the gauges."
  # No @spec, same reason as `errors/1`.
  def reason_labels do
    for kind <- [:canvas, :text],
        reason <- DriftReason.reasons(kind),
        age <- @ages,
        do: {reason_label(kind, reason, age), %{kind: kind, reason: reason, age: age}}
  end

  @doc "The counts of what only the stored body holds, live and trashed alike."
  # No @spec, same reason as `errors/1`.
  def at_risk_counts, do: @at_risk

  defp at_risk(acc, nil), do: acc

  defp at_risk(acc, why) do
    reason = why.drift_reason
    properties = Map.get(why, :properties_only_in_body, 0)
    property? = properties > 0

    Enum.reduce(
      [
        at_risk: count_if(why.at_risk),
        canvas_shown_empty: count_if(shown_empty?(why)),
        canvas_board_only_in_body: count_if(reason == :board_only_in_body),
        canvas_board_beside_keys: count_if(reason == :board_only_in_body and why.keys_only),
        canvas_cards_only_in_body: count_if(reason == :cards_only_in_body),
        property_only_in_body: count_if(property?),
        property_and_text_differ: count_if(property? and reason != :property_only_in_body),
        properties_unreadable: count_if(Map.get(why, :properties_unreadable, false)),
        properties_only_in_body: properties,
        properties_unshown: Map.get(why, :properties_unshown, 0)
      ],
      acc,
      fn {key, n}, acc -> Map.update!(acc, key, &(&1 + n)) end
    )
  end

  defp shown_empty?(why) do
    Map.get(why, :device_empty, false) and
      why.nodes_body + why.edges_body + why.nodes_state + why.edges_state > 0
  end

  # No gate names these boards, so a repaired one could not be traced. A note
  # that fails a gate says `device_empty` on that line.
  defp shown_empty(acc, class, %{why: why} = o, note_id)
       when class not in @no_shown_empty_line do
    if shown_empty?(why) and acc.canvas_shown_empty < @max_logged_at_risk do
      :ok =
        warn_note(
          "body drift audit canvas shown empty",
          gate_name(acc, :canvas_shown_empty),
          note_id,
          facts(o)
        )
    end

    acc
  end

  defp shown_empty(acc, _class, _o, _note_id), do: acc

  defp count_if(true), do: 1
  defp count_if(false), do: 0

  # Text only `content_ct` holds: counted with or without a tail.
  defp stored_only(acc, class, o, note_id) when class in @only_stored,
    do: gate(acc, class, o, note_id)

  defp stored_only(acc, _class, _o, _note_id), do: acc

  defp gate(acc, gate, o, note_id) do
    :ok = warn_mismatch(Map.fetch!(acc, gate), gate_name(acc, gate), o, note_id)
    bump(acc, gate)
  end

  defp outcome(acc, class, %{tail?: true} = o, note_id) do
    tail =
      case class do
        :match ->
          bump(acc.tail, :matched)

        :unexplained ->
          :ok = warn_mismatch(o.seen, gate_name(acc, :tail_unexplained), o, note_id)

          acc.tail |> bump(:mismatched) |> bump(:unexplained)

        _explained ->
          bump(acc.tail, :mismatched)
      end

    %{acc | tail: tail}
  end

  defp outcome(acc, :match, _o, _note_id),
    do: %{acc | compared: acc.compared + 1, matched: acc.matched + 1}

  defp outcome(acc, class, o, note_id) do
    acc = %{
      acc
      | compared: acc.compared + 1,
        mismatched: acc.mismatched + 1,
        classes: Map.update(acc.classes, class, 1, &(&1 + 1))
    }

    if class == :unexplained, do: unexplained(acc, o, note_id), else: acc
  end

  defp bump(map, key), do: Map.update!(map, key, &(&1 + 1))

  defp unexplained(acc, o, note_id) do
    :ok = warn_mismatch(o.seen, gate_name(acc, :unexplained), o, note_id)

    %{
      acc
      | unexplained: acc.unexplained + 1,
        mismatches: Map.update(acc.mismatches, {o.kind, o.bucket}, 1, &(&1 + 1)),
        mismatch_ids:
          if(acc.unexplained < @max_mismatch_ids,
            do: [HMAC.hash_id(note_id) | acc.mismatch_ids],
            else: acc.mismatch_ids
          )
    }
  end

  defp gate_name(%{scope: :live}, gate), do: gate
  defp gate_name(%{scope: :trashed}, gate), do: "trashed_#{gate}"

  defp warn_mismatch(seen, gate, o, note_id),
    do: warn_gate(seen, gate, note_id, facts(o), max_logged(o))

  defp facts(o),
    do: [kind: o.kind, size_bucket: o.bucket, created: o.age] ++ Map.to_list(o[:why] || %{})

  # Text notes, and cards only the stored body holds, are what may be lost: they
  # get room of their own, so no number of alike canvases can crowd them out.
  defp max_logged(%{class: :unexplained, kind: :text}), do: @max_logged_at_risk

  defp max_logged(%{why: %{drift_reason: reason}})
       when reason in [:board_only_in_body, :cards_only_in_body],
       do: @max_logged_at_risk

  defp max_logged(_o), do: @max_logged_per_gate

  # `seen`: how many notes failed this gate, for this reason, before it.
  defp warn_gate(seen, gate, note_id, extra, max \\ @max_logged_per_gate)
  defp warn_gate(seen, _gate, _note_id, _extra, max) when seen >= max, do: :ok

  defp warn_gate(_seen, gate, note_id, extra, _max),
    do: warn_note("body drift audit mismatch", gate, note_id, extra)

  defp warn_note(message, gate, note_id, extra) do
    Logger.warning(
      message,
      Metadata.with_category(
        :warning,
        :data,
        [note_hmac: HMAC.hash_id(note_id), reason: gate] ++ extra
      )
      |> Metadata.ship_to_loki()
    )
  end

  defp timing(acc, %{us: us, peak: peak, bucket: bucket, clients: clients}) do
    %{
      acc
      | decode: Map.update(acc.decode, bucket, bin(us, peak), &add_bin(&1, us, peak)),
        decode_by_clients:
          Map.update(
            acc.decode_by_clients,
            client_bucket(clients),
            bin(us, peak),
            &add_bin(&1, us, peak)
          )
    }
  end

  # Log2 microsecond bins: bounded memory over any number of notes.
  defp bin(us, peak), do: add_bin(%{bins: %{}, n: 0, max_us: 0, peak: 0}, us, peak)

  defp add_bin(h, us, peak) do
    b = bin_of(us)

    %{
      h
      | bins: Map.update(h.bins, b, 1, &(&1 + 1)),
        n: h.n + 1,
        max_us: max(h.max_us, us),
        peak: max(h.peak, peak)
    }
  end

  defp bin_of(us) when us <= 1, do: 0
  defp bin_of(us), do: ceil(:math.log2(us))

  defp summary(%{bins: bins, n: n, max_us: max_us, peak: peak}) do
    sorted = Enum.sort(bins)

    %{
      notes: n,
      p50_us: pct(sorted, n, 0.5),
      p99_us: pct(sorted, n, 0.99),
      max_us: max_us,
      peak_bytes: peak
    }
  end

  defp pct(sorted, n, p) do
    target = max(1, ceil(n * p))

    Enum.reduce_while(sorted, 0, fn {b, count}, seen ->
      if seen + count >= target, do: {:halt, {:bin, 2 ** b}}, else: {:cont, seen + count}
    end)
    |> case do
      {:bin, us} -> us
      _ -> 0
    end
  end

  defp finish(%{leftovers: tally} = acc),
    do:
      acc
      |> Map.delete(:leftovers)
      |> finish()
      |> Map.put(:leftovers, Map.new(LeftoverProperties.counts(tally)))

  defp finish(acc), do: %{finish_tally(acc) | trashed: finish_tally(acc.trashed)}

  defp finish_tally(acc) do
    %{
      acc
      | kinds: Map.new(acc.kinds, fn {k, {n, b}} -> {k, %{notes: n, bytes: b}} end),
        mismatch_ids: Enum.reverse(acc.mismatch_ids),
        decode: Map.new(acc.decode, fn {k, h} -> {k, summary(h)} end),
        decode_by_clients: Map.new(acc.decode_by_clients, fn {k, h} -> {k, summary(h)} end)
    }
  end

  defp size_bucket(bytes) do
    Enum.find_value(@size_buckets, ">10MB", fn {max, name} -> if bytes < max, do: name end)
  end

  defp client_bucket(n) do
    Enum.find_value(@client_buckets, "1000+", fn {max, name} -> if n <= max, do: name end)
  end

  # The resumable part of the accumulator: every count the summary line and
  # the metrics report. Timings, kinds and the hashed id list are `run/1`'s
  # alone (an unexplained id is logged when it is found).
  @counters ~w(scanned compared matched mismatched unexplained tail_only null_state_with_content
               not_projectable empty canvas_blank_with_body
               frontmatter_lost_comment frontmatter_lost_repeated_key
               frontmatter_lost_number_text frontmatter_lost_other_text)a ++ @at_risk
  # Of the whole walk, not of live or trashed notes.
  @walk ~w(live gone met total met_total total_end counted_under_pressure)a
  @trashed_only ~w(no_body total)a
  @tail ~w(matched mismatched unexplained)a

  defp snapshot(acc) do
    acc
    |> snapshot_tally(@walk)
    |> Map.merge(%{
      "cutoff" => acc.cutoff && DateTime.to_iso8601(acc.cutoff),
      "begin_by" => acc.begin_by && DateTime.to_iso8601(acc.begin_by),
      "last_id" => acc.last_id,
      "trashed" => snapshot_tally(acc.trashed, @trashed_only)
    })
    |> with_leftovers("leftovers", acc[:leftovers])
  end

  defp with_leftovers(map, _key, nil), do: map
  defp with_leftovers(map, key, tally), do: Map.put(map, key, tally)

  defp snapshot_tally(acc, more) do
    acc
    |> Map.take([:state_only | @counters] ++ more)
    |> Map.new(fn {key, n} -> {to_string(key), n} end)
    |> Map.merge(%{
      "tail" => by_label(acc.tail),
      "classes" => by_label(acc.classes),
      "reasons" => acc.reasons,
      "errors" => by_label(acc.errors)
    })
  end

  @doc """
  Whether `snapshot` has every count this build reports, the trashed notes'
  included. One an older build stored lacks the newer gates, so it can neither
  pass nor be resumed.
  """
  @spec complete?(map()) :: boolean()
  def complete?(snapshot),
    do: has?(snapshot, @walk) and has?(snapshot["trashed"] || %{}, @trashed_only)

  defp has?(tally, more), do: Enum.all?(@counters ++ more, &is_map_key(tally, to_string(&1)))

  defp restore(snapshot) do
    empty = empty()

    empty
    |> restore_tally(snapshot, @walk)
    |> Map.merge(%{
      cutoff: restore_time(snapshot["cutoff"]),
      begin_by: restore_time(snapshot["begin_by"]),
      last_id: snapshot["last_id"],
      trashed: restore_tally(empty.trashed, snapshot["trashed"], @trashed_only)
    })
    |> with_leftovers(:leftovers, snapshot["leftovers"])
  end

  defp restore_time(nil), do: nil

  defp restore_time(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    at
  end

  defp restore_tally(acc, snapshot, more) do
    acc
    |> Map.merge(Map.new(@counters ++ more, &{&1, Map.fetch!(snapshot, to_string(&1))}))
    |> Map.merge(%{
      # Not in `@counters`: a run from before the count met no such note, so
      # it is not dropped as an older build's (`complete?/1`).
      state_only: Map.get(snapshot, "state_only", 0),
      tail: Map.new(@tail, &{&1, Map.fetch!(snapshot["tail"], to_string(&1))}),
      # Labels stay strings: `by_label/1` merges them with this hop's atoms.
      classes: snapshot["classes"],
      reasons: snapshot["reasons"],
      errors: snapshot["errors"]
    })
  end

  defp by_label(counts) do
    Enum.reduce(counts, %{}, fn {label, n}, acc ->
      Map.update(acc, to_string(label), n, &(&1 + n))
    end)
  end

  defp progress(acc) do
    Logger.info(
      "body drift audit progress",
      DataMigration.progress_metadata(counts(snapshot(acc)))
    )
  end

  defp log_summary(snapshot, result, extra \\ []) do
    Logger.info(
      "body drift audit done",
      DataMigration.progress_metadata([result: result] ++ counts(snapshot) ++ extra)
    )
  end

  @doc """
  A snapshot's counts as log metadata: numbers, class names and an HMAC'd
  cursor. The trashed notes' are the same names with `trashed_` in front.
  """
  @spec counts(map()) :: keyword()
  def counts(%{"trashed" => trashed} = snapshot) do
    [
      total: snapshot["total"],
      total_end: snapshot["total_end"],
      met: snapshot["met"],
      unmet: unmet(snapshot),
      counted_under_pressure: snapshot["counted_under_pressure"],
      gone: snapshot["gone"],
      live: snapshot["live"]
    ] ++
      tally_counts(snapshot) ++
      [trashed_total: trashed["total"], trashed_no_body: trashed["no_body"]] ++
      trashed_counts(trashed) ++
      leftover_counts(snapshot) ++
      [last_id_hmac: snapshot["last_id"] && HMAC.hash_id(snapshot["last_id"])]
  end

  @doc "The leftovers of a snapshot, none for a run that did not count them."
  @spec leftover_counts(map()) :: keyword(non_neg_integer())
  def leftover_counts(%{"leftovers" => tally}), do: LeftoverProperties.counts(tally)
  def leftover_counts(_snapshot), do: []

  @doc "The coverage gate: notes there when the run began that the walk has not met."
  # No @spec, same reason as `errors/1`.
  def unmet(snapshot), do: snapshot["total"] - snapshot["met_total"]

  @trashed_keys Map.new(
                  ~w(scanned compared matched mismatched unexplained tail_matched
                     tail_mismatched tail_unexplained tail_only state_only not_projectable empty null_state
                     canvas_blank_with_body frontmatter_lost_comment
                     frontmatter_lost_repeated_key frontmatter_lost_number_text
                     frontmatter_lost_other_text unreadable classes drift_reasons
                     error_reasons)a ++ @at_risk,
                  &{&1, :"trashed_#{&1}"}
                )

  defp trashed_counts(tally),
    do: Enum.map(tally_counts(tally), fn {key, n} -> {Map.fetch!(@trashed_keys, key), n} end)

  defp tally_counts(snapshot) do
    [
      scanned: snapshot["scanned"],
      compared: snapshot["compared"],
      matched: snapshot["matched"],
      mismatched: snapshot["mismatched"],
      unexplained: snapshot["unexplained"],
      tail_matched: snapshot["tail"]["matched"],
      tail_mismatched: snapshot["tail"]["mismatched"],
      tail_unexplained: tail_unexplained(snapshot),
      tail_only: snapshot["tail_only"],
      state_only: Map.get(snapshot, "state_only", 0),
      not_projectable: snapshot["not_projectable"],
      empty: snapshot["empty"],
      null_state: snapshot["null_state_with_content"],
      canvas_blank_with_body: snapshot["canvas_blank_with_body"],
      frontmatter_lost_comment: snapshot["frontmatter_lost_comment"],
      frontmatter_lost_repeated_key: snapshot["frontmatter_lost_repeated_key"],
      frontmatter_lost_number_text: snapshot["frontmatter_lost_number_text"],
      frontmatter_lost_other_text: snapshot["frontmatter_lost_other_text"],
      unreadable: errors(snapshot),
      classes: labels(snapshot["classes"]),
      drift_reasons: labels(snapshot["reasons"]),
      error_reasons: labels(snapshot["errors"])
    ] ++ Enum.map(@at_risk, &{&1, snapshot[to_string(&1)]})
  end

  @doc "How many notes of a snapshot could not be read."
  # No @spec: dialyzer types the sum of an untyped map's values as `number()`.
  def errors(snapshot), do: snapshot["errors"] |> Map.values() |> Enum.sum()

  @doc "How many notes had update-log rows on top of their state (compared apart)."
  # No @spec, same reason as `errors/1`.
  def tail(%{"tail" => tail}), do: tail["matched"] + tail["mismatched"]

  @doc "How many of those mismatch with no known cause."
  @spec tail_unexplained(map()) :: non_neg_integer()
  def tail_unexplained(%{"tail" => tail}), do: tail["unexplained"]

  defp labels(counts), do: Enum.map_join(Enum.sort(counts), " ", fn {k, n} -> "#{k}=#{n}" end)
end
