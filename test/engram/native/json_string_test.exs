defmodule Engram.Native.JsonStringTest do
  # async: false: the leak test reads a process-wide counter.
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Engram.JsonStrings
  alias Engram.Native

  # Jason.encode!/1 is the oracle: every MCP and REST reply that carries a
  # note body went through it, so the bytes must not move.

  property "json_string is byte for byte Jason.encode! on any valid string" do
    check all(s <- string(:printable, max_length: 300), max_runs: 3_000) do
      assert Native.json_string(s) == Jason.encode!(s)
    end
  end

  # Every code point class: each ASCII byte (all 32 controls, quote,
  # backslash, slash, DEL), 2-, 3- and 4-byte UTF-8, U+2028/2029 (escaped
  # only in Jason's javascript_safe mode, which Phoenix does not use).
  property "json_string matches Jason on every ASCII byte mixed with multibyte text" do
    pool = Enum.to_list(0..127) ++ [0xE9, 0x65E5, 0x2028, 0x2029, 0xFFFD, 0x1F642]

    check all(cps <- list_of(member_of(pool), max_length: 200), max_runs: 3_000) do
      s = List.to_string(cps)
      assert Native.json_string(s) == Jason.encode!(s), "input: #{inspect(s)}"
    end
  end

  test "large strings on both sides of the dirty boundary" do
    line = "a \"q\" \\ /\t\r\n\u0001\u007F café 🙂  "

    for n <- [16_383, 16_384, 16_385, 4_000_000] do
      body = String.duplicate(line, div(n, byte_size(line)))
      s = body <> String.duplicate("a", n - byte_size(body))
      assert byte_size(s) == n
      assert Native.json_string(s) == Jason.encode!(s)
    end
  end

  test "invalid UTF-8 raises Jason.EncodeError, as Jason does" do
    for bad <- [
          <<0xFF>>,
          <<"ok", 0xC3>>,
          <<0xED, 0xA0, 0x80>>,
          :binary.copy("x", 20_000) <> <<0x80>>
        ] do
      assert_raise Jason.EncodeError, fn -> Jason.encode!(bad) end
      assert_raise Jason.EncodeError, fn -> Native.json_string(bad) end
    end
  end

  describe "JsonStrings.prepare/1" do
    test "encodes to the bytes Jason alone writes" do
      big = String.duplicate("line \"x\"\n", 500)
      at_min = String.duplicate("y", JsonStrings.min_bytes())

      term = %{
        "jsonrpc" => "2.0",
        "id" => 7,
        "result" => %{
          "content" => [%{"type" => "text", "text" => big}],
          "structuredContent" => %{
            "notes" => [
              %{"content" => big, "tags" => ["a", at_min], "found" => true, "n" => nil},
              %{"content" => "small", "outline" => [%{"level" => 1, "heading" => "h"}]}
            ]
          },
          "at" => ~U[2026-12-04 00:00:00Z],
          :atom_key => 1.5
        }
      }

      assert Jason.encode!(JsonStrings.prepare(term)) == Jason.encode!(term)
    end

    test "a map of more than 32 keys keeps Jason's key order" do
      term = Map.new(1..40, &{"k#{&1}", String.duplicate("v", 2_000)})
      assert Jason.encode!(JsonStrings.prepare(term)) == Jason.encode!(term)
    end

    test "only strings of min_bytes or more become fragments; structs stay" do
      small = String.duplicate("s", JsonStrings.min_bytes() - 1)
      big = small <> "s"
      now = DateTime.utc_now()

      assert %{"a" => ^small, "b" => %Jason.Fragment{}, "t" => ^now} =
               JsonStrings.prepare(%{"a" => small, "b" => big, "t" => now})
    end
  end

  describe "JsonStrings.prepare_flagged/1" do
    test "flags a term that carried a string of min_bytes or more" do
      big = String.duplicate("b", JsonStrings.min_bytes())
      small = String.duplicate("s", JsonStrings.min_bytes() - 1)

      assert {_, false} = JsonStrings.prepare_flagged(%{"a" => small, "l" => [small, 1]})
      assert {_, true} = JsonStrings.prepare_flagged(%{"a" => small, "l" => [small, big]})
      assert {_, true} = JsonStrings.prepare_flagged([JsonStrings.Text.new(big)])
      assert {_, false} = JsonStrings.prepare_flagged([JsonStrings.Text.new(small)])
    end
  end

  describe "JsonStrings.Text" do
    alias Engram.JsonStrings.Text

    # A text built from plain pieces and shared (escaped once) pieces, and
    # appended to, encodes to the bytes of the same text as one string, and
    # the shared fragment to the bytes of its string.
    property "pieces escaped once encode to the joined string's bytes" do
      pool = Enum.to_list(0..127) ++ [0xE9, 0x65E5, 0x2028, 0xFFFD, 0x1F642]
      piece = list_of(member_of(pool), max_length: 1_500) |> map(&List.to_string/1)

      check all(
              pieces <- list_of(tuple({boolean(), piece}), max_length: 6),
              suffix <- piece,
              max_runs: 300
            ) do
        {iodata, fragments} =
          Enum.map_reduce(pieces, [], fn
            {true, s}, acc ->
              {text, fragment} = Text.shared(s)
              {text, [{fragment, s} | acc]}

            {false, s}, acc ->
              {[s, ?\n], acc}
          end)

        plain = Enum.map(pieces, fn {shared?, s} -> if shared?, do: s, else: [s, ?\n] end)
        plain = IO.iodata_to_binary(plain)
        text = Text.new(iodata)

        assert text.bytes == byte_size(plain)
        assert Jason.encode!(JsonStrings.prepare([text])) == Jason.encode!([plain])

        assert Jason.encode!(JsonStrings.prepare(%{"t" => Text.append(text, suffix)})) ==
                 Jason.encode!(%{"t" => plain <> suffix})

        for {fragment, s} <- fragments, do: assert(Jason.encode!(fragment) == Jason.encode!(s))
      end
    end

    test "a shared piece is a sub-binary of the fragment's one escaped binary" do
      s = String.duplicate("line \"x\"\n", 500)
      {%Text{body: body}, fragment} = Text.shared(s)
      esc = fragment.encode.(nil)

      assert esc == Jason.encode!(s)
      assert :binary.referenced_byte_size(body) == byte_size(esc)
    end

    test "append keeps a binary a binary" do
      assert Text.append("a", "b") == "ab"
    end
  end

  describe "memory standard" do
    # The output is written straight into its BEAM binary; Rust holds nothing.
    test "native peak is zero" do
      s = String.duplicate("line\n", 40_000)
      assert {_, 0} = Native.json_string_dirty_nif(s)
      assert {_, 0} = Native.json_string_nif("x")
    end

    test "repeated calls leak nothing" do
      Engram.NativeLeak.assert_no_leak(fn ->
        Native.json_string_nif("a\"b\n")
        assert_raise ArgumentError, fn -> Native.json_string_nif(<<0xFF>>) end
      end)
    end
  end
end
