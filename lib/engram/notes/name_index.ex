defmodule Engram.Notes.NameIndex do
  @moduledoc """
  Node-local cache of per-vault name indexes for partial path/title search
  (MCP `completion/complete` today, web search next).

  Paths and titles are encrypted at rest and our HMACs only match whole
  values, so partial search must decrypt. Each vault's names are decrypted
  once, in one native call, into a Rust resource (`native/engram_native/src/
  names.rs`); searches run there and return only the top hits. Plaintext
  names never become Elixir terms, so they are not copied per search, not in
  ETS and not in crash dumps. ETS holds only handles.

  Freshness, three layers:

    * the owner subscribes to each cached vault's `sync:<user>:<vault>`
      topic, where `Notes.broadcast_change/6` announces REST/MCP creates,
      renames, moves and deletes with the plaintext path and title, from
      any node;
    * `announce/5` covers the writes that never reach that topic: CRDT
      genesis (every note created in Obsidian) and a checkpoint that
      changes a title;
    * an index older than `@max_age_ms` is rebuilt on its next search,
      regardless of use, so anything still missed (cross-node reordering, a
      rolled-back write) heals within minutes. The old index keeps
      answering while its replacement builds.

  A stale entry only means a stale suggestion: every read still resolves
  through the database and the credential's scope.

  Bursts: a cold vault is built once per burst (single flight; other callers
  wait and get the same handle), events arriving mid-build are buffered and
  replayed, and per client only the newest search runs; an older one still
  waiting returns `:superseded`.
  """

  use GenServer

  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Native
  alias Engram.Notes
  alias Engram.Notes.Location
  alias Engram.Repo

  require Logger

  @table :engram_name_index
  @tickets :engram_name_index_tickets
  @idle_ms :timer.minutes(10)
  @max_age_ms :timer.minutes(5)
  @sweep_ms :timer.minutes(1)
  @max_bytes 128 * 1024 * 1024
  @build_timeout :timer.seconds(30)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  `{:ok, paths, total}` best first, `:superseded` when the same `client`
  sent a newer search for this vault while this one waited, or `:error` when
  the index cannot be built. `vault` must already be scope-checked.
  """
  def search(user, vault, query, limit, client \\ nil) do
    key = {user.id, vault.id, client}
    ticket = :ets.update_counter(@tickets, key, 1, {key, 0})

    with {:ok, handle} <- fetch(user, vault),
         true <- latest?(key, ticket) || :superseded do
      GenServer.cast(__MODULE__, {:touch, vault.id})
      {paths, total} = Native.name_index_search(handle, query, limit)
      {:ok, paths, total}
    end
  end

  @doc """
  Tells every node's index that a note now has this path and title. For
  writes that do not go through `Notes.broadcast_change/6` (CRDT genesis, a
  checkpoint that re-derives the title). Cheap when nothing is cached: one
  PubSub publish with no subscribers.
  """
  def announce(vault_id, note_id, path, title) when is_binary(note_id) and is_binary(path) do
    Phoenix.PubSub.broadcast(
      Engram.PubSub,
      announce_topic(vault_id),
      {:name_index_put, vault_id, note_id, path, title || ""}
    )
  end

  # A ticket swept away mid-request counts as latest.
  defp latest?(key, ticket) do
    case :ets.lookup(@tickets, key) do
      [{_, current}] -> current == ticket
      [] -> true
    end
  end

  defp fetch(user, vault) do
    case :ets.lookup(@table, vault.id) do
      [{_, user_id, handle, _bytes, _used, built}] when user_id == user.id ->
        if fresh?(built), do: {:ok, handle}, else: build_once(user, vault)

      _ ->
        build_once(user, vault)
    end
  end

  # Single flight: the first caller builds, the rest wait for its result.
  defp build_once(user, vault) do
    case GenServer.call(__MODULE__, {:claim, user.id, vault.id}, @build_timeout) do
      {:ready, handle} -> {:ok, handle}
      :error -> :error
      :build -> build(user, vault)
    end
  catch
    # The owner was too busy to answer. Withdraw the claim, so a reply it
    # sends later cannot make this departed caller the vault's builder.
    :exit, {:timeout, _} ->
      GenServer.cast(__MODULE__, {:cancel, vault.id, self()})
      :error
  end

  defp build(user, vault) do
    {rows, keyless, moves} =
      Repo.with_tenant!(user.id, fn ->
        {rows, keyless} = raw_rows(user, vault)
        {rows, keyless, Location.vault_moves(user, vault)}
      end)

    {:ok, dek} = Crypto.get_dek(user)

    result =
      Native.name_index_build(
        dek,
        Crypto.aad_prefix(:notes, :path),
        Crypto.aad_prefix(:notes, :title),
        rows
      )

    case result do
      {:ok, handle, bytes} ->
        _ = put_shown_paths(handle, user, moves)
        _ = put_keyless(handle, user, dek, keyless)
        GenServer.call(__MODULE__, {:built, vault.id, handle, bytes}, @build_timeout)
        {:ok, handle}

      :error ->
        Logger.error("name_index build failed: undecryptable name", vault_id: vault.id)
        GenServer.call(__MODULE__, {:failed, vault.id})
        :error
    end
  end

  # The build decrypts STORED paths. Under a folder moved without a cascade
  # (S5) a note is shown where its folder chain puts it (`Location`), so
  # those notes are re-put at that path (an empty title keeps theirs). The
  # one place this module holds plaintext paths as Elixir terms, and only in
  # a vault holding such a folder (none before S5); `vault_moves/2` is one
  # index probe otherwise.
  defp put_shown_paths(_handle, _user, nil), do: :ok

  defp put_shown_paths(handle, user, moves) do
    case Location.listing_paths(user, moves) do
      shown when shown == %{} ->
        :ok

      shown ->
        Native.name_index_patch(
          handle,
          Enum.map(shown, fn {id, path} -> {:put, Ecto.UUID.dump!(id), path, ""} end)
        )
    end
  end

  # Release M: a note with no stored path (release N's shape, M is N's
  # rollback target) has no path for the native build to decrypt, so it is
  # read apart (`keyless_rows/2`) and put at its derived path with its title
  # after the build. One statement, empty in every vault before N.
  defp put_keyless(_handle, _user, _dek, []), do: :ok

  defp put_keyless(handle, user, dek, rows) do
    paths = Location.paths_with(user, dek, rows)

    puts =
      for row <- rows, path = paths[row.id], is_binary(path) do
        raw = Ecto.UUID.dump!(row.id)

        title =
          case Engram.Folders.Rows.decrypt_field(
                 dek,
                 :notes,
                 :title,
                 raw,
                 row.dek_version,
                 row.title_ciphertext,
                 row.title_nonce
               ) do
            {:ok, title} -> title
            :error -> ""
          end

        {:put, raw, path, title}
      end

    if puts != [], do: Native.name_index_patch(handle, puts), else: :ok
  end

  # The vault's live notes in ONE statement, as before release M: the rows
  # the native build decrypts (`{raw id, AAD-bound?, path ct, nonce, title
  # ct, nonce}`), and apart the ones with no stored path (release N's shape,
  # `put_keyless/4`), which carry their location columns.
  defp raw_rows(user, vault) do
    bound = Crypto.row_version_aad_bound()

    Repo.all(
      from(n in Notes.scoped_live(user, vault),
        where: n.kind == "note",
        select:
          map(
            n,
            ^([
                :id,
                :vault_id,
                :deleted_at,
                :path_ciphertext,
                :path_nonce,
                :dek_version,
                :title_ciphertext,
                :title_nonce
              ] ++ Location.fields())
          )
      )
    )
    |> Enum.split_with(&is_binary(&1.path_ciphertext))
    |> then(fn {keyed, keyless} ->
      {Enum.map(keyed, fn n ->
         {Ecto.UUID.dump!(n.id), (n.dek_version || 0) >= bound, n.path_ciphertext, n.path_nonce,
          n.title_ciphertext, n.title_nonce}
       end), keyless}
    end)
  end

  @doc "Drops every cached index on this node (tests)."
  def clear, do: GenServer.call(__MODULE__, :clear)

  # -- Owner --

  @impl true
  def init(_opts) do
    # Broadcasts it receives carry plaintext paths and titles.
    Process.flag(:sensitive, true)
    _ = :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    _ = :ets.new(@tickets, [:named_table, :public, :set, write_concurrency: true])
    schedule_sweep()
    {:ok, %{building: %{}}}
  end

  @impl true
  def handle_call({:claim, user_id, vault_id}, {pid, _} = from, state) do
    state = expire_stuck_build(state, vault_id)
    cached = :ets.lookup(@table, vault_id)

    case {cached, state.building[vault_id]} do
      # Fresh, or stale with its rebuild already running: serve what we have.
      {[{_, ^user_id, handle, _, _, built}], b} when b == nil or b.user_id == user_id ->
        if fresh?(built) or b != nil,
          do: {:reply, {:ready, handle}, state},
          else: start_build(state, pid, user_id, vault_id, false)

      {[], %{user_id: ^user_id} = b} ->
        {:noreply, put_in(state.building[vault_id], %{b | waiters: [from | b.waiters]})}

      # Defense in depth: never hand one user's index or build to another.
      {_, %{}} ->
        {:reply, :error, state}

      {[{_, _other_user, _, _, _, _}], nil} ->
        {:reply, :error, state}

      {[], nil} ->
        start_build(state, pid, user_id, vault_id, true)
    end
  end

  def handle_call({:built, vault_id, handle, bytes}, _from, state) do
    case pop_in(state.building[vault_id]) do
      {nil, state} ->
        {:reply, :ok, state}

      {b, state} ->
        # Changes that landed while the builder read and decrypted.
        _ = Native.name_index_patch(handle, Enum.reverse(b.events))
        :ets.insert(@table, {vault_id, b.user_id, handle, bytes, now(), now()})
        finish(b, {:ready, handle})
        enforce_cap()
        {:reply, :ok, state}
    end
  end

  def handle_call({:failed, vault_id}, _from, state) do
    {:reply, :ok, abandon(state, vault_id)}
  end

  def handle_call(:clear, _from, state) do
    for {vault_id, user_id, _, _, _, _} <- :ets.tab2list(@table), do: drop(vault_id, user_id)
    {:reply, :ok, state}
  end

  # Subscribe BEFORE the builder reads rows; events until :built are
  # buffered. A rebuild of a cached vault is already subscribed.
  defp start_build(state, pid, user_id, vault_id, subscribe?) do
    if subscribe? do
      :ok = Phoenix.PubSub.subscribe(Engram.PubSub, topic(user_id, vault_id))
      :ok = Phoenix.PubSub.subscribe(Engram.PubSub, announce_topic(vault_id))
    end

    ref = Process.monitor(pid)

    b = %{
      builder: {pid, ref},
      user_id: user_id,
      waiters: [],
      events: [],
      started: now()
    }

    {:reply, :build, put_in(state.building[vault_id], b)}
  end

  # A builder alive past the build timeout is not coming back with a result
  # anyone still waits for (its own claim may have timed out): re-elect.
  defp expire_stuck_build(state, vault_id) do
    deadline = now() - @build_timeout

    case state.building[vault_id] do
      %{started: started} when started < deadline -> abandon(state, vault_id)
      _ -> state
    end
  end

  # Keeps the subscriptions while a cached (stale) index still uses them.
  defp abandon(state, vault_id) do
    case pop_in(state.building[vault_id]) do
      {nil, state} ->
        state

      {b, state} ->
        finish(b, :error)
        if :ets.lookup(@table, vault_id) == [], do: unsubscribe(b.user_id, vault_id)
        state
    end
  end

  defp finish(%{builder: {_pid, ref}, waiters: waiters}, reply) do
    Process.demonitor(ref, [:flush])
    Enum.each(waiters, &GenServer.reply(&1, reply))
  end

  @impl true
  def handle_cast({:cancel, vault_id, pid}, state) do
    case state.building[vault_id] do
      %{builder: {^pid, _}} -> {:noreply, abandon(state, vault_id)}
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:touch, vault_id}, state) do
    _ = :ets.update_element(@table, vault_id, {5, now()})
    {:noreply, state}
  end

  @impl true
  def handle_info(%Phoenix.Socket.Broadcast{event: "note_changed", payload: payload}, state) do
    {:noreply, route_burst([event_of(payload)], state)}
  end

  # A folder rename or move (broadcast after its commit): an S5 one
  # (`Engram.Folders.WriteStop`) writes no note row and so sends no per-note
  # event. Mark the cached index stale (the next search rebuilds it with
  # shown paths, `put_shown_paths/3`, while this one answers), and drop a
  # build in flight: it may have read rows from before the move (its waiters
  # get `:error`, an empty completion, and the next search builds again).
  def handle_info(
        %Phoenix.Socket.Broadcast{event: "folder_changed", topic: "sync:" <> ids},
        state
      ) do
    case String.split(ids, ":", parts: 2) do
      [_user_id, vault_id] ->
        _ = :ets.update_element(@table, vault_id, {6, now() - @max_age_ms - 1})
        {:noreply, abandon(state, vault_id)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:name_index_put, vault_id, id, path, title}, state) do
    {:noreply, route_burst([put_event(vault_id, id, path, title)], state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.building, fn {_, b} -> elem(b.builder, 1) == ref end) do
      nil -> {:noreply, state}
      {vault_id, _} -> {:noreply, abandon(state, vault_id)}
    end
  end

  def handle_info(:sweep, state) do
    idle = now() - @idle_ms

    # Idle only: a stale index in use is replaced by its next search.
    for {vault_id, user_id, _, _, used, _} <- :ets.tab2list(@table),
        used < idle and not Map.has_key?(state.building, vault_id),
        do: drop(vault_id, user_id)

    # Patches grow an index past its build-time size; re-measure, then cap.
    for {vault_id, _, handle, _, _, _} <- :ets.tab2list(@table),
        do: :ets.update_element(@table, vault_id, {4, Native.name_index_bytes(handle)})

    enforce_cap()
    # A ticket only orders searches already in flight; a sweep cannot lose one.
    :ets.delete_all_objects(@tickets)
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp event_of(%{"vault_id" => vault_id, "event_type" => "upsert", "id" => id} = p),
    do: put_event(vault_id, id, p["path"] || "", p["title"] || "")

  defp event_of(%{"vault_id" => vault_id, "event_type" => "delete", "id" => id} = p) do
    case Ecto.UUID.dump(id) do
      {:ok, raw} -> {vault_id, {:delete, raw, p["path"] || ""}}
      :error -> nil
    end
  end

  defp event_of(_payload), do: nil

  defp put_event(vault_id, id, path, title) do
    case Ecto.UUID.dump(id) do
      {:ok, raw} -> {vault_id, {:put, raw, path, title}}
      :error -> nil
    end
  end

  # Patches are a dirty NIF call each, queued behind every other dirty NIF on
  # prod's one dirty scheduler. Drain whatever else is already queued and
  # apply each vault's events in ONE call, so a bulk import cannot back the
  # owner up. ponytail: capped at 500 per drain; the rest drains next turn.
  defp route_burst(first, state) do
    events = Enum.reject(first ++ drain_queued(500), &is_nil/1)

    events
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(state, fn {vault_id, vault_events}, state ->
      route(vault_id, vault_events, state)
    end)
  end

  defp drain_queued(0), do: []

  defp drain_queued(n) do
    receive do
      %Phoenix.Socket.Broadcast{event: "note_changed", payload: p} ->
        [event_of(p) | drain_queued(n - 1)]

      {:name_index_put, vault_id, id, path, title} ->
        [put_event(vault_id, id, path, title) | drain_queued(n - 1)]
    after
      0 -> []
    end
  end

  # Patch a cached index (still serving during a rebuild), and buffer for one
  # being built; else drop. `events` are in arrival order.
  defp route(vault_id, events, state) do
    cached = :ets.lookup(@table, vault_id)
    _ = with [{_, _, handle, _, _, _}] <- cached, do: Native.name_index_patch(handle, events)

    case state.building[vault_id] do
      %{} = b -> put_in(state.building[vault_id], %{b | events: Enum.reverse(events, b.events)})
      nil -> state
    end
  end

  # LRU down to the cap.
  defp enforce_cap do
    entries = :ets.tab2list(@table)
    total = Enum.reduce(entries, 0, fn e, acc -> acc + elem(e, 3) end)

    if total > @max_bytes do
      _left =
        entries
        |> Enum.sort_by(&elem(&1, 4))
        |> Enum.reduce_while(total, fn {vault_id, user_id, _, b, _, _}, left ->
          drop(vault_id, user_id)
          if left - b > @max_bytes, do: {:cont, left - b}, else: {:halt, left - b}
        end)
    end

    :ok
  end

  # The handle's native memory is freed once no process references it.
  defp drop(vault_id, user_id) do
    :ets.delete(@table, vault_id)
    unsubscribe(user_id, vault_id)
  end

  # Unregisters every subscription this process holds on each topic.
  defp unsubscribe(user_id, vault_id) do
    Phoenix.PubSub.unsubscribe(Engram.PubSub, topic(user_id, vault_id))
    Phoenix.PubSub.unsubscribe(Engram.PubSub, announce_topic(vault_id))
  end

  defp fresh?(built), do: now() - built < @max_age_ms
  defp topic(user_id, vault_id), do: "sync:#{user_id}:#{vault_id}"
  defp announce_topic(vault_id), do: "name_index:#{vault_id}"
  defp now, do: System.monotonic_time(:millisecond)
  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end
