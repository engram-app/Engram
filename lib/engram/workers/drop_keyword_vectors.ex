defmodule Engram.Workers.DropKeywordVectors do
  @moduledoc """
  Deletes the stored keyword vectors (`KeywordStore.drop_sparse_vectors/2`)
  once, when the reviewed flags file orders it: prod has no rpc access. NO
  UNDO. Runbook: `docs/context/qdrant-keyword-vector-drop.md`.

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
  source that does not answer refuses, and so does one whose keyword store
  flags (`@store_flags`) differ from those the checks ran on: a rollback
  merged with the drop flags left in place. After the request nothing cancels it.
  The vector store has one
  operation for this and no way to stop it halfway, so the request finishes on
  the server even if this node dies. Meanwhile keyword searches read kwsearch
  and never this vector; meaning searches share the segments being changed and
  can be slower.

  ## What refuses it

  A wrong collection name, a backup time over a day old, a last kwsearch repair
  walk that repaired or skipped anything, or whose predecessor repaired
  something (or none in 26 hours, or one running,
  or one of an index kwsearch no longer serves),
  any node that still reads or writes the vectors or does not answer, and a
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
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.DataMigration
  alias Engram.KeywordStore
  alias Engram.KeywordStore.DropOrder
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Release.BootStep
  alias Engram.ServiceConfig.Flags
  alias Engram.Vector.Qdrant
  alias Engram.Workers.ReconcileKeywordIndex

  require Logger

  @cursor "keyword_vector_drop"
  # Long enough to cancel by flag: a merge took 13 minutes to reach the last prod
  # node (engram-infra#2358).
  @wait_s 30 * 60
  @next_s 10 * 60
  @flags_ms 10_000
  # The flags that say which keyword store is in use.
  @store_flags [:keyword_read, :keyword_sparse_write, :kwsearch_read_gen]
  # The daily walk plus slack.
  @max_walk_age_s 26 * 3600

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(4)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    :ok = run()

    _ =
      if look_soon?(Cursor.get(@cursor)),
        do: {:ok, _} = Oban.insert(new(%{}, schedule_in: @next_s))

    :ok
  end

  # While armed, and right after the request to read how it ended. A request
  # that did not take effect is left to the hourly run.
  defp look_soon?(%{"state" => "armed"}), do: true

  defp look_soon?(%{"state" => "called", "at" => at}),
    do: System.system_time(:second) - at < @next_s

  defp look_soon?(_row), do: false

  @doc false
  # Options: `:now` (a DateTime), and those of `KeywordStore.drop_sparse_vectors/2`.
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    {now, opts} = Keyword.pop_lazy(opts, :now, &DateTime.utc_now/0)
    step(Cursor.get(@cursor), ordered(), now, opts)
  end

  # `{order, raw}` when both flags are loaded and agree. `raw`, the flag's own
  # map, is what the row remembers: another backup makes it another order.
  defp ordered,
    do: if(Flags.configured?() and Flags.loaded?(), do: ordered(Flags.current()))

  defp ordered(flags) do
    with {:ok, raw} <- Map.fetch(flags, :keyword_vector_drop),
         {:ok, order} <- DropOrder.parse(raw),
         {:ok, confirm} <- Map.fetch(flags, :keyword_vector_drop_confirm),
         true <- DropOrder.confirms?(confirm, order) do
      {order, raw}
    else
      _ -> nil
    end
  end

  defp step(%{"state" => "done"}, _ordered, _now, _opts), do: :ok
  defp step(%{"state" => "called"} = row, ordered, now, _opts), do: resolve(row, ordered, now)
  defp step(nil, nil, _now, _opts), do: :ok

  defp step(%{"state" => "armed"} = row, nil, _now, _opts) do
    if Cursor.reset_if(@cursor, row), do: info("cancelled", [])
    :ok
  end

  defp step(%{"state" => "armed", "order" => raw} = row, {order, raw}, now, opts) do
    # Before the checks: a change this node polls while they run must refuse too.
    checked = Flags.current()

    case blocked(order, now) do
      nil -> if waited?(row, now), do: drop(row, order, checked, now, opts), else: :ok
      reason -> disarm(row, reason)
    end
  end

  # Not armed yet, or armed for another order.
  defp step(_row, {order, raw}, now, _opts) do
    case blocked(order, now) do
      nil -> arm(order, raw, now)
      reason -> refused(reason)
    end
  end

  defp waited?(row, now), do: DateTime.to_unix(now) - row["at"] >= @wait_s

  defp arm(order, raw, now) do
    :ok =
      Cursor.put(@cursor, %{"state" => "armed", "order" => raw, "at" => DateTime.to_unix(now)})

    info(
      "armed: runs in about #{div(@wait_s, 60)} minutes unless either flag is removed",
      about(order)
    )
  end

  defp blocked(order, now) do
    cond do
      order.collection != Qdrant.collection_name() -> :other_collection
      not DropOrder.fresh_backup?(order, now) -> :backup_not_recent
      KeywordStore.sparse_written?() -> :sparse_store_in_use
      true -> walk_blocked(ReconcileKeywordIndex.last_walk(), now)
    end
  end

  defp walk_blocked(nil, _now), do: :no_finished_repair_walk

  defp walk_blocked(walk, now) do
    cond do
      DateTime.to_unix(now) - walk.done_at > @max_walk_age_s -> :repair_walk_too_old
      walk.repaired > 0 or walk.skipped > 0 -> :repair_walk_not_clean
      walk.repeats != 0 -> :repair_walk_before_not_clean
      true -> nil
    end
  end

  defp drop(row, order, checked, now, opts) do
    called = Map.merge(row, %{"state" => "called", "at" => DateTime.to_unix(now)})

    result =
      KeywordStore.drop_sparse_vectors(
        order.collection,
        Keyword.put(opts, :before_delete, &before_delete(&1, row, called, order, checked))
      )

    case {result, Cursor.get(@cursor)} do
      {:ok, state} ->
        done(state, "dropped")

      {{:error, reason}, %{"state" => "called"}} ->
        error("request failed, outcome read at the next run", reason: safe(reason))

      # Refused before the request. A busy collection keeps its place.
      {{:error, {:not_settled, _, _} = reason}, _} ->
        refused(reason)

      {{:error, reason}, _} ->
        disarm(row, reason)
    end
  end

  # The last moment: every check has passed and the request is next.
  defp before_delete(info, row, called, order, checked) do
    with :ok <- still_ordered(order, checked),
         true <- Cursor.swap(@cursor, row, called) do
      info(
        "deleting the stored keyword vectors, no undo",
        about(order) ++ [total_count: info["points_count"]]
      )
    else
      false -> {:error, :lost_the_row}
      error -> error
    end
  end

  # `checked`: this node's flags when the checks began. A store flag that
  # differs at the source means the checks answered for another store.
  defp still_ordered(order, checked) do
    case BootStep.read_flags(@flags_ms) do
      {:ok, _source, flags} ->
        cond do
          not match?({^order, _}, ordered(flags)) -> {:error, :cancelled}
          store_flags(flags) != store_flags(checked) -> {:error, :store_flags_changed}
          true -> :ok
        end

      _none_or_error ->
        {:error, :flags_unreadable}
    end
  end

  defp store_flags(flags), do: Map.take(flags, @store_flags)

  # A request was sent and nobody recorded how it ended.
  defp resolve(row, ordered, now) do
    case Qdrant.keyword_vector_stored(row["order"]["collection"]) do
      {:ok, false} -> done(row, "found gone")
      {:ok, true} -> unfinished(row, ordered, now)
      {:error, reason} -> refused(reason)
    end
  end

  defp unfinished(%{"order" => raw} = row, {_order, new}, now) when new != raw do
    if waited?(row, now) and Cursor.reset_if(@cursor, row),
      do: info("the last request did not take effect; a new order starts over", []),
      else: :ok
  end

  defp unfinished(_row, _ordered, _now),
    do: error("the request was sent but the vectors are still there; needs a new backup_at", [])

  defp done(row, how) do
    :ok = Cursor.put(@cursor, Map.put(row || %{}, "state", "done"))
    info("done", result: how)
  end

  defp disarm(row, reason) do
    _ = Cursor.reset_if(@cursor, row)
    refused(reason)
  end

  defp refused(reason), do: info("refused, looks again later", reason: safe(reason))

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

  defp info(what, fields),
    do: Logger.info("keyword vector drop #{what}", DataMigration.progress_metadata(fields))

  defp error(what, fields),
    do: Logger.error("keyword vector drop #{what}", Metadata.with_category(:error, :data, fields))
end
