defmodule Engram.Storage.Database do
  @moduledoc """
  Postgres `bytea` storage adapter for the minified self-host stack (#297).

  Opt-in via `STORAGE_BACKEND=database`. Stores attachment bytes in the
  `storage_objects` table keyed by the same `user_id/vault_id/path` storage_key
  the S3 adapter uses, so a self-hoster can drop MinIO. SaaS/prod is unchanged
  (stays `Engram.Storage.S3` on Fly Tigris).

  Values are opaque — the caller already hands `put/3` ciphertext, so at-rest
  encryption is inherited for free. `storage_objects` is intentionally NOT a
  tenant-scoped table (see `Engram.Repo`); scoping is by storage_key prefix,
  matching S3, and these calls run outside any tenant transaction.

  Suited to modest self-host vaults only — large blobs bloat Postgres + WAL
  (bytea TOAST caps ~1 GB/value), which is why bytea was removed for SaaS
  (A.5 / PR #62).
  """

  @behaviour Engram.Storage

  alias Engram.Repo

  # Escape char for LIKE patterns so a storage_key containing `_`/`%` (paths
  # may) is matched literally in delete_prefix/1.
  @like_escape "\\"

  @impl true
  def put(key, binary, _opts \\ []) when is_binary(key) and is_binary(binary) do
    now = DateTime.utc_now(:microsecond)

    _ =
      Repo.query!(
        """
        INSERT INTO storage_objects (storage_key, data, byte_size, inserted_at)
        VALUES ($1, $2, $3, $4)
        ON CONFLICT (storage_key)
        DO UPDATE SET data = EXCLUDED.data, byte_size = EXCLUDED.byte_size
        """,
        [key, binary, byte_size(binary), now]
      )

    :ok
  rescue
    e -> {:error, e}
  end

  @impl true
  def get(key) when is_binary(key) do
    case Repo.query!("SELECT data FROM storage_objects WHERE storage_key = $1", [key]) do
      %{rows: [[data]]} -> {:ok, data}
      %{rows: []} -> {:error, :not_found}
    end
  rescue
    e -> {:error, e}
  end

  # Segmented (v2) attachments are read one segment at a time (the server
  # route writes them here with one `put/3`) and `Storage.presence/1` reads
  # one byte. substring/3 is 1-based; a range past the end answers the bytes there are.
  @impl true
  def get_range(key, offset, length) when is_binary(key) do
    case Repo.query!(
           "SELECT substring(data from $2 for $3) FROM storage_objects WHERE storage_key = $1",
           [key, offset + 1, length]
         ) do
      %{rows: [[data]]} -> {:ok, data}
      %{rows: []} -> {:error, :not_found}
    end
  rescue
    e -> {:error, e}
  end

  # One row per key, no history: the version is the current row.
  @impl true
  def get_range_version(key, _version_id, offset, length), do: get_range(key, offset, length)

  @impl true
  def delete(key) when is_binary(key) do
    _ = Repo.query!("DELETE FROM storage_objects WHERE storage_key = $1", [key])
    :ok
  rescue
    e -> {:error, e}
  end

  @impl true
  def delete_many(keys) when is_list(keys) do
    %{num_rows: count} =
      Repo.query!("DELETE FROM storage_objects WHERE storage_key = ANY($1)", [keys])

    {:ok, count}
  rescue
    e -> {:error, e}
  end

  # Unversioned: a deleted row is gone, there is nothing to restore.
  @impl true
  def list_versions(_prefix, _opts), do: {:error, :unsupported}

  @impl true
  def restore_version(_key, _version_id), do: {:error, :unsupported}

  @impl true
  def delete_prefix(prefix) when is_binary(prefix) and prefix != "" do
    pattern = escape_like(prefix) <> "%"

    # LIKE decides; the byte-wise range (`~>=~`/`~<~`, text_pattern_ops) is
    # what lets storage_objects_storage_key_pattern_index serve it, generic
    # plan included, instead of reading every attachment row.
    %{num_rows: count} =
      case prefix_upper_bound(prefix) do
        {:ok, upper} ->
          Repo.query!(
            "DELETE FROM storage_objects WHERE storage_key LIKE $1 ESCAPE $2 " <>
              "AND storage_key ~>=~ $3 AND storage_key ~<~ $4",
            [pattern, @like_escape, prefix, upper]
          )

        :none ->
          Repo.query!(
            "DELETE FROM storage_objects WHERE storage_key LIKE $1 ESCAPE $2 " <>
              "AND storage_key ~>=~ $3",
            [pattern, @like_escape, prefix]
          )
      end

    {:ok, count}
  rescue
    e -> {:error, e}
  end

  # The smallest string above every string starting with `prefix`, byte-wise:
  # the prefix with its last byte incremented. Only for an ASCII last byte, so
  # the bound stays valid UTF-8; otherwise the range is open above (keys are
  # uuid paths, so in practice the last byte is ASCII).
  defp prefix_upper_bound(prefix) do
    case :binary.last(prefix) do
      b when b < 0x7F -> {:ok, binary_part(prefix, 0, byte_size(prefix) - 1) <> <<b + 1>>}
      _ -> :none
    end
  end

  @impl true
  def selfhost?, do: true

  @impl true
  def multipart?, do: false

  # Multipart upload + presigned URLs are S3-only. Selfhost streams the
  # archive through the controller (see Task 22) and never reaches these
  # callbacks. They raise loudly so a misrouted call surfaces during
  # development instead of silently writing nothing.
  @dialyzer {:nowarn_function,
             sign_url: 2,
             start_multipart: 1,
             start_multipart: 2,
             list_parts: 3,
             upload_part: 4,
             complete_multipart_upload: 3,
             abort_multipart_upload: 2}

  @impl true
  def sign_url(_key, _opts) do
    raise "Engram.Storage.Database.sign_url/2 — selfhost storage cannot presign; stream via controller"
  end

  @impl true
  def presign?, do: false

  @impl true
  def head(key) do
    case Repo.query("SELECT byte_size FROM storage_objects WHERE storage_key = $1", [
           key
         ]) do
      {:ok, %{rows: [[size]]}} -> {:ok, %{size_bytes: size, version_id: nil}}
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def start_multipart(_key) do
    raise "Engram.Storage.Database.start_multipart/1 — selfhost storage does not support multipart upload; stream via controller"
  end

  @impl true
  def start_multipart(_key, _opts) do
    raise "Engram.Storage.Database.start_multipart/2 — selfhost storage does not support multipart upload"
  end

  @impl true
  def list_parts(_key, _upload_id, _opts) do
    raise "Engram.Storage.Database.list_parts/3 — selfhost storage does not support multipart upload"
  end

  @impl true
  def upload_part(_key, _upload_id, _part_number, _chunk) do
    raise "Engram.Storage.Database.upload_part/4 — selfhost storage does not support multipart upload"
  end

  @impl true
  def complete_multipart_upload(_key, _upload_id, _parts) do
    raise "Engram.Storage.Database.complete_multipart_upload/3 — selfhost storage does not support multipart upload"
  end

  @impl true
  def abort_multipart_upload(_key, _upload_id) do
    raise "Engram.Storage.Database.abort_multipart_upload/2 — selfhost storage does not support multipart upload"
  end

  @impl true
  def list_user_prefixes do
    # The first segment, plus the second one under a root: enough to tell
    # whose key it is without reading every key.
    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT split_part(storage_key, '/', 1) || '/' ||
               CASE WHEN split_part(storage_key, '/', 1) || '/' = ANY($1)
                    THEN split_part(storage_key, '/', 2) || '/' ELSE '' END
        FROM storage_objects
        """,
        [Engram.Storage.user_roots()]
      )

    {:ok, for([key] <- rows, id = Engram.Storage.key_user_id(key), uniq: true, do: id)}
  rescue
    e -> {:error, e}
  end

  defp escape_like(value) do
    value
    |> String.replace(@like_escape, @like_escape <> @like_escape)
    |> String.replace("%", @like_escape <> "%")
    |> String.replace("_", @like_escape <> "_")
  end
end
