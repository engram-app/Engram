defmodule Engram.Accounts.Export.Store do
  @moduledoc """
  Where export archives live, and the only code that touches them there.

  An archive is written front to back in parts, holding one part in memory:

    * S3: one multipart upload, in `Engram.Storage.export_bucket/0` when set.
    * Postgres storage (`multipart?/0` false): numbered chunk objects under
      `<key>/`, since a single value cannot be appended to.

  An `entry` is the map an export row stores per archive (`s3_keys`), or per
  open upload (`s3_upload_ids`). It names its own bucket, so an archive written
  before a bucket change is still found and deleted where it is.
  """

  alias Engram.Accounts.Export.InterruptedError
  alias Engram.Accounts.Export.Schema
  alias Engram.Attachments.Direct
  alias Engram.Storage

  # S3 allows 10,000 parts of at least 5 MiB. Parts grow with the archive, so
  # a small one costs 8 MiB of memory and the ceiling is about 370 GiB, past
  # the largest plan's export cap.
  @mib 1_048_576
  @chunk_bytes 8 * @mib

  defstruct [:key, :bucket, :upload_id, part_no: 1, parts: [], buffer: [], buffered: 0, size: 0]

  @type entry :: map()
  @opaque writer :: %__MODULE__{
            key: String.t(),
            bucket: String.t() | nil,
            upload_id: String.t() | nil,
            part_no: pos_integer(),
            parts: [map()],
            buffer: iodata(),
            buffered: non_neg_integer(),
            size: non_neg_integer()
          }

  @doc """
  Starts writing the archive at `key`, dropping what an earlier attempt left
  there. Returns the writer and the entry that `abort/1` takes. MCP download
  copies (`Engram.Attachments.DownloadCopies`) write through it too, in the
  staging `bucket`.
  """
  @spec open(String.t(), String.t() | nil) :: {writer(), entry()}
  def open(key, bucket \\ Storage.export_bucket()) do
    writer = %__MODULE__{key: key, bucket: bucket}

    if Storage.adapter().multipart?() do
      upload_id = ok!(call(:start_multipart, [key, opts(writer.bucket)]))
      {%{writer | upload_id: upload_id}, entry(writer, %{"upload_id" => upload_id})}
    else
      _ = ok!(call(:delete_prefix, [chunk_prefix(key)]))
      {writer, entry(writer, %{"chunks" => 0})}
    end
  end

  @doc "Appends `data`, sending every part that fills. `before_part` runs before each send."
  @spec write(writer(), iodata(), (-> term())) :: writer()
  def write(%__MODULE__{} = w, data, before_part) do
    w = %{w | buffer: [w.buffer | data], buffered: w.buffered + IO.iodata_length(data)}

    if w.buffered >= part_bytes(w.part_no) do
      before_part.()
      flush(w)
    else
      w
    end
  end

  @doc "Sends the rest and closes the archive: its entry (key, bucket, `size_bytes`)."
  @spec finish(writer()) :: entry()
  def finish(%__MODULE__{} = w) do
    w = if w.buffered > 0, do: flush(w), else: w

    if w.upload_id do
      _version =
        :complete_multipart_upload
        |> call([w.key, w.upload_id, Enum.reverse(w.parts)], w.bucket)
        |> Storage.written_version()
        |> ok!()

      entry(w, %{"size_bytes" => w.size})
    else
      entry(w, %{"size_bytes" => w.size, "chunks" => w.part_no - 1})
    end
  end

  @doc "Bytes written so far, the unsent ones included."
  @spec written(writer()) :: integer()
  def written(%__MODULE__{size: sent, buffered: buffered})
      when is_integer(sent) and is_integer(buffered),
      do: sent + buffered

  @doc """
  Drops an unfinished archive. An upload that is already gone may have been
  completed by a job killed before it could say so: then the archive goes.

  Not when `finished` (archives that must stay) holds one at the same key: a
  later attempt writes a vault again under the key the dropped one had.
  """
  @spec abort(entry(), [entry()]) :: :ok | {:error, term()}
  def abort(entry, finished \\ [])

  def abort(%{"key" => key, "upload_id" => id} = entry, finished)
      when is_binary(key) and is_binary(id) do
    case call(:abort_multipart_upload, [key, id], entry["bucket"]) do
      {:error, :no_such_upload} -> delete_unless(entry, finished)
      other -> other
    end
  end

  def abort(entry, finished), do: delete_unless(entry, finished)

  defp delete_unless(entry, finished) do
    if Enum.any?(finished, &(&1["key"] == entry["key"] and &1["bucket"] == entry["bucket"])),
      do: :ok,
      else: delete(entry)
  end

  @doc "Deletes a finished archive. A missing one is `:ok`."
  @spec delete(entry()) :: :ok | {:error, term()}
  def delete(%{"key" => key, "chunks" => _}) when is_binary(key) do
    with {:ok, _} <- call(:delete_prefix, [chunk_prefix(key)]), do: :ok
  end

  def delete(%{"key" => key} = entry) when is_binary(key),
    do: call(:delete, [key], entry["bucket"])

  # Everything under a prefix (`user_entries/2`).
  def delete(%{"prefix" => prefix} = entry) when is_binary(prefix) do
    with {:ok, _} <- call(:delete_prefix, [prefix], entry["bucket"]), do: :ok
  end

  # Malformed (no usable key): the caller keeps it, since the archive may exist.
  def delete(_entry), do: {:error, :missing_key}

  @doc """
  Deletes `entries`, open uploads and finished archives alike, and returns
  those that may still exist, each with its reason. The one place that decides
  what "deleted" means: the row, `ExportExpirySweep`, the account delete and
  `PurgeExports` all keep exactly what this returns. `finished` as in
  `abort/2`.
  """
  @spec purge([entry()], [entry()]) :: [{entry(), term()}]
  def purge(entries, finished \\ []) do
    for entry <- entries, {:error, reason} <- [try_abort(entry, finished)], do: {entry, reason}
  end

  # A client that raises is storage failing: the entry stays, the others go.
  defp try_abort(entry, finished) do
    abort(entry, finished)
  rescue
    e -> {:error, e}
  end

  @doc """
  All there may be in storage of a user whose exports are `exports`, as entries
  for `purge/2`: what the rows name, wherever that is, and the user's whole
  prefix in every export bucket. The prefix in the attachments bucket is not
  listed: `Engram.Storage.user_prefixes/1` covers it. A malformed row entry is
  left out, no retry could ever delete it by name.
  """
  @spec user_entries(Ecto.UUID.t(), [Schema.t()]) :: [entry()]
  def user_entries(user_id, exports) do
    named =
      exports
      |> Enum.flat_map(&((&1.s3_upload_ids || []) ++ (&1.s3_keys || [])))
      |> Enum.filter(&is_binary(&1["key"]))

    buckets = [Storage.export_bucket() | Enum.map(named, & &1["bucket"])]

    named ++
      for(bucket <- Enum.uniq(buckets), bucket != nil, do: prefix_entry(user_id, nil, bucket))
  end

  @doc "The entry for all of a user's exports, or of one, in `bucket` (nil: the attachments one)."
  @spec prefix_entry(Ecto.UUID.t(), Ecto.UUID.t() | nil, String.t() | nil) :: entry()
  def prefix_entry(user_id, export_id, bucket) do
    fields = %{"prefix" => Storage.export_prefix(user_id, export_id)}
    if bucket, do: Map.put(fields, "bucket", bucket), else: fields
  end

  @doc """
  Deletes everything stored for one export, for when its row is gone and
  cannot say what there is.
  """
  @spec delete_all(String.t(), String.t()) :: :ok | {:error, term()}
  def delete_all(user_id, export_id),
    do: delete(prefix_entry(user_id, export_id, Storage.export_bucket()))

  @doc """
  Whether a browser can fetch an archive straight from storage. A store behind
  a custom endpoint (the self-host MinIO, `http://minio:9000`) signs URLs only
  the server can reach, so it counts only once the operator turned direct
  attachment transfer on.
  """
  @spec presign?() :: boolean()
  def presign? do
    adapter = Storage.adapter()
    not adapter.selfhost?() and (not custom_endpoint?() or Direct.enabled?())
  end

  defp custom_endpoint?, do: Application.get_env(:ex_aws, :s3, [])[:host] != nil

  @doc "A GET URL of a finished archive, saved as `filename`, valid `ttl` seconds."
  @spec url(entry(), String.t(), pos_integer()) :: String.t()
  def url(%{"key" => key} = entry, filename, ttl) do
    query = [
      {"response-content-disposition", ~s(attachment; filename="#{filename}")},
      {"response-content-type", "application/zip"}
    ]

    Storage.adapter().sign_url(key, [ttl: ttl, query: query] ++ opts(entry["bucket"]))
  end

  @doc "A finished archive's bytes, a chunk at a time: `{:ok, binary} | {:error, reason}`."
  @spec stream(entry()) :: Enumerable.t()
  def stream(%{"key" => key, "chunks" => n}),
    do: 1..n//1 |> Stream.map(&call(:get, [chunk_key(key, &1)]))

  def stream(%{"key" => key, "size_bytes" => size} = entry) do
    0
    |> Stream.iterate(&(&1 + @chunk_bytes))
    |> Stream.take_while(&(&1 < size))
    |> Stream.map(&call(:get_range, [key, &1, min(@chunk_bytes, size - &1)], entry["bucket"]))
  end

  defp flush(w) do
    data = IO.iodata_to_binary(w.buffer)
    w = %{w | buffer: [], buffered: 0, size: w.size + byte_size(data)}

    parts =
      if w.upload_id do
        etag = ok!(call(:upload_part, [w.key, w.upload_id, w.part_no, data], w.bucket))
        [%{part_number: w.part_no, etag: etag} | w.parts]
      else
        _version =
          :put
          |> call([chunk_key(w.key, w.part_no), data, []])
          |> Storage.written_version()
          |> ok!()

        []
      end

    # The part's bytes are off-heap: without this the writer's few heap words
    # would keep dozens of sent parts alive until its next major collection.
    :erlang.garbage_collect()
    %{w | parts: parts, part_no: w.part_no + 1}
  end

  # Not a match: a MatchError prints the whole storage answer, key included,
  # into the job's stored error.
  defp ok!({:ok, value}), do: value
  defp ok!({:error, reason}), do: raise(InterruptedError, reason: reason)

  defp part_bytes(n) when n <= 2_000, do: @chunk_bytes
  defp part_bytes(n) when n <= 4_000, do: 16 * @mib
  defp part_bytes(n) when n <= 6_000, do: 32 * @mib
  defp part_bytes(_n), do: 64 * @mib

  defp entry(%{key: key, bucket: nil}, fields), do: Map.put(fields, "key", key)

  defp entry(%{key: key, bucket: b}, fields),
    do: Map.merge(fields, %{"key" => key, "bucket" => b})

  defp chunk_prefix(key), do: key <> "/"
  defp chunk_key(key, n), do: chunk_prefix(key) <> String.pad_leading("#{n}", 6, "0")

  defp opts(nil), do: []
  defp opts(bucket), do: [bucket: bucket]

  # The per-bucket arities are optional callbacks (`Engram.Storage`): the
  # default bucket goes through the plain one every adapter has.
  defp call(fun, args, bucket \\ nil)
  defp call(fun, args, nil), do: apply(Storage.adapter(), fun, args)
  defp call(fun, args, bucket), do: apply(Storage.adapter(), fun, args ++ [opts(bucket)])
end
