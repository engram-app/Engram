defmodule Engram.KeyRingTest do
  # The secret_key_base tests mutate app env read by CheckoutBindingTest.
  use ExUnit.Case, async: false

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

  describe "secret_key_base keys" do
    setup do
      original = Application.get_env(:engram, :secret_key_base_previous)
      on_exit(fn -> Application.put_env(:engram, :secret_key_base_previous, original) end)
    end

    test "secret_key_base/0 is the endpoint's key (Pager, CheckoutBinding)" do
      assert KeyRing.secret_key_base() ==
               Application.fetch_env!(:engram, EngramWeb.Endpoint)[:secret_key_base]
    end

    test "secret_key_bases/0 lists current, then the optional previous" do
      Application.put_env(:engram, :secret_key_base_previous, "old")
      assert [current: current, previous: "old"] = KeyRing.secret_key_bases()
      assert current == KeyRing.secret_key_base()
    end
  end
end
