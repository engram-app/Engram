defmodule Engram.Storage.InMemory do
  @moduledoc """
  ETS-backed in-memory storage adapter for tests.

  Default stub for `Engram.MockStorage` — tests that need to assert on
  storage interactions still use `Mox.expect/3` directly; tests that
  just want a working backend get pass-through behaviour for free.
  """

  @behaviour Engram.Storage

  @table :engram_test_storage_in_memory
  # Version history, like a versioned S3 bucket: every put adds a data
  # version, every delete a delete marker. `{key, {seq, version}}` rows in a
  # bag; `seq` is monotonic, so the highest is the latest.
  @versions :engram_test_storage_in_memory_versions

  @doc """
  Ensures the blob and multipart ETS tables exist. Idempotent and safe to
  call concurrently.

  An ETS table dies with the process that created it, so `test_helper.exs`
  calls this once to make the suite runner the owner. Otherwise the first
  test to store a blob owns the tables, and its exit wipes every concurrent
  test's blobs (`{:storage, :blob_missing}`).
  """
  def ensure_table do
    ensure_multipart_table()
    ensure_versions_table()

    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:public, :named_table, :set])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  @impl true
  def put(key, binary, _opts \\ []) do
    ensure_table()
    :ets.insert(@table, {key, binary})
    {:ok, add_version(key, {:data, binary})}
  end

  @impl true
  def get(key) do
    ensure_table()

    case :ets.lookup(@table, key) do
      [{^key, binary}] -> {:ok, binary}
      [] -> {:error, :not_found}
    end
  end

  @impl true
  def get_range(key, offset, length, opts \\ []) do
    with {:ok, binary} <- get(ns(key, opts)), do: slice(binary, offset, length)
  end

  @doc """
  The ETS key of `key` in `opts[:bucket]`: another bucket than the
  attachments one (the staging bucket) is its own namespace, `"@<bucket>/"`,
  so a test sees a staging key that reached the wrong bucket. Never a UUID,
  so `list_user_prefixes/0` skips it.
  """
  def ns(key, opts) do
    case opts[:bucket] do
      nil -> key
      bucket -> "@" <> bucket <> "/" <> key
    end
  end

  @doc "Whether the staging bucket holds `key` (test inspection)."
  def staged?(key), do: exists?(ns(key, Engram.Storage.staging_opts()))

  @doc "Whether any multipart upload is open on `key` in `opts[:bucket]` (test inspection)."
  def multipart_open?(key, opts \\ []) do
    ensure_multipart_table()
    k = ns(key, opts)
    :ets.match(:engram_test_storage_in_memory_multipart, {{:multipart, k, :_}, :_}) != []
  end

  defp slice(binary, offset, length) do
    cond do
      offset + length <= byte_size(binary) -> {:ok, binary_part(binary, offset, length)}
      # What S3 answers when not one byte of the range exists.
      offset >= byte_size(binary) -> {:error, {:http_error, 416, %{body: "InvalidRange"}}}
      true -> {:error, :invalid_range}
    end
  end

  # A data version by the id `put/3` returned; a delete marker or an unknown
  # id is :not_found, as S3 answers a versionId GET it cannot serve.
  @impl true
  def get_range_version(key, version_id, offset, length) do
    ensure_table()
    seq = String.to_integer(version_id)

    case Enum.find(:ets.lookup(@versions, key), &match?({_, {^seq, {:data, _}}}, &1)) do
      {_, {_, {:data, binary}}} -> slice(binary, offset, length)
      nil -> {:error, :not_found}
    end
  end

  @impl true
  def delete(key, opts \\ [])

  def delete(key, [_ | _] = opts), do: delete(ns(key, opts), [])

  def delete(key, []) do
    ensure_table()
    :ets.delete(@table, key)
    add_version(key, :delete_marker)
    :ok
  end

  @impl true
  def delete_many(keys) when is_list(keys) do
    Enum.each(keys, &delete/1)
    {:ok, length(keys)}
  end

  # Paged like S3: key order, newest first within a key, `max_keys` entries
  # per page, `next` = the last entry returned.
  @impl true
  def list_versions(prefix, opts) do
    ensure_table()
    max = Keyword.get(opts, :max_keys, 1_000)

    versions =
      :ets.foldl(
        fn {key, {seq, version}}, acc ->
          if String.starts_with?(key, prefix), do: [{key, seq, version} | acc], else: acc
        end,
        [],
        @versions
      )
      |> Enum.sort_by(fn {key, seq, _} -> {key, -seq} end)

    latest =
      Enum.reduce(versions, %{}, fn {k, seq, _}, acc -> Map.update(acc, k, seq, &max(&1, seq)) end)

    rest =
      case Keyword.get(opts, :marker) do
        nil -> versions
        {key, seq} -> Enum.drop_while(versions, fn {k, s, _} -> {k, -s} <= {key, -seq} end)
      end

    {page, more} = Enum.split(rest, max)

    entries =
      for {key, seq, version} <- page do
        %{
          key: key,
          version_id: Integer.to_string(seq),
          last_modified: seq,
          latest?: latest[key] == seq,
          delete_marker?: version == :delete_marker
        }
      end

    next = if more != [], do: page |> List.last() |> then(fn {k, s, _} -> {k, s} end)
    {:ok, entries, next}
  end

  @impl true
  def restore_version(key, version_id) do
    ensure_table()
    seq = String.to_integer(version_id)

    case Enum.find(:ets.lookup(@versions, key), &match?({_, {^seq, {:data, _}}}, &1)) do
      {_, {_, {:data, binary}}} -> with {:ok, _} <- put(key, binary), do: :ok
      nil -> {:error, :not_found}
    end
  end

  # The new version's id (a data version's is what `put/3` returns).
  defp add_version(key, version) do
    seq = System.unique_integer([:monotonic, :positive])
    :ets.insert(@versions, {key, {seq, version}})
    Integer.to_string(seq)
  end

  defp ensure_versions_table do
    case :ets.whereis(@versions) do
      :undefined ->
        try do
          :ets.new(@versions, [:public, :named_table, :bag])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  # Test inspection helper, not part of the behaviour (use Storage.presence/1).
  def exists?(key) do
    ensure_table()
    :ets.member(@table, key)
  end

  @impl true
  def delete_prefix(prefix, opts \\ []) do
    ensure_table()
    prefix = ns(prefix, opts)

    keys =
      :ets.foldl(
        fn {k, _}, acc -> if String.starts_with?(k, prefix), do: [k | acc], else: acc end,
        [],
        @table
      )

    Enum.each(keys, &delete/1)
    {:ok, length(keys)}
  end

  @impl true
  def selfhost?, do: true

  @impl true
  def multipart?, do: true

  # A URL that carries what S3 would sign: the method, key, signed query
  # parameters and signed headers, plus a fake `X-Amz-Signature`. Tests
  # transfer through it with `put_presigned/2` and `get_presigned/1`, which
  # enforce the signed headers as S3 does.
  @impl true
  def sign_url(key, opts) do
    key = ns(key, opts)

    params =
      [
        {"method", opts |> Keyword.get(:method, :get) |> Atom.to_string()},
        {"key", key},
        {"X-Amz-Expires", Integer.to_string(Keyword.fetch!(opts, :ttl))}
      ] ++
        Keyword.get(opts, :query, []) ++
        if(v = opts[:version_id], do: [{"versionId", v}], else: []) ++
        Enum.map(Keyword.get(opts, :headers, []), fn {k, v} -> {"h:" <> k, to_string(v)} end) ++
        [{"X-Amz-Signature", Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)}]

    "memory://bucket/" <> key <> "?" <> URI.encode_query(params)
  end

  @impl true
  def presign?, do: true

  @doc """
  PUT `body` to a presigned UploadPart URL from `sign_url/2`, as a client
  would: refused like S3 when the body's length or SHA-256 differs from the
  signed `content-length` / `x-amz-checksum-sha256`.
  """
  def put_presigned(url, body) do
    q = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    cond do
      q["method"] != "put" ->
        {:error, :signature_does_not_match}

      (len = q["h:content-length"]) && String.to_integer(len) != byte_size(body) ->
        {:error, :signature_does_not_match}

      (sum = q["h:x-amz-checksum-sha256"]) && sum != Base.encode64(:crypto.hash(:sha256, body)) ->
        {:error, :bad_digest}

      true ->
        upload_part(q["key"], q["uploadId"], String.to_integer(q["partNumber"]), body)
    end
  end

  @doc "GET a presigned URL from `sign_url/2` (pinned when it names a version)."
  def get_presigned(url) do
    q = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    case q["versionId"] do
      nil ->
        get(q["key"])

      v ->
        seq = String.to_integer(v)

        case Enum.find(:ets.lookup(@versions, q["key"]), &match?({_, {^seq, {:data, _}}}, &1)) do
          {_, {_, {:data, binary}}} -> {:ok, binary}
          nil -> {:error, :not_found}
        end
    end
  end

  @impl true
  def head(key) do
    ensure_table()

    case :ets.lookup(@table, key) do
      [{^key, binary}] ->
        latest =
          @versions
          |> :ets.lookup(key)
          |> Enum.max_by(fn {_, {seq, _}} -> seq end)
          |> then(fn {_, {seq, _}} -> Integer.to_string(seq) end)

        {:ok, %{size_bytes: byte_size(binary), version_id: latest}}

      [] ->
        {:error, :not_found}
    end
  end

  # ── Multipart upload (test impl) ────────────────────────────────────
  #
  # Buffers chunks under a separate ETS row keyed by
  # `{:multipart, key, upload_id}`. `complete_multipart_upload/3`
  # concatenates the parts (in part_number order) into the final value
  # under `key` exactly like a real S3 backend would. Tests can introspect
  # the final blob via `get/1`.

  @multipart_table :engram_test_storage_in_memory_multipart

  defp ensure_multipart_table do
    case :ets.whereis(@multipart_table) do
      :undefined ->
        try do
          :ets.new(@multipart_table, [:public, :named_table, :set])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  @impl true
  def start_multipart(key) when is_binary(key), do: start_multipart(key, [])

  @impl true
  def start_multipart(key, opts) when is_binary(key) do
    key = ns(key, opts)
    ensure_multipart_table()
    upload_id = "in-memory-upload-" <> Base.encode16(:crypto.strong_rand_bytes(8))
    :ets.insert(@multipart_table, {{:multipart, key, upload_id}, %{}})
    {:ok, upload_id}
  end

  # Paged like S3 (`opts[:max_parts]`, default 1,000), with each part's
  # SHA-256 as S3 reports it for a checksummed upload.
  @impl true
  def list_parts(key, upload_id, opts) do
    ensure_multipart_table()
    handle = {:multipart, ns(key, opts), upload_id}
    max = Keyword.get(opts, :max_parts, 1_000)
    after_n = Keyword.get(opts, :marker) || 0

    case :ets.lookup(@multipart_table, handle) do
      [{^handle, stored}] ->
        {page, rest} =
          stored
          |> Enum.filter(fn {n, _} -> n > after_n end)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.split(max)

        parts =
          for {n, chunk} <- page,
              do: %{
                part_number: n,
                etag: part_etag(chunk),
                size: byte_size(chunk),
                checksum_sha256: Base.encode64(:crypto.hash(:sha256, chunk))
              }

        next = if rest != [], do: page |> List.last() |> elem(0)
        {:ok, parts, next}

      [] ->
        {:error, :no_such_upload}
    end
  end

  defp part_etag(chunk),
    do: "\"" <> Base.encode16(:crypto.hash(:md5, chunk), case: :lower) <> "\""

  # `checksum_sha256:` is checked as S3 does (400 BadDigest on a mismatch).
  @impl true
  def upload_part(key, upload_id, part_number, chunk, opts \\ [])
      when is_binary(key) and is_binary(upload_id) and is_integer(part_number) and
             part_number > 0 and is_binary(chunk) do
    ensure_multipart_table()
    handle = {:multipart, ns(key, opts), upload_id}
    sum = opts[:checksum_sha256]

    case :ets.lookup(@multipart_table, handle) do
      [{^handle, _parts}] when is_binary(sum) and sum != "" ->
        if sum == Base.encode64(:crypto.hash(:sha256, chunk)),
          do:
            upload_part(
              key,
              upload_id,
              part_number,
              chunk,
              Keyword.delete(opts, :checksum_sha256)
            ),
          else: {:error, :bad_digest}

      [{^handle, parts}] ->
        :ets.insert(@multipart_table, {handle, Map.put(parts, part_number, chunk)})
        {:ok, part_etag(chunk)}

      [] ->
        {:error, :no_such_upload}
    end
  end

  @impl true
  def complete_multipart_upload(key, upload_id, parts, opts \\ [])
      when is_binary(key) and is_binary(upload_id) and is_list(parts) do
    key = ns(key, opts)
    ensure_multipart_table()
    handle = {:multipart, key, upload_id}

    case :ets.lookup(@multipart_table, handle) do
      [{^handle, stored}] ->
        # Mirror S3: every part but the last must be at least 5 MiB, so tests
        # catch an undersized-part bug that only real storage would reject.
        numbers = parts |> Enum.map(& &1.part_number) |> Enum.sort()

        cond do
          Enum.any?(Enum.drop(numbers, -1), &(byte_size(Map.fetch!(stored, &1)) < 5_242_880)) ->
            {:error, :entity_too_small}

          # Mirror S3: a named checksum must be the stored part's.
          Enum.any?(parts, fn p ->
            sum = Map.get(p, :checksum_sha256)
            sum && sum != Base.encode64(:crypto.hash(:sha256, Map.fetch!(stored, p.part_number)))
          end) ->
            {:error, :invalid_part}

          true ->
            assemble(key, handle, stored, numbers)
        end

      [] ->
        {:error, :no_such_upload}
    end
  end

  defp assemble(key, handle, stored, numbers) do
    written = put(key, numbers |> Enum.map(&Map.fetch!(stored, &1)) |> IO.iodata_to_binary())
    :ets.delete(@multipart_table, handle)
    written
  end

  @impl true
  def abort_multipart_upload(key, upload_id) when is_binary(key) and is_binary(upload_id) do
    ensure_multipart_table()
    :ets.delete(@multipart_table, {:multipart, key, upload_id})
    :ok
  end

  # With a `bucket:` (the staging bucket) like S3: an upload that no longer
  # exists is `{:error, :no_such_upload}`, which the staging cleanup maps to
  # done. The two-argument form keeps its lenient answer for older tests.
  @impl true
  def abort_multipart_upload(key, upload_id, opts)
      when is_binary(key) and is_binary(upload_id) do
    ensure_multipart_table()
    handle = {:multipart, ns(key, opts), upload_id}

    if :ets.member(@multipart_table, handle) do
      :ets.delete(@multipart_table, handle)
      :ok
    else
      {:error, :no_such_upload}
    end
  end

  @impl true
  def list_user_prefixes do
    ensure_table()

    ids =
      :ets.foldl(
        fn {k, _}, acc ->
          case String.split(k, "/", parts: 2) do
            [user_id_str, _rest] ->
              case Ecto.UUID.cast(user_id_str) do
                {:ok, id} -> [id | acc]
                :error -> acc
              end

            _ ->
              acc
          end
        end,
        [],
        @table
      )

    {:ok, Enum.uniq(ids)}
  end
end
