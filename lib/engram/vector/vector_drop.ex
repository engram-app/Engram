defmodule Engram.Vector.VectorDrop do
  @moduledoc """
  The one-off, irreversible delete of a stored named vector, ordered by the
  reviewed flags file: prod has no rpc access. NO UNDO. Shared by
  `Engram.Workers.DropKeywordVectors` and `Engram.Workers.DropDenseVectors`,
  which say what is deleted and what else must hold (`c:drop_spec/0`,
  `c:blocked/1`, `c:drop/2`).

  ## What starts it

  Both flags of `Engram.KeywordStore.DropOrder`, read from the LOADED flags
  only: no env value, DB row or default can order a drop, and a node that has
  not loaded its flags does nothing. The cron entry runs hourly on a worker
  node, and once armed the job queues its own next look 10 minutes on:

    1. First look with both flags and every check passed: `armed`, one log line.
    2. A look at least 30 minutes later checks everything again, logs what it is
       about to delete, stores `called`, and sends the one request.

  Taking either flag away, or breaking its value, before that request cancels
  it: right before it the flags SOURCE is read again, not this node's copy,
  which is up to a minute old and stays while its source is unreachable. A
  source that does not answer refuses, and so does one whose `watched` flags
  differ from those the checks ran on: a rollback merged with the drop flags
  left in place. After the request nothing cancels it. The vector store has one
  operation for this and no way to stop it halfway, so the request finishes on
  the server even if this node dies.

  ## What refuses it

  A wrong collection name, a backup time over a day old, the worker's own
  checks, any node that still uses the vector or does not answer, and a
  collection that is not idle and healthy. Refused is not failed: the next
  look tries again. Everything but the last starts the wait over.

  ## Once

  The state is one `Engram.Maintenance.Cursor` row, moved to `called` by a
  compare-and-swap BEFORE the request, so a second node, a rescued job or a
  restart cannot send another:

    * `called`, vector gone: the request worked, whoever died. Now `done`.
    * `called`, vector still there: it failed, or has not finished. Never sent
      again under the same order; a new `backup_at` is a new order.
    * `done` is final. No flag, revert or restart leaves it.
  """

  alias Engram.Cluster.Readiness
  alias Engram.DataMigration
  alias Engram.KeywordStore.DropOrder
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Release.BootStep
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Vector.Qdrant

  require Logger

  @typedoc """
  `vector`: its name in the collection. `cursor`: the state row. `order` and
  `confirm`: the two flags. `watched`: the flags that say whether the vector is
  in use. `label` and `what`: for the log lines.
  """
  @type spec :: %{
          vector: String.t(),
          cursor: String.t(),
          order: atom(),
          confirm: atom(),
          watched: [atom()],
          label: String.t(),
          what: String.t()
        }

  @callback drop_spec() :: spec()

  @doc "Why it may not be deleted now, or nil. Asked at every look."
  @callback blocked(DateTime.t()) :: nil | atom()

  @doc "`delete/3` with the worker's own checks."
  @callback drop(confirm :: String.t(), keyword()) :: :ok | {:error, term()}

  # Long enough to cancel by flag: a merge took 13 minutes to reach the last prod
  # node (engram-infra#2358).
  @wait_s 30 * 60
  @next_s 10 * 60
  @flags_ms 10_000
  # How long a node must have been up before the vectors may be dropped.
  @quiet_ms :timer.minutes(10)

  @doc """
  Deletes the vector (`Qdrant.drop_vector/4`). `confirm` is the collection's
  name, typed out. Refused while this node or any other still uses it, or
  booted a moment ago: each node polls the flags for itself, and an older
  release does not know them. `use`:

    * `vector`: its name.
    * `in_use?`, `in_use`: whether this node uses it, and the refusal if so.
    * `quiet`: `{module, function}` every node is asked, 1 = `quiet/1`.

  `opts` as `Engram.Cluster.Readiness.peers_report/4`, whose refusals it
  returns, plus `:before_delete` (`Qdrant.drop_vector/4`).
  """
  @spec delete(String.t(), keyword(), %{
          vector: String.t(),
          in_use?: boolean(),
          in_use: atom(),
          quiet: {module(), atom()}
        }) :: :ok | {:error, term()}
  def delete(confirm, opts, %{quiet: {mod, fun}} = use) do
    {before_delete, opts} = Keyword.pop(opts, :before_delete, fn _info -> :ok end)
    col = Qdrant.collection_name()

    cond do
      confirm != col ->
        {:error, {:confirm_with, col}}

      use.in_use? ->
        {:error, use.in_use}

      apply(mod, fun, []) != 1 ->
        {:error, :booted_recently}

      true ->
        case Readiness.peers_report(mod, fun, 1, opts) do
          :ok -> Qdrant.drop_vector(col, use.vector, Qdrant.server_version(), before_delete)
          blocked -> {:error, blocked}
        end
    end
  end

  @doc """
  1 when `unused?` holds on this node, on its real flag values, and it has been
  up for 10 minutes, else 0. Until its flags load a booting node may use the
  vector again, and a job that began then can still be running.
  """
  @spec quiet(boolean()) :: 0 | 1
  def quiet(unused?) do
    {uptime_ms, _} = :erlang.statistics(:wall_clock)

    if Flags.settled?() and unused? and
         uptime_ms >= ServiceConfig.get(:keyword_drop_quiet_ms, @quiet_ms),
       do: 1,
       else: 0
  end

  @doc "One look of `worker`'s job, which queues its own next one while armed."
  @spec perform(module()) :: :ok
  def perform(worker) do
    :ok = run(worker, [])

    _ =
      if look_soon?(Cursor.get(worker.drop_spec().cursor)),
        do: {:ok, _} = Oban.insert(worker.new(%{}, schedule_in: @next_s))

    :ok
  end

  # While armed, and right after the request to read how it ended. A request
  # that did not take effect is left to the hourly run.
  defp look_soon?(%{"state" => "armed"}), do: true

  defp look_soon?(%{"state" => "called", "at" => at}),
    do: System.system_time(:second) - at < @next_s

  defp look_soon?(_row), do: false

  @doc "One look. Options: `:now` (a DateTime), and those of `delete/3`."
  @spec run(module(), keyword()) :: :ok
  def run(worker, opts) do
    {now, opts} = Keyword.pop_lazy(opts, :now, &DateTime.utc_now/0)
    drop = Map.put(worker.drop_spec(), :worker, worker)
    step(drop, Cursor.get(drop.cursor), ordered(drop), now, opts)
  end

  # `{order, raw}` when both flags are loaded and agree. `raw`, the flag's own
  # map, is what the row remembers: another backup makes it another order.
  defp ordered(drop),
    do: if(Flags.configured?() and Flags.loaded?(), do: ordered(drop, Flags.current()))

  defp ordered(drop, flags) do
    with {:ok, raw} <- Map.fetch(flags, drop.order),
         {:ok, order} <- DropOrder.parse(raw),
         {:ok, confirm} <- Map.fetch(flags, drop.confirm),
         true <- DropOrder.confirms?(confirm, order) do
      {order, raw}
    else
      _ -> nil
    end
  end

  defp step(_drop, %{"state" => "done"}, _ordered, _now, _opts), do: :ok

  defp step(drop, %{"state" => "called"} = row, ordered, now, _opts),
    do: resolve(drop, row, ordered, now)

  defp step(_drop, nil, nil, _now, _opts), do: :ok

  defp step(drop, %{"state" => "armed"} = row, nil, _now, _opts) do
    if Cursor.reset_if(drop.cursor, row), do: info(drop, "cancelled", [])
    :ok
  end

  defp step(drop, %{"state" => "armed", "order" => raw} = row, {order, raw}, now, opts) do
    # Before the checks: a change this node polls while they run must refuse too.
    checked = Flags.current()

    case blocked(drop, order, now) do
      nil -> if waited?(row, now), do: request(drop, row, order, checked, now, opts), else: :ok
      reason -> disarm(drop, row, reason)
    end
  end

  # Not armed yet, or armed for another order.
  defp step(drop, _row, {order, raw}, now, _opts) do
    case blocked(drop, order, now) do
      nil -> arm(drop, order, raw, now)
      reason -> refused(drop, reason)
    end
  end

  defp waited?(row, now), do: DateTime.to_unix(now) - row["at"] >= @wait_s

  defp arm(drop, order, raw, now) do
    :ok =
      Cursor.put(drop.cursor, %{
        "state" => "armed",
        "order" => raw,
        "at" => DateTime.to_unix(now)
      })

    info(
      drop,
      "armed: runs in about #{div(@wait_s, 60)} minutes unless either flag is removed",
      about(order)
    )
  end

  defp blocked(drop, order, now) do
    cond do
      order.collection != Qdrant.collection_name() -> :other_collection
      not DropOrder.fresh_backup?(order, now) -> :backup_not_recent
      true -> drop.worker.blocked(now)
    end
  end

  defp request(drop, row, order, checked, now, opts) do
    called = Map.merge(row, %{"state" => "called", "at" => DateTime.to_unix(now)})

    result =
      drop.worker.drop(
        order.collection,
        Keyword.put(opts, :before_delete, &before_delete(drop, &1, row, called, order, checked))
      )

    case {result, Cursor.get(drop.cursor)} do
      {:ok, state} ->
        done(drop, state, "dropped")

      # Marked, but the step between the mark and the request failed: none was
      # sent, so the same order may start over.
      {{:error, {:segment_cap, _} = reason}, %{"state" => "called"} = marked} ->
        disarm(drop, marked, reason)

      {{:error, reason}, %{"state" => "called"}} ->
        error(drop, "request failed, outcome read at the next run", reason: safe(reason))

      # Refused before the request. A busy collection keeps its place.
      {{:error, {:not_settled, _, _} = reason}, _} ->
        refused(drop, reason)

      {{:error, reason}, _} ->
        disarm(drop, row, reason)
    end
  end

  # The last moment: every check has passed and the request is next.
  defp before_delete(drop, info, row, called, order, checked) do
    with :ok <- still_ordered(drop, order, checked),
         true <- Cursor.swap(drop.cursor, row, called) do
      info(
        drop,
        "deleting the stored #{drop.what}, no undo",
        about(order) ++ [total_count: info["points_count"]]
      )
    else
      false -> {:error, :lost_the_row}
      error -> error
    end
  end

  # `checked`: this node's flags when the checks began. A watched flag that
  # differs at the source means the checks answered for another state.
  defp still_ordered(drop, order, checked) do
    case BootStep.read_flags(@flags_ms) do
      {:ok, _source, flags} ->
        cond do
          not match?({^order, _}, ordered(drop, flags)) ->
            {:error, :cancelled}

          Map.take(flags, drop.watched) != Map.take(checked, drop.watched) ->
            {:error, :store_flags_changed}

          true ->
            :ok
        end

      _none_or_error ->
        {:error, :flags_unreadable}
    end
  end

  # A request was sent and nobody recorded how it ended.
  defp resolve(drop, row, ordered, now) do
    case Qdrant.vector_stored(row["order"]["collection"], drop.vector) do
      {:ok, false} -> done(drop, row, "found gone")
      {:ok, true} -> unfinished(drop, row, ordered, now)
      {:error, reason} -> refused(drop, reason)
    end
  end

  defp unfinished(drop, %{"order" => raw} = row, {_order, new}, now) when new != raw do
    if waited?(row, now) and Cursor.reset_if(drop.cursor, row),
      do: info(drop, "the last request did not take effect; a new order starts over", []),
      else: :ok
  end

  defp unfinished(drop, _row, _ordered, _now),
    do:
      error(
        drop,
        "the request was sent but the vectors are still there; needs a new backup_at",
        []
      )

  defp done(drop, row, how) do
    :ok = Cursor.put(drop.cursor, Map.put(row || %{}, "state", "done"))
    info(drop, "done", result: how)
  end

  defp disarm(drop, row, reason) do
    _ = Cursor.reset_if(drop.cursor, row)
    refused(drop, reason)
  end

  defp refused(drop, reason),
    do: info(drop, "refused, looks again later", reason: safe(reason))

  defp about(order) do
    [
      collection: order.collection,
      backup: order.backup,
      backup_at: DateTime.to_iso8601(order.backup_at)
    ]
  end

  # A node name holds a private address; the reason's own name is enough.
  defp safe(reason) when is_atom(reason), do: reason
  defp safe({reason, _node}) when is_atom(reason), do: reason
  defp safe({:not_settled, _status, _optimizer}), do: :not_settled
  defp safe({status, _body}) when is_integer(status), do: "http #{status}"
  defp safe(reason), do: Metadata.safe_reason(reason)

  defp info(drop, what, fields),
    do: Logger.info("#{drop.label} #{what}", DataMigration.progress_metadata(fields))

  defp error(drop, what, fields),
    do: Logger.error("#{drop.label} #{what}", Metadata.with_category(:error, :data, fields))
end
