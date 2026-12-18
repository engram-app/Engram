defmodule Engram.KeywordStore.Shadow.Opens do
  @moduledoc """
  Implied relevance for the keyword shadow compare (`Engram.KeywordStore.Shadow`):
  which leg ranked the note a user opens next, and how high.

  An ok compare leaves its two ranked top 10s here as NOTE ids (chunks
  folded to their note, first-seen order), for `ttl_ms/0` (10 minutes), at
  most 3 compares per user and `kw_shadow_open_max_users` users per node
  (default 5 000; a new user past it is not recorded, an existing one still
  is). When that user then opens a note the server serves (REST GET by path
  or id, the web app's fetch; MCP get_notes), `opened/2` looks it up and,
  for each live compare whose lists hold it, emits
  `[:engram, :search, :keyword_shadow_open]` once per (compare, note):
  measurements `tantivy_rank` and `sparse_rank` (1-based, 11 when that leg
  did not return it), metadata `found_by` (`tantivy`, `sparse` or `both`).

  Privacy: everything lives in two ETS tables on this node. Nothing is
  persisted or logged, and the event carries no note id, user id or query.
  Note ids are kept as 16-byte binaries, swept on TTL every minute.

  Per node: an open served by another node finds nothing (`Engram.Cache` is
  per node too, with only its evictions synced), so a share of the signal is
  lost. It is a sample, so that is accepted. The Obsidian plugin opens notes
  from its local vault without a server read, so plugin searches leave
  records that no open matches.

  Cost on a read: `:ets.whereis/1`, one `:ets.lookup/2` of the user's at
  most three compares, map lookups, and an `:ets.insert_new/2` only on a
  match. Never a process call, never a raise into the read (a table that vanishes
  mid-call, its owner restarting, is an `ArgumentError` caught here).
  """
  use GenServer

  @compares :kw_shadow_open_compares
  @seen :kw_shadow_open_seen
  @ttl_ms 10 * 60 * 1000
  @per_user 3
  @max_users 5_000
  @sweep_ms 60_000
  @top 10
  @absent @top + 1

  @event [:engram, :search, :keyword_shadow_open]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How long a compare stays matchable, in ms."
  @spec ttl_ms() :: 600_000
  def ttl_ms, do: @ttl_ms

  @doc """
  Keeps one ok compare's ranked note ids for `user_id`. `at` is the
  monotonic ms it happened (now unless a test says otherwise). Called from
  the compare's background task only.
  """
  @spec record(term(), [Ecto.UUID.t()], [Ecto.UUID.t()], integer()) :: :ok
  def record(user_id, tantivy, sparse, at \\ now()) do
    key = to_string(user_id)

    with true <- :ets.whereis(@compares) != :undefined,
         kept when is_list(kept) <- kept(key) do
      live = now() - @ttl_ms
      compare = {:erlang.unique_integer([:positive]), at, ranks(tantivy), ranks(sparse)}
      compares = Enum.take([compare | Enum.filter(kept, &(elem(&1, 1) > live))], @per_user)
      newest = compares |> Enum.map(&elem(&1, 1)) |> Enum.max()
      true = :ets.insert(@compares, {key, newest, compares})
    end

    :ok
  rescue
    # The tables went with their owner (crash or restart) mid-call.
    ArgumentError -> :ok
  end

  # The user's compares still kept, or :full for a new user past the cap.
  defp kept(key) do
    case :ets.lookup(@compares, key) do
      [{^key, _newest, compares}] -> compares
      [] -> if :ets.info(@compares, :size) < max_users(), do: [], else: :full
    end
  end

  defp max_users, do: Application.get_env(:engram, :kw_shadow_open_max_users, @max_users)

  defp ranks(note_ids) do
    note_ids
    |> Enum.take(@top)
    |> Enum.with_index(1)
    |> Enum.reduce(%{}, fn {id, rank}, acc ->
      case dump(id) do
        {:ok, bin} -> Map.put_new(acc, bin, rank)
        :error -> acc
      end
    end)
  end

  @doc """
  `user_id` opened `note_id`: emits one open event per live compare that
  ranked it and has not counted it yet. Always `:ok`.
  """
  @spec opened(term(), term()) :: :ok
  def opened(user_id, note_id) do
    # No match (no table, no compares, a bad id) is the common case: nothing to do.
    _ =
      with true <- :ets.whereis(@compares) != :undefined,
           [{_key, _newest, compares}] <- :ets.lookup(@compares, to_string(user_id)),
           {:ok, bin} <- dump(note_id) do
        live = now() - @ttl_ms
        for {_ref, at, _t, _s} = c <- compares, at > live, do: count(c, bin)
      end

    :ok
  rescue
    # The tables went with their owner (crash or restart) between the
    # `whereis` and a lookup or insert: the read goes on, the open is lost.
    ArgumentError -> :ok
  end

  defp count({ref, at, tantivy, sparse}, bin) do
    t = Map.get(tantivy, bin, @absent)
    s = Map.get(sparse, bin, @absent)

    if min(t, s) < @absent and :ets.insert_new(@seen, {{ref, bin}, at}) do
      :telemetry.execute(@event, %{tantivy_rank: t, sparse_rank: s}, %{found_by: found_by(t, s)})
    end
  end

  defp found_by(t, s) when t < @absent and s < @absent, do: :both
  defp found_by(t, _s) when t < @absent, do: :tantivy
  defp found_by(_t, _s), do: :sparse

  defp dump(id) when is_binary(id), do: Ecto.UUID.dump(id)
  defp dump(_id), do: :error

  @doc false
  # Compares kept for `user_id` (tests).
  def size(user_id) do
    case :ets.lookup(@compares, to_string(user_id)) do
      [{_key, _newest, compares}] -> length(compares)
      [] -> 0
    end
  end

  @doc "Drops users whose newest compare and counted opens are past the TTL at `now`."
  @spec sweep(integer()) :: :ok
  def sweep(now) do
    cutoff = now - @ttl_ms
    _ = :ets.select_delete(@compares, [{{:_, :"$1", :_}, [{:"=<", :"$1", cutoff}], [true]}])
    _ = :ets.select_delete(@seen, [{{:_, :"$1"}, [{:"=<", :"$1", cutoff}], [true]}])
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def init(_opts) do
    opts = [:named_table, :public, read_concurrency: true, write_concurrency: true]
    _ = :ets.new(@compares, [:set | opts])
    _ = :ets.new(@seen, [:set | opts])
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    :ok = sweep(now())
    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :sweep, @sweep_ms)
end
