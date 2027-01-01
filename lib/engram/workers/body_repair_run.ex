defmodule Engram.Workers.BodyRepairRun do
  @moduledoc """
  Runs `Engram.Notes.BodyRepair` on the notes the flags-only key
  `body_repair_notes` lists, in the mode `body_repair` names: `dry_run` logs the
  facts of each, `on` repairs, `undo` puts the replaced text back, `off` (the
  default) stops. Once per change of either key; `off` lets the same pair run
  again.

  It shares the tick of `Engram.Workers.BodyDriftAuditRun`, which queues it
  (`wake/0`): the cron table has no free minute. One job, one at a time
  fleet-wide. A list holds hashed ids, so it reads the ids of the notes table in
  pages until every listed note is found; only those notes are opened. A job
  killed half way starts over: a note it had repaired counts `same`.

  Loki, all with `mode`: one `body repair note` line per listed note, with its
  `outcome` and, where its copies differ, the facts; then `body repair done`
  with the outcomes counted, or `body repair stopped`.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.{BodyRepair, Note, NoteScan}
  alias Engram.{Repo, ServiceConfig}
  alias Engram.ServiceConfig.Flags

  require Logger

  @cursor "body_repair"
  @label "body repair"
  @page 5_000
  @budget_ms 120_000
  @retry_s 60
  @modes %{"dry_run" => :dry_run, "on" => :on, "undo" => :undo}

  @doc "Queues a run when the flags ask for one that has not been done."
  @spec wake() :: :ok
  def wake do
    if order() in [:unknown, done()] do
      :ok
    else
      {:ok, _} = Oban.insert(new(%{}))
      :ok
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc false
  # Options: `page:`, and those of `NoteScan.hold/3`.
  def run(opts \\ []) do
    order = order()

    cond do
      order in [:unknown, done()] -> :ok
      order == :off -> Cursor.reset(@cursor)
      true -> repair(order, opts)
    end
  end

  # `{mode, list}`, `:off`, or `:unknown` on a node that has not loaded its flags.
  defp order do
    mode = ServiceConfig.get(:body_repair, "off")
    list = ServiceConfig.get(:body_repair_notes, [])

    cond do
      is_map_key(@modes, mode) and list != [] -> {mode, list}
      Flags.configured?() and not Flags.loaded?() -> :unknown
      true -> :off
    end
  end

  # The order the last finished run had, `:off` with none.
  defp done do
    case Cursor.get(@cursor) do
      %{"mode" => mode, "notes" => list} -> {mode, list}
      _ -> :off
    end
  end

  defp repair({mode, list} = order, opts) do
    {:ok, entries} = BodyRepair.parse(list)
    listed = Map.new(entries, &{&1.hmac, &1})
    by = DateTime.add(DateTime.utc_now(), @budget_ms, :millisecond)

    with :ok <- NoteScan.guard(),
         {:ok, found} <- find(nil, listed, [], by, opts),
         {:ok, outcomes} <- each(found, order) do
      missing = Map.keys(listed) -- Enum.map(found, fn {entry, _} -> entry.hmac end)
      Enum.each(missing, &log_note(mode, &1, {:not_found, []}))
      counts = Enum.frequencies(outcomes ++ Enum.map(missing, fn _ -> :not_found end))
      log("done", mode, outcomes: labels(counts))
      Cursor.put(@cursor, %{"mode" => mode, "notes" => list})
    else
      {:error, :no_maintenance_repo = reason} ->
        Logger.error(
          "body repair cannot run",
          Metadata.with_category(:error, :data, reason: reason)
        )

        {:cancel, reason}

      stopped ->
        log("stopped", mode, reason: reason(stopped))
        {:snooze, @retry_s}
    end
  end

  defp reason({:late, reason}), do: reason
  defp reason(:stop), do: :flag_changed

  # `{entry, note_id}` of every listed note, by one walk of the ids.
  defp find(_after, listed, found, _by, _opts) when length(found) == map_size(listed),
    do: {:ok, found}

  defp find(last, listed, found, by, opts) do
    with :ok <- NoteScan.hold(opts, @label, by) do
      case ids(last, NoteScan.positive(opts, :page, @page)) do
        [] ->
          {:ok, found}

        ids ->
          hits = for id <- ids, entry = listed[HMAC.hash_id(id)], do: {entry, id}
          find(List.last(ids), listed, found ++ hits, by, opts)
      end
    end
  end

  defp ids(last, page) do
    query = from(n in Note, where: n.kind == "note", order_by: n.id, limit: ^page, select: n.id)
    query = if last, do: where(query, [n], n.id > ^last), else: query
    Repo.cross_tenant(fn -> Repo.maintenance().all(query) end)
  end

  # The flags are read again before every note.
  defp each(found, {mode, _list} = order) do
    ids = Enum.map(found, &elem(&1, 1))
    entries = Map.new(found, fn {entry, id} -> {id, entry} end)

    from(n in Note, where: n.id in ^ids, select: {n.user_id, n.vault_id, n.id})
    |> NoteScan.owned()
    |> Enum.reduce_while({:ok, []}, fn {user, vault, id}, {:ok, outcomes} ->
      if order() == order do
        {outcome, _facts} = result = BodyRepair.run(user, vault, id, entries[id], @modes[mode])
        log_note(mode, entries[id].hmac, result)
        {:cont, {:ok, [outcome | outcomes]}}
      else
        {:halt, :stop}
      end
    end)
  end

  defp log_note(mode, hmac, {outcome, facts}),
    do: log("note", mode, [note_hmac: hmac, outcome: outcome] ++ facts)

  defp log(what, mode, metadata) do
    Logger.info(
      "body repair #{what}",
      Metadata.with_category(:info, :data, [mode: mode] ++ metadata) |> Metadata.ship_to_loki()
    )
  end

  defp labels(counts),
    do: counts |> Enum.sort() |> Enum.map_join(" ", fn {name, n} -> "#{name}=#{n}" end)
end
