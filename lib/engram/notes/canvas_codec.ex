defmodule Engram.Notes.CanvasCodec do
  @moduledoc """
  Structural CRDT codec for Obsidian `.canvas` files (JSON Canvas). The
  backend port of the plugin's `src/crdt/canvas-codec.ts`, which defines the
  shape; the two must stay wire-compatible (cross-codec fixtures in
  `test/fixtures/canvas/`, checked both ways by
  `test/engram/notes/canvas_codec_test.exs` and the plugin's
  `scripts/canvas-cross-codec.ts`).

  A canvas doc keeps its data in per-element maps keyed by the element's
  stable `id`, never in the `content` Y.Text:

    * Y.Map   `nodes`        node id -> node object
    * Y.Map   `edges`        edge id -> edge object
    * Y.Array `nodes_order`  node id order (array / z-index order on disk)
    * Y.Array `edges_order`  edge id order
    * Y.Map   `canvas_meta`  every top-level key other than nodes/edges

  Values are stored as plain JSON (`Any`), as `Y.Map.set(id, obj)` does in
  yjs. One deliberate difference from the TS projection: yrs keeps a stored
  object's keys in a hash map, so element and meta keys project SORTED, where
  yjs keeps insertion order. The data is equal; the plugin parses canvas JSON
  structurally, so key order never produces a delta.

  Numbers follow JS: `JSON.parse` yields doubles, so an integer outside the
  safe range (2^53) is stored as a float, as yjs stores it (Yex would
  otherwise make it a BigInt, or refuse one past i64).

  Accepted risk (adversarial review of F4): the read-only projection and the
  heal take the UNION of the maps and any canvas JSON still in the `content`
  Y.Text, maps winning per id. A node a device deleted from the maps while
  the old JSON still sits in the text comes back. That is chosen over the
  alternative: the union is what recovers a board a device edited while it
  showed empty, and a node coming back is recoverable where a lost one is not.
  Once a room is healed its text is empty and the union is a no-op. A note
  renamed to a canvas keeps its old text too, marked as not part of the board
  (`CrdtBridge.convert_doc/4`): that text is never read here.
  """

  alias Engram.Logger.Metadata
  alias Engram.Notes.CrdtBridge

  require Logger

  @nodes "nodes"
  @edges "edges"
  @nodes_order "nodes_order"
  @edges_order "edges_order"
  @meta "canvas_meta"

  # 2^53 - 1, the largest integer a JS double holds exactly.
  @max_safe 9_007_199_254_740_991
  # The largest finite double, as an integer.
  @max_double trunc(1.797_693_134_862_315_7e308)
  @no_text %{nodes: [], edges: [], meta: %{}}

  @type element :: %{required(String.t()) => term()}
  @type parsed :: %{nodes: [element()], edges: [element()], meta: map()}

  @doc """
  Parse a `.canvas` string, or `:error` when it is not a mergeable canvas: not
  JSON, not an object, nodes/edges present but not arrays of objects, or an
  element without a string `id` (port of `parseCanvas`).
  """
  @spec parse(String.t()) :: {:ok, parsed()} | :error
  def parse(json) when is_binary(json) do
    case validate(json) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, _rule} -> :error
    end
  end

  @doc """
  `parse/1` with the failing rule named, for a caller that refuses the write
  and must tell the author why.
  """
  @spec validate(String.t()) :: {:ok, parsed()} | {:error, String.t()}
  def validate(json) when is_binary(json) do
    with {:ok, obj} <- decode(json),
         {:ok, nodes} <- elements(Map.get(obj, @nodes), @nodes),
         {:ok, edges} <- elements(Map.get(obj, @edges), @edges) do
      {:ok,
       %{
         nodes: Enum.map(nodes, &js_numbers/1),
         edges: Enum.map(edges, &js_numbers/1),
         meta: obj |> Map.drop([@nodes, @edges]) |> js_numbers()
       }}
    end
  end

  defp decode(json) do
    case Engram.Json.decode(json) do
      {:ok, %{} = obj} -> {:ok, obj}
      {:ok, _} -> {:error, "canvas body must be a JSON object"}
      {:error, _} -> {:error, "canvas body is not valid JSON"}
    end
  end

  defp elements(nil, _key), do: {:ok, []}

  defp elements(list, key) when is_list(list) do
    if Enum.all?(list, &(is_map(&1) and is_binary(&1["id"]))),
      do: {:ok, list},
      else: {:error, "every #{key} entry must be an object with a string id"}
  end

  defp elements(_, key), do: {:error, "#{key} must be an array"}

  @doc """
  Save -> reconcile (port of `seedCanvasInto`): upsert changed elements by id,
  delete removed ids, replace the order arrays and `canvas_meta` when they
  changed, all in ONE transaction. `:error` (doc untouched) when `json` is not
  a mergeable canvas.
  """
  @spec seed_into(Yex.Doc.t(), String.t()) :: :ok | :error
  def seed_into(%Yex.Doc{} = doc, json) do
    with {:ok, parsed} <- parse(json) do
      Yex.Doc.transaction(doc, fn ->
        upsert(doc, @nodes, @nodes_order, parsed.nodes)
        upsert(doc, @edges, @edges_order, parsed.edges)
        upsert_meta(Yex.Doc.get_map(doc, @meta), parsed.meta)
      end)

      :ok
    end
  end

  @doc """
  The board's nodes as `{id, node}`, in no order. One the BEAM cannot read
  (`read/2`), or that is no plain object, is left out. Cards that only canvas
  JSON in the doc's text has (`project/1`) are not nodes of the board yet.
  """
  @spec nodes(Yex.Doc.t()) :: [{String.t(), map()}]
  def nodes(%Yex.Doc{} = doc) do
    for {id, node} <- doc |> Yex.Doc.get_map(@nodes) |> read_map(),
        is_map(node) and not is_struct(node),
        do: {id, node}
  end

  @doc """
  Sets one field on each named node, in one transaction with `origin`: `sets`
  are `{id, key, value}`. The rest of each node is written back as it is, and
  no other node, edge, order or meta entry is touched. A node is one value in
  the map, so that is the smallest write the board has.
  """
  @spec put_fields(Yex.Doc.t(), String.t(), [{String.t(), String.t(), term()}]) :: :ok
  def put_fields(%Yex.Doc{} = doc, origin, sets) do
    map = Yex.Doc.get_map(doc, @nodes)

    Yex.Doc.transaction(doc, origin, fn ->
      for {id, key, value} <- sets,
          %{} = node <- [fetch(map, id)],
          do: Yex.Map.set(map, id, node |> Map.put(key, value) |> js_numbers())
    end)

    :ok
  end

  defp upsert(doc, map_name, order_name, elements) do
    map = Yex.Doc.get_map(doc, map_name)

    # Read per element, like `map.get` in the TS loop: a duplicate id compares
    # against the value its earlier twin just set.
    Enum.each(elements, fn %{"id" => id} = el ->
      if not same?(fetch(map, id), el), do: Yex.Map.set(map, id, el)
    end)

    ids = MapSet.new(elements, & &1["id"])

    map
    |> Yex.Map.keys()
    |> Enum.reject(&MapSet.member?(ids, &1))
    |> Enum.each(&Yex.Map.delete(map, &1))

    order = Yex.Doc.get_array(doc, order_name)
    current = Yex.Array.to_list(order)
    next = Enum.map(elements, & &1["id"])

    if current != next do
      if current != [], do: Yex.Array.delete_range(order, 0, length(current))
      if next != [], do: Yex.Array.insert_list(order, 0, next)
    end
  end

  defp upsert_meta(map, meta) do
    Enum.each(meta, fn {k, v} -> if not same?(fetch(map, k), v), do: Yex.Map.set(map, k, v) end)

    map
    |> Yex.Map.keys()
    |> Enum.reject(&Map.has_key?(meta, &1))
    |> Enum.each(&Yex.Map.delete(map, &1))
  end

  defp fetch(map, key) do
    case read(map, key) do
      {:ok, v} -> normalize(v)
      :error -> :missing
    end
  end

  # One entry. A value yjs can hold but the BEAM cannot (a double Infinity or
  # NaN, which JSON.parse makes of a huge literal) makes the NIF raise; it is
  # read as `:unreadable` so no read, checkpoint or bind crashes on it.
  #
  # The rescue is ArgumentError, not narrower: rustler reports the failed
  # float encode as a bare `badarg`, whose message ("argument error") names
  # no cause, so there is nothing stable to match on. Every one is logged
  # and counted (`[:engram, :notes, :canvas_unreadable]`), never silent.
  defp read(map, key) do
    Yex.Map.fetch(map, key)
  rescue
    ArgumentError ->
      :telemetry.execute([:engram, :notes, :canvas_unreadable], %{count: 1}, %{})

      # The key only (a node id or a top-level key name), never a value. The
      # note id rides the caller's Logger metadata where it set one.
      Logger.warning(
        "canvas entry unreadable on the BEAM key=#{inspect(key)}",
        Metadata.with_category(:warning, :sync, [])
      )

      {:ok, :unreadable}
  end

  # The whole map, entry by entry (see read/2); `Yex.Map.to_map/1` raises on
  # one such value.
  defp read_map(map) do
    map
    |> Yex.Map.keys()
    |> Enum.flat_map(fn k ->
      case read(map, k) do
        {:ok, v} -> [{k, v}]
        :error -> []
      end
    end)
    |> Map.new()
  end

  # Key-order-insensitive and number-kind-insensitive, as `canonicalJson`.
  defp same?(:missing, _), do: false
  # An entry the BEAM cannot read (read/2) is never overwritten, whatever
  # comes in: its projection is a stub (a node by id, a meta value as null),
  # so a client writing that projection back would wipe the real value on
  # every device. The devices' copy stays authoritative.
  defp same?(:unreadable, _), do: true
  defp same?(cur, new), do: cur === normalize(new)

  @doc """
  Pull -> project (port of `projectCanvas`): the `.canvas` file rebuilt from
  the maps, tab-indented, meta keys first, then nodes, then edges.

  A doc that still holds pre-codec JSON in its `content` Y.Text (a bad-shape
  room `heal_text_seeded/1` has not healed yet) projects the union the heal
  would produce: the maps, plus every element and meta key only the text has.
  Read-only, so a checkpoint or a read never drops the REST-written board.
  Text that is not a mergeable canvas is ignored, as the plugin ignores it.
  """
  @spec project(Yex.Doc.t()) :: String.t()
  def project(%Yex.Doc{} = doc), do: project_with(doc, legacy_text(doc))

  @doc "`project/1` of the maps alone, whatever the `content` text holds."
  @spec project_maps(Yex.Doc.t()) :: String.t()
  def project_maps(%Yex.Doc{} = doc), do: project_with(doc, @no_text)

  defp project_with(doc, legacy) do
    meta = Map.merge(legacy.meta, doc |> Yex.Doc.get_map(@meta) |> read_map())
    nodes = ordered_elements(doc, @nodes, @nodes_order, legacy.nodes)
    edges = ordered_elements(doc, @edges, @edges_order, legacy.edges)

    (Enum.map(Enum.sort(meta), fn {k, v} -> {k, ordered(v)} end) ++
       [{@nodes, nodes}, {@edges, edges}])
    |> Jason.OrderedObject.new()
    |> Engram.Json.encode!(pretty: [indent: "\t"])
  end

  # Order-array order, then map entries the array missed (sorted), each id once:
  # a merge can add to the map and the array separately, and a node must never
  # be dropped from disk. Then text-only elements (see project/1).
  defp ordered_elements(doc, map_name, order_name, legacy) do
    map = doc |> Yex.Doc.get_map(map_name) |> read_map()
    order = doc |> Yex.Doc.get_array(order_name) |> Yex.Array.to_list()
    ids = Enum.uniq(Enum.filter(order, &Map.has_key?(map, &1)) ++ Enum.sort(Map.keys(map)))
    extra = for {_id, el} <- missing(legacy, map), do: ordered(el)
    Enum.map(ids, &element(Map.fetch!(map, &1), &1)) ++ extra
  end

  # The elements of `elements` whose id `held` lacks, in first-seen order, the
  # last duplicate's value winning (as seed_into/2 leaves them).
  defp missing(elements, held) do
    last = Map.new(elements, &{&1["id"], &1})

    for %{"id" => id} <- elements,
        not Map.has_key?(held, id),
        uniq: true,
        do: {id, Map.fetch!(last, id)}
  end

  @doc """
  The `content` text of a canvas doc as far as it is part of the board: "" for
  one left from before a rename to a canvas (`CrdtBridge.converted_to/1`).
  """
  @spec board_text(Yex.Doc.t()) :: String.t()
  def board_text(%Yex.Doc{} = doc),
    do: if(CrdtBridge.converted_to(doc) == :canvas, do: "", else: CrdtBridge.body_of(doc))

  defp legacy_text(doc) do
    with json when json != "" <- board_text(doc),
         {:ok, parsed} <- parse(json) do
      parsed
    else
      _ -> @no_text
    end
  end

  @doc """
  True when the doc holds no board at all: no structure and no canvas JSON in
  its text (what `project/1` renders as the bare skeleton). A board emptied by
  its user is blank too; callers tell the two apart by whether state exists.
  """
  @spec blank?(Yex.Doc.t()) :: boolean()
  def blank?(%Yex.Doc{} = doc), do: empty?(doc) and legacy_text(doc) == @no_text

  @doc "True when the doc carries no canvas structure (port of `canvasIsEmpty`)."
  @spec empty?(Yex.Doc.t()) :: boolean()
  def empty?(%Yex.Doc{} = doc),
    do:
      Yex.Map.size(Yex.Doc.get_map(doc, @nodes)) == 0 and
        Yex.Map.size(Yex.Doc.get_map(doc, @edges)) == 0

  @doc """
  Heal a canvas doc whose JSON sits in the `content` Y.Text (written by the
  pre-codec REST/MCP path): add every node, edge and meta key the maps lack,
  append their ids to the order arrays, and clear the Y.Text, in ONE
  transaction. Never deletes or overwrites an element the maps already hold, so
  an edit a device made on the "empty" board unions with the server JSON.

  `:noop` when the text is empty or not the board's (`board_text/1`), `:unparseable` (doc untouched) when it is not
  a mergeable canvas. Idempotent: a healed doc has no text.
  """
  @spec heal_text_seeded(Yex.Doc.t()) :: :healed | :noop | :unparseable
  def heal_text_seeded(%Yex.Doc{} = doc) do
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())

    case board_text(doc) do
      "" ->
        :noop

      json ->
        case parse(json) do
          {:ok, parsed} ->
            Yex.Doc.transaction(doc, fn ->
              add_missing(doc, @nodes, @nodes_order, parsed.nodes)
              add_missing(doc, @edges, @edges_order, parsed.edges)
              meta = Yex.Doc.get_map(doc, @meta)

              Enum.each(parsed.meta, fn {k, v} ->
                if fetch(meta, k) == :missing, do: Yex.Map.set(meta, k, v)
              end)

              Yex.Text.delete(text, 0, Yex.Text.length(text))
            end)

            :healed

          :error ->
            :unparseable
        end
    end
  end

  defp add_missing(doc, map_name, order_name, elements) do
    map = Yex.Doc.get_map(doc, map_name)
    order = Yex.Doc.get_array(doc, order_name)
    held = Yex.Array.to_list(order)
    added = missing(elements, read_map(map))

    Enum.each(added, fn {id, el} -> Yex.Map.set(map, id, el) end)
    new_ids = for {id, _} <- added, id not in held, do: id
    if new_ids != [], do: Yex.Array.insert_list(order, length(held), new_ids)
  end

  # yrs hands every number back as a float: integral ones become integers so
  # they project (and compare) as JS prints them.
  # An integer JS would hold as a double: outside the safe range. Past the
  # double range JSON.parse gives Infinity, which yjs stores and
  # JSON.stringify writes as null, so it is null here (and never a raise).
  defp js_numbers(v) when is_integer(v) and abs(v) > @max_double, do: nil
  defp js_numbers(v) when is_integer(v) and abs(v) > @max_safe, do: v * 1.0
  defp js_numbers(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, js_numbers(x)} end)
  defp js_numbers(v) when is_list(v), do: Enum.map(v, &js_numbers/1)
  defp js_numbers(v), do: v

  # JS prints an integral double below 1e21 as an integer.
  defp normalize(v) when is_float(v) and v == trunc(v) and abs(v) < 1.0e21, do: trunc(v)
  defp normalize(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, normalize(x)} end)
  defp normalize(v) when is_list(v), do: Enum.map(v, &normalize/1)
  defp normalize(v), do: v

  # An element the BEAM cannot read (read/2) still shows on the board, by id;
  # its fields stay in the doc for the devices that can read them.
  defp element(:unreadable, id), do: ordered(%{"id" => id})
  defp element(v, _id), do: ordered(v)

  defp ordered(:unreadable), do: nil

  defp ordered(v) when is_map(v),
    do:
      v |> Enum.sort() |> Enum.map(fn {k, x} -> {k, ordered(x)} end) |> Jason.OrderedObject.new()

  defp ordered(v) when is_list(v), do: Enum.map(v, &ordered/1)
  defp ordered(v), do: normalize(v)
end
