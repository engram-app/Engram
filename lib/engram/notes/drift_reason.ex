defmodule Engram.Notes.DriftReason do
  @moduledoc """
  Why a note's text derived from its CRDT state differs from its stored body,
  said without a word of either: one fixed reason and counts. For the drift
  audit (`Engram.Notes.BodyDriftAudit`), which may read no note to a person.

  `*_state` is the CRDT copy, `*_body` the stored one (`content_ct`).
  `only_in_body` and `only_in_state` count the cards and edges (canvas, by
  id) or the non-blank lines (text) that one side lacks.

  Canvas reasons, the first that holds:

    * `:body_not_a_canvas`: the stored text is no canvas we can read.
    * `:no_cards`: no card or edge on either side.
    * `:body_never_written`: the stored body is empty, the state has the board.
      Of an unexplained note: the row was saved since it was made, so the empty
      body may be a save (`BodyDrift` `:canvas_never_stored` is the other case).
    * `:board_only_in_body`: cards only in the stored body, none in the state.
    * `:cards_only_in_body`: the state has cards, but not all the body has.
    * `:cards_only_in_state`: the body lacks some, the state lacks none.
    * `:repeated_card_id`: two stored cards share an id; the state keeps the
      last.
    * `:card_fields`, `:card_order`, `:top_level_keys`: the same cards.
    * `:repeated_key`: a stored object has a key twice, the state one of them.
    * `:number_precision`: none of these, so a number the state had to round.
    * `:format_only`: the same data in other JSON. Never of an unexplained
      note (`BodyDrift` `:canvas_format_only`), so not in `reasons/1`.

  Text reasons:

    * `:line_endings`: equal, but for CR and YAML formatting.
    * same body, by property: `:property_only_in_body`,
      `:property_only_in_state`, `:property_value`, `:property_order`,
      `:empty_frontmatter` (one side has fences around no property),
      `:frontmatter_unreadable`, `:frontmatter_text` (none of these).
    * another body: `:whitespace`, `:line_order`, `:text_only_in_body`,
      `:text_only_in_state`, `:text_on_both_sides`.

  Beside any text reason, `properties_only_in_body` counts the properties the
  state's text lacks and `properties_unshown` how many of those the state still
  holds a value of, with no place in the order (#3139). `properties_unreadable`:
  the properties differ and one side's cannot be read whole, so both are 0.

  `at_risk`: a save that takes the state's text may drop something only the
  stored body holds, whatever the reason. True unless all of the body is
  provably in the state, in the same order, so it errs high, never low. "At
  risk", not lost: what a user deleted before the body caught up looks the same.
  """

  alias Engram.Native
  alias Engram.Notes.{BodyDrift, CanvasCodec, Frontmatter}

  @canvas ~w(body_not_a_canvas no_cards body_never_written board_only_in_body cards_only_in_body
             cards_only_in_state repeated_card_id card_fields card_order top_level_keys
             repeated_key number_precision)a
  # Bytes of one side's changed text whose characters `changed/2` counts.
  @max_counted 50_000
  # Changed lines a side that `changed/2` compares in pairs, one native call each.
  @max_pairs 1_000
  @task ~r/\A\s*(?:[-*+]|\d+[.)])\s+\[[^\]]{1,4}\](?:\s|\z)/
  @text ~w(line_endings property_only_in_body property_only_in_state property_value
           property_order empty_frontmatter frontmatter_unreadable frontmatter_text whitespace
           line_order text_only_in_body text_only_in_state text_on_both_sides)a

  @doc "Every reason `of/4` gives for a kind of note."
  # No @spec: dialyzer's :underspecs flags `[atom()]` against the literal lists.
  def reasons(:canvas), do: @canvas
  def reasons(:text), do: @text

  @doc """
  The reason and counts of `derived` against `stored`, which differ. `held`:
  the property names the CRDT state has a value for (text only).
  """
  @spec of(String.t(), String.t(), :text | :canvas, [String.t()]) :: %{
          required(:drift_reason) => atom(),
          optional(atom()) => non_neg_integer() | boolean()
        }
  def of(derived, stored, kind, held \\ []) do
    derived
    |> compare(stored, kind, held)
    |> Map.merge(%{state_bytes: byte_size(derived), body_bytes: byte_size(stored)})
  end

  @doc """
  The properties only `stored` shows, by name: those `of/4` counts as
  `properties_only_in_body`. None when one side cannot be read whole. A name is
  note text: never log it.
  """
  @spec only_in_body(String.t(), String.t()) :: [String.t()]
  def only_in_body(derived, stored) do
    case properties_only_in(lf(stored), lf(derived)) do
      :error -> []
      names -> names
    end
  end

  @doc """
  What sort of change two note texts differ by (Engram#3395): per side, the
  `lines` the other lacks, how many of them are `tasks` or hold a link
  (`links`), and the characters that differ in them, counted by kind
  (`kind/1`), never shown. As many changed lines on both sides, up to
  #{@max_pairs}, are compared in pairs, so a changed letter is not a changed
  line; else each side as a whole.
  Kinds with none are left out. `uncounted_bytes`: what is past the first
  #{@max_counted} bytes.
  """
  @spec changed(String.t(), String.t()) :: %{
          state: %{atom() => pos_integer()},
          body: %{atom() => pos_integer()}
        }
  def changed(derived, stored) do
    {state, body} = {String.split(lf(derived), "\n"), String.split(lf(stored), "\n")}
    {state, body} = {state -- body, body -- state}

    pairs =
      if length(state) == length(body) and length(state) <= @max_pairs,
        do: Enum.zip(state, body),
        else: [{Enum.join(state, "\n"), Enum.join(body, "\n")}]

    %{
      state: side(state, Enum.map_join(pairs, "\n", fn {ours, old} -> differing(ours, old) end)),
      body: side(body, Enum.map_join(pairs, "\n", fn {ours, old} -> differing(old, ours) end))
    }
  end

  defp side(lines, differing) do
    %{
      lines: length(lines),
      tasks: Enum.count(lines, &(&1 =~ @task)),
      links: Enum.count(lines, &String.contains?(&1, ["[[", "]("]))
    }
    |> Map.reject(fn {_name, n} -> n == 0 end)
    |> count_kinds(differing, @max_counted)
  end

  # `text` without the start and end it shares with `other`; all of it when one
  # is no valid UTF-8, which the native diff does not take.
  defp differing(text, other) do
    if String.valid?(text) and String.valid?(other) do
      {_prefix, _deleted, start, len} = Native.text_diff(other, text)
      binary_part(text, start, len)
    else
      text
    end
  end

  defp count_kinds(counts, "", _left), do: counts

  defp count_kinds(counts, rest, left) when left <= 0,
    do: Map.put(counts, :uncounted_bytes, byte_size(rest))

  # What joins the lines here, no character of a line.
  defp count_kinds(counts, "\n" <> rest, left), do: count_kinds(counts, rest, left)

  defp count_kinds(counts, <<char::utf8, rest::binary>>, left) do
    counts
    |> Map.update(kind(char), 1, &(&1 + 1))
    |> count_kinds(rest, left - byte_size(<<char::utf8>>))
  end

  defp count_kinds(counts, <<_byte, rest::binary>>, left),
    do: counts |> Map.update(:invalid_byte, 1, &(&1 + 1)) |> count_kinds(rest, left - 1)

  defp kind(c) when c in ?a..?z or c in ?A..?Z, do: :letter
  defp kind(c) when c in ?0..?9, do: :digit
  defp kind(c) when c in [?', ?"], do: :quote
  defp kind(c) when c in [?\s, ?\t], do: :space
  defp kind(c) when c < 0x20 or c in 0x7F..0x9F, do: :control
  defp kind(c) when c < 0x80, do: :other
  defp kind(0xA0), do: :nbsp
  defp kind(0xFFFD), do: :replacement
  defp kind(c) when c in 0x2018..0x201F, do: :curly_quote

  defp kind(c) do
    char = <<c::utf8>>

    cond do
      char =~ ~r/\p{L}/u -> :letter
      char =~ ~r/\p{M}/u -> :mark
      char =~ ~r/\p{N}/u -> :digit
      char =~ ~r/\p{Z}/u -> :space
      char =~ ~r/\p{Cf}/u -> :invisible
      true -> :other
    end
  end

  defp compare(derived, stored, :canvas, _held) do
    state = board(derived)
    body = board(stored)
    in_state = ids(state)
    in_body = ids(body)
    only_in_body = MapSet.difference(in_body, in_state) |> MapSet.size()
    only_in_state = MapSet.difference(in_state, in_body) |> MapSet.size()

    reason =
      cond do
        body == :error -> :body_not_a_canvas
        BodyDrift.classify(derived, stored, :canvas) == :canvas_format_only -> :format_only
        MapSet.size(in_state) + MapSet.size(in_body) == 0 -> :no_cards
        String.trim(stored) == "" -> :body_never_written
        MapSet.size(in_state) == 0 -> :board_only_in_body
        only_in_body > 0 -> :cards_only_in_body
        only_in_state > 0 -> :cards_only_in_state
        true -> same_cards(state, body, stored)
      end

    %{
      drift_reason: reason,
      only_in_body: only_in_body,
      only_in_state: only_in_state,
      nodes_state: size(state, :nodes),
      nodes_body: size(body, :nodes),
      edges_state: size(state, :edges),
      edges_body: size(body, :edges),
      keys_only: MapSet.size(in_state) == 0 and derived != BodyDrift.blank_canvas(),
      at_risk: body == :error or not holds_board?(derived, stored)
    }
  end

  defp compare(derived, stored, :text, held) do
    state = lf(derived)
    body = lf(stored)
    state_lines = lines(state)
    body_lines = lines(body)
    only_in_body = length(body_lines -- state_lines)
    only_in_state = length(state_lines -- body_lines)

    reason =
      cond do
        BodyDrift.classify(state, body, :text) != :unexplained -> :line_endings
        same_body?(state, body) -> frontmatter(state, body)
        squeezed(state) == squeezed(body) -> :whitespace
        only_in_body > 0 and only_in_state > 0 -> :text_on_both_sides
        only_in_body > 0 -> :text_only_in_body
        only_in_state > 0 -> :text_only_in_state
        true -> :line_order
      end

    {missing, unreadable?} =
      case properties_only_in(body, state) do
        :error -> {[], true}
        names -> {names, false}
      end

    %{
      drift_reason: reason,
      only_in_body: only_in_body,
      only_in_state: only_in_state,
      properties_only_in_body: length(missing),
      properties_unshown: Enum.count(missing, &(&1 in held)),
      properties_unreadable: unreadable?,
      at_risk: not (holds_lines?(state, body) and holds_properties?(state, body))
    }
  end

  # ---- canvas

  # Whether the state holds every card, edge and top-level key of the stored
  # body, in its order. On the unrounded data: `CanvasCodec.parse/1` keeps one
  # value of a repeated key and may round a number.
  defp holds_board?(derived, stored) do
    with false <- String.trim(stored) == "",
         {:ok, body} <- BodyDrift.canvas_data(stored),
         {:ok, state} <- BodyDrift.canvas_data(derived) do
      Enum.all?(body, fn
        {key, elements} when key in ["nodes", "edges"] -> holds_elements?(state[key], elements)
        {key, value} -> is_map_key(state, key) and state[key] == value
      end)
    else
      true -> true
      _ -> false
    end
  end

  defp holds_elements?(state, body) when is_list(state) and is_list(body) do
    held = Map.new(state, &{&1["id"], &1})
    ids = for %{"id" => id} <- body, uniq: true, do: id
    in_body = MapSet.new(ids)

    Enum.all?(body, &(is_map(&1) and is_map_key(held, &1["id"]) and held[&1["id"]] == &1)) and
      ids == for(%{"id" => id} <- state, id in in_body, uniq: true, do: id)
  end

  defp holds_elements?(_state, _body), do: false

  defp board(""), do: %{nodes: [], edges: [], meta: %{}}

  defp board(json) do
    case CanvasCodec.parse(json) do
      {:ok, board} -> board
      :error -> if String.trim(json) == "", do: board(""), else: :error
    end
  end

  defp ids(:error), do: MapSet.new()

  defp ids(board),
    do: for(k <- [:nodes, :edges], %{"id" => id} <- board[k], into: MapSet.new(), do: {k, id})

  defp size(:error, _key), do: 0
  defp size(board, key), do: length(board[key])

  # `==`, not `===`: `200` and `200.0` are one number to a canvas.
  defp same_cards(state, body, stored) do
    cond do
      twins?(body.nodes) or twins?(body.edges) -> :repeated_card_id
      by_id(state) != by_id(body) -> :card_fields
      order(state) != order(body) -> :card_order
      state.meta != body.meta -> :top_level_keys
      BodyDrift.canvas_data(stored) == :repeated_key -> :repeated_key
      true -> :number_precision
    end
  end

  defp twins?(elements), do: length(elements) != map_size(last(elements))
  defp by_id(board), do: {last(board.nodes), last(board.edges)}
  defp last(elements), do: Map.new(elements, &{&1["id"], &1})

  defp order(board),
    do: for(k <- [:nodes, :edges], do: board[k] |> Enum.map(& &1["id"]) |> Enum.uniq())

  # ---- text

  defp lf(text), do: String.replace(text, ["\r\n", "\r"], "\n")

  defp lines(text),
    do: text |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp squeezed(text), do: String.replace(text, ~r/\s+/, "")

  defp same_body?(state, body),
    do: elem(Frontmatter.split(state), 1) == elem(Frontmatter.split(body), 1)

  defp frontmatter(state, body) do
    with {:ok, state} <- properties(state),
         {:ok, body} <- properties(body) do
      property(state, body)
    else
      :error -> :frontmatter_unreadable
    end
  end

  # Equal YAML holds equal properties, readable or not.
  defp properties_only_in(body, state) do
    with false <- block(body) == block(state),
         {:ok, {body, _}} <- properties(body),
         {:ok, {state, _}} <- properties(state) do
      body -- state
    else
      true -> []
      :error -> :error
    end
  end

  defp block(text), do: text |> Frontmatter.split() |> elem(0)

  # Whether the state's text has every line of the body's in the same order.
  # Blank lines count: one can part two paragraphs. Not at the end of the note.
  defp holds_lines?(state, body), do: subsequence?(body_lines(body), body_lines(state))

  defp body_lines(text) do
    case text |> Frontmatter.split() |> elem(1) |> String.trim_trailing() do
      "" -> []
      body -> String.split(body, "\n")
    end
  end

  defp subsequence?([], _lines), do: true
  defp subsequence?(_wanted, []), do: false
  defp subsequence?([line | wanted], [line | lines]), do: subsequence?(wanted, lines)
  defp subsequence?(wanted, [_ | lines]), do: subsequence?(wanted, lines)

  # Whether the state shows every property of the body with its value, in the
  # same order, and the YAML text has nothing more to lose.
  defp holds_properties?(state, body) do
    {in_state, in_body} = {block(state), block(body)}

    in_body in [nil, in_state] or
      with nil <- Frontmatter.dropped_text(in_body, in_state || ""),
           {:ok, {state_order, state}} <- properties(state),
           {:ok, {body_order, body}} <- properties(body) do
        Enum.all?(body, fn {name, value} -> Map.fetch(state, name) == {:ok, value} end) and
          body_order == Enum.filter(state_order, &is_map_key(body, &1))
      else
        _ -> false
      end
  end

  defp property({state_order, state}, {body_order, body}) do
    cond do
      state == %{} and body == %{} -> :empty_frontmatter
      Map.keys(body) -- Map.keys(state) != [] -> :property_only_in_body
      Map.keys(state) -- Map.keys(body) != [] -> :property_only_in_state
      state != body -> :property_value
      state_order != body_order -> :property_order
      true -> :frontmatter_text
    end
  end

  defp properties(text) do
    case block(text) do
      nil ->
        {:ok, {[], %{}}}

      block ->
        case Frontmatter.parse(block) do
          {:ok, order, values, []} -> {:ok, {Enum.uniq(order), values}}
          _ -> :error
        end
    end
  end
end
