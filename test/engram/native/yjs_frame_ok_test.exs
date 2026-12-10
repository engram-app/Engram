defmodule Engram.Native.YjsFrameOkTest do
  # async: false: the telemetry handler sees every NIF call in the VM.
  use ExUnit.Case, async: false

  alias Engram.Native

  # Real v1 updates written by the JS Yjs library the clients use, shared
  # with the Rust tests (native/engram_native/src/yjs_bounds.rs).
  @golden_path "native/engram_native/src/testdata/yjs_updates_golden.txt"
  @external_resource @golden_path
  @golden @golden_path
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.map(fn line ->
            [name, hex] = String.split(line, " ")
            {name, Base.decode16!(hex, case: :lower)}
          end)

  defp frame(kind, payload), do: <<0, kind>> <> leb128(byte_size(payload)) <> payload

  defp leb128(n) when n < 0x80, do: <<n>>
  defp leb128(n), do: <<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>> <> leb128(Bitwise.bsr(n, 7))

  test "every golden JS update passes and y_ex applies it" do
    assert length(@golden) > 15

    for {name, update} <- @golden do
      assert Native.yjs_frame_ok?(frame(1, update)), "#{name} as step2"
      assert Native.yjs_frame_ok?(frame(2, update)), "#{name} as update"
      assert :ok = Yex.apply_update(Yex.Doc.new(), update), name
    end
  end

  test "a large real update passes, and the check runs on a dirty scheduler" do
    doc = Yex.Doc.new()
    Yex.Text.insert(Yex.Doc.get_text(doc, "content"), 0, String.duplicate("note text ", 5_000))
    {:ok, update} = Yex.encode_state_as_update(doc)
    assert byte_size(update) > 16_384

    test_pid = self()
    handler = "yjs-frame-ok-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:engram, :nif, :call, :stop],
      fn _event, _measurements, meta, _ ->
        if meta.nif == :yjs_frame_ok, do: send(test_pid, {:dirty, meta.dirty})
      end,
      nil
    )

    try do
      assert Native.yjs_frame_ok?(frame(2, update))
      assert_received {:dirty, true}
      assert Native.yjs_frame_ok?(<<0, 2, 2, 0, 0>>)
      assert_received {:dirty, false}
    after
      :telemetry.detach(handler)
    end
  end

  test "y_ex applies client-sized updates on a dirty scheduler past its cutoff" do
    # The rooms apply client updates through Yex.apply_update/2 and y_ex's
    # sync update path, both of which switch to the DirtyCpu NIF above this
    # many bytes (y_ex 0.14). A y_ex that drops the switch fails here.
    Code.ensure_loaded!(Yex.Nif)
    assert Yex.Nif.dirty_cutoff() <= 16_384
    assert function_exported?(Yex.Nif, :apply_update_v1_dirty, 3)
    assert function_exported?(Yex.Nif, :apply_sync_update_payload_v1_dirty, 3)
  end

  test "state vectors need two bytes per client" do
    assert Native.yjs_sv_ok?(<<0>>)
    assert Native.yjs_sv_ok?(<<1, 5, 3>>)
    refute Native.yjs_sv_ok?(<<128, 128, 128, 128, 15>>)
    refute Native.yjs_sv_ok?(<<>>)
  end
end
