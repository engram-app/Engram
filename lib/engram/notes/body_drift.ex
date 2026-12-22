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
    * `:canvas_blank` (canvas): the doc has no board and the stored body is
      an empty board too (`{}`, `{"nodes":[],"edges":[]}`, or ""), only
      written differently.
    * `:canvas_blank_with_body` (canvas): the doc has no board while the
      row holds a real one; today's read keeps the stored body there
      (`Notes.doc_text/3`), so it is a known shape, not drift.
    * `:unexplained`: anything else. The gate is 0 of these (standing rule:
      an unexplained mismatch is a fail).

  Pure: no text leaves this module, and it is only reached on a mismatch
  (a match is one binary compare).
  """

  alias Engram.Notes.{CanvasCodec, CrdtBridge, CrdtText, Frontmatter}

  @type class ::
          :match
          | :frontmatter_format_only
          | :canvas_blank
          | :canvas_blank_with_body
          | :unexplained

  @explained [:frontmatter_format_only, :canvas_blank, :canvas_blank_with_body]
  @blank_key {__MODULE__, :blank_canvas}

  @doc "Every class `classify/3` returns."
  # No @spec: dialyzer's :underspecs flags `[class()]` against the literal list.
  def classes, do: [:match | @explained] ++ [:unexplained]

  @doc "The mismatch classes with a known, root-caused cause (not drift)."
  # No @spec, same reason as `classes/0`.
  def explained, do: @explained

  @doc """
  The outcome for a note with nothing to compare, or `nil` when a derive is
  due. `kind` is `CrdtText.kind/1` (nil: not projectable), `state` the
  decrypted CRDT state, `tail?` whether update-log rows exist and `stored`
  the decrypted `content_ct`. The audit and the shadow both start here, so
  their no-compare classes mean the same thing.
  """
  @spec uncompared(atom() | nil, binary() | nil, boolean(), String.t()) ::
          :other | :tail_only | :empty | :null_state_with_content | nil
  def uncompared(nil, _state, _tail?, _stored), do: :other
  def uncompared(_kind, nil, true, _stored), do: :tail_only
  def uncompared(_kind, nil, false, ""), do: :empty
  def uncompared(_kind, nil, false, _stored), do: :null_state_with_content
  def uncompared(_kind, _state, _tail?, _stored), do: nil

  @doc """
  Derives the text off a decrypted `state` with no tail (`CrdtText.derive/4`)
  and classifies it against `stored`: the one derive-then-classify step of
  the audit, the shadow and the normalization pass
  (`Engram.Workers.NormalizeFrontmatter`). Returns the derived text, so a
  caller that writes it needs no second derive, and the doc's client count.
  """
  @spec derive_classify(:text | :canvas, binary(), String.t(), Ecto.UUID.t()) ::
          {:ok, class(), String.t(), non_neg_integer()} | {:error, term()}
  def derive_classify(kind, state, stored, note_id) do
    case CrdtText.derive(state, [], kind, note_id: note_id) do
      {:ok, text, clients} -> {:ok, classify(text, stored, kind), text, clients}
      {:error, _} = err -> err
    end
  end

  @doc """
  Whether two note texts carry exactly the same frontmatter properties: the
  guard a rewrite of stored text runs before it writes (#3065). Each block
  goes straight to YamlElixir, NOT through `Frontmatter.parse/1`, whose key
  order helper drops quoted and colon keys (`"a": 1`, `"a:b": 1`): a
  comparison through it would call two texts equal after one of them lost a
  property. Keys and values must be identical (`===`, so `1.0` is not `1`
  and a long integer is not a float). A block that does not parse, or is
  past `Frontmatter.yaml_max_bytes/0`, is never "the same".
  """
  @spec same_properties?(String.t(), String.t()) :: boolean()
  def same_properties?(a, b) do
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
        if byte_size(block) > Frontmatter.yaml_max_bytes() do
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

  @doc "The class of `derived` (from the state) against `stored` (`content_ct`)."
  @spec classify(String.t(), String.t(), :text | :canvas) :: class()
  def classify(text, text, _kind), do: :match

  def classify(derived, stored, :canvas) do
    cond do
      derived != blank_canvas() -> :unexplained
      blank_board?(stored) -> :canvas_blank
      true -> :canvas_blank_with_body
    end
  end

  def classify(derived, stored, :text) do
    if frontmatter_format_only?(derived, stored),
      do: :frontmatter_format_only,
      else: :unexplained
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

  # An empty board however it is written: no text, or a JSON object whose
  # only keys are `nodes` and `edges`, both empty.
  defp blank_board?(stored) do
    case String.trim(stored) do
      "" ->
        true

      trimmed ->
        case Jason.decode(trimmed) do
          {:ok, %{} = board} ->
            Map.keys(board) -- ["nodes", "edges"] == [] and
              Map.get(board, "nodes", []) == [] and Map.get(board, "edges", []) == []

          _ ->
            false
        end
    end
  end

  defp frontmatter_format_only?(derived, stored) do
    with {d_block, d_body} when is_binary(d_block) <- Frontmatter.split(derived),
         {s_block, ^d_body} when is_binary(s_block) <- Frontmatter.split(stored),
         {:ok, parsed} <- parsed(d_block),
         {:ok, ^parsed} <- parsed(s_block) do
      true
    else
      _ -> false
    end
  end

  # The frontmatter as data: each key once in source order, and each value
  # decoded (the JSON strings could differ in encoding, not in meaning). A
  # degraded key carries raw YAML, not a value, so it is never "format".
  defp parsed(block) do
    case Frontmatter.parse(block) do
      {:ok, order, values, []} ->
        {:ok, {Enum.uniq(order), Map.new(values, fn {k, v} -> {k, decoded(v)} end)}}

      _ ->
        :error
    end
  end

  defp decoded(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, term} -> term
      {:error, _} -> {:raw, value}
    end
  end

  defp decoded(value), do: value
end
