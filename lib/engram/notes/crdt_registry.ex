defmodule Engram.Notes.CrdtRegistry do
  @moduledoc """
  Cluster-wide singleton routing for CRDT doc rooms via `:global`.

  A given note's room lives on exactly one node; `:global` name registration
  enforces the single-owner invariant across the (live, 2026-06-23) BEAM
  cluster. Rooms are ephemeral and rebuildable from Postgres, so a node loss
  simply drops the room — clients re-establish it on reconnect via sync step1
  (no Horde handoff needed; ephemeral rooms don't benefit from it).

  Rooms are started under `Engram.Notes.CrdtDocSupervisor` (a
  `DynamicSupervisor` wired in `Engram.Application`).
  """

  alias Engram.Crypto.DekUnavailableError
  alias Engram.Notes.{CrdtPersistence, CrdtRoom, DocUpdateDedup}
  alias Yex.Sync.SharedDoc

  @sup Engram.Notes.CrdtDocSupervisor

  # The singleton room has `auto_exit: true`, so it stops when its last observer
  # leaves. `:global.whereis_name` can hand back a room that is mid-termination,
  # so a plain `observe/1` GenServer.call would exit and crash the caller. Retry
  # a bounded number of times, yielding so `:global` drops the dead registration
  # and a fresh room is started on the next attempt.
  @observe_attempts 5
  @observe_retry_delay_ms 5

  @doc "The `:global` registration name for a note's doc room."
  @spec global_name(String.t()) :: {:global, {:crdt_doc, String.t()}}
  def global_name(note_id) when is_binary(note_id), do: {:global, {:crdt_doc, note_id}}

  @doc """
  PubSub topic a vault's channels subscribe to, so a room can ask its observers
  to LET GO when it has gone idle (#1152).

  PubSub rather than a node-local registry because rooms are `:global`: a room
  on this node can be observed by channels on any other node. `SharedDoc` also
  keeps its `observer_process` map private, so a room cannot enumerate its own
  observers to message them directly.

  Scoped per VAULT, not per note. A per-note topic meant one subscription per
  room OPEN, and the enroll-everything client opens a room per note — measured
  at 309 bytes per subscription, that is ~725 KB per socket on a 2400-note vault
  and ~707 MB per 1000 such clients, against the then 1024 MB task (now `memory_mib` in engram-infra
  main/envs/prod/ecs.tf) whose memory this feature exists to protect. Self-defeating at the scale #1146 targets.

  Per-vault costs ONE subscription per channel, and needs no extra filtering:
  the drain carries the room pid, and a channel that does not hold that pid in
  `room_doc` already no-ops.
  """
  @spec drain_topic(String.t()) :: String.t()
  def drain_topic(vault_id) when is_binary(vault_id), do: "crdt_room_drain:" <> vault_id

  @doc """
  Find the live room for `note_id` WITHOUT starting one, returning `nil` when
  no room is running anywhere in the cluster. Used by the deliver-out path,
  which must never spin a room for a note nobody is observing.
  """
  @spec lookup(String.t()) :: pid() | nil
  def lookup(note_id) when is_binary(note_id) do
    case :global.whereis_name({:crdt_doc, note_id}) do
      pid when is_pid(pid) -> pid
      :undefined -> nil
    end
  end

  @doc """
  Terminate a note's live room WITHOUT running its unbind checkpoint:
  unregister the :global name first (so lookups stop resolving to the dying
  pid — NOTE: :global registration uses the INNER term `{:crdt_doc, id}`, not
  the `{:global, …}` wrapper `global_name/1` returns for GenServer `name:`),
  then a brutal `:kill` (untrappable, skips terminate → unbind → checkpoint).
  Safe on dead/absent rooms (both steps are idempotent no-ops). Used by the
  deliver-out quarantine (a room that failed to converge must not persist)
  and vault deletion (a room must not outlive its vault, #954). Nothing is
  lost: every room update is already in the durable tail-log.
  """
  @spec terminate_room(String.t()) :: :ok
  def terminate_room(note_id) when is_binary(note_id), do: terminate_rooms([note_id])

  @doc """
  `terminate_room/1` for many notes, with one cluster-wide
  `DocUpdateDedup.forget/1`: every caller is discarding the room's state or
  the note itself, so a remembered room-free update must not be acked from
  memory any more.
  """
  @spec terminate_rooms([String.t()]) :: :ok
  def terminate_rooms(note_ids) when is_list(note_ids) do
    Enum.each(note_ids, &kill_room/1)
    DocUpdateDedup.forget(note_ids)
  end

  defp kill_room(note_id) when is_binary(note_id) do
    case :global.whereis_name({:crdt_doc, note_id}) do
      :undefined ->
        :ok

      pid when is_pid(pid) ->
        _ = :global.unregister_name({:crdt_doc, note_id})
        Process.exit(pid, :kill)
        :ok
    end
  end

  @doc """
  Idempotently start (or find) the singleton room for `note_id`.

  Returns `{:ok, pid}` whether the room was just started or was already
  running on any node in the cluster.
  """
  @spec ensure_started(String.t(), String.t(), String.t(), atom()) ::
          {:ok, pid()} | {:error, term()}
  def ensure_started(user_id, vault_id, note_id, source \\ :unknown) do
    case :global.whereis_name({:crdt_doc, note_id}) do
      pid when is_pid(pid) ->
        {:ok, pid}

      :undefined ->
        # `source` rides along only to be attached to the room_start telemetry
        # in CrdtDoc.start_link/1 — a lookup that resolves an existing room
        # above never emits, so it is deliberately not tagged here.
        spec =
          {Engram.Notes.CrdtDoc,
           [note_id: note_id, user_id: user_id, vault_id: vault_id, source: source]}

        case DynamicSupervisor.start_child(@sup, spec) do
          {:ok, pid} -> {:ok, pid}
          # Lost the cluster-wide race — another node registered first.
          {:error, {:already_started, pid}} -> {:ok, pid}
          # bind/3 found no live note for this user and vault.
          {:error, {:shutdown, :note_not_found}} -> {:error, :not_found}
          # bind/3 could not load the user's key: the client's retry may.
          {:error, {%DekUnavailableError{}, _stack}} -> {:error, :room_unavailable}
          {:error, _} = err -> err
        end
    end
  end

  @doc """
  Ensure the singleton room for `note_id` is started AND observed by the
  CALLING process, recovering from the auto-exit race.

  Must be called from the process that should receive `{:yjs, frame, room}`
  broadcasts (the channel), since `SharedDoc.observe/1` registers `self()`.
  Returns `{:error, :room_unavailable}` if the room keeps auto-exiting across
  every attempt.
  """
  @spec ensure_observed(String.t(), String.t(), String.t(), atom()) ::
          {:ok, pid()} | {:error, term()}
  def ensure_observed(user_id, vault_id, note_id, source \\ :unknown) do
    observe_with_retry(
      fn -> ensure_started(user_id, vault_id, note_id, source) end,
      fn room -> SharedDoc.observe(room) end
    )
  end

  @doc """
  `ensure_observed/4` for a caller that has not proven it owns `note_id`
  (`CrdtTransport.apply_update/6`). A room already running for the note is
  observed only if it is bound to `{user_id, vault_id}`; a room of another
  user or vault answers `{:error, :not_found}` and the caller is never
  registered on it. A cold room needs no check: its `bind/3` refuses a note
  outside this vault.

  The check is one call into the room (`CrdtPersistence.owned_by?/2`, an
  in-memory read), no database round trip.
  """
  @spec ensure_observed_as_owner(String.t(), String.t(), String.t(), atom()) ::
          {:ok, pid()} | {:error, term()}
  def ensure_observed_as_owner(user_id, vault_id, note_id, source \\ :unknown) do
    observe_with_retry(
      fn -> ensure_started(user_id, vault_id, note_id, source) end,
      fn room ->
        if room_owned_by?(room, user_id, vault_id),
          do: SharedDoc.observe(room),
          else: {:error, :not_found}
      end
    )
  end

  # Exits (the room died between lookup and call) propagate to
  # `observe_with_retry/3`, which retries with a fresh room.
  defp room_owned_by?(room, user_id, vault_id) do
    parent = self()
    ref = make_ref()

    _ =
      CrdtRoom.update_doc(room, fn _doc ->
        send(parent, {ref, CrdtPersistence.owned_by?(user_id, vault_id)})
      end)

    receive do
      {^ref, owned} -> owned
    after
      0 -> false
    end
  end

  @doc """
  Retry helper backing `ensure_observed/3`. Calls `start_fun` to obtain a room,
  then `observe_fun` on it; if `observe_fun` exits (the room auto-exited mid
  race), yields and retries with a freshly obtained room. Extracted so the
  retry logic is testable with injected functions.
  """
  @spec observe_with_retry(
          (-> {:ok, room} | {:error, term()}),
          (room -> :ok | {:error, term()}),
          pos_integer()
        ) ::
          {:ok, room} | {:error, term()}
        when room: term()
  def observe_with_retry(start_fun, observe_fun, attempts \\ @observe_attempts)

  def observe_with_retry(_start_fun, _observe_fun, attempts) when attempts <= 0 do
    {:error, :room_unavailable}
  end

  def observe_with_retry(start_fun, observe_fun, attempts) do
    with {:ok, room} <- start_fun.() do
      try do
        case observe_fun.(room) do
          :ok -> {:ok, room}
          {:error, _} = refused -> refused
        end
      catch
        :exit, _reason ->
          Process.sleep(@observe_retry_delay_ms)
          observe_with_retry(start_fun, observe_fun, attempts - 1)
      end
    end
  end
end
