defmodule Engram.Workers.CrdtBloatSweep do
  @moduledoc """
  Whole-population measurement of CRDT doc bloat (#1706), hourly.

  `Engram.Notes.CrdtCheckpoint` emits a per-checkpoint bloat sample, but that
  stream is biased in two ways that make it the wrong thing to size the database
  against. It only sees notes that were OPENED, and it re-samples a frequently
  synced note on every open — so the distribution it describes is "notes people
  touch", weighted by how often they touch them. In prod 99% of rooms are
  handshake-minted rather than edit-minted, and at ~390 rooms/day a p99 over the
  live histogram needs weeks to mean anything.

  This sweep answers the question the checkpoint stream cannot: across EVERY
  stored note, how far does `crdt_state` run ahead of the content it encodes.

  Hourly because it publishes `last_value` gauges, which live only on the node
  that ran the job: a task replacement clears them, leaving "No data" until the
  next run. See the staleness contract in `Engram.PromEx.Crdt`.

  ## It never decrypts anything

  A stored ciphertext is its payload plus a fixed 16-byte tag
  (`Engram.Crypto.Envelope.tag_bytes/0`); the nonce lives in its own column.
  So `octet_length(col) - tag_bytes()` is the exact STORED payload size, and the
  whole measurement is column lengths — no DEK lookup, no key material, no
  plaintext in memory, and one aggregate query rather than a walk. The fixed
  overhead cancels in the ratio anyway; it is subtracted so the reported BYTE
  totals are true stored sizes rather than sizes plus a per-row constant.

  ## The gauges report STORED bytes (#1872 R2)

  Content and `crdt_state` are compressed before encryption (format 1), so the
  payload is no longer the text size: a compressed row reports its zstd size, a
  format 1 raw row its plaintext plus the 1-byte format prefix, a format 0 row
  its plaintext size. That is what the page cache and disk actually hold, which
  is what these gauges are for. Metric names are unchanged (dashboards). The
  `state/content` ratio is only a like-for-like bloat measure once both columns
  of a note share a format, i.e. after the backfill; until then it mixes
  compressed and plain rows.

  ### `octet_length` does NOT de-TOAST, despite looking like it must

  Worth stating because the opposite is the intuitive reading, and it was
  asserted confidently in review of this worker before anyone measured it.

  `byteaoctetlen` calls `toast_raw_datum_size()`, which reads `va_rawsize`
  straight out of the TOAST pointer — no chunk fetch. So this aggregate touches
  the heap only, and its cost scales with ROW COUNT, not with the size of the
  state being measured. Measured on PG 18, 300 rows x 32 KB bytea, all
  out-of-line:

      sum(octet_length(b))    shared hit=2
      sum(pg_column_size(b))  shared hit=2
      sum(get_byte(b, 0))     shared hit=1502   <- an actual de-TOAST

  `pg_column_size/1` is therefore NOT a cheaper alternative; it reads the same
  varlena header and measured identically. The only reason to prefer one is
  which number you want — raw plaintext bytes versus on-disk compressed bytes
  — and for AES-GCM ciphertext (incompressible, stored EXTERNAL) those differ
  by about four bytes anyway.

  ## Scope

  The population is every live `kind='note'` row, not only those carrying CRDT
  state — `state_bytes_total / content_bytes_total` is sold as the
  reclaimable-storage estimate #609 sizes against, and scoping it to rows WITH
  state would drop the cohort migration 20260706210000 left with a NULL
  `crdt_state` that nothing re-seeds (see `CrdtCheckpoint`), reporting a ratio
  higher than the database's. `notes_with_state` reports that split.

  `kind='note'` is explicit rather than implied. Folder rows live in the same
  table and are allowed a NULL `content_ciphertext`; nothing stops one acquiring
  CRDT state, and it would enter the population as `content_bytes = 0`.

  ## A rolling key window, a reading per completed cycle

  Once `NoteSizes` is done, each run reads the next `window_rows/0` rows of
  `note_index_state` in key order from a persisted cursor (`Engram.Maintenance.Cursor`)
  and adds their partial sums to the cycle's running totals, so a run costs
  O(window), not O(every note) (12-03 audit F7: the whole-table aggregate ran
  1.6 to 2.5 s hourly in prod 2026-12, and sorts every row for its
  percentiles). A run that reads a short window reached the end: the cycle
  is complete, its totals become the published reading and the cursor wraps.
  Every run publishes the last COMPLETED cycle, never a partial one (a
  partial cycle would report a fraction of the database as all of it); before
  the first cycle completes there is no reading and the gauges keep theirs
  (the event carries them as nil: Peep records 1 for an absent key).
  `measured_at_unix` is when that cycle completed. Every run also sends
  `last_run_at_unix` (a heartbeat) and `cycle_rows_read` (rows read so far
  in the open cycle, 0 on the run that completes one), so a stalled sweep
  shows within an hour rather than a cycle.

  Counts, byte sums and the max add across windows exactly. Percentiles do
  not: a cycle of one window reports them exactly (`percentile_cont`), a
  cycle of several from a histogram of 1% log-spaced ratio buckets, so within
  about 0.5%. The wide path (before `NoteSizes`) still reads every live note
  in one run.

  ## Percentiles exclude trivially small notes

  Ratio percentiles are computed only over notes above
  `Engram.Notes.CrdtBloat.min_content_bytes/0`; `notes_measured` reports that
  denominator alongside `notes`. Byte totals stay over the full population —
  those are real storage no matter how small the note. The staging measurement
  that forced this split is recorded in `CrdtBloat`.

  ## Freshness

  `measured_at_unix` rides along with every reading so a consumer can tell a
  frozen gauge from a current one. Without it a sweep that has been failing for
  a week is indistinguishable, on every panel, from one that ran a minute ago.

  ## Why it refuses rather than reporting zero

  `notes` carries RLS. Where enforcement is on and no maintenance pool is
  configured, this query returns zero rows — and a sweep that reports "0 notes,
  ratio 0" is indistinguishable from a healthy empty database. That is a lying
  oracle, and the gauges it writes would be believed. Same guard, and same
  reasoning, as `Engram.Workers.OrphanSweep`.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 1

  import Ecto.Query

  alias Engram.Crypto.{Envelope, HMAC}
  alias Engram.DataMigrations.NoteSizes
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.{CrdtBloat, Note, NoteBody}
  alias Engram.Repo

  require Logger

  @typedoc """
  One sweep reading.

  Spelled out rather than `map()` because dialyzer then catches a key renamed
  here and not at the call site. It does NOT catch a measurement added without a
  matching PromEx gauge — nothing does; `Engram.PromEx.CrdtTest` asserts a
  hardcoded key list, so both have to be edited by hand.
  """
  @type measurements :: %{
          optional(:notes_save_rate_over_threshold) => non_neg_integer(),
          optional(:save_rate_max_per_hour) => non_neg_integer(),
          notes: non_neg_integer(),
          notes_with_state: non_neg_integer(),
          notes_measured: non_neg_integer(),
          bloat_ratio_p50: float(),
          bloat_ratio_p90: float(),
          bloat_ratio_p99: float(),
          bloat_ratio_max: float(),
          state_bytes_total: non_neg_integer(),
          content_bytes_total: non_neg_integer(),
          notes_over_threshold: non_neg_integer(),
          measured_at_unix: integer(),
          last_run_at_unix: integer(),
          cycle_rows_read: non_neg_integer()
        }

  @typedoc "A run before the first cycle completed: the save rate and the run gauges."
  @type no_cycle :: %{
          optional(:notes_save_rate_over_threshold) => non_neg_integer(),
          optional(:save_rate_max_per_hour) => non_neg_integer(),
          last_run_at_unix: integer(),
          cycle_rows_read: non_neg_integer()
        }

  @event [:engram, :crdt, :state_sweep]

  # A completed cycle's reading (`last_cycle/0`), and with the save-rate
  # pair every gauge the event feeds (`Engram.PromEx.Crdt`), each unset. The
  # run pair (`last_run_at_unix`, `cycle_rows_read`) is set on every run.
  @reading_keys ~w(notes notes_with_state notes_measured bloat_ratio_p50 bloat_ratio_p90
                   bloat_ratio_p99 bloat_ratio_max state_bytes_total content_bytes_total
                   notes_over_threshold measured_at_unix)a
  @save_rate_keys [:notes_save_rate_over_threshold, :save_rate_max_per_hour]
  @unset_gauges Map.new(@reading_keys ++ @save_rate_keys, &{&1, nil})

  # With no baseline, the first window is the last hour plus slack.
  @first_window_s 3_900

  # Matches the `>5x` panel on the engram-crdt dashboard. Changing it here
  # without changing the `le` bucket there makes the two disagree silently.
  @bloat_threshold 5

  # ponytail: the per-note bloat lines (`log_bloated_notes/2`) rank only the
  # worst 1,000 over-threshold notes; an account outside them goes unnamed
  # until worse ones are fixed. The count gauge still sees all of them.
  @bloat_log_scan 1_000

  # Rows of `note_index_state` one sweep reads (see "A rolling key window").
  @window_rows 50_000
  @window_cursor "crdt_bloat_sweep:window"
  @cycle_cursor "crdt_bloat_sweep:cycle"

  # Histogram buckets for the cross-window percentiles: bucket `b` holds
  # ratios in [1.01^b, 1.01^(b+1)); "z" holds ratio 0.
  @bucket_base 1.01

  @doc false
  def window_rows, do: Application.get_env(:engram, :crdt_bloat_window_rows, @window_rows)

  # Both halves are needed. `timeout/1` bounds the JOB; Ecto bounds the QUERY
  # separately and defaults to 15s, so a job budget alone would still have this
  # die mid-scan on a large table with nothing but a DBConnection error and a
  # discard to show for it.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case measure_and_emit() do
      {:error, :tenancy_unsafe} = err -> err
      _measurements -> :ok
    end
  end

  @doc """
  Run the aggregate and emit `[:engram, :crdt, :state_sweep]`.

  Public so the sweep can be triggered by hand against a real database without
  waiting for a cron slot. Returns the measurements map, or
  `{:error, :tenancy_unsafe}`.

  The refuse-guard lives HERE rather than in `perform/1` on purpose. It was in
  the caller, which left the advertised hand-invocation route bypassing it: one
  `iex` call on a SaaS node with RLS enforced and no maintenance pool would
  write `notes=0, ratio=0` into gauges that never expire, and they would be
  re-served on every scrape until the next sweep — the exact lying oracle the
  guard exists to prevent, reachable through the documented entry point.
  """
  @spec measure_and_emit() :: measurements() | no_cycle() | {:error, :tenancy_unsafe}
  def measure_and_emit do
    Repo.maintenance_only(
      "crdt_bloat_sweep",
      "RLS enforcement could not be ruled out and no maintenance pool is configured, so " <>
        "the notes read would return zero rows and the sweep would report an empty " <>
        "database as a healthy one",
      &do_measure_and_emit/0
    )
  end

  defp do_measure_and_emit do
    measurements = measure()

    # Peep records 1 for a measurement key ABSENT from the event
    # (`Engram.PromEx.StorageTest`) and skips a nil one. A run with no
    # completed cycle, or no save-rate baseline, must leave those gauges at
    # their last value, so every gauge key goes out, nil when unmeasured:
    # an omitted key would publish notes = 1 and measured_at_unix = 1.
    :telemetry.execute(@event, Map.merge(@unset_gauges, measurements), %{})

    _ = if Map.has_key?(measurements, :notes), do: log_reading(measurements)

    measurements
  end

  defp log_reading(measurements) do
    Logger.info(
      "crdt_bloat_sweep notes=#{measurements.notes} with_state=#{measurements.notes_with_state} measured=#{measurements.notes_measured} p50=#{fmt(measurements.bloat_ratio_p50)} " <>
        "p90=#{fmt(measurements.bloat_ratio_p90)} p99=#{fmt(measurements.bloat_ratio_p99)} " <>
        "max=#{fmt(measurements.bloat_ratio_max)} over_threshold=#{measurements.notes_over_threshold} " <>
        "state_bytes=#{measurements.state_bytes_total}",
      Metadata.with_category(:info, :oban, [])
    )
  end

  @spec measure() :: measurements() | no_cycle()
  defp measure do
    tag = Envelope.tag_bytes()
    now = DateTime.utc_now()
    baseline = baseline(now)
    since = if baseline, do: elem(baseline, 0), else: DateTime.add(now, -@first_window_s)
    narrow? = NoteSizes.done?()

    {written, owners, commit} =
      if narrow?, do: written_versions(), else: {nil, nil, fn -> :ok end}

    _ = if narrow?, do: refresh_sizes(Map.keys(written) ++ backstop_ids())

    # The narrow path's window: where it starts and the cycle so far.
    window = if narrow?, do: Cursor.get(@window_cursor) || %{}, else: %{}
    after_id = window["note_id"]
    rows_cap = if narrow?, do: window_rows(), else: 0

    %Postgrex.Result{rows: [row]} =
      Repo.maintenance().query!(
        """
        WITH sized AS (
          -- `over` is the one definition `notes_over_threshold` and the
          -- per-note lines share.
          SELECT r.*,
            r.live AND r.has_state AND r.big AND r.ratio > $2::float8
              AND r.state_bytes >= $4::int AS over
          FROM (#{sized_rows(narrow?)}) r
        ),
        -- Ratio histogram of the measured notes, for a cycle of several
        -- windows (see "A rolling key window").
        hist AS (
          SELECT
            CASE WHEN ratio > 0 THEN floor(ln(ratio) / ln($9::float8))::int::text ELSE 'z' END AS b,
            count(*)::bigint AS n
          FROM sized WHERE live AND has_state AND big GROUP BY 1
        )
        SELECT
          count(*) FILTER (WHERE live)::bigint,
          count(*) FILTER (WHERE live AND has_state)::bigint,
          count(*) FILTER (WHERE live AND has_state AND big)::bigint,
          coalesce(
            percentile_cont(0.5) WITHIN GROUP (ORDER BY ratio)
              FILTER (WHERE live AND has_state AND big), 0
          )::float8,
          coalesce(
            percentile_cont(0.9) WITHIN GROUP (ORDER BY ratio)
              FILTER (WHERE live AND has_state AND big), 0
          )::float8,
          coalesce(
            percentile_cont(0.99) WITHIN GROUP (ORDER BY ratio)
              FILTER (WHERE live AND has_state AND big), 0
          )::float8,
          coalesce(max(ratio) FILTER (WHERE live AND has_state AND big), 0)::float8,
          coalesce(sum(state_bytes) FILTER (WHERE live), 0)::bigint,
          coalesce(sum(content_bytes) FILTER (WHERE live), 0)::bigint,
          count(*) FILTER (WHERE over)::bigint,
          -- All ORDER BY id: aggregates have no shared order otherwise, and
          -- the arrays are zipped id to version and id to owner.
          coalesce(array_agg(id ORDER BY id) FILTER (WHERE written), '{}'),
          coalesce(array_agg(version ORDER BY id) FILTER (WHERE written), '{}'),
          coalesce(array_agg(user_id ORDER BY id) FILTER (WHERE written), '{}'),
          -- The over-threshold notes themselves, worst first, for
          -- `log_bloated_notes/2`. Sliced so a mass event cannot ship every
          -- row back; the per-account caps apply after.
          coalesce(
            (array_agg(
              json_build_object(
                'id', id, 'user_id', user_id, 'state_bytes', state_bytes,
                'content_bytes', content_bytes, 'ratio', ratio
              ) ORDER BY ratio DESC, id
            ) FILTER (WHERE over))[1:$6::int],
            '{}'
          ),
          -- Rows the window read (live or not), then its last key and ratio
          -- histogram (narrow path only: the wide one is always one cycle).
          count(*)::bigint,
          #{window_tail(narrow?)}
        FROM sized
        """,
        [
          tag,
          @bloat_threshold * 1.0,
          CrdtBloat.min_content_bytes(),
          CrdtBloat.alert_min_state_bytes(),
          # A UTC DateTime: `n.updated_at >= $5` types it from the column, so
          # it is the same instant in `timestamp` or `timestamptz`.
          since,
          @bloat_log_scan,
          after_id && Ecto.UUID.dump!(after_id),
          rows_cap,
          @bucket_base
        ],
        timeout: :timer.minutes(5)
      )

    [
      notes,
      with_state,
      measured,
      p50,
      p90,
      p99,
      max,
      state_bytes,
      content_bytes,
      over,
      ids,
      versions,
      users,
      bloated,
      rows_read,
      last_id,
      hist
    ] =
      row

    log_bloated_notes(
      Enum.map(bloated, &{&1["id"], &1["state_bytes"], &1["content_bytes"], &1["ratio"]}),
      Map.new(bloated, &{&1["id"], &1["user_id"]})
    )

    ids = Enum.map(ids, &Ecto.UUID.load!/1)
    versions = if narrow?, do: written, else: Map.new(Enum.zip(ids, versions))

    owners =
      if narrow?, do: owners, else: Map.new(Enum.zip(ids, Enum.map(users, &Ecto.UUID.load!/1)))

    Engram.Cache.put(:crdt_sweep_versions, :last, {now, versions})
    # The feed moves only once its rows are refreshed and measured.
    :ok = commit.()

    part = %{
      "notes" => notes,
      "notes_with_state" => with_state,
      "notes_measured" => measured,
      "state_bytes_total" => state_bytes,
      "content_bytes_total" => content_bytes,
      "notes_over_threshold" => over,
      "bloat_ratio_max" => max,
      "exact" => [p50, p90, p99],
      "hist" => hist,
      "windows" => 1,
      "rows_read" => rows_read
    }

    acc = merge_window(window["acc"], part)
    # The wide path reads every live note at once: always a whole cycle.
    complete? = not narrow? or rows_read < rows_cap
    ran_at = System.system_time(:second)

    {reading, cycle_rows} =
      if complete? do
        # A `last_value` gauge never expires, so a sweep that stops running
        # keeps serving its final reading and looks exactly like a healthy
        # one. `time() - measured_at_unix` is that missing signal: here, when
        # the published cycle completed.
        reading = Map.put(finish_cycle(acc), :measured_at_unix, ran_at)
        _ = if narrow?, do: close_cycle(reading)
        {reading, 0}
      else
        position = %{"note_id" => Ecto.UUID.load!(last_id), "acc" => acc}
        :ok = Cursor.put(@window_cursor, position)

        {last_cycle(), acc["rows_read"]}
      end

    # `measured_at_unix` ages by a whole cycle (several runs), so a broken
    # sweep would take that long to show. `last_run_at_unix` is the per-run
    # heartbeat and `cycle_rows_read` the open cycle's progress (0 once a
    # run completes one).
    reading
    |> Map.merge(save_rate(baseline, now, versions, owners))
    |> Map.merge(%{last_run_at_unix: ran_at, cycle_rows_read: cycle_rows})
  end

  # `sized` is referenced again only on the narrow path, so the wide path's
  # whole-population read stays a single streamed aggregate.
  defp window_tail(true) do
    """
    (SELECT id FROM sized ORDER BY id DESC LIMIT 1),
    (SELECT coalesce(json_object_agg(b, n), '{}') FROM hist)
    """
  end

  defp window_tail(false), do: "NULL::uuid, '{}'::json"

  # Adds one window's partial reading to the cycle's running totals: counts,
  # byte sums and histogram buckets add, the max is the larger.
  @summed ~w(notes notes_with_state notes_measured state_bytes_total content_bytes_total
             notes_over_threshold windows rows_read)
  defp merge_window(nil, part), do: part

  defp merge_window(acc, part) do
    sums = Map.new(@summed, &{&1, acc[&1] + part[&1]})

    hist = Map.merge(acc["hist"], part["hist"], fn _b, x, y -> x + y end)

    Map.merge(sums, %{
      "bloat_ratio_max" => max(acc["bloat_ratio_max"], part["bloat_ratio_max"]),
      "exact" => nil,
      "hist" => hist
    })
  end

  # The cycle's reading. One window holds every row, so its percentiles are
  # exact; across windows they come from the histogram.
  defp finish_cycle(acc) do
    [p50, p90, p99] =
      if acc["windows"] == 1 do
        acc["exact"]
      else
        Enum.map([0.5, 0.9, 0.99], &hist_percentile(acc["hist"], &1, acc["bloat_ratio_max"]))
      end

    %{
      notes: acc["notes"],
      notes_with_state: acc["notes_with_state"],
      notes_measured: acc["notes_measured"],
      bloat_ratio_p50: p50,
      bloat_ratio_p90: p90,
      bloat_ratio_p99: p99,
      bloat_ratio_max: acc["bloat_ratio_max"],
      state_bytes_total: acc["state_bytes_total"],
      content_bytes_total: acc["content_bytes_total"],
      notes_over_threshold: acc["notes_over_threshold"]
    }
  end

  @doc false
  # The `p` percentile (`percentile_cont` rank `p * (n - 1)`) of a ratio
  # histogram: the geometric middle of the bucket holding that rank, capped
  # at the exact max. 0.0 for an empty histogram. Public for its test.
  def hist_percentile(hist, p, max) do
    buckets =
      hist
      |> Enum.map(fn
        {"z", n} -> {nil, n}
        {b, n} -> {String.to_integer(b), n}
      end)
      |> Enum.sort_by(fn {b, _} -> if b, do: {1, b}, else: {0, 0} end)

    total = buckets |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if total == 0 do
      0.0
    else
      rank = p * (total - 1)

      {b, _} =
        Enum.reduce_while(buckets, 0, fn {_b, n} = bucket, seen ->
          if seen + n > rank, do: {:halt, bucket}, else: {:cont, seen + n}
        end)

      if b, do: min(:math.pow(@bucket_base, b + 0.5), max / 1), else: 0.0
    end
  end

  # A completed cycle: its reading becomes the one every run publishes until
  # the next completes, and the window wraps to the start.
  defp close_cycle(reading) do
    stored = Map.new(reading, fn {k, v} -> {Atom.to_string(k), v} end)
    :ok = Cursor.put(@cycle_cursor, stored)
    :ok = Cursor.reset(@window_cursor)
  end

  # The last completed cycle's reading, or %{} before the first completes.
  defp last_cycle do
    case Cursor.get(@cycle_cursor) do
      %{} = stored -> Map.new(@reading_keys, &{&1, stored[Atom.to_string(&1)]})
      nil -> %{}
    end
  end

  # The per-note sizes, one row per live note. Once `NoteSizes` has filled the
  # narrow `note_index_state` columns (`refresh_sizes/1` keeps them current)
  # the sweep reads that table; until then (a fresh upgrade) it
  # aggregates every live note and its body row, the slow scan the narrow
  # read replaces.
  # Same column names and values either way.
  defp sized_rows(narrow?) do
    if narrow? do
      # The narrow copy on `note_index_state` (`refresh_sizes/1` brought the
      # notes written since the last sweep up to date first). Written ids and
      # versions come from `written_versions/1`, so `written` is false here.
      """
      SELECT
        s.note_id AS id,
        0 AS version,
        s.user_id,
        false AS written,
        coalesce(s.note_live, false) AS live,
        s.has_state,
        coalesce(s.state_bytes, 0) AS state_bytes,
        coalesce(s.content_bytes, 0) AS content_bytes,
        coalesce(s.content_bytes, 0) >= $3::int AS big,
        coalesce(s.state_bytes, 0)::float8 / greatest(coalesce(s.content_bytes, 0), 1)::float8 AS ratio
      FROM (
        -- The window: the next $8 rows in key order after $7 (primary key),
        -- live or not, so a window of trashed rows still moves the cursor.
        SELECT note_id, user_id, note_live, has_state, state_bytes, content_bytes
        FROM note_index_state
        WHERE $7::uuid IS NULL OR note_id > $7::uuid
        ORDER BY note_id
        LIMIT $8::int
      ) s
      -- $1 and $5 are bound for both shapes; Postgres rejects an unused parameter.
      WHERE $1::int >= 0 AND $5::timestamptz IS NOT NULL
      """
    else
      # Ciphertext lengths of each live note's body, read through `NoteBody`
      # (the `note_bodies` copy, else the `notes` one for a note with no body
      # row), so this path and every other body read agree. The subquery
      # names its columns; it has no parameters of its own.
      {lengths, []} = Repo.to_sql(:all, from(w in subquery(wide_lengths()), select: w))

      """
      SELECT
        w.id,
        w.version,
        w.user_id,
        w.updated_at >= $5 AS written,
        true AS live,
        w.state_len > 0 AS has_state,
        greatest(w.state_len - $1::int, 0) AS state_bytes,
        greatest(w.content_len - $1::int, 0) AS content_bytes,
        greatest(w.content_len - $1::int, 0) >= $3::int AS big,
        greatest(w.state_len - $1::int, 0)::float8
          / greatest(w.content_len - $1::int, 1)::float8 AS ratio
      FROM (#{lengths}) w
      -- The window parameters are the narrow path's; bound for both shapes.
      WHERE ($7::uuid IS NULL OR true) AND $8::int >= 0
      """
    end
  end

  # `NoteBody.byte_length/1` is 0 for a NULL ciphertext; a stored one is
  # never 0 bytes (the 16-byte tag), so `state_len > 0` is "has state".
  defp wide_lengths do
    from(n in Note,
      where: is_nil(n.deleted_at) and n.kind == "note",
      select: %{id: n.id, version: n.version, user_id: n.user_id, updated_at: n.updated_at}
    )
    |> NoteBody.join()
    |> select_merge(
      ^%{content_len: NoteBody.byte_length(:content), state_len: NoteBody.byte_length(:crdt)}
    )
  end

  # Copies the body sizes (`note_bodies`, BEFORE-trigger columns) of the notes
  # written since the last sweep, and of the backstop window, to the narrow
  # `note_index_state` copy: PK lookups, at most one HOT row version per
  # changed note per sweep, off the save path; an unchanged row is not written.
  @refresh_batch 5_000
  defp refresh_sizes(ids) do
    ids
    |> Enum.uniq()
    |> Enum.chunk_every(@refresh_batch)
    |> Enum.each(fn ids ->
      Repo.maintenance().query!(
        """
        UPDATE note_index_state s SET
          content_bytes = b.content_bytes,
          state_bytes = b.state_bytes,
          has_state = b.state_bytes IS NOT NULL
        FROM note_bodies b
        WHERE b.note_id = s.note_id AND s.note_id = ANY($1::uuid[])
          AND (s.content_bytes, s.state_bytes, s.has_state)
              IS DISTINCT FROM (b.content_bytes, b.state_bytes, b.state_bytes IS NOT NULL)
        """,
        [Enum.map(ids, &Ecto.UUID.dump!/1)],
        timeout: :timer.minutes(5)
      )
    end)
  end

  # Versions and owners of the live notes written since the last sweep, from
  # the sync change sequence (`Engram.Maintenance.ChangeFeed`, index reads only).
  defp written_versions do
    {rows, commit} = Engram.Maintenance.ChangeFeed.changed("crdt_bloat_sweep")
    {Map.new(rows, &{&1.id, &1.version}), Map.new(rows, &{&1.id, &1.user_id}), commit}
  end

  # Backstop for size changes the change feed cannot see (a snapshot
  # compaction takes no seq): the next `@backstop_rows` state rows in key
  # order from a persisted cursor, wrapping at the end, so every copy is
  # re-checked within rows / @backstop_rows hours.
  @backstop_rows 20_000
  defp backstop_ids do
    from = Cursor.get("crdt_bloat_sweep:sizes")

    %Postgrex.Result{rows: rows} =
      Repo.maintenance().query!(
        """
        SELECT note_id FROM note_index_state
        WHERE ($1::uuid IS NULL OR note_id > $1) ORDER BY note_id LIMIT $2
        """,
        [from && Ecto.UUID.dump!(from["note_id"]), @backstop_rows],
        timeout: :timer.minutes(2)
      )

    ids = Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
    last = List.last(ids)

    :ok =
      Cursor.advance(
        "crdt_bloat_sweep:sizes",
        last && %{"note_id" => last},
        length(ids),
        @backstop_rows
      )

    ids
  end

  # The previous sweep's baseline, when this node has one young enough to diff.
  defp baseline(now) do
    case Engram.Cache.get(:crdt_sweep_versions, :last) do
      {:ok, {%DateTime{} = at, %{} = versions}} ->
        if DateTime.diff(now, at) <= 3 * 3_600, do: {at, versions}

      _ ->
        nil
    end
  end

  # Per-note writes per hour (#2097's "edits" are these: every checkpoint and
  # every REST/MCP write bumps `notes.version`), as the version delta of each
  # note written since the last sweep against that sweep's baseline. A
  # machine edit loop shows here long before it shows in bytes.
  #
  # Without a baseline (first run on this node, or the cache expired) both
  # keys are left OUT rather than reported as 0, so the gauges keep their last
  # value instead of claiming "no loop" about an hour nobody measured.
  #
  # ponytail: a note first written in this window has no baseline version, so
  # a loop that starts mid-hour shows one sweep later. The baseline only holds
  # notes written in the previous window, which keeps it small.
  # Most notes one sweep logs PER ACCOUNT for each per-note warning
  # (`crdt_save_loop_note`, `crdt_bloat_note`), worst first, and most accounts
  # it logs, the worst accounts first: at most 5 x 10 = 50 lines per kind
  # whatever the flood. Per account, not a global top N, so one account with
  # many bad notes cannot hide a second one.
  @save_loop_log_cap 5
  @save_loop_log_accounts 10

  @doc false
  def save_loop_log_cap, do: @save_loop_log_cap

  @doc false
  def save_loop_log_accounts, do: @save_loop_log_accounts

  defp save_rate(nil, _now, _versions, _owners), do: %{}

  defp save_rate({at, before}, now, versions, owners) do
    # Per hour, never faster: the cron is hourly, and a hand-run sweep minutes
    # after the last must not divide a few writes by a few minutes.
    hours = max(DateTime.diff(now, at), 3_600) / 3_600

    rates =
      for {id, v} <- versions,
          prev = before[id],
          is_integer(prev),
          do: {id, round((v - prev) / hours)}

    looping = for {_id, rate} = r <- rates, rate > CrdtBloat.save_rate_threshold(), do: r
    log_save_loops(looping, owners)

    %{
      notes_save_rate_over_threshold: length(looping),
      save_rate_max_per_hour: rates |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 0 end)
    }
  end

  # One line per looping note, fastest first, so `engram-prod-crdt-save-loop`
  # can be pinned to a note. Ids are HMAC'd (never raw, never a path or title).
  # A note with no owner row still logs, as `user=unknown`: a crash here would
  # silence the alert. Public for its test only.
  @doc false
  def log_save_loops(looping, owners) do
    # The `Logger.warning` call stays in THIS function: the
    # `engram-prod-crdt-save-loop` alert filters on its `mfa` metadata
    # (`...CrdtBloatSweep.log_save_loops/2`), so moving it silences the alert.
    looping
    |> worst_per_account(owners)
    |> Enum.each(fn {id, rate} ->
      Logger.warning(
        "crdt_save_loop_note note=#{HMAC.hash_id(id)} user=#{owner_ref(owners[id])} " <>
          "rate_per_hour=#{rate} threshold=#{CrdtBloat.save_rate_threshold()}",
        Metadata.with_category(:warning, :oban, [])
      )
    end)
  end

  # One line per note over the bloat threshold (same `over` predicate as
  # `notes_over_threshold`), worst ratio first, so
  # `engram-prod-crdt-bloat-over-threshold` can be pinned to a note and an
  # account. The `Logger.warning` call stays here, as in `log_save_loops/2`,
  # so the line's `mfa` is `log_bloated_notes/2`. Public for its test only.
  @doc false
  def log_bloated_notes(bloated, owners) do
    bloated
    |> Enum.map(fn {id, state_bytes, content_bytes, ratio} ->
      {id, ratio, {state_bytes, content_bytes}}
    end)
    |> worst_per_account(owners)
    |> Enum.each(fn {id, ratio, {state_bytes, content_bytes}} ->
      # `/ 1`: JSON renders a whole-number float8 as an integer.
      Logger.warning(
        "crdt_bloat_note note=#{HMAC.hash_id(id)} user=#{owner_ref(owners[id])} " <>
          "state_bytes=#{state_bytes} content_bytes=#{content_bytes} " <>
          "ratio=#{Float.round(ratio / 1, 1)}",
        Metadata.with_category(:warning, :oban, [])
      )
    end)
  end

  # Selects which rows to log, it never logs (see `log_save_loops/2`). Rows
  # are tuples whose first two elements are `note_id, rank`; highest rank
  # first, capped per account and in total (`@save_loop_log_cap`,
  # `@save_loop_log_accounts`).
  defp worst_per_account(rows, owners) do
    rows
    |> Enum.group_by(&owners[elem(&1, 0)])
    |> Enum.map(fn {_owner, notes} ->
      notes |> Enum.sort_by(&worst_first/1) |> Enum.take(@save_loop_log_cap)
    end)
    |> Enum.sort_by(fn [worst | _] -> worst_first(worst) end)
    |> Enum.take(@save_loop_log_accounts)
    |> Enum.concat()
  end

  defp worst_first(row), do: {-elem(row, 1), elem(row, 0)}

  defp owner_ref(user_id) when is_binary(user_id), do: HMAC.hash_user_id(user_id)
  defp owner_ref(_), do: "unknown"

  # `enforced?/0` answers a live query and reports `true` when it cannot tell, so
  # a transient DB blip refuses this slot rather than sweeping blind. That is the
  # safe direction — a lost reading self-heals in 1h, a fabricated zero does not
  # — but it means the refusal message must not assert RLS *is* enforced.

  defp fmt(f) when is_float(f), do: Float.round(f, 2)
end
