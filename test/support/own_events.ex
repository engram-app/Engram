defmodule Engram.OwnEvents do
  @moduledoc false

  @doc """
  Forwards, as `{event, ref, measurements, metadata}`, only the telemetry
  events the calling test process emits. `:telemetry_test.attach_event_handlers/2`
  is global: in an async suite any other test's event lands in this mailbox
  too, so a count or a `refute_received` flakes. Handlers run in the emitting
  process, so `self()` there is the caller. Detached on test exit.
  """
  @spec attach([:telemetry.event_name()]) :: reference()
  def attach(events) do
    ref = make_ref()
    :ok = :telemetry.attach_many(ref, events, &__MODULE__.forward/4, {self(), ref})
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  @doc false
  def forward(event, measurements, metadata, {pid, ref}) do
    if self() == pid, do: send(pid, {event, ref, measurements, metadata})
  end
end
