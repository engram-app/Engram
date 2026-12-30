defmodule Engram.Native do
  @moduledoc """
  In-house Rust NIFs (native/engram_native, a Cargo workspace member). Each function is pure; which
  scheduler it runs on is set per NIF (see `@sized` and the Scheduling
  section of docs/context/native-nifs.md).

  Memory standard (see `native/engram_native/src/memory.rs`):

    * Rust allocates through `enif_alloc`, so the BEAM's own accounting
      (`:erlang.memory(:system)`, recon_alloc) includes it.
    * Every NIF call reports its native PEAK bytes, emitted as
      `[:engram, :nif, :call, :stop]` by `call/4`, with `nif` and `dirty`
      (whether it ran on a dirty scheduler) as metadata.
    * `live_bytes/0` is this library's live Rust heap, for leak tests.
    * `memory_snapshot/0` sets OS RSS against what the BEAM can see. The gap
      (`unaccounted`) is native memory nothing else reports: a third-party
      NIF on its own allocator (y_ex, mjml) shows up only there.
  """
  # Rustler tracks the crate and its path dependencies (engram_core), not the
  # Cargo workspace root: without these a lockfile bump, a release-profile
  # change or a toolchain pin would not rebuild the NIF on `mix compile`.
  for file <- ~w(Cargo.toml Cargo.lock rust-toolchain.toml) do
    @external_resource Path.join("native", file)
  end

  use Rustler, otp_app: :engram, crate: "engram_native"

  alias Engram.KeywordIndex.Tokenizer

  # The built library itself, recorded after `use Rustler` wrote it. Every
  # MIX_ENV shares this one file (`_build/<env>/lib/engram/priv` links to
  # priv/), and prod builds it without the `test-hooks` NIFs. Without this,
  # a `MIX_ENV=prod mix compile` left dev/test loading the prod library
  # until something else recompiled this module; now the changed digest
  # recompiles it, and Rustler rebuilds the env's own library.
  @external_resource "priv/native/engram_native.so"

  # lingua-rs is also a `cdylib`, and Rustler copies every library cargo
  # reports, so each build leaves an unused `lingua.so` beside ours (it
  # would ship in the release). Nothing loads it.
  _ = File.rm("priv/native/lingua.so")

  @doc "Keyword query vector: `{indices, values}`, distinct dims, values 1.0."
  def encode_query_nif(_query, _filter_key, _language),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Per text, its `keyword_feed.terms` column for the Tantivy keyword service
  (kwsearch): `(u32 LE dim, u32 LE count)` pairs ascending, the same dims as
  `encode_query_nif/3` and the BM25 encoder (kwfeed codec, native/kwfeed),
  with the call's native peak bytes: `{terms, peak}`.
  """
  def keyword_feed_terms_nif(_texts, _filter_key, _language, _v2),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  The word-pair term ids of a search for kwsearch index vnext:
  `{quoted, adjacent}`, quoted from `phrases`, adjacent from the rest of
  `query`, distinct, at most kwfeed `MAX_QUERY_PAIRS` (16) together.
  """
  def keyword_query_pairs_nif(_query, _filter_key, _language, _phrases),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc "`keyword_query_pairs_nif/4` with `language` normalized, as a map."
  def keyword_query_pairs(query, filter_key, language, phrases) do
    lang = Tokenizer.lang(language)
    {quoted, adjacent} = keyword_query_pairs_nif(query, filter_key, lang, phrases)
    %{quoted: quoted, adjacent: adjacent}
  end

  @doc """
  `keyword_feed_terms_nif/4` (a dirty CPU NIF) with `language` normalized:
  a stemmer code as an atom or string, or nil. Each text may be iodata (a
  merged chunk's `context_text`): the NIF takes binaries only. Texts go in
  the sparse encode's bounded batches (`Engram.KeywordIndex.Batches`), each
  flattened only when reached, so a whole note is neither copied at once nor
  held on the one dirty CPU scheduler in one call. Every caller (the bulk
  walk, the index pass and `Tantivy.upsert/3`) comes through here.
  Emits `[:engram, :nif, :call, :stop]` per batch. `v2: true` makes kwfeed
  v2 columns with the word pairs (kwsearch generation 2 and up).
  """
  def keyword_feed_terms(texts, filter_key, language, opts \\ []) do
    v2 = Keyword.get(opts, :v2, false) == true
    lang = Tokenizer.lang(language)

    texts
    |> Engram.KeywordIndex.Batches.binaries()
    |> Enum.flat_map(fn batch ->
      call(:keyword_feed, batch, %{dirty: true}, fn ->
        keyword_feed_terms_nif(batch, filter_key, lang, v2)
      end)
    end)
  end

  @doc """
  Per text, how many of `phrases` it holds as a run of consecutive words
  (stemmed per `language`), reading at most `max_bytes` of each text.
  """
  def phrase_matches_nif(_texts, _phrases, _language, _max_bytes),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  The gen 1 (v1) column inside a kwfeed v2 one: its body section, a
  sub-binary (kwfeed `v1_of`, the codec's one owner). Raises `ArgumentError`
  on a column that is not v2.
  """
  def kwfeed_v1_of(_column), do: :erlang.nif_error(:nif_not_loaded)

  @doc "A kwfeed v2 column with no terms (kwfeed `pack_v2` of nothing)."
  def kwfeed_empty_v2, do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  A kwfeed v2 column with the merged flag set (kwfeed `with_merged`): reads
  the two header bytes and copies the column, no tokenizing. Raises
  `ArgumentError` on a column that is not v2.
  """
  def kwfeed_merged(_column), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Language codes (strings) with a Snowball stemmer."
  def stem_languages, do: :erlang.nif_error(:nif_not_loaded)

  # These run on the calling scheduler up to this many input bytes (well
  # under 1 ms on real notes; 2.8 ms worst seen, on adversarial backtick
  # runs), and on a dirty CPU scheduler above it. Prod has ONE dirty
  # CPU scheduler, and a write must not queue behind a long keyword encode.
  @inline_max 16_384

  # Every NIF with an inline and a dirty variant: `{name, inline_nif,
  # dirty_nif, arity}`. Rust exports both; `sized/3` picks one by size.
  # Spelled out (not built from `name`) so a grep for either NIF lands here.
  @sized [
    {:link_extract, :link_extract_nif, :link_extract_dirty_nif, 2},
    {:note_title, :note_title_nif, :note_title_dirty_nif, 1},
    {:note_meta, :note_meta_nif, :note_meta_dirty_nif, 1},
    {:utf8_scrub, :utf8_scrub_nif, :utf8_scrub_dirty_nif, 1},
    {:chunk, :chunk_nif, :chunk_dirty_nif, 6},
    {:frontmatter_split, :frontmatter_split_nif, :frontmatter_split_dirty_nif, 1},
    {:frontmatter_parse, :frontmatter_parse_nif, :frontmatter_parse_dirty_nif, 1},
    {:frontmatter_emit, :frontmatter_emit_nif, :frontmatter_emit_dirty_nif, 3},
    {:text_diff, :text_diff_nif, :text_diff_dirty_nif, 2},
    {:utf16_offsets, :utf16_offsets_nif, :utf16_offsets_dirty_nif, 2},
    {:utf8_offsets, :utf8_offsets_nif, :utf8_offsets_dirty_nif, 2},
    {:hmac_hex_many, :hmac_hex_many_nif, :hmac_hex_many_dirty_nif, 3},
    {:cache_digests, :cache_digests_nif, :cache_digests_dirty_nif, 2},
    {:json_decode, :json_decode_nif, :json_decode_dirty_nif, 4},
    {:xml_records, :xml_records_nif, :xml_records_dirty_nif, 5},
    {:json_string, :json_string_nif, :json_string_dirty_nif, 1},
    {:envelope_seal, :envelope_seal_nif, :envelope_seal_dirty_nif, 4},
    {:envelope_open, :envelope_open_nif, :envelope_open_dirty_nif, 4},
    {:envelope_open_many, :envelope_open_many_nif, :envelope_open_many_dirty_nif, 3},
    {:tree_rows, :tree_rows_nif, :tree_rows_dirty_nif, 4},
    {:b64_decode, :b64_decode_nif, :b64_decode_dirty_nif, 1},
    {:b64_encode, :b64_encode_nif, :b64_encode_dirty_nif, 1},
    {:yjs_inserts_cr, :yjs_inserts_cr_nif, :yjs_inserts_cr_dirty_nif, 1},
    {:yjs_sv_head, :yjs_sv_head_nif, :yjs_sv_head_dirty_nif, 1},
    {:yjs_frame_ok, :yjs_frame_ok_nif, :yjs_frame_ok_dirty_nif, 1},
    {:yjs_sv_ok, :yjs_sv_ok_nif, :yjs_sv_ok_dirty_nif, 1},
    {:crdt_text, :crdt_text_nif, :crdt_text_dirty_nif, 2},
    {:gzip, :gzip_nif, :gzip_dirty_nif, 1},
    {:segment_seal, :segment_seal_nif, :segment_seal_dirty_nif, 5},
    {:segment_open, :segment_open_nif, :segment_open_dirty_nif, 5},
    {:segment_digest_update, :segment_digest_update_nif, :segment_digest_update_dirty_nif, 2},
    {:segment_seal_v3, :segment_seal_v3_nif, :segment_seal_v3_dirty_nif, 5},
    {:segment_open_v3, :segment_open_v3_nif, :segment_open_v3_dirty_nif, 6}
  ]

  # NIFs reached only through a wrapper below that fixes their schedule.
  @single [
    encode_documents_nif: 5,
    tokens_with_len_nif: 2,
    mmr_select_nif: 5,
    pack_f32_nif: 1,
    dense_json_nif: 1,
    sparse_json_nif: 2,
    md_outline_nif: 1,
    lang_detect_nif: 1,
    yjs_root_inserts_nif: 2,
    envelope_counts_nif: 0,
    name_index_build_nif: 4,
    name_index_search_nif: 3,
    name_index_put_nif: 4,
    name_index_delete_nif: 3,
    name_index_bytes_nif: 1,
    name_index_patch_nif: 2,
    chunk_job_nif: 6,
    chunk_step_nif: 1,
    segment_layout_nif: 1,
    segment_range_nif: 3,
    segment_slices_nif: 4,
    segment_limits_nif: 0,
    segment_digest_new_nif: 0,
    segment_digest_finish_nif: 1,
    segment_plan_v3_nif: 2,
    segment_index_seal_nif: 4,
    segment_index_open_nif: 4,
    segment_limits_v3_nif: 0,
    segment_digest_of_chunk_hashes_nif: 1,
    segment_part_closes_v3_nif: 2
  ]

  # Test hooks, built only with the crate's `test-hooks` feature, which
  # config/dev.exs and config/test.exs enable (see there for why both): the
  # release NIF does not export them, and neither does this module. The
  # fixed-nonce seal exists for byte parity with :crypto; a repeated nonce
  # under one key breaks AES-GCM.
  @test_hooks (if "test-hooks" in Application.compile_env(:engram, [__MODULE__, :features], []) do
                 [
                   envelope_seal_with_nonce_nif: 5,
                   segment_seal_with_nonce_nif: 6,
                   segment_seal_v3_with_nonce_nif: 6,
                   segment_seal_v3_body_nif: 7
                 ]
               else
                 []
               end)

  # Stubs Rustler replaces on load.
  for {nif, arity} <-
        @single ++ @test_hooks ++ Enum.flat_map(@sized, fn {_, i, d, a} -> [{i, a}, {d, a}] end) do
    @doc false
    def unquote(nif)(unquote_splicing(List.duplicate(Macro.var(:_, nil), arity))),
      do: :erlang.nif_error(:nif_not_loaded)
  end

  for {name, inline_nif, dirty_nif, _arity} <- @sized,
      do: defp(nifs(unquote(name)), do: {unquote(inline_nif), unquote(dirty_nif)})

  @doc """
  Links for `Engram.Links.Parser`: `{[{position, kind, target_start,
  target_len, target, alias, anchor}], scrub_count, cut?}`, in position
  order, the first `limit` of them (`cut?`: more were dropped).
  `content` must be valid UTF-8.
  """
  def link_extract(content, limit), do: sized(:link_extract, content, [content, limit])

  @doc """
  Chunks for `Engram.Parsers.Markdown.parse/2`: `[{text, context_text,
  embed_text, {headings, section_count}, char_start, char_end, kind}]`,
  before positions; `headings` is a list, title first, and `section_count`
  the sections a min512 chunk joins (1 for one). Splits
  frontmatter itself. Valid UTF-8 only. `legacy`: the pre-R3c inputs
  (aliases in every prefix), byte for byte, for old reuse fingerprints.
  `title` is the caller's, or `{:derive, fallback}`: `note_title(content) ||
  fallback`, read off the chunk call's own heading parse (parse once).
  `layout` is `{legacy, sizes}`, the sizes in bytes as
  `Engram.Parsers.Markdown.sizes/1` gives them; bad ones raise.
  """
  def chunk(content, folder, title, aliases, lead, layout)

  @slice_from 262_144

  # Over @slice_from, a note chunks one heading segment (64 KB) per dirty
  # call, so it never holds the one dirty CPU scheduler for its whole run
  # (4.5 MB of heading tree held it for 8 s). The chunks are the same.
  def chunk(content, folder, title, aliases, lead, layout)
      when byte_size(content) > @slice_from do
    call(:chunk, content, %{dirty: true, sliced: true}, fn ->
      {job, peak} = chunk_job_nif(content, folder, title, aliases, lead, layout)
      chunk_steps(job, [], peak)
    end)
  end

  def chunk(content, folder, title, aliases, lead, layout),
    do: sized(:chunk, content, [content, folder, title, aliases, lead, layout])

  # `cleared`: the body passed its chunk budget and is being chunked again,
  # coalesced; what earlier steps returned is dropped.
  defp chunk_steps(job, acc, peak) do
    {{done, cleared, chunks}, step_peak} = chunk_step_nif(job)
    acc = if cleared, do: [chunks], else: [chunks | acc]
    peak = max(peak, step_peak)

    if done,
      do: {acc |> Enum.reverse() |> Enum.concat(), peak},
      else: chunk_steps(job, acc, peak)
  end

  @doc """
  Frontmatter fence offsets for `Engram.Notes.Frontmatter.split/1`:
  `{block_start, block_end, body_start, add_newline}` or nil. Any binary:
  the scan is over bytes.
  """
  #
  # Inline at any size: the inline NIF reads at most 16 KB (a note without a
  # leading fence answers at once) and answers `:reschedule` when the fence
  # is still open there; the line-by-line scan of an unclosed fence over a
  # large note then runs dirty.
  #
  # One event per call: the dirty rerun's when the inline attempt hands off
  # (that attempt is not reported), else the inline one's.
  def frontmatter_split(content) do
    t0 = System.monotonic_time()

    case frontmatter_split_nif(content) do
      {:reschedule, _peak} ->
        # The dirty rerun's event, timed from the inline attempt's start.
        call(:frontmatter_split, content, %{dirty: true}, t0, fn ->
          frontmatter_split_dirty_nif(content)
        end)

      done ->
        emit(:frontmatter_split, content, %{dirty: false}, t0, done)
    end
  end

  @doc """
  The keyword tokenizer: `{tokens, raw_len}`. Always on a dirty scheduler:
  it allocates and stems per token (see `keyword_encode_bench`).
  """
  def tokens_with_len(text, language),
    do:
      call(:tokens_with_len, text, %{dirty: true}, fn -> tokens_with_len_nif(text, language) end)

  @doc """
  The common shape of a frontmatter YAML block, parsed natively:
  `[{key, json_value}]` in source order, or nil when the block uses any
  YAML the native rules do not cover (the caller then runs yamerl).
  Valid UTF-8 only.
  """
  def frontmatter_parse(block), do: sized(:frontmatter_parse, block, [block])

  @doc """
  The canonical frontmatter block (no fences) for `order`, the good keys'
  JSON values and the degraded keys' raw spans, both as `[{key, binary}]`
  (`native/engram_core/src/frontmatter_emit.rs`). Each key once, at its
  first position; a raw span wins over a value; "" when nothing is left.
  """
  def frontmatter_emit(order, values, raws)
      when is_list(order) and is_list(values) and is_list(raws) do
    bytes =
      :erlang.iolist_size([
        order,
        Enum.map(values, &Tuple.to_list/1),
        Enum.map(raws, &Tuple.to_list/1)
      ])

    sized(:frontmatter_emit, bytes, [order, values, raws])
  end

  @doc """
  Frontmatter `title:`, else the first H1 outside code, else nil. Any bytes:
  invalid UTF-8 is scrubbed in Rust (`utf8_scrub/1`'s rule) first.
  """
  def note_title(content), do: sized(:note_title, content, [content])

  @doc """
  `Engram.Notes.Helpers.scrub_utf8/1`'s rule in Rust: nil when `bytes` is
  valid UTF-8 (keep your binary, nothing is copied), else the text with
  one U+FFFD per invalid byte (`native/engram_native/src/utf8.rs`).
  """
  def utf8_scrub(bytes) when is_binary(bytes), do: sized(:utf8_scrub, bytes, [bytes])

  @doc """
  `{note_title(content), tags}` in one call, tags being frontmatter tags then
  inline `#tags`, deduplicated: the code ranges both need are parsed once.
  Any bytes, scrubbed in Rust first as `note_title/1`.
  """
  def note_meta(content), do: sized(:note_meta, content, [content])

  @doc """
  The single-span diff for `CrdtBridge.diff_into_text/2`: `{prefix_u16,
  delete_u16, insert_start, insert_len}`. The first two are UTF-16 units into
  `current`; the insert is a byte range of `incoming`, for `binary_part/3`.
  Valid UTF-8 only.
  """
  def text_diff(current, incoming),
    do: sized(:text_diff, [current, incoming], [current, incoming])

  @doc """
  What `Engram.MCP.Sections` reads from a CommonMark parse (comrak) of a
  note as stored (BOM and frontmatter handled here): `{[{line, level, text,
  raw, span}], explained_lines, safe_line_ranges}`, lines 0-indexed, text
  and raw trimmed. nil when the note has more than 100,000 of them
  (outline.rs MAX_ITEMS). Valid UTF-8 only. Always on a dirty scheduler:
  16 KB of dense markup takes ~10 ms in comrak.
  """
  def md_outline(text) when is_binary(text),
    do: call(:md_outline, text, %{dirty: true}, fn -> md_outline_nif(text) end)

  @doc """
  `{stemmer_code | nil, top_confidence}` for a note or query
  (`Engram.KeywordIndex.LangDetect`; rules in native/engram_native/src/
  lang_detect.rs). Reads at most the first 500 characters of `text`, so a
  whole note can be passed. nil: no Latin-script letter, or the top
  confidence is under 0.40. Always on a dirty scheduler.
  """
  def lang_detect(text) when is_binary(text) do
    {code, confidence, _vnext} = lang_detect_call(text)
    {code, confidence}
  end

  @doc """
  `{stemmer_code | nil, gen_2_stemmer_code}` from the same one detection
  as `lang_detect/1`: the second is kwsearch index vnext's (lang_detect.rs
  `vnext`), never nil.
  """
  def lang_detect_gens(text) when is_binary(text) do
    {code, _confidence, vnext} = lang_detect_call(text)
    {code, vnext}
  end

  defp lang_detect_call(text) do
    call(:lang_detect, byte_size(text), %{dirty: true}, fn ->
      {code, confidence, vnext, peak} = lang_detect_nif(text)
      {{code, confidence, vnext}, peak}
    end)
  end

  @doc """
  `{client, live_utf16_len, total_utf16_len}` for EVERY root insert (no
  origin, no right origin: written into an empty sequence) into the root type
  `root` of a Yjs v1 update, wholly deleted ones included, or `:error` when
  it does not decode. One entry per root struct. More than one live entry is
  rival lineages; one live beside dead ones is a suspect (a cleaned-up
  duplicate, or a fresh seed over a cleared note). Read-only audit,
  `Engram.Notes.LineageAudit`. Always dirty.

  `update` must be yrs's own fresh re-encode of stored state
  (`Yex.encode_state_as_update/1`), never client bytes: those must pass
  `yjs_frame_ok?/1` first (yrs sizes buffers from wire counts and recurses
  without a depth limit, and either can end the whole BEAM); and a raise
  would carry the plaintext binary into error reports.
  """
  def yjs_root_inserts(update, root) when is_binary(update) and is_binary(root) do
    case call(:yjs_root_inserts, update, %{dirty: true}, fn ->
           yjs_root_inserts_nif(update, root)
         end) do
      nil -> :error
      roots -> {:ok, roots}
    end
  end

  @doc """
  Whether a Yjs v1 update inserts text holding a `\\r`, or `:error` when it
  does not decode. O(update), for the room's update path
  (`CrdtPersistence.update_v1/4`). Same input rule as `yjs_root_inserts/2`:
  yrs's own encode (the room's update monitor emits that), never client bytes.
  """
  def yjs_inserts_cr(update) when is_binary(update) do
    case sized(:yjs_inserts_cr, update, [update]) do
      nil -> :error
      found -> {:ok, found}
    end
  end

  @doc """
  The head marker of a Yjs v1 state vector: sha256 of the vector with its
  clients sorted, url-safe base64 without padding (`CrdtTransport.head_marker/1`).
  Sorted because yrs's own encoding depends on the order updates were applied.
  `:error` for bytes that are not exactly one state vector. Any bytes, client
  ones included: the decode is bounded by the input.
  """
  @spec yjs_sv_head(binary()) :: {:ok, String.t()} | :error
  def yjs_sv_head(sv) when is_binary(sv) do
    case sized(:yjs_sv_head, sv, [sv]) do
      nil -> :error
      head -> {:ok, head}
    end
  end

  @doc """
  Whether a client's y-protocols v1 frame is safe to hand to y_ex
  (`CrdtTransport.safe_wire_frame?/1`, rules in
  native/engram_native/src/yjs_bounds.rs). yrs sizes buffers from counts on
  the wire and recurses once per `Any` nesting level, so crafted bytes can
  end the whole BEAM before any decode error. False for a sync or awareness
  frame whose payload does not walk cleanly; true for other message types.
  Inline up to `@inline_max` bytes, dirty above.
  """
  @spec yjs_frame_ok?(binary()) :: boolean()
  def yjs_frame_ok?(frame) when is_binary(frame), do: sized(:yjs_frame_ok, frame, [frame])

  @doc """
  Whether a client's v1 state vector claims no more clients than its bytes
  can hold (2 bytes each) (`CrdtTransport.plausible_state_vector?/1`).
  """
  @spec yjs_sv_ok?(binary()) :: boolean()
  def yjs_sv_ok?(sv) when is_binary(sv), do: sized(:yjs_sv_ok, sv, [sv])

  @doc """
  The text of a stored CRDT state (`nil`: none) plus its update-log tail,
  applied in order, the doc's client count and the number of tail rows
  skipped (failed the bounds walk, did not decode or did not apply):
  `{result, clients, skipped}`.
  `result` is `{:text, text}` (a doc with no frontmatter order: the whole
  projected text), `{:parts, body, order, values, raws}` (the arguments of
  `Engram.Notes.Frontmatter.project/4`), `:fallback` (a value only Yex's
  term conversion defines: project through Yex), or `:unsafe` /
  `:undecodable` (no doc built). Every input is bounds-walked before yrs
  sees it, so tail rows (client bytes) are fine. `Engram.Notes.CrdtText` is
  the caller. Inline up to `@inline_max` bytes in total, dirty above.
  """
  @spec crdt_text(binary() | nil, [binary()]) ::
          {term(), non_neg_integer(), non_neg_integer()}
  def crdt_text(state, tail) when (is_binary(state) or is_nil(state)) and is_list(tail) do
    bytes = Enum.reduce(tail, if(state, do: byte_size(state), else: 0), &(byte_size(&1) + &2))
    sized(:crdt_text, bytes, [state, tail])
  end

  @doc """
  The UTF-16 offset (the unit of every `Yex.Text` offset) of each byte
  offset in `offsets` into `text`, in one pass. `offsets` must be sorted
  and on codepoint boundaries; anything else raises `ArgumentError`.
  Valid UTF-8 only.
  """
  def utf16_offsets(text, offsets) when is_binary(text) and is_list(offsets),
    do: sized(:utf16_offsets, text, [text, offsets])

  @doc """
  The inverse of `utf16_offsets/2`: the byte offset of each UTF-16 offset in
  `offsets` into `text`, in one pass. `nil` when they are not sorted, or one is
  past the end or inside a surrogate pair. Valid UTF-8 only.
  """
  @spec utf8_offsets(String.t(), [non_neg_integer()]) :: [non_neg_integer()] | nil
  def utf8_offsets(text, offsets) when is_binary(text) and is_list(offsets),
    do: sized(:utf8_offsets, text, [text, offsets])

  # `input` as for `call/4`; up to @inline_max bytes of it (`:inline_max`
  # overrides) runs `<name>_nif` on the calling scheduler, more runs
  # `<name>_dirty_nif`. `dirty: true` is for a call whose work its input
  # size does not bound.
  # An inline NIF that stopped at its in-NIF budget answers `:reschedule`;
  # rerun the same call dirty. Shared by every budgeted inline NIF.
  defp rescheduled(:reschedule, name, input, args), do: sized(name, input, args, dirty: true)
  defp rescheduled(result, _name, _input, _args), do: result

  defp sized(name, input, args, opts \\ []) do
    bytes = if is_integer(input), do: input, else: :erlang.iolist_size(input)
    dirty = opts[:dirty] == true or bytes > Keyword.get(opts, :inline_max, @inline_max)
    {inline_nif, dirty_nif} = nifs(name)
    nif = if dirty, do: dirty_nif, else: inline_nif
    call(name, bytes, %{dirty: dirty}, fn -> apply(__MODULE__, nif, args) end)
  end

  @doc """
  A gzip member of `iodata`, for large HTTP replies
  (`EngramWeb.Plugs.GzipLarge`). Inline up to `@inline_max` bytes, dirty
  above it, so a small reply does not queue behind long dirty work.
  """
  def gzip(iodata) do
    bytes = IO.iodata_to_binary(iodata)
    sized(:gzip, bytes, [bytes])
  end

  @doc "Live bytes held by this library's Rust heap, process-wide."
  def live_bytes, do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Batch keyword encode: `[{indices_u32le, values_f64le, doc_len}]`, indices
  ascending. With `feed: true` each element also carries the document's
  `keyword_feed.terms` column from the same tokenizing pass,
  `{indices, values, doc_len, terms}` (review #13: a pass writing the sparse
  store and the kwsearch feed tokenizes once). `feed: :v2` makes that
  column kwfeed v2 with the word pairs; the sparse vector is unchanged.
  Emits `[:engram, :nif, :call, :stop]`.

  Options: `:b` BM25 length weight (default 0.75), `:cap` score each
  document as if it were at most `cap` x `avgdl` long (default none). The
  defaults encode exactly as before the options existed. A `b` outside
  [0, 1] or a `cap` below 1 would make the norm zero or negative (inf, NaN
  or negative weights) and raises `ArgumentError` before the NIF runs.
  """
  def encode_documents(texts, filter_key, avgdl, language, opts \\ []) do
    b = Keyword.get(opts, :b, 0.75)
    cap = Keyword.get(opts, :cap)

    unless is_number(b) and b >= 0 and b <= 1,
      do: raise(ArgumentError, "b must be in [0, 1], got: #{inspect(b)}")

    unless is_nil(cap) or (is_number(cap) and cap >= 1),
      do: raise(ArgumentError, "cap must be nil or >= 1, got: #{inspect(cap)}")

    b = b / 1
    cap = cap && cap / 1

    feed =
      case Keyword.get(opts, :feed, false) do
        :v2 -> :v2
        true -> true
        _ -> false
      end

    # Worker threads for the batch: the dirty CPU schedulers online, which
    # rel/env.sh.eex sizes from the real CPU quota (1 on prod's 0.5 vCPU
    # task: the sequential path). See lib.rs `POOL` for why not the OS count.
    workers = :erlang.system_info(:dirty_cpu_schedulers_online)

    encoded =
      call(:keyword_encode, texts, %{dirty: true}, fn ->
        encode_documents_nif(texts, filter_key, avgdl, language, {b, cap, workers, feed})
      end)

    if feed != false,
      do: encoded,
      else: Enum.map(encoded, fn {i, v, n, nil} -> {i, v, n} end)
  end

  @doc """
  MMR picks over a candidate pool: indices into it, in pick order. `vectors`
  holds a float list or `nil` per candidate, `groups` a note id (non-negative
  integer) per candidate. Emits `[:engram, :nif, :call, :stop]`.
  """
  def mmr_select(vectors, scores, groups, limit, diversity) do
    # input_bytes: the f64s the NIF holds, from one vector's width. Summing
    # every list's length would walk the whole pool in Elixir, the cost this
    # NIF exists to remove.
    width = Enum.find_value(vectors, 0, &(is_list(&1) && length(&1)))

    call(:mmr_select, length(scores) * (width + 1) * 8, %{dirty: true}, fn ->
      mmr_select_nif(vectors, scores, groups, limit, diversity / 1)
    end)
  end

  @doc """
  A float (or integer) list as packed float32 LE. Raises `ArgumentError` on
  a value outside f32 range. Emits `[:engram, :nif, :call, :stop]`.
  """
  def pack_f32(values) when is_list(values),
    do: call(:pack_f32, length(values) * 8, %{dirty: false}, fn -> pack_f32_nif(values) end)

  @doc """
  Packed float32 LE as JSON array text, each value its shortest f32 decimal.
  Raises `ArgumentError` on a ragged binary or a NaN/infinity.
  """
  def dense_json(packed) when is_binary(packed),
    do: call(:dense_json, packed, %{dirty: false}, fn -> dense_json_nif(packed) end)

  @doc """
  Packed sparse (u32 LE indices, f64 LE values) as `{"indices":[..],"values":[..]}`
  text. Raises `ArgumentError` on ragged or mismatched binaries.
  """
  def sparse_json(indices, values) when is_binary(indices) and is_binary(values) do
    call(:sparse_json, [indices, values], %{dirty: false}, fn ->
      sparse_json_nif(indices, values)
    end)
  end

  @doc """
  `Engram.Indexing.VectorCache.digests/2` for each of `texts` (binaries):
  per text, one 32-byte SHA-256 of `prefix <> normalized text` per prefix,
  in order, or nil for a text holding a code point OTP's Unicode tables do
  not assign (the caller computes that one in Elixir). Byte-identical to the
  Elixir digest; see `native/engram_native/src/cache_key.rs`. The caller
  bounds the batch (`VectorCache.digests_many/2`).
  """
  def cache_digests(texts, prefixes) when is_list(texts) and is_list(prefixes) do
    sized(:cache_digests, :erlang.iolist_size(texts), [texts, prefixes])
  end

  @doc """
  Lowercase hex HMAC-SHA256 of `prefix <> text` for each text: the batch form
  of `Engram.Crypto.hmac_content_hash/2`. Up to 16 KB of input runs on the
  calling scheduler; more goes dirty, so a small note never queues behind a
  keyword encode on prod's single dirty scheduler.
  """
  def hmac_hex_many(key, prefix, texts)
      when byte_size(key) == 32 and is_binary(prefix) and is_list(texts) do
    bytes = :erlang.iolist_size(texts) + length(texts) * byte_size(prefix)
    sized(:hmac_hex_many, bytes, [key, prefix, texts])
  end

  @doc """
  Batch `envelope_open/4` for one column across many rows under one key:
  `{:ok, [plaintext]}` in row order, or `:error` if any row fails (the
  per-row path raises on the same rows). Each row is `{raw_id, bind?, ct,
  nonce}`; the AAD is `prefix <> raw_id` when `bind?`, else empty, which is
  `Crypto.aad_for_row/3` / the legacy rule built in one place. `prefix`
  comes from `Crypto.aad_prefix/2`, so the AAD shape keeps one definition.
  """
  def envelope_open_many(key, prefix, rows)
      when byte_size(key) == 32 and is_binary(prefix) and is_list(rows) do
    bytes = Enum.reduce(rows, 0, fn {_, _, ct, _}, acc -> acc + byte_size(ct) end)

    case sized(:envelope_open_many, bytes, [key, prefix, rows]) do
      nil -> :error
      plain -> {:ok, plain}
    end
  end

  @doc """
  One kind of file-tree rows as JSON objects joined by commas
  (`native/engram_native/src/tree_rows.rs`): `{:ok, json, skipped}`, where
  `skipped` rows had a name that did not open, or `:error` for a bad key or
  id. Each row is `{raw_id, bind?, ct, nonce, raw_parent_id | nil, extra}`:
  the AAD rule is `envelope_open_many/3`'s, `extra` is further JSON members,
  each with its leading comma. The name is written under `label`. The caller
  bounds the rows (`Engram.VaultTree`: one page).
  """
  def tree_rows(key, prefix, label, rows)
      when byte_size(key) == 32 and label in ["name", "path"] and is_list(rows) do
    bytes = Enum.reduce(rows, 0, fn row, acc -> acc + byte_size(elem(row, 2)) end)

    case sized(:tree_rows, bytes, [key, prefix, label, rows]) do
      {json, skipped} -> {:ok, json, skipped}
      nil -> :error
    end
  end

  @doc """
  Builds a vault's name index (`native/engram_native/src/names.rs`):
  `{:ok, handle, approx_bytes}` or `:error`. Rows are `{raw_id, bind?,
  path_ct, path_nonce, title_ct | nil, title_nonce | nil}`; the AAD rule is
  `envelope_open_many/3`'s. Decrypted names stay in native memory; the
  handle is an opaque reference.
  """
  def name_index_build(key, path_prefix, title_prefix, rows)
      when byte_size(key) == 32 and is_list(rows) do
    bytes = Enum.reduce(rows, 0, fn row, acc -> acc + byte_size(elem(row, 2)) end)

    case call(:name_index_build, bytes, %{dirty: true}, fn ->
           name_index_build_nif(key, path_prefix, title_prefix, rows)
         end) do
      {handle, approx_bytes} -> {:ok, handle, approx_bytes}
      nil -> :error
    end
  end

  # Search cost is roughly query atoms x names: a 4 KB query of 2,000 atoms
  # took 4 s over 50k names on the one prod dirty scheduler. Real queries are
  # a few words; anything past these is cut, never rejected.
  @name_query_max_bytes 256
  @name_query_max_atoms 8
  @name_limit_max 100

  @doc """
  `{paths, total}`: fuzzy matches over path and title, best first. The query
  is cut to #{@name_query_max_bytes} bytes and #{@name_query_max_atoms} words,
  and `limit` to #{@name_limit_max}.
  """
  def name_index_search(handle, query, limit)
      when is_binary(query) and is_integer(limit) and limit > 0 do
    query = bound_query(query)
    limit = min(limit, @name_limit_max)

    call(:name_index_search, query, %{dirty: true}, fn ->
      {paths, total, peak} = name_index_search_nif(handle, query, limit)
      {{paths, total}, peak}
    end)
  end

  defp bound_query(query) do
    query
    |> binary_part(0, min(byte_size(query), @name_query_max_bytes))
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
    |> String.split()
    |> Enum.take(@name_query_max_atoms)
    |> Enum.join(" ")
  end

  @doc """
  Applies ordered events in one call: `{:put, raw_id, path, title}` or
  `{:delete, raw_id, path}` (a delete only removes an entry still at `path`).
  """
  def name_index_patch(handle, events) when is_list(events) do
    name_index_patch_nif(
      handle,
      Enum.map(events, fn
        {:put, raw, path, title} -> {true, raw, path, title}
        {:delete, raw, path} -> {false, raw, path, ""}
      end)
    )
  end

  @doc "Approximate native bytes an index holds now (patches grow it)."
  def name_index_bytes(handle), do: name_index_bytes_nif(handle)

  @doc "Insert or update one note's names. An empty title keeps the current one."
  def name_index_put(handle, raw_id, path, title)
      when byte_size(raw_id) == 16 and is_binary(path) and is_binary(title),
      do: name_index_put_nif(handle, raw_id, path, title)

  @doc "Removes one note's names, but only while its indexed path is still `path`."
  def name_index_delete(handle, raw_id, path) when byte_size(raw_id) == 16 and is_binary(path),
    do: name_index_delete_nif(handle, raw_id, path)

  @doc """
  `Jason.decode/1`'s result, in Rust: string keys, the first of a repeated
  key wins, integers stay integers, floats correctly rounded. Two
  differences: integers past 64 bits and `-0` decode as floats. Malformed
  text, nesting past 128 levels or a number past the largest double is
  `{:error, :invalid_json}`. Up to 16 KB runs on the calling scheduler.

  Text a client controls passes `max_values`, the most values and object keys
  to decode (native memory: up to about 85 bytes each); more is
  `{:error, :too_many_values}`.
  """
  def json_decode(text, max_values \\ 0xFFFF_FFFF) when is_binary(text) do
    case sized(:json_decode, text, [text, max_values, false, false]) do
      :too_many_values -> {:error, :too_many_values}
      term -> {:ok, term}
    end
  rescue
    ArgumentError -> {:error, :invalid_json}
  end

  @doc """
  `Jason.decode/1`'s result with no difference, or `:error` for text Rust
  cannot promise that for: malformed, nested past 128 levels, `-0`, a number
  of 2^63 or more, or more than `max_values` values and object keys. Call
  `Engram.Json`, which gives those to Jason. `ordered` returns objects as
  `Jason.OrderedObject`.
  """
  def json_decode_exact(text, ordered, max_values)
      when is_binary(text) and is_boolean(ordered) do
    args = [text, max_values, true, ordered]

    decoded =
      if byte_size(text) <= @inline_max,
        do: elem(apply(__MODULE__, :json_decode_nif, args), 0),
        else: sized(:json_decode, text, args)

    if decoded == :too_many_values, do: :error, else: {:ok, decoded}
  rescue
    ArgumentError -> :error
  end

  @doc """
  `term` as JSON, the bytes `Jason.encode!/1` writes: one binary, or a list
  of binaries and the terms Rust left for Jason (`{false, value}`,
  `{true, key}`; `native/engram_native/src/json_encode.rs`). Call
  `Engram.Json`, which fills those in.

  Runs on the calling scheduler until it has written 64 KB, then starts over
  on a dirty one. An inline call emits no event: it would cost more than the
  encode, as for `encode64/1`. `indent` is one level's text of the pretty
  form, `""` for compact.
  """
  def json_encode(term, indent \\ "") when is_binary(indent) do
    case json_encode_nif(term, indent) do
      {:reschedule, _peak} ->
        call(:json_encode, 0, %{dirty: true}, fn -> json_encode_dirty_nif(term, indent) end)

      {json, _peak} ->
        json
    end
  end

  @doc false
  def json_encode_nif(_term, _indent), do: :erlang.nif_error(:nif_not_loaded)
  @doc false
  def json_encode_dirty_nif(_term, _indent), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Flat records of a small XML reply: `{head, rows}`, where `head` is the text
  of each `head` child of the first `root` element and `rows` has one list
  per tag in `tags`, each entry the text of its `fields`. Namespaces are
  ignored and a missing or empty element is `""`. Malformed XML, a DTD or no
  `root` element raises `ArgumentError`.
  """
  @spec xml_records(String.t(), String.t(), [String.t()], [String.t()], [String.t()]) ::
          {[String.t()], [[[String.t()]]]}
  def xml_records(xml, root, head, tags, fields) when is_binary(xml),
    do: sized(:xml_records, xml, [xml, root, head, tags, fields])

  @doc """
  `Jason.encode!/1` of one string, byte for byte (quotes included, Jason's
  default escape), built in Rust straight into one binary. Jason's own
  escape builds an iolist on the caller's heap: a slice and two list cells
  per escaped byte, so a 4 MB note (a newline every ~60 bytes) cost MBs of
  heap per encode. Wrap the result in `Jason.Fragment` to embed it. Up to
  16 KB runs on the calling scheduler. Invalid UTF-8 raises
  `Jason.EncodeError`, as Jason does.
  """
  def json_string(text) when is_binary(text) do
    sized(:json_string, text, [text])
  rescue
    ArgumentError ->
      reraise Jason.EncodeError, [message: "invalid byte in string"], __STACKTRACE__
  end

  # Inline envelope calls (seal with mode :none, and every open of at most
  # @inline_max bytes of ciphertext) skip call/4: no per-call event. They are
  # the hottest NIF calls (every title, path and tag a listing decrypts), and
  # with PromEx's three handlers attached the event made a 40-byte decrypt
  # 7x :crypto (docs/context/native-nifs.md, "Envelope telemetry"). Nothing is
  # lost: such a call takes microseconds (the duration histogram starts at
  # 1 ms) and its peak is bounded by its input (an inline open inflates at
  # most 16 KB), so per call those histograms only counted it. The counting
  # moved into the NIF: relaxed atomics (`envelope_counts/0`) that see EVERY
  # seal and open, polled by `Engram.PromEx.Native`. Format-1 seals and
  # dirty calls still emit per call.

  @doc """
  `[{nif, calls, input_bytes}]` for `:envelope_seal` and `:envelope_open`:
  every call since the NIF loaded, inline or dirty, any format.
  """
  def envelope_counts do
    {seal_calls, seal_bytes, open_calls, open_bytes} = envelope_counts_nif()
    [{:envelope_seal, seal_calls, seal_bytes}, {:envelope_open, open_calls, open_bytes}]
  end

  # The largest size the segment NIFs' u64 arguments decode.
  @u64_max 0xFFFF_FFFF_FFFF_FFFF

  # Attachment format v2 (native/engram_core/src/segment.rs): the one
  # definition of segment framing, AAD, layout and the plaintext digest.
  # `Engram.Attachments.SegmentedCipher` is the Elixir face; call it, not
  # these.

  @doc """
  Segment `index` of `count` sealed as `nonce || ct || tag` under `key`
  (32 bytes) for the upload whose raw 16-byte id is `upload_id`. `:error` on
  a bad key, `index >= count` or an RNG failure.
  """
  def segment_seal(plain, key, upload_id, index, count)
      when is_binary(plain) and is_binary(key) and is_binary(upload_id) and is_integer(index) and
             is_integer(count),
      do: sized(:segment_seal, plain, [plain, key, upload_id, index, count])

  @doc "A sealed segment's plaintext: `{:ok, plain}`, or `:error` if it does not authenticate."
  def segment_open(sealed, key, upload_id, index, count)
      when is_binary(sealed) and is_binary(key) and is_binary(upload_id) and is_integer(index) and
             is_integer(count) do
    case sized(:segment_open, sealed, [sealed, key, upload_id, index, count]) do
      :error -> :error
      plain -> {:ok, plain}
    end
  end

  @doc "`{part_size, count}` for a new upload of `size` bytes, or nil if too large."
  def segment_layout(size) when is_integer(size) and size >= 0 and size <= @u64_max,
    do: segment_layout_nif(size)

  # Past u64 the NIF cannot decode it; far past max_size either way.
  def segment_layout(size) when is_integer(size) and size > @u64_max, do: nil

  @doc """
  Segment `index` of a `size`-byte file written at `part_size`:
  `{sealed_offset, sealed_len, plain_len}`, or nil past the last segment.
  """
  def segment_range(size, part_size, index)
      when is_integer(size) and size >= 0 and is_integer(part_size) and part_size > 0 and
             is_integer(index) and index >= 0,
      do: segment_range_nif(size, part_size, index)

  @doc """
  The segments plaintext bytes `first..last` of a stored `size`-byte file
  written at `part_size` touch: `[{index, lo, hi}]`, bytes `lo..hi` of each
  segment's plaintext. nil unless `first <= last < size`.
  """
  def segment_slices(size, part_size, first, last)
      when is_integer(size) and size >= 0 and is_integer(part_size) and part_size > 0 and
             is_integer(first) and first >= 0 and is_integer(last) and last >= 0,
      do: segment_slices_nif(size, part_size, first, last)

  @doc "`{overhead, part_size, max_size}` of format v2."
  def segment_limits, do: segment_limits_nif()

  @doc "The v2 plaintext digest (32 bytes) of `pieces`, the file's bytes in order."
  def segment_digest(pieces) do
    state = segment_digest_new()
    Enum.each(pieces, &segment_digest_update(state, &1))
    segment_digest_finish(state)
  end

  @doc """
  A v2 plaintext digest built piece by piece, for a caller that must stop
  on a read error between pieces: `segment_digest_new/0`, then
  `segment_digest_update/2` per piece in order, then
  `segment_digest_finish/1`. A state is single-use and process-local.
  """
  def segment_digest_new, do: segment_digest_new_nif()

  def segment_digest_update(state, piece) when is_binary(piece),
    do: :ok = sized(:segment_digest_update, piece, [state, piece])

  def segment_digest_finish(state), do: segment_digest_finish_nif(state)

  @doc """
  The v2 plaintext digest (32 bytes) from its chunks' SHA-256s in order
  (`segment::of_chunk_hashes`): what `segment_digest/1` returns over the
  same bytes. `:error` when a hash is not 32 bytes. A staged upload's parts
  are its digest chunks, so the server derives the digest from the part
  checksums S3 reports.
  """
  def segment_digest_of_chunk_hashes(hashes) when is_list(hashes) do
    if Enum.all?(hashes, &(is_binary(&1) and byte_size(&1) == 32)),
      do: segment_digest_of_chunk_hashes_nif(hashes) || :error,
      else: :error
  end

  # Attachment format v3 (native/engram_core/src/segment/v3.rs): format v2's
  # segments, each compressed (zstd, ratio cap 32x) inside AES-GCM, plus a
  # sealed segment index and the server's part plan. Server code calls the
  # opener only through `Engram.Attachments.Format` and `Verify` (lint).

  @doc """
  Segment `index` of `count`, compressed and sealed as format v3 under `key`
  for the upload whose raw 16-byte id is `upload_id`. `:error` on a bad key,
  `index >= count`, more than 8 MiB of plaintext or an RNG failure.
  """
  def segment_seal_v3(plain, key, upload_id, index, count)
      when is_binary(plain) and is_binary(key) and is_binary(upload_id) and is_integer(index) and
             is_integer(count),
      do: sized(:segment_seal_v3, plain, [plain, key, upload_id, index, count])

  @doc """
  A v3 segment's plaintext, exactly `plain_len` bytes: `{:ok, plain}` or
  `:error`. `sealed_len` is the segment index's entry for it; a segment of
  another length, or under its ratio-cap floor, is refused before
  decrypting. Runs dirty when `plain_len` (not the sealed size) is over
  `@inline_max`: a small sealed segment may inflate to 8 MiB.
  """
  def segment_open_v3(sealed, key, upload_id, index, count, plain_len, sealed_len)
      when is_binary(sealed) and is_binary(key) and is_binary(upload_id) and is_integer(index) and
             index >= 0 and is_integer(count) and count > 0 and is_integer(plain_len) and
             plain_len >= 0 and plain_len <= @u64_max and is_integer(sealed_len) and
             sealed_len >= 0 and sealed_len <= @u64_max do
    args = [sealed, key, upload_id, index, count, {plain_len, sealed_len}]

    case sized(:segment_open_v3, plain_len, args) do
      :error -> :error
      plain -> {:ok, plain}
    end
  end

  @doc """
  The server's part plan for a v3 upload of `size` bytes whose segments seal
  to `sealed_lens`: `{:ok, %{parts: [{n, first_seg, last_seg, len}],
  sealed_size: total}}`, or `:error` unless there is one length per segment,
  each between its floor and `plain_len + 29`. `n` is 1-based, segment
  indexes 0-based and inclusive.
  """
  def segment_plan_v3(size, sealed_lens) do
    with true <- v3_lens?(size, sealed_lens),
         {parts, total} <- segment_plan_v3_nif(size, sealed_lens) do
      {:ok, %{parts: parts, sealed_size: total}}
    else
      _ -> :error
    end
  end

  @doc """
  The sealed segment index (`nonce || ct || tag`, exactly `4 + 4 * count +
  28` bytes) of a v3 upload, under the file `key`, or `:error`.
  """
  def segment_index_seal(sealed_lens, key, upload_id, size)
      when is_binary(key) and is_binary(upload_id) do
    if v3_lens?(size, sealed_lens),
      do: segment_index_seal_nif(sealed_lens, key, upload_id, size),
      else: :error
  end

  @doc """
  A sealed segment index's `[{sealed_offset, sealed_len}]`, one per segment
  of a `size`-byte file: `{:ok, ranges}` or `:error` (wrong length, does not
  authenticate, entries that do not fit the layout).
  """
  def segment_index_open(sealed_index, key, upload_id, size)
      when is_binary(sealed_index) and is_binary(key) and is_binary(upload_id) and
             is_integer(size) and size >= 0 and size <= @u64_max do
    case segment_index_open_nif(sealed_index, key, upload_id, size) do
      nil -> :error
      ranges -> {:ok, ranges}
    end
  end

  def segment_index_open(_sealed_index, _key, _upload_id, _size), do: :error

  @doc """
  The server's v3 packing rule, streamed (`segment::Packer::closes`): whether
  a part holding `len` sealed bytes closes after its latest segment;
  `last?` marks the file's last segment. Over the same lengths it packs
  exactly as `segment_plan_v3/2`.
  """
  def segment_part_closes_v3(len, last?)
      when is_integer(len) and len >= 0 and len <= @u64_max and is_boolean(last?),
      do: segment_part_closes_v3_nif(len, last?)

  @doc "Format v3's limits: overhead per segment, ratio cap, part sizes, most segments."
  def segment_limits_v3 do
    {overhead, r_max, part_min, part_max, max_segments} = segment_limits_v3_nif()

    %{
      overhead: overhead,
      r_max: r_max,
      part_min: part_min,
      part_max: part_max,
      max_sealed_lens: max_segments
    }
  end

  # What the NIFs can decode: a size in u64 and at most 10,000 u32 lengths
  # (MAX_PARTS; checked here so a hostile list is never walked by the NIF).
  defp v3_lens?(size, lens) do
    is_integer(size) and size >= 0 and size <= @u64_max and is_list(lens) and
      length(lens) <= 10_000 and
      Enum.all?(lens, &(is_integer(&1) and &1 >= 0 and &1 <= 0xFFFF_FFFF))
  end

  @doc """
  `Engram.Crypto.Envelope.encrypt/3`'s engine: `{ct_with_tag, nonce_field}`.
  `mode` `:none` writes format 0 (byte for byte what `:crypto` wrote);
  `:zstd`/`:auto` write format 1 (see `native/engram_core/src/envelope.rs`).
  Raises `ArgumentError` on a key that is not 32 bytes (as `:crypto` did) or
  if the OS RNG fails.
  """
  def envelope_seal(plain, key, aad, mode)
      when is_binary(plain) and is_binary(key) and is_binary(aad) and
             mode in [:none, :zstd, :auto] do
    sealed =
      if mode == :none and byte_size(plain) <= @inline_max,
        do: elem(envelope_seal_nif(plain, key, aad, mode), 0),
        else: sized(:envelope_seal, plain, [plain, key, aad, mode])

    case sealed do
      {_ct, _nonce} = sealed ->
        sealed

      :error ->
        raise ArgumentError, "envelope_seal failed: key must be 32 bytes, or the RNG failed"
    end
  end

  @doc """
  `Engram.Crypto.Envelope.decrypt/4`'s engine: `{:ok, plain}` for any
  format, `:error` for anything that does not authenticate (wrong key,
  AAD, nonce, tampered or truncated ciphertext).

  Up to 16 KB of ciphertext runs inline, any format. A zstd row there
  inflates inline only if its frame declares at most 16 KB (the NIF holds it
  to that); otherwise the NIF answers `:reschedule` without decoding and the
  open reruns dirty: a zstd row of a few KB can inflate to tens of MB, so
  its ciphertext size does not bound the work. More ciphertext runs dirty.
  """
  def envelope_open(ct, nonce, key, aad)
      when is_binary(ct) and is_binary(nonce) and is_binary(key) and is_binary(aad) do
    args = [ct, nonce, key, aad]

    opened =
      if byte_size(ct) <= @inline_max do
        {opened, _peak} = envelope_open_nif(ct, nonce, key, aad)
        rescheduled(opened, :envelope_open, ct, args)
      else
        sized(:envelope_open, ct, args)
      end

    case opened do
      :error -> :error
      plain -> {:ok, plain}
    end
  end

  # Shared base64 for any hot path (CRDT channel frames, Voyage index vectors):
  # a drop-in for `Base.decode64/1`, `Base.decode64!/1` and `Base.encode64/1`
  # (standard alphabet, padding required; same answers, an invalid string is
  # `:error` or `ArgumentError`). Like the envelope pair, an inline call (up to
  # @inline_max bytes of input) skips call/4: the per-call event with PromEx
  # attached costs more than the decode. Larger frames run dirty and emit.

  @doc "`Base.decode64/1`, natively: `{:ok, bytes}` or `:error`."
  def decode64(b64) when is_binary(b64) do
    if byte_size(b64) <= @inline_max,
      do: elem(b64_decode_nif(b64), 0),
      else: sized(:b64_decode, b64, [b64])
  end

  @doc "`Base.decode64!/1`, natively: the bytes, or `ArgumentError`."
  def decode64!(b64) when is_binary(b64) do
    case decode64(b64) do
      {:ok, bytes} ->
        bytes

      # The length, never the payload: it can be a note's ciphertext.
      :error ->
        raise ArgumentError,
              "non-alphabet character or bad padding in base64 input (#{byte_size(b64)} bytes)"
    end
  end

  @doc "`Base.encode64/1`, natively."
  def encode64(bytes) when is_binary(bytes) do
    if byte_size(bytes) <= @inline_max,
      do: elem(b64_encode_nif(bytes), 0),
      else: sized(:b64_encode, bytes, [bytes])
  end

  # Every NIF entry point goes through here: one event shape for all of them,
  # so a dashboard or alert written for one covers the next.
  # `input` is the binary/iolist the NIF reads, or its byte count when it
  # reads terms (a float list has no iolist size).
  # `t0`: when the logical call started, if before this NIF (an inline
  # attempt that handed off).
  defp call(name, input, meta, t0 \\ System.monotonic_time(), fun),
    do: emit(name, input, meta, t0, fun.())

  # The event for a NIF call that started at `t0` and returned `{result, peak}`.
  defp emit(name, input, meta, t0, {result, peak}) do
    :telemetry.execute(
      [:engram, :nif, :call, :stop],
      %{
        duration: System.monotonic_time() - t0,
        native_peak_bytes: peak,
        input_bytes: if(is_integer(input), do: input, else: :erlang.iolist_size(input))
      },
      Map.put(meta, :nif, name)
    )

    result
  end

  @doc """
  `{measurements, %{source: source}}`, bytes. `measurements` is
  `%{rss, charged, erlang_total, erlang_system, nif_live, allocated, unaccounted}`.

  `unaccounted = charged - erlang_total`. `charged` is memory counted once:
  anonymous plus shared memory charged to this process's own cgroup
  (`:cgroup`), else RSS (`:rss`). RSS alone overstates by the BEAM JIT's
  double-mapped code pages (~55 MB), so `:rss` is the fallback only. Not
  `memory.current`: that also holds page cache and kernel memory (socket
  buffers, slab), which grow with files read and connections held, not with
  native heap, and would read as a leak. `allocated` is the sum of ERTS
  allocator carrier sizes (including carriers abandoned to the pool);
  `allocated - erlang_total` is allocator slack.

  Readers (`:rss`, `:cgroup`, `:total`, `:allocated`) are injectable for tests.
  """
  def memory_snapshot(readers \\ []) do
    read = fn key, default -> Keyword.get(readers, key, default).() end
    total = read.(:total, fn -> :erlang.memory(:total) end)
    rss = read.(:rss, &rss_bytes/0)
    cgroup = read.(:cgroup, &cgroup_bytes/0)
    {charged, source} = charged_memory(cgroup, rss)

    {%{
       rss: rss,
       charged: charged,
       erlang_total: total,
       erlang_system: :erlang.memory(:system),
       nif_live: live_bytes(),
       allocated: read.(:allocated, fn -> allocator_carrier_bytes() end),
       unaccounted: charged && charged - total
     }, %{source: source}}
  end

  @doc false
  def charged_memory(cgroup, _rss) when is_integer(cgroup), do: {cgroup, :cgroup}
  def charged_memory(_cgroup, rss) when is_integer(rss), do: {rss, :rss}
  def charged_memory(_, _), do: {nil, :none}

  defp rss_bytes do
    with {:ok, status} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/VmRSS:\s+(\d+) kB/, status),
         do: String.to_integer(kb) * 1024,
         else: (_ -> nil)
  end

  # anon + shmem from the cgroup v2 memory.stat, read only when this process
  # sits at the root of its own cgroup namespace (/proc/self/cgroup is
  # exactly "0::/"): a container with a private namespace, as on Fargate, so
  # the root IS the container. Anywhere else the root memory.stat is the whole
  # machine (a bare-metal self-host, a container sharing the host namespace)
  # and v1's layout cannot be told apart from the host's, so those fall back
  # to RSS. Both paths are literals: nothing read from a file names a file.
  defp cgroup_bytes do
    with {:ok, own} <- File.read("/proc/self/cgroup"),
         true <- own_cgroup_root?(own),
         {:ok, stat} <- File.read("/sys/fs/cgroup/memory.stat"),
         do: cgroup_user_bytes(stat),
         else: (_ -> nil)
  end

  @doc false
  def own_cgroup_root?(proc_self_cgroup), do: String.trim(proc_self_cgroup) == "0::/"

  @doc false
  # anon + shmem from a v2 memory.stat. shmem holds the JIT's memfd code
  # pages, counted once.
  def cgroup_user_bytes(stat) do
    keys = ["anon", "shmem"]

    values =
      for line <- String.split(stat, "\n"),
          [k, v] <- [String.split(line, " ", parts: 2)],
          k in keys,
          {n, ""} <- [Integer.parse(String.trim(v))],
          into: %{},
          do: {k, n}

    if map_size(values) == length(keys), do: values |> Map.values() |> Enum.sum()
  end

  # Sum of carrier sizes over every instance of every allocator: mbcs and
  # sbcs ({carriers_size, cur, last_max, max}) plus mbcs_pool, carriers an
  # instance abandoned, which leave its mbcs count ({carriers_size, cur}).
  # One `allocator_sizes` request for every allocator (sizes only), not one
  # full `{allocator, A}` per allocator: 0.03 ms vs 0.3 ms at 1 scheduler,
  # 3.4 ms vs 7.8 ms at 16. The caller waits on the schedulers' aux work and
  # blocks none. Once per 15 s poll.
  defp allocator_carrier_bytes do
    {:allocator_sizes, :erlang.system_info(:alloc_util_allocators)}
    |> :erlang.system_info()
    |> allocator_carrier_bytes()
  end

  @doc false
  def allocator_carrier_bytes(allocator_sizes) do
    for {_alloc, instances} when is_list(instances) <- allocator_sizes,
        {:instance, _, info} <- instances,
        {type, props} when type in [:mbcs, :sbcs, :mbcs_pool] <- info,
        prop <- props,
        size = carriers_size(prop),
        reduce: 0 do
      acc -> acc + size
    end
  end

  defp carriers_size({:carriers_size, size, _, _}), do: size
  defp carriers_size({:carriers_size, size}), do: size
  defp carriers_size(_), do: 0
end
