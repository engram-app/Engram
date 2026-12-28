defmodule Engram.JsonTest do
  @moduledoc "`Engram.Json` against Jason: same bytes, same terms, same errors."
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Engram.Json
  alias Jason.OrderedObject

  defp same!(term, opts \\ []) do
    json = Json.encode!(term, opts)
    assert json == Jason.encode!(term, opts)
    json
  end

  # Short text goes to Jason, so each text is also tried padded past that.
  defp same_decode!(text) do
    for text <- [text, String.duplicate(" ", 1024) <> text],
        opts <- [[], [objects: :ordered_objects]] do
      assert Json.decode(text, opts) === Jason.decode(text, opts), text
    end
  end

  # Traces one process, so tests running beside this one do not count.
  defp calls_jason?(name, fun) do
    task =
      Task.async(fn ->
        receive do
          :go -> fun.()
        end
      end)

    pid = task.pid
    :erlang.trace_pattern({Jason, name, :_}, true, [])
    :erlang.trace(pid, true, [:call])
    send(pid, :go)
    Task.await(task)
    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    :erlang.trace_pattern({Jason, name, :_}, false, [])

    receive do
      {:trace, ^pid, :call, {Jason, ^name, _}} -> true
    after
      0 -> false
    end
  end

  defp failure(fun) do
    fun.()
    :ok
  rescue
    e -> {e.__struct__, Exception.message(e)}
  end

  defp json_term do
    key = one_of([string(:printable), atom(:alphanumeric), integer()])

    scalar =
      one_of([
        string(:printable),
        integer(),
        float(),
        boolean(),
        constant(nil),
        atom(:alphanumeric)
      ])

    tree(scalar, &one_of([list_of(&1), map_of(key, &1)]))
  end

  describe "encode!/2" do
    property "any term" do
      check all(term <- json_term()) do
        same!(term)
        same!(term, pretty: true)
        same!(term, pretty: [indent: "\t"])
      end
    end

    test "more field names than the encoder keeps, in every row" do
      names = for {module, _} <- Enum.take(:code.all_loaded(), 300), do: module
      row = Map.new([:"a \"quoted\" é" | names], &{&1, &1})
      same!(List.duplicate(row, 5))
    end

    property "floats, over the whole range" do
      check all(bits <- integer(0..0xFFFF_FFFF_FFFF_FFFF), max_runs: 2_000) do
        # Not every bit pattern is a number the VM can hold.
        case <<bits::64>> do
          <<f::float>> -> same!(f)
          _ -> :ok
        end
      end
    end

    test "floats where the notation changes" do
      for e <- -30..30, m <- [1, 1.2, 1.25, 123_456.789, 9.999999999999999] do
        same!(m * :math.pow(10, e))
        same!(-m * :math.pow(10, e))
      end

      for f <- [0.0, -0.0, 9_007_199_254_740_991.0, 9_007_199_254_740_992.0, 5.0e-324],
          do: same!(f)
    end

    test "integers at and past 64 bits" do
      for n <- [2 ** 63 - 1, 2 ** 63, -(2 ** 63), -(2 ** 63) - 1, 2 ** 64 - 1, 2 ** 64, 10 ** 40],
          do: same!(%{n: n, list: [n]})
    end

    test "a map keeps Jason's key order at every size" do
      for n <- [1, 31, 32, 33, 100, 1_000, 5_000] do
        same!(Map.new(1..n, &{"key #{&1}", &1}))
        same!(Map.new(1..n, &{&1, &1}))
      end
    end

    test "structs: dates, decimals, derived, ordered, fragments" do
      us = ~U[2026-12-28 10:45:00.012300Z]
      paris = %{us | time_zone: "Europe/Paris", zone_abbr: "CET", utc_offset: 3600}

      dates =
        [us, paris, ~N[2026-01-02 03:04:05], ~N[0001-01-02 03:04:05.100], ~D[2026-12-28]] ++
          [~D[-0001-01-01], ~T[01:02:03.4], DateTime.truncate(us, :second), ~D[9999-12-31]]

      same!(dates)
      same!(%{Decimal.new("1.50") => Decimal.new("1E+3"), ~D[2026-12-28] => 1})
      # Derived: protocols are consolidated, so a struct of the app.
      user = %Engram.Accounts.User{id: 1, email: "a@b.c", created_at: us}
      same!([user, %{c: %Engram.Accounts.User{}}])
      same!(%OrderedObject{values: [{"b", 1}, {"a", %OrderedObject{values: []}}, {"b", 2}]})
      same!(%{a: Jason.Fragment.new(["[1", ",2]"]), b: [Jason.Fragment.new("{}")]})
      same!(%{a: us, b: %{d: 1}, c: %{e: Jason.Fragment.new(~s({"x":[1]}))}}, pretty: true)
    end

    test "text of every escape, long strings and results past the inline budget" do
      s = for c <- 0..0x2100, c not in 0xD800..0xDFFF, into: "", do: <<c::utf8>>
      same!(%{s => s})
      same!([s, String.duplicate(s, 20), "end"])
      same!(for i <- 1..3_000, do: %{id: i, path: "Notes/#{i}.md", at: ~U[2026-12-28 10:45:00Z]})
    end

    test "encode/1 leaves Rust only for a value Rust cannot write" do
      term = %{a: String.duplicate("é\n", 50_000), b: 1}
      assert Json.encode(term) == Jason.encode(term)
      same!(term, pretty: true)
      refute calls_jason?(:encode, fn -> Json.encode(term) end)
      assert calls_jason?(:encode, fn -> Json.encode(%{d: Decimal.new("1.5")}) end)
    end

    test "terms nested past the Rust limit" do
      for n <- [127, 128, 129, 400] do
        same!(Enum.reduce(1..n, 1, fn _, acc -> [acc] end))
        same!(Enum.reduce(1..n, 1, fn _, acc -> %{a: acc} end))
      end
    end

    test "what Jason refuses, with Jason's error" do
      for bad <- [
            <<0xFF>>,
            %{<<0xFF>> => 1},
            {1, 2},
            %{a: [self()]},
            [1 | 2],
            <<1::3>>,
            %{{1} => 1},
            %URI{},
            %OrderedObject{values: [1]}
          ] do
        assert {_, _} = failure = failure(fn -> Jason.encode!(bad) end)
        assert failure(fn -> Json.encode!(bad) end) == failure
        assert failure(fn -> Json.encode_to_iodata!(bad) end) == failure
        assert outcome(fn -> Json.encode(bad) end) == outcome(fn -> Jason.encode(bad) end)
      end

      assert Json.encode(%{a: 1}) == {:ok, ~s({"a":1})}
    end

    defp outcome(fun) do
      fun.()
    rescue
      e -> {:raised, e.__struct__}
    end
  end

  describe "decode/2" do
    property "whatever Jason encodes" do
      check all(term <- json_term()) do
        same_decode!(Jason.encode!(term))
      end
    end

    test "the numbers, nesting and errors Rust alone would answer differently" do
      deep = String.duplicate("[", 300) <> String.duplicate("]", 300)
      big = String.duplicate("9", 400)

      for text <-
            ~w(-0 [-0] -0.0 0 9223372036854775807 9223372036854775808 -9223372036854775809) ++
              ~w(18446744073709551616 1e19 1e400 1.5e300 {"a":1,"a":2} {"a":1,}) ++
              ["", " ", "[1", "\"\\ud800\"", <<?", 0xFF, ?">>, "01", deep, big, " [1] "] do
        same_decode!(text)
        assert failure(fn -> Json.decode!(text) end) == failure(fn -> Jason.decode!(text) end)
      end

      assert Json.decode!(["[", "1]"]) == [1]
    end

    test "ordered objects keep repeated keys, nested too" do
      same_decode!(~s({"b":1,"a":{"z":1,"z":2},"b":[{}]}))
    end

    test "text past the value limit is left to Jason, unless the caller lifts it" do
      text = ~s({"a":[) <> Enum.map_join(1..200_000, ",", fn _ -> "1" end) <> "]}"
      expected = Jason.decode(text)

      assert Engram.Native.json_decode_exact(text, false, 20_000) == :error
      assert Json.decode(text) === expected
      assert Json.decode(text, max_values: :infinity) === expected
      assert calls_jason?(:decode, fn -> Json.decode(text) end)
      refute calls_jason?(:decode, fn -> Json.decode(text, max_values: :infinity) end)
    end

    test "more distinct keys than one decode shares, in every row" do
      row = Map.new(1..400, &{"key#{&1}", &1})
      same_decode!(Jason.encode!([row, row, %{"key1" => row}]))
    end
  end

  test "fragment/1 goes through Jason unchanged" do
    term = %{"a" => [1, "x\n", ~U[2026-12-28 10:45:00Z]]}
    assert Jason.encode!(Json.fragment(term)) == Jason.encode!(term)
  end

  @body_valid [
    ~s({"a":null,"b":[null,true,false],"c":{"d":null}}),
    ~s({"a":1,"a":2}),
    ~s({"n":[0,-1,1.5,-2.5e3,1E2,18446744073709551615]}),
    ~s({"s":"q\\" b\\\\ s\\/ n\\n t\\t u\\u0436 pair\\ud83d\\ude00","é":"ж"}),
    ~s(  {"a": 1} \r\n\t ),
    "[1, 2]",
    ~s("x"),
    "null",
    "7",
    "{}"
  ]

  @body_invalid [
    "",
    " ",
    "[",
    ~s({"a":),
    ~s({"a":1} x),
    ~s({"a":1}{"b":2}),
    "{'a':1}",
    "01",
    "[1,]",
    "\"a\nb\"",
    "\"\\ud83d\"",
    <<"\"", 0xFF, "\"">>,
    ~s({"a":1}) <> <<0xA0>>,
    ~s({"a":1}) <> "\u00A0"
  ]

  test "decode_body!/2 decodes to the same terms as Jason" do
    for json <- @body_valid,
        do: assert(Json.decode_body!(json, 100) === Jason.decode!(json), json)
  end

  test "decode_body!/2 refuses what Jason refuses" do
    for json <- @body_invalid do
      assert {:error, _} = Jason.decode(json)
      assert catch_error(Json.decode_body!(json, 100)), inspect(json)
    end
  end
end
