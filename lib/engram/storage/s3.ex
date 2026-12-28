defmodule Engram.Storage.S3 do
  @moduledoc """
  S3-compatible storage adapter. Works with MinIO (local) and Fly Tigris (prod).
  """

  @behaviour Engram.Storage

  import SweetXml, only: [sigil_x: 2]

  alias Engram.Logger.Metadata

  # `opts[:bucket]` names another bucket (the staged-upload staging bucket,
  # `Engram.Storage.staging_opts/0`); omitted, the attachments bucket.
  defp bucket(opts \\ []), do: opts[:bucket] || Application.fetch_env!(:engram, :storage_bucket)

  @impl true
  def put(key, binary, opts \\ []) do
    content_type = Keyword.get(opts, :content_type, "application/octet-stream")

    case ExAws.S3.put_object(bucket(), key, binary, content_type: content_type)
         |> ExAws.request() do
      {:ok, %{headers: headers}} -> {:ok, header(headers, "x-amz-version-id")}
      {:ok, _} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def get(key) do
    case ExAws.S3.get_object(bucket(), key) |> ExAws.request() do
      {:ok, %{body: body}} -> {:ok, body}
      {:error, {:http_error, 404, _}} -> {:error, :not_found}
      {:error, {:http_error, 404}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def get_range(key, offset, length, opts \\ []) do
    range = "bytes=#{offset}-#{offset + length - 1}"

    case ExAws.S3.get_object(bucket(opts), key, range: range) |> ExAws.request() do
      {:ok, %{body: body}} -> {:ok, body}
      {:error, {:http_error, 404, _}} -> {:error, :not_found}
      {:error, {:http_error, 404}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def get_range_version(key, version_id, offset, length) when is_binary(version_id) do
    range = "bytes=#{offset}-#{offset + length - 1}"

    case ExAws.S3.get_object(bucket(), key, range: range, version_id: version_id)
         |> ExAws.request() do
      {:ok, %{body: body}} -> {:ok, body}
      {:error, {:http_error, 404, _}} -> {:error, :not_found}
      {:error, {:http_error, 404}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def delete(key, opts \\ []) do
    case ExAws.S3.delete_object(bucket(opts), key) |> ExAws.request() do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def delete_prefix(prefix, opts \\ []) when is_binary(prefix) and prefix != "",
    do: delete_prefix_pages(prefix, [], {0, 0}, opts)

  # ListObjects caps a page at 1000 keys; follow the marker (the last key of
  # the page, since NextMarker is only sent with a delimiter) until the
  # listing is no longer truncated. A key S3 refused to delete does not stop
  # the rest, but the answer is then an error: every caller promises that
  # nothing is left under the prefix.
  defp delete_prefix_pages(prefix, marker, {deleted, failed}, opts) do
    case ExAws.S3.list_objects(bucket(opts), [prefix: prefix] ++ marker) |> ExAws.request() do
      {:ok, %{body: %{contents: contents, is_truncated: truncated}}} ->
        keys = Enum.map(contents, & &1.key)

        with {:ok, n} <- delete_many(keys, opts) do
          counts = {deleted + n, failed + length(keys) - n}

          if truncated == "true" and keys != [],
            do: delete_prefix_pages(prefix, [marker: List.last(keys)], counts, opts),
            else: prefix_deleted(counts)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp prefix_deleted({deleted, 0}), do: {:ok, deleted}
  defp prefix_deleted({_deleted, failed}), do: {:error, {:delete_incomplete, failed}}

  @impl true
  def delete_many(keys), do: delete_many(keys, [])

  defp delete_many([], _opts), do: {:ok, 0}

  defp delete_many(keys, opts) do
    case ExAws.S3.delete_multiple_objects(bucket(opts), keys) |> ExAws.request() do
      {:ok, %{body: body}} ->
        # S3 DeleteObjects returns HTTP 200 even when individual keys fail —
        # failures ride the DeleteResult body as <Error> entries (ExAws has
        # no parser for this op, so `body` is the raw XML). Count them so a
        # partial failure is visible instead of reported as a full success.
        case count_delete_errors(body) do
          0 ->
            {:ok, length(keys)}

          error_count ->
            require Logger

            Logger.error(
              "S3.delete_many partial failure",
              Metadata.with_category(:error, :sync,
                key_count: length(keys),
                error_count: error_count
              )
            )

            {:ok, length(keys) - error_count}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Per-key failures in a DeleteResult body look like
  # <Error><Key>..</Key><Code>..</Code><Message>..</Message></Error>.
  defp count_delete_errors(xml) when is_binary(xml) do
    length(String.split(xml, "<Error>")) - 1
  end

  defp count_delete_errors(_), do: 0

  @impl true
  def list_versions(prefix, opts) when is_binary(prefix) and prefix != "" do
    marker = Keyword.get(opts, :marker) || []
    params = [prefix: prefix, max_keys: Keyword.get(opts, :max_keys, 1_000)] ++ marker
    # Parsed here: ExAws's parser crashes on an entry with no <Owner>.
    op = %{ExAws.S3.list_object_versions(bucket(), params) | parser: & &1}

    case ExAws.request(op) do
      {:ok, %{body: xml}} ->
        page = parse_versions(xml)

        next =
          if page.truncated?,
            do: [key_marker: page.next_key, version_id_marker: page.next_version]

        {:ok, page.versions, next}

      # Unsupported, not a failure to retry: S3-compatible stores without
      # versioning (Cloudflare R2, some MinIO modes) answer 501, and a role
      # without s3:ListBucketVersions (self-host, staging) answers 403
      # AccessDenied. Any other 403 (a bad signature) stays an error.
      {:error, {:http_error, 501, _}} ->
        {:error, {:unsupported, :not_implemented}}

      {:error, {:http_error, 403, %{body: body}} = reason} ->
        if is_binary(body) and body =~ "<Code>AccessDenied</Code>",
          do: {:error, {:unsupported, :access_denied}},
          else: {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_versions(xml) do
    entry = [
      key: ~x"./Key/text()"s,
      version_id: ~x"./VersionId/text()"s,
      is_latest: ~x"./IsLatest/text()"s,
      # ISO 8601 UTC, all the same width, so string order is time order.
      last_modified: ~x"./LastModified/text()"s
    ]

    page =
      SweetXml.xpath(xml, ~x"//ListVersionsResult",
        truncated: ~x"./IsTruncated/text()"s,
        next_key: ~x"./NextKeyMarker/text()"s,
        next_version: ~x"./NextVersionIdMarker/text()"s,
        versions: [~x"./Version"l | entry],
        markers: [~x"./DeleteMarker"l | entry]
      )

    %{
      truncated?: page.truncated == "true",
      next_key: page.next_key,
      next_version: page.next_version,
      versions:
        Enum.map(page.versions, &version(&1, false)) ++ Enum.map(page.markers, &version(&1, true))
    }
  end

  defp version(v, marker?),
    do: %{
      key: v.key,
      version_id: v.version_id,
      last_modified: v.last_modified,
      latest?: v.is_latest == "true",
      delete_marker?: marker?
    }

  # CopyObject onto the same key, built by hand: `ExAws.S3.put_object_copy/5`
  # URL-encodes the whole source, so a `?versionId=` cannot be passed. Keys
  # are `<uuid>/<uuid>/objects/<uuid>`, so segment-encoding them is exact.
  # One CopyObject handles up to 5 GB, above any attachment size cap.
  @impl true
  def restore_version(key, version_id) do
    source =
      "/" <>
        Engram.Notes.PathSanitizer.url_encode(bucket() <> "/" <> key) <>
        "?versionId=" <> URI.encode_www_form(version_id)

    %ExAws.Operation.S3{
      http_method: :put,
      bucket: bucket(),
      path: key,
      headers: %{"x-amz-copy-source" => source}
    }
    |> ExAws.request()
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def list_user_prefixes do
    Engram.Storage.user_roots()
    |> Enum.reduce_while({:ok, MapSet.new()}, fn root, {:ok, ids} ->
      case collect_user_ids(root, "", ids) do
        {:ok, _ids} = ok -> {:cont, ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, MapSet.to_list(ids)}
      {:error, _reason} = error -> error
    end
  end

  # One root, a page of up to 1,000 prefixes at a time, keeping only the ids.
  # A failed page fails the whole list: the orphan sweep deletes by it.
  defp collect_user_ids(root, marker, ids) do
    opts =
      [delimiter: "/", prefix: root, marker: marker]
      |> Enum.reject(fn {_name, value} -> value == "" end)

    with {:ok, %{body: body}} <- ExAws.S3.list_objects(bucket(), opts) |> ExAws.request() do
      ids =
        for %{prefix: prefix} <- body.common_prefixes,
            id = Engram.Storage.key_user_id(prefix),
            into: ids,
            do: id

      cond do
        body.is_truncated != "true" -> {:ok, ids}
        # S3 lists in key order, so a marker that is not past the last one
        # (or is absent) would read the same page forever.
        body.next_marker > marker -> collect_user_ids(root, body.next_marker, ids)
        true -> {:error, :listing_did_not_advance}
      end
    end
  end

  @impl true
  def selfhost?, do: false

  @impl true
  def multipart?, do: true

  @impl true
  def presign?, do: true

  # `method` (default `:get`), `query` (extra signed query parameters, such
  # as an UploadPart's `partNumber` and `uploadId`), `headers` (signed
  # headers the request must then carry with exactly these values, so a
  # signed `content-length` and `x-amz-checksum-sha256` pin a part's size
  # and bytes) and `version_id` (a GET of one object version).
  @impl true
  def sign_url(key, opts) when is_binary(key) and is_list(opts) do
    ttl = Keyword.fetch!(opts, :ttl)
    version = if v = opts[:version_id], do: [{"versionId", v}], else: []

    {:ok, url} =
      ExAws.Config.new(:s3)
      |> ExAws.S3.presigned_url(Keyword.get(opts, :method, :get), bucket(opts), key,
        expires_in: ttl,
        query_params: Keyword.get(opts, :query, []) ++ version,
        headers: Keyword.get(opts, :headers, [])
      )

    url
  end

  @doc """
  The origin (`scheme://host[:port]`) of every URL `sign_url/2` presigns:
  path style, so one origin per endpoint whatever the bucket. The web app's
  CSP `connect-src` lists it (`EngramWeb.CSP`), so the browser may PUT and
  GET direct attachment parts. Read from config only, no credentials.
  """
  @spec presign_origin() :: String.t()
  def presign_origin do
    c = ExAws.Config.build_base(:s3)
    scheme = c |> Map.get(:scheme, "https://") |> String.trim_trailing("://")
    port = c[:port]

    default? =
      port in [nil, ""] or {scheme, to_string(port)} in [{"https", "443"}, {"http", "80"}]

    "#{scheme}://#{c[:host]}" <> if(default?, do: "", else: ":#{port}")
  end

  @doc """
  The presigned bucket root (`presign_origin/0` plus `/<bucket>/`). The MCP
  upload widget probes it for CORS before it spends a single-use link: S3
  applies a bucket's CORS rules only under that bucket's path, so a probe of
  the bare origin gets a 403 preflight with no CORS headers and always
  fails. An unsigned PUT here is a CreateBucket, which an anonymous caller
  can never perform, so the probe writes nothing. Config only.
  """
  @spec presign_bucket_url() :: String.t()
  def presign_bucket_url, do: "#{presign_origin()}/#{URI.encode(bucket())}/"

  @impl true
  def start_multipart(key) when is_binary(key), do: start_multipart(key, [])

  # `checksum: :sha256` opens the upload with `ChecksumAlgorithm=SHA256`, so
  # each part must carry (and S3 checks) its SHA-256, and the complete must
  # name every part's checksum (F7). ExAws 2.6.1 takes the header as is.
  @impl true
  def start_multipart(key, opts) when is_binary(key) and is_list(opts) do
    op = ExAws.S3.initiate_multipart_upload(bucket(opts), key)

    op =
      if opts[:checksum] == :sha256,
        do: %{op | headers: Map.put(op.headers, "x-amz-checksum-algorithm", "SHA256")},
        else: op

    case ExAws.request(op) do
      {:ok, %{body: %{upload_id: upload_id}}} when is_binary(upload_id) and upload_id != "" ->
        {:ok, upload_id}

      {:ok, other} ->
        {:error, {:no_upload_id, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ExAws 2.6.1's `list_parts` parser drops `ChecksumSHA256` (F10): parsed
  # here. One page of at most 1,000 parts.
  @impl true
  def list_parts(key, upload_id, opts) when is_binary(key) and is_binary(upload_id) do
    params =
      %{"uploadId" => upload_id, "max-parts" => "1000"}
      |> then(fn p ->
        if m = opts[:marker], do: Map.put(p, "part-number-marker", to_string(m)), else: p
      end)

    %ExAws.Operation.S3{http_method: :get, bucket: bucket(opts), path: key, params: params}
    |> ExAws.request()
    |> case do
      {:ok, %{body: xml}} when is_binary(xml) -> {:ok, parse_parts(xml)}
      {:error, {:http_error, 404, _}} -> {:error, :no_such_upload}
      {:error, reason} -> {:error, reason}
    end
    |> case do
      {:ok, {parts, next}} -> {:ok, parts, next}
      err -> err
    end
  end

  defp parse_parts(xml) do
    page =
      SweetXml.xpath(xml, ~x"//ListPartsResult",
        truncated: ~x"./IsTruncated/text()"s,
        next: ~x"./NextPartNumberMarker/text()"s,
        parts: [
          ~x"./Part"l,
          part_number: ~x"./PartNumber/text()"s,
          etag: ~x"./ETag/text()"s,
          size: ~x"./Size/text()"s,
          checksum_sha256: ~x"./ChecksumSHA256/text()"s
        ]
      )

    parts =
      for p <- page.parts do
        %{
          part_number: String.to_integer(p.part_number),
          etag: p.etag,
          size: String.to_integer(p.size),
          checksum_sha256: if(p.checksum_sha256 == "", do: nil, else: p.checksum_sha256)
        }
      end

    next = if page.truncated == "true" and page.next != "", do: String.to_integer(page.next)
    {parts, next}
  end

  @impl true
  def head(key) when is_binary(key) do
    case ExAws.S3.head_object(bucket(), key) |> ExAws.request() do
      {:ok, %{headers: headers}} ->
        size = header(headers, "content-length")

        {:ok,
         %{
           size_bytes: if(size, do: String.to_integer(size)),
           version_id: header(headers, "x-amz-version-id")
         }}

      {:error, {:http_error, 404, _}} ->
        {:error, :not_found}

      {:error, {:http_error, 404}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `checksum_sha256:` (base64) sends the part's SHA-256: an upload started
  # with `checksum: :sha256` refuses a part without one (spec 2026-12-18
  # section 5 step 3).
  @impl true
  def upload_part(key, upload_id, part_number, chunk, opts \\ [])
      when is_binary(key) and is_binary(upload_id) and is_integer(part_number) and
             part_number > 0 and is_binary(chunk) and is_list(opts) do
    op = ExAws.S3.upload_part(bucket(opts), key, upload_id, part_number, chunk)

    op =
      case opts[:checksum_sha256] do
        nil -> op
        sum -> %{op | headers: Map.put(op.headers, "x-amz-checksum-sha256", sum)}
      end

    case ExAws.request(op) do
      {:ok, %{headers: headers}} ->
        case fetch_etag(headers) do
          nil -> {:error, :no_etag}
          etag -> {:ok, etag}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def complete_multipart_upload(key, upload_id, parts, opts \\ [])
      when is_binary(key) and is_binary(upload_id) and is_list(parts) do
    sorted = Enum.sort_by(parts, & &1.part_number)

    op =
      if Enum.any?(sorted, &Map.get(&1, :checksum_sha256)),
        do: checksummed_complete(key, upload_id, sorted, opts),
        else:
          ExAws.S3.complete_multipart_upload(
            bucket(opts),
            key,
            upload_id,
            Enum.map(sorted, &{&1.part_number, &1.etag})
          )

    case ExAws.request(op) do
      # S3 can answer 200 and put the failure in the body (the checksummed
      # op has no parser, so its body is the raw XML).
      {:ok, %{body: "<" <> _ = body} = resp} ->
        if body =~ "<Error>",
          do: {:error, {:complete_failed, error_code(body)}},
          else: {:ok, header(Map.get(resp, :headers), "x-amz-version-id")}

      {:ok, %{headers: headers}} ->
        {:ok, header(headers, "x-amz-version-id")}

      {:ok, _} ->
        {:ok, nil}

      {:error, {:http_error, 404, _}} ->
        {:error, :no_such_upload}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ExAws 2.6.1's `complete_multipart_upload` sends number and ETag only
  # (F10): a checksummed upload needs each part's `ChecksumSHA256` too.
  defp checksummed_complete(key, upload_id, parts, opts) do
    xml =
      [
        "<CompleteMultipartUpload>",
        Enum.map(parts, fn p ->
          [
            "<Part><PartNumber>",
            Integer.to_string(p.part_number),
            "</PartNumber><ETag>",
            p.etag,
            "</ETag><ChecksumSHA256>",
            p.checksum_sha256,
            "</ChecksumSHA256></Part>"
          ]
        end),
        "</CompleteMultipartUpload>"
      ]
      |> IO.iodata_to_binary()

    %ExAws.Operation.S3{
      http_method: :post,
      bucket: bucket(opts),
      path: key,
      params: %{"uploadId" => upload_id},
      body: xml
    }
  end

  defp error_code(xml) do
    case Regex.run(~r{<Code>([^<]*)</Code>}, xml) do
      [_, code] -> code
      _ -> "unknown"
    end
  end

  @impl true
  def abort_multipart_upload(key, upload_id, opts \\ [])
      when is_binary(key) and is_binary(upload_id) do
    case ExAws.S3.abort_multipart_upload(bucket(opts), key, upload_id) |> ExAws.request() do
      {:ok, _} -> :ok
      {:error, {:http_error, 404, _}} -> {:error, :no_such_upload}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_etag(headers), do: header(headers, "etag")

  # A response header by lowercase name, or nil.
  defp header(headers, name) when is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == name, do: v
    end)
  end

  defp header(_headers, _name), do: nil
end
