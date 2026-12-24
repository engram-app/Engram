defmodule Engram.Native.TreeRowsTest do
  # Not async: the leak test reads the node's native heap.
  use ExUnit.Case, async: false

  alias Engram.Crypto.Envelope
  alias Engram.Native

  @key :binary.copy(<<7>>, 32)
  @prefix "folders:name:"

  defp row(name, opts \\ []) do
    id = Keyword.get(opts, :id, Ecto.UUID.bingenerate())
    bind = Keyword.get(opts, :bind, true)
    {ct, nonce} = Envelope.encrypt(name, @key, if(bind, do: @prefix <> id, else: ""))
    {id, bind, ct, nonce, opts[:parent], Keyword.get(opts, :extra, "")}
  end

  defp decode(rows) do
    {:ok, json, skipped} = Native.tree_rows(@key, @prefix, "name", rows)
    {Jason.decode!("[" <> json <> "]"), skipped}
  end

  test "names, parents and further members come back as JSON" do
    parent = Ecto.UUID.bingenerate()
    odd = "q\" \\ \n ü 日本 \u2028 😀"
    a = row(odd, parent: parent, extra: ~s(,"n":1))
    b = row("", bind: false)

    assert decode([a, b]) ==
             {[
                %{
                  "id" => Ecto.UUID.load!(elem(a, 0)),
                  "parent_id" => Ecto.UUID.load!(parent),
                  "name" => odd,
                  "n" => 1
                },
                %{"id" => Ecto.UUID.load!(elem(b, 0)), "parent_id" => nil, "name" => ""}
              ], 0}

    assert decode([]) == {[], 0}
  end

  test "a name that does not open is counted, wherever it sits" do
    good = row("good")
    # Sealed for another row.
    moved = put_elem(row("moved"), 0, Ecto.UUID.bingenerate())

    for rows <- [[moved, good], [good, moved], [moved, good, moved]] do
      assert {[%{"name" => "good"}], n} = decode(rows)
      assert n == length(rows) - 1
    end
  end

  test "an id that is not 16 bytes is an error, never a made-up row" do
    assert Native.tree_rows(@key, @prefix, "name", [put_elem(row("x"), 0, "short")]) == :error
    assert Native.tree_rows(@key, @prefix, "name", [row("x", parent: "short")]) == :error
  end

  test "small and large calls (either scheduler) agree and leak nothing" do
    rows = for i <- 1..1_000, do: row("folder #{i}", parent: Ecto.UUID.bingenerate())
    {all, 0} = decode(rows)
    assert all == Enum.flat_map(rows, &elem(decode([&1]), 0))

    Engram.NativeLeak.assert_no_leak(fn -> Native.tree_rows(@key, @prefix, "name", rows) end, 20)
  end
end
