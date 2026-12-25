defmodule Engram.Attachments.Format do
  @moduledoc """
  Every attachment content-format decision, in one place (spec 2026-12-16
  section 8). An attachment row's `encryption_version` names its format:

    * 1: the whole object sealed under the DEK (`content_nonce`);
    * 2: segments of a fixed stride under a per-file key
      (`Engram.Attachments.SegmentedCipher`);
    * 3: segments compressed then sealed, at offsets from the row's sealed
      segment index (`segment_index`, under the file key).

  **Fails closed.** A version this release does not know raises
  `UnknownVersionError`: a read fails instead of mis-decoding, a tombstone copy
  or a rotation rolls back instead of writing v1 state, and a verify job
  errors and retries instead of writing a verdict. That is the guard a
  future format needs against an older image.

  Outside this module and `Engram.Attachments.Attachment` (its changeset),
  nothing compares `encryption_version` with a literal, calls the v2 stride
  helpers, or opens a v3 segment (`Engram.Attachments.Verify` aside); the
  lint in `test/lint/attachment_format_lint_test.exs` enforces it.

  The v3 branch of `reader/2` is the only server code that opens a v3
  segment for a read, and it always goes through
  `Engram.Attachments.InflateGate`.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Attachments.Attachment
  alias Engram.Attachments.InflateGate
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Crypto
  alias Engram.Native

  @whole 1
  @known [1, 2, 3]
  @segmented [2, 3]
  @v2_queue "attachment_verify"
  @v3_queue "attachment_verify_v3"

  defmodule UnknownVersionError do
    @moduledoc "An `encryption_version` this release cannot read or write."
    defexception [:version]

    @impl true
    def message(%{version: v}),
      do: "attachment encryption_version #{inspect(v)} is not known to this release"
  end

  @typedoc "A format this release knows."
  @type version :: 1 | 2 | 3

  @typedoc "Anything carrying a format: an attachment row or its struct."
  @type row :: %{required(:encryption_version) => version(), optional(atom()) => term()}

  @typedoc """
  What a layout or a read is built over: a row's stored-object view
  (`stored_object/1`, with `:format`) or an upload session (no `:format`:
  v2).
  """
  @type object :: %{optional(:format) => version(), optional(atom()) => term()}

  @typedoc "A sealed layout from `layout/2`."
  @type layout :: %{
          required(:format) => 2 | 3,
          required(:object) => object(),
          required(:count) => pos_integer(),
          optional(:ranges) => tuple()
        }

  @typedoc "The attrs of a segmented row write (`row_attrs/4`)."
  @type row_attrs :: %{
          required(:user_id) => term(),
          required(:vault_id) => term(),
          required(:deleted_at) => term(),
          required(:encryption_version) => term(),
          required(:dek_version) => term(),
          required(:content_nonce) => term(),
          optional(atom()) => term()
        }

  @typedoc "`{segment index, first plaintext byte, last plaintext byte}`."
  @type slice :: {non_neg_integer(), non_neg_integer(), integer()}

  @doc """
  The format of `row` (anything with `:encryption_version`) or of the
  integer itself: 1, 2 or 3. Raises `UnknownVersionError` for anything else.
  """
  @spec version!(row() | version()) :: version()
  def version!(%{encryption_version: v}), do: version!(v)
  def version!(v) when v in @known, do: v
  def version!(v), do: raise(UnknownVersionError, version: v)

  @doc "Whether this release knows format `v` (never raises)."
  @spec known?(term()) :: boolean()
  def known?(v), do: v in @known

  @doc "Whether the content is segmented under a per-file key (2 and 3)."
  @spec segmented?(row() | version()) :: boolean()
  def segmented?(row_or_version), do: version!(row_or_version) in @segmented

  @doc """
  Whether a server read of this row inflates, so it passes the inflate gate
  (format 3). Lets a caller decide before reading any bytes.
  """
  @spec gated?(row() | version()) :: boolean()
  def gated?(row_or_version), do: version!(row_or_version) == 3

  @doc """
  The Oban queue a `VerifyAttachment` job for this row runs on: v3 rows on
  their own lane (`attachment_verify_v3`), every other row on
  `attachment_verify` (spec section 6).
  """
  @spec queue_for(row() | version()) :: String.t()
  def queue_for(row_or_version) do
    case version!(row_or_version) do
      3 -> @v3_queue
      _ -> @v2_queue
    end
  end

  @doc """
  The format-specific fields of a direct download target (spec section 5):
  v3 adds `format: 3` and the sealed index (base64). Never `sealed_size`.
  """
  @spec target_fields(map()) :: map()
  def target_fields(row) do
    case version!(row) do
      3 -> %{format: 3, segment_index: Base.encode64(row.segment_index)}
      _ -> %{}
    end
  end

  @doc """
  The columns every segmented row write of `format` sets the same way,
  merged under `fields` (content, sealing and key columns). Format 2 is the
  server route and the chunked route, and clears a v3 row's index and
  sealed size when it replaces one; format 3 (the direct v3 commit) takes
  them from `fields`.
  """
  @spec row_attrs(2 | 3, map(), map(), map()) :: row_attrs()
  def row_attrs(format, fields, user, vault) when format in @segmented do
    base = %{
      user_id: user.id,
      vault_id: vault.id,
      deleted_at: nil,
      encryption_version: format,
      dek_version: Crypto.row_version_aad_bound(),
      # Clears a whole-file (v1) row's nonce when this replaces one.
      content_nonce: nil
    }

    base =
      if format == 2,
        do: Map.merge(base, %{segment_index: nil, sealed_size: nil}),
        else: base

    Map.merge(base, fields)
  end

  @v2_columns [
    :encryption_version,
    :wrapped_file_key,
    :file_key_nonce,
    :upload_id,
    :segment_size,
    :segment_count
  ]

  @doc """
  The columns that say how `att`'s content is sealed, for a row copied from
  it (a rename or move tombstone): the key columns, `upload_id`, the segment
  layout and, for v3, the sealed index and sealed size.
  """
  @spec content_columns(map()) :: map()
  def content_columns(att) do
    case version!(att) do
      1 -> %{encryption_version: 1, content_nonce: att.content_nonce}
      2 -> Map.take(att, @v2_columns)
      3 -> Map.take(att, @v2_columns ++ [:segment_index, :sealed_size])
    end
  end

  @doc """
  The live attachments whose content is format 1. The literal is on purpose:
  only then does a generic plan use the partial index `attachments_whole_live`.
  """
  @spec live_whole_rows() :: Ecto.Query.t()
  def live_whole_rows,
    do: from(a in Attachment, where: a.encryption_version == 1 and is_nil(a.deleted_at))

  @doc """
  Every content column of a format 1 row sealed with `nonce`, the segmented
  ones cleared: puts a re-sealed row back (`Engram.Attachments.Reseal`).
  """
  @spec whole_columns(binary()) :: keyword()
  def whole_columns(nonce) when is_binary(nonce) do
    (@v2_columns ++ [:segment_index, :sealed_size])
    |> Enum.map(&{&1, nil})
    |> Keyword.merge(encryption_version: @whole, content_nonce: nonce)
  end

  # -- Stored objects and their layout ----------------------------------------

  @doc """
  The description of the stored bytes of row `att` that `layout/2`,
  `reader/2` and `Engram.Attachments.read_back_digest/3` take: its format,
  pinned object version (nil reads the current one), sizes, segment count,
  upload id and, for v3, the sealed index. The only constructor of a row's
  object description.
  """
  @spec stored_object(map()) :: map()
  def stored_object(att) do
    format = version!(att)

    %{
      format: format,
      storage_key: att.storage_key,
      version_id: att.storage_version_id,
      size_bytes: att.size_bytes,
      segment_size: att.segment_size,
      segment_count: att.segment_count,
      upload_id: att.upload_id,
      segment_index: if(format == 3, do: att.segment_index)
    }
  end

  # The chunked route's session object (`Engram.Attachments.Uploads`) has
  # no `:format`: that route only ever writes v2.
  defp object_format(%{format: f}), do: version!(f)
  defp object_format(%{}), do: 2

  @doc """
  The sealed layout of `object`: `{:ok, layout}` or `:error`. The only
  source of sealed byte ranges (`range/2`, `sealed_end/1`). A v2 layout is
  the fixed stride; a v3 layout comes from the sealed index, opened under
  `file_key` (its length checked before decrypt, its entries against the
  plaintext layout), so a v3 object without an index, or one whose index
  does not open, is `:error`.
  """
  @spec layout(object(), <<_::256>>) :: {:ok, layout()} | :error
  def layout(object, <<_::256>> = file_key) do
    case object_format(object) do
      2 -> {:ok, %{format: 2, object: object, count: object.segment_count}}
      3 -> v3_layout(object, file_key)
    end
  end

  defp v3_layout(%{segment_index: index} = object, file_key) when is_binary(index) do
    size = object.size_bytes

    with {:ok, part, count} <- SegmentedCipher.layout(size),
         true <- count == object.segment_count,
         {:ok, entries} <- Native.segment_index_open(index, file_key, raw_id(object), size),
         true <- length(entries) == count do
      ranges =
        entries
        |> Enum.with_index()
        |> Enum.map(fn {{offset, len}, i} -> {offset, len, plain_len(size, part, i)} end)
        |> List.to_tuple()

      {:ok, %{format: 3, object: object, count: count, ranges: ranges}}
    else
      _ -> :error
    end
  end

  defp v3_layout(_object, _file_key), do: :error

  @doc """
  The layout of a staged upload's PLAINTEXT object in the staging bucket
  (spec 2026-12-18 section 5): v2's plaintext segmentation (8 MiB parts,
  which are the digest chunks), each segment stored raw at its plaintext
  offset. Only `Engram.Attachments.Seal` reads one, through
  `Engram.Attachments.read_back_digest/3`; no row ever has this layout.
  """
  def plain_layout(%{size_bytes: size, segment_size: part, segment_count: count} = object) do
    ranges =
      for(
        i <- 0..(count - 1)//1,
        do: {i * part, plain_len(size, part, i), plain_len(size, part, i)}
      )
      |> List.to_tuple()

    %{format: :plain, object: object, count: count, ranges: ranges}
  end

  defp plain_len(size, part, i), do: SegmentedCipher.segment_range(size, part, i) |> elem(2)

  @doc """
  Segment `index` of a v2 upload SESSION of `size` bytes at `part_size`:
  `{sealed_offset, sealed_len, plain_len}`, or nil past the last segment.
  The one sanctioned v2 stride helper outside this module, for code that
  sizes the parts of a v2 session it is writing (no row format yet). Rows
  get their ranges from `layout/2` and `range/2`.
  """
  @spec v2_stride_range(non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {non_neg_integer(), pos_integer(), non_neg_integer()} | nil
  def v2_stride_range(size, part_size, index),
    do: SegmentedCipher.segment_range(size, part_size, index)

  @doc "Segment `i` of `layout`: `{sealed_offset, sealed_len, plain_len}`."
  @spec range(layout(), non_neg_integer()) ::
          {non_neg_integer(), pos_integer(), non_neg_integer()}
  def range(%{format: 2, object: o}, i),
    do: SegmentedCipher.segment_range(o.size_bytes, o.segment_size, i)

  def range(%{format: 3, ranges: ranges}, i), do: elem(ranges, i)
  def range(%{format: :plain, ranges: ranges}, i), do: elem(ranges, i)

  @doc "The sealed byte just past the last segment (the index total for v3)."
  @spec sealed_end(layout()) :: pos_integer()
  def sealed_end(%{count: count} = layout) do
    {offset, len, _plain} = range(layout, count - 1)
    offset + len
  end

  @doc """
  Opens sealed segment `i` of `layout` under `file_key`: `{:ok, plain}` or
  `:error`. v3 passes the plaintext length from the layout (never from the
  segment) and the index's sealed length, so an under-floor or mis-sized
  segment is refused before decrypt. Callers outside `reader/2` and
  `Engram.Attachments.read_back_digest/3` must not open segments.
  """
  @spec open(map(), <<_::256>>, non_neg_integer(), binary()) :: {:ok, binary()} | :error
  def open(%{format: 2, object: o, count: count}, file_key, i, sealed),
    do: SegmentedCipher.open_segment(sealed, file_key, o.upload_id, i, count)

  # A staged plaintext segment is stored raw: its bytes are the plaintext
  # (the seal checks each against its part's SHA-256).
  def open(%{format: :plain}, _file_key, _i, plain), do: {:ok, plain}

  def open(%{format: 3, object: o, count: count} = layout, file_key, i, sealed) do
    {_offset, len, plain} = range(layout, i)

    case Native.segment_open_v3(sealed, file_key, raw_id(o), i, count, plain, len) do
      {:ok, bytes} -> {:ok, bytes}
      _ -> :error
    end
  end

  @doc """
  The segments plaintext bytes `first..last` (inclusive) of `object` touch:
  `[{index, lo, hi}]`. The whole of a 0-byte file is its one empty segment.
  v3 keeps v2's plaintext segmentation, so both map a range the same way.
  """
  @spec slices(object(), non_neg_integer(), non_neg_integer()) :: [slice()] | nil
  def slices(object, first, last),
    do: SegmentedCipher.slices(object.size_bytes, plain_part(object), first, last)

  @doc "`slices/3` of the whole file."
  @spec whole_slices(object()) :: [slice()] | nil
  def whole_slices(%{size_bytes: 0}), do: [{0, 0, -1}]
  def whole_slices(%{size_bytes: size} = object), do: slices(object, 0, size - 1)

  defp plain_part(object) do
    case object_format(object) do
      2 ->
        object.segment_size

      3 ->
        {:ok, part, _count} = SegmentedCipher.layout(object.size_bytes)
        part
    end
  end

  # -- The stream constructor ---------------------------------------------------

  @doc """
  A read of `slices` of `object`: a stream of `{:ok, bytes} | {:error,
  reason}`, one item per slice, each trimmed to its slice. `read` reads and
  opens one whole segment (`fn index -> {:ok, plain} | {:error, reason}`).

  Options:

    * `:owner` (required for v3): the user the read counts against at the
      inflate gate;
    * `:eager` (v2 only; v3 is always eager): the first segment is read
      here, so its failure is an error before any header goes out;
    * `:lazy` (v3): nothing is read or registered until the stream is
      consumed (a HEAD that never sends a body);
    * `:gate`: the `InflateGate` server (default the node's).

  `{:ok, stream}`, or the first segment's `{:error, reason}`, or `{:error,
  :read_busy}` when the gate refuses (the user's ninth concurrent read, or
  a first-segment wait past its cap). After the first segment a v3 stream
  never refuses: each later segment waits for a slot as a committed stream.
  Every v3 segment's fetch, decrypt and inflate runs inside one gate slot,
  released before the item is handed to the consumer (the socket write).
  """
  @spec reader(object(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  def reader(object, opts) do
    slices = Keyword.fetch!(opts, :slices)
    read = Keyword.fetch!(opts, :read)

    case object_format(object) do
      2 ->
        if opts[:eager], do: eager_v2(slices, read), else: {:ok, slice_stream(slices, read)}

      3 ->
        gate = Keyword.get(opts, :gate, InflateGate)
        owner = Keyword.fetch!(opts, :owner)

        if opts[:lazy],
          do: {:ok, deferred_v3(gate, owner, slices, read)},
          else: gated_v3(gate, owner, slices, read)
    end
  end

  defp slice_stream(slices, read), do: Stream.map(slices, &slice_item(&1, read))

  defp slice_item({i, lo, hi}, read) do
    with {:ok, plain} <- read.(i), do: {:ok, binary_part(plain, lo, hi - lo + 1)}
  end

  # The first item is the stream's own (never a second GET).
  defp eager_v2([first | rest], read) do
    case slice_item(first, read) do
      {:ok, _} = head -> {:ok, Stream.concat([head], slice_stream(rest, read))}
      {:error, _} = err -> err
    end
  end

  defp gated_v3(gate, owner, [first | rest], read) do
    with {:ok, ticket} <- InflateGate.open(gate, owner) do
      case InflateGate.run(gate, ticket, :first, fn -> slice_item(first, read) end) do
        {:ok, {:ok, _} = head} ->
          {:ok, committed_stream(gate, ticket, head, rest, read)}

        {:ok, {:error, _} = err} ->
          InflateGate.close(gate, ticket)
          err

        {:error, :read_busy} = busy ->
          InflateGate.close(gate, ticket)
          busy
      end
    end
  end

  # The opened first item, then each later segment in a committed slot. The
  # ticket is closed when the stream ends, halts or raises (and by the gate
  # if the owner process exits without consuming it).
  defp committed_stream(gate, ticket, head, rest, read) do
    Stream.resource(
      fn -> {head, rest} end,
      fn
        {nil, []} ->
          {:halt, nil}

        {nil, [slice | more]} ->
          {:ok, item} =
            InflateGate.run(gate, ticket, :committed, fn -> slice_item(slice, read) end)

          {[item], {nil, more}}

        {item, more} ->
          {[item], {nil, more}}
      end,
      fn _ -> InflateGate.close(gate, ticket) end
    )
  end

  defp deferred_v3(gate, owner, slices, read) do
    Stream.flat_map([:open], fn :open ->
      case gated_v3(gate, owner, slices, read) do
        {:ok, stream} -> stream
        {:error, _} = err -> [err]
      end
    end)
  end

  defp raw_id(%{upload_id: upload_id}), do: SegmentedCipher.upload_id_bytes(upload_id)
end
