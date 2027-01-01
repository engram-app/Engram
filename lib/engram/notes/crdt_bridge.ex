defmodule Engram.Notes.CrdtBridge do
  @moduledoc """
  Pure CRDT diff-bridge between engram's plaintext write path and a Yjs doc.

  Posture C, file-level: REST/MCP/channel writers send whole-document
  plaintext; this module applies it onto the canonical `Y.Text` as a minimal
  contiguous-span edit (common-prefix + common-suffix preserved), then encodes
  the v1 state. NEVER deletes-all-and-reinserts (that destroys CRDT history and
  defeats convergent merge). No DB and no crypto here — callers own those.

  All docs are created with `offset_kind: :utf16` so `Yex.Text.insert/delete`
  indices are UTF-16 code units — wire-compatible with Yjs JS clients
  (spec §12a contract 4). NEVER use the `y_ex` default (`:bytes`).
  """

  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Native
  alias Engram.Notes.CanvasCodec
  alias Engram.Notes.CrdtTransport
  alias Engram.Notes.Frontmatter
  alias Engram.Notes.LineEndings

  require Logger

  @text_name "content"
  @frontmatter_name "frontmatter"
  # Out-of-band store for degraded frontmatter keys' verbatim source spans,
  # keyed by frontmatter key. Kept separate from @frontmatter_name so a NORMAL
  # client-written value is never mis-read as a raw-passthrough marker on
  # projection (a real value shaped like the old in-band marker would otherwise
  # be dropped). emit/3 consults this map for verbatim re-render.
  @raw_frontmatter_name "frontmatter_raw"
  @order_name "frontmatter_order"
  # Which half of a retyped doc is the note's text (`convert_doc/4`). Its own
  # root, never `canvas_meta` (a client writes that into the file): clients
  # read shared types by name and ignore this one.
  @retyped_name "engram_retyped"
  @retyped_key "now"
  @doc_schema_version 2

  @doc "The shared Y.Text key holding note body content."
  @spec text_name() :: String.t()
  def text_name, do: @text_name

  @doc "The CRDT doc schema version. Bump on any incompatible doc-shape change."
  # Spec is the exact literal, not pos_integer(): the project's dialyzer flags
  # overspecs (contract_supertype) and this returns the compile-time constant.
  # Bump both @doc_schema_version and this spec together on a doc-shape change.
  @spec doc_schema_version() :: 2
  def doc_schema_version, do: @doc_schema_version

  @doc """
  Current frontmatter order list and JSON-encoded values map of a doc.

  Returns `{[], %{}}` for a fresh doc where neither the `@order_name` Y.Array
  nor the `@frontmatter_name` Y.Map have ever been written to. The order holds
  each key once (`Frontmatter.unique_order/1`).
  """
  @spec frontmatter_of(Yex.Doc.t()) :: {[String.t()], %{String.t() => String.t()}}
  def frontmatter_of(%Yex.Doc{} = doc) do
    order =
      doc |> Yex.Doc.get_array(@order_name) |> Yex.Array.to_list() |> Frontmatter.unique_order()

    values = doc |> Yex.Doc.get_map(@frontmatter_name) |> Yex.Map.to_map()
    {order, values}
  end

  @doc """
  Out-of-band raw-passthrough map of a doc: degraded frontmatter keys mapped to
  their verbatim source spans. Empty for a doc with no degraded keys.
  """
  @spec raw_frontmatter_of(Yex.Doc.t()) :: %{String.t() => String.t()}
  def raw_frontmatter_of(%Yex.Doc{} = doc) do
    doc |> Yex.Doc.get_map(@raw_frontmatter_name) |> Yex.Map.to_map()
  end

  @doc """
  Everything a doc holds of its note's properties, as
  `Frontmatter.parse_for_ingest/1` gives it: order, JSON values, raw spans.
  """
  @spec properties_of(Yex.Doc.t()) ::
          {[String.t()], %{String.t() => String.t()}, %{String.t() => String.t()}}
  def properties_of(%Yex.Doc{} = doc) do
    {order, values} = frontmatter_of(doc)
    {order, values, raw_frontmatter_of(doc)}
  end

  @doc """
  Sets the JSON value of each named property (`{key, json}`), in one
  transaction with `origin`. No other property, nor the order, is touched. A
  property is one value in the map, so that is the smallest write it has.
  """
  @spec put_properties(Yex.Doc.t(), String.t(), [{String.t(), String.t()}]) :: :ok
  def put_properties(%Yex.Doc{}, _origin, []), do: :ok

  def put_properties(%Yex.Doc{} = doc, origin, sets) do
    map = Yex.Doc.get_map(doc, @frontmatter_name)

    Yex.Doc.transaction(doc, origin, fn ->
      Enum.each(sets, fn {k, v} -> Yex.Map.set(map, k, v) end)
    end)

    :ok
  end

  @doc """
  A fresh Y.Doc with the UTF-16 offset kind. The SINGLE source of truth for
  doc creation in the backend CRDT path — `SharedDoc` (Task 6) passes the same
  `offset_kind: :utf16` via its `:doc_option` launch param, so every doc that
  ever holds note content agrees on the offset unit with JS clients.
  """
  @spec new_doc() :: Yex.Doc.t()
  def new_doc, do: Yex.Doc.with_options(doc_options())

  @doc """
  Options for every doc that holds note or index content: `new_doc/0` and
  the `:doc_option` of the note and index rooms. Call it once per doc; each
  call draws a fresh client id. UTF-16 offsets are wire-compatible with the
  Yjs JS clients; the y_ex default (`:bytes`) is not.

  The client id is random and 32-bit. Each doc needs its own so CRDT
  conflict resolution can tell concurrent edits apart when two divergent docs
  merge. y_ex's default (`nil`) draws a 53-bit id since yrs 0.28, a width
  our Yjs 13.6 peers (plugin, web) never write themselves, and 0 is taken
  literally (every doc would share it).
  """
  @spec doc_options() :: Yex.Doc.Options.t()
  def doc_options, do: doc_options(:rand.uniform(0xFFFF_FFFF))

  defp doc_options(client_id) do
    %Yex.Doc.Options{
      client_id: client_id,
      offset_kind: :utf16,
      # The Rust NIF success typing infers collection_id: binary() (not nil).
      # Pass "" so the struct literal matches the NIF's inferred argument type
      # and dialyzer doesn't cascade no_return through doc_from_state.
      collection_id: ""
    }
  end

  @doc """
  The Yjs client id every server-side write of note `note_id` mints its ops
  under: one per note, the same on every node and across restarts.

  A random id per write (`new_doc/0`) left one state-vector entry, struct
  section and delete-set entry per text-changing save, about 25-29 bytes
  that GC can never reclaim ("client-id accretion",
  docs/context/crdt-bloat-measurement-traps.md). Same scheme as the vault
  index's server doc (#2306), under its own hash tag.

  Reusing an id is safe only while every doc that mints under it continues
  the id's LATEST clock. `doc_from_state/2` gives the id only to a doc loaded
  from stored state, `merge_plaintext_relative_to_snapshot/4` checks the tail
  before it mints, and `guard_server_clock/3` refuses a persist that moves
  the clock back.
  """
  @spec server_client_id(lineage()) :: non_neg_integer()
  def server_client_id(note_id) when is_binary(note_id),
    do: stable_client_id(:crdt_note_server, note_id)

  # Generation 0 is the id above, so every lineage written before
  # generations existed keeps its id. A compacted lineage (generation g > 0,
  # `Engram.Notes.CrdtCompaction`) gets its own: reusing the generation-0 id
  # at clock 0 would mint ops with the same (client, clock) as ops devices
  # on the old lineage hold, so a fence failure would drop new ops as
  # duplicates in silence. A distinct id makes it a visible doubling.
  def server_client_id({note_id, 0}) when is_binary(note_id), do: server_client_id(note_id)

  def server_client_id({note_id, gen}) when is_binary(note_id) and is_integer(gen) and gen > 0,
    do: stable_client_id(:crdt_note_server, {note_id, gen})

  @doc """
  The one derivation of a stable server-side Yjs client id: `tag` names the
  doc family (`:crdt_note_server` per note, `:crdt_index_server` per vault
  index), `key` the doc: an id, or `{note_id, generation}` for a compacted
  lineage (`server_client_id/1`). The same on every node and across
  restarts; a full 32-bit range, as Yjs client ids are.
  """
  @spec stable_client_id(atom(), String.t() | {String.t(), pos_integer()}) :: non_neg_integer()
  def stable_client_id(tag, key) when is_atom(tag) and (is_binary(key) or is_tuple(key)),
    do: :erlang.phash2({tag, key}, 4_294_967_296)

  @typedoc """
  Which server id a write mints under: a note id (generation 0), or
  `{note_id, generation}` (`lineage/1` of the row the write loaded).
  """
  @type lineage :: String.t() | {String.t(), non_neg_integer()}

  @doc "The lineage key of a loaded note row: its id and `crdt_generation`."
  @spec lineage(map()) :: lineage()
  def lineage(%{id: id, crdt_generation: gen}) when is_integer(gen), do: {id, gen}
  def lineage(%{id: id}), do: {id, 0}

  defp lineage_note_id({note_id, _gen}), do: note_id
  defp lineage_note_id(note_id), do: note_id

  @doc "A fresh Y.Doc that mints under `server_client_id(lineage)`."
  @spec server_doc(lineage()) :: Yex.Doc.t()
  def server_doc(lineage), do: Yex.Doc.with_options(doc_options(server_client_id(lineage)))

  # The client id `Engram.Notes.CanvasHeal` repairs a board under, for every
  # note, and nothing else mints under. Not the note's server id: a server write that lands before the seed
  # is saved starts that id at clock 0 too, and devices holding the seed would
  # drop the write as ops they already have. Fixed, so a seed repeated after a
  # crash is the same ops and merges as a no-op. The lowest id yjs peers can
  # hold (0 is `doc_options/0`'s special case), because the higher id wins
  # concurrent sets of one map key: any edit beats the seed.
  @seed_client_id 1

  # How many ids above it `yielding_doc/0` draws from: enough that two rewrites
  # of one board at once do not share one, few enough to rank below a device.
  @yielding_ids 0xFFFFF

  @doc """
  A copy of `doc` that mints under the seed client id: what a repair writes
  into, so any concurrent device edit of the same key wins over it. It holds
  every op of `doc`, so the id's clock goes on where `doc` has it. From clock 0
  a peer that already holds ops of that id would drop the new ones as known.
  `adopt/2` brings the ops back.
  """
  @spec seed_doc(Yex.Doc.t()) :: {:ok, Yex.Doc.t()} | {:error, term()}
  def seed_doc(%Yex.Doc{} = doc) do
    with {:ok, state} <- Yex.encode_state_as_update(doc),
         do: apply_state(Yex.Doc.with_options(doc_options(@seed_client_id)), state)
  end

  @doc """
  A fresh Y.Doc whose map writes lose to any other writer's at the same moment:
  a random id far below the 32-bit ids devices draw, and never the seed's. Two
  writers of one Y.Map key keep the value of the higher id, so a mechanical
  write to a canvas card or a property (the rename rewrite) gives way to a
  person's.
  """
  @spec yielding_doc() :: Yex.Doc.t()
  def yielding_doc,
    do: Yex.Doc.with_options(doc_options(@seed_client_id + :rand.uniform(@yielding_ids)))

  @doc "Applies to `doc`, as one update, what its `seed_doc/1` copy was given since."
  @spec adopt(Yex.Doc.t(), Yex.Doc.t()) :: :ok | {:error, term()}
  def adopt(%Yex.Doc{} = doc, %Yex.Doc{} = copy) do
    with {:ok, sv} <- Yex.encode_state_vector(doc),
         {:ok, update} <- Yex.encode_state_as_update(copy, sv),
         do: Yex.apply_update(doc, update)
  end

  @doc """
  Whether `doc` holds ops minted under the seed client id, deleted ones
  included, that the stored `row_state` lacks: a repair not stored yet. Never
  "at any time": a board repaired long ago is a board like any other. False
  for a `row_state` that cannot be read.
  """
  @spec seeded_since?(Yex.Doc.t(), binary() | nil) :: boolean()
  def seeded_since?(%Yex.Doc{} = doc, row_state) do
    case clock_of(doc, @seed_client_id) do
      0 -> false
      clock -> match?({:ok, stored} when stored < clock, state_clock(row_state, @seed_client_id))
    end
  end

  @doc """
  A fresh Y.Doc, with `state` (a v1 update binary) applied when present. Its
  client id is random: use it for docs that read, fold or answer, and for
  writes that start a lineage.
  """
  @spec doc_from_state(binary() | nil) :: {:ok, Yex.Doc.t()} | {:error, term()}
  def doc_from_state(nil), do: {:ok, new_doc()}
  def doc_from_state(state) when is_binary(state), do: apply_state(new_doc(), state)

  @doc """
  The doc a server write of note `note_id` mints into: `state` (the note's
  STORED snapshot) applied to `server_doc(note_id)`, so the write continues
  the server id's stored clock instead of adding a client id.

  `nil` (no stored state: a new note, a legacy row, a row whose state was
  stripped or repaired away) gets a random id. With nothing stored, the
  server cannot know the id's last clock, and a device may still hold ops a
  reset lineage minted under it; restarting at clock 0 there would mint ops
  those devices take for ones they already have and drop. One random id per
  lineage costs one client, once.
  """
  @spec doc_from_state(binary() | nil, lineage()) :: {:ok, Yex.Doc.t()} | {:error, term()}
  def doc_from_state(nil, _lineage), do: {:ok, new_doc()}

  def doc_from_state(state, lineage) when is_binary(state),
    do: apply_state(server_doc(lineage), state)

  defp apply_state(doc, state) do
    case Yex.apply_update(doc, state) do
      :ok -> {:ok, doc}
      {:error, reason} -> {:error, {:apply_update_failed, reason}}
    end
  end

  @doc """
  The clock `doc` holds for `client_id`: how many of its ops it has seen (0
  when none). Decoded by y_ex's Rust state-vector reader, O(clients).
  """
  @spec clock_of(Yex.Doc.t(), non_neg_integer()) :: non_neg_integer()
  def clock_of(%Yex.Doc{} = doc, client_id),
    do: sv_clock(Yex.encode_state_vector!(doc), client_id)

  defp sv_clock(sv, client_id) do
    case Yex.decode_state_vector(sv) do
      {:ok, clocks} -> Map.get(clocks, client_id, 0)
      {:error, _} -> 0
    end
  end

  @doc """
  The clock a stored v1 `state` holds for `lineage`'s server id (0 for
  `nil`), read from the update's state vector without integrating it into a
  doc: a fraction of `doc_from_state/2`'s cost on a many-client state. An
  unreadable state is an error, as it is for `doc_from_state/2`.
  """
  @spec state_server_clock(binary() | nil, lineage()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def state_server_clock(state, lineage), do: state_clock(state, server_client_id(lineage))

  defp state_clock(nil, _client_id), do: {:ok, 0}

  defp state_clock(state, client_id) when is_binary(state) do
    with {:ok, sv} <- Yex.encode_state_vector_from_update(state),
         {:ok, clocks} <- Yex.decode_state_vector(sv) do
      {:ok, Map.get(clocks, client_id, 0)}
    else
      {:error, reason} -> {:error, {:apply_update_failed, reason}}
    end
  end

  @doc "The clock `doc` holds for note `note_id`'s server id (0 for `nil`)."
  @spec server_clock(Yex.Doc.t() | nil, lineage()) :: non_neg_integer()
  def server_clock(nil, _note_id), do: 0
  def server_clock(%Yex.Doc{} = doc, note_id), do: clock_of(doc, server_client_id(note_id))

  @doc """
  The persist guard for a server write of note `note_id`: `new_doc`, about to
  be stored, must hold at least `stored_clock`, the server id's clock in the
  state it replaces (`server_clock/2` of the stored snapshot). A state behind
  it would let the next write mint ops under ids devices already hold, which
  they drop as duplicates: a silent lost edit. Refused as
  `{:error, {:server_clock_regressed, stored, new}}`, logged at error and
  counted on `[:engram, :crdt, :server_clock]` (`outcome: :regressed`).
  """
  @spec guard_server_clock(lineage(), non_neg_integer(), Yex.Doc.t()) ::
          :ok | {:error, {:server_clock_regressed, non_neg_integer(), non_neg_integer()}}
  def guard_server_clock(_note_id, 0, %Yex.Doc{}), do: :ok

  def guard_server_clock(note_id, stored_clock, %Yex.Doc{} = new_doc) do
    case server_clock(new_doc, note_id) do
      new when new >= stored_clock ->
        :ok

      new ->
        :telemetry.execute([:engram, :crdt, :server_clock], %{count: 1}, %{outcome: :regressed})

        Logger.error(
          "crdt server write refused: server client clock would go back " <>
            "stored=#{stored_clock} new=#{new}",
          Metadata.with_category(:error, :sync, note_id: lineage_note_id(note_id))
        )

        {:error, {:server_clock_regressed, stored_clock, new}}
    end
  end

  @doc """
  Whether a note at `path` holds a MARKDOWN doc, whose text projects to and
  from `notes.content`. A CRDT room only ever holds a markdown (`.md`) doc or
  a structural doc (`.canvas`), and only markdown is content.
  """
  @spec markdown_path?(term()) :: boolean()
  def markdown_path?(path), do: is_binary(path) and String.ends_with?(path, ".md")

  @doc """
  The doc shape a note at `path` holds, as the plugin's `docKindFor` decides
  it: `:canvas`, the structural maps of `Engram.Notes.CanvasCodec`, or
  `:text`, the `content` Y.Text plus the frontmatter maps (markdown, and
  every other text type, byte-exact).
  """
  @spec shape(term()) :: :canvas | :text
  def shape(path),
    do: if(is_binary(path) and String.ends_with?(path, ".canvas"), do: :canvas, else: :text)

  @doc """
  Whether a note at `path` holds a doc whose projection IS its content
  (`notes.content`, reads, search, embeddings): markdown and canvas. The one
  "project this doc" gate of the read path and the checkpoint.
  """
  @spec projectable?(term()) :: boolean()
  def projectable?(path), do: markdown_path?(path) or shape(path) == :canvas

  @doc """
  The merge options for a note at `path`, the ONE place a write picks its
  ingest: the doc's shape (a canvas goes into the codec's maps, never the
  Y.Text; F4, docs/context/rest-canvas-empty-on-device.md) and, for
  markdown, the LF view.
  """
  @spec merge_opts(term()) :: keyword()
  def merge_opts(path), do: [lf_view: markdown_path?(path), shape: shape(path)]

  @doc "`merge_opts/1` for a known note, whose HMAC a refused ingest logs."
  @spec merge_opts(term(), String.t()) :: keyword()
  def merge_opts(path, note_id), do: [log_id: note_id] ++ merge_opts(path)

  @doc """
  Ingest whole-file `text` into `doc` by `path`'s shape (`merge_opts/1`),
  the way every merge does. Text that is not a canvas leaves a canvas doc
  untouched.
  """
  @spec ingest_for(Yex.Doc.t(), String.t(), term()) :: :ok
  def ingest_for(%Yex.Doc{} = doc, text, path) when is_binary(text) do
    {:ok, _} = ingest(doc, text, merge_opts(path))
    :ok
  end

  @doc "A doc's content for a note at `path`, by its shape (`shape/1`)."
  @spec project(Yex.Doc.t(), term()) :: String.t()
  def project(%Yex.Doc{} = doc, path), do: project_shape(doc, shape(path))

  defp project_shape(doc, :canvas), do: CanvasCodec.project(doc)
  defp project_shape(doc, :text), do: project_doc(doc)

  @doc """
  Whether `doc` holds nothing for `path`'s shape: no body (frontmatter alone
  counts as nothing, as the merge's ancestor check always has), or for a
  canvas no board (`CanvasCodec.blank?/1`).
  """
  @spec blank?(Yex.Doc.t(), term()) :: boolean()
  def blank?(%Yex.Doc{} = doc, path) do
    case shape(path) do
      :canvas -> CanvasCodec.blank?(doc)
      :text -> body_of(doc) == ""
    end
  end

  @doc "Rebuild full note plaintext from the doc's frontmatter + body."
  @spec project_doc(Yex.Doc.t()) :: String.t()
  def project_doc(%Yex.Doc{} = doc) do
    {order, values} = frontmatter_of(doc)
    Frontmatter.project(order, values, body_of(doc), raw_frontmatter_of(doc))
  end

  @doc "Full projected note plaintext (frontmatter + body)."
  @spec text_of(Yex.Doc.t()) :: String.t()
  def text_of(%Yex.Doc{} = doc), do: project_doc(doc)

  @doc """
  Whether applying `update` (a Yjs v1 update) keeps the doc within
  `Engram.Notes.max_note_bytes/0`, decided BEFORE the apply because an
  applied update cannot be taken back. Units are UTF-16 (body length is
  O(1) in yrs, plus the frontmatter maps), so an all-ASCII note stops at
  10 MB and a CJK one at up to 30 MB of UTF-8: this bounds growth, it does
  not mirror the byte cap exactly.

  An update stores inserted text verbatim, so it adds at most its own size:
  when the doc plus that still fits, no more work. Otherwise (a note within
  one update of the cap) the update is applied to a copy and the real
  length checked, so a large replace that shrinks the note still lands.
  An update the copy cannot apply is let through for the real apply to
  refuse as it always has.
  """
  @spec fits?(Yex.Doc.t(), binary()) :: boolean()
  def fits?(%Yex.Doc{} = doc, update) when is_binary(update) do
    cap = Engram.Notes.max_note_bytes()
    units(doc) + byte_size(update) <= cap or applied_fits?(doc, update, cap)
  end

  defp applied_fits?(doc, update, cap) do
    with {:ok, state} <- Yex.encode_state_as_update(doc),
         {:ok, copy} <- doc_from_state(state),
         :ok <- Yex.apply_update(copy, update) do
      units(copy) <= cap
    else
      _ -> true
    end
  end

  defp units(doc) do
    Yex.Text.length(Yex.Doc.get_text(doc, @text_name)) +
      :erlang.external_size(frontmatter_of(doc)) +
      :erlang.external_size(raw_frontmatter_of(doc))
  end

  @doc "Body-only plaintext (the content Y.Text, no frontmatter)."
  @spec body_of(Yex.Doc.t()) :: String.t()
  def body_of(%Yex.Doc{} = doc) do
    doc |> Yex.Doc.get_text(@text_name) |> Yex.Text.to_string()
  end

  @doc """
  Runs `apply`, which applies one update to `doc`, and returns what that did to
  the body: a Yjs text delta (`%{retain: n}`, `%{delete: n}`, `%{insert: text}`,
  in UTF-16 units), `[]` when it left the body alone.
  """
  @spec body_delta(Yex.Doc.t(), (-> :ok | {:error, term()})) ::
          {:ok, Yex.Text.delta()} | {:error, term()}
  def body_delta(%Yex.Doc{} = doc, apply) do
    ref = doc |> Yex.Doc.get_text(@text_name) |> Yex.SharedType.observe()

    try do
      with :ok <- apply.() do
        receive do
          {:observe_event, ^ref, %Yex.TextEvent{delta: delta}, _origin, _meta} -> {:ok, delta}
        after
          # The event is in the mailbox once the transaction returns.
          0 -> {:ok, []}
        end
      end
    after
      Yex.SharedType.unobserve(ref)
    end
  end

  defp apply_updates(doc, updates) do
    Yex.Doc.transaction(doc, fn ->
      Enum.reduce_while(updates, :ok, fn update, :ok ->
        case Yex.apply_update(doc, update) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end)
  end

  @doc """
  Load `state` into a fresh doc, converge its content to `incoming` via a
  minimal edit, and return the re-encoded v1 state plus the resulting text.

  This is a thin wrapper around `merge_plaintext_into_doc/2` for callers that
  hold a raw state binary (or nil for a fresh doc). Use `merge_plaintext_into_doc/2`
  directly when you already hold a doc (e.g. after replaying the tail-log).
  `opts` as for `ingest_plaintext/3`, plus `note_id:` for a write that will
  be STORED as that note's state: it mints under the note's server id
  (`doc_from_state/2`). Without it the doc's id is random (a scratch merge).
  """
  @spec merge_plaintext(binary() | nil, String.t(), keyword()) ::
          {:ok, %{state: binary(), text: String.t(), doc: Yex.Doc.t()}} | {:error, term()}
  def merge_plaintext(state, incoming, opts \\ []) when is_binary(incoming) do
    {note_id, opts} = Keyword.pop(opts, :note_id)
    built = if note_id, do: doc_from_state(state, note_id), else: doc_from_state(state)

    with {:ok, doc} <- built do
      merge_plaintext_into_doc(doc, incoming, opts)
    end
  end

  @doc """
  Converge an existing doc's content to `incoming` via a minimal edit and
  return the re-encoded v1 state plus the resulting text.

  Mirrors the behavior of `merge_plaintext/2` (ingest) but starts
  from a doc that is already constructed (e.g. after applying a snapshot and
  replaying the tail-log). Callers are responsible for having called
  `normalize_doc/1` on legacy docs before invoking this function when
  appropriate (matching the `bind/3` path in `CrdtPersistence`).

  This is a two-way diff: it diffs `incoming` against `doc`'s current text.
  For a convergent three-way merge where `doc` was built from a snapshot plus
  a replayed update-log tail, use `merge_plaintext_relative_to_snapshot/3`
  instead — that preserves both the tail edits and the incoming edits as
  concurrent CRDT operations on the shared ancestor. `opts` as for
  `ingest_plaintext/3`.
  """
  @spec merge_plaintext_into_doc(Yex.Doc.t(), String.t(), keyword()) ::
          {:ok, %{state: binary(), text: String.t(), doc: Yex.Doc.t()}} | {:error, term()}
  def merge_plaintext_into_doc(%Yex.Doc{} = doc, incoming, opts \\ [])
      when is_binary(incoming) do
    with {:ok, ingested} <- ingest(doc, incoming, opts),
         {:ok, encoded} <- Yex.encode_state_as_update(doc) do
      {:ok, %{state: encoded, text: merged_text(ingested, doc, incoming, opts), doc: doc}}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Puts `incoming`, the note's whole text, into `doc` (snapshot plus tail) in
  the shape `opts` name (`merge_opts/1`), for a note renamed from the other
  shape, `from`: a canvas to a text file or back (#3492). Returns what
  `merge_plaintext_into_doc/3` does.

  The half of the old shape is left as it is: a plugin that still shows the
  note under its old type would write an emptied half over the file. So a doc
  can hold two texts, and a mark says which one is the note's
  (`converted_to/1`), with `hash` of its text at this moment.

  That hash is what makes a rename back safe. If the half being left still says
  what it said when it was made from the other half, nobody edited it, and the
  other half is taken as it stands: with an edit a device made to it offline,
  which `incoming` lacks and a reconcile would delete. The hash is left out
  when the two halves did not agree (a text only the stored body held).

  The mark also holds the hash of the half that was left. A client that still
  has the old type goes on writing there; when that half has moved and is about
  to be written over, its text comes back as `unseen`, for the caller to keep.

  Text that is no canvas stays out of the maps (`:opaque`, the stored body is
  its only copy). A board the maps still hold from before is older than that
  text and would be read in its place, so it goes.
  """
  @spec convert_doc(Yex.Doc.t(), String.t(), :canvas | :text, keyword()) ::
          {:ok, %{state: binary(), text: String.t(), doc: Yex.Doc.t(), unseen: String.t() | nil}}
          | {:error, term()}
  def convert_doc(%Yex.Doc{} = doc, incoming, from, opts) when is_binary(incoming) do
    {hash, opts} = Keyword.pop!(opts, :hash)
    to = Keyword.fetch!(opts, :shape)
    # A board only the text holds goes to the maps: the text is written over below.
    _ = if from == :canvas, do: CanvasCodec.heal_text_seeded(doc)
    leaving = project_shape(doc, from)
    # The half alone: the text of a `.md` is no part of the board beside it.
    other = if to == :canvas, do: CanvasCodec.project_maps(doc), else: project_doc(doc)
    {mark_shape, mark} = retyped(doc)

    {text, unseen} =
      if {mark_shape, mark["hash"]} == {from, hash.(incoming)} do
        {other, nil}
      else
        unseen = if unseen?(doc, to, other, incoming, mark["left"], hash), do: other
        {ingest_converted(doc, incoming, opts), unseen}
      end

    mark = %{
      "shape" => Atom.to_string(to),
      "hash" => if(leaving == incoming, do: hash.(text)),
      "left" => hash.(leaving)
    }

    :ok = doc |> Yex.Doc.get_map(@retyped_name) |> Yex.Map.set(@retyped_key, mark)

    with {:ok, encoded} <- Yex.encode_state_as_update(doc),
         do: {:ok, %{state: encoded, text: text, doc: doc, unseen: unseen}}
  end

  # Did the half to write over change since the last conversion left it? One left
  # by a rename from before the mark: does it hold anything `incoming` differs from?
  defp unseen?(_doc, _to, other, _incoming, left, hash) when is_binary(left),
    do: hash.(other) != left

  defp unseen?(doc, :canvas, other, incoming, _left, _hash),
    do: not CanvasCodec.empty?(doc) and other != incoming

  defp unseen?(_doc, :text, other, incoming, _left, _hash), do: other not in ["", incoming]

  defp ingest_converted(doc, incoming, opts) do
    {:ok, ingested} = ingest(doc, incoming, opts)
    if ingested == :opaque, do: :ok = CanvasCodec.seed_into(doc, "{}")
    merged_text(ingested, doc, incoming, opts)
  end

  @doc """
  The shape the last `convert_doc/4` gave `doc`, nil for a doc never converted.
  `:canvas`: the text it holds is from before and is not part of the board.
  """
  @spec converted_to(Yex.Doc.t()) :: :canvas | :text | nil
  def converted_to(%Yex.Doc{} = doc), do: doc |> retyped() |> elem(0)

  defp retyped(doc) do
    case doc |> Yex.Doc.get_map(@retyped_name) |> Yex.Map.fetch(@retyped_key) do
      {:ok, %{"shape" => "canvas"} = mark} -> {:canvas, mark}
      {:ok, %{"shape" => "text"} = mark} -> {:text, mark}
      _ -> {nil, %{}}
    end
  end

  @doc """
  Three-way convergent merge: compute the incoming change relative to
  `snapshot_doc` (the shared ancestor), then apply it to `tail_doc` (snapshot
  + replayed update-log tail) as a concurrent Yjs operation.

  This preserves both the tail edits AND the incoming edits when they modify
  non-overlapping regions, exactly as Yjs merges concurrent inserts from
  different clients. The result is re-encoded as a v1 state.

  `snapshot_doc` is mutated (the incoming diff is applied to it to capture the
  update binary). Pass a fresh doc built from the snapshot binary — do not
  reuse a doc after calling this function.

  `tail_doc` is mutated (the incoming update is applied). Pass a doc built
  from the snapshot binary with the tail already replayed. `opts` as for
  `ingest_plaintext/3`: with `lf_view: true` the captured ops never touch a CR
  in the snapshot, so a room heal already in the tail is never repeated.

  `snapshot_doc` mints the change under its own client id (the note's server
  id, `doc_from_state/2`), starting at the clock the SNAPSHOT holds for it.
  Ops under that id that only the tail holds would sit at those same clocks,
  and `tail_doc` would drop the new ones as duplicates: the incoming edit
  lost. Nothing should append server-id ops to the tail alone, but when the
  tail is ahead anyway the change is minted under a fresh random id instead,
  and `[:engram, :crdt, :server_clock]` counts it (`outcome: :behind_tail`).

  `opts[:seen]`: tail updates `incoming` may already hold. It is called with the
  stored and the incoming body and returns the ones it does hold
  (`Engram.Notes.SeenEdits`).
  The body is then diffed against the snapshot WITH those, or their text would
  go in a second time. Properties are always taken against the snapshot: a key
  set twice is still one key.
  """
  @spec merge_plaintext_relative_to_snapshot(Yex.Doc.t(), Yex.Doc.t(), String.t(), keyword()) ::
          {:ok, %{state: binary(), text: String.t(), doc: Yex.Doc.t()}} | {:error, term()}
  def merge_plaintext_relative_to_snapshot(
        %Yex.Doc{} = snapshot_doc,
        %Yex.Doc{} = tail_doc,
        incoming,
        opts \\ []
      )
      when is_binary(incoming) do
    # Capture the snapshot's current state vector BEFORE applying the diff.
    # encode_state_as_update/2 then returns only the delta introduced by the
    # diff — i.e. the minimal Yjs operations that carry the incoming change.
    # A random client_id (a fresh lineage, or the fallback below) can still
    # collide with a tail-only one by an n/2^32 birthday chance: Yjs-inherent
    # and accepted as negligible.
    with {:ok, minter} <- minter(snapshot_doc, tail_doc) do
      sv_before = Yex.encode_state_vector!(minter)

      with {:ok, ingested} <- ingest(minter, incoming, opts),
           {:ok, incoming_update} <- Yex.encode_state_as_update(minter, sv_before),
           :ok <- Yex.apply_update(tail_doc, incoming_update),
           {:ok, encoded} <- Yex.encode_state_as_update(tail_doc) do
        {:ok,
         %{state: encoded, text: merged_text(ingested, tail_doc, incoming, opts), doc: tail_doc}}
      else
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # The doc the three-way change is minted in: `snapshot_doc`, unless the tail
  # holds ops under its client id past the snapshot's clock (see the @doc).
  defp minter(snapshot_doc, tail_doc) do
    id = Yex.Doc.client_id(snapshot_doc)
    snapshot_clock = clock_of(snapshot_doc, id)
    tail_clock = clock_of(tail_doc, id)

    if tail_clock <= snapshot_clock do
      {:ok, snapshot_doc}
    else
      :telemetry.execute([:engram, :crdt, :server_clock], %{count: 1}, %{outcome: :behind_tail})

      Logger.warning(
        "crdt server write: tail ahead of snapshot for the minting client id, " <>
          "minting under a fresh id snapshot_clock=#{snapshot_clock} tail_clock=#{tail_clock}",
        Metadata.with_category(:warning, :sync)
      )

      with {:ok, state} <- Yex.encode_state_as_update(snapshot_doc), do: doc_from_state(state)
    end
  end

  @doc """
  Apply `incoming` onto `text` as a single minimal insert/delete around the
  longest common prefix + suffix. No-op when already equal.

  Offsets are **UTF-16 code units** (the doc is `offset_kind: :utf16`), so an
  astral codepoint (emoji, U+10000+) contributes 2 to every index and the diff
  never slices through a surrogate pair. The span comes from
  `Engram.Native.text_diff/2`.

  `lf_view: true` (markdown, `incoming` already LF): when the body still holds
  CRs, the diff runs against its LF view and maps back to raw offsets, so no
  op lands on a CR already in the doc. Only the room removes those
  (`normalize_doc/1`, `heal_line_endings/1`): a lone `\\r` heal is a delete
  plus an insert, and two actors healing the same one leave two line breaks.
  """
  @spec diff_into_text(Yex.Text.t(), String.t(), keyword()) :: :ok
  def diff_into_text(%Yex.Text{} = text, incoming, opts \\ []) when is_binary(incoming) do
    current = Yex.Text.to_string(text)

    if Keyword.get(opts, :lf_view, false) and String.contains?(current, "\r") and
         not String.contains?(incoming, "\r") do
      diff_against_lf_view(text, current, incoming)
    else
      if current != incoming do
        {prefix_u16, delete_u16, start, len} = Native.text_diff(current, incoming)
        if delete_u16 > 0, do: Yex.Text.delete(text, prefix_u16, delete_u16)
        if len > 0, do: Yex.Text.insert(text, prefix_u16, binary_part(incoming, start, len))
      end
    end

    :ok
  end

  # The view is `LineEndings.to_lf(raw)`: a `\r\n` is one `\n` there (the raw
  # `\r` dropped), a lone `\r` is a `\n` at the same offset. So a view offset
  # `v` sits `count(CRLF whose view newline is before v)` units earlier than
  # its raw offset. A view newline that came from a CRLF maps to its `\r`, so
  # an edit next to it never lands between the `\r` and the `\n`, and a
  # deletion that covers it takes both.
  defp diff_against_lf_view(text, raw, incoming) do
    view = LineEndings.to_lf(raw)

    if view != incoming do
      {prefix_u16, delete_u16, start, len} = Native.text_diff(view, incoming)
      crlf = :binary.matches(raw, "\r\n") |> Enum.map(&elem(&1, 0))

      view_newlines =
        raw |> Native.utf16_offsets(crlf) |> Enum.with_index(fn cr_u16, i -> cr_u16 - i end)

      to_raw = fn v -> v + Enum.count(view_newlines, &(&1 < v)) end
      from = to_raw.(prefix_u16)
      until = to_raw.(prefix_u16 + delete_u16)
      if until > from, do: Yex.Text.delete(text, from, until - from)
      if len > 0, do: Yex.Text.insert(text, from, binary_part(incoming, start, len))
    end
  end

  # The ONE ingest every merge runs, by the doc's shape (`opts[:shape]`,
  # `shape/1`; default `:text`). A canvas goes into the maps through the
  # codec, as the plugin's save does. Text that is not a mergeable canvas
  # leaves the doc untouched, as `seedCanvasInto` does (`:opaque`): the row
  # keeps those bytes (the plugin's REST fallback), and the board in the doc
  # is never replaced by them.
  defp ingest(doc, incoming, opts) do
    case Keyword.get(opts, :shape, :text) do
      :canvas ->
        if not String.valid?(incoming),
          do: raise(ArgumentError, "ingest: plaintext is not valid UTF-8")

        if CanvasCodec.seed_into(doc, incoming) == :ok, do: {:ok, :merged}, else: {:ok, :opaque}

      :text ->
        with :ok <- ingest_plaintext(doc, incoming, opts), do: {:ok, :merged}
    end
  end

  defp merged_text(:opaque, _doc, incoming, _opts), do: incoming

  defp merged_text(:merged, doc, _incoming, opts),
    do: project_shape(doc, Keyword.get(opts, :shape, :text))

  @doc """
  Ingest full note plaintext into the doc's frontmatter Y.Map + order Y.Array and
  body Y.Text. Only changed map keys are written. Malformed frontmatter falls
  back to treating the entire text as body.

  Raises `ArgumentError` on invalid UTF-8 before any mutation. Checked up
  front because the frontmatter map is written before the body diff, which
  would otherwise raise with the map half-applied. `String.valid?/1` costs
  about 6 ms on a 1.2 MB note (min of 5), small next to the ingest itself.

  `opts`: `served:` answers, for the doc's own text, the text reads serve for
  the note when that is another one (`Engram.Notes.DriftedBody.served/3`):
  properties `plaintext` holds exactly as served keep the doc's value.
  `lf_view: true` for a markdown doc whose caller converted `plaintext` to LF
  (see `diff_into_text/3`); the default diffs raw, which a
  canvas or base doc needs to land byte-exact.
  """
  @spec ingest_plaintext(Yex.Doc.t(), String.t(), keyword()) :: :ok
  def ingest_plaintext(%Yex.Doc{} = doc, plaintext, opts \\ []) when is_binary(plaintext) do
    if not String.valid?(plaintext) do
      raise ArgumentError, "ingest_plaintext: plaintext is not valid UTF-8"
    end

    {fm_block, body} = Frontmatter.split(plaintext)
    fm_block = fm_block && keep_unchanged(doc, fm_block, opts)

    {order, values, raws, body} =
      case fm_block && parse_block(fm_block, opts) do
        # Degraded keys are stored out of band (raws) so emit re-renders them
        # verbatim (nothing lost). :error means no frontmatter, malformed, or a
        # degraded key whose raw span can't be captured losslessly -> keep the
        # whole text as body, which is also lossless.
        {:ok, order, values, raws} -> {order, values, raws, body}
        _ -> {[], %{}, %{}, plaintext}
      end

    apply_frontmatter(doc, order, values, raws)
    if seen = opts[:seen], do: :ok = apply_updates(doc, seen.(body_of(doc), body))
    :ok = diff_into_text(Yex.Doc.get_text(doc, @text_name), body, opts)
    :ok
  end

  # A client writes a whole note back in the spelling it was served, which on
  # an old note is not the state's. What it left alone keeps the state's value.
  # Asked only when the block is not already what the doc projects.
  defp keep_unchanged(doc, block, opts) do
    with served when is_function(served, 1) <- opts[:served],
         {[_ | _] = order, values} <- frontmatter_of(doc),
         held = Frontmatter.emit(order, values, raw_frontmatter_of(doc)),
         true <- held != block,
         text when is_binary(text) <- served.(project_doc(doc)),
         {served_block, _body} when is_binary(served_block) <- Frontmatter.split(text) do
      Frontmatter.keep_unchanged(block, served_block, held)
    else
      _ -> block
    end
  end

  # The one frontmatter read of every writer here.
  defp parse_block(fm_block, opts),
    do: fm_block |> Frontmatter.parse_for_ingest() |> whole_or_error(opts)

  @doc false
  # The last check before a doc changes: every parsed key must be both in the
  # order and stored (value or raw span), since a key missing from either is
  # dropped from the note on the next projection. A mismatch is a parser bug:
  # `:error` keeps the block as text, so nothing is lost.
  def whole_or_error({:ok, order, values, raws} = parsed, opts) do
    stored = Map.keys(values) ++ Map.keys(raws)
    odd = Enum.uniq((order -- stored) ++ (stored -- order))

    if odd == [] do
      parsed
    else
      note_id = opts[:log_id]

      Logger.error(
        "frontmatter keys do not match their order, block kept as text",
        Metadata.with_category(:error, :sync,
          note_hmac: note_id && HMAC.hash_id(note_id),
          key_count: length(odd)
        )
      )

      :error
    end
  end

  def whole_or_error(:error, _opts), do: :error

  @doc """
  Heal a doc that violates the frontmatter invariant. If the body `Y.Text`
  starts with a frontmatter fence, lift its keys into `Y.Map` (a property the
  note already shows wins on a key collision; the others are appended to the
  order array) and strip the fence from the body. Loops so stacked fences
  fully heal in one call.

  Also runs the line-ending heal (`heal_line_endings/1`). Runs on every room
  open, unconditionally: an old plugin can write CRs or a body fence back
  through the room at any time, and both checks are a scan of a body this
  already reads. A heal that already ran is never repeated by anyone: its ops
  reach every replica, and no other writer touches a CR already in the doc
  (`diff_into_text/3` with `lf_view`). Room only; callers gate it on
  `markdown_path?/1`.

  Idempotent: a doc whose body has no CR and no leading fence, or whose top
  block is not valid map YAML, is left unchanged and mints no ops.
  """
  @spec normalize_doc(Yex.Doc.t(), keyword()) :: :ok
  def normalize_doc(%Yex.Doc{} = doc, opts \\ []) do
    # One transaction: a heal of N CRs is one update (one tail row, one
    # broadcast) instead of N.
    Yex.Doc.transaction(doc, fn ->
      heal_cr(doc)
      lift_fences(doc, opts)
    end)
  end

  @doc """
  The line-ending heal, as ONE transaction: strip every CR from the body
  `Y.Text` and from the out-of-band raw frontmatter spans. The room's update
  path runs it when an update inserted a CR (an old plugin seeding a CRLF
  file). Only the room calls it: the room is the single healer, so a lone
  `\\r` (delete plus insert) is healed exactly once.
  """
  @spec heal_line_endings(Yex.Doc.t()) :: :ok
  def heal_line_endings(%Yex.Doc{} = doc), do: Yex.Doc.transaction(doc, fn -> heal_cr(doc) end)

  defp heal_cr(doc) do
    strip_cr(Yex.Doc.get_text(doc, @text_name))

    # O(frontmatter); writes only the spans `to_lf` changes.
    raw_map = Yex.Doc.get_map(doc, @raw_frontmatter_name)

    Enum.each(Yex.Map.to_map(raw_map), fn {k, v} ->
      lf = LineEndings.to_lf(v)
      if lf != v, do: Yex.Map.set(raw_map, k, lf)
    end)
  end

  # Each CR is its own small edit, back to front so earlier offsets hold: the
  # `\r` of a `\r\n` is deleted, a lone `\r` becomes `\n`. Never one diff over
  # the body, so an edit between two CRs is never re-inserted. A lone CR's LF
  # is inserted at the CR FIRST, then the CR (now one to the right) deleted:
  # the LF's right origin is then the CR item, so it sorts before anything a
  # device inserted right after that CR. Delete-then-insert gives it whatever
  # followed the CR, and a concurrent append there can land before the LF.
  defp strip_cr(%Yex.Text{} = text) do
    body = Yex.Text.to_string(text)

    case :binary.matches(body, "\r") do
      [] ->
        :ok

      matches ->
        bytes = Enum.map(matches, &elem(&1, 0))

        bytes
        |> Enum.zip(Native.utf16_offsets(body, bytes))
        |> Enum.reverse()
        |> Enum.each(fn {byte, u16} ->
          if binary_part(body, byte, min(2, byte_size(body) - byte)) == "\r\n" do
            Yex.Text.delete(text, u16, 1)
          else
            Yex.Text.insert(text, u16, "\n")
            Yex.Text.delete(text, u16 + 1, 1)
          end
        end)
    end
  end

  defp lift_fences(doc, opts) do
    body = body_of(doc)

    case Frontmatter.split(body) do
      {nil, _} ->
        :ok

      {fm_block, rest} ->
        # Route through the SAME lossless machinery as ingest so a degraded key
        # (e.g. a nested non-binary key) is lifted into the out-of-band raw map
        # rather than dropped. :error (non-map YAML, or a degraded span that
        # can't be captured losslessly) leaves the doc untouched -> no strip,
        # no data loss.
        case parse_block(fm_block, opts) do
          {:ok, order, values, raws} ->
            map = Yex.Doc.get_map(doc, @frontmatter_name)
            raw_map = Yex.Doc.get_map(doc, @raw_frontmatter_name)
            arr = Yex.Doc.get_array(doc, @order_name)
            existing = Yex.Map.to_map(map)
            existing_raw = Yex.Map.to_map(raw_map)
            existing_order = Yex.Array.to_list(arr)

            # A property the note shows wins: only lift the others. A stored
            # value with no place in the order is not shown, so the fence's
            # own value replaces it: the fence text is about to be deleted.
            new_keys =
              Enum.reject(order, fn k ->
                k in existing_order and
                  (Map.has_key?(existing, k) or Map.has_key?(existing_raw, k))
              end)

            Enum.each(new_keys, fn k ->
              case values do
                %{^k => value} ->
                  Yex.Map.set(map, k, value)
                  # A raw span would win over the value (`Frontmatter.emit/3`).
                  if Map.has_key?(existing_raw, k), do: Yex.Map.delete(raw_map, k)

                _ ->
                  Yex.Map.set(raw_map, k, Map.fetch!(raws, k))
              end
            end)

            to_append =
              new_keys |> Frontmatter.unique_order() |> Enum.reject(&(&1 in existing_order))

            if to_append != [] do
              Yex.Array.insert_list(arr, length(existing_order), to_append)
            end

            # Delete EXACTLY the fence prefix, never a diff to `rest`: a diff
            # trims the common prefix, so a body starting with `-` (a list item,
            # a `---` rule) deletes different Y items than the plugin's own lift
            # (`liftBodyFence`, which deletes `[0, fence)`), and a concurrent
            # lift by both then merges to the union of the two deletes, eating
            # the body's first characters. Same range on both sides = same items.
            text = Yex.Doc.get_text(doc, @text_name)
            [fence_u16] = Native.utf16_offsets(body, [byte_size(body) - byte_size(rest)])
            Yex.Text.delete(text, 0, fence_u16)

            # The body may now begin with another fence (stacked); heal again.
            # Terminates: each pass strips one fence so the body strictly shrinks.
            lift_fences(doc, opts)

          :error ->
            # Malformed or non-map YAML at the top: not real frontmatter. Leave as-is.
            :ok
        end
    end
  end

  defp apply_frontmatter(doc, order, values, raws) do
    arr = Yex.Doc.get_array(doc, @order_name)
    current = Yex.Array.to_list(arr)

    # A stored key the text lacks was deleted only if the note showed it, so
    # only if it is in the order. One in neither was dropped from the order by
    # the old key-line regexes (here, plugin, web): its value is the last copy.
    shown = MapSet.new(current ++ order)
    upsert_map(Yex.Doc.get_map(doc, @frontmatter_name), values, shown)
    upsert_map(Yex.Doc.get_map(doc, @raw_frontmatter_name), raws, shown)

    # Replace the order array wholesale (small list; simplest correct form),
    # and only when it changed: a repeated ingest of the same text mints no ops.
    if current != order do
      if current != [], do: Yex.Array.delete_range(arr, 0, length(current))
      if order != [], do: Yex.Array.insert_list(arr, 0, order)
    end

    :ok
  end

  # Converge a Y.Map to `desired`: upsert changed keys, delete `shown` keys no
  # longer present. Used for the good-value map and the out-of-band raw map.
  defp upsert_map(map, desired, shown) do
    current = Yex.Map.to_map(map)

    Enum.each(desired, fn {k, v} ->
      if Map.get(current, k) != v, do: Yex.Map.set(map, k, v)
    end)

    Enum.each(Map.keys(current), fn k ->
      if k in shown and not Map.has_key?(desired, k), do: Yex.Map.delete(map, k)
    end)

    :ok
  end

  @doc """
  Distinct client IDs present in the doc's state vector.

  The y-js v1 state vector is LEB128-encoded: a leading varint gives the
  number of entries, followed by alternating `{client_id}{clock}` varints.
  We decode only the leading count — O(1) and allocation-free.
  """
  @spec client_count(Yex.Doc.t()) :: non_neg_integer()
  def client_count(%Yex.Doc{} = doc) do
    # Shares CrdtTransport's BOUNDED LEB128 reader — this module used to carry
    # its own unbounded copy of the same decode (the input class that already
    # needed a DoS cap once, in safe_wire_frame?/1).
    case CrdtTransport.read_leb128_varuint(Yex.encode_state_vector!(doc)) do
      {:ok, count, _rest} -> count
      # Unreachable in practice (input is our own encode_state_vector!
      # round-trip, always a well-formed varint); it only feeds telemetry, so
      # silent degradation is the safe direction here.
      :error -> 0
    end
  end
end
