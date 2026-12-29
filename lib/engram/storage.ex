defmodule Engram.Storage do
  @moduledoc """
  Behaviour for S3-compatible file storage backends (MinIO local, Tigris prod).
  Every key embeds the owning user id; `user_prefixes/1` lists where.
  """

  # Top-level trees that hold per-user blobs outside `<user_id>/`. Neither
  # can equal a UUID.
  @exports_root "exports/"
  @revisions_root "revisions/"
  @user_roots [@exports_root, @revisions_root]

  @doc """
  Stores `binary` at `key`. `{:ok, version_id}` names the object version a
  versioned bucket wrote (nil when it reported none); `:ok` is the same
  as `{:ok, nil}`. Read it through `written_version/1`.
  """
  @callback put(key :: String.t(), binary :: binary(), opts :: keyword()) ::
              :ok | {:ok, String.t() | nil} | {:error, term()}

  @callback get(key :: String.t()) ::
              {:ok, binary()} | {:error, :not_found | term()}

  @doc """
  Reads `length` bytes of `key` starting at byte `offset` (an S3 ranged GET).
  Lets a segmented (format v2) attachment be read one segment at a time.
  """
  @callback get_range(key :: String.t(), offset :: non_neg_integer(), length :: pos_integer()) ::
              {:ok, binary()} | {:error, :not_found | term()}

  @doc """
  `get_range/3` with options: `bucket:` reads another bucket than the
  attachments one (the staged-upload staging bucket, `staging_opts/0`).
  The same `bucket:` option is taken by `delete/2`, `delete_prefix/2`,
  `start_multipart/2`, `sign_url/2`, `list_parts/3`, `upload_part/5`,
  `complete_multipart_upload/4` and `abort_multipart_upload/3`; omitted, it
  is the attachments bucket. One adapter, not a second one per bucket.
  """
  @callback get_range(
              key :: String.t(),
              offset :: non_neg_integer(),
              length :: pos_integer(),
              opts :: keyword()
            ) :: {:ok, binary()} | {:error, :not_found | term()}

  @doc """
  `get_range/3` of one object version (`GetObject` with `versionId`), so a
  reader pinned to the version a row recorded never reads a newer write.
  An adapter without versions ignores `version_id`.
  """
  @callback get_range_version(
              key :: String.t(),
              version_id :: String.t(),
              offset :: non_neg_integer(),
              length :: pos_integer()
            ) :: {:ok, binary()} | {:error, :not_found | term()}

  @callback delete(key :: String.t()) ::
              :ok | {:error, term()}

  @doc "`delete/1` with options (`bucket:`, see `get_range/4`). A missing key is `:ok`."
  @callback delete(key :: String.t(), opts :: keyword()) :: :ok | {:error, term()}

  @doc """
  Deletes many objects in one backend round trip where the backend supports
  it (S3 `DeleteObjects`). Used by `Engram.Attachments.batch_delete/3` so a
  500-path batch doesn't issue 500 sequential DELETE calls. Best-effort like
  `delete/1` — callers treat failure as a zombie-blob warning, never data loss.
  """
  @callback delete_many(keys :: [String.t()]) ::
              {:ok, non_neg_integer()} | {:error, term()}

  @typedoc """
  One entry of a versioned bucket's history. `last_modified` orders a key's
  entries (newest is greatest); `latest?` marks the current one.
  """
  @type version :: %{
          key: String.t(),
          version_id: String.t(),
          last_modified: term(),
          latest?: boolean(),
          delete_marker?: boolean()
        }

  @doc """
  One page of the versions and delete markers under `prefix` (S3
  `ListObjectVersions`), at most `opts[:max_keys]` (default 1,000) entries,
  in key order. Returns the page and the `next` marker to pass back as
  `opts[:marker]`, or nil on the last page. A key's entries may span two
  pages. Used by `Engram.Workers.ReconcileAttachmentBlobs` to find a live
  row's blob behind a delete marker, a page at a time. `{:error,
  :unsupported}` (or `{:error, {:unsupported, reason}}`) when versions cannot
  be listed here at all, which makes the reconciler a no-op: a backend
  without versioning, or a role without the list permission.
  """
  @callback list_versions(prefix :: String.t(), opts :: keyword()) ::
              {:ok, [version()], next :: term() | nil}
              | {:error, :unsupported | {:unsupported, atom()} | term()}

  @doc """
  Makes `version_id` of `key` its current version again by copying it on top
  (a new version). Never deletes a version or marker, so the app needs no
  permanent-delete permission. `{:ok, version_id}` names the new version, as
  `put/3` does (read it through `written_version/1`): the row must be pinned
  to it (`Engram.Attachments.pin_version/5`), because the old one expires.
  """
  @callback restore_version(key :: String.t(), version_id :: String.t()) ::
              :ok | {:ok, String.t() | nil} | {:error, :unsupported | term()}

  @doc """
  Deletes every object under `prefix`. `{:ok, count}` means nothing is left:
  a key the backend refused to delete makes it `{:error, {:delete_incomplete,
  failed}}`, after the others were deleted.
  """
  @callback delete_prefix(prefix :: String.t()) ::
              {:ok, non_neg_integer()} | {:error, term()}

  @doc "`delete_prefix/1` with options (`bucket:`, see `get_range/4`)."
  @callback delete_prefix(prefix :: String.t(), opts :: keyword()) ::
              {:ok, non_neg_integer()} | {:error, term()}

  @doc """
  The id of every user with a blob under any of `user_roots/0`, each once.
  Used by `Engram.Workers.OrphanSweep` to diff against the live users table
  without listing every blob. All or nothing: a listing that could not be
  read to its end is an error, never a shorter list.
  """
  @callback list_user_prefixes() ::
              {:ok, [String.t()]} | {:error, term()}

  @doc """
  Whether this adapter is a self-host backend that cannot mint pre-signed
  download URLs (Postgres `bytea`; anything that requires the application
  process to stream bytes itself). Used by `Engram.Accounts.Export` to
  decide between handing the client a URL vs streaming via the controller.

  The S3 adapter returns `false` even when fronted by self-host MinIO —
  presigning works there. Only adapters that genuinely cannot presign
  (`Database`, in-memory test stub) return `true`.
  """
  @callback selfhost?() :: boolean()

  @doc """
  Mint a short-lived signed URL for `key`. Required `:ttl` option (seconds)
  bounds the URL's lifetime. Optional: `:method` (default `:get`),
  `:query` (extra signed query parameters), `:headers` (headers signed into
  the URL, which the request must then send with exactly those values) and
  `:version_id` (a GET pinned to one object version). Only callable where
  `presign?/0` is true; other adapters raise.
  """
  @callback sign_url(key :: String.t(), opts :: keyword()) :: String.t()

  @doc """
  Whether `sign_url/2` mints URLs a client can transfer bytes with (direct
  attachment transfer, Engram #2896). False for a store the application
  must stream itself (Postgres `bytea`).
  """
  @callback presign?() :: boolean()

  @doc """
  The size and current version of `key` (S3 `HeadObject`), or
  `{:error, :not_found}`.
  """
  @callback head(key :: String.t()) ::
              {:ok, %{size_bytes: non_neg_integer() | nil, version_id: String.t() | nil}}
              | {:error, :not_found | term()}

  # ── Multipart upload ────────────────────────────────────────────────
  #
  # Used by `Engram.Accounts.Export.Streamer` to stream account-export
  # archives into S3 without ever buffering a whole part in memory. The
  # part list returned by `complete_multipart_upload/3` is a list of
  # `%{part_number: integer, etag: binary}` maps in ascending part order,
  # plus `checksum_sha256` (base64) for an upload started with
  # `checksum: :sha256`. A completed or aborted upload is
  # `{:error, :no_such_upload}`.
  #
  # `Database` raises on the multipart calls: `Engram.Accounts.Export.Store`
  # writes an export there as numbered chunk objects instead.

  @callback start_multipart(key :: String.t()) ::
              {:ok, upload_id :: String.t()} | {:error, term()}

  @doc """
  `start_multipart/1` with options: `checksum: :sha256` opens the upload
  with `ChecksumAlgorithm=SHA256`, so every part carries its SHA-256 and
  the complete names each part's checksum.
  """
  @callback start_multipart(key :: String.t(), opts :: keyword()) ::
              {:ok, upload_id :: String.t()} | {:error, term()}

  @doc """
  One page (at most 1,000) of the parts a multipart upload holds, in part
  order: `%{part_number, etag, size, checksum_sha256}` each, and the
  `next` marker to pass back as `opts[:marker]`, or nil on the last page.
  `{:error, :no_such_upload}` once it was completed or aborted.
  """
  @callback list_parts(key :: String.t(), upload_id :: String.t(), opts :: keyword()) ::
              {:ok, [map()], next :: pos_integer() | nil}
              | {:error, :no_such_upload | term()}

  @callback upload_part(
              key :: String.t(),
              upload_id :: String.t(),
              part_number :: pos_integer(),
              chunk :: binary()
            ) :: {:ok, etag :: String.t()} | {:error, term()}

  @doc """
  `upload_part/4` with options: `checksum_sha256:` (base64) sends the
  part's SHA-256, which an upload started with `checksum: :sha256`
  requires; `bucket:` as in `get_range/4`.
  """
  @callback upload_part(
              key :: String.t(),
              upload_id :: String.t(),
              part_number :: pos_integer(),
              chunk :: binary(),
              opts :: keyword()
            ) :: {:ok, etag :: String.t()} | {:error, term()}

  @callback complete_multipart_upload(
              key :: String.t(),
              upload_id :: String.t(),
              parts :: [map()]
            ) :: :ok | {:ok, version_id :: String.t() | nil} | {:error, term()}

  @doc "`complete_multipart_upload/3` with options (`bucket:`, see `get_range/4`)."
  @callback complete_multipart_upload(
              key :: String.t(),
              upload_id :: String.t(),
              parts :: [map()],
              opts :: keyword()
            ) :: :ok | {:ok, version_id :: String.t() | nil} | {:error, term()}

  @callback abort_multipart_upload(key :: String.t(), upload_id :: String.t()) ::
              :ok | {:error, term()}

  @doc """
  `abort_multipart_upload/2` with options (`bucket:`, see `get_range/4`).
  `{:error, :no_such_upload}` for an upload that no longer exists.
  """
  @callback abort_multipart_upload(key :: String.t(), upload_id :: String.t(), opts :: keyword()) ::
              :ok | {:error, term()}

  # The per-bucket arities: only adapters that can host the staging bucket
  # (S3, and the test adapter) implement them; `staging_bucket/0` is nil
  # elsewhere, so nothing calls them there.
  @optional_callbacks get_range: 4,
                      delete: 2,
                      delete_prefix: 2,
                      upload_part: 5,
                      complete_multipart_upload: 4,
                      abort_multipart_upload: 3

  @doc """
  Whether this adapter supports the multipart calls above. Gates the chunked
  attachment upload feature advertised to clients; `Database` cannot, so a
  self-host on Postgres keeps single-request uploads.
  """
  @callback multipart?() :: boolean()

  @doc """
  The version a write (`put/3`, `complete_multipart_upload/3`) reported:
  `{:ok, version_id | nil}`, or its error unchanged.
  """
  @spec written_version(:ok | {:ok, String.t() | nil} | {:error, term()}) ::
          {:ok, String.t() | nil} | {:error, term()}
  def written_version(:ok), do: {:ok, nil}

  def written_version({:ok, version}) when is_binary(version) or is_nil(version),
    do: {:ok, version}

  def written_version({:error, _} = err), do: err

  @doc """
  `get_range/3` of `key`, pinned to `version_id` when the row recorded one.
  """
  @spec read_range(String.t(), String.t() | nil, non_neg_integer(), pos_integer(), module()) ::
          {:ok, binary()} | {:error, term()}
  def read_range(key, version_id, offset, length, adapter \\ adapter())
  def read_range(key, nil, offset, length, adapter), do: adapter.get_range(key, offset, length)

  def read_range(key, version_id, offset, length, adapter),
    do: adapter.get_range_version(key, version_id, offset, length)

  @doc """
  The private staging bucket staged (MCP) uploads PUT plaintext into, or nil
  when `STORAGE_STAGING_BUCKET` is unset (self-host, local adapters): then
  staged uploads are off entirely (spec 2026-12-18 section 9). Never in
  `user_prefixes/1`, which lists the attachments bucket's roots.
  """
  @spec staging_bucket() :: String.t() | nil
  def staging_bucket do
    case Application.get_env(:engram, :storage_staging_bucket) do
      b when is_binary(b) and b != "" -> b
      _ -> nil
    end
  end

  @doc """
  The staging bucket's key for one staged session: `<user_id>/<upload_id>`,
  UUID segments only (no names in keys, URLs or access logs).
  """
  @spec staging_key(String.t(), String.t()) :: String.t()
  def staging_key(user_id, upload_id) do
    {:ok, user_id} = Ecto.UUID.cast(user_id)
    {:ok, upload_id} = Ecto.UUID.cast(upload_id)
    "#{user_id}/#{upload_id}"
  end

  @doc """
  A new staging-bucket key for one decrypted download copy
  (`Engram.Attachments.DownloadCopies`): `<user_id>/downloads/<random>`, 256
  random bits, so holding one URL says nothing about another. Under the
  user's prefix, which account delete wipes; `downloads/` is what the bucket
  policy lets a presigned GET read, never an uploaded part.
  """
  @spec download_copy_key(String.t()) :: String.t()
  def download_copy_key(user_id) do
    {:ok, user_id} = Ecto.UUID.cast(user_id)
    "#{user_id}/downloads/#{Engram.Crypto.OneTimeToken.raw()}"
  end

  @doc """
  The adapter options every staging-bucket call carries (`bucket:`). Raises
  when no staging bucket is configured: a staging key must never reach the
  attachments bucket.
  """
  @spec staging_opts() :: keyword()
  def staging_opts do
    case staging_bucket() do
      nil -> raise ArgumentError, "no staging bucket configured"
      b -> [bucket: b]
    end
  end

  # S3 `DeleteObjects` takes at most this many keys, and no adapter chunks.
  @delete_keys_max 1_000

  @doc "Most keys one `delete_keys/1` call may carry."
  def delete_keys_max, do: @delete_keys_max

  @doc """
  Deletes `keys` (at most `delete_keys_max/0`) in one adapter call. If that
  call deleted only some, falls back to one call per key, so the good ones
  still count; if it failed outright every key failed, untried (storage is
  down, and each try would wait out its retries). Returns the keys whose blob
  is gone and each failure. A client that raises is the caller's to rescue.
  """
  @spec delete_keys([String.t()]) :: {MapSet.t(String.t()), [{String.t(), term()}]}
  def delete_keys([]), do: {MapSet.new(), []}

  def delete_keys(keys) when length(keys) <= @delete_keys_max do
    keys = Enum.uniq(keys)

    case adapter().delete_many(keys) do
      {:ok, n} when n == length(keys) ->
        {MapSet.new(keys), []}

      {:error, reason} ->
        {MapSet.new(), Enum.map(keys, &{&1, reason})}

      {:ok, _some} ->
        results = Enum.map(keys, &{&1, adapter().delete(&1)})

        {for({key, :ok} <- results, into: MapSet.new(), do: key),
         for({key, {:error, reason}} <- results, do: {key, reason})}
    end
  end

  @doc """
  The bucket account exports are written to (`STORAGE_EXPORT_BUCKET`), or nil
  for the attachments bucket (self-host and dev). The attachments bucket keeps
  deleted versions for weeks in prod, so an archive deleted there is still
  recoverable: SaaS needs this bucket, unversioned
  (`Engram.Accounts.Export.enabled?/0` refuses without it).
  """
  @spec export_bucket() :: String.t() | nil
  def export_bucket do
    case Application.get_env(:engram, :storage_export_bucket) do
      b when is_binary(b) and b != "" -> b
      _ -> nil
    end
  end

  @doc "Returns the configured storage adapter module."
  def adapter, do: Application.get_env(:engram, :storage, __MODULE__.S3)

  @doc """
  Whether `key` holds an object: `:present`, `:missing`, or `{:error, reason}`
  when the store could not answer. An error is "unknown", never "missing":
  a caller that read it as absent finalized rows whose blob was still there
  (#2233). The one presence check; there is no boolean `exists?`.

  A one-byte ranged GET, on any adapter. A 0-byte object cannot serve byte 0:
  S3 answers 416 InvalidRange. It exists, so it is present. Sealed objects are
  never empty; this keeps the edge from reading as a failure.

  `version_id` pins the probe to one object version (`read_range/5`), as a
  reader that recorded it does; nil probes the current object.
  """
  @spec presence(String.t(), module(), String.t() | nil) ::
          :present | :missing | {:error, term()}
  def presence(key, adapter \\ adapter(), version_id \\ nil) when is_binary(key) do
    case read_range(key, version_id, 0, 1, adapter) do
      {:ok, _} -> :present
      {:error, :not_found} -> :missing
      {:error, {:http_error, 416, _}} -> :present
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Build an attachment blob key from a UUID: a fresh one per stored blob
  (single-request writes) or the upload id (chunked uploads), never the
  path. Decoupled from the mutable vault path so move/rename never relocates
  the blob; fresh per write so a write never clobbers a blob a live row still
  reads. Readers always go through the row's `storage_key`.

  This is the only key builder for attachments; `revision_key/4` below is the only one for note versions. `key/3`, which produced
  `"user/vault/<cleartext path>"`, is deleted — a storage key ends up in the S3
  URL and therefore in S3 access logs, CDN logs and bucket listings, none of
  which any control in this codebase can reach, so the path must not be in the
  key at all.

  Prod was counted on 2026-08-17 before that deletion shipped: 129 attachments
  across 6 tenants, ALL UUID-keyed, zero path-derived and zero NULL. So there
  is no legacy population to migrate; the previous note here, that "legacy rows
  keep their path-derived `storage_key`", described rows that do not exist.
  """
  def object_key(user_id, vault_id, att_id)
      when is_binary(user_id) and is_binary(vault_id) and is_binary(att_id) and att_id != "" do
    "#{user_id}/#{vault_id}/objects/#{att_id}"
  end

  @doc """
  Storage key for a note version's blob (#1710).

  Top-level `revisions/` rather than under `<user_id>/`: S3 lifecycle filters
  only match from the start of a key, and the bucket keeps noncurrent versions,
  so this object class needs its own rule (#1714), the same way `exports/`
  has one. Every segment is a UUID, so no plaintext reaches storage URLs or
  access logs, and `revisions` can never equal a user id, so these keys cannot
  collide with `<user_id>/<vault_id>/objects/...`.
  """
  def revision_key(user_id, vault_id, note_id, revision_id)
      when is_binary(user_id) and is_binary(vault_id) and is_binary(note_id) and
             is_binary(revision_id) do
    "#{@revisions_root}#{user_id}/#{vault_id}/#{note_id}/#{revision_id}"
  end

  @doc """
  Storage key for one part of a data export zip.
  """
  def export_key(user_id, export_id, vault_id, idx, of)
      when is_binary(user_id) and is_binary(export_id) and is_binary(vault_id) do
    "#{@exports_root}#{user_id}/#{export_id}/#{vault_id}.part-#{idx}of#{of}.zip"
  end

  @doc """
  The prefix of one user's exports, or of one export: every `export_key/5`
  under it. Casts both ids, as `user_prefixes/1` does, so a delete by it can
  never widen.
  """
  @spec export_prefix(String.t(), String.t() | nil) :: String.t()
  def export_prefix(user_id, export_id \\ nil) do
    {:ok, user_id} = Ecto.UUID.cast(user_id)

    if export_id do
      {:ok, export_id} = Ecto.UUID.cast(export_id)
      "#{@exports_root}#{user_id}/#{export_id}/"
    else
      "#{@exports_root}#{user_id}/"
    end
  end

  @doc """
  The roots a user id sits directly under: `exports/`, `revisions/` and `""`
  (attachments), which stays last (see `delete_user_blobs/2`).
  """
  @spec user_roots() :: [String.t()]
  def user_roots, do: @user_roots ++ [""]

  @doc """
  The user id a key or listed prefix belongs to (the reverse of
  `user_prefixes/1`), or nil when it is no user's.
  """
  @spec key_user_id(String.t()) :: String.t() | nil
  def key_user_id(@exports_root <> rest), do: first_segment_id(rest)
  def key_user_id(@revisions_root <> rest), do: first_segment_id(rest)
  def key_user_id(key) when is_binary(key), do: first_segment_id(key)

  # 36 bytes: see `user_prefixes/1`, which raises on any other id.
  defp first_segment_id(key) do
    with [segment, _rest] when byte_size(segment) == 36 <- String.split(key, "/", parts: 2),
         {:ok, id} <- Ecto.UUID.cast(segment) do
      id
    else
      _ -> nil
    end
  end

  @doc """
  Every storage prefix that holds one user's blobs: the top-level `exports/`
  and `revisions/` trees, then attachments under `<user_id>/`, always last
  (see `delete_user_blobs/2`). The only list account hard-delete wipes, so a
  new per-user key class must add its root here (the `user_prefixes/1` test
  checks every key builder above is covered).

  Callers pass the result to `delete_prefix/1`, so it must never widen past
  this user: the id has to cast as a UUID (nil, "" and "/" raise rather
  than produce `"exports/"`), and every prefix ends in "/" so it cannot
  match a longer id.
  """
  # 36 bytes: only the hex text form. `Ecto.UUID.cast/1` also takes a raw
  # 16-byte binary, which would turn arbitrary bytes into someone's id.
  def user_prefixes(user_id) when is_binary(user_id) and byte_size(user_id) == 36 do
    case Ecto.UUID.cast(user_id) do
      {:ok, id} ->
        Enum.map(user_roots(), &"#{&1}#{id}/")

      :error ->
        raise FunctionClauseError, module: __MODULE__, function: :user_prefixes, arity: 1
    end
  end

  @doc """
  Deletes every blob of one user: each of `user_prefixes/1` through `delete`
  (default: the adapter's `delete_prefix/1`), stopping at the first failure.
  Returns `{:ok, count}` or `{:error, prefix, reason}`.

  `<user_id>/` goes last, only once the rest are gone. The orphan sweep finds
  a departed user by any prefix that is left, so a failed one is retried.
  """
  def delete_user_blobs(user_id, delete \\ &adapter_delete_prefix/1) do
    user_id
    |> user_prefixes()
    |> Enum.reduce_while({:ok, 0}, fn prefix, {:ok, n} ->
      case delete.(prefix) do
        {:ok, count} -> {:cont, {:ok, n + count}}
        {:error, reason} -> {:halt, {:error, prefix, reason}}
      end
    end)
  end

  defp adapter_delete_prefix(prefix), do: adapter().delete_prefix(prefix)
end
