defmodule Engram.Workers.CheckDense4 do
  @moduledoc """
  Compares the 4-bit and the 16-bit vector (`Engram.Search.Dense4Shadow.check/3`)
  on stored points of the accounts with 5,000 points and more, once per flip of
  `dense4_check` (default off): live searches give the largest accounts too few
  compares. How to run and read it: `docs/context/qdrant-4bit-vectors.md`.

  The query is a stored point's own `dense` vector, read back from Qdrant: this
  module and the compare never call the embedder, so no cost. A stored point is
  an easier query than a typed one, so accounts of 5,000 to 25,000 points are
  checked the same way, as the control.

  ## One run per flip

  `Engram.Workers.FillDense4`'s hourly job calls `tick/0`, which queues this one
  when there is something to do. One job fleet-wide (`unique`), which snoozes
  between hops of 20 s. The run is one `Engram.Maintenance.Cursor` row:

    * none: armed. It starts once both vectors can be compared.
    * `running`: the accounts picked, and how far each is.
    * `done`: nothing runs, also after a deploy or restart.

  Flag off deletes the row, which stops a run before its next compare, and arms
  the next one. A node that has not loaded its flags has not seen "off" and
  touches nothing. When a node stops, the job goes on from the row of its last
  hop: up to one hop's compares are made, and counted, again.

  ## Gentle

  One Qdrant request at a time, each through `Gate.try_qdrant/1`, and a pause
  after every compare. This job runs on a worker, whose gate sees no live
  search, so before every compare the other nodes are asked for a free slot
  (`Gate.spare/0`): one without, or one that does not answer, holds the check
  for a minute. So do the rebuild's gate (`Rebuild.qdrant_open?/0`) and a
  failed compare. At most 500 compares per size, 200 per account and 3 hours,
  waits included.

  Logs and metrics carry sums only. The user ids stay in the row, until the run
  ends.
  """
  use Oban.Worker,
    queue: :rebuild,
    priority: 5,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Backfill.PacedChain
  alias Engram.Backfill.TenantScan
  alias Engram.Cluster.Readiness
  alias Engram.DataMigration
  alias Engram.Indexing
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Rebuild
  alias Engram.RuntimeConfig
  alias Engram.Search.Dense4Shadow
  alias Engram.Search.Gate
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Vector.DenseVectors
  alias Engram.Vector.Qdrant

  require Logger

  @cursor "dense4_check"
  @min_points 5_000
  # The go or stop table asks for 400 good ones a size.
  @per_size 500
  @per_account 200
  # Of a size with more accounts, this many are picked at random.
  @accounts_per_size 100
  @time_box_s 3 * 3600
  @hop_ms 20_000
  @pause_ms 1_000
  @gap_s 5
  @busy_s 10
  @wait_s 60
  @timeout_ms 3_000
  # Failed reads in a row of an account's points before it is left out.
  @misses 3

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc "Queues the job when a run is due, under way, or to be forgotten."
  @spec tick() :: :ok
  def tick do
    due? =
      case {flag(), Cursor.get(@cursor)} do
        {:on, row} -> row["state"] != "done"
        {:off, row} -> row != nil
        {:unknown, _row} -> false
      end

    _ = if due?, do: Oban.insert(new(%{}))
    :ok
  end

  @doc false
  # Options: `:now` (unix seconds), `:hop_ms`, `:pause_ms`, `:per_size`,
  # `:per_account`, and under `:peers` those of `Readiness.peers_report/4`.
  @spec run(keyword()) :: :ok | {:snooze, pos_integer()}
  def run(opts \\ []) do
    case {flag(), Cursor.get(@cursor)} do
      {:on, %{"state" => "done"}} -> :ok
      {:on, nil} -> start(opts)
      {:on, row} -> hop(row, opts)
      {:off, nil} -> :ok
      {:off, row} -> forget(row)
      {:unknown, %{"state" => "running"}} -> {:snooze, @busy_s}
      {:unknown, _row} -> :ok
    end
  end

  defp flag do
    cond do
      ServiceConfig.get(:dense4_check, false) == true -> :on
      Flags.settled?() -> :off
      true -> :unknown
    end
  end

  defp start(opts) do
    if DenseVectors.comparable?(Qdrant.collection_name()) do
      accounts = pick()

      row = %{
        "state" => "running",
        "run_id" => Ecto.UUID.generate(),
        "started_at" => now(opts),
        "accounts" => accounts,
        "picked" => Map.new(accounts, fn {size, picked} -> {size, length(picked)} end),
        "done" => Map.new(accounts, fn {size, _picked} -> {size, 0} end),
        "failed" => 0
      }

      :ok = Cursor.put(@cursor, row)
      :ok = info("4-bit check started: accounts #{by_size(row["picked"])}", row)
      hop(row, opts)
    else
      info("4-bit check waits: the two vectors cannot be compared yet", %{})
    end
  end

  # String keys and values: the row is JSON.
  defp pick do
    # A sum over every note's counters: the maintenance pool's time limit.
    timeout = RuntimeConfig.maintenance_timeout()

    Indexing.points_by_user(min: @min_points)
    |> TenantScan.all(fn repo, query -> repo.all(query, timeout: timeout) end)
    |> Enum.group_by(
      fn {_id, points} -> points |> Dense4Shadow.size_step() |> Atom.to_string() end,
      fn {id, _points} -> %{"id" => id, "n" => 0, "misses" => 0} end
    )
    |> Map.new(fn {size, all} -> {size, Enum.take_random(all, @accounts_per_size)} end)
  end

  defp hop(row, opts),
    do: walk(row, opts |> Keyword.get(:hop_ms, @hop_ms) |> PacedChain.deadline(), opts)

  defp walk(row, deadline, opts) do
    flag = flag()
    size = next_size(row, opts)

    cond do
      flag == :off -> forget(row)
      now(opts) - row["started_at"] >= @time_box_s -> finish(row, :time_box)
      size == nil -> finish(row, :completed)
      flag == :unknown or PacedChain.past?(deadline) -> save(row, @gap_s)
      not open?(opts) -> save(row, @wait_s)
      true -> row |> step(size, opts) |> after_step(deadline, opts)
    end
  end

  defp after_step({:wait, row, wait_s}, _deadline, _opts), do: save(row, wait_s)

  defp after_step({:next, row}, deadline, opts) do
    Process.sleep(Keyword.get(opts, :pause_ms, @pause_ms))
    walk(row, deadline, opts)
  end

  # The size with the fewest compares goes first, so a run cut short has
  # covered each about equally.
  defp next_size(row, opts) do
    cap = Keyword.get(opts, :per_size, @per_size)

    row["done"]
    |> Enum.filter(fn {size, done} -> done < cap and row["accounts"][size] != [] end)
    |> Enum.min_by(fn {size, done} -> {done, size} end, fn -> {nil, 0} end)
    |> elem(0)
  end

  defp open?(opts) do
    Rebuild.qdrant_open?() and
      Readiness.peers_report(Gate, :spare, 1, Keyword.get(opts, :peers, [])) == :ok
  end

  # One compare for the size's first account, which then goes to the back.
  defp step(row, size, opts) do
    [account | rest] = row["accounts"][size]

    case random_point(account["id"]) do
      {:ok, [%{qdrant_id: point_id, vector: vector}]} ->
        account["id"]
        |> Dense4Shadow.check(to_string(point_id), vector)
        |> counted(row, size, opts)

      # The account's points were deleted meanwhile.
      {:ok, []} ->
        {:next, put_in(row, ["accounts", size], rest)}

      {:error, :search_busy} ->
        {:wait, row, @busy_s}

      {:error, reason} ->
        :ok = warn("4-bit check could not read a point", reason)
        account = Map.update!(account, "misses", &(&1 + 1))
        kept = if account["misses"] < @misses, do: [account], else: []
        {:wait, put_in(row, ["accounts", size], rest ++ kept), @wait_s}
    end
  end

  defp random_point(user_id) do
    Gate.try_qdrant(fn ->
      Qdrant.random_points(Qdrant.collection_name(), user_id, 1, @timeout_ms)
    end)
  end

  # A compare that did not run does not count.
  defp counted(:busy, row, _size, _opts), do: {:wait, row, @busy_s}
  defp counted(:not_comparable, row, _size, _opts), do: {:wait, row, @wait_s}

  defp counted(outcome, row, size, opts) do
    [account | rest] = row["accounts"][size]
    account = %{account | "n" => account["n"] + 1, "misses" => 0}
    more? = account["n"] < Keyword.get(opts, :per_account, @per_account)

    row =
      row
      |> put_in(["accounts", size], if(more?, do: rest ++ [account], else: rest))
      |> update_in(["done", size], &(&1 + 1))

    if outcome == :error,
      do: {:wait, Map.update!(row, "failed", &(&1 + 1)), @wait_s},
      else: {:next, row}
  end

  defp now(opts), do: Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

  defp save(row, wait_s) do
    :ok = Cursor.put(@cursor, row)
    {:snooze, wait_s}
  end

  # Logged before it is stored: a crash between the two repeats the line.
  defp finish(row, result) do
    :ok = ended(row, result)
    Cursor.put(@cursor, row |> Map.delete("accounts") |> Map.put("state", "done"))
  end

  defp forget(row) do
    :ok =
      if row["state"] == "running",
        do: ended(row, :flag_off),
        else: info("4-bit check armed again", row)

    Cursor.reset(@cursor)
  end

  defp ended(row, result) do
    info(
      "4-bit check ended (#{result}): compares #{by_size(row["done"])}, " <>
        "failed #{row["failed"]}, accounts #{by_size(row["picked"])}",
      row,
      result: result
    )
  end

  defp by_size(counts) when counts == %{}, do: "none"
  defp by_size(counts), do: Enum.map_join(counts, " ", fn {size, n} -> "#{size}=#{n}" end)

  defp info(what, row, fields \\ []) do
    run = if row["run_id"], do: [run_id: row["run_id"]], else: []
    Logger.info(what, DataMigration.progress_metadata(run ++ fields))
  end

  defp warn(what, reason) do
    Logger.warning(
      what,
      Metadata.with_category(:warning, :search, reason: Metadata.safe_reason(reason))
    )
  end
end
