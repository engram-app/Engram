defmodule Engram.Attachments.Attachment do
  @moduledoc false
  use Engram.Schema
  import Ecto.Changeset

  alias Engram.FileTime

  @type t :: %__MODULE__{}

  schema "attachments" do
    # Phase B.3: path is virtual — populated by maybe_decrypt_attachment_fields/2.
    # Persisted form is path_ciphertext + path_nonce + path_hmac.
    field :path, :string, virtual: true, redact: true
    field :path_ciphertext, :binary
    field :path_nonce, :binary
    field :path_hmac, :binary
    # Links foundation (Task 1/4) — HMAC of the lowercased basename (no
    # extension stripping for non-note files). Nullable until backfilled.
    field :basename_hmac, :binary
    # The folder ROW this attachment sits in (migration 20261029000200). Set by
    # the app next to the path; NULL = root, or a row the previous release wrote.
    field :folder_ref_id, Ecto.UUID
    # The `path_nonce` `folder_ref_id` was computed from; the reference is
    # trusted only while they match (`Engram.Folders.Rows.attachment_ref/2`).
    field :folder_ref_stamp, :binary
    # Link resolution keys (`Engram.Links.path_keys/3`), trusted only while the stamp matches.
    field :path_ci_hmac, :binary
    field :path_length, :integer
    field :link_keys_stamp, :binary
    # The row's own name (`Engram.Notes.Name`, S2): current only while
    # `name_stamp` matches `path_nonce`.
    field :name_ciphertext, :binary
    field :name_nonce, :binary
    field :name_hmac, :binary
    field :name_ci_hmac, :binary
    field :name_stamp, :binary
    # `name_ci_hmac || folder_ref_id` while the name and the folder reference
    # are both current, else NULL: kept by the `attachments_set_name_key`
    # trigger (S6 step 6), never cast or written here, never loaded.
    field :name_key, :binary, load_in_query: false
    # Decoded plaintext is materialized into this virtual field by the read
    # path (`Engram.Attachments.get_attachment/3`). It never persists; the
    # actual ciphertext lives in S3-compatible object storage.
    field :content, :binary, virtual: true, redact: true
    field :content_hash, :string
    field :mime_type, :string
    field :size_bytes, :integer
    # The client's epoch number, cast and never stored (R25 step (b)).
    field :mtime, :float, virtual: true
    # `mtime` as a timestamp (`Engram.FileTime`), derived by `changeset/2`.
    field :mtime_at, :utc_datetime_usec
    field :storage_key, :string
    field :deleted_at, :utc_datetime
    # The undoable delete that tombstoned this row (#609), restored by
    # `Engram.Folders.restore_op/3`. Nil on live rows and move tombstones.
    field :delete_op_id, Ecto.UUID
    # Set while `Engram.Workers.AttachmentBlobGC` owns this tombstone's blob
    # delete; cleared when it finishes (a stale stamp is re-claimed).
    field :blob_gc_claimed_at, :utc_datetime_usec
    # Sync change-log seq (monotonic per vault). Stamped on every write.
    field :seq, :integer
    # Sync resurrection-parity counter (mirrors notes.version). Starts at 1 on
    # insert, +1 on every content update. NOT bumped on soft-delete — deletes
    # are conveyed by the `deleted_at` tombstone, not version.
    field :version, :integer, default: 1
    field :encryption_version, :integer, default: 1
    # T3.4 / H5 — DEK version this row's ciphertext was wrapped under.
    field :dek_version, :integer, default: 1
    # T3.7 — target DEK version for in-progress rotation; nil when idle.
    field :dek_version_pending, :integer
    field :content_nonce, :binary
    # Format v2 (`Engram.Attachments.SegmentedCipher`): content sealed in
    # segments under a per-file key; the DEK wraps only that key.
    field :wrapped_file_key, :binary
    field :file_key_nonce, :binary
    field :upload_id, Ecto.UUID
    field :segment_size, :integer
    field :segment_count, :integer
    # Format v3 only (spec 2026-12-16): the sealed segment index (`nonce ||
    # ct || tag`, under the file key) and the stored object's size, for cost
    # metrics only. Never served, never logged with an identifier. NULL on
    # every v1 and v2 row (`validate_content_format/1`).
    field :segment_index, :binary, redact: true
    field :sealed_size, :integer
    # Direct-to-S3 uploads (Engram #2896, spec section 4). Three-state:
    # `true` served; `nil` a direct write whose `VerifyAttachment` read-back
    # is pending (503 `verify_pending`); `false` a failed read-back (410
    # `blob_missing`, `Attachments.blob_present?/1` false). Every write sets
    # it by key presence in `Attachments` (`write_row/5`); only a direct
    # complete writes `nil`.
    field :verified, :boolean, default: true
    # Why a row is `false`: operators and the re-verify path only, never a
    # predicate. `open_failed` and `hash_mismatch` are real verdicts; the
    # give-up names `s3_forbidden`, `s3_missing` or `retries_exhausted`;
    # `needs_reupload` is a hash whose key version moved on (a rotation).
    field :verify_failure, Ecto.Enum,
      values: [
        :open_failed,
        :hash_mismatch,
        :s3_forbidden,
        :s3_missing,
        :retries_exhausted,
        :needs_reupload
      ]

    # When the row went pending (the sweep orders by it).
    field :verify_requested_at, :utc_datetime_usec
    # Re-enqueues the sweep counted for this row version.
    field :verify_reenqueues, :integer, default: 0
    # 1: HMAC over the plaintext. 2: HMAC over the v2 plaintext digest
    # (`Attachments.content_hash/2`), what every write stores now.
    field :content_hash_version, :integer, default: 1
    # The DEK version `content_hash` was made under (nil: unknown).
    field :content_hash_key_version, :integer
    # The S3 object version holding the row's bytes (nil: unknown, or a
    # store without versions).
    field :storage_version_id, :string
    # `Engram.Attachments.key_fp/1` of the `storage_key` this release's write
    # stored with `storage_version_id` and the verify columns. A mismatch
    # means an older release rewrote the row since (rollback carry-ins of
    # #2896); nil: written before the column.
    field :storage_key_fp, :integer

    belongs_to :user, Engram.Accounts.User
    belongs_to :vault, Engram.Vaults.Vault

    timestamps(type: :utc_datetime, inserted_at: :created_at)
  end

  def changeset(attachment, attrs) do
    attachment
    |> cast(attrs, [
      :path_ciphertext,
      :path_nonce,
      :path_hmac,
      :basename_hmac,
      :folder_ref_id,
      :folder_ref_stamp,
      :path_ci_hmac,
      :path_length,
      :link_keys_stamp,
      :name_ciphertext,
      :name_nonce,
      :name_hmac,
      :name_ci_hmac,
      :name_stamp,
      :content_hash,
      :mime_type,
      :size_bytes,
      :mtime,
      :user_id,
      :vault_id,
      :storage_key,
      :deleted_at,
      :seq,
      :version,
      :encryption_version,
      :dek_version,
      :dek_version_pending,
      :content_nonce,
      :wrapped_file_key,
      :file_key_nonce,
      :upload_id,
      :segment_size,
      :segment_count,
      :segment_index,
      :sealed_size,
      :verified,
      :verify_failure,
      :verify_requested_at,
      :verify_reenqueues,
      :content_hash_version,
      :content_hash_key_version,
      :storage_version_id,
      :storage_key_fp
    ])
    |> FileTime.put_at(:mtime, :mtime_at)
    |> validate_required([
      :user_id,
      :vault_id,
      :content_hash,
      :mime_type,
      :size_bytes
    ])
    |> validate_encrypted(:path, [:path_ciphertext, :path_nonce, :path_hmac])
    |> validate_content_format()
    |> validate_inclusion(:encryption_version, [1, 2, 3])
    |> unique_constraint([:user_id, :vault_id, :path_hmac],
      name: :attachments_user_id_vault_id_path_hmac_index
    )
  end

  @segmented_fields [
    :wrapped_file_key,
    :file_key_nonce,
    :upload_id,
    :segment_size,
    :segment_count
  ]

  @v3_fields [:segment_index, :sealed_size]

  # v1 seals the whole object under the DEK (`content_nonce`); v2 and v3 are
  # segmented and carry the wrapped file key instead, never both. Only v3
  # carries the sealed index and the sealed size; v1 and v2 never do, so a
  # write that turns a v3 row into v2 must clear them. The one other module
  # that names format numbers is `Engram.Attachments.Format`.
  defp validate_content_format(changeset) do
    case get_field(changeset, :encryption_version) do
      v when v in [2, 3] ->
        changeset
        |> validate_encrypted(:content, @segmented_fields)
        |> validate_number(:segment_size, greater_than: 0)
        |> validate_number(:segment_count, greater_than: 0)
        |> then(fn cs ->
          if get_field(cs, :content_nonce) in [nil, ""],
            do: cs,
            else: add_error(cs, :content_nonce, "must be blank for segmented content")
        end)
        |> validate_v3_fields(v == 3)

      _ ->
        changeset
        |> validate_encrypted(:content, [:content_nonce])
        |> validate_v3_fields(false)
    end
  end

  defp validate_v3_fields(changeset, true) do
    changeset
    |> validate_encrypted(:content, @v3_fields)
    |> validate_number(:sealed_size, greater_than: 0)
  end

  defp validate_v3_fields(changeset, false) do
    Enum.reduce(@v3_fields, changeset, fn field, cs ->
      if get_field(cs, field) in [nil, ""],
        do: cs,
        else: add_error(cs, field, "must be blank below format 3")
    end)
  end

  # Encryption invariant: the ciphertext columns for `public_field` must be
  # populated. They are derived server-side from the client-supplied value, so
  # a missing column means that value was absent — error on the public field
  # name rather than leaking internal column names into 422 bodies (same
  # contract as Engram.Vaults.Vault.validate_encrypted_name/1).
  defp validate_encrypted(changeset, public_field, internal_fields) do
    if Enum.all?(internal_fields, &(get_field(changeset, &1) not in [nil, ""])) do
      changeset
    else
      add_error(changeset, public_field, "can't be blank", validation: :required)
    end
  end
end
