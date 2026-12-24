defmodule Engram.Notes.TreeGateTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Engram.Notes.TreeGate

  setup do
    %{gate: start_supervised!({TreeGate, name: nil, limit: 2})}
  end

  defp build(gate, vault, opts \\ []) do
    me = self()

    spawn_link(fn ->
      TreeGate.run(
        vault,
        fn ->
          send(me, {:building, self(), vault})
          receive do: (:done -> :ok)
        end,
        [gate: gate] ++ opts
      )
    end)
  end

  test "one build per vault at a time, another vault's beside it", %{gate: gate} do
    first = build(gate, "a")
    assert_receive {:building, ^first, "a"}
    second = build(gate, "a")
    other = build(gate, "b")

    assert_receive {:building, ^other, "b"}
    refute_receive {:building, ^second, _}, 100

    send(first, :done)
    assert_receive {:building, ^second, "a"}
  end

  test "a wait past the budget builds anyway, and says so", %{gate: gate} do
    first = build(gate, "a")
    assert_receive {:building, ^first, "a"}

    log =
      capture_log(fn ->
        assert TreeGate.run("a", fn -> :built end, gate: gate, timeout: 20) == :built
      end)

    assert log =~ "vault tree gate"
  end

  test "an error frees the slot", %{gate: gate} do
    assert_raise RuntimeError, fn -> TreeGate.run("a", fn -> raise "boom" end, gate: gate) end
    next = build(gate, "a")
    assert_receive {:building, ^next, "a"}
  end
end
