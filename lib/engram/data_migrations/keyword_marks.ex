defmodule Engram.DataMigrations.KeywordMarks do
  @moduledoc """
  Marks the chunk rows that release 0.122.0 covered in kwsearch and could not
  mark (Engram#3157 without Engram#3135).

  A bulk load gives a row no current chunk matches the note's own unmatched
  text (`Indexing.keyword_docs/3`). The mark (`ChunkRows.mark_covered!/3`)
  tells the note's next index pass to feed the points it keeps their own text
  again. Without it that pass can leave the covering text in place, and
  nothing else shows it: the repair walk compares point ids, which match.

  One walk over every live note, per user in note id order: read, decrypt,
  match the rows, and mark the note only when it has a covered row without a
  mark (`Bulk.mark/2`). It feeds kwsearch nothing (what it holds is still the
  note's own words), queues no job and calls no embedder.

    * **Bounded:** a pass stops after 15 minutes; a read holds at most
      200 notes and 8 MB of content, a bigger note goes alone.
    * **Resumable:** the position and the counts are stored after every read
      (`Engram.Maintenance.Cursor`), so a restart or another node goes on
      from there.
    * **Once:** the ledger closes it. A note that could not be read, or that
      changed between the read and the mark, is tried again alone on every
      later pass, never with a second walk, and keeps the ledger open.

  Each pass that has the walk behind it ends with one line, "keyword marks
  walk done", in counts: `checked`, `marked`, `left` (to try again) and
  `edited` (a row matches nothing because the note's own index pass is due).

  Blind spot: a covered note edited before the walk reached it looks like any
  other note once its index pass ran, so it is not found and not counted.

  Off with `keyword_reconcile`, as the repair is. While the feed is off a pass
  reads nothing and the ledger stays open (turning the feed on does not reload
  kwsearch by itself). The first hourly run after both are on starts the walk.
  """
  @behaviour Engram.DataMigration

  alias Engram.Accounts.User
  alias Engram.Backfill.TenantScan
  alias Engram.Crypto.RotationGate
  alias Engram.DataMigration
  alias Engram.DataMigrations
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Tantivy.Bulk
  alias Engram.Maintenance.Cursor
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Workers.ReconcileKeywordIndex

  require Logger

  @cursor "keyword_covered_marks"
  @budget_ms :timer.minutes(15)
  @page 200
  @read_bytes 8_000_000
  # More unreadable notes than this is a fault to look at, not a list to keep.
  @max_left 500
  # Ids a closing line names; the stored cursor holds them all.
  @log_left 50
  @start %{"checked" => 0, "marked" => 0, "edited" => 0, "left" => []}

  @impl true
  def name, do: "keyword_covered_marks"

  @impl true
  def version, do: 1

  @impl true
  def enabled?, do: ServiceConfig.get(:keyword_reconcile, true) != false

  @impl true
  def run_pass, do: run_pass([])

  @doc false
  @spec run_pass(keyword()) :: :done | {:more, keyword()}
  def run_pass(opts) do
    if KeywordStore.feed?() do
      pass(opts)
    else
      # Waiting, not stuck: a self-host may never turn the feed on.
      :ok = DataMigrations.hold_clock(name())
      {:more, blocked: :feed_off}
    end
  end

  defp pass(opts) do
    limits = %{
      until: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms),
      page: Keyword.get(opts, :page, @page)
    }

    case walk(Cursor.get(@cursor) || @start, limits) do
      {:ok, state} ->
        state |> retry_left() |> finish()

      {:stop, state, why} ->
        :ok = log("stopped", state)
        {:more, if(why == :hit_budget, do: [hit_budget: true], else: [blocked: why])}
    end
  end

  defp walk(%{"walked" => true} = state, _limits), do: {:ok, state}

  defp walk(state, limits) do
    (state["after_user"] || :start)
    |> TenantScan.stream_user_ids()
    |> Enum.reduce_while({:ok, state}, fn user_id, {:ok, state} ->
      case walk_user(user_id, state, limits) do
        {:ok, state} -> {:cont, {:ok, put(state, %{"after_user" => user_id, "note" => nil})}}
        stop -> {:halt, stop}
      end
    end)
    |> case do
      {:ok, state} -> {:ok, put(state, %{"walked" => true})}
      stop -> stop
    end
  end

  # A soft-deleted account is not walked, as the repair does not walk it.
  defp walk_user(user_id, state, limits) do
    case Repo.get(User, user_id) do
      %User{deleted_at: nil} = user ->
        # The note cursor belongs to the user it was stored for.
        state = if state["user"] == user_id, do: state, else: Map.put(state, "note", nil)
        read_on(user, Map.put(state, "user", user_id), limits)

      _gone ->
        {:ok, state}
    end
  end

  defp read_on(user, state, limits) do
    with :ok <- RotationGate.check(user.id),
         [_ | _] = page <- page(user.id, state["note"], limits.page) do
      ids = one_read(page)
      got = Bulk.mark(user, ids)
      left = state["left"] ++ for(id <- got.left, do: [user.id, id])

      cond do
        length(left) > @max_left ->
          # Not stored, so the next pass reads this page again; logged whole.
          {:stop, %{state | "left" => left}, :too_many_left}

        # After the read, so every pass moves on by at least one.
        System.monotonic_time(:millisecond) >= limits.until ->
          {:stop, passed(state, ids, got, left), :hit_budget}

        true ->
          read_on(user, passed(state, ids, got, left), limits)
      end
    else
      [] -> {:ok, state}
      {:error, _rotating} -> {:stop, state, :rotation}
    end
  end

  defp passed(state, ids, got, left) do
    put(state, %{
      "note" => List.last(ids),
      "checked" => state["checked"] + length(ids),
      "marked" => state["marked"] + got.marked,
      "edited" => state["edited"] + got.edited,
      "left" => left
    })
  end

  defp page(user_id, after_note, size) do
    {:ok, rows} =
      Repo.with_tenant(user_id, fn ->
        Repo.index_order_only(fn ->
          user_id
          |> ReconcileKeywordIndex.page_query(after_note, size)
          |> Repo.all(prepare: :unnamed)
        end)
      end)

    for {id, _chunks, bytes, _digest} <- rows, do: {id, bytes}
  end

  # The first notes of the page that fit one read, at least one.
  defp one_read([{first, bytes} | rest]) do
    rest
    |> Enum.reduce_while({[first], bytes}, fn {id, size}, {ids, total} ->
      if total + size > @read_bytes,
        do: {:halt, {ids, total}},
        else: {:cont, {[id | ids], total + size}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # One note a read: these are few, and their sizes are not known here.
  defp retry_left(%{"left" => []} = state), do: state

  defp retry_left(%{"left" => left} = state) do
    {left, state} =
      Enum.flat_map_reduce(left, state, fn [user_id, note_id] = pair, state ->
        with %User{deleted_at: nil} = user <- Repo.get(User, user_id),
             :ok <- RotationGate.check(user_id) do
          got = Bulk.mark(user, [note_id])

          {if(got.left == [], do: [], else: [pair]),
           %{
             state
             | "marked" => state["marked"] + got.marked,
               "edited" => state["edited"] + got.edited
           }}
        else
          {:error, _rotating} -> {[pair], state}
          _gone -> {[], state}
        end
      end)

    put(state, %{"left" => left})
  end

  defp finish(state) do
    :ok = log("done", state)

    case length(state["left"]) do
      0 ->
        :ok = Cursor.reset(@cursor)
        :done

      left ->
        {:more, left: left}
    end
  end

  # Counts in the message, and the notes left by id: one that never reads keeps
  # `left` over 0, so it has to be findable. "done" with left=0 is what a
  # keyword read switch waits for.
  defp log(how, state) do
    Logger.info(
      "keyword marks walk #{how}: checked=#{state["checked"]} marked=#{state["marked"]} " <>
        "left=#{length(state["left"])} edited=#{state["edited"]}",
      DataMigration.progress_metadata(left_ids(state["left"]))
    )
  end

  defp left_ids([]), do: []

  # One string: every formatter prints it (the text one drops lists).
  defp left_ids(left),
    do: [note_ids: left |> Enum.take(-@log_left) |> Enum.map_join(" ", &List.last/1)]

  defp put(state, changes) do
    state = Map.merge(state, changes)
    :ok = Cursor.put(@cursor, state)
    state
  end
end
