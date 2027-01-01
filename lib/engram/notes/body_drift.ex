defmodule Engram.Notes.BodyDrift do
  @moduledoc """
  The one classifier for "derived text vs stored body" (SQL phase 2
  workstream B, "store the note body once"): the drift audit
  (`Engram.Notes.BodyDriftAudit`, B0) and the read-path shadow compare
  (`Engram.Notes.BodyShadow`, B1) both call `classify/3`, so the gate
  metric means the same thing in both.

  `derived` is the text `Engram.Notes.CrdtText.derive/4` reads off the
  stored CRDT state; `stored` is the decrypted `content_ct`. Classes:

    * `:match`: byte for byte equal.
    * `:frontmatter_format_only` (markdown): same body after the
      frontmatter fence, same parsed frontmatter (keys in the same order,
      each once, equal values, no degraded key on either side), different
      YAML text. Seen on staging 12-16 (685 + 11 notes): `content_ct` holds
      every key twice (projected before the #2579 order dedupe), or a tags
      flow list (`tags: [a, b]`) where the CRDT emits a block list. The
      CRDT, and every client that reads it, already shows the derived form.
    * `:frontmatter_lost_comment`, `:frontmatter_lost_repeated_key`,
      `:frontmatter_lost_number_text`, `:frontmatter_lost_other_text`
      (markdown): the same parsed frontmatter, but the stored YAML holds text
      the derived one lacks (`Frontmatter.dropped_text/2`): a comment, another
      value of a repeated key, a number's own spelling (`1.10`, `01234`), or
      something the check cannot read. Only `content_ct` has it.
    * `:frontmatter_quotes_only` (markdown): the same body, keys and order,
      and each differing value is text in the state whose exact characters
      the stored YAML holds without the quotes (`Frontmatter.quotes_only?/2`),
      also as an item of a list or an entry of a map (Engram#3395), as
      releases before 0.122.0 wrote `.5` or `+`. No character is only in one
      side, but the values are NOT equal: a YAML reader takes the bare one for
      a number, or cuts it at a `#`. Who was served the bare form saw that. It
      does not say which one the user meant, nor that the old release caused
      it.
    * `:canvas_blank` (canvas): the doc has no board and the stored body is
      an empty board too (`{}`, `{"nodes":[],"edges":[]}`, or ""), only
      written differently.
    * `:canvas_format_only` (canvas): the same data in other JSON: spacing,
      order of keys, `200.0` for `200`. The parsed data decides, not the text.
      Another order of cards, any other field, a key written twice and an
      integer the state had to round all stay `:unexplained`. A decimal too
      long for a double does not: Obsidian rounds it on load too.
    * `:canvas_never_stored` (canvas): the stored body is "", the doc has
      more than the blank canvas, and the row is at its first `version`: a
      board an old plugin checkpoint never wrote back (#2737), or top-level
      keys alone. The state holds all there is, so nothing is lost with the
      stored body (Engram#3395). A save bumps the version, so past the first
      one the "" may be what a save stored over the board: `derive_classify/5`
      calls that `:unexplained`. It is no proof a reader saw the board: until
      `body_from_state` is on, a read that takes the stored body is empty.
    * `:canvas_blank_with_body` (canvas): the doc has no board while the
      row holds a real one; today's read keeps the stored body there
      (`Notes.doc_text/4`), so it is a known shape, not drift.
    * `:unexplained`: anything else. The gate is 0 of these (standing rule:
      an unexplained mismatch is a fail).

  Pure: no text leaves this module, and it is only reached on a mismatch
  (a match is one binary compare).
  """

  alias Engram.Notes.{CanvasCodec, CrdtBridge, CrdtText, Frontmatter}

  @type class ::
          :match
          | :frontmatter_format_only
          | :frontmatter_quotes_only
          | :frontmatter_lost_comment
          | :frontmatter_lost_repeated_key
          | :frontmatter_lost_number_text
          | :frontmatter_lost_other_text
          | :canvas_blank
          | :canvas_format_only
          | :canvas_never_stored
          | :canvas_blank_with_body
          | :unexplained

  @only_stored [
    :frontmatter_lost_comment,
    :frontmatter_lost_repeated_key,
    :frontmatter_lost_number_text,
    :frontmatter_lost_other_text,
    :canvas_blank_with_body
  ]
  @explained [
    :frontmatter_format_only,
    :frontmatter_quotes_only,
    :canvas_blank,
    :canvas_format_only,
    :canvas_never_stored | @only_stored
  ]
  @blank_key {__MODULE__, :blank_canvas}

  @doc "Every class `classify/3` returns."
  # No @spec: dialyzer's :underspecs flags `[class()]` against the literal list.
  def classes, do: [:match | @explained] ++ [:unexplained]

  @doc "The mismatch classes with a known, root-caused cause (not drift)."
  # No @spec, same reason as `classes/0`.
  def explained, do: @explained

  @doc "The explained classes whose stored body holds text the state lacks: each must be 0."
  # No @spec, same reason as `classes/0`.
  def only_stored, do: @only_stored

  @doc """
  The outcome for a note with nothing to compare, or `nil` when a derive is
  due. `kind` is `CrdtText.kind/1` (nil: not projectable), `state` the
  decrypted CRDT state, `tail?` whether update-log rows exist and `stored`
  the decrypted `content_ct`. The audit and the shadow both start here, so
  their no-compare classes mean the same thing.

  With no state, a stored body is `:null_state_with_content` even beside
  update-log rows: nothing here proves those rows hold it (a device's save of
  top-level canvas keys does not), so `content_ct` may be the only copy.
  `:tail_only` is a genesis row, whose stored body is "".
  """
  @spec uncompared(atom() | nil, binary() | nil, boolean(), String.t()) ::
          :other | :tail_only | :empty | :null_state_with_content | nil
  def uncompared(nil, _state, _tail?, _stored), do: :other
  def uncompared(_kind, nil, true, ""), do: :tail_only
  def uncompared(_kind, nil, false, ""), do: :empty
  def uncompared(_kind, nil, _tail?, _stored), do: :null_state_with_content
  def uncompared(_kind, _state, _tail?, _stored), do: nil

  @doc """
  Derives the text off a decrypted `state` with no tail (`CrdtText.derive/4`)
  and classifies it against `stored`: the one derive-then-classify step of
  the audit, the shadow and the normalization pass
  (`Engram.Workers.NormalizeFrontmatter`). Returns the derived text, so a
  caller that writes it needs no second derive, and the doc's client count.
  `version` is the row's: `:canvas_never_stored` needs it as evidence.
  """
  @spec derive_classify(:text | :canvas, binary(), String.t(), Ecto.UUID.t(), pos_integer()) ::
          {:ok, class(), String.t(), non_neg_integer()} | {:error, term()}
  def derive_classify(kind, state, stored, note_id, version) do
    case CrdtText.derive(state, [], kind, note_id: note_id) do
      {:ok, text, clients} ->
        {:ok, text |> classify(stored, kind) |> proven(version), text, clients}

      {:error, _} = err ->
        err
    end
  end

  # A save bumps the version. So do others (a move, a checkpoint that wrote the
  # body too), and the row cannot say which it was: all stay unexplained.
  defp proven(:canvas_never_stored, version) when version > 1, do: :unexplained
  defp proven(class, _version), do: class

  @doc """
  Whether two note texts carry exactly the same frontmatter properties: the
  second opinion a rewrite of stored text asks before it writes (#3065).
  `classify/3` and `Frontmatter.same_properties?/2` both read through our own
  parser, so a key it misses is missing on both sides and the texts look
  equal; that happened with quoted keys (#3142). This one reads each block
  with YamlElixir alone. Keys and values must be identical (`===`, so `1.0`
  is not `1`). A block that does not parse, or is
  `Frontmatter.too_large?/1`, is never "the same".
  """
  @spec same_yaml?(String.t(), String.t()) :: boolean()
  def same_yaml?(a, b) do
    with {:ok, pa} <- properties(a),
         {:ok, pb} <- properties(b) do
      pa === pb
    else
      _ -> false
    end
  end

  defp properties(text) do
    case Frontmatter.split(text) do
      {nil, _body} ->
        {:ok, %{}}

      {block, _body} when byte_size(block) > 0 ->
        if Frontmatter.too_large?(block) do
          :error
        else
          case YamlElixir.read_from_string(block) do
            {:ok, map} when is_map(map) -> {:ok, map}
            {:ok, nil} -> {:ok, %{}}
            _ -> :error
          end
        end

      _ ->
        {:ok, %{}}
    end
  end

  @doc """
  The class of `derived` (from the state) against `stored` (`content_ct`), by
  the texts alone: `derive_classify/5` also asks the row's version.
  """
  @spec classify(String.t(), String.t(), :text | :canvas) :: class()
  def classify(text, text, _kind), do: :match

  def classify(derived, stored, :canvas) do
    cond do
      derived == blank_canvas() ->
        if blank_board?(stored), do: :canvas_blank, else: :canvas_blank_with_body

      # Not blank text: only a save can have stored a space.
      stored == "" ->
        :canvas_never_stored

      same_data?(derived, stored) ->
        :canvas_format_only

      true ->
        :unexplained
    end
  end

  def classify(derived, stored, :text) do
    with {d_block, d_body} when is_binary(d_block) <- Frontmatter.split(derived),
         {s_block, ^d_body} when is_binary(s_block) <- Frontmatter.split(stored) do
      cond do
        same_values?(d_block, s_block) -> same_frontmatter(s_block, d_block)
        Frontmatter.quotes_only?(d_block, s_block) -> :frontmatter_quotes_only
        true -> :unexplained
      end
    else
      _ -> :unexplained
    end
  end

  defp same_frontmatter(s_block, d_block) do
    case Frontmatter.dropped_text(s_block, d_block) do
      nil -> :frontmatter_format_only
      :comment -> :frontmatter_lost_comment
      :repeated_key -> :frontmatter_lost_repeated_key
      :number_text -> number_text(s_block, d_block)
      :other_text -> :frontmatter_lost_other_text
    end
  end

  # `.5` stored, `'.5'` from the state: the characters are all there.
  defp number_text(s_block, d_block) do
    if Frontmatter.quotes_only?(d_block, s_block),
      do: :frontmatter_quotes_only,
      else: :frontmatter_lost_number_text
  end

  @doc "The projection of a doc with no board: what an empty canvas state derives to."
  @spec blank_canvas() :: String.t()
  def blank_canvas do
    case :persistent_term.get(@blank_key, nil) do
      nil ->
        {:ok, doc} = CrdtBridge.doc_from_state(nil)
        blank = CanvasCodec.project(doc)
        :persistent_term.put(@blank_key, blank)
        blank

      blank ->
        blank
    end
  end

  @doc """
  Whether `projected`, a canvas doc's projection, has no card and no edge:
  the blank canvas, or top-level keys (`metadata`) alone. The projection
  writes its keys first, then `nodes` and `edges`, so such a text ends as the
  blank canvas does. No parse: every canvas read asks.
  """
  @spec no_board?(String.t()) :: boolean()
  def no_board?(projected) do
    "{" <> ending = blank_canvas()
    String.ends_with?(projected, ending)
  end

  @doc """
  Whether taking `projected`, a canvas doc's projection, for the note would
  lose the board only `stored` (`content_ct`) holds. The one rule for the read
  (`Engram.Notes.BodyRead`), a doc rebuilt with its tail (`Notes.doc_text/4`)
  and the checkpoint guard (`Engram.Notes.CrdtCheckpoint`). `stored` text that is not a canvas counts:
  a write of it keeps its bytes only there (`Notes.doc_text/4`). A projection
  of top-level keys alone beside a stored text is `:unexplained` to
  `classify/3`, so there the stored board decides.
  """
  @spec board_lost?(String.t(), String.t()) :: boolean()
  def board_lost?(projected, stored) do
    no_board?(projected) and
      case classify(projected, stored, :canvas) do
        :canvas_blank_with_body -> true
        :unexplained -> holds_board?(stored)
        _ -> false
      end
  end

  @doc """
  Whether `stored` is the only copy of a note's text, so `projected`, the
  blank projection of its `doc` (snapshot plus tail), must not replace it.
  `row_state` is the row's decrypted CRDT state. The one rule for a doc
  rebuilt with its tail (`Notes.doc_text/4`) and the checkpoint guard.

    * `:canvas`: `board_lost?/2`, for a doc that never held a board.
    * `:text`: the row has a state and it holds no text, so the stored text was
      never in the doc. A canvas renamed to a text type before the rename
      converted the doc (`CrdtBridge.convert_doc/4`, #3492) is such a row, with
      a board in its doc or none (`CrdtBridge.shape/1` goes by path; #3490). Text
      the row's state holds and the doc does not was deleted by the user: an
      edit. A row with no state may have had its text in the tail alone.
  """
  @spec only_stored?(Yex.Doc.t(), binary() | nil, String.t(), String.t(), :text | :canvas) ::
          boolean()
  def only_stored?(doc, row_state, projected, stored, :canvas),
    do: board_lost?(projected, stored) and never_held_board?(doc, row_state)

  def only_stored?(_doc, row_state, projected, stored, :text) do
    projected == "" and stored != "" and is_binary(row_state) and
      case CrdtBridge.doc_from_state(row_state) do
        {:ok, row_doc} -> CrdtBridge.project_doc(row_doc) == ""
        {:error, _} -> true
      end
  end

  @doc """
  Whether `projected` shows nothing for its `kind`, so `only_stored?/5` is
  worth asking: no board, or no text. No parse.
  """
  @spec blank_projection?(String.t(), :text | :canvas) :: boolean()
  def blank_projection?(projected, :canvas), do: no_board?(projected)
  def blank_projection?(projected, :text), do: projected == ""

  @doc """
  Whether a canvas `doc` with no board (snapshot plus tail) never held one,
  given `row_state`, the row's decrypted CRDT state (nil: none): then a stored
  board is the only copy (`board_lost?/2`). If the row's state holds a board,
  or `Engram.Notes.CanvasHeal` seeded it since that state was stored, the user
  emptied it and the stored body only lags until the next checkpoint. Once a
  repair is stored, the row's state answers alone. A state that does not load
  keeps the stored board.
  """
  @spec never_held_board?(Yex.Doc.t(), binary() | nil) :: boolean()
  def never_held_board?(doc, row_state) do
    not CrdtBridge.seeded_since?(doc, row_state) and
      case CrdtBridge.doc_from_state(row_state) do
        {:ok, row_doc} -> no_board?(CanvasCodec.project(row_doc))
        {:error, _} -> true
      end
  end

  defp holds_board?(stored) do
    case CanvasCodec.parse(stored) do
      {:ok, %{nodes: [], edges: []}} -> false
      {:ok, _} -> true
      :error -> String.trim(stored) != ""
    end
  end

  # `==`, not `===`: `200` and `200.0` are one number to a canvas.
  defp same_data?(derived, stored) do
    with {:ok, data} <- canvas_data(derived), {:ok, stored} <- canvas_data(stored) do
      data == stored
    else
      _ -> false
    end
  end

  @doc """
  Whether two copies of a canvas contradict each other: `stored`
  (`content_ct`) holds a card, edge or top-level key that `held`, the doc's
  projection, lacks or holds with another value; two cards of both copies that
  overlap are stacked the other way round; or `stored` cannot be compared
  (not JSON, an element with no id, an id twice). More in `held` is no
  contradiction, nor is an empty `stored`. A repair never picks a winner
  between such copies (`CanvasHeal`).
  """
  @spec contradicts?(String.t(), String.t()) :: boolean()
  def contradicts?(held, stored) do
    String.trim(stored) != "" and
      case {canvas_data(held), canvas_data(stored)} do
        {{:ok, held}, {:ok, stored}} -> not Enum.all?(stored, &within?(&1, held))
        _ -> true
      end
  end

  # More cards than this in another order count as a conflict unchecked.
  @max_order_check 500

  # One pass by id. `==`, as `same_data?/2`: `200` and `200.0` are one number.
  # `null` is the empty list.
  defp within?({key, elements}, held) when key in ["nodes", "edges"] do
    with {:ok, stored} <- by_id(elements || []),
         {:ok, held_by_id} <- by_id(held[key] || []),
         true <- Enum.all?(stored, fn {id, element} -> held_by_id[id] == element end) do
      key == "edges" or same_stacking?(elements || [], held[key] || [], stored, held_by_id)
    else
      _ -> false
    end
  end

  defp within?({key, value}, held), do: Map.has_key?(held, key) and held[key] == value

  # `%{id => element}`, `:error` unless every element has its own string id.
  defp by_id(elements) when is_list(elements) do
    Enum.reduce_while(elements, {:ok, %{}}, fn
      %{"id" => id} = element, {:ok, acc} when is_binary(id) and not is_map_key(acc, id) ->
        {:cont, {:ok, Map.put(acc, id, element)}}

      _, _ ->
        {:halt, :error}
    end)
  end

  defp by_id(_), do: :error

  # Array order is z-order: it shows only where two cards overlap. Extra cards
  # of the state between them change nothing.
  defp same_stacking?(stored, held, stored_by_id, held_by_id) do
    order = Enum.map(stored, & &1["id"])
    shared = for %{"id" => id} <- held, is_map_key(stored_by_id, id), do: id

    cond do
      order == shared -> true
      length(order) > @max_order_check -> false
      true -> not swapped_overlap?(order, Map.new(Enum.with_index(shared)), held_by_id)
    end
  end

  defp swapped_overlap?([], _rank, _cards), do: false

  defp swapped_overlap?([id | above], rank, cards) do
    Enum.any?(above, &(rank[&1] < rank[id] and overlap?(cards[id], cards[&1]))) or
      swapped_overlap?(above, rank, cards)
  end

  # Missing or non-numeric geometry counts as overlapping.
  defp overlap?(
         %{"x" => ax, "y" => ay, "width" => aw, "height" => ah},
         %{"x" => bx, "y" => by, "width" => bw, "height" => bh}
       )
       when is_number(ax) and is_number(ay) and is_number(aw) and is_number(ah) and
              is_number(bx) and is_number(by) and is_number(bw) and is_number(bh),
       do: ax < bx + bw and bx < ax + aw and ay < by + bh and by < ay + ah

  defp overlap?(_, _), do: true

  @doc """
  A canvas's JSON as data, `nodes` and `edges` always there, unrounded.
  `:repeated_key` where an object has a key twice (a parser keeps one, so the
  other's value is only in the text), `:error` for text that is no JSON object.
  """
  @spec canvas_data(String.t()) :: {:ok, map()} | :repeated_key | :error
  def canvas_data(json) do
    case Engram.Json.decode(json, objects: :ordered_objects) do
      {:ok, %Jason.OrderedObject{} = board} ->
        {:ok, Map.merge(%{"nodes" => [], "edges" => []}, plain(board))}

      _ ->
        :error
    end
  catch
    :repeated_key -> :repeated_key
  end

  defp plain(%Jason.OrderedObject{values: pairs}) do
    map = Map.new(pairs, fn {key, value} -> {key, plain(value)} end)
    if map_size(map) == length(pairs), do: map, else: throw(:repeated_key)
  end

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  # An empty board however it is written: no text, or a JSON object whose
  # only keys are `nodes` and `edges`, both empty. Never one with a key twice:
  # the second `nodes` may hold cards.
  defp blank_board?(stored) do
    String.trim(stored) == "" or canvas_data(stored) == {:ok, %{"nodes" => [], "edges" => []}}
  end

  # A state written before #3392 holds 1.1 for a stored `1.10`: the same value,
  # with its text lost.
  defp same_values?(one, other) do
    Enum.any?([&Frontmatter.parse/1, &Frontmatter.parse_by_value/1], fn parse ->
      with {:ok, data} <- parsed(one, parse),
           {:ok, ^data} <- parsed(other, parse),
           do: true,
           else: (_ -> false)
    end)
  end

  # The frontmatter as data: each key once in source order, and each value
  # decoded (the JSON strings could differ in encoding, not in meaning). A
  # degraded key carries raw YAML, not a value, so it is never "format".
  defp parsed(block, parse) do
    case parse.(block) do
      {:ok, order, values, []} ->
        {:ok, {Enum.uniq(order), Map.new(values, fn {k, v} -> {k, decoded(v)} end)}}

      _ ->
        :error
    end
  end

  defp decoded(value) when is_binary(value) do
    case Engram.Json.decode(value) do
      {:ok, term} -> term
      {:error, _} -> {:raw, value}
    end
  end

  defp decoded(value), do: value
end
