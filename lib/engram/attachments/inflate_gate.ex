defmodule Engram.Attachments.InflateGate do
  @moduledoc """
  The per-node gate on server reads of format-3 attachments (spec
  2026-12-16 section 6, "Server reads of v3 rows").

  Only the v3 branch of `Engram.Attachments.Format.reader/2` uses it. A read
  is a *ticket* (`open/2`); each of its segments runs in a *slot*
  (`run/4`): one segment's storage fetch, decrypt and inflate. The slot is
  released when `run/4` returns, before the caller writes that segment to
  its socket, so a slow client never holds a slot.

    * 4 slots per node (`slots/0`).
    * At most 8 open tickets per user per node (`max_reads_per_user/0`);
      a ninth `open/2` is `{:error, :read_busy}` at once.
    * Waiters queue per user and slots go round robin across users, so a
      user's streams wait behind that user's own streams only.
    * A stream's next segment (`:committed`, its headers are out) is served
      before any stream's `:first` segment. A committed wait has no cap; a
      `:first` wait past `first_wait_ms` (default 30 s, app env
      `config :engram, #{inspect(__MODULE__)}, first_wait_ms: ..`) is
      `{:error, :read_busy}`, answered before any header.

  Tickets and slots belong to the process that took them: when it exits,
  they are released. Waiting holds no bytes (the fetch runs in the slot).

  Each wait emits `#{inspect([:engram, :attachments, :inflate_gate, :queued])}`
  (`%{count: 1}`, metadata `%{gate: pid, user: user_id, class: class}`)
  as it is queued, so a caller can tell a wait from a grant without timing.
  """
  use GenServer

  @slots 4
  @max_reads_per_user 8
  @first_wait_ms 30_000
  @queued_event [:engram, :attachments, :inflate_gate, :queued]

  @type ticket :: reference()

  @doc "Slots per node."
  @spec slots() :: pos_integer()
  def slots, do: @slots

  @doc "Concurrent v3 server reads one user may have open on a node."
  @spec max_reads_per_user() :: pos_integer()
  def max_reads_per_user, do: @max_reads_per_user

  @doc "How long a first segment may wait for a slot before `:read_busy`."
  @spec first_wait_ms() :: pos_integer()
  def first_wait_ms,
    do:
      Application.get_env(:engram, __MODULE__, []) |> Keyword.get(:first_wait_ms, @first_wait_ms)

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @doc "Opens a read for `user_id`: `{:ok, ticket}` or `{:error, :read_busy}`."
  @spec open(GenServer.server(), term()) :: {:ok, ticket()} | {:error, :read_busy}
  def open(gate \\ __MODULE__, user_id), do: GenServer.call(gate, {:open, user_id, self()})

  @doc "Closes `ticket` (idempotent)."
  @spec close(GenServer.server(), ticket()) :: :ok
  def close(gate \\ __MODULE__, ticket), do: GenServer.call(gate, {:close, ticket})

  @doc """
  Runs `fun` in a slot of `ticket`'s user: `{:ok, fun.()}` once a slot was
  free, or `{:error, :read_busy}` when a `:first` wait passed its cap. The
  slot is released when `fun` returns or raises.
  """
  @spec run(GenServer.server(), ticket(), :first | :committed, (-> result)) ::
          {:ok, result} | {:error, :read_busy}
        when result: term()
  def run(gate \\ __MODULE__, ticket, class, fun) when class in [:first, :committed] do
    case GenServer.call(gate, {:checkout, ticket, class}, :infinity) do
      :ok ->
        try do
          {:ok, fun.()}
        after
          GenServer.call(gate, {:checkin, ticket})
        end

      {:error, :read_busy} = busy ->
        busy
    end
  end

  @doc false
  # Test introspection: slots held, open tickets, waiters per class.
  def stats(gate \\ __MODULE__), do: GenServer.call(gate, :stats)

  @doc false
  # Test introspection for one user: open tickets and slots held, so a test
  # on the node's gate is not skewed by other users' reads.
  def user_stats(gate \\ __MODULE__, user), do: GenServer.call(gate, {:user_stats, user})

  # -- Server -------------------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok,
     %{
       first_wait_ms: Keyword.get(opts, :first_wait_ms),
       # ticket => %{user: user_id, pid: pid}
       tickets: %{},
       per_user: %{},
       # ticket => pid, the slots in use
       held: %{},
       # pid => monitor ref
       monitors: %{},
       waiting: %{committed: empty_class(), first: empty_class()},
       # waiter id => {class, user, ticket, from, timer}
       waiters: %{}
     }}
  end

  defp empty_class, do: %{order: :queue.new(), by_user: %{}}

  @impl true
  def handle_call({:open, user, pid}, _from, s) do
    if Map.get(s.per_user, user, 0) >= @max_reads_per_user do
      {:reply, {:error, :read_busy}, s}
    else
      ticket = make_ref()

      s =
        s
        |> monitor(pid)
        |> put_in([:tickets, ticket], %{user: user, pid: pid})
        |> update_in([:per_user], &Map.update(&1, user, 1, fn n -> n + 1 end))

      {:reply, {:ok, ticket}, s}
    end
  end

  def handle_call({:close, ticket}, _from, s), do: {:reply, :ok, drop_ticket(s, ticket)}

  def handle_call({:checkout, ticket, class}, {pid, _} = from, s) do
    case s.tickets do
      %{^ticket => %{user: user}} ->
        s = monitor(s, pid)

        if map_size(s.held) < @slots and no_waiters?(s) do
          {:reply, :ok, put_in(s, [:held, ticket], elem(from, 0))}
        else
          {:noreply, enqueue(s, class, user, ticket, from)}
        end

      # Closed (or its owner gone): never a slot.
      _ ->
        {:reply, {:error, :read_busy}, s}
    end
  end

  def handle_call({:checkin, ticket}, _from, s), do: {:reply, :ok, release(s, ticket)}

  def handle_call(:stats, _from, s) do
    {:reply,
     %{
       held: map_size(s.held),
       tickets: map_size(s.tickets),
       waiting_first: count_class(s, :first),
       waiting_committed: count_class(s, :committed)
     }, s}
  end

  def handle_call({:user_stats, user}, _from, s) do
    tickets = for {t, %{user: ^user}} <- s.tickets, into: MapSet.new(), do: t
    held = Enum.count(s.held, fn {t, _pid} -> MapSet.member?(tickets, t) end)
    {:reply, %{tickets: MapSet.size(tickets), held: held}, s}
  end

  @impl true
  def handle_info({:first_timeout, id}, s) do
    case Map.pop(s.waiters, id) do
      {nil, _} ->
        {:noreply, s}

      {{class, user, _ticket, from, _timer}, waiters} ->
        GenServer.reply(from, {:error, :read_busy})
        {:noreply, %{s | waiters: waiters} |> dequeue_id(class, user, id)}
    end
  end

  # A process that exits gives back its tickets, its slots and its waits.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, s) do
    s = %{s | monitors: Map.delete(s.monitors, pid)}
    waits = for {id, {_c, _u, _t, {^pid, _}, _timer}} <- s.waiters, do: id
    s = Enum.reduce(waits, s, &drop_waiter(&2, &1))
    held = for {t, ^pid} <- s.held, do: t
    s = Enum.reduce(held, s, &release(&2, &1))
    owned = for {t, %{pid: ^pid}} <- s.tickets, do: t
    {:noreply, Enum.reduce(owned, s, &drop_ticket(&2, &1))}
  end

  # -- Internals ----------------------------------------------------------------

  defp monitor(s, pid) do
    if Map.has_key?(s.monitors, pid),
      do: s,
      else: put_in(s, [:monitors, pid], Process.monitor(pid))
  end

  defp drop_ticket(s, ticket) do
    case Map.pop(s.tickets, ticket) do
      {nil, _} ->
        s

      {%{user: user}, tickets} ->
        per_user =
          case Map.fetch!(s.per_user, user) do
            1 -> Map.delete(s.per_user, user)
            n -> Map.put(s.per_user, user, n - 1)
          end

        # A wait under a closed ticket is answered busy: it gets no slot.
        stale = for {id, {_c, _u, ^ticket, _f, _t}} <- s.waiters, do: id

        s =
          Enum.reduce(stale, %{s | tickets: tickets, per_user: per_user}, fn id, acc ->
            {_c, _u, _t, from, _timer} = Map.fetch!(acc.waiters, id)
            GenServer.reply(from, {:error, :read_busy})
            drop_waiter(acc, id)
          end)

        release(s, ticket)
    end
  end

  defp drop_waiter(s, id) do
    {{class, user, _ticket, _from, timer}, waiters} = Map.pop(s.waiters, id)
    _ = if timer, do: Process.cancel_timer(timer)
    dequeue_id(%{s | waiters: waiters}, class, user, id)
  end

  defp release(s, ticket) do
    if Map.has_key?(s.held, ticket),
      do: grant_next(%{s | held: Map.delete(s.held, ticket)}),
      else: s
  end

  defp no_waiters?(s), do: map_size(s.waiters) == 0

  defp enqueue(s, class, user, ticket, from) do
    id = make_ref()

    timer =
      if class == :first,
        do: Process.send_after(self(), {:first_timeout, id}, s.first_wait_ms || first_wait_ms())

    s = put_in(s, [:waiters, id], {class, user, ticket, from, timer})
    :telemetry.execute(@queued_event, %{count: 1}, %{gate: self(), user: user, class: class})

    update_in(s, [:waiting, class], fn %{order: order, by_user: by_user} = c ->
      case by_user do
        %{^user => q} ->
          %{c | by_user: Map.put(by_user, user, :queue.in(id, q))}

        _ ->
          %{
            c
            | order: :queue.in(user, order),
              by_user: Map.put(by_user, user, :queue.from_list([id]))
          }
      end
    end)
  end

  # Removes waiter `id` from its user's queue (and the user from the round
  # robin once empty).
  defp dequeue_id(s, class, user, id) do
    update_in(s, [:waiting, class], fn %{order: order, by_user: by_user} = c ->
      q = :queue.delete(id, Map.fetch!(by_user, user))

      if :queue.is_empty(q),
        do: %{c | order: :queue.delete(user, order), by_user: Map.delete(by_user, user)},
        else: %{c | by_user: Map.put(by_user, user, q)}
    end)
  end

  # Hands every free slot to the next waiter: committed streams first, then
  # first segments, round robin across users within each class.
  defp grant_next(s) do
    if map_size(s.held) < @slots do
      case next_waiter(s) do
        nil ->
          s

        {id, s} ->
          {{_class, _user, ticket, from, timer}, waiters} = Map.pop(s.waiters, id)
          _ = if timer, do: Process.cancel_timer(timer)
          GenServer.reply(from, :ok)
          grant_next(%{s | waiters: waiters, held: Map.put(s.held, ticket, elem(from, 0))})
      end
    else
      s
    end
  end

  defp next_waiter(s) do
    Enum.find_value([:committed, :first], fn class ->
      %{order: order, by_user: by_user} = c = s.waiting[class]

      case :queue.out(order) do
        {:empty, _} ->
          nil

        {{:value, user}, order} ->
          {{:value, id}, q} = :queue.out(Map.fetch!(by_user, user))

          c =
            if :queue.is_empty(q),
              do: %{c | order: order, by_user: Map.delete(by_user, user)},
              else: %{c | order: :queue.in(user, order), by_user: Map.put(by_user, user, q)}

          {id, put_in(s, [:waiting, class], c)}
      end
    end)
  end

  defp count_class(s, class),
    do: s.waiting[class].by_user |> Map.values() |> Enum.map(&:queue.len/1) |> Enum.sum()
end
