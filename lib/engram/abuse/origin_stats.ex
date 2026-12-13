defmodule Engram.Abuse.OriginStats do
  @moduledoc """
  Pricing v2 §E — per-user daily counters keyed by request-origin class.

  Each row holds two meters:

    * `request_count`: MCP tool calls (`record/2`, from `tools/call`).
    * `resp_bytes` / `resp_body_bytes`: reply bytes of EVERY authenticated
      HTTP response (`record_bytes/4`, from `EngramWeb.EgressMeter`), as
      written after any compression and uncompressed. A row can carry bytes
      and a zero request count (a plugin or web client makes no tool calls).

  Powers three consumers:

    1. Mix task `mix engram.abuse.account_origin` — per-account breakdown for
       manual review.
    2. `Engram.Workers.OriginAbuseSweep` cron — fires telemetry when a Pro
       account exceeds fair-use thresholds for 3 consecutive days.
    3. `flush/2` reports a row whose bytes pass a multiple of
       `heavy_day_bytes/0` on its day (`egress_heavy_account` warning plus
       `[:engram, :egress, :heavy_account]`), once per multiple. Exact per
       row, since the upsert's row lock serializes the nodes' flushes. Per
       client class, not per account: an account spread over several
       classes is reported only when one class passes.

  Telemetry-only per work-order §E decision. No request-layer
  throttling, no auto-suspend. Ops reviews the alert, contacts the customer.
  """

  import Ecto.Query
  alias Engram.Abuse.OriginClassifier
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Repo

  require Logger

  defmodule Row do
    use Ecto.Schema

    @primary_key false
    schema "client_origin_stats" do
      field :user_id, Ecto.UUID
      field :day, :date
      field :fingerprint_class, :string
      field :request_count, :integer, default: 0
      field :resp_bytes, :integer, default: 0
      field :resp_body_bytes, :integer, default: 0
      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end
  end

  @table __MODULE__.Buffer
  @chunk 5_000

  # 2 GB of replies in one UTC day from one client class of one account. The
  # 2026-12 heavy account pulled about 3 GB a day; the next account about a
  # tenth of that. `config :engram, Engram.Abuse.OriginStats, heavy_day_bytes:`
  # overrides it.
  @heavy_day_bytes 2_000_000_000

  # A buffered row: `{{day, user_id, class}, requests, resp_bytes, body_bytes}`.
  # One `update_counter` per call, on the positions below.
  @requests 2
  @resp_bytes 3
  @body_bytes 4

  @doc "Bytes per UTC day and class past which (and past each multiple) `flush/2` reports."
  @spec heavy_day_bytes() :: pos_integer()
  def heavy_day_bytes do
    :engram
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:heavy_day_bytes, @heavy_day_bytes)
  end

  @doc """
  Records one request from a user, classifying the user-agent and bumping an
  in-memory counter keyed by `{day, user_id, class}`. Makes zero queries; the
  `OriginStats.Buffer` process flushes the counters to `client_origin_stats`
  every 30s (readers lag by up to that).

  Returns `:ok` always (best-effort instrumentation; never raises).
  """
  @spec record(Ecto.UUID.t(), String.t() | nil) :: :ok
  def record(user_id, user_agent) when is_binary(user_id),
    do: bump(user_id, user_agent, [{@requests, 1}])

  @doc """
  Adds one reply's bytes for a user: `bytes` as written (after any
  compression), `body_bytes` uncompressed. Same buffer and row as
  `record/2`, no request counted. Zero queries; never raises.
  """
  @spec record_bytes(Ecto.UUID.t(), String.t() | nil, non_neg_integer(), non_neg_integer()) ::
          :ok
  def record_bytes(user_id, user_agent, bytes, body_bytes)
      when is_binary(user_id) and is_integer(bytes) and bytes >= 0 and
             is_integer(body_bytes) and body_bytes >= 0,
      do: bump(user_id, user_agent, [{@resp_bytes, bytes}, {@body_bytes, body_bytes}])

  defp bump(user_id, user_agent, ops) do
    class = OriginClassifier.classify(user_agent) |> Atom.to_string()
    key = {Date.utc_today(), user_id, class}

    _ = :ets.update_counter(@table, key, ops, {key, 0, 0, 0})
    :ok
  rescue
    # Table absent (buffer not started yet / restarting): drop the count rather
    # than fail the caller's request. A rescue, not a whereis check, so a
    # buffer dying between check and update can't raise into the request.
    ArgumentError -> :ok
  end

  @doc """
  Writes buffered counters to the table and resets them. `:all` (the buffer's
  timer and shutdown), or a user id / list of ids (tests flush only their own,
  so async tests never write another test's rows).

  The table has no RLS (see `rls_coverage_test`), so the buffer process can
  write rows for many users without a tenant set. Runs in the caller's process.

  Each chunk is ONE statement that joins the buffered values to `users`, so a
  deleted user's counts (FK `ON DELETE CASCADE`) are skipped without failing
  anyone else's. A chunk that still fails (DB down) is logged and dropped.

  `heavy_bytes` is the heavy-account threshold (tests pass a small one); see
  the moduledoc.
  """
  @spec flush(:all | Ecto.UUID.t() | [Ecto.UUID.t()], pos_integer()) :: :ok
  def flush(who \\ :all, heavy_bytes \\ heavy_day_bytes()) do
    if :ets.whereis(@table) == :undefined do
      :ok
    else
      keys =
        for {_, uid, _} = key <- :ets.select(@table, [{:"$1", [], [{:element, 1, :"$1"}]}]),
            wanted?(who, uid),
            do: key

      # take/2 per key: atomic read-and-delete, so concurrent increments between
      # the listing and the take land in the take or in a fresh counter.
      rows = for key <- keys, [row] <- [:ets.take(@table, key)], do: row(row)

      rows
      |> Enum.chunk_every(@chunk)
      |> Enum.each(&insert_chunk(&1, heavy_bytes))
    end
  end

  defp wanted?(:all, _), do: true
  defp wanted?(ids, uid) when is_list(ids), do: uid in ids
  defp wanted?(id, uid), do: id == uid

  # A request-count-only row from before `record_bytes/4` (2-tuple) still flushes.
  defp row({key, n}), do: row({key, n, 0, 0})

  defp row({{day, user_id, class}, n, bytes, body_bytes}),
    do: {Ecto.UUID.dump!(user_id), day, class, n, bytes, body_bytes}

  # ONE statement per chunk. The CTE returns only the rows at or past the
  # heavy threshold, so a normal flush reads nothing back. ORDER BY the
  # primary key: every task flushes the same hot rows every 30 s, and two
  # statements locking overlapping rows in different orders (ETS hash order,
  # join order) deadlock and drop a whole chunk. One global order cannot.
  @upsert """
  WITH up AS (
    INSERT INTO client_origin_stats
      (user_id, day, fingerprint_class, request_count, resp_bytes, resp_body_bytes,
       created_at, updated_at)
    SELECT v.user_id, v.day, v.class, v.n, v.bytes, v.body_bytes, $7, $7
    FROM unnest($1::uuid[], $2::date[], $3::text[], $4::bigint[], $5::bigint[], $6::bigint[])
      AS v(user_id, day, class, n, bytes, body_bytes)
    JOIN users u ON u.id = v.user_id
    ORDER BY v.user_id, v.day, v.class
    ON CONFLICT (user_id, day, fingerprint_class)
    DO UPDATE SET request_count = client_origin_stats.request_count + EXCLUDED.request_count,
                  resp_bytes = client_origin_stats.resp_bytes + EXCLUDED.resp_bytes,
                  resp_body_bytes = client_origin_stats.resp_body_bytes + EXCLUDED.resp_body_bytes,
                  updated_at = EXCLUDED.updated_at
    RETURNING user_id, day, fingerprint_class, resp_bytes, resp_body_bytes
  )
  SELECT user_id, day, fingerprint_class, resp_bytes, resp_body_bytes FROM up
  WHERE resp_bytes >= $8
  """

  defp insert_chunk(rows, heavy_bytes) do
    cols = rows |> Enum.map(&Tuple.to_list/1) |> Enum.zip_with(& &1)
    # UTC DateTime: `$7` is typed from the target column, so it lands as the
    # same instant in `timestamp` or `timestamptz`.
    now = DateTime.utc_now()
    %{rows: heavy} = Repo.query!(@upsert, cols ++ [now, heavy_bytes])
    report_heavy(heavy, rows, heavy_bytes)
  rescue
    e ->
      Logger.warning("origin stats flush dropped #{length(rows)} rows: #{Exception.message(e)}")
  catch
    :exit, reason ->
      Logger.warning("origin stats flush dropped #{length(rows)} rows: exit #{inspect(reason)}")
  end

  defp report_heavy([], _rows, _heavy_bytes), do: :ok

  defp report_heavy(heavy, rows, heavy_bytes) do
    added =
      Map.new(rows, fn {uid, day, class, _n, bytes, _body} -> {{uid, day, class}, bytes} end)

    for [uid, day, class, bytes, body_bytes] <- heavy,
        before <- [bytes - Map.get(added, {uid, day, class}, 0)],
        div(bytes, heavy_bytes) > div(before, heavy_bytes) do
      user_id_hmac = uid |> Ecto.UUID.load!() |> HMAC.hash_user_id()

      :telemetry.execute([:engram, :egress, :heavy_account], %{count: 1}, %{
        class: class,
        user_id_hmac: user_id_hmac
      })

      # Names the account by the telemetry HMAC only (as Tempo's app.user_id),
      # never the raw id. No content, no paths.
      Logger.warning(
        "egress_heavy_account",
        Metadata.with_category(:warning, :http,
          user_id_hmac: user_id_hmac,
          cap: heavy_bytes,
          result: %{
            class: class,
            day: Date.to_iso8601(day),
            bytes: bytes,
            body_bytes: body_bytes
          }
        )
      )
    end

    :ok
  end

  @doc false
  def table, do: @table

  # Rows kept: the abuse sweep reads 3 days, the operator mix task 7 by default.
  @retention_days 30

  @doc """
  Deletes rows older than #{@retention_days} days, by the `day` index, in
  batches of `batch`, at most `max_batches` per run. Returns the rows deleted.
  Called by `Engram.Workers.IdempotencyPrune` (hourly). Not a tenant table.
  """
  @spec prune(pos_integer(), pos_integer()) :: non_neg_integer()
  def prune(batch \\ 5_000, max_batches \\ Engram.Maintenance.Prune.max_batches()) do
    cutoff = Date.add(Date.utc_today(), -@retention_days)

    Engram.Maintenance.Prune.batched(
      fn batch ->
        %{num_rows: n} =
          Repo.query!(
            """
            DELETE FROM client_origin_stats WHERE (user_id, day, fingerprint_class) IN (
              SELECT user_id, day, fingerprint_class FROM client_origin_stats
              WHERE day < $1 ORDER BY day LIMIT $2)
            """,
            [cutoff, batch]
          )

        n
      end,
      batch,
      max_batches
    )
  end

  @doc """
  Returns `%{day, class, count, bytes, body_bytes}` rows for the user over the
  last `days`, ordered by `day` desc, then `count`, then `bytes` desc.
  """
  @spec summary(Ecto.UUID.t(), pos_integer()) :: [
          %{
            day: Date.t(),
            class: String.t(),
            count: integer(),
            bytes: integer(),
            body_bytes: integer()
          }
        ]
  def summary(user_id, days) when is_binary(user_id) and is_integer(days) and days > 0 do
    cutoff = Date.add(Date.utc_today(), -days + 1)

    Repo.all(
      from(r in Row,
        where: r.user_id == ^user_id and r.day >= ^cutoff,
        order_by: [desc: r.day, desc: r.request_count, desc: r.resp_bytes],
        select: %{
          day: r.day,
          class: r.fingerprint_class,
          count: r.request_count,
          bytes: r.resp_bytes,
          body_bytes: r.resp_body_bytes
        }
      ),
      skip_tenant_check: true
    )
  end

  @doc """
  Returns `{total, by_class}` for a single day. `by_class` is a map of
  class-string to count.
  """
  @spec day_totals(Ecto.UUID.t(), Date.t()) :: {integer(), %{String.t() => integer()}}
  def day_totals(user_id, %Date{} = day) do
    rows =
      Repo.all(
        from(r in Row,
          where: r.user_id == ^user_id and r.day == ^day,
          select: {r.fingerprint_class, r.request_count}
        ),
        skip_tenant_check: true
      )

    by_class = Map.new(rows)
    total = by_class |> Map.values() |> Enum.sum()
    {total, by_class}
  end

  @doc """
  Returns user_ids whose total daily request count exceeded `cap` on
  EACH of the last `consecutive` days (UTC).
  """
  @spec users_exceeding_cap(pos_integer(), pos_integer()) :: [Ecto.UUID.t()]
  def users_exceeding_cap(cap, consecutive)
      when is_integer(cap) and is_integer(consecutive) and consecutive > 0 do
    days = for offset <- 0..(consecutive - 1), do: Date.add(Date.utc_today(), -offset)
    earliest = Enum.min(days, Date)

    candidates =
      Repo.all(
        from(r in Row,
          where: r.day >= ^earliest,
          group_by: [r.user_id, r.day],
          having: sum(r.request_count) > ^cap,
          select: {r.user_id, r.day}
        ),
        skip_tenant_check: true
      )

    needed = MapSet.new(days)

    candidates
    |> Enum.group_by(fn {uid, _} -> uid end, fn {_, day} -> day end)
    |> Enum.filter(fn {_uid, hit_days} -> MapSet.subset?(needed, MapSet.new(hit_days)) end)
    |> Enum.map(fn {uid, _} -> uid end)
  end
end
