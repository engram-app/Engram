defmodule Engram.Notes.CrdtRoom do
  @moduledoc """
  The one door to `Yex.Sync.SharedDoc.update_doc/3`. Every server-side write or
  probe that runs a fun inside a live room goes through `update_doc/3` here.

  Why it exists: since y_ex 0.13 a fun that raises inside the room no longer
  crashes the room. `SharedDoc.update_doc/3` returns `{:error, e}` (or
  `{:error, {kind, reason}}` for a throw/exit) instead, and because
  `Yex.Doc.transaction/3` commits in `after`, any ops the fun applied before
  raising are already committed and broadcast. Before 0.13 that raise surfaced
  as a caller-side `:exit`, which every caller logged. Now it is a return value
  that a bare `SharedDoc.update_doc(room, fun); :ok` reports as success.

  This wrapper turns that return into a logged `{:error, {:room_raised, tag}}`
  so no caller can miss it. `tag` is a sanitized class name (never the
  exception message, which can carry a path or note text).

  Exits are NOT caught: `:noproc`, a call timeout or a room dying mid-call
  still exit the caller, exactly as `GenServer.call/3` does, because each
  caller treats those differently.
  """

  alias Engram.Logger.Metadata
  alias Yex.Sync.SharedDoc

  require Logger

  @default_timeout 5_000

  # Same idle delay Phoenix gives channels and Bandit gives connections.
  @default_hibernate_after_ms 15_000

  @type result :: :ok | {:error, {:room_raised, String.t()}}

  @doc """
  The `GenServer` start options every room (note and index) takes, beside
  its name.

  `hibernate_after`: a room is a `y_ex` process, so its loop is not ours to
  return `:hibernate` from. Without it the room kept, until it exited, every
  binary bind and its last handshake touched: the decrypted snapshot, the
  tail rows and the full state a STEP2 reply encodes (1-2x the note, held
  for up to `idle_exit_ms`). A room idle this long collects them; the doc
  itself lives in the NIF and is untouched. Configurable for tests
  (`config :engram, Engram.Notes.CrdtRoom, hibernate_after_ms: ...`).
  """
  @spec start_opts() :: keyword()
  def start_opts do
    ms =
      :engram
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:hibernate_after_ms, @default_hibernate_after_ms)

    [hibernate_after: ms]
  end

  @doc """
  Called by a room's persistence `bind/3`, which runs INSIDE the room
  (`SharedDoc.init`). Two things every room (note and index) needs:

    * Trapping exits makes gen_server intercept the supervisor's `:shutdown`
      on a deploy and run `terminate/2` → `unbind/3` (a checkpoint), instead
      of dying unflushed.
    * A process label, `{#{inspect(__MODULE__)}, kind}`, so the WebSocket
      poller attributes the room's binaries and mail to `note_room` or
      `index_room` (`Engram.Telemetry.WebSocketPoller`). The kind only:
      never a note, vault or user id.

  Guarded on `:"$initial_call"` (set by proc_lib for GenServers) so a direct
  `bind/3` from a bare test process does not leak `trap_exit` into the test,
  where it would swallow linked-process crashes.
  """
  @spec enter(:note | :index) :: :ok
  def enter(kind) when kind in [:note, :index] do
    if Process.get(:"$initial_call") != nil do
      Process.flag(:trap_exit, true)
      Process.set_label({__MODULE__, kind})
    end

    :ok
  end

  @doc """
  Runs `fun` inside a room and hands its value back: `{:ran, value}`, or
  `call`'s own result when the fun did not run or the call did not return
  `:ok` (a dead room, a raise, a room that died after the fun, as a refused
  tail append makes it). `call` is the caller's room push, taking the
  in-room fun: `update_doc/3` under that caller's own exit handling.

  The fun's value comes back by message, tagged with a per-call ref: the
  message is sent before the room replies, and Erlang orders messages
  between one pair of processes, so it is in the mailbox when `call`
  returns. A call that timed out and runs the fun later leaves a message no
  later call matches (#953 retro-review F4).
  """
  @spec run(((Yex.Doc.t() -> :ok) -> term()), (Yex.Doc.t() -> value)) :: {:ran, value} | term()
        when value: term()
  def run(call, fun) when is_function(call, 1) and is_function(fun, 1) do
    parent = self()
    ref = make_ref()

    result =
      call.(fn doc ->
        send(parent, {ref, fun.(doc)})
        :ok
      end)

    receive do
      {^ref, value} -> if result == :ok, do: {:ran, value}, else: result
    after
      0 -> result
    end
  end

  @doc """
  Runs `fun` inside `room` and returns `:ok`, or `{:error, {:room_raised, tag}}`
  when `fun` raised, threw or exited inside the room (logged at `:error`).

  Options: `:timeout` (default 5 s, the y_ex default) and `:metadata`, extra
  log metadata such as `note_id:` or `vault_id:`.
  """
  @spec update_doc(GenServer.server(), (Yex.Doc.t() -> term()), keyword()) :: result()
  def update_doc(room, fun, opts \\ []) when is_function(fun, 1) do
    case SharedDoc.update_doc(room, fun, Keyword.get(opts, :timeout, @default_timeout)) do
      :ok ->
        :ok

      {:error, raised} ->
        tag = raised_tag(raised)

        Logger.error(
          "crdt room write raised inside the room",
          Metadata.with_category(
            :error,
            :sync,
            Keyword.put(Keyword.get(opts, :metadata, []), :reason, tag)
          )
        )

        {:error, {:room_raised, tag}}
    end
  end

  # y_ex 0.13 `handle_call({:update_doc, fun})`: `rescue e -> {:error, e}`,
  # `catch kind, reason -> {:error, {kind, reason}}`.
  defp raised_tag({kind, reason}) when kind in [:throw, :exit],
    do: "#{kind} #{Metadata.safe_exit_reason(reason)}"

  defp raised_tag(exception), do: Metadata.safe_reason(exception)
end
