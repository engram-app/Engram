defmodule Engram.Workers.ResealAttachments do
  @moduledoc """
  The `Engram.DataMigrations.AttachmentReseal` chain: each hop walks
  the live format 1 files in small id windows (a partial index holds only
  those) and re-seals them, one at a time, at most `per_s/0` a second. A hop stops after
  #{60} s and inserts its successor at its cursor, so a restart resumes where
  it stopped. The switch is read before every file. Off, the chain ends.

  With the `attachment_reseal_undo` override on, the re-seal is held and the
  same chain walks `attachment_reseals` instead, putting every file back that
  still has its old object (`start_undo/0`, called hourly).

  One warning per hop counts the files skipped, by reason; no id, key or name
  is logged. Before a hop the pressure gate (`Throttle.pressure/0`) can hold
  it for #{60} s.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  alias Engram.Attachments.{Format, Reseal, ResealRecord}
  alias Engram.Backfill.{PacedChain, Throttle}
  alias Engram.DataMigrations
  alias Engram.DataMigrations.AttachmentReseal, as: Ledger
  alias Engram.Logger.Metadata
  alias Engram.ServiceConfig

  require Logger

  @hop_ms 60_000
  @held_s 60
  # At one file a second 100k files are about 1,700 hops. A chain that hits
  # this ends, and the hourly pass starts the next.
  @max_hops 5_000
  # A window is never cut short, and one file may take seconds.
  @window 20

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @doc "The chain's first hop."
  def start, do: new(%{"mode" => "convert"})

  @doc "Starts putting files back, while `attachment_reseal_undo` is on."
  @spec start_undo() :: :ok
  def start_undo do
    if undo?() and not DataMigrations.jobs_in_flight?(__MODULE__) do
      {:ok, _} = Oban.insert(new(%{"mode" => "undo"}))
      :ok
    else
      :ok
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    cond do
      not on?(args) ->
        :ok

      reason = Throttle.pressure() ->
        {:ok, _} = Oban.insert(new(args, schedule_in: @held_s))
        Throttle.log_pass(label(args), written: 0, held: reason, elapsed_ms: 0)

      true ->
        hop(args)
    end
  end

  @doc "Is the undo on (`attachment_reseal_undo`, default off)?"
  @spec undo?() :: boolean()
  def undo?, do: ServiceConfig.get(:attachment_reseal_undo, false) == true

  defp on?(%{"mode" => "undo"}), do: undo?()
  defp on?(_args), do: Ledger.enabled?() and not undo?()

  defp label(%{"mode" => "undo"}), do: "attachment_reseal_undo"
  defp label(_args), do: "attachment_reseal"

  defp hop(args) do
    started = Throttle.now_ms()
    deadline = started + Map.get(args, "hop_ms", @hop_ms)
    {schema, files, step} = work(args)

    result =
      PacedChain.walk(
        schema,
        cursor(args),
        %{done: 0, skipped: %{}},
        fn ids, ctx, acc -> Enum.reduce(files.(ids, ctx), acc, &one(&1, &2, step, args)) end,
        stop?: fn _acc -> Throttle.now_ms() > deadline end,
        pause_ms: Map.get(args, "pause_ms", PacedChain.pause_ms()),
        writes: &(&1.done + skipped(&1)),
        writes_per_s: Ledger.per_s(),
        continue?: fn -> on?(args) end,
        batch_size: Map.get(args, "batch_size", @window),
        fun_in_tenant: false
      )

    {status, acc} = outcome(result)
    warn_skipped(args, acc.skipped)

    Throttle.log_pass(label(args),
      written: acc.done,
      held: :none,
      elapsed_ms: Throttle.now_ms() - started,
      left: skipped(acc),
      result: status
    )

    total = Map.get(args, "done", 0) + acc.done
    hop = Map.get(args, "hop", 0) + 1

    case result do
      {:stopped, {user, after_id}, _} when hop < @max_hops ->
        next = %{"user" => user, "after" => after_id, "hop" => hop, "done" => total}
        {:ok, _} = Oban.insert(new(Map.merge(args, next)))
        :ok

      {:walked, _} ->
        if args["mode"] == "undo", do: :ok, else: Ledger.walked(total)

      _ ->
        :ok
    end
  end

  defp work(%{"mode" => "undo"}),
    do: {ResealRecord, &Reseal.revertible/2, &Reseal.revert/2}

  # The scope is read per window, so narrowing it holds within seconds.
  defp work(_args),
    do: {Format.live_whole_rows(), &Reseal.candidates(&1, &2, Ledger.scope()), &Reseal.convert/2}

  defp one({id, user_id}, acc, step, args) do
    if on?(args) do
      case step.(id, user_id) do
        :ok -> %{acc | done: acc.done + 1}
        {:skip, reason} -> skip(acc, reason)
      end
    else
      acc
    end
  rescue
    # One file must not end the walk of the others. Its record names whatever
    # it stored, and the sweep deletes it.
    e -> skip(acc, Metadata.safe_reason(e))
  end

  defp skip(acc, reason),
    do: %{acc | skipped: Map.update(acc.skipped, to_string(reason), 1, &(&1 + 1))}

  defp skipped(acc), do: acc.skipped |> Map.values() |> Enum.sum()

  defp warn_skipped(args, skipped) do
    Enum.each(skipped, fn {reason, n} ->
      Logger.warning(
        "attachment reseal skipped files",
        Metadata.with_category(:warning, :data,
          backfill: label(args),
          reason_label: reason,
          total_count: n
        )
      )
    end)
  end

  defp outcome({:stopped, _at, acc}), do: {:stopped, acc}
  defp outcome({status, acc}), do: {status, acc}

  defp cursor(%{"after" => after_id} = args) when is_binary(after_id),
    do: {Map.get(args, "user"), after_id}

  defp cursor(_args), do: nil
end
