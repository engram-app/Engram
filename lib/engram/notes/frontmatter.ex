defmodule Engram.Notes.Frontmatter do
  @moduledoc """
  Pure codec between a note's YAML frontmatter and the structured form stored in
  the CRDT `Y.Map`. No Yex here: split/parse/emit/project are total functions on
  strings and maps so they are trivially testable and reusable.
  """

  @doc """
  Split a note into its frontmatter YAML block (text between the fences, without
  the `---` lines) and its body. Returns `{nil, full_text}` when there is no
  well-formed leading frontmatter (must start at byte 0 and have a closing fence).
  """
  @spec split(String.t()) :: {String.t() | nil, String.t()}
  # The fence scan runs in Rust (native/engram_native/src/frontmatter.rs),
  # shared with the chunker. It returns offsets so the body stays a
  # sub-binary of `plaintext`: a large note is not copied. It scans bytes, so
  # invalid UTF-8 comes back byte for byte, as with the regexes it replaced.
  def split(plaintext) when is_binary(plaintext) do
    case Engram.Native.frontmatter_split(plaintext) do
      nil ->
        {nil, plaintext}

      {block_start, block_end, body_start, add_newline} ->
        block = binary_part(plaintext, block_start, block_end - block_start)
        block = if add_newline, do: block <> "\n", else: block
        {block, binary_part(plaintext, body_start, byte_size(plaintext) - body_start)}
    end
  end

  @doc """
  Parse a frontmatter YAML block into `{:ok, order, values, degraded}`.
  Keys, order and values come from ONE YAML parse: a key missing from `order`
  is never written back, so a second reading of the key lines loses
  properties (it skipped `"yes": 1`, which our own emit writes).
  `values` maps each encodable top-level key to the JSON-encoded string of its
  parsed value; `order` is the source order of those good keys. Keys whose
  value cannot be JSON-encoded are dropped from `order`/`values` and reported
  in `degraded` (a list of `%{key, line, snippet}`) instead.

  A number we would write with other characters (`01234`, `1.10`, `+5`) is
  text: its source, as typed. For a postcode, a phone number or a version
  those characters are the value (#3392).

  Returns `:error` only when the block is not YAML-map-shaped at all (whole
  block failure), never for a single bad key.
  """
  @type parse_result :: {:ok, [String.t()], %{String.t() => String.t()}, [map()]} | :error

  @spec parse(String.t()) :: parse_result()
  def parse(""), do: {:ok, [], %{}, []}

  def parse(block) when is_binary(block) do
    case native_parse(block) do
      {order, values} -> {:ok, order, values, []}
      nil -> parse_yaml(block)
    end
  end

  # The common block shapes (scalars, flow and block lists of scalars,
  # comments) parse in Rust: YamlElixir costs ~1.5 ms for 10 keys. Anything
  # else, and any block the rules are unsure of, returns nil and goes to
  # yamerl (`parse_yaml/1`), which stays the definition: test/engram/native/
  # frontmatter_parse_test.exs diffs the two. The native rules never produce
  # a degraded key (every value they accept is JSON), so `degraded`/`raws`
  # are empty on that path. Invalid UTF-8 cannot cross into Rust as a str.
  defp native_parse(block) do
    if String.valid?(block) do
      case Engram.Native.frontmatter_parse(block) do
        nil -> nil
        pairs -> {Enum.map(pairs, &elem(&1, 0)), Map.new(pairs)}
      end
    end
  end

  # yamerl costs ~20 ms/KB on the blocks the native rules cannot read
  # (a 300 KB nested block took 7 s), and parse runs on every save and
  # checkpoint. Past this the block is not parsed: callers keep it as text
  # (ingest's lossless whole-text-as-body path) and `invalid_yaml_reason/1`
  # says why.
  @yaml_max_bytes 32 * 1024

  @doc "Whether a block is past the size a YAML parser gets (it is kept as text)."
  @spec too_large?(String.t()) :: boolean()
  def too_large?(block), do: byte_size(block) > @yaml_max_bytes

  # An anchor or a tag, where one can start.
  @node_mark ~r/(?<![^\s,\[\]{}:"'])[&!][^\s,\[\]{}]/

  # YamlElixir's own options, called directly because its maps have lost the
  # key order. `detailed_constr` keeps each key's node, so its place too.
  @yamerl_options [
    detailed_constr: true,
    str_node_as_binary: true,
    keep_duplicate_keys: true
  ]

  # The block's top-level entries in source order, repeats included, and the
  # keys that cannot name a property (null, a list or map, or `1` beside
  # `"1"`: two YAML keys, one property name).
  @spec read_yaml(String.t(), :as_typed | :by_value) :: {:ok, [map()], [term()]} | :error
  defp read_yaml(block, numbers \\ :as_typed)
  defp read_yaml(block, _numbers) when byte_size(block) > @yaml_max_bytes, do: :error

  defp read_yaml(block, numbers) do
    case not flow_alias?(block) and yaml_documents(block) do
      [] -> {:ok, [], []}
      [{:yamerl_doc, {:yamerl_null, _, _, _}}] -> {:ok, [], []}
      [{:yamerl_doc, {:yamerl_map, _, _, _, pairs}}] -> read_pairs(pairs, block, numbers)
      # Not a map, or several documents (`...`): one of them would be lost.
      _ -> :error
    end
  end

  # yamerl reads an alias of a flow collection (`a: &x [p, q]`, `b: *x`) as
  # the collection's first item, so `b` would be saved as `p`. An anchor never
  # starts inside a word: trying each `&` of a 32 KB run of them took 2 s.
  defp flow_alias?(block) do
    names = fn regex -> regex |> Regex.scan(block, capture: :all_but_first) |> MapSet.new() end

    String.contains?(block, "&") and String.contains?(block, "*") and
      not MapSet.disjoint?(
        names.(~r/(?<![^\s,\[\]{}:])&([^\s,\[\]{}]++)\s*+(?:!\S*+\s++)?[\[{]/),
        names.(~r/\*([^\s,\[\]{}]+)/)
      )
  end

  # yamerl throws on bad YAML and can raise on hostile input; either way the
  # block is unreadable, and every caller then keeps it as text.
  defp yaml_documents(block) do
    :yamerl_constr.string(block, @yamerl_options)
  catch
    _, _ -> :error
  end

  defp read_pairs(pairs, block, numbers) do
    lines = source_lines(block)

    # Not one odd key: its name would hold a value, and names are stored in
    # the plaintext `parse_reason`.
    if joined_key?(pairs, lines),
      do: :error,
      else: read_keys(pairs, lines, if(numbers == :as_typed, do: lines))
  end

  # Codepoints by line and column: each key is looked up in O(its length).
  # Walking its line instead took 18 s on a 30 KB one-line `{1: a, 2: a}`.
  defp source_lines(block) do
    block
    |> String.split(["\r\n", "\n", "\r"])
    |> Enum.map(&(&1 |> String.codepoints() |> List.to_tuple()))
    |> List.to_tuple()
  end

  # `spelled`: the lines numbers are read back from, nil for their values alone.
  defp read_keys(pairs, lines, spelled) do
    {entries, odd} =
      Enum.reduce(pairs, {[], []}, fn {key, value}, {entries, odd} ->
        case key_name(key, lines) do
          nil ->
            {entries, [term(key) | odd]}

          name ->
            at = elem(key, 3)

            entry = %{
              key: name,
              term: term(key),
              value: term(value, spelled),
              line: at[:line],
              column: at[:column]
            }

            {[entry | entries], odd}
        end
      end)

    entries = Enum.reverse(entries)
    first = entries |> Enum.reverse() |> Map.new(&{&1.key, &1.term})
    clashes = for e <- entries, first[e.key] != e.term, do: e.term
    {:ok, entries, Enum.reverse(odd) ++ clashes}
  end

  # A property's name is text. A number or boolean key keeps its source
  # spelling, as the web app does (`1.0:` is not renamed to `1:`).
  defp key_name({:yamerl_str, _, _, _, text}, _lines), do: text

  defp key_name({type, _, _, at, value}, lines)
       when type in [:yamerl_int, :yamerl_float, :yamerl_bool] do
    source = source_word(lines, at, [":", " ", "\t", ",", "}"])
    if source =~ ~r/\A[\w.+-]+\z/, do: source, else: to_string(value)
  end

  defp key_name(_key, _lines), do: nil

  # The source at `at` up to what can end it.
  defp source_word(lines, at, ends) do
    line = elem(lines, at[:line] - 1)

    (at[:column] - 1)
    |> Stream.iterate(&(&1 + 1))
    |> Stream.take_while(&(&1 < tuple_size(line)))
    |> Stream.map(&elem(line, &1))
    |> Enum.take_while(&(&1 not in ends))
    |> Enum.join()
  end

  # Whether a key at any depth is two lines joined: a nested one is saved
  # inside its property's value.
  defp joined_key?(pairs, lines) when is_list(pairs) do
    Enum.any?(pairs, fn {key, value} ->
      joined_lines?(key, lines) or joined_key?(value, lines)
    end)
  end

  defp joined_key?({:yamerl_map, _, _, _, pairs}, lines), do: joined_key?(pairs, lines)

  defp joined_key?({:yamerl_seq, _, _, _, items, _count}, lines),
    do: Enum.any?(items, &joined_key?(&1, lines))

  defp joined_key?(_scalar, _lines), do: false

  # yamerl reads `date:2024` above `b: 1` as ONE key, `date:2024 b` (a line
  # break instead of the space when a blank line is between them), where
  # YAML (and the plugin and web parsers) see an error. Such a plain key is
  # not on its line as spelled; a quoted or `|` key may differ from its source.
  defp joined_lines?({:yamerl_str, _, _, at, text}, lines) do
    line = elem(lines, at[:line] - 1)
    from = at[:column] - 1

    String.contains?(text, [" ", "\n"]) and from < tuple_size(line) and
      elem(line, from) not in ["\"", "'", "|", ">"] and
      text
      |> String.codepoints()
      |> Enum.with_index(from)
      |> Enum.any?(fn {char, i} -> i >= tuple_size(line) or elem(line, i) != char end)
  end

  defp joined_lines?(_key, _lines), do: false

  # A yamerl node as a plain term, as YamlElixir maps it (the first of a
  # repeated key wins), except that `<<` keeps its name: YamlElixir numbers
  # it (`<<17`), a new name on every parse. Given the source lines, a number
  # we would write with other characters is its source as text.
  defp term(node, lines \\ nil)
  defp term({:yamerl_null, _, _, _}, _lines), do: nil

  defp term({:yamerl_seq, _, _, _, items, _count}, lines),
    do: Enum.map(items, &term(&1, lines))

  defp term({:yamerl_map, _, _, _, pairs}, lines) do
    # Two keys that would get one name (`01` beside `"01"`): numbers stay
    # numbers, so the property is kept as its source (a degraded key).
    names = Enum.map(pairs, fn {k, _} -> term(k, lines) end)
    named = if names == Enum.uniq(names), do: lines

    Enum.reduce(pairs, %{}, fn {k, v}, map ->
      Map.put_new(map, term(k, named), term(v, lines))
    end)
  end

  defp term({type, _, _, at, value}, lines)
       when is_tuple(lines) and type in [:yamerl_int, :yamerl_float] do
    source = source_word(lines, at, [" ", "\t", ",", "]", "}", ":"])
    # Not a number's start: a byte order mark before the block moves the place.
    if source == to_string(value) or not (source =~ ~r/\A[-+.\d]/), do: value, else: source
  end

  defp term({_type, _, _, _, value}, _lines), do: value

  # Each property once: the first of a repeated key wins, as in `term/1`.
  defp properties(entries) do
    entries = Enum.uniq_by(entries, & &1.key)
    {values, bad_keys} = entries |> Map.new(&{&1.key, &1.value}) |> encode_values()
    {entries, values, MapSet.new(bad_keys)}
  end

  # The yamerl path: the reference semantics, and the fallback.
  @doc false
  def parse_yaml(block) when is_binary(block), do: parse_nodes(block, :as_typed)

  @doc """
  `parse/1` with every number as its value, however typed: `1.10` is 1.1. How a
  save read it before #3392, so what the state of an older note can hold.
  Always yamerl, so for a check of a few notes.
  """
  @spec parse_by_value(String.t()) :: parse_result()
  def parse_by_value(block) when is_binary(block), do: parse_nodes(block, :by_value)

  defp parse_nodes(block, numbers) do
    with {:ok, entries, odd} <- read_yaml(block, numbers) do
      {entries, values, bad} = properties(entries)
      {degraded, good} = Enum.split_with(entries, &(&1.key in bad))

      degraded =
        Enum.map(degraded, &degraded_entry(&1.key, &1.line)) ++
          Enum.map(odd, &degraded_entry(inspect(&1), nil))

      {:ok, Enum.map(good, & &1.key), values, degraded}
    end
  end

  @doc """
  What saving a block as `emitted`, our own emit of its parsed values, drops
  from it. Nil when they differ only in quotes, spacing, list style or the
  spelling of null, true and false:

    * `:comment`,
    * `:repeated_key`: a key, at any depth, repeated with another value (the
      first one wins; a repeat of the same value loses nothing),
    * `:number_text`: a number emitted with other characters. For a version,
      a postcode or an id (`1.10`, `01234`) those are the value,
    * `:other_text`: an anchor, an alias, a tag, or a block not readable here
      (not one map, or over the size yamerl gets), so not proven.

  Always yamerl, so for a check of a few notes, not for a read or a save.
  """
  @spec dropped_text(String.t(), String.t()) ::
          nil | :comment | :repeated_key | :number_text | :other_text
  def dropped_text(block, emitted) do
    case raw_pairs(block) do
      {:ok, pairs} -> dropped_text(block, pairs, emitted)
      :error -> :other_text
    end
  end

  defp dropped_text(block, pairs, emitted) do
    cond do
      more_marks?(block, pairs, ~r/#/, ~r/#|\\(?:x|u00|U000000)23/) -> :comment
      lossy_repeat?(pairs) -> :repeated_key
      number_respelled?(block, pairs, emitted) -> :number_text
      more_marks?(block, pairs, @node_mark, @node_mark) -> :other_text
      true -> nil
    end
  end

  # The block's top-level yamerl pairs. Not a block with an alias: it repeats
  # its anchor's text in the parsed map but not in the block.
  defp raw_pairs(block) when byte_size(block) > @yaml_max_bytes, do: :error

  defp raw_pairs(block) do
    case not alias?(block) and yaml_documents(block) do
      [] -> {:ok, []}
      [{:yamerl_doc, {:yamerl_null, _, _, _}}] -> {:ok, []}
      [{:yamerl_doc, {:yamerl_map, _, _, _, pairs}}] -> {:ok, pairs}
      _ -> :error
    end
  end

  # yamerl reports no comment, anchor or tag: a mark in the block that no key
  # or value holds is one. An escaped `#` in the block counts too, so a value
  # holding it cannot hide a comment.
  defp more_marks?(block, pairs, in_text, in_block) do
    count = fn text, regex -> regex |> Regex.scan(text) |> length() end
    count.(block, in_block) > pairs |> texts() |> Enum.map(&count.(&1, in_text)) |> Enum.sum()
  end

  defp alias?(block) do
    names = fn regex -> regex |> Regex.scan(block, capture: :all_but_first) |> MapSet.new() end

    String.contains?(block, "&") and String.contains?(block, "*") and
      not MapSet.disjoint?(
        names.(~r/(?<![^\s,\[\]{}:])&([^\s,\[\]{}]++)/),
        names.(~r/\*([^\s,\[\]{}]+)/)
      )
  end

  # Our emit spells a value one way, so a number spelled as some number in it
  # is spelled as its own.
  defp number_respelled?(block, pairs, emitted) do
    case odd_numbers(block, pairs) do
      [] ->
        false

      odd ->
        case raw_pairs(emitted) do
          {:ok, pairs} ->
            not MapSet.subset?(MapSet.new(odd), MapSet.new(odd_numbers(emitted, pairs)))

          :error ->
            true
        end
    end
  end

  # The source of each number not written as a plain integer, the one spelling
  # known to stay; only the emit itself says how it writes any other. A top-level
  # number key keeps its spelling (`key_name/2`); a nested one is saved as text.
  defp odd_numbers(block, pairs) do
    lines = source_lines(block)
    Enum.flat_map(pairs, fn {_key, value} -> odd_numbers_in(value, lines) end)
  end

  defp odd_numbers_in({:yamerl_map, _, _, _, pairs}, lines),
    do:
      Enum.flat_map(pairs, fn {k, v} -> odd_numbers_in(k, lines) ++ odd_numbers_in(v, lines) end)

  defp odd_numbers_in({:yamerl_seq, _, _, _, items, _count}, lines),
    do: Enum.flat_map(items, &odd_numbers_in(&1, lines))

  defp odd_numbers_in({:yamerl_null, _, _, _}, _lines), do: []
  defp odd_numbers_in({type, _, _, _, _}, _lines) when type in [:yamerl_str, :yamerl_bool], do: []

  # A number. (yamerl reads a date or a time as a string, so its text stays;
  # a type that did not would land here, and be gated too.)
  defp odd_numbers_in(node, lines) do
    source = source_word(lines, elem(node, 3), [" ", "\t", ",", "]", "}"])
    if source =~ ~r/\A(?:0|-?[1-9]\d*)\z/, do: [], else: [source]
  end

  # Every key and scalar as text, repeats included.
  defp texts(pairs) when is_list(pairs),
    do: Enum.flat_map(pairs, fn {key, value} -> texts(key) ++ texts(value) end)

  defp texts({:yamerl_map, _, _, _, pairs}), do: texts(pairs)
  defp texts({:yamerl_seq, _, _, _, items, _count}), do: Enum.flat_map(items, &texts/1)
  defp texts({:yamerl_str, _, _, _, text}), do: [text]
  defp texts(_scalar), do: []

  defp lossy_repeat?(pairs) when is_list(pairs) do
    named = Enum.map(pairs, fn {key, value} -> {repeat_name(term(key)), term(value)} end)
    first = named |> Enum.reverse() |> Map.new()

    Enum.any?(named, fn {name, value} -> first[name] !== value end) or
      Enum.any?(pairs, fn {_key, value} -> lossy_repeat?(value) end)
  end

  defp lossy_repeat?({:yamerl_map, _, _, _, pairs}), do: lossy_repeat?(pairs)

  defp lossy_repeat?({:yamerl_seq, _, _, _, items, _count}),
    do: Enum.any?(items, &lossy_repeat?/1)

  defp lossy_repeat?(_scalar), do: false

  # `1` and `"1"` are one property name once saved.
  defp repeat_name(key) when is_binary(key), do: key
  defp repeat_name(key), do: inspect(key)

  @doc """
  Build the stored/echoed `parse_reason` from a degraded-keys list (`parse/1`'s
  4th element). `nil` when the list is empty (clean parse). Reports the FIRST
  degraded key's detail; a note with several bad keys still needs only one
  actionable pointer. Reason shape is pinned (string keys, jsonb-storable):
  `%{"code", "message", "detail" => %{"key", "line", "snippet"}}`.
  """
  @spec reason_for([map()]) :: map() | nil
  def reason_for([]), do: nil

  def reason_for([%{key: key, line: line, snippet: snippet} | _] = degraded) do
    %{
      "code" => "frontmatter_unparseable_key",
      "message" => degraded_key_message(degraded),
      "detail" => %{"key" => key, "line" => line, "snippet" => snippet}
    }
  end

  defp degraded_key_message([_]), do: "A frontmatter key could not be parsed as YAML."

  defp degraded_key_message(degraded) do
    "#{length(degraded)} frontmatter keys could not be parsed as YAML."
  end

  @doc """
  Build the `parse_reason` for the whole-block `parse/1` `:error` case (the
  block isn't YAML-map-shaped at all, e.g. `date:YYYY-MM-DD` with no space).
  Distinct code from `reason_for/1`'s per-key case: there is no single bad
  key to point at, so `detail.key` is nil and the snippet is the block's
  first line.
  """
  @spec invalid_yaml_reason(String.t()) :: %{
          String.t() => String.t() | %{String.t() => String.t() | pos_integer() | nil}
        }
  def invalid_yaml_reason(block) when byte_size(block) > @yaml_max_bytes do
    %{
      "code" => "frontmatter_too_large",
      "message" => "The note's frontmatter is too large to read as properties (over 32 KB).",
      "detail" => %{"key" => nil, "line" => 1, "snippet" => "<frontmatter>"}
    }
  end

  def invalid_yaml_reason(block) when is_binary(block) do
    # Content-safe: never echo the raw block text. Frontmatter values are
    # encrypted at rest and this reason is persisted PLAINTEXT + shipped on
    # /sync/changes, so a secret in a malformed value must not leak here.
    _ = block

    %{
      "code" => "frontmatter_invalid_yaml",
      "message" => "The note's frontmatter is not valid YAML.",
      "detail" => %{"key" => nil, "line" => 1, "snippet" => "<frontmatter>"}
    }
  end

  @doc """
  Parse a frontmatter block for CRDT ingest, preserving degraded keys as raw
  passthrough so nothing is lost when the Y.Map re-emits the note.

  Returns `{:ok, order, values, raws}` where `order` is the full source order
  of all top-level keys, `values` maps each GOOD key to its JSON-encoded value,
  and `raws` maps each DEGRADED key to its verbatim source span (stored out of
  band from `values`). A key appears in exactly one of `values`/`raws`. Storing
  raws out of band means `emit/3` never has to guess whether a `values` entry
  is a real value or a passthrough marker, so a normal value shaped like the old
  in-band marker can never be mis-rendered.

  Returns `:error` when the block is not a YAML map, OR when a degraded key's
  raw source span cannot be captured losslessly (its column-0 line-tiling is
  ambiguous with the parsed key set, e.g. a non-binary top-level key or a
  multi-line flow value with an unindented continuation). The caller then
  falls back to storing the whole text as body, which is also lossless.
  """
  @spec parse_for_ingest(String.t()) ::
          {:ok, [String.t()], %{String.t() => String.t()}, %{String.t() => String.t()}}
          | :error
  def parse_for_ingest(""), do: {:ok, [], %{}, %{}}

  def parse_for_ingest(block) when is_binary(block) do
    with :slow <- parse_fast(block), do: parse_for_ingest_yaml(block)
  end

  @doc """
  `parse_for_ingest/1` by the native rules alone: `:slow` for a block that
  needs yamerl (milliseconds, not microseconds).
  """
  @spec parse_fast(String.t()) ::
          {:ok, [String.t()], %{String.t() => String.t()}, %{String.t() => String.t()}} | :slow
  def parse_fast(block) when is_binary(block) do
    case native_parse(block) do
      {order, values} -> {:ok, order, values, %{}}
      nil -> :slow
    end
  end

  @doc false
  def parse_for_ingest_yaml(block) when is_binary(block) do
    with {:ok, all, []} <- read_yaml(block),
         {entries, values, bad} = properties(all),
         {:ok, raws} <- raw_spans(block, all, bad) do
      {:ok, Enum.map(entries, & &1.key), values, raws}
    else
      # A key that cannot name a property, or a span that cannot be cut out:
      # the whole block stays text, so nothing is lost.
      _ -> :error
    end
  end

  @doc """
  Every property's lines as the block spells them (comments below one belong
  to it), for an edit that must leave the others alone. `:error` when the
  block cannot be cut by property without doubt.
  """
  @spec source_spans(String.t()) :: {:ok, %{String.t() => String.t()}} | :error
  def source_spans(block) do
    case read_yaml(block) do
      {:ok, [_ | _] = all, []} -> raw_spans(block, all, MapSet.new(all, & &1.key))
      _ -> :error
    end
  end

  # Each degraded key's verbatim source: from its own line up to the next
  # key's. Only when those lines tile the block: every key at column 1, the
  # first on line 1, one per line, none repeated. Any ambiguity is :error.
  defp raw_spans(block, entries, bad) do
    starts = Enum.map(entries, & &1.line)

    cond do
      Enum.empty?(bad) -> {:ok, %{}}
      tileable?(block, entries, starts) -> {:ok, cut_spans(block, entries, starts, bad)}
      true -> :error
    end
  end

  # yamerl counts a lone CR as a line break and the cut below does not.
  defp tileable?(block, entries, starts) do
    hd(starts) == 1 and
      Enum.all?(entries, &(&1.column == 1)) and
      starts == starts |> Enum.sort() |> Enum.uniq() and
      entries == Enum.uniq_by(entries, & &1.key) and
      not (block =~ ~r/\r(?!\n)/)
  end

  defp cut_spans(block, entries, starts, bad) do
    lines = String.split(block, "\n")

    for {%{key: key, line: from}, next} <- Enum.zip(entries, tl(starts) ++ [length(lines) + 1]),
        key in bad,
        into: %{} do
      # Strip only the single structural newline the trailing "" split
      # element added, so an intentional blank line inside the value
      # survives. emit/3 (the Rust emit) re-adds exactly one.
      raw =
        lines
        |> Enum.slice(from - 1, next - from)
        |> Enum.join("\n")
        |> String.replace_suffix("\n", "")

      {key, raw}
    end
  end

  # Where a key that failed to encode is. `snippet` carries ONLY the key name,
  # never the value: this entry feeds the PLAINTEXT `parse_reason` column that
  # is echoed on /sync/changes, and note content is encrypted at rest, so a
  # secret in a malformed value must not leak. The verbatim span kept for
  # lossless passthrough is captured separately (raw_spans/3).
  defp degraded_entry(name, line),
    do: %{key: name, line: line, snippet: truncate_snippet(name <> if(line, do: ":", else: ""))}

  # Bound the redacted `snippet` (a key name) so a pathologically long key
  # can't balloon the plaintext `parse_reason` jsonb column or the /sync/changes
  # feed payload. Never carries a frontmatter value (see degraded_entry/2).
  @snippet_max_length 200
  defp truncate_snippet(snippet), do: String.slice(snippet, 0, @snippet_max_length)

  # Encode each key's value to a JSON string. Total: a value (or exotic key inside
  # a nested map) that Jason cannot encode is COLLECTED into bad_keys instead of
  # raising or aborting. Returns {values, bad_keys}.
  # Values are deep-sorted before encoding so nested-map keys are canonical
  # (lexicographic, matching JS JSON.stringify with sorted keys in the plugin).
  @doc false
  def encode_values(map) do
    Enum.reduce(map, {%{}, []}, fn {k, v}, {values, bad} ->
      case safe_encode(v) do
        {:ok, json_str} -> {Map.put(values, k, json_str), bad}
        :error -> {values, [k | bad]}
      end
    end)
    |> then(fn {values, bad} -> {values, Enum.reverse(bad)} end)
  end

  # Deep-sort then JSON-encode a value. Jason.encode/1 returns {:error,_} for
  # some terms but RAISES for others (e.g. a charlist/tuple map KEY ->
  # List.to_string/Protocol.UndefinedError); deep_sort/1 also raises on a
  # non-binary map key. deep_sort MUST run inside this rescue so its raise is
  # trapped too, keeping the codec total.
  defp safe_encode(term) do
    case Engram.Json.encode(deep_sort(term)) do
      {:ok, s} -> {:ok, s}
      {:error, _} -> :error
    end
  rescue
    _ -> :error
  end

  # Recursively sort map keys for canonical JSON encoding. Arrays keep their
  # order. Scalars (string, number, bool, nil) are returned as-is. Unencodable
  # values (e.g. tuples) pass through unchanged so Jason.encode still returns
  # {:error, _} on them, routing the key into bad_keys via safe_encode/1.
  defp deep_sort(value) when is_map(value) do
    # A non-binary map key (e.g. a charlist from exotic YAML like
    # `date:YYYY-MM-DD`) is not a valid JSON object key. Jason.OrderedObject
    # would silently coerce it to a string, hiding the bad term. Raise instead
    # so safe_encode/1 traps it and collects the key into bad_keys.
    unless Enum.all?(value, fn {k, _} -> is_binary(k) end) do
      raise ArgumentError, "non-binary map key is not JSON-encodable"
    end

    Jason.OrderedObject.new(
      value
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Enum.map(fn {k, v} -> {k, deep_sort(v)} end)
    )
  end

  defp deep_sort(value) when is_list(value), do: Enum.map(value, &deep_sort/1)

  defp deep_sort(value), do: value

  # A block over this is taken as sent: the check reads every line, inside the
  # write's transaction.
  @keep_max_bytes 16 * 1024

  # Every part of a line is named here, so a line that fits is complete in
  # itself. What is not named does not fit: a quote that opens where a value or
  # key can start and is not closed on its line, a list or map over more lines,
  # block text (`|`, `>`), an anchor, alias, tag, merge or `?` key. A quote
  # after the first letter of a plain value (`it's`, `5" pipe`) opens nothing.
  @one_quoted ~S/"(?:[^"\\]|\\.)*"|'(?:[^']|'')*'/
  @one_letter "[^\\s\\[\\]{}\"'&*!|>%@`#,?:-]"
  @one_key "(?!<<:)(?:#{@one_quoted}|#{@one_letter}(?:[^\"':#]|:(?=\\S)|(?<=\\S)#)*)"
  @one_plain "(?:#{@one_letter}|[-?:](?=[^\\s\"']))(?:[^:#]|:(?=[^\\s\"'])|(?<=\\S)#)*"
  @one_item "(?:#{@one_letter}|-(?=[^\\s\"',\\]]))[^\\[\\]{},&*!|>#:?]*"
  @one_list "\\[[ \\t]*(?:#{@one_item}(?:,[ \\t]*#{@one_item})*)?\\]"
  @one_value "(?:#{@one_quoted}|#{@one_list}|\\{\\}|#{@one_plain})"
  @no_value "(?:[ \\t]+#.*)?"
  # What a bare text cannot start with and still be one.
  @opens ~w([ ] { } " ' & * ! | > % @ ` #)

  @doc """
  `block` (a block a client wrote) with the properties it left alone in the
  spelling of `held`. `served` is the block the client was given, a note's
  stored text, and `held` what its CRDT state projects. The two can spell one
  text differently (`.5` before 0.122.0, `'.5'` now), and read anew the old
  spelling is a number.

  Only for what can be told for certain: the line `key: text` stands once in
  `served` and unchanged in `block`, and `held` has `key: 'text'`. Every other
  line of the three must be complete in itself (`one_line_each?/3`). Else, or
  over #{@keep_max_bytes} bytes, or where the result cannot be read, `block` is
  returned as it came, and what it says counts as the client's change.
  """
  @spec keep_unchanged(String.t(), String.t(), String.t()) :: String.t()
  def keep_unchanged(block, served, held)
      when byte_size(block) > @keep_max_bytes or byte_size(served) > @keep_max_bytes or
             byte_size(held) > @keep_max_bytes,
      do: block

  def keep_unchanged(block, served, held) do
    [lines, served_lines, held_lines] = Enum.map([block, served, held], &String.split(&1, "\n"))
    [now, old, ours] = Enum.map([lines, served_lines, held_lines], &lines_by_key/1)

    respelled =
      for {key, line} <- old,
          our_line = ours[key],
          text = bare_text(key, our_line, line),
          not String.starts_with?(text, @opens),
          not String.contains?(text, "\""),
          into: %{},
          do: {line, our_line}

    sent = MapSet.new(Map.values(now))
    kept = Map.filter(respelled, fn {line, _} -> line in sent end)

    with true <- kept != %{},
         patterns = line_patterns(),
         true <- one_line_each?(held_lines, %{}, patterns),
         true <- one_line_each?(served_lines, respelled, patterns),
         true <- one_line_each?(lines, kept, patterns),
         text = Enum.map_join(lines, "\n", &Map.get(kept, &1, &1)),
         {:ok, _, _, _} <- parse_for_ingest(text) do
      text
    else
      _ -> block
    end
  end

  # The lines that start with a key, by that key, without one that stands twice.
  defp lines_by_key(lines),
    do: lines |> Enum.reject(&(&1 == "" or String.starts_with?(&1, [" ", "\t", "-"]))) |> by_key()

  # Whether each line of a block is a property, a comment, blank, or an entry of
  # the list or map of a property without a value of its own. Then no line can
  # be the inside of another one's value. `respelled` lines are known to be one.
  defp one_line_each?(lines, respelled, patterns) do
    Enum.reduce_while(lines, false, fn line, open? ->
      cond do
        is_map_key(respelled, line) -> {:cont, false}
        line =~ patterns.nothing -> {:cont, open?}
        line =~ patterns.valued -> {:cont, false}
        line =~ patterns.opening -> {:cont, true}
        open? and line =~ patterns.entry -> {:cont, true}
        true -> {:halt, :no}
      end
    end) != :no
  end

  # Built once per call: a pattern is compiled each time its line runs, which
  # costs more than a match.
  defp line_patterns do
    entry =
      "(?:(?:[ ]+|(?=-))(?:-[ ]+)*#{@one_key}:(?:[ \\t]+#{@one_value})?|" <>
        "[ ]*(?:-[ ]+)+#{@one_value})"

    %{
      nothing: ~r/\A[ \t]*(?:#.*)?\z/,
      valued: ~r/\A#{@one_key}:[ \t]+#{@one_value}#{@no_value}[ \t]*\z/,
      opening: ~r/\A#{@one_key}:#{@no_value}[ \t]*\z/,
      entry: ~r/\A#{entry}#{@no_value}[ \t]*\z/
    }
  end

  defp by_name({:ok, _order, values, raws}), do: Map.merge(values, raws)

  @doc """
  Whether two notes' texts hold the same properties with the same values,
  however spelled. Blocks no parser reads are the same only as text.
  """
  @spec same_properties?(String.t(), String.t()) :: boolean()
  def same_properties?(text, other) do
    {{block, _}, {other_block, _}} = {split(text), split(other)}

    block == other_block or
      with {:ok, _, _, _} = one <- parse_for_ingest(block || ""),
           {:ok, _, _, _} = two <- parse_for_ingest(other_block || "") do
        by_name(one) == by_name(two)
      else
        _ -> false
      end
  end

  @doc """
  Whether `stored` is `emitted` (a block of ours) but for the single quotes
  around some values of one line, a property's own or an entry's of its list or
  map: the same keys in the same order, and each differing value is text in
  `emitted` whose exact characters `stored` holds bare. A bare one can read as
  a number, so this is no proof of equal values. But text no release of ours wrote
  bare (`5`, `true`, `a: b`, `x # y`) is false, as any other difference,
  as is one in a list or map with a line that is not complete in itself (block
  text, where quotes are characters of the text) or over #{@keep_max_bytes} bytes.
  """
  @spec quotes_only?(String.t(), String.t()) :: boolean()
  def quotes_only?(emitted, stored) do
    {emitted, stored} = {spans(emitted), spans(stored)}

    emitted != stored and length(emitted) == length(stored) and
      Enum.all?(Enum.zip(emitted, stored), fn {ours, old} ->
        ours == old or bare?(ours, old) or bare_entries?(ours, old)
      end)
  end

  defp bare?(ours, old) do
    key = span_key(ours)
    ours = String.replace_suffix(ours, "\n", "")
    key != nil and unquoted?(key, ours, String.replace_suffix(old, "\n", ""))
  end

  # `bare_text/3`, only of a text that a release of ours can have written bare.
  # Any other is a changed value, not lost quotes.
  defp unquoted?(lead, ours, old) do
    text = bare_text(lead, ours, old)
    is_binary(text) and once_bare?(text)
  end

  # It reads back as that text, or it is one of the shapes #3140 and #3165
  # fixed. Never what reads as a number, a map or a list, or is cut at a `#`.
  defp once_bare?(text) do
    not String.starts_with?(text, @opens) and not String.contains?(text, [": ", " #"]) and
      (String.starts_with?(text, "\uFEFF") or
         text =~ ~r/\A(?:[-?]\t|:[,\[\]{}])|:\t|\t#/ or
         parse("p: " <> text) == {:ok, ["p"], %{"p" => Engram.Json.encode!(text)}, []})
  end

  # `bare?/2` for the lines below a property's key.
  defp bare_entries?(ours, _old) when byte_size(ours) > @keep_max_bytes, do: false

  defp bare_entries?(ours, old) do
    {ours, old} = {String.split(ours, "\n"), String.split(old, "\n")}

    length(ours) == length(old) and
      Enum.all?(Enum.zip(ours, old), fn {our_line, line} ->
        our_line == line or bare_entry?(our_line, line)
      end) and one_line_each?(ours, %{}, line_patterns())
  end

  defp bare_entry?(ours, old) do
    case Regex.run(~r/\A[ ]*(?:-[ ]+)*(?:#{@one_key}:[ ]+)?(?=')/, ours) do
      [lead] when lead != "" ->
        lead = String.trim_trailing(lead, " ")
        unquoted?(lead, ours, old)

      _ ->
        false
    end
  end

  # The text of our line `key: 'text'` where `old` is `key: text`, else nil.
  defp bare_text(key, ours, old) when is_binary(ours) do
    text = String.replace_prefix(old, key <> " ", "")

    if text not in ["", old] and ours == "#{key} '#{text}'" and
         not String.contains?(text, ["'", "\n"]),
       do: text
  end

  defp bare_text(_key, _ours, _old), do: nil

  # The block cut before each line that can start a top-level key: not one that
  # is indented, blank, a comment, a list item or the end of a flow value.
  defp spans(block),
    do: String.split(block, ~r/(?<=\n)(?=[^\s#\]}-]|-\S)/, trim: true)

  # The key as spelled, its colon included. A comment has none, whatever it says.
  defp span_key(span), do: span_key(span, key_pattern())

  defp span_key("#" <> _comment, _pattern), do: nil

  defp span_key(span, pattern) do
    case Regex.run(pattern, span) do
      [key] -> key
      nil -> nil
    end
  end

  defp key_pattern, do: ~r/\A(?:"(?:[^"\\\n]|\\.)*"|'(?:[^'\n]|'')*'|[^\n]*?):(?=\s|\z)/

  # Without a key that stands twice.
  defp by_key(spans) do
    pattern = key_pattern()

    for {key, [span]} when is_binary(key) <- Enum.group_by(spans, &span_key(&1, pattern)),
        into: %{},
        do: {key, span}
  end

  @doc """
  The key order with each key once, at its FIRST position. Concurrent lifts of
  one fence each append to the `frontmatter_order` Y.Array and the CRDT keeps
  both inserts, so every reader of the order dedupes it. The rule is
  `unique_keys` in `native/engram_core/src/frontmatter_emit.rs`, which
  `emit/3` applies itself; this copy is for the CRDT readers that need the
  list (a NIF call would cost more than `Enum.uniq/1`), and
  `frontmatter_canonical_test.exs` holds it to the Rust rule.
  """
  @spec unique_order([String.t()]) :: [String.t()]
  def unique_order(order) when is_list(order), do: Enum.uniq(order)

  @doc """
  The canonical YAML block (no fences) for ordered keys, JSON-encoded values
  and degraded keys' verbatim spans; "" when nothing is left. One serializer
  for every writer: `native/engram_core/src/frontmatter_emit.rs` (each key
  once at its first position, Ymlr 5.1's rules, dash lists, LF), pinned by
  `native/engram_core/fixtures/frontmatter_canonical.json`, which the
  plugin and the web app assert too.

  Y.Map values are client-controlled: a value that is not a binary is
  JSON-encoded first, and one that cannot be is written as its inspected
  form rather than raising, keeping emit total. Every checkpoint and REST
  write projects through here, so one unserializable value must not brick
  the note.
  """
  @spec emit([String.t()], %{String.t() => term()}, %{String.t() => String.t()}) :: String.t()
  def emit(order, values, raws \\ %{})

  def emit([], _values, _raws), do: ""

  def emit(order, values, raws)
      when is_list(order) and is_map(values) and is_map(raws) do
    order = Enum.filter(order, &is_binary/1)

    {good, raws} =
      Enum.reduce(values, {[], raws}, fn {key, value}, {good, raws} ->
        case json_value(value) do
          {:ok, json} when is_binary(key) ->
            {[{key, json} | good], raws}

          _ when is_binary(key) and not is_map_key(raws, key) ->
            {good, Map.put(raws, key, "#{key}: #{inspect(value)}")}

          _ ->
            {good, raws}
        end
      end)

    Engram.Native.frontmatter_emit(order, good, Map.to_list(raws))
  end

  defp json_value(value) when is_binary(value), do: {:ok, value}

  defp json_value(value) do
    Engram.Json.encode(value)
  rescue
    _ -> :error
  end

  @doc """
  Assemble full note plaintext from frontmatter parts and body. `raws` (the
  out-of-band degraded-key source spans) defaults to empty for good-only docs.
  """
  @spec project([String.t()], %{String.t() => String.t()}, String.t(), %{
          String.t() => String.t()
        }) :: String.t()
  def project(order, values, body, raws \\ %{})

  def project([], _values, body, _raws), do: body

  def project(order, values, body, raws) when is_binary(body) do
    case emit(order, values, raws) do
      "" -> body
      block -> "---\n" <> block <> "---\n" <> body
    end
  end
end
