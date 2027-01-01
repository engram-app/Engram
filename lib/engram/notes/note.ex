defmodule Engram.Notes.Note do
  @moduledoc false
  use Engram.Schema
  import Ecto.Changeset

  alias Engram.FileTime
  alias Engram.Notes.EffectiveDates

  @type t :: %__MODULE__{}

  # Every value `notes.parse_status` can hold (`Notes.put_parse_status/3`).
  @parse_statuses ~w(ok degraded)
  # Every non-NULL value `index_tier` can hold, here and on
  # `note_index_state`: the Free index budget's floor tiers (NULL = full).
  @index_tiers ~w(floor floor_paid)

  @doc "Every value `notes.parse_status` can hold."
  def parse_statuses, do: @parse_statuses

  @doc "Every non-NULL value `index_tier` can hold (NULL is a full index)."
  def index_tiers, do: @index_tiers

  schema "notes" do
    # Phase B.3 + B.4: path/folder/tags/content/title are virtual — only
    # ciphertext + HMAC columns are persisted. Engram.Crypto.maybe_decrypt_note_fields/2
    # populates these so callers can still read note.path / note.content etc.
    # after a read.
    field :path, :string, virtual: true, redact: true
    field :folder, :string, virtual: true, redact: true
    field :tags, {:array, :string}, virtual: true, default: [], redact: true
    field :title, :string, virtual: true, redact: true
    field :content, :string, virtual: true, redact: true
    # Set by a folder scan only (`Notes.scan_folders/3`): the path the row
    # named by `folder_ref_id` had when the scan walked it, which the delete
    # fence re-checks.
    field :folder_row_path, :string, virtual: true, redact: true
    # Set by `crdt_create` only (`Engram.Folders.Wire.put_create_reply/3`,
    # inside the create's row transaction): the reply's `folder_id` and
    # folder chain, so the reply reads no second tenant transaction.
    field :wire_folders, :map, virtual: true, redact: true

    # OKF v0.1 fields (spec 2026-07-02). type/description/resource are
    # encrypted (virtuals below); the two dates are the ONLY plaintext
    # frontmatter columns (range queries need real values).
    field :type, :string, virtual: true, redact: true
    field :description, :string, virtual: true, redact: true
    field :resource, :string, virtual: true, redact: true
    field :fm_timestamp, :utc_datetime
    field :fm_created, :utc_datetime
    # The v5 frontmatter `updated` / `created` dates in unix seconds
    # (`FlatFields.dates/1`, the payload's parser; `fm_timestamp` /
    # `fm_created` keep OKF's), written by every content save. With the file
    # times they give the stored effective dates `eff_updated` /
    # `eff_created` (`EffectiveDates.stored/2`), derived in `changeset/2`
    # and read through the `EffectiveDates` index expressions. `eff_v` is the
    # `version` they were derived at: a row whose `version` moved past it
    # (a write by a release without them) is recomputed by
    # `Engram.DataMigrations.EffectiveDates`.
    field :fm_updated, :integer
    field :fm_created_s, :integer
    field :eff_updated, :integer
    field :eff_created, :integer
    field :eff_v, :integer

    field :version, :integer, default: 1
    # Sync change-log backbone (PR A): per-row latest change sequence, allocated
    # from `vaults.change_seq` via `Engram.Vaults.next_seq!/1` on every write.
    # Nullable until the backfill migration populates pre-existing rows.
    field :seq, :integer
    field :kind, :string, default: "note"
    # T3.4 / H5 — DEK version this row's ciphertext was wrapped under.
    # Default 1 today; future rotation campaigns stamp the new version on
    # rewritten rows. Read path consumers key off this column once T3.5 /
    # T3.7 introduce a `users.dek_version > 1` cohort.
    field :dek_version, :integer, default: 1
    field :content_hash, :string
    # Set by `Notes.upsert_note/4` only: the hash of what a reader is served
    # right after the write. It differs from `content_hash` when the write was
    # a no-op over a pending CRDT tail (the row is left as it was). A reply
    # hands this to the writer as its next base; `content_hash` stays the
    # row's, so the broadcast guard does not see a change that never happened.
    field :served_hash, :string, virtual: true
    # A feed row whose stored text did not open (`Engram.Notes.Unreadable`).
    field :unreadable, :boolean, virtual: true, default: false
    field :embed_hash, :string
    field :dense_indexed_hash, :string
    # #1620 — which chunker built the current index rows. NULL means "a chunker
    # older than the stamp", which is what makes an already-indexed note
    # eligible for a rebuild. Unrelated to `:version` above, which is the
    # sync/conflict counter.
    field :chunker_version, :integer
    field :keyword_version, :integer
    field :embed_model, :string
    field :key_alias_version, :integer
    # `Engram.Notes.Helpers.meta_version/0` the stored title, tags and links
    # were last checked under (`Engram.DataMigrations.NoteMeta`). NULL = never.
    field :meta_version, :integer
    # Hash of the note-level Qdrant payload last written to this note's
    # points; see `Engram.Indexing.commit_index/2`. NULL = unknown, refresh.
    field :payload_hash, :binary
    # Free index budget: NULL = full index, "floor" / "floor_paid" = one
    # sparse-only point for the whole note. See `Engram.Indexing.floor_plan/2`.
    field :index_tier, :string
    # Chunks a full pass would write before the per-note cap, on a floored or
    # merged note only (NULL otherwise). Read by the index budget sweep.
    field :chunk_count, :integer
    # Poison-loop guard: when a note exhausts its EmbedNote attempts, the worker
    # stamps a cooldown timestamp here. ReconcileEmbeddings skips notes whose
    # cooldown hasn't elapsed, so a permanently-failing note re-bills Voyage at
    # most once per cooldown window instead of every sweep. Cleared
    # on the next successful embed. Only gates the cron — direct user-action
    # enqueues (upsert/rename) always run.
    field :embed_retry_after, :utc_datetime_usec
    field :embed_budget_parked, :boolean
    # The Free embed-bucket queue (see `EmbedNote`): when a note was first
    # parked (its queue position, kept across re-parks), the tokens it still
    # needs, and its next deferred chunk's estimate (nil = unknown).
    # ReconcileEmbeddings wakes, first fit by age, the notes whose need fits.
    field :embed_budget_parked_at, :utc_datetime_usec
    field :embed_budget_need, :integer
    field :embed_budget_next, :integer
    # Crash-loop dead-man stamp, see Engram.Workers.EmbedNote.CrashGuard.
    field :embed_started_at, :utc_datetime_usec
    field :embed_started_by, :string
    field :embed_started_hash, :string
    field :embed_crashes, :integer
    # A v5 rebuild pass got its vectors from Voyage and has not committed yet
    # (`Engram.Indexing`, chunker v5 Task 16.3).
    field :rebuild_paid_at, :utc_datetime_usec
    # The client's epoch numbers, cast and never stored (R25 contract step
    # (b)): `changeset/2` derives the stored timestamps below from them.
    field :mtime, :float, virtual: true
    field :ctime, :float, virtual: true
    # The file times (`Engram.FileTime`); readers go through `FileTime.mtime/1`.
    field :mtime_at, :utc_datetime_usec
    field :ctime_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
    # The undoable delete that tombstoned this row (#609), restored by
    # `Engram.Folders.restore_op/3`. Nil on live rows and rename tombstones.
    field :delete_op_id, Ecto.UUID
    # R8(b2): the content and CRDT state ciphertexts live in `note_bodies`
    # (`Engram.Notes.NoteBody`); these struct keys are virtual, so no Ecto
    # write or read names the `notes` columns (R8(c) drops them). A read
    # fills them from the body row (`NoteBody.select_note/2`); a writer puts
    # them through `NoteBody.put!/2`. The nonces stay real `notes` columns:
    # the write fences compare them.
    field :content_ciphertext, :binary, virtual: true
    field :content_nonce, :binary
    field :title_ciphertext, :binary
    field :title_nonce, :binary
    field :tags_ciphertext, :binary
    field :tags_nonce, :binary
    field :path_ciphertext, :binary
    field :path_nonce, :binary
    field :path_hmac, :binary
    field :folder_ciphertext, :binary
    field :folder_nonce, :binary
    field :folder_hmac, :binary
    field :tags_hmac, {:array, :binary}, default: []

    # Links foundation (Task 1/4) — HMAC of the lowercased, .md/.canvas-
    # stripped basename. Nullable until the Task 4/8 backfill populates
    # existing rows; production writers (Task 4) stamp it on every write.
    field :basename_hmac, :binary

    # Release O retired the note's link resolution keys and the ids the
    # database derives from them: no field, so no struct read selects them,
    # and release P drops the columns. The stamp stays, written NULL
    # (`Engram.Links.note_keys/0`).
    field :link_keys_stamp, :binary
    # `Engram.Search.NameTerms`: `<<version>> <> basename_hmac` its terms were written for.
    field :name_terms_stamp, :binary

    # The row's own name (`Engram.Notes.Name`, O(1) folder rename plan S2):
    # written by every path writer, read by nothing until S3. Current only
    # while `name_stamp` matches `path_nonce`.
    field :name_ciphertext, :binary
    field :name_nonce, :binary
    field :name_hmac, :binary
    field :name_ci_hmac, :binary
    field :name_stamp, :binary

    # CRDT (Yjs) document state for posture-C file-level sync. The full v1
    # `Yex.encode_state_as_update` snapshot, AES-256-GCM encrypted under the
    # per-user DEK with AAD `aad_for_row(:notes, :crdt_state, id)`. NULL until
    # a note's first CRDT-aware write seeds it from an empty Y.Doc.
    field :crdt_state_ciphertext, :binary, virtual: true
    field :crdt_state_nonce, :binary

    # Head marker of the canonical CRDT doc: sha256(state_vector) url-b64 (see
    # CrdtTransport.head_marker/1). INVALIDATE-and-self-heal, not maintained: it
    # is NULLed on every CRDT-state change (update_v1 on a tail append; a DB
    # trigger on any crdt_state_ciphertext write), and the BackfillCrdtHead
    # worker re-warms a NULL by rebuilding the doc once and storing the result —
    # so a non-NULL value is a cached head (read by the sync manifest),
    # re-warmed after any edit. Not encrypted: a hash of clock counts carries
    # no note content.
    field :crdt_head, :string

    # Which Yjs lineage `crdt_state` is (`Engram.Notes.CrdtGeneration`). 0
    # until `Engram.Notes.CrdtCompaction` rebuilds the doc, which bumps it by
    # one in the same transaction. Never cast by a changeset: only the
    # compaction writes it.
    field :crdt_generation, :integer, default: 0

    field :type_ciphertext, :binary
    field :type_nonce, :binary
    field :type_hmac, :binary
    field :description_ciphertext, :binary
    field :description_nonce, :binary
    field :resource_ciphertext, :binary
    field :resource_nonce, :binary

    # Frontmatter-resilience (Task 4): stamped by ingest (Task 5) when a
    # note's frontmatter couldn't be parsed cleanly, so the fallback is
    # visible instead of silent. Plaintext: describes parser behavior, not
    # note content.
    field :parse_status, :string, default: "ok"
    field :parse_reason, :map

    # Wave 3 narrow keys (migration 20261021110000). Written ONLY by the
    # `notes_derive_core_keys` trigger from the columns above, never cast or
    # put by the app; lookups filter on them through Engram.Notes.Keys. The
    # trigger fills six more columns (`NoteUnnamedColumnsTest` lists them) that
    # nothing reads. This schema does not name them, so that a later release can
    # drop them: every struct select names each field (SQL phase 2 T4b, C7).
    field :path_id, :binary_id
    field :folder_id, :binary_id
    # The folder ROW this note sits in (migration 20261029000100). Never cast:
    # every writer that sets a path puts it from `Rows.ensure/4` in the same
    # write (nothing derives it in the database since R9 release D). NULL =
    # root, or a folder with no row yet.
    field :folder_ref_id, Ecto.UUID
    field :type_id, :binary_id
    field :is_folder, :boolean

    belongs_to :user, Engram.Accounts.User
    belongs_to :vault, Engram.Vaults.Vault

    timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
  end

  @encryption_fields [
    :content_ciphertext,
    :content_nonce,
    :title_ciphertext,
    :title_nonce,
    :tags_ciphertext,
    :tags_nonce,
    :path_ciphertext,
    :path_nonce,
    :path_hmac,
    :folder_ciphertext,
    :folder_nonce,
    :folder_hmac,
    :tags_hmac,
    :basename_hmac,
    :link_keys_stamp,
    :name_ciphertext,
    :name_nonce,
    :name_hmac,
    :name_ci_hmac,
    :name_stamp,
    :crdt_state_ciphertext,
    :crdt_state_nonce,
    :type_ciphertext,
    :type_nonce,
    :type_hmac,
    :description_ciphertext,
    :description_nonce,
    :resource_ciphertext,
    :resource_nonce
  ]

  def changeset(note, attrs) do
    note
    |> cast(
      attrs,
      [
        # `:id` is cast so callers that build the changeset on a bare
        # `%Note{}` (instead of `%Note{id: minted_id}`) can still supply
        # the app-minted UUIDv7 via `attrs`. The PK is `autogenerate: false`
        # under `Engram.Schema`; without this `:id` is silently dropped and
        # Postgres rejects the INSERT for a missing PK.
        :id,
        :seq,
        :version,
        :dek_version,
        :content_hash,
        :mtime,
        :ctime,
        :user_id,
        :vault_id,
        :deleted_at,
        :kind,
        :fm_timestamp,
        :fm_created,
        :fm_updated,
        :fm_created_s,
        :parse_status,
        :parse_reason
      ] ++ @encryption_fields,
      empty_values: []
    )
    |> validate_inclusion(:kind, ["note", "folder"])
    |> validate_inclusion(:parse_status, @parse_statuses)
    |> FileTime.put_at(:mtime, :mtime_at)
    |> FileTime.put_at(:ctime, :ctime_at)
    |> put_effective_dates()
    |> validate_required_for_kind()
    |> validate_format(:id, ~r/^[0-9a-f-]{36}$/i)
    |> unique_constraint([:user_id, :vault_id, :path_hmac],
      name: :notes_user_vault_path_v2
    )
    |> unique_constraint([:user_id, :vault_id, :folder_hmac],
      name: :notes_user_vault_folder_marker
    )
    # Wave 3's twins of the two above. Postgres reports whichever unique index
    # it checks first (index OID order, which a dump/restore can change), so
    # both names map to the same error.
    |> unique_constraint([:user_id, :vault_id, :path_hmac], name: :notes_path_live)
    |> unique_constraint([:user_id, :vault_id, :folder_hmac], name: :notes_folder_marker)
    # Release L's name collision guard (`Engram.Notes.PathUniques`): a second
    # live note at a folder row and exact name is the same "path taken".
    |> unique_constraint([:user_id, :vault_id, :path_hmac], name: :notes_name_live)
  end

  # The stored effective dates, from the frontmatter dates and file times
  # this write leaves on the row, whenever one of them changes; `eff_v`
  # follows `version` so a write that did not derive them is visible.
  @eff_inputs [:fm_updated, :fm_created_s, :mtime, :ctime, :mtime_at, :ctime_at, :version]
  defp put_effective_dates(changeset) do
    # An insert always derives them: its inputs may all be defaults.
    if changeset.data.__meta__.state == :built or
         Enum.any?(@eff_inputs, &Map.has_key?(changeset.changes, &1)) do
      fields = Map.new(@eff_inputs, &{&1, get_field(changeset, &1)})

      changeset
      |> change(effective_dates(fields))
      |> put_change(:eff_v, fields.version)
    else
      changeset
    end
  end

  @doc """
  `eff_updated` / `eff_created` for a row holding `fields` (its
  `fm_updated`, `fm_created_s` and its file times, read through
  `FileTime.mtime/1` / `ctime/1` so the twin wins): what `changeset/2`
  stores, for a writer that sets the frontmatter dates without it.
  """
  @spec effective_dates(%{
          required(:fm_updated) => integer() | nil,
          required(:fm_created_s) => integer() | nil,
          optional(atom()) => any()
        }) :: %{eff_updated: integer() | nil, eff_created: integer() | nil}
  def effective_dates(fields) do
    %{
      eff_updated: EffectiveDates.stored(fields.fm_updated, FileTime.mtime(fields)),
      eff_created: EffectiveDates.stored(fields.fm_created_s, FileTime.ctime(fields))
    }
  end

  defp validate_required_for_kind(changeset) do
    required_note =
      [:user_id, :vault_id] ++
        address(changeset) ++
        [
          # Not `:folder_hmac`: a note's folder is its `folder_ref_id`, and a
          # later release stops writing the hash (R9). A marker still needs it.
          :folder_ciphertext,
          :folder_nonce,
          :content_ciphertext,
          :content_nonce,
          :title_ciphertext,
          :title_nonce,
          :tags_ciphertext,
          :tags_nonce
        ]

    required_folder = [
      :user_id,
      :vault_id,
      :folder_hmac,
      :folder_ciphertext,
      :folder_nonce
    ]

    required =
      case get_field(changeset, :kind) || "note" do
        "folder" -> required_folder
        _ -> required_note
      end

    validate_required(changeset, required)
  end

  # A note is addressed by its stored path, or (release N,
  # `Engram.Notes.PathWrites`) by its name alone: no `path_hmac` and a name.
  # The shape CHECK backs the rest (a keyless note is live and has a
  # `folder_ref_id`, which writers put after this changeset is built).
  defp address(changeset) do
    if is_nil(get_field(changeset, :path_hmac)) and is_binary(get_field(changeset, :name_hmac)),
      do: [:name_ciphertext, :name_nonce, :name_hmac, :name_stamp],
      else: [:path_hmac, :path_ciphertext, :path_nonce]
  end
end
