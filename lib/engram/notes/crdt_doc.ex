defmodule Engram.Notes.CrdtDoc do
  @moduledoc """
  Per-note Yjs document room.

  Thin wrapper over `Yex.Sync.SharedDoc`, which implements the y-protocols
  sync + awareness handshake server-side and owns the single mutable
  `Yex.Doc` (single-owner — a yrs doc is not safe for concurrent mutation).
  One process per active note, cluster-wide singleton enforced by
  `Engram.Notes.CrdtRegistry` via `:global` name registration.

  The doc is created with `offset_kind: :utf16` (spec §12a contract 4),
  matching Yjs JS clients. Persistence is supplied via the `:persistence`
  launch param; the stub (`Engram.Notes.CrdtPersistence`) is replaced by the
  real Postgres impl in Task 7.

  A `CrdtCheckpointTimer` is started alongside each room and linked to it,
  so the timer exits when the room exits. The timer receives `:activity`
  messages via `CrdtCheckpointTimer.notify_activity/1` from the persistence
  layer's `update_v1` callback (Task 9) and debounces snapshots to at most
  once every 5 s idle / 60 s ceiling.
  """

  alias Engram.Notes.{CrdtCheckpointTimer, CrdtRoom}

  # Room ALLOCATION, the counterpart to `[:engram, :crdt, :room_drain]`. Until
  # #1409 this subsystem counted rooms leaving but never rooms arriving, so
  # "how many rooms did that import allocate" — the question the detached
  # genesis seed exists to change the answer to — was unanswerable. Residency is
  # not a substitute: it is instantaneous, and with an idle drain a burst of
  # rooms can come and go entirely between two samples.
  @start_event [:engram, :crdt, :room_start]

  @doc """
  Start a room for `note_id` and its companion checkpoint timer. Opts must
  carry `:user_id` and `:vault_id` (threaded to the persistence module and
  the timer). The room is registered under `{:global, _}`.
  """
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()} | :ignore
  def start_link(opts) do
    note_id = Keyword.fetch!(opts, :note_id)
    user_id = Keyword.fetch!(opts, :user_id)
    vault_id = Keyword.fetch!(opts, :vault_id)
    # Which call path allocated this room. `count` alone answers "how many"
    # but not "why", and the 2026-08-19 staging import needed exactly that:
    # 406 rooms for 1,516 notes, with no way to tell which 27% of notes still
    # demanded one. Defaults to :unknown so a caller that forgets shows up as
    # a named bucket rather than silently joining a legitimate one.
    source = Keyword.get(opts, :source, :unknown)
    name = Engram.Notes.CrdtRegistry.global_name(note_id)

    case Yex.Sync.SharedDoc.start_link(
           [
             doc_name: note_id,
             # Must match `CrdtBridge.new_doc/0` — UTF-16 offsets are wire-compatible
             # with Yjs JS clients; the y_ex default (:bytes) is NOT.
             doc_option: %Yex.Doc.Options{offset_kind: :utf16},
             persistence:
               {Engram.Notes.CrdtPersistence,
                %{user_id: user_id, vault_id: vault_id, note_id: note_id}},
             auto_exit: true
           ],
           [name: name] ++ CrdtRoom.start_opts()
         ) do
      {:ok, room_pid} = result ->
        # Emitted here, not in CrdtRegistry.ensure_started/3: this is the only
        # place a room process is actually created, so `already_started` races
        # and cluster-wide lookups that resolve to an existing room correctly do
        # NOT count as allocations.
        :telemetry.execute(@start_event, %{count: 1}, %{source: source})

        # Start the debounced checkpoint timer linked to this room. The timer
        # exits when the room exits (Process.link inside CrdtCheckpointTimer.init).
        {:ok, timer_pid} =
          CrdtCheckpointTimer.start_link(
            room_pid: room_pid,
            user_id: user_id,
            vault_id: vault_id,
            note_id: note_id,
            # Opt-in idle drain (#1152). Absent for note rooms — they are bounded
            # by auto_exit already, since a note is observed only while open.
            idle_exit_ms: Keyword.get(opts, :idle_exit_ms)
          )

        # Store the timer pid in the room's process dictionary so that
        # CrdtPersistence.update_v1 (which runs inside the room GenServer)
        # can call notify_activity/1 without a separate registry lookup.
        :ok =
          CrdtRoom.update_doc(room_pid, fn _doc ->
            Process.put(:crdt_timer_pid, timer_pid)
          end)

        result

      error ->
        error
    end
  end

  @doc false
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :note_id)},
      start: {__MODULE__, :start_link, [opts]},
      # :temporary: a crashed room must NOT be auto-restarted. A restart would
      # come up with zero observers; since y_ex 0.13 such a room exits after
      # `auto_exit_timeout` (5 s) rather than living forever, but a supervisor
      # restart would still re-seed state nobody asked for and burn the
      # restart budget. Rooms are ephemeral; channels restart them on demand
      # via CrdtRegistry.ensure_observed (stale pids are evicted by the
      # channel's monitor).
      restart: :temporary,
      # Rooms flush a full checkpoint in terminate/2. The OTP default of 5_000
      # can brutal-kill that flush mid-write on a deploy, when every room
      # terminates at once and they contend for the DB pool. Nothing is lost
      # when that happens — the encrypted tail-log still holds every update, so
      # the next bind replays it — but the work is wasted and the note reloads
      # the slow way. 15 s buys a large flush time to land.
      shutdown: 15_000
    }
  end
end
