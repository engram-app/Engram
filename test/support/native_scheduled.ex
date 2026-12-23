defmodule Engram.NativeScheduled do
  @moduledoc false
  import ExUnit.Assertions

  @event [:engram, :nif, :call, :stop]

  @doc "The calling test process's own NIF call events (`Engram.OwnEvents.attach/1`)."
  def attach_nif_events, do: Engram.OwnEvents.attach([@event])

  # `call.(n)` must reach NIF `nif` with exactly `n` input bytes, as
  # `Engram.Native` counts them. Asserts the `sized/4` boundary: `max`
  # (default 16 KB) runs on the calling scheduler, one byte more on a dirty one.
  def assert_scheduled(nif, call, max \\ 16_384) do
    ref = attach_nif_events()

    for {n, dirty} <- [{max, false}, {max + 1, true}] do
      call.(n)
      assert_receive {_, ^ref, %{input_bytes: ^n}, %{nif: ^nif, dirty: ^dirty}}
    end

    :telemetry.detach(ref)
  end
end
