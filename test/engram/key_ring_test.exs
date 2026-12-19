defmodule Engram.KeyRingTest do
  use ExUnit.Case, async: true

  alias Engram.KeyRing

  defp check(expected), do: fn key -> if key == expected, do: {:ok, key}, else: :error end

  test "returns the value and label of the first key that verifies" do
    assert {:ok, "b", :previous} = KeyRing.verify([current: "a", previous: "b"], check("b"))
  end

  test "tries keys in order and stops at the first match" do
    seen = :counters.new(1, [])

    verify = fn key ->
      :counters.add(seen, 1, 1)
      {:ok, key}
    end

    assert {:ok, "a", :current} = KeyRing.verify([current: "a", previous: "b"], verify)
    assert :counters.get(seen, 1) == 1
  end

  test "skips nil and empty keys" do
    assert :error = KeyRing.verify([current: "a", previous: nil, next: ""], check(""))
    assert :error = KeyRing.verify([current: "a", previous: nil], check(nil))
  end

  test ":error when no key verifies" do
    assert :error = KeyRing.verify([current: "a"], check("z"))
    assert :error = KeyRing.verify([], check("a"))
  end

  test "bare keys are labelled by position" do
    assert {:ok, "b", 1} = KeyRing.verify(["a", "b"], check("b"))
  end
end
