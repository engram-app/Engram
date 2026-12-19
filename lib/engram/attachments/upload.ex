defmodule Engram.Attachments.Upload do
  @moduledoc """
  One in-flight chunked attachment upload (`Engram.Attachments.Uploads`).
  The row id is the `upload_id` bound into every segment's AAD.
  """
  use Engram.Schema
  import Ecto.Changeset

  alias Engram.FileTime

  @type t :: %__MODULE__{}

  @fields [
    :user_id,
    :vault_id,
    :attachment_id,
    :path_hmac,
    :path_ciphertext,
    :path_nonce,
    :mime_type,
    :size_bytes,
    :mtime,
    :part_size,
    :part_count,
    :storage_key,
    :s3_upload_id,
    :wrapped_file_key,
    :file_key_nonce,
    :dek_version,
    :direct,
    :format,
    :part_plan,
    :sealed_size,
    :segment_index,
    :server_seal,
    :staging_key,
    :part_sums_ct,
    :upload_link_id,
    :no_replace
  ]

  # Format 3's session fields: required for 3, null for 2 (whose own is
  # `part_size`).
  @v3_fields [:part_plan, :sealed_size, :segment_index]

  schema "attachment_uploads" do
    field :attachment_id, Ecto.UUID
    field :path_hmac, :binary
    field :path_ciphertext, :binary
    field :path_nonce, :binary
    field :mime_type, :string
    field :size_bytes, :integer
    # The client's epoch number, cast and never stored (R25 step (b)).
    field :mtime, :float, virtual: true
    # `mtime` as a timestamp (`Engram.FileTime`), derived by `changeset/2`.
    field :mtime_at, :utc_datetime_usec
    field :part_size, :integer
    field :part_count, :integer
    field :storage_key, :string
    field :s3_upload_id, :string
    field :wrapped_file_key, :binary
    field :file_key_nonce, :binary
    # users.dek_version the key and path are sealed under.
    field :dek_version, :integer
    # Part number as a string key (jsonb) => storage ETag.
    field :parts, :map, default: %{}
    field :assembled_at, :utc_datetime
    # The object version storage returned when it assembled the parts.
    field :storage_version_id, :string
    # A client-sealed session (direct-to-S3, Engram #2896). Server-route
    # sessions are false; the two kinds have separate open-session caps.
    field :direct, :boolean, default: false
    # The upload link whose session opened this upload (spec 2026-12-18
    # section 4.5), and its no-overwrite rule, kept if the link is purged.
    field :upload_link_id, Ecto.UUID
    field :no_replace, :boolean, default: false
    # Set when complete committed; `attachment_id` is then the committed row.
    field :completed_at, :utc_datetime
    # Attachment format the client seals (spec 2026-12-16 section 5): 2,
    # fixed-stride parts of `part_size`; 3, compressed segments in the parts
    # of `part_plan`, the server's plan (`Engram.Attachments.Direct`, its
    # encoding is private there). For 3, `part_size` holds the plaintext
    # segment size (NOT NULL column); no v3 path reads it as a sealed stride.
    field :format, :integer, default: 2
    field :part_plan, :binary
    # v3: the object's total sealed bytes. Cost metrics and the
    # assembled-object check only; never served or logged.
    field :sealed_size, :integer
    # v3: the sealed segment index (under the file key), copied onto the
    # attachment row at commit. Never logged.
    field :segment_index, :binary
    # A staged session (MCP direct uploads, spec 2026-12-18): the agent PUTs
    # plaintext parts into the private staging bucket and
    # `Engram.Workers.SealAttachment` seals them to format v3. Its
    # `storage_key` / `s3_upload_id` name the staging object and MPU (NOT
    # NULL columns); the row it commits points at `sealed_key`.
    field :server_seal, :boolean, default: false
    # Set while plaintext may still exist in the staging bucket; cleared
    # only after the storage delete succeeded.
    field :staging_key, :string
    # The per-part SHA-256 values S3 reported at complete, sealed under the
    # file key. Opened only by `Engram.Attachments.Seal`. Never logged.
    field :part_sums_ct, :binary
    # The sealed object the seal job writes into the attachments bucket.
    field :sealed_key, :string
    field :sealed_upload_id, :string
    field :sealed_version_id, :string
    # The live row at the path when complete ran (`{id, storage_key}`, both
    # nil for none): the seal commit's compare-and-set base.
    field :seal_base_id, Ecto.UUID
    field :seal_base_storage_key, :string
    field :sealing_at, :utc_datetime
    # Terminal staged states: a newer write won the path, or the seal failed
    # (`seal_error` names why, `aborted` for a DELETE).
    field :superseded_at, :utc_datetime
    field :seal_error, :string

    belongs_to :user, Engram.Accounts.User
    belongs_to :vault, Engram.Vaults.Vault

    timestamps(type: :utc_datetime)
  end

  def changeset(upload, attrs) do
    upload
    |> cast(attrs, @fields)
    |> validate_required(
      @fields --
        ([
           :mtime,
           :direct,
           :format,
           :server_seal,
           :staging_key,
           :part_sums_ct,
           :upload_link_id,
           :no_replace
         ] ++ @v3_fields)
    )
    |> validate_inclusion(:format, [2, 3])
    |> validate_format_fields()
    |> FileTime.put_at(:mtime, :mtime_at)
    |> validate_size()
  end

  # A v3 session holds its plan, sealed size and index, and its plaintext
  # segment size as `part_size`; a v2 session no v3 field (spec 2026-12-16
  # section 5).
  # A staged session (`server_seal`) is format 3 with no plan, index or
  # sealed size until the seal job writes them, plus its staging key.
  defp validate_format_fields(changeset) do
    case {get_field(changeset, :format), get_field(changeset, :server_seal)} do
      {3, true} ->
        changeset
        |> validate_v3_null()
        |> validate_required([:staging_key])
        |> validate_plain_part_size()

      {_format, true} ->
        add_error(changeset, :format, "must be 3 for a staged session")

      {3, _} ->
        changeset
        |> validate_required(@v3_fields)
        |> validate_plain_part_size()

      _ ->
        validate_v3_null(changeset, "must be null for 2")
    end
  end

  # v3's plaintext segmentation is v2's (`SegmentedCipher.layout/1`), so its
  # `part_size` is that segment size and nothing else.
  defp validate_plain_part_size(changeset) do
    with size when is_integer(size) <- get_field(changeset, :size_bytes),
         {:ok, part, _count} <- Engram.Attachments.SegmentedCipher.layout(size),
         ps when ps != part <- get_field(changeset, :part_size) do
      add_error(changeset, :part_size, "must be the plaintext segment size for 3")
    else
      _ -> changeset
    end
  end

  defp validate_v3_null(changeset, message \\ "must be null until sealed") do
    Enum.reduce(@v3_fields, changeset, fn field, cs ->
      if get_field(cs, field) == nil, do: cs, else: add_error(cs, field, message)
    end)
  end

  # A client-sealed session may be 0 bytes (one 28-byte sealed segment);
  # the server route's chunked upload is for files past the request limit.
  defp validate_size(changeset) do
    if get_field(changeset, :direct),
      do: validate_number(changeset, :size_bytes, greater_than_or_equal_to: 0),
      else: validate_number(changeset, :size_bytes, greater_than: 0)
  end
end
