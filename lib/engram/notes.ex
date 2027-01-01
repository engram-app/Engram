defmodule Engram.Notes do
  @moduledoc """
  Notes context — CRUD for notes, folders, and tags.
  All operations are tenant-scoped via Repo.with_tenant/2.
  """

  import Ecto.Query
  import Engram.Pager, only: [keyset_gt: 4]

  alias Engram.Backfill.IdWindows
  alias Engram.Batch
  alias Engram.Billing
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.NameKeys
  alias Engram.Crypto.PathCrypto
  alias Engram.Crypto.RotationGate
  alias Engram.Crypto.RowFormat
  alias Engram.FileTime
  alias Engram.Indexing.ChunkRows
  alias Engram.Jobs
  alias Engram.Links
  alias Engram.Logger.DecryptFailure
  alias Engram.Logger.Metadata
  alias Engram.MoveClash
  alias Engram.Notes.IndexState

  alias Engram.Notes.{
    BodyDrift,
    BodyRead,
    BodyWrite,
    BulkRename,
    CanvasCodec,
    ChunkPoint,
    ContentCommit,
    CrdtBridge,
    CrdtDeliver,
    CrdtPersistence,
    CrdtTransport,
    CrdtUpdateLog,
    DriftedBody,
    EffectiveDates,
    Enqueue,
    FlatFields,
    Frontmatter,
    HardDelete,
    Helpers,
    Identity,
    Keys,
    LineEndings,
    Location,
    MovedFeedSql,
    Name,
    Note,
    NoteBody,
    OkfFields,
    PathSanitizer,
    PathUniques,
    PathWrites,
    PreImageFence,
    Revisions,
    SeenEdits,
    TagsTerm,
    Unreadable,
    VaultScanCache,
    WriteMetric
  }

  alias Engram.Folders.Drift
  alias Engram.Folders.MarkerStop
  alias Engram.Folders.Rows
  alias Engram.Folders.WalkSql
  alias Engram.Pager
  alias Engram.Repo
  alias Engram.Search.NameTerms
  alias Engram.Sync.Broadcast
  alias Engram.UsageMeters
  alias Engram.Vaults.SeqGate
  alias Engram.Vaults.Vault

  alias Engram.Workers.{
    DeleteNoteIndex,
    EmbedNote,
    NoteCommitted,
    ReleaseIndexEntries,
    RewriteNoteLinks
  }

  require Logger
  require WalkSql

  # Every persisted Note column except the CRDT state, about half of a note's
  # stored bytes. Read by a catch-up page (`list_changes_by_seq/4`,
  # `fields: :all`; change maps carry no state, and stale-facade resolution
  # re-reads its own rows, so selecting it shipped bytes the byte budget never
  # counted) and by `fetch_note_for_worker/1,2` (the embed and keyword
  # workers use the facade; the link worker's legacy path re-reads through
  # `authoritative_content/2`). Computed from the schema so a new column is
  # fed by default.
  #
  # While `:body_from_state` is on the read adds the CRDT state, which the
  # body read derives the text from (`NoteBody.read_fields/0`).
  defp note_fields_without_crdt, do: NoteBody.read_fields()

  # Every column `notes` itself holds once the bodies are contracted away:
  # what a read that never looks at content, CRDT state or head selects, so
  # it neither joins `note_bodies` nor de-TOASTs anything.
  @note_core_fields Note.__schema__(:fields) -- NoteBody.body_fields()

  # Every persisted Note column except content_ciphertext/content_nonce —
  # the metadata projection for reads that never serialize content (changes
  # feeds `fields=meta`, search rehydration). Skipping the big column saves
  # its I/O AND its AES-GCM decrypt (the phase-4 helpers short-circuit
  # per-field on nil ciphertext).
  @note_meta_fields [
    :id,
    :seq,
    :version,
    :kind,
    :dek_version,
    :content_hash,
    :embed_hash,
    :mtime_at,
    :ctime_at,
    :deleted_at,
    :title_ciphertext,
    :title_nonce,
    :tags_ciphertext,
    :tags_nonce,
    :folder_hmac,
    :tags_hmac,
    :created_at,
    :updated_at,
    :parse_status,
    :parse_reason,
    # The lineage the row's state is (`CrdtGeneration`): a narrow read that
    # rebuilds or writes the doc must know it, or the struct default (0)
    # would stand in for it.
    :crdt_generation
  ]
  # Where the note is (`Location.select_fields/1`).
  @note_meta_fields Location.select_fields(@note_meta_fields)

  # A row's location columns, for `Location.paths/2` on a narrow select.
  @located_fields Location.select_fields([:name_hmac])

  @note_crdt_fields @note_meta_fields ++ [:crdt_state_ciphertext, :crdt_state_nonce]

  # Notes resolved per transaction on the change feed. `Repo.with_tenant` takes
  # Ecto's default 15s timeout, and each resolution is a decrypt + Yjs NIF
  # rebuild + tail query + projection — so an unchunked 500-row page of stale
  # notes (what a folder rename produces) could exceed it. A timeout there is
  # not transient: the feed is keyset-ordered, so every retry hits the same page
  # and fails identically — the permanent catch-up wedge the degrade clauses
  # exist to avoid.
  @resolve_chunk 50

  # Delete-wins window: an identical re-push at a path deleted within this many
  # seconds is refused (`:recently_deleted`), so an explicit delete is not
  # silently undone by a stale re-push from another device that still holds the
  # note (the cross-device resurrection race). A byte-different note or a
  # tombstone older than the window is allowed through as a genuine re-create.
  @delete_tombstone_window_seconds 60

  # Note-size ceiling, enforced in `upsert_note/4` (`{:error, :too_large}`),
  # the one write every transport and server-side editor goes through. REST
  # `upsert` and MCP `write_note` also check it up front, to refuse before
  # anything else runs.
  @max_note_bytes 10 * 1024 * 1024

  # No @spec, deliberately: dialyzer runs with `:underspecs`, so `pos_integer()`
  # is a supertype of the literal success typing and a spec tight enough to pass
  # would only restate the constant. Same call `Engram.OAuth.Client` already
  # made for `client_name_max_length/0`.
  @doc "Maximum accepted size of a note body, in bytes."
  def max_note_bytes, do: @max_note_bytes

  defp check_size(content) when byte_size(content) > @max_note_bytes, do: {:error, :too_large}
  defp check_size(_content), do: :ok

  # A canvas body CanvasCodec rejects is stored with empty structural maps, so
  # a device would show a blank board while the write answered "saved" (#2295).
  # Empty is allowed: the plugin's structural canvas keeps its Y.Text empty.
  # `keep_opaque_canvas: true` (the user's own sync clients, maintenance) keeps
  # the bytes instead: the row holds them and the doc is left alone (`:opaque`).
  defp check_canvas(path, content, opts) do
    with false <- Keyword.get(opts, :keep_opaque_canvas, false),
         :canvas <- CrdtBridge.shape(path),
         true <- String.trim(content) != "",
         {:error, rule} <- CanvasCodec.validate(content) do
      {:error, {:invalid_canvas, rule}}
    else
      _ -> :ok
    end
  end

  @doc """
  Composable query scope that restricts a `Note` query to kind='note' rows.
  Every site that wants real notes (excluding folder markers) should
  start from `notes_only/0` or include `WHERE kind = 'note'` explicitly.

  The accompanying lint test (`notes_scope_lint_test.exs`) flags raw
  `from(n in Note, ...)` queries that do not include the kind filter.
  """
  @spec notes_only() :: Ecto.Query.t()
  def notes_only do
    from(n in Note, where: n.kind == "note")
  end

  @doc """
  Composable tenant-scope query: `Note` rows owned by `user` in `vault`
  (struct or bare vault id). This predicate IS the multi-tenant isolation
  boundary — note queries must compose from `scoped/2` / `scoped_live/2`;
  `tenant_scope_lint_test.exs` flags hand-inlined `user_id == ^` predicates
  so a dropped clause can't slip in.
  """
  @spec scoped(map(), map() | term()) :: Ecto.Query.t()
  def scoped(user, %{id: vault_id}), do: scoped(user, vault_id)

  def scoped(user, vault_id) do
    from(n in Note, where: n.user_id == ^user.id and n.vault_id == ^vault_id)
  end

  @doc "`scoped/2` plus `is_nil(deleted_at)` — live (non-tombstoned) rows only."
  @spec scoped_live(map(), map() | term()) :: Ecto.Query.t()
  def scoped_live(user, vault) do
    from(n in scoped(user, vault), where: is_nil(n.deleted_at))
  end

  @doc """
  The one live row with `id`, if it is `user`'s and in `vault`: the rows of
  `scoped_live/2` with that id. A lookup by id composes from here, never from
  `scoped_live/2`.

  The tenant is checked as `(column = value) IS TRUE`, which no index can
  serve, so `notes_pkey` drives the read once `notes` has statistics (a new
  database has none until its first ANALYZE). As plain equalities they
  offer every `(user_id, vault_id, ...)` and `(vault_id, ...)` index, which
  ties with the primary key at an estimated one row and then reads the whole
  vault: in a generic plan (an average vault), and in a CUSTOM plan of a vault
  no ANALYZE has seen, which is every first sync. So running it unnamed
  (`Engram.Notes.Keys.lookup?/1`) would not help.
  `docs/context/notes-generic-plan-mis-pick.md`, sixth instance.
  """
  @spec scoped_live_id(map(), map() | term(), Ecto.UUID.t()) :: Ecto.Query.t()
  def scoped_live_id(user, vault, id) do
    from(n in scoped_id(user, vault, id), where: is_nil(n.deleted_at))
  end

  # `scoped_live_id/3` with tombstones: the rows of `scoped/2` with that id.
  # A nil tenant raises, as `==` does: `(column = NULL) IS TRUE` would answer
  # "not found".
  defp scoped_id(user, vault, id), do: from(n in scoped_checked(user, vault), where: n.id == ^id)

  # The rows of `scoped/2`, its tenant only checked on rows another condition
  # finds: for a query that finds its rows by id, never on its own (it would
  # read the whole table).
  defp scoped_checked(%{id: user_id}, vault) when is_binary(user_id) do
    from(n in Note,
      where: fragment("(? = ?) IS TRUE", n.user_id, type(^user_id, Ecto.UUID)),
      where: ^checked_in_vault(vault)
    )
  end

  # `vault_id == ^vault_id` as a check on a row read by id, never an index
  # condition (`scoped_live_id/3`).
  defp checked_in_vault(%{id: vault_id}), do: checked_in_vault(vault_id)

  defp checked_in_vault(vault_id) when is_binary(vault_id),
    do: dynamic([n], fragment("(? = ?) IS TRUE", n.vault_id, type(^vault_id, Ecto.UUID)))

  @doc """
  Task 11.3: everything a search hit shows, from Postgres, keyed by the hits'
  point ids: the hit's vault (from its note), its display text and heading,
  and the note's display fields. ONE query for the hits (`chunk_points`, joined
  to the note; its row is the existence check), plus ONE notes query for
  the content of the hit notes that slice their text (below).

  Display text (notes-chunks-hyperopt 2.4b), from `chunk_points`:
    * a row with `slice_sum` re-derives its chunk from the note content,
      decrypted once per note, chunked once per note
      (`Engram.Indexing.display_chunks/4`), at the row's position. The
      heading comes from the same re-derivation (rows store none). A chunk
      whose checksum differs (the note was edited since its index) still
      shows the current chunk at that position, counted
      `[:engram, :search, :text_stale]`. `display_ct` (the old sealed copy
      of big notes' chunks, no longer written) is never read: those rows
      carry a `slice_sum` too and derive like every other row (SQL phase 2,
      C1; a later contract release drops the column);
    * no `chunk_points` row (a v3/v4 point, indexed before chunk text moved
      to Postgres): `text` and `heading_path` are nil and the caller falls
      back to the payload.

  `{:ok, map}`: a point id with no chunk row is absent (a stale point the
  caller drops); a soft-deleted note maps to `:deleted`; a row whose text
  does not decrypt maps to `:text_undecryptable`, one whose note row does not
  to `:note_undecryptable`. The key's own error when the user's DEK
  cannot be loaded (a key outage fails the search, it does not empty it).
  """
  @spec search_hits_by_qdrant_points(Engram.Accounts.User.t(), [String.t()]) ::
          {:ok, %{String.t() => map() | :deleted | :text_undecryptable | :note_undecryptable}}
          | {:error, term()}
  def search_hits_by_qdrant_points(_user, []), do: {:ok, %{}}

  def search_hits_by_qdrant_points(user, qdrant_ids) when is_list(qdrant_ids) do
    # The hits' folder chains (`Location.chains/1`) ride the same tenant
    # transaction: one more statement while names are on.
    {:ok, {rows, chains}} =
      Repo.with_tenant(user.id, fn ->
        rows = Repo.all(hit_rows(qdrant_ids))

        {rows, rows |> Enum.map(&elem(&1, 1)) |> Enum.uniq_by(& &1.id) |> Location.chains()}
      end)

    with {:ok, dek} <- hits_dek(user, rows) do
      {chunks, notes} = Enum.unzip(rows)
      decrypted = decrypt_per_note(notes, user, chains)
      ck = dek && Crypto.dek_content_hash_key_from_bytes(dek)
      derived = derived_chunks(user, Enum.zip(chunks, decrypted), ck)

      {:ok,
       decrypted
       |> Enum.zip(chunks)
       |> Map.new(fn {note, chunk} ->
         qid = to_string(chunk.qdrant_point_id)
         {qid, search_hit(note, chunk, {ck, derived})}
       end)
       |> tap(&emit_text_stale/1)}
    end
  end

  @doc """
  `%{point_id => note_id}` for the given Qdrant point ids, from the chunk
  rows alone: no note row loaded, nothing decrypted. A point with no chunk
  row is absent. Search's post-filter narrows its candidates with this
  before `search_hits_by_qdrant_points/2` decrypts the survivors.
  """
  @spec note_ids_by_qdrant_points(Engram.Accounts.User.t(), [String.t()]) :: %{
          String.t() => Ecto.UUID.t()
        }
  def note_ids_by_qdrant_points(_user, []), do: %{}

  def note_ids_by_qdrant_points(user, qdrant_ids) when is_list(qdrant_ids) do
    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from([c, _n] in point_chunks(qdrant_ids), select: {c.point_id, c.note_id}))
      end)

    Map.new(rows, fn {point, note} -> {to_string(point), note} end)
  end

  # The hit rows: the points' `chunk_points` rows and their notes.
  defp hit_rows(qdrant_ids) do
    from([p, n] in point_chunks(qdrant_ids),
      select:
        {%{
           qdrant_point_id: p.point_id,
           note_id: p.note_id,
           position: p.position,
           slice_sum: p.slice_sum,
           no_point: p.no_point
         }, struct(n, ^[:chunker_version | @note_meta_fields])}
    )
  end

  # The `chunk_points` rows (binding `c`) of live-kind notes (`n`) naming
  # these Qdrant point ids; a malformed id names nothing.
  defp point_chunks(qdrant_ids) do
    uuids =
      for id <- qdrant_ids, is_binary(id), {:ok, u} <- [Ecto.UUID.cast(id)], uniq: true, do: u

    from(c in ChunkPoint,
      join: n in ^notes_only(),
      on: n.id == c.note_id,
      where: c.point_id in ^uuids
    )
  end

  # Search rows are one per HIT, and the hits of a query cluster in a few
  # notes (reranked / diversified searches fetch up to 4x the page). Decrypt
  # each distinct note once and hand every hit its note's result.
  defp decrypt_per_note(notes, user, chains) do
    unique = Enum.uniq_by(notes, & &1.id)

    # A hit shows the note where its folder row and name put it.
    by_id =
      unique
      |> Enum.zip(Location.decrypt_located(user, unique, {:shown, chains}))
      |> Map.new(fn {n, r} -> {n.id, r} end)

    Enum.map(notes, &Map.fetch!(by_id, &1.id))
  end

  # The DEK only when a row holds a (keyed) checksum; a failed load is the
  # search's error.
  defp hits_dek(user, rows) do
    if Enum.any?(rows, fn {c, _n} -> c.slice_sum end) do
      Crypto.get_dek(user)
    else
      {:ok, nil}
    end
  end

  # Rows that slice their text: a checksum, not a floor point (its display
  # text is "" by construction, see `Indexing.floor_plan/2`).
  defp slices?(%{slice_sum: sum}, ck),
    do: is_integer(sum) and sum != Engram.Indexing.text_sum(ck, "")

  # note_id => %{position => chunk} | :error, for the hit notes whose rows
  # slice. One query: each note's content and its point-row count (the merge
  # the rows were built with, as `Indexing.resparse_note/2` reads it).
  defp derived_chunks(user, pairs, ck) do
    paths =
      for {%{note_id: id} = c, {:ok, %{deleted_at: nil, path: path}}} <- pairs,
          slices?(c, ck),
          into: %{},
          do: {id, path}

    if paths == %{} do
      %{}
    else
      ids = Map.keys(paths)

      {:ok, notes} =
        Repo.with_tenant(user.id, fn ->
          from(n in Note,
            as: :note,
            where: n.id in ^ids,
            inner_lateral_join: p in subquery(ChunkRows.note_count(:note)),
            as: :points,
            on: true
          )
          |> NoteBody.select_map(
            BodyRead.fields([
              :id,
              :kind,
              :user_id,
              :dek_version,
              :chunker_version,
              :content_ciphertext,
              :content_nonce
            ]),
            %{points__: dynamic([points: p], p.n)}
          )
          |> Repo.all()
          |> Enum.map(fn row ->
            {note, %{points__: count}} = NoteBody.to_note(row, [:points__])
            # The hit's shown path gives the B2 body read its kind.
            {%{note | path: paths[note.id]}, count}
          end)
        end)

      {structs, counts} = Enum.unzip(notes)

      structs
      |> Crypto.decrypt_notes_batch(user)
      |> Enum.zip_with(Enum.zip(structs, counts), fn decrypted, {n, count} ->
        case decrypted do
          {:ok, %{content: content}} ->
            {n.id, display_chunks(content, paths[n.id], count, n)}

          {:error, _} ->
            {n.id, :error}
        end
      end)
      |> Map.new()
    end
  end

  defp display_chunks(content, path, count, note),
    do: Engram.Indexing.display_chunks(content || "", path, count, note.chunker_version)

  defp search_hit({:ok, %{deleted_at: %DateTime{}}}, _chunk, _keys), do: :deleted
  defp search_hit({:error, _}, _chunk, _keys), do: :note_undecryptable

  defp search_hit({:ok, note}, chunk, {ck, derived}) do
    hit = %{
      vault_id: to_string(note.vault_id),
      note_id: note.id,
      source_path: note.path,
      title: note.title,
      tags: note.tags || [],
      chunker_version: note.chunker_version,
      text: nil,
      heading_path: nil
    }

    case display_text(chunk, ck, derived) do
      {:ok, {text, heading}} ->
        %{hit | text: text, heading_path: heading}

      {:stale, {text, heading}} ->
        Map.merge(hit, %{text: text, heading_path: heading, stale: true})

      # No payload to fall back to.
      :none when chunk.no_point ->
        Map.put(hit, :no_point, true)

      :none ->
        hit

      :error ->
        :text_undecryptable
    end
  end

  defp display_text(%{slice_sum: nil}, _ck, _derived), do: :none

  defp display_text(chunk, ck, derived) do
    if slices?(chunk, ck) do
      case Map.fetch!(derived, chunk.note_id) do
        :error ->
          :error

        by_position ->
          case Map.get(by_position, chunk.position) do
            %{text: text, heading_path: heading} ->
              tag =
                if Engram.Indexing.text_sum(ck, text) == chunk.slice_sum, do: :ok, else: :stale

              {tag, {text, heading}}

            # The note lost this position since its index: nothing to show
            # but the payload, if it has text.
            nil ->
              :none
          end
      end
    else
      {:ok, {"", nil}}
    end
  end

  # One event per search, the edited-since-index hits it showed current text for.
  defp emit_text_stale(hits) do
    case Enum.count(hits, fn {_qid, hit} -> is_map(hit) and Map.get(hit, :stale, false) end) do
      0 -> :ok
      n -> :telemetry.execute([:engram, :search, :text_stale], %{count: n}, %{})
    end
  end

  @doc """
  Mints a new note primary key app-side as a v7 UUID string.

  Used at the context boundary so the id is available before INSERT —
  callers stitch it into the AAD bind string (`notes:<col>:<id>`) and the
  `Repo.insert/2` then uses the supplied id verbatim (PK is
  `autogenerate: false` per `Engram.Schema`).

  v7 is time-ordered, so successive mints within the same process sort
  lexically by mint time. That preserves the BTree locality benefits of
  the prior bigserial PK without requiring a server round-trip via
  `nextval()`.
  """
  @spec mint_id() :: Ecto.UUID.t()
  def mint_id, do: UUIDv7.generate()

  # The folder row must exist before the note row that names it, in the same
  # transaction. Returns the folder's id (the root row's at the root, S6 step
  # 1b, `Rows.ensure_root/2`): every note writer
  # that sets a path puts it in `folder_ref_id` in the same write (there is
  # no `notes_set_folder_ref` trigger since R9 release D).
  # Tombstones do not set it: they are deleted rows, no reader looks at their
  # reference, and an undelete (`move_note/5`) resolves its own.
  # Call it after the vault seq lock is taken, so two writers creating the same
  # new folder queue on that lock instead of racing for the unique index
  # (`Rows.ensure/4` is safe against that race anyway). The stored `folder_*`
  # columns stay authoritative and are still written.
  defp ensure_folder_row!(user, vault_id, folder) do
    id = Rows.ensure!(user, vault_id, folder, root: true)
    id
  end

  # The folder id for a write that may already hold the batch's up-front
  # `Rows.ensure_all/3` result (`refs`: %{folder => id}): a batch resolves each
  # distinct folder once, before its per-row loop and outside the per-row
  # savepoints, and passes the map down. Without one, resolve it here.
  # A rewrite that writes a new path (a legacy unsanitized row moved to its
  # sanitized path: `inject_phase_b_fields/7` carries path columns only
  # then) names the new path's folder row, as every other path writer does.
  defp put_moved_folder_ref(changeset, %{path_ciphertext: _}, user, vault_id, folder, refs),
    do:
      Ecto.Changeset.put_change(
        changeset,
        :folder_ref_id,
        Map.get_lazy(refs || %{}, folder, fn -> ensure_folder_row!(user, vault_id, folder) end)
      )

  defp put_moved_folder_ref(changeset, _phase_b, _user, _vault_id, _folder, _refs), do: changeset

  defp folder_ref_for(nil, user, vault_id, folder), do: ensure_folder_row!(user, vault_id, folder)
  defp folder_ref_for(refs, _user, _vault_id, folder), do: Map.fetch!(refs, folder)

  @doc """
  Creates an explicit empty-folder marker row (kind="folder").

  The folder goes through `PathSanitizer.sanitize/1` first (traversal,
  absolute, null-byte, encoded-dot segments rewritten, as for note paths);
  one that sanitizes to "" is rejected as root.

  Idempotent: if a marker for this folder_hmac already exists, it is
  returned. A soft-deleted marker is undeleted in place (preserves id /
  the AAD-bound envelope). Rejects root folder ("") — root is implicit
  whenever any note exists at the top level.

  The encrypted folder name lives in `folder_ciphertext` / `folder_nonce`
  using the same row-id-bound AAD anchor existing notes already use
  (`Crypto.row_aad(:notes, :folder, id, dek_version)`). No new crypto surface.
  """
  @spec create_folder_marker(map(), map(), String.t()) ::
          {:ok, Note.t() | %{id: Ecto.UUID.t(), folder: String.t()}} | {:error, term()}
  def create_folder_marker(user, vault, folder) when is_binary(folder) do
    # Every marker write (REST, MCP, batch, materialization) lands here, so
    # this is the one guard: same rewrite notes get, never stored as given.
    case PathSanitizer.sanitize(folder) do
      "" -> {:error, :root_folder_not_marker}
      folder -> do_create_folder_marker(user, vault, folder)
    end
  end

  defp do_create_folder_marker(user, vault, folder) do
    if MarkerStop.on?(),
      do: create_explicit_folder(user, vault, folder),
      else: insert_folder_marker_row(user, vault, folder)
  end

  # Markers stopped (S6 step 4, phase 2): the folder row alone is explicit.
  # `%{id, folder}`, the row's id, whether or not this call made it explicit.
  defp create_explicit_folder(user, vault, folder) do
    with {:ok, user} <- Crypto.ensure_user_dek(user) do
      Repo.with_tenant(user.id, fn ->
        _ = Rows.make_explicit(user, vault.id, [folder])
        %{^folder => id} = Rows.ids_by_path(user, vault.id, [folder])
        %{id: id, folder: folder}
      end)
    end
  end

  # compat: the marker insert goes with the marker rows (S6 step 4, phase 3, #2523).
  defp insert_folder_marker_row(user, vault, folder) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      folder_hmac = Crypto.hmac_field(filter_key, folder)

      # Repo.with_tenant wraps the fn return in {:ok, _} (transaction).
      # Unwrap once so the public contract is {:ok, note} | {:error, _}.
      case Repo.with_tenant(user.id, fn ->
             with {:ok, marker} <-
                    upsert_folder_marker(user, vault, dek, folder, folder_hmac, fn ->
                      Engram.Vaults.next_seq!(vault.id)
                    end) do
               :ok = Rows.ensure_markers(user, vault.id, [{folder, marker.id}])
               {:ok, marker}
             end
           end) do
        {:ok, inner} -> inner
        {:error, _} = err -> err
      end
    end
  end

  # Ids or folders one client batch request may name (Engram.Batch).
  @max_batch_request Batch.batch_request_max()
  @max_batch_folders @max_batch_request

  @doc "Folders per `create_folder_markers/4` call."
  @spec max_batch_folders() :: 500
  def max_batch_folders, do: @max_batch_folders

  # Rows per folder-marker `insert_all`: `Engram.Batch.insert_rows/0`.
  @doc """
  Batch `create_folder_marker/3`: one tenant transaction and at most one
  shared `seq` for the whole batch. Each folder goes through
  `PathSanitizer.sanitize/1`; duplicate inputs collapse. Idempotent per
  folder like the single create.

  Returns `{:ok, %{folders: entries, rejected: inputs}}`: one entry per
  distinct input that names a folder, `%{input, name, created}` where `name`
  is the stored (sanitized) folder and `created` is true only when this call
  inserted or undeleted the marker; `rejected` lists the inputs that sanitize
  to the root (`..`, `""`). `{:error, :batch_too_large}` above
  #{@max_batch_folders} entries, or the first per-folder error (the whole
  batch rolls back).

  `cap:` bounds the vault's folders (nil or absent: no bound). Inputs
  past it are not made and are listed in `over_cap`.
  """
  @spec create_folder_markers(map(), map(), [String.t()], keyword()) ::
          {:ok, %{folders: [map()], rejected: [String.t()], over_cap: [String.t()]}}
          | {:error, term()}
  def create_folder_markers(user, vault, inputs, opts \\ []) when is_list(inputs) do
    with {:ok, kept, rejected} <- prepare_folder_inputs(inputs),
         names = kept |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
         {:ok, {created, past}} <- upsert_folder_batch(user, vault, names, opts[:cap]) do
      past = MapSet.new(past)
      {over_cap, kept} = Enum.split_with(kept, fn {_input, name} -> name in past end)

      folders =
        Enum.map(kept, fn {input, name} ->
          %{
            input: input,
            name: name,
            created: Map.has_key?(created, name),
            id: Map.get(created, name)
          }
        end)

      {:ok, %{folders: folders, rejected: rejected, over_cap: Enum.map(over_cap, &elem(&1, 0))}}
    end
  end

  @doc """
  The pure half of `create_folder_markers/4`, no DB: dedupes and sanitizes
  the inputs. Returns `{:ok, kept, rejected}`, where `kept` is
  `[{input, name}]` for inputs that name a folder and `rejected` lists the
  inputs that sanitize to the root, or `{:error, :batch_too_large}` above
  #{@max_batch_folders}. `kept == []` means a create would write nothing.
  """
  @spec prepare_folder_inputs([String.t()]) ::
          {:ok, [{String.t(), String.t()}], [String.t()]} | {:error, :batch_too_large}
  def prepare_folder_inputs(inputs) when length(inputs) > @max_batch_folders,
    do: {:error, :batch_too_large}

  def prepare_folder_inputs(inputs) when is_list(inputs) do
    {rejected, kept} =
      inputs
      |> Enum.uniq()
      |> Enum.map(&{&1, PathSanitizer.sanitize(&1)})
      |> Enum.split_with(fn {_input, name} -> name == "" or PathSanitizer.check(name) != :ok end)

    {:ok, kept, Enum.map(rejected, &elem(&1, 0))}
  end

  # `{created, past_cap}`: name => id for the folders this call made, and the
  # names refused by `cap`.
  defp upsert_folder_batch(_user, _vault, [], _cap), do: {:ok, {%{}, []}}

  defp upsert_folder_batch(user, vault, names, cap) do
    if MarkerStop.on?() do
      explicit_folder_batch(user, vault, names, cap)
    else
      # No cap: only a self-host that skipped releases still writes markers.
      with {:ok, created} <- upsert_marker_batch(user, vault, names), do: {:ok, {created, []}}
    end
  end

  defp explicit_folder_batch(user, vault, names, cap) do
    with {:ok, user} <- Crypto.ensure_user_dek(user) do
      Repo.with_tenant(user.id, fn -> Rows.make_explicit(user, vault.id, names, cap) end)
    end
  end

  # compat: goes with the marker rows (S6 step 4, phase 3, #2523).
  defp upsert_marker_batch(user, vault, names) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      Repo.with_tenant(user.id, fn ->
        # One seq for the batch, taken lazily: the seq feed keys on (seq, id),
        # so ties are safe, and the vault row is locked at most once. It is
        # taken by the first write's seq_fun, right BEFORE that write, never
        # after one: every note writer locks the vault row before a note row,
        # and reversing that deadlocks (40P01). An all-existing batch takes
        # no lock at all.
        seq_key = {__MODULE__, :folder_batch_seq, make_ref()}

        seq_fun = fn ->
          Process.get(seq_key) ||
            tap(Engram.Vaults.next_seq!(vault.id), &Process.put(seq_key, &1))
        end

        try do
          markers = upsert_folder_markers(user, vault, dek, filter_key, names, seq_fun)
          :ok = Rows.ensure_markers(user, vault.id, Enum.map(markers, &{&1.folder, &1.id}))
          seq = Process.get(seq_key)

          # A marker carrying this call's seq is one this call wrote; a live
          # marker found as-is (or a raced insert's winner) carries an older one.
          # Name => id, so the broadcast can name the rows it created.
          for m <- markers, seq != nil and m.seq == seq, into: %{}, do: {m.folder, m.id}
        after
          Process.delete(seq_key)
        end
      end)
    end
  end

  # Set-based `upsert_folder_marker/6`: a fixed handful of statements for the
  # whole batch (find, undelete, insert, re-find) instead of ~3 round trips per
  # folder. Returns hydrated markers in `folders` order. `seq_fun` is first
  # called right before the first write, as the lock-ordering note on
  # `upsert_folder_batch/3` requires. The batch is capped at
  # #{@max_batch_folders}, so one insert_all stays far below Postgres'
  # 65,535-parameter limit.
  defp upsert_folder_markers(user, vault, dek, filter_key, folders, seq_fun) do
    hmacs = Enum.map(folders, &Crypto.hmac_field(filter_key, &1))

    # Map.new/2 keeps the LAST row per hmac, so sort live markers last and
    # tombstones oldest-first: the live row wins, else the newest tombstone,
    # the same pick as find_folder_marker/3 (#2121). Postgres row order is not
    # an order, so the tombstones must be sorted, not just partitioned.
    {live_rows, tombstones} =
      user
      |> folder_markers_by_hmac_query(vault, hmacs)
      |> Repo.all()
      |> Enum.split_with(&is_nil(&1.deleted_at))

    existing =
      Map.new(
        Enum.sort_by(tombstones, & &1.deleted_at, DateTime) ++ live_rows,
        &{&1.folder_hmac, &1}
      )

    dead_ids = for {_, %Note{deleted_at: %DateTime{}, id: id}} <- existing, do: id

    revived =
      if dead_ids == [] do
        []
      else
        {_, rows} =
          from(n in scoped(user, vault), where: n.id in ^dead_ids, select: n)
          |> Repo.update_all(
            set: [
              deleted_at: nil,
              delete_op_id: nil,
              updated_at: DateTime.utc_now(),
              seq: seq_fun.()
            ]
          )

        rows
      end

    missing =
      for {folder, hmac} <- Enum.zip(folders, hmacs), not Map.has_key?(existing, hmac) do
        {folder, hmac}
      end

    inserted =
      if missing == [] do
        []
      else
        now = DateTime.utc_now()
        seq = seq_fun.()

        rows =
          for {folder, hmac} <- missing do
            id = mint_id()
            {ct, nonce} = Envelope.encrypt(folder, dek, Crypto.aad_for_row(:notes, :folder, id))

            %{
              id: id,
              kind: "folder",
              user_id: user.id,
              vault_id: vault.id,
              version: 1,
              dek_version: Crypto.row_version_aad_bound(),
              mtime_at: FileTime.to_at!(DateTime.to_unix(now)),
              folder_ciphertext: ct,
              folder_nonce: nonce,
              folder_hmac: hmac,
              tags_hmac: [],
              seq: seq,
              created_at: now,
              updated_at: now
            }
          end

        # DO NOTHING (no conflict_target) for the same reason as
        # `insert_folder_marker/6`: a concurrent create of the same folder must
        # not abort the transaction. The re-find below collapses to the winner.
        # Batched so the protocol bind cap does not depend on the caller's
        # batch limit staying where it is today.
        rows
        |> Enum.chunk_every(Batch.insert_rows())
        |> Enum.each(&Repo.insert_all(Note, &1, on_conflict: :nothing))

        user
        |> folder_markers_by_hmac_query(vault, Enum.map(missing, &elem(&1, 1)))
        |> where([n], is_nil(n.deleted_at))
        |> Repo.all()
      end

    live = for {_, %Note{deleted_at: nil} = m} <- existing, do: m
    by_hmac = Map.new(live ++ revived ++ inserted, &{&1.folder_hmac, &1})

    Enum.map(hmacs, fn hmac ->
      case by_hmac do
        %{^hmac => marker} ->
          hydrate_folder_marker(marker, dek)

        _ ->
          Repo.rollback(
            Ecto.Changeset.add_error(
              Note.changeset(%Note{}, %{}),
              :folder,
              "insert raced and vanished"
            )
          )
      end
    end)
  end

  @doc """
  The folder hashes, among `hmacs`, that a LIVE folder marker of the vault
  sits at. One read on the marker key index; for `Folders.Rows.soft_delete/4`,
  which keeps those folder rows.
  """
  @spec live_folder_marker_hmacs(map(), Ecto.UUID.t(), [binary()]) :: MapSet.t(binary())
  def live_folder_marker_hmacs(_user, _vault_id, []), do: MapSet.new()

  def live_folder_marker_hmacs(user, vault_id, hmacs) do
    user
    |> folder_markers_by_hmac_query(vault_id, hmacs)
    |> where([n], is_nil(n.deleted_at))
    |> distinct(true)
    |> select([n], n.folder_hmac)
    |> Repo.all()
    |> MapSet.new()
  end

  defp folder_markers_by_hmac_query(user, vault, hmacs) do
    ids? = Keys.ids?()

    from(n in scoped(user, vault),
      where: n.kind == "folder",
      where: ^Keys.in_any(:folder, hmacs, ids?),
      where: ^Keys.kind_match(:folder, ids?)
    )
  end

  # Shared by the single and batch creates. `seq_fun` is only called when a
  # row is written, so an idempotent single create on a live marker never
  # takes the vault row lock.
  defp upsert_folder_marker(user, vault, dek, folder, folder_hmac, seq_fun) do
    case find_folder_marker(user, vault, folder_hmac) do
      {:ok, %Note{deleted_at: nil} = existing} ->
        {:ok, hydrate_folder_marker(existing, dek)}

      {:ok, %Note{} = soft_deleted} ->
        soft_deleted
        |> Ecto.Changeset.change(
          deleted_at: nil,
          delete_op_id: nil,
          updated_at: DateTime.utc_now()
        )
        |> Ecto.Changeset.put_change(:seq, seq_fun.())
        |> Repo.update()
        |> case do
          {:ok, undeleted} -> {:ok, hydrate_folder_marker(undeleted, dek)}
          {:error, _} = err -> err
        end

      :not_found ->
        insert_folder_marker(user, vault, dek, folder, folder_hmac, seq_fun)
    end
  end

  # Folder marker rows have only folder_* ciphertext populated, so
  # Crypto.maybe_decrypt_note_fields/2 short-circuits (needs path or
  # content present). Decrypt the folder field directly here.
  defp hydrate_folder_marker(%Note{} = marker, dek) do
    case marker_folder(marker, dek) do
      {:ok, folder} -> %{marker | folder: folder}
      :error -> raise "failed to decrypt folder marker id=#{marker.id}"
    end
  end

  defp marker_folder(%Note{} = marker, dek) do
    folder_aad = Crypto.row_aad(:notes, :folder, marker.id, marker.dek_version)
    Envelope.decrypt(marker.folder_ciphertext, marker.folder_nonce, dek, folder_aad)
  end

  # Tombstones included on purpose: upsert_folder_marker/6 revives one in
  # place so the folder keeps its id. A name can hold one live marker plus any
  # number of tombstones with the same hmac (the unique index covers live rows
  # only, and a rename onto a deleted name moves the old marker in beside the
  # name's tombstone), so take the live row, else the newest tombstone (#2121).
  defp find_folder_marker(user, vault, folder_hmac) do
    ids? = Keys.ids?()

    row =
      Repo.one(
        from(n in scoped(user, vault),
          where: n.kind == "folder",
          where: ^Keys.eq(:folder, folder_hmac, ids?),
          where: ^Keys.kind_match(:folder, ids?),
          order_by: [desc_nulls_first: n.deleted_at],
          limit: 1
        )
      )

    if row, do: {:ok, row}, else: :not_found
  end

  defp insert_folder_marker(user, vault, dek, folder, folder_hmac, seq_fun) do
    marker_id = mint_id()
    now = DateTime.utc_now()
    folder_aad = Crypto.aad_for_row(:notes, :folder, marker_id)
    {folder_ct, folder_nonce} = Envelope.encrypt(folder, dek, folder_aad)

    attrs = %{
      kind: "folder",
      user_id: user.id,
      vault_id: vault.id,
      version: 1,
      dek_version: Crypto.row_version_aad_bound(),
      mtime: DateTime.to_unix(now) + 0.0,
      folder_ciphertext: folder_ct,
      folder_nonce: folder_nonce,
      folder_hmac: folder_hmac
    }

    changeset =
      %Note{id: marker_id}
      |> Note.changeset(attrs)
      |> Ecto.Changeset.put_change(:seq, seq_fun.())

    # INSERT ... ON CONFLICT DO NOTHING on the folder-marker partial unique
    # index. A concurrent create of the same folder races us: find_folder_marker
    # saw :not_found, then this insert collides on `notes_user_vault_folder_marker`.
    # A bare insert would raise a unique violation that aborts the WHOLE enclosing
    # Repo.with_tenant transaction — its trailing role-reset query then 25P02s and
    # the caller 500s. ON CONFLICT DO NOTHING no-ops the loser's insert at the SQL
    # level instead, leaving the transaction healthy. Folder creation is
    # idempotent, so we collapse to whichever live marker now occupies the path
    # (ours if we won, the winner's otherwise). The index is partial
    # (WHERE deleted_at IS NULL), so the occupant is always a LIVE marker; match
    # deleted_at: nil explicitly to stay correct even if find_folder_marker (no
    # deleted_at filter) ever returns a tombstone. No conflict_target — the only
    # unique index a kind="folder" row can violate is notes_user_vault_folder_marker;
    # a bare DO NOTHING (as the insert_all sites elsewhere do) sidesteps the
    # partial-index conflict_target fragment-matching footgun.
    case Repo.insert(changeset, on_conflict: :nothing) do
      {:ok, _} ->
        case find_folder_marker(user, vault, folder_hmac) do
          {:ok, %Note{deleted_at: nil} = marker} ->
            {:ok, hydrate_folder_marker(marker, dek)}

          _ ->
            {:error, Ecto.Changeset.add_error(changeset, :folder, "insert raced and vanished")}
        end

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Soft-deletes an explicit folder marker. Has no effect on real notes
  living under the same folder path — those continue to derive the
  folder in `list_folders_with_counts/2`.

  Returns `{:ok, :deleted}` when a marker was found and removed, or
  `{:ok, :not_found}` for idempotent no-op. The controller surfaces 204
  in both cases.
  """
  @spec delete_folder_marker(map(), map(), String.t()) ::
          {:ok, :deleted | :not_found} | {:error, term()}
  def delete_folder_marker(user, vault, folder) when is_binary(folder) do
    with {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      folder_hmac = Crypto.hmac_field(filter_key, folder)

      # Repo.with_tenant wraps the fn return in {:ok, _} (transaction).
      # Unwrap once so the public contract is {:ok, :deleted | :not_found} | {:error, _}.
      case Repo.with_tenant(user.id, fn ->
             case find_folder_marker(user, vault, folder_hmac) do
               {:ok, %Note{deleted_at: nil} = marker} ->
                 marker
                 |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
                 |> Ecto.Changeset.put_change(:seq, Engram.Vaults.next_seq!(vault.id))
                 |> Repo.update()
                 |> case do
                   {:ok, _} ->
                     # Notes under the folder keep it alive; it is just no
                     # longer an explicit one.
                     :ok = Rows.unmark_explicit(user, vault.id, folder)
                     {:ok, :deleted}

                   {:error, _} = err ->
                     err
                 end

               # No live marker: a row left explicit without one (before the
               # explicit-flag reconcile, or once markers stop) is still
               # listed, so the delete clears it (S6 step 4, #2639 review H1).
               _no_live_marker ->
                 if Rows.clear_explicit(user, vault.id, folder),
                   do: {:ok, :deleted},
                   else: {:ok, :not_found}
             end
           end) do
        {:ok, inner} -> inner
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Creates or updates a note. Sanitizes path, extracts metadata, computes content_hash.
  Returns {:ok, note} or {:error, changeset}.

  A `base_hash` in `attrs` (the `content_hash` the writer read) makes it an
  edit: a moved-on row answers `{:error, :version_conflict, note}`, and NO
  live row at the path or id answers `{:error, :stale_base}` instead of
  creating one. With an `id` too, the edit is for that note: when the path
  holds another one, that one comes back as the `:version_conflict` (#3482).
  An id this vault does not know is ignored.

  Options:

    * `actor:` (required) the history actor (#1710): `"sync"`, `"mcp"`,
      `"api:<key_id>"`, `"link_rewrite"`, `"maintenance"` or `"system"`. No
      default, so a new caller cannot silently file its edits under another
      writer's version.
    * `surface:` the analytics surface of a `"sync"` write (`"web"` or
      `"obsidian_sync"`, from `EngramWeb.RequestMeta.surface/1`). Other actors
      imply it; see `created_surface/1`.
    * `announce_vault_populated: false` — suppress the `vault_populated`
      broadcast for a write the SERVER originated. See the call site; the
      welcome-note seed is the only caller that passes it.
    * `locked_note: note`: the row `get_note_for_update/3` locked in this
      transaction. The write uses it instead of looking the path up again.
    * `merge_doc: doc`: with `locked_note:`, the tail-replayed doc from
      `authoritative_doc/2` that the new content was derived from. The merge
      diffs into it instead of replaying the tail again.
    * `require_base: true` — refuse (`{:error, :version_conflict, note}`) to
      replace an EXISTING note when no `base_hash` is declared (#2480). For
      writers that must not blind-overwrite: MCP and external REST callers.
      Creating a new note, and re-pushing the content the note already holds,
      need no base.
    * `lean_unchanged: true` — a push that changed nothing (stored hash equals
      the pushed one, no `force:`) returns `{:ok, {:unchanged, note}}`: the
      undecrypted row with `path`, `folder` and `served_hash` set, no field
      decrypt. Only the REST controller passes it; it renders ids and hashes.
    * `keep_opaque_canvas: true` — store a non-empty `.canvas` body that
      `CanvasCodec` cannot parse as given (the row keeps the bytes, the doc is
      untouched) instead of `{:error, {:invalid_canvas, rule}}`. For the
      user's own sync clients and maintenance rewrites of stored bytes.
    * `reindex: true`: queue the links and embed jobs though the text's hash did
      not change, and rebuild the note's index from its text.
    * `broadcast_from: pid` — emit the `note_changed` broadcast via
      `Endpoint.broadcast_from/4` so the given subscriber (the pushing
      channel process) is excluded. Channel pushes pass `self()`; HTTP
      pushes have no socket to exclude and use plain broadcast.
  """
  @spec upsert_note(map(), map(), map(), keyword()) ::
          {:ok, Note.t()}
          | {:ok, {:unchanged, Note.t()}}
          | {:error, Ecto.Changeset.t()}
          | {:error, :version_conflict, Note.t()}
          | {:error, {:notes_cap_reached, non_neg_integer(), non_neg_integer()}}
          | {:error, atom()}
  def upsert_note(user, vault, attrs, opts) do
    unless is_binary(Keyword.fetch!(opts, :actor)),
      do: raise(ArgumentError, "upsert_note/4 :actor must be a string")

    path = attrs["path"] || attrs[:path]
    # Scrub invalid UTF-8 before it is hashed/encrypted/stored: content is kept
    # as `bytea` ciphertext (no Postgres UTF-8 guard), and stray bytes later
    # crash Jason at every JSON boundary (search, sync Channel). Valid content
    # is unchanged, so the content_hash is stable for the common case.
    content = (attrs["content"] || attrs[:content] || "") |> Helpers.scrub_utf8(:write)
    mtime = attrs["mtime"] || attrs[:mtime]
    client_id = attrs["id"] || attrs[:id]

    opts = put_base_hash_opt(opts, attrs)

    with :ok <- check_size(content),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, sanitized_path} <- validate_path(path),
         :ok <- check_canvas(path, content, opts),
         {:ok, hash} <- content_hash(user, content),
         # The doc (and so the stored content_hash) holds LF for a markdown note
         # (`maybe_merge_crdt`), so a CRLF body is also named by its LF hash:
         # without it an identical CRLF re-push never matched and rewrote the row.
         {:ok, pushed} <- pushed_hashes(user, content, LineEndings.for_path(content, path), hash) do
      opts = Keyword.put(opts, :pushed_hashes, pushed)
      folder = Helpers.extract_folder(sanitized_path)
      now = DateTime.utc_now()
      # #1710: decided once, before the transaction (see Revisions moduledoc).
      recording = Revisions.recording?(user)
      opts = Keyword.put(opts, :recording, recording)

      base_attrs = %{
        # Belt-and-suspenders: schema default is "note", but stamping it
        # explicitly here keeps the kind invariant intact even if a future
        # caller bypasses the default (e.g., raw insert_all). The partial
        # unique indexes split by kind, so this is what lets a real note
        # coexist with a folder marker at the same path string.
        kind: "note",
        content: content,
        # Every write path replaces these with crdt.title/crdt.tags, derived
        # from the CRDT-merged text. The keys stay because those paths use
        # `%{base_attrs | ...}`, which requires them to exist.
        title: nil,
        tags: nil,
        content_hash: hash,
        mtime: mtime,
        user_id: user.id,
        vault_id: vault.id,
        created_at: now,
        updated_at: now
      }

      base_attrs = put_client_ctime(base_attrs, attrs)

      opts = prepare_expected(opts, base_attrs, user, sanitized_path, folder)

      # NOT gated (Vaults.SeqGate): this transaction runs the CRDT merge and
      # field encryption before its seq bump, and a no-op re-push takes no seq
      # lock at all. Gating it serialized merges per vault (PR 2356 review).
      result =
        Repo.with_tenant(user.id, fn ->
          # Built inside the tenant transaction: its moved-folder probe
          # (`Location.named?/2`) is one statement here, not a transaction,
          # and none when a read-modify-write hands its read's answer in
          # (`named?:`). A retry re-probes (`requery`).
          requery = fn named? ->
            user
            |> note_by_path_query(vault, sanitized_path, :all, named?: named?)
            |> Crypto.unwrap_key!()
          end

          %{
            query: requery.(opts[:named?]),
            requery: fn -> requery.(nil) end,
            locked: Keyword.get(opts, :locked_note),
            expected: Keyword.get(opts, :expected_note),
            client_id: client_id,
            vault: vault,
            base: base_attrs,
            user: user,
            path: sanitized_path,
            folder: folder,
            opts: opts
          }
          |> lookup_and_write(write_retries(opts))
          |> commit_content(user, opts, recording)
        end)

      case lean_unchanged(result, opts, sanitized_path, folder) do
        {:ok, :stale_expected} ->
          {:error, :stale_note}

        # `lean_unchanged:` caller, hash-equal push: nothing persisted and the
        # caller renders ids and hashes only, so the field decrypt is skipped.
        {:ok, {:unchanged, note}} ->
          maybe_log_path_rewrite(user, vault, path, sanitized_path, note.id)
          {:ok, {:unchanged, note}}

        {:ok, {:ok, {prev_hash, note, _merged_text, served_hash}}} ->
          note = %{decrypt_or_raise!(note, user) | served_hash: served_hash}
          maybe_log_path_rewrite(user, vault, path, sanitized_path, note.id)

          # Hash equality means do_update_note short-circuited (no version/seq
          # change persisted) — broadcasting would fan a phantom change out to
          # every connected device. Inserts (prev_hash nil) and real updates
          # always differ, so they broadcast as before; forced rewrites may
          # keep the same hash (e.g. a tags repair) but did persist a change.
          _ =
            if not unchanged_push?(prev_hash, note, opts) do
              :ok = broadcast_change(user, vault.id, "upsert", note.path, note, opts)
            end

          if is_nil(prev_hash) do
            # FTUX vault page listens for this — fires when an empty vault
            # gets its first note (typical case: Obsidian plugin completes
            # its first sync push).
            #
            # `announce_vault_populated: false` exists for ONE caller: the
            # welcome-note seed (`Engram.Vaults.WelcomeNote`), which writes note
            # #1 microseconds after the vault is created. Without the opt the
            # seed satisfies the 0->1 probe itself, and both waiting screens —
            # onboarding's "install the plugin" step and /link — forward the
            # user into a vault holding nothing but the sample note while their
            # real first sync has not started. The event means "a device pushed
            # something", so a write we made on the user's behalf must not fire it.
            if Keyword.get(opts, :announce_vault_populated, true) do
              maybe_broadcast_vault_populated(user, vault)
            end

            # Funnel telemetry — emit once per real creation so the funnel
            # doesn't double-count idempotent re-pushes of unchanged notes.
            :ok =
              Repo.after_commit(fn ->
                Engram.Analytics.track(user, "note_created", %{
                  vault_id: vault.id,
                  surface: created_surface(opts)
                })
              end)
          end

          {:ok, note}

        {:ok, {:ok, {:moved, _prev_hash, note, _merged_text, _content_hash}}} ->
          # An id-keyed rename moved an existing row to a new path (move_note).
          # Re-embed only when the content actually changed (a pure rename keeps
          # the same hash), but ALWAYS broadcast: the move persisted a real
          # change (path/seq/version), and skipping the broadcast on hash
          # equality would strand peers with the old-path delete and no
          # new-path upsert until they next pull.
          note = decrypt_or_raise!(note, user)
          maybe_log_path_rewrite(user, vault, path, sanitized_path, note.id)
          :ok = broadcast_change(user, vault.id, "upsert", note.path, note, opts)
          {:ok, note}

        {:ok, {:conflict, existing}} ->
          # Concurrent-insert race: two clients both saw nil on the lookup and
          # both tried to INSERT the same new path. The loser's ON CONFLICT DO
          # NOTHING no-ops the insert; we re-fetch and find the winner's row
          # instead of our own id. Log server-side so the race is detectable in
          # triage, then return the existing note so the caller (channel / REST
          # controller) can hand back a 409 that the client reconciles.
          Logger.warning(
            "note_concurrent_insert_race",
            Metadata.with_category(:warning, :sync,
              user_id: user.id,
              vault_id: vault.id,
              note_id: existing.id,
              server_version: existing.version
            )
          )

          # Phase B.3: virtual path/folder/tags need to be populated from
          # ciphertext before the controller serializes the conflict response.
          {:error, :version_conflict, shown_note(user, existing)}

        {:ok, {:stale_base, existing, view}} ->
          # Phase 0 stale-base gate: the writer declared a base_hash the row no
          # longer holds. Refused to merge (a stale full-content push deletes
          # newer content convergently — 2026-07-07 reconnect clobber). Distinct
          # greppable key so the rate is monitorable in Loki.
          log_stale_base(user, vault, existing, view, opts[:base_hash])

          {:error, :version_conflict,
           if(view, do: Location.with_shown_path(user, view), else: shown_note(user, existing))}

        {:ok, {refusal, existing}} when refusal in [:other_note, :base_required] ->
          # Its own key per refusal, so each rate is monitorable.
          Logger.warning(
            refusal_log_key(refusal),
            Metadata.with_category(:warning, :sync,
              user_id: user.id,
              vault_id: vault.id,
              note_id: existing.id,
              server_version: existing.version
            )
          )

          {:error, :version_conflict, served_note(user, existing)}

        {:ok, {:id_collision, live}} ->
          # A push carried a note_id that already names a LIVE note at another
          # path. Refused to move/merge (that destroys the live note). Log with
          # a distinct, greppable key so this class — invisible until the
          # 2026-07-06 corruption incident — is monitorable in Loki, then hand
          # back a conflict so the client reconciles (re-mints its id / pulls).
          Logger.warning(
            "note_id_collision_rejected",
            Metadata.with_category(:warning, :sync,
              user_id: user.id,
              vault_id: vault.id,
              note_id: live.id,
              server_version: live.version
            )
          )

          {:error, :version_conflict, shown_note(user, live)}

        {:ok, {:error, changeset}} ->
          {:error, changeset}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc """
  Fills `ctime` for existing live notes from `[%{path, ctime}]` in ONE statement.

  Metadata-only: touches no content, version, seq, `updated_at` or CRDT
  state, emits no fan-out, and fills only NULL ctimes, so it is idempotent and
  never clobbers a value (re-sends and older plugins are harmless). It also
  fills `eff_created` where the note has no created date yet (the
  `notes_eff_created_live` index): those rows take one non-HOT version, once.
  Unknown paths and unusable ctimes are skipped. Returns
  `{:ok, updated_count}`.
  """
  @spec set_client_ctimes(map(), map(), [%{path: String.t(), ctime: number()}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def set_client_ctimes(_user, _vault, []), do: {:ok, 0}

  def set_client_ctimes(user, vault, entries) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      # `ctime_at` (`Engram.FileTime`; the controller refused an
      # out-of-range ctime, so `to_at!/1` holds). The stored
      # created date is the frontmatter's when the note has one, else this
      # ctime: with no ctime until now it is the frontmatter's or NULL, so
      # `COALESCE(eff_created, ctime)` is its new value. Rows with a
      # frontmatter date keep `eff_created`; the others change one indexed
      # value, once per note.
      times = Map.new(entries, &{PathSanitizer.sanitize(&1.path), &1.ctime * 1.0})

      Repo.with_tenant!(user.id, fn ->
        # Release O: by name alone once names are the only address
        # (`Location.names_only?/0`; release P drops the path index the
        # keyed join probes). Otherwise release N's keyed join, then names.
        names_only? = Location.names_only?()
        by_key = Map.new(times, fn {path, c} -> {Crypto.hmac_field(filter_key, path), c} end)

        {keyed, _} =
          if names_only?,
            do: {0, nil},
            else: Repo.update_all(ctimes_query(user, vault, by_key, :path_hmac), [])

        # Release M: a note with no stored path key (release N's shape) is
        # found by name (`keyless_ids_at/3`, one probe while none exists).
        named =
          if names_only?,
            do: Location.named_ids_at(user, vault_id(vault), Map.keys(times)),
            else: keyless_ids_at(user, vault, Map.keys(times))

        by_id = for {path, id} <- named, into: %{}, do: {id, times[path]}

        {by_name, _} =
          if by_id == %{},
            do: {0, nil},
            else: Repo.update_all(ctimes_query(user, vault, by_id, :id), [])

        {:ok, keyed + by_name}
      end)
    end
  end

  # The ctime UPDATE over `keys => ctime`, joined on `column`: `path_hmac`
  # (keys are HMACs) or `id` (keys are note ids). Only rows with no ctime
  # yet. Each join compares the plain column, so it drives its index.
  defp ctimes_query(user, vault, keys, column) do
    {ks, ats, effs} =
      Enum.reduce(keys, {[], [], []}, fn {k, c}, {ks, as, es} ->
        {[k | ks], [FileTime.to_at!(c) | as], [EffectiveDates.stored(nil, c) | es]}
      end)

    query =
      case column do
        :path_hmac ->
          from(n in scoped_live(user, vault),
            join:
              v in fragment(
                "SELECT * FROM unnest(?::bytea[], ?::timestamptz[], ?::bigint[]) AS t(h, a, e)",
                ^ks,
                ^ats,
                ^effs
              ),
            on: n.path_hmac == field(v, :h)
          )

        :id ->
          from(n in scoped_live(user, vault),
            join:
              v in fragment(
                "SELECT * FROM unnest(?::uuid[], ?::timestamptz[], ?::bigint[]) AS t(h, a, e)",
                type(^ks, {:array, Ecto.UUID}),
                ^ats,
                ^effs
              ),
            on: n.id == field(v, :h)
          )
      end

    from([n, v] in query,
      where: is_nil(n.ctime_at) and n.kind == "note",
      update: [
        set: [
          ctime_at: field(v, :a),
          eff_created: fragment("COALESCE(?, ?)", n.eff_created, field(v, :e))
        ]
      ]
    )
  end

  @doc """
  Stores the file times a CRDT socket frame carried (`mtime` / `ctime`, epoch
  seconds, either may be absent or unusable) on one live note, in ONE statement.

  Metadata-only, like `set_client_ctimes/3`: touches no content, content hash,
  version, seq, `updated_at` or CRDT state and emits no fan-out, so a time can
  never make an identical-content frame look like a change. mtime only moves
  forward (`GREATEST`: an edit frame can leave before Obsidian saves the
  file); a stored ctime is never replaced (`COALESCE`). The effective dates
  follow the same rules: `eff_updated` unless the note has a frontmatter
  updated date, `eff_created` only where none is stored. Unusable values are
  dropped by `FileTime.from_frame/2`. Returns `{:ok, updated_count}`.
  """
  @spec put_frame_times(map(), map(), Ecto.UUID.t(), term(), term()) :: {:ok, non_neg_integer()}
  def put_frame_times(user, vault, note_id, mtime, ctime) do
    now = DateTime.utc_now()
    m = FileTime.from_frame(mtime, now)
    c = FileTime.from_frame(ctime, now)

    if is_nil(m) and is_nil(c) do
      {:ok, 0}
    else
      {:ok, put_frame_times_at(user, vault, note_id, m, c)}
    end
  end

  defp put_frame_times_at(user, vault, note_id, m, c) do
    mtime_changed =
      if m, do: dynamic([n], is_nil(n.mtime_at) or n.mtime_at < ^m), else: dynamic(false)

    ctime_changed = if c, do: dynamic([n], is_nil(n.ctime_at)), else: dynamic(false)

    set =
      [
        mtime_at: m && dynamic([n], fragment("GREATEST(?, ?)", n.mtime_at, ^m)),
        eff_updated:
          m &&
            dynamic(
              [n],
              fragment(
                "COALESCE(?, floor(extract(epoch FROM GREATEST(?, ?)))::bigint)",
                n.fm_updated,
                n.mtime_at,
                ^m
              )
            ),
        ctime_at: c && dynamic([n], fragment("COALESCE(?, ?)", n.ctime_at, ^c)),
        eff_created:
          c &&
            dynamic(
              [n],
              fragment("COALESCE(?, ?, ?)", n.eff_created, n.fm_created_s, ^DateTime.to_unix(c))
            )
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    query =
      from(n in scoped_live_id(user, vault, note_id),
        where: n.kind == "note",
        where: ^dynamic(^mtime_changed or ^ctime_changed),
        update: [set: ^set]
      )

    {n, _} = Repo.with_tenant!(user.id, fn -> Repo.update_all(query, []) end)
    n
  end

  # Only carry ctime when sent: the key's absence leaves a stored value
  # untouched on update (older plugins must not null it). Same rule as
  # POST /notes/ctime: a number > 0, anything else is ignored rather than
  # failing the whole push.
  defp put_client_ctime(base_attrs, attrs) do
    case attrs["ctime"] || attrs[:ctime] do
      ctime when is_number(ctime) and ctime > 0 -> Map.put(base_attrs, :ctime, ctime)
      _ -> base_attrs
    end
  end

  # ctime is the file's creation time, and another device's copy has its own
  # (when that device synced the file down). The first ctime stored wins, as
  # in set_client_ctimes/3; an edit only fills one the note never had.
  defp keep_stored_ctime(attrs, %Note{} = note) do
    case FileTime.ctime(note) do
      nil -> attrs
      ctime -> Map.put(attrs, :ctime, ctime)
    end
  end

  defp insert_new_note(base_attrs, user, sanitized_path, folder, client_id, lookup_query) do
    # Pricing v2 §G — server-side notes_cap enforcement. Free tier defaults
    # to 2k notes; Starter 20k; Pro 40k. Resolver returns nil for
    # the unlimited case, in which check_limit is a no-op. The current count is
    # a maintained counter (usage_meters.notes_count), not a per-insert
    # COUNT(*); we increment it inside this tenant transaction so it stays
    # atomic with the INSERT.
    #
    # The check itself is best-effort, not a hard guarantee: read-then-insert
    # is non-atomic, so concurrent inserts can land slightly over the cap. This
    # matches the COUNT(*) approach it replaced (same TOCTOU window) and is fine
    # for a soft abuse-deterrent cap. A hard cap would need a conditional
    # UPDATE ... WHERE notes_count < limit gating the insert.
    # Resolved BEFORE the cond, exactly as the inlined version was: the COUNT
    # must not move behind `recently_deleted_twin?/4`.
    cap_check = check_notes_cap(user)

    cond do
      recently_deleted_twin?(
        user,
        base_attrs.vault_id,
        sanitized_path,
        read_pushed_hashes(base_attrs, Map.get(base_attrs, :embed_opts, []))
      ) ->
        # Delete-wins race: this is a fresh create (no live path match, no
        # client-id match) at a path an explicit delete tombstoned seconds ago,
        # carrying identical content — i.e. another device re-pushing the note
        # it still holds. Refuse so the delete stands; the client converges by
        # dropping its local copy. Resurrect-by-id (rename restore) never
        # reaches here — it takes move_note's branch on a client-id match.
        {:error, :recently_deleted}

      match?({:error, _}, cap_check) ->
        cap_check

      true ->
        # T3.6 — pre-allocate the row id so the AAD bind string
        # ("notes:<column>:<id>") can be computed before INSERT. As of the
        # PG18 + UUIDv7 rework (Phase B), the id is minted app-side via
        # `mint_id/0` (v7 uuid) instead of pulled from a bigserial sequence.
        # Phase I — accept a client-supplied uuid so the plugin / SDK can
        # mint offline and push under a stable id. Falls back to server mint
        # when nil or malformed.
        note_id =
          case client_id && Ecto.UUID.cast(client_id) do
            {:ok, valid_uuid} -> valid_uuid
            _ -> mint_id()
          end

        case do_bare_insert(base_attrs, user, sanitized_path, folder, note_id, lookup_query) do
          # Tagged so commit_content/4 knows do_bare_insert/7 queued its job.
          {:inserted, inserted, crdt} ->
            {:ok, {:inserted, inserted, crdt.merged_text, crdt.content_hash}}

          {:raced, existing} ->
            # Concurrent create won; report a version conflict (→ 409) the client
            # reconciles, exactly like a stale-version write.
            {:conflict, existing}

          {:error, _} = err ->
            err
        end
    end
  end

  # Shared create leg for a brand-new note row at a brand-new path, used by both
  # insert_new_note/7 (REST/MCP/web) and genesis_insert_bare/6 (crdt_create).
  # crdt merge → encrypt → phase_b/okf/parse_status → seq → INSERT ON CONFLICT
  # DO NOTHING → re-fetch. The two callers differ ONLY in what they map the
  # neutral result to (REST returns a raw 4-tuple + {:conflict, _}; genesis
  # decrypts inline + tags :announce / :version_conflict), so this returns a
  # caller-agnostic result and each maps it to its own contract:
  #   {:inserted, %Note{}, crdt_map} — our row won; counter already bumped
  #   {:raced, %Note{}}              — a concurrent create won the path
  #   {:error, Changeset.t()}        — validation/insert error (or a bare
  #                                     {:error, term} from merge/encrypt)
  #
  # INSERT ... ON CONFLICT DO NOTHING on the live-note partial unique index: a
  # concurrent upsert of the same new path raced us — both saw `nil` on the
  # lookup, so both reach here. A bare insert would raise a
  # notes_user_vault_path_v2 unique violation that aborts the whole tenant
  # transaction (its trailing role-reset query then 25P02s → controller 500),
  # and the plugin's offline-queue flush treats a 500 as fatal (breaks the
  # drain, flips offline) — the test_24 replay flake. ON CONFLICT DO NOTHING
  # no-ops the loser's insert at the SQL level instead, leaving the transaction
  # healthy. We then re-fetch and compare ids to tell winner (we inserted our
  # row) from loser (someone else's row now occupies the path). No
  # conflict_target — the only unique index a kind="note" row can violate is
  # notes_user_vault_path_v2; a bare DO NOTHING (matching the insert_all sites
  # elsewhere in this module) sidesteps the partial-index conflict_target
  # fragment-matching footgun.
  #
  # ...but notes_user_vault_path_v2 is NOT the only unique index a row can
  # violate: the PRIMARY KEY on `id` is one too, and it is GLOBAL while every
  # lookup here is vault-scoped. A client that pushes a note id already owned by
  # another vault (copy a vault, keep its ids, sync into a fresh one) therefore
  # took this route: classify_by_id scopes to the vault and says :none → the path
  # lookup says nil → INSERT hits the PK → DO NOTHING swallows it → the re-fetch
  # (path-keyed, vault-scoped) finds nothing → "insert raced and vanished" → a
  # generic create_failed the client retries forever under the SAME colliding id.
  # The note was dropped, silently and permanently.
  #
  # So `nil` here means "our insert no-op'd AND no live row owns this path" —
  # the conflict was on the id, not the path. remint_own_id/7 decides from there;
  # see its comment for which collisions re-mint and which still 422. When it does
  # re-mint it recurses ONCE (`remint?` bounds it; a fresh v7 uuid cannot collide
  # again), and the row returns through the normal success path, so the real id
  # reaches the client in the crdt_create ack's doc_id / the REST body and the
  # plugin's existing ADOPT path remaps the note to it (sync.ts
  # applyCrdtCreateAck + pushFile's live adopt).
  #
  # Fixing it HERE rather than replying a new error reason is deliberate: this leg
  # is shared by REST/MCP/web and crdt_create, and re-minting also repairs
  # already-released plugins, which a new reason code could not.
  defp do_bare_insert(
         base_attrs,
         user,
         sanitized_path,
         folder,
         note_id,
         lookup_query,
         remint? \\ true
       ) do
    # `crdt_doc` (genesis only) and `embed_opts` (the upsert's write opts) ride
    # in the attrs so a re-mint keeps them.
    {crdt_doc, insert_attrs} = Map.pop(base_attrs, :crdt_doc)
    {write_opts, insert_attrs} = Map.pop(insert_attrs, :embed_opts, [])
    {folder_cap?, insert_attrs} = Map.pop(insert_attrs, :folder_cap?, true)

    with {:ok, crdt} <-
           maybe_merge_crdt(
             nil,
             insert_attrs.content,
             user,
             note_id,
             insert_attrs.vault_id,
             sanitized_path,
             crdt_doc
           ),
         merged_attrs = %{
           insert_attrs
           | content: crdt.merged_text,
             title: crdt.title,
             tags: crdt.tags,
             content_hash: crdt.content_hash
         },
         {:ok, encrypted} <- Crypto.encrypt_note_fields(merged_attrs, user, note_id) do
      phase_b =
        inject_phase_b_fields(
          encrypted,
          user,
          note_id,
          sanitized_path,
          folder,
          crdt.tags,
          nil,
          :live
        )
        |> inject_frontmatter_fields(user, note_id, crdt.merged_text)
        |> put_crdt_state(crdt, user, note_id, sanitized_path)

      changeset = Note.changeset(%Note{id: note_id}, phase_b)

      # Lock order: the vault seq lock BEFORE any note row write. Every other
      # writer (append, move, rename, get_note_for_update/3) takes the vault row
      # first, so inserting first and locking after deadlocks against them
      # (Postgres 40P01). Pinned by crdt_create_query_budget_test.exs.
      # R6 outbox for EVERY inserted row, bodied or bare, empty or not: a bare
      # row whose body never lands only ever sees compacting checkpoints, which
      # queue nothing, so this is its one job (R6 missed-18). Before the seq
      # bump so it is not made under the vault seq lock (#1710); every leg
      # below that did not insert this id discards it. Accepted cost: a bare
      # row whose body lands later gets a second job from that checkpoint.
      # Both dispatch the same unique EmbedNote/ExtractNoteLinks inserts, which
      # collapse, so it is one extra `events` job and no extra embed.
      job =
        NoteCommitted.insert!(
          note_id,
          user.id,
          commit_opts(%Note{}, write_opts) ++ [finalize?: false]
        )

      # Test seam: a competing row can land here (a path or id race).
      interleave_hook(:before_bare_insert)
      seq = Engram.Vaults.next_seq!(insert_attrs.vault_id)

      # The content nonce this insert wrote: fresh per encryption, so a row
      # holding it is the row this insert made.
      ours = changeset.changes.content_nonce

      # A new note is refused, like one past `notes_cap`, when its folder would
      # be new and the vault is at `folders_cap`.
      cap = if folder_cap?, do: fn -> Engram.Folders.cap(user) end

      with {:ok, folder_ref} <-
             Rows.ensure(user, insert_attrs.vault_id, folder, root: true, cap: cap),
           changeset =
             Ecto.Changeset.change(changeset, seq: seq, folder_ref_id: folder_ref),
           {:ok, _} <- Repo.insert(changeset, on_conflict: :nothing) do
        case refind(lookup_query, changeset, note_id, ours) do
          # Ours: its id AND its nonce. A row with our id but another
          # nonce is a create with the same client id that committed
          # first (an offline replay racing the live push), and this
          # INSERT no-op'd: it is theirs, and its body is left alone.
          # The lookup ran before our body row existed, so it read the
          # `notes` copy; carry the written values instead.
          %Note{id: ^note_id, content_nonce: ^ours} = inserted ->
            _ = NoteBody.put!({note_id, changeset.changes})
            :ok = UsageMeters.inc_notes_count(user.id, 1)
            body = Map.take(changeset.changes, NoteBody.body_fields())
            # The path it was written at: a keyless row (release N)
            # decrypts none, and every caller announces this one.
            {:inserted, %{struct(inserted, body) | path: sanitized_path, folder: folder}, crdt}

          %Note{} = existing ->
            :ok = NoteCommitted.discard!(job)
            {:raced, existing}

          nil when remint? ->
            :ok = NoteCommitted.discard!(job)

            cond do
              # Another live note holds this folder row and exact name
              # (`notes_name_live`) though no lookup found it at the path
              # (its name keys are stale or untrusted): the path is taken.
              # The same changeset error as a path index refusal, so every
              # surface answers it as it answers that one (the wire's
              # `id_conflict`, which the web app name-bumps on).
              name_taken?(changeset, note_id) ->
                {:error,
                 Ecto.Changeset.add_error(changeset, :user_id, "has already been taken",
                   constraint: :unique,
                   constraint_name: "notes_name_live"
                 )}

              # The path's key may be held by a note moved without a cascade
              # (S5): free it and insert again, else it was the id.
              free_stale_slot(user, insert_attrs.vault_id, sanitized_path) == :freed ->
                do_bare_insert(
                  base_attrs,
                  user,
                  sanitized_path,
                  folder,
                  note_id,
                  lookup_query,
                  false
                )

              true ->
                remint_own_id(
                  base_attrs,
                  user,
                  sanitized_path,
                  folder,
                  note_id,
                  lookup_query,
                  changeset
                )
            end

          nil ->
            :ok = NoteCommitted.discard!(job)
            {:error, Ecto.Changeset.add_error(changeset, :path, "insert raced and vanished")}
        end
      else
        {:error, {:folders_cap_reached, _, _}} = refused ->
          :ok = Engram.Vaults.return_seq!(insert_attrs.vault_id, seq)
          :ok = NoteCommitted.discard!(job)
          refused

        {:error, reason} ->
          :ok = NoteCommitted.discard!(job)
          {:error, reason}
      end
    end
  end

  # The re-find after a bare insert. A keyless insert (release N,
  # `PathWrites`) holds no path key, and the caller's lookup was planned
  # before the row existed (in a vault with no keyless note it is the
  # path-key filter alone), so our own row is read first by id AND content
  # nonce (only the row this insert made, never a racing same-id create's;
  # the tenant transaction's RLS scopes the user),
  # and the caller's lookup runs only when the insert no-op'd. Still one
  # statement on the inserted path.
  defp refind(lookup_query, changeset, note_id, ours) do
    if is_nil(Ecto.Changeset.get_field(changeset, :path_hmac)) do
      ours_query =
        from(n in exclude(lookup_query, :where),
          where: n.id == ^note_id and n.content_nonce == ^ours,
          where: ^checked_in_vault(Ecto.Changeset.get_field(changeset, :vault_id))
        )

      Repo.one(ours_query) || Repo.one(lookup_query) || name_holder(lookup_query, changeset)
    else
      Repo.one(lookup_query)
    end
  end

  # The live note at a no-op'd keyless insert's folder row and exact name
  # (the `notes_name_live` slot it hit), any id: our own row is not there,
  # so this is the create that won the race, and the caller adopts it as
  # M does (`{:raced, existing}`). One probe of that unique index.
  defp name_holder(lookup_query, changeset) do
    with ref when is_binary(ref) <- Ecto.Changeset.get_field(changeset, :folder_ref_id),
         name when is_binary(name) <- Ecto.Changeset.get_field(changeset, :name_hmac) do
      Repo.one(
        from(n in exclude(lookup_query, :where),
          where:
            n.vault_id == ^Ecto.Changeset.get_field(changeset, :vault_id) and
              n.folder_ref_id == ^ref and n.name_hmac == ^name and is_nil(n.deleted_at) and
              n.kind == "note",
          limit: 1
        )
      )
    else
      _ -> nil
    end
  end

  # Whether a live note other than `note_id` holds `changeset`'s folder row
  # and exact name: the `notes_name_live` slot its no-op'd INSERT hit. One
  # probe of that unique index.
  defp name_taken?(%{changes: %{folder_ref_id: ref, name_hmac: name}} = changeset, note_id)
       when is_binary(ref) and is_binary(name) do
    vault_id = Ecto.Changeset.get_field(changeset, :vault_id)

    Repo.exists?(
      from(n in Note,
        where:
          n.vault_id == ^vault_id and n.folder_ref_id == ^ref and n.name_hmac == ^name and
            is_nil(n.deleted_at) and n.kind == "note" and n.id != ^note_id
      )
    )
  end

  defp name_taken?(_changeset, _note_id), do: false

  # Reached only when the INSERT no-op'd AND no live row owns the path, i.e. the
  # conflict was on the id. Whose id decides what happens, and RLS answers that
  # for free: this connection is scoped to the CURRENT USER, and the lookups that
  # already failed were scoped to the current VAULT. So a row visible to this
  # unvaulted query is the same user's, in one of their OTHER vaults; a row that
  # stays invisible belongs to somebody else.
  #
  #   * Visible, so theirs -> re-mint and retry once. The headline case is the
  #     vault copy (their own note, a new vault, a new identity); returning an
  #     error here is what silently dropped 304 notes.
  #   * Invisible, so someone else's -> keep the 422. Deliberate cross-tenant
  #     guard, asserted by notes_controller_test "rejects a client-supplied id
  #     colliding with another user's note": a caller must not be able to probe
  #     or adopt another tenant's PK, and quietly minting them a row on the back
  #     of a hijack attempt is not a favour worth doing.
  #
  # The probe filters on NOTHING but the id, and that is deliberate on both axes.
  # It does not filter `kind`, because an attachment or folder-marker row of
  # theirs occupies the PK just as hard as a note does (the id space is shared)
  # and the note still has to land; classify_by_id's `kind == "note"` scope is
  # why such a row reaches here as :none in the first place. It does not filter
  # `deleted_at` either, because a tombstone still owns the PK.
  #
  # So the tripwire says "already taken", not "owned by another vault": a
  # same-vault attachment collision and a genuine vanished-race (the winning row
  # tombstoned between our INSERT and the live-only re-fetch) both land here and
  # both re-mint. That is the right outcome for all three -- the caller's note
  # lands under an id nobody owns -- but do not read a spike as proof that
  # clients are pushing foreign vault ids.
  # One message for both re-mint sites (classify_by_id's early :taken route and
  # remint_own_id's post-INSERT backstop) so a single Loki query covers the whole
  # class. Deliberately does not name a cause: see remint_own_id for the three
  # different collisions that can land here.
  defp log_id_taken(user, vault_id, old_id, new_id) do
    Logger.warning(
      "note id already taken; re-minting #{old_id} -> #{new_id}",
      Metadata.with_category(:warning, :sync,
        user_id: user.id,
        vault_id: vault_id,
        note_id: old_id,
        reminted_to: new_id
      )
    )
  end

  # Ecto 3.15 rejects `n.id != ^nil`, so the nil case is a constant true.
  defp not_except(nil), do: dynamic(true)
  defp not_except(id), do: dynamic([n], n.id != type(^id, Ecto.UUID))

  @doc false
  # S5 (O(1) folder rename plan, Engram#2523): a live note under a folder
  # moved without a cascade keeps its OLD stored path, so it still holds
  # that path's unique key (`notes_path_live`) though `Location.at_any/7` no
  # longer finds it there. A write that wants `path` frees it first: the
  # holder's stored path columns are rewritten to the path it is shown at
  # (`Location.paths/2`). One row, no seq: what every reader shows does not
  # change. `:none` when no such holder exists. Runs in the caller's tenant
  # transaction.
  @spec free_stale_slot(map(), Ecto.UUID.t(), String.t(), Ecto.UUID.t() | nil, non_neg_integer()) ::
          :freed | :none
  def free_stale_slot(user, vault_id, path, except \\ nil, depth \\ Location.stale_chain_depth())
  def free_stale_slot(_user, _vault_id, _path, _except, 0), do: :none

  def free_stale_slot(user, vault_id, path, except, depth) do
    fk = Crypto.filter_key!(user)

    holder =
      Repo.one(
        from(n in scoped_live(user, %{id: vault_id}),
          where: n.kind == "note",
          where: ^Keys.eq(:path, Crypto.hmac_field(fk, path), Keys.ids?()),
          # Only in a vault holding a folder moved without a cascade: one
          # statement, no row read anywhere else.
          where: fragment(WalkSql.moved(), type(^vault_id, Ecto.UUID)),
          # Only while the slot exists: once release P drops `notes_path_live`
          # no stale key holds anything, and this path-key read would read
          # the vault (a one-time filter, so it never runs without its index).
          where: fragment("to_regclass('notes_path_live') IS NOT NULL"),
          # The note being written may hold its own old key: never a holder.
          where: ^not_except(except),
          select: struct(n, ^@located_fields)
        )
      )

    with %Note{} = row <- holder,
         shown when is_binary(shown) and shown != path <- Location.shown_path(user, row) do
      # The shown path's own key may be stale too (a chain of moves): free
      # it first, or this write would hit it and abort the transaction.
      # `except` is the top of the walk only: further up, the note being
      # written may itself hold the next stale key, and must be freed too.
      _ = free_stale_slot(user, vault_id, shown, nil, depth - 1)

      # Fenced on what was read: a rename or cascade that moved the row in
      # between changes its path key or folder reference, and wins.
      {freed, _} =
        Repo.update_all(
          from(n in Note,
            where:
              n.id == ^row.id and is_nil(n.deleted_at) and n.path_hmac == ^row.path_hmac and
                n.folder_ref_id == ^row.folder_ref_id
          ),
          set:
            phase_b_path_folder_for(
              user,
              RowFormat.lock_one(Note, row),
              shown,
              Helpers.extract_folder(shown)
            )
        )

      if freed == 1, do: :freed, else: :none
    else
      _ -> :none
    end
  end

  defp remint_own_id(
         base_attrs,
         user,
         sanitized_path,
         folder,
         note_id,
         lookup_query,
         changeset
       ) do
    if Repo.exists?(from(n in Note, where: n.id == ^note_id)) do
      fresh_id = mint_id()

      log_id_taken(user, base_attrs.vault_id, note_id, fresh_id)

      do_bare_insert(base_attrs, user, sanitized_path, folder, fresh_id, lookup_query, false)
    else
      {:error, Ecto.Changeset.add_error(changeset, :path, "insert raced and vanished")}
    end
  end

  @doc """
  Create/resurrect/adopt a BARE note row for a client-minted id over CRDT
  (crdt_create). This function never writes content: it never merges empty
  content against an existing row and never content-broadcasts.

  Content is applied SEPARATELY by the caller, either as a detached genesis seed
  when `crdt_create` carried a `b64` frame (#1409, the import path — no room), or
  as a later `crdt_msg` through the note's live room (the editor path). See docs
  spec 2026-07-15-crdt-create-genesis-bare-row-design.

  `seed: fun/1` runs that detached seed INSIDE the row transaction when this
  call creates or resurrects the row, and the result is
  `{:seeded, note, fun_result}`. Other legs return their usual shapes and leave
  the seeding to the caller. See `seed_in_txn/2`.

  `in_txn: fun/1` maps the note of every leg that returns one, INSIDE the
  row transaction (after the seed), so a reply read the caller needs joins
  the create's transaction instead of opening one of its own
  (`EngramWeb.CrdtChannel`'s folder chain, `Engram.Folders.Wire.put_create_reply/3`).
  It must return the note.

  `lane: :live | :bulk` ranks a created row's jobs
  (`EngramWeb.SyncRateLimit.admit_vault_create/1`, `EmbedNote.priority_for/2`);
  absent, a never-embedded note ranks as backfill.

  `only_new: true` makes the note or changes nothing: a live row under this id
  is returned where it is, not moved, and a deleted one is
  `{:error, :recently_deleted}` however old. For a client that sends the same
  create again because it never heard the answer.

  `folder_cap: false` makes the note's folder even past `folders_cap`, for a
  client that would hold every other new note back on that refusal.
  """
  @spec genesis_crdt_note(map(), map(), String.t(), String.t(), keyword()) ::
          {:ok, Note.t()}
          | {:seeded, Note.t(), term()}
          | {:adopted, Note.t()}
          | {:error, :invalid_id}
          | {:error, :recently_deleted}
          | {:error, :id_conflict, Note.t()}
          | {:error, :path_taken, Note.t()}
          | {:error, :version_conflict, Note.t()}
          | {:error, {:notes_cap_reached, non_neg_integer(), non_neg_integer()}}
          | {:error, {:folders_cap_reached, non_neg_integer(), non_neg_integer()}}
          | {:error, Ecto.Changeset.t()}
          # Crypto/KMS failure class (Crypto.ensure_user_dek / encrypt_note_fields
          # / maybe_merge_crdt / dek_filter_key can each return a bare
          # {:error, term}). Kept in the spec so the channel's create_failed
          # catch-all is reachable, not flagged unreachable by dialyzer.
          | {:error, term()}
  def genesis_crdt_note(user, vault, id, path, opts \\ []) do
    origin = Keyword.get(opts, :origin)

    with {:ok, canonical_id} <- Ecto.UUID.cast(id),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         # One subscription read for the whole create, not one per limit check
         # (history gate + notes cap resolved the tier three times, #1877).
         user = Billing.with_subscription(user),
         {:ok, sanitized_path} <- validate_path(path),
         folder = Helpers.extract_folder(sanitized_path),
         # #1710: decided once, before the transaction (see Revisions moduledoc).
         recording = Revisions.recording?(user),
         genesis = %{
           user: user,
           vault: vault,
           id: canonical_id,
           path: sanitized_path,
           folder: folder,
           origin: origin,
           recording: recording,
           seed: Keyword.get(opts, :seed),
           body: Keyword.get(opts, :body),
           lane: Keyword.get(opts, :lane),
           in_txn: Keyword.get(opts, :in_txn),
           only_new: Keyword.get(opts, :only_new, false),
           folder_cap?: Keyword.get(opts, :folder_cap, true)
         },
         {:ran, result, _claimed?} <- run_genesis(genesis, initial_claim(opts)) do
      {result, seed_outcome} = take_seed(result)

      announced =
        case result do
          # Only genesis_resurrect/genesis_insert_bare tag their success with
          # :announce (a REAL create/resurrect). The idempotent same-path and
          # adopt-existing-live-note branches change nothing, so they return a
          # plain {:ok, note} and fall through to the catch-all below — no
          # announce. Fired post-commit (outside the transaction fn, after
          # Repo.with_tenant returns) so a client that pulls on crdt_doc_ready
          # never races the row's own commit — same discipline as the other
          # CrdtDeliver call sites in this module.
          {:ok, {:ok, note, :announce}} ->
            :ok = CrdtDeliver.announce_ready(user.id, vault.id, note.path, note.id)
            # crdt_doc_ready never reaches the sync topic the name index reads.
            :ok = Engram.Notes.NameIndex.announce(vault.id, note.id, note.path, note.title)
            # A create's name terms come with its index pass
            # (`NameTerms.on_note_written/2` in `Indexing`), so the create
            # writes its row once; a bare note never indexed is healed by the
            # drain (its stamp is NULL, so stale).

            # vault_populated was probed inside the row transaction
            # (probe_vault_populated/2) and its broadcast already ran on commit.
            {:ok, note}

          {:ok, {:ok, note, {:announce_moved, old_path}}} ->
            # A rename-as-move (live relocate or resurrect-rename) must fan BOTH the
            # new-path upsert AND the old-path delete to peers — exactly like the
            # REST rename delete leg (do_rewrite_note). broadcast_change's "upsert"
            # also deliver_outs the CRDT state (announces the doc), so no separate
            # announce_ready is needed. Upsert BEFORE delete: a receiver relocates
            # the note's id to the new path first, so it treats the delete as a
            # relocation leg (id now lives elsewhere) instead of tearing the note's
            # CRDT room down by id. Without the old-path delete a web receiver (no
            # local mirror) keeps the note in its old folder forever. Fired
            # post-commit, same as the :announce leg above.
            :ok = broadcast_change(user.id, vault.id, "upsert", note.path, note, [])
            :ok = NameTerms.on_note_written(user, note)

            _ =
              if old_path != note.path do
                :ok =
                  broadcast_change(user.id, vault.id, "delete", old_path, note.id, seq: note.seq)

                # A move queues no index work (R3a: a point holds no path). A
                # restore's embed comes from `move_note`'s own outbox.
              end

            {:ok, note}

          {:ok, {:ok, note, :adopted}} ->
            # Surfaced, not flattened to {:ok, note}: the batch create leg has to
            # tell "we made this row" from "a different note already owned the
            # path", because only the former means the caller's frame was applied.
            {:adopted, note}

          # A claimed relocate that failed was settled in `run_genesis/2`.
          {:ok, inner} ->
            inner

          {:error, _} = err ->
            err
        end

      with_seed(announced, seed_outcome)
    else
      :error -> {:error, :invalid_id}
      {:error, _} = err -> err
    end
  end

  defp initial_claim(opts) do
    if Keyword.get(opts, :index, :claim) == :skip, do: {:done, false}, else: :pending
  end

  # One row transaction for every create that claims nothing, which is all of
  # them except a live id moving to a new path. That one leg classifies inside
  # the transaction, returns `{:claim_first, live, shown}` before writing anything,
  # claims OUTSIDE it, and re-runs with the claim settled. The re-run
  # classifies afresh, so a row that changed in between is handled exactly as
  # the old claim-then-transaction order handled it.
  defp run_genesis(g, claim) do
    case Repo.with_tenant(g.user.id, fn ->
           g
           |> genesis_txn(claim)
           |> probe_vault_populated(g)
           |> seed_in_txn(g)
           |> map_in_txn(g)
         end) do
      {:ok, {:claim_first, live, shown}} ->
        case claim_crdt_relocate(g, live, shown) do
          {:ok, false} ->
            run_genesis(g, {:done, false})

          # Claimed: the relocate's row transaction settles like every other
          # claimant's (`with_settle/4`).
          {:ok, entry} ->
            with_settle(g.user, g.vault, [entry], fn ->
              # Test seam (nil outside tests): claimed, row not yet moved.
              :ok = interleave_hook(:relocate_claimed)
              run_genesis(g, {:done, true})
            end)

          {:error, _} = err ->
            err
        end

      result ->
        {:ran, result, claimed_flag(claim)}
    end
  end

  # The web /link success page waits on vault_populated before forwarding the
  # user to their vault. It used to fire only from the REST upsert/batch paths,
  # which the Obsidian plugin stopped using when it moved to CRDT, so an
  # Obsidian first sync, the exact case that page exists for, never advanced.
  #
  # Only a REAL create/resurrect (:announce) probes. It runs inside the row
  # transaction rather than after it, so it costs one query instead of a
  # transaction of its own (with_tenant is re-entrant), and the broadcast is
  # still post-commit via Repo.after_commit. The probe sees this row plus every
  # committed one, so two racing first notes cannot both read 2 and stay silent.
  defp probe_vault_populated({:ok, _note, :announce} = result, g),
    do: tap(result, fn _ -> :ok = maybe_broadcast_vault_populated(g.user, g.vault) end)

  defp probe_vault_populated({:ok, _note, :announce_bodied} = result, g),
    do: tap(result, fn _ -> :ok = maybe_broadcast_vault_populated(g.user, g.vault) end)

  defp probe_vault_populated(result, _g), do: result

  # #1409's open half: an `opts[:seed]` fun writes the genesis body INSIDE the
  # row transaction, on the two legs that announce (a fresh insert or a
  # resurrect). Committed apart, the bare row's post-commit `crdt_doc_ready`
  # reached the vault's other devices before the body existed; each wrote the
  # note at 0 bytes and then paid a room to fill it (test_77: 948 handshake
  # rooms per 1000 notes on a loaded host). The seed's own fan-out queues on
  # `Repo.after_commit/1`, so it too fires only once the body is durable.
  #
  # Every other leg (idempotent retry, adopt, relocate) announces nothing, so
  # the caller seeds after the fact exactly as before.
  defp seed_in_txn({:ok, note, :announce} = result, %{seed: seed}) when is_function(seed, 1),
    do: {:seeded, result, seed.(note)}

  # The body went into the INSERT itself (`:body`, genesis_insert_bare/7): no
  # checkpoint is needed, the seed fun only learns it (`{:inserted, note}`).
  defp seed_in_txn({:ok, note, :announce_bodied}, %{seed: seed}) when is_function(seed, 1),
    do: {:seeded, {:ok, note, :announce}, seed.({:inserted, note})}

  defp seed_in_txn({:ok, note, :announce_bodied}, _g), do: {:ok, note, :announce}

  defp seed_in_txn(result, _g), do: result

  # `opts[:in_txn]` on the note of every leg that returns one, still inside
  # the row transaction; a `:claim_first` or an error passes through (a
  # claimed relocate re-runs `run_genesis/2`, which maps its own result).
  defp map_in_txn(result, %{in_txn: fun}) when is_function(fun, 1) do
    case result do
      {:seeded, {:ok, %Note{} = note, tag}, outcome} -> {:seeded, {:ok, fun.(note), tag}, outcome}
      {:ok, %Note{} = note, tag} -> {:ok, fun.(note), tag}
      {:ok, %Note{} = note} -> {:ok, fun.(note)}
      other -> other
    end
  end

  defp map_in_txn(result, _g), do: result

  defp take_seed({:ok, {:seeded, inner, outcome}}), do: {{:ok, inner}, outcome}
  defp take_seed(result), do: {result, nil}

  defp with_seed(result, nil), do: result
  defp with_seed({:ok, note}, outcome), do: {:seeded, note, outcome}
  defp with_seed(result, _outcome), do: result

  defp claimed_flag({:done, claimed?}), do: claimed?
  defp claimed_flag(:pending), do: false

  # Repo.with_tenant wraps the fn return in {:ok, _} (transaction); the caller
  # unwraps it so the public contract matches genesis_crdt_note/5's @spec.
  defp genesis_txn(
         %{
           user: user,
           vault: vault,
           id: canonical_id,
           path: sanitized_path,
           folder: folder,
           origin: origin,
           recording: recording
         } = g,
         claim
       ) do
    case classify_by_id(vault, canonical_id) do
      {:live, %Note{} = live, moved?} ->
        # A dek_filter_key failure here must NOT masquerade as a definite
        # id_conflict (a transient crypto hiccup would permanently reject
        # an idempotent retry): {:ok, true} idempotent, {:ok, false}
        # genuine conflict, {:error, _} a clean crypto error (→
        # create_failed) — never a fabricated conflict.
        case same_path?(live, user, sanitized_path, moved?) do
          {:ok, true, shown} ->
            {:ok, live |> decrypt_or_raise!(user) |> found_at(shown)}

          # `:only_new`: the note was made already and moved since. The same
          # create sent again must not move it back.
          {:ok, false, shown} when g.only_new ->
            {:ok, live |> decrypt_or_raise!(user) |> found_at(shown)}

          {:ok, false, shown} when claim == :pending ->
            # A relocate claims BEFORE the row moves (see
            # claim_crdt_relocate/2), so back out of this read-only
            # transaction, claim, and re-run with the claim settled. `shown`
            # (where the readers place the note) is the settle's pre-op path.
            {:claim_first, live, shown || decrypt_or_raise!(live, user).path}

          {:ok, false, shown} ->
            # Phase E2 (rename-as-move): a crdt_create for a KNOWN live
            # id at a new, FREE path is a rename — relocate the row in
            # place (same move_note pipeline the tombstone-resurrect
            # rename leg uses), no tombstone-first dance, which also
            # removes the #970 delete-wins window from renames entirely.
            # A target path OCCUPIED by a DIFFERENT live note stays a
            # genuine conflict (the pre-E2 behavior).
            genesis_relocate_live(
              {live, shown, moved?},
              user,
              vault,
              sanitized_path,
              folder,
              origin,
              recording
            )

          {:error, _} = err ->
            err
        end

      # `:only_new`: made already and deleted since, however long ago.
      {:tombstone, %Note{}, _moved?} when g.only_new ->
        {:error, :recently_deleted}

      {:tombstone, %Note{} = prior, moved?} ->
        genesis_resurrect({prior, moved?}, user, vault, sanitized_path, folder, origin, recording)

      :taken ->
        # The id is already spoken for by a row of theirs that this
        # vault's genesis cannot use, so an INSERT under it is doomed:
        # it would no-op on the PK and be recovered by remint_own_id one
        # layer down, AFTER burning a crdt merge, an encrypt (KMS/DEK
        # work) and a permanently-consumed vault seq. Re-mint here, where
        # classify_by_id has already paid for the read that proves it.
        # An OCCUPIED path still adopts the note living there, exactly
        # like :none, so the fresh id is only reached on the insert leg.
        genesis_adopt_or_insert(
          user,
          vault,
          mint_id(),
          sanitized_path,
          folder,
          canonical_id,
          g[:body],
          Map.take(g, [:lane, :folder_cap?])
        )

      :none ->
        genesis_adopt_or_insert(
          user,
          vault,
          canonical_id,
          sanitized_path,
          folder,
          nil,
          g[:body],
          Map.take(g, [:lane, :folder_cap?])
        )
    end
  end

  # The web app renames and moves EVERY note through `crdt_create`: `queries.ts`
  # `useRenameNote` calls `crdtCreateNote(id, new_path)` under the comment
  # "Replaces POST /notes/rename", and a folder drag-move sends one per id at its
  # new path. So the relocate leg IS a rename and has to claim like one, or the
  # entry keeps naming the old path and `ProjectVaultIndex` — which walks the
  # entries and corrects the row each one names — drags the rename back.
  #
  # Runs OUTSIDE the row transaction, like `rename_note`: `Identity` warns that a
  # claim inside one has no durability guarantee, because the tail-log append
  # rolls back with the transaction while the caller treats the claim as
  # committed. A claim IS the commit and the row follows (see `claim_rename/5`).
  #
  # Deliberately NARROWER than the genesis path it guards — only a live id moving
  # to a free path claims, which is why genesis_txn/2 only asks for it on that
  # leg. A claim cannot be rolled back, so claiming for an operation that then
  # does not happen makes the path permanently unclaimable, which is worse than
  # the stale entry this fixes:
  #
  #   * a first-time create claims nothing. Projection never acts on absence, so
  #     an unclaimed new note is benign — while `classify_by_id` answering
  #     `:taken` re-mints a FRESH id, and a claim under the client's id would
  #     name a row that never exists.
  #   * an OCCUPIED target is `:id_conflict` below, and claiming for a relocate
  #     that is about to be refused is the same permanent-unclaimability bug.
  # `{:ok, {note_id, pre_path, claimed_path}}` once claimed, for the settle.
  # `shown` was read before the claim, so nothing between the claim and the
  # settle can fail.
  defp claim_crdt_relocate(g, live, shown) do
    case claim_free_target(g.user, g.vault, live.id, g.path) do
      {:ok, id} when is_binary(id) -> {:ok, {id, shown, g.path}}
      other -> other
    end
  end

  # The same row check `decide_claim/5` makes, load-bearing for the same reason:
  # `Identity.claim/3` sees only collisions recorded IN THE MAP, and in a vault
  # whose notes predate any client writing it, essentially every collision is
  # invisible there. A target held by a ROW with no entry would sail through and
  # strand a durable claim on a path the relocate is about to refuse.
  defp claim_free_target(user, vault, note_id, new_path) do
    # The lookup `genesis_relocate_live`'s row check uses (`located_ids_at/3`).
    case located_ids_at(user, vault, [new_path]) do
      {:error, reason} ->
        {:error, reason}

      {held, _named?} ->
        case Map.get(held, new_path) do
          nil -> claim_one(user, vault, new_path, note_id)
          ^note_id -> claim_one(user, vault, new_path, note_id)
          # Occupied by someone else. `genesis_relocate_live` rejects this as
          # `:id_conflict`; claiming first would outlive the rejection.
          _other -> {:ok, false}
        end
    end
  end

  # :none-branch of genesis_crdt_note/4: no row by client id, so route by PATH.
  # note_by_path_query is computed HERE (its only consumer), not at the top of
  # the txn — the :live / :tombstone branches never touch it, so hoisting it
  # wasted a dek_filter_key + hmac on every call AND hard-matched {:ok, _} = ...,
  # so a filter-key error crashed the channel with a MatchError. Handling the
  # error cleanly turns it into a create_failed reply (via the channel catch-all).
  # Runs inside the caller's Repo.with_tenant txn (tenant-scoped reads/writes).
  #
  # `taken_id` is the id the CLIENT sent when classify_by_id found it already
  # spoken for and the caller substituted a fresh mint, and nil otherwise. It
  # exists only so the re-mint is logged on the leg that actually inserts: an
  # OCCUPIED path adopts the note living there and never uses the fresh id, so
  # announcing a re-mint up at the call site would cry wolf on every adopt.
  defp genesis_adopt_or_insert(
         user,
         vault,
         canonical_id,
         sanitized_path,
         folder,
         taken_id,
         body,
         create
       ) do
    case note_by_path_query(user, vault, sanitized_path) do
      {:ok, lookup_query} ->
        case Repo.one(lookup_query) do
          %Note{} = live ->
            # ADOPTED, not created: the path is already owned by a live note under
            # a DIFFERENT id, and this caller's content frame was never applied to
            # it. Tagged so the batch leg can say so instead of reporting a create
            # -- a plain {:ok, note} here reads as success and silently discards
            # the client's body.
            {:ok, decrypt_at(live, user, sanitized_path), :adopted}

          nil ->
            # Logged AFTER the insert lands, not before: genesis_insert_bare can
            # still fail on the notes cap or a changeset, and a tripwire naming a
            # reminted_to id that never existed makes the Loki count lie.
            case genesis_insert_bare(
                   user,
                   vault,
                   canonical_id,
                   sanitized_path,
                   folder,
                   lookup_query,
                   body,
                   create
                 ) do
              {:ok, _note, _tag} = ok ->
                if taken_id, do: log_id_taken(user, vault.id, taken_id, canonical_id)
                ok

              other ->
                other
            end
        end

      {:error, _} = err ->
        err
    end
  end

  # Classifies a client-supplied note id against this vault:
  #
  #   {:live, note}      a live note of THIS vault — same-path is a no-op
  #                      re-genesis, different-path is a rename or a collision
  #   {:tombstone, note} a soft-deleted note of this vault — routes to resurrect
  #   :taken             a row of THEIRS the id is already spoken for by, but
  #                      not one this vault's genesis can use: another of their
  #                      vaults (the vault-copy case) or another `kind` in this
  #                      one (the id space is shared with attachments and folder
  #                      markers). The PK is occupied, so genesis must re-mint.
  #   :none              no row at all, anywhere this connection can see. RLS
  #                      scopes it to the current user, so another USER's row
  #                      reads as :none and stays that way (see remint_own_id).
  #
  # This inlines the Repo.get that existing_by_client_id/2 does rather than
  # wrapping it, because that helper collapses :taken and :none into one `nil`
  # by filtering on vault + kind, and :taken is exactly what lets genesis skip
  # a doomed INSERT. It is the SAME single read either way, not an extra one.
  # existing_by_client_id/2 stays as-is for upsert_pathless's legacy REST
  # branching, which only needs the row-or-nil answer.
  defp classify_by_id(vault, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = row <- classify_read(uuid) do
      {note, %{moved__: moved?}} = NoteBody.to_note(row, [:moved__])
      # Names off (`Location.on?/0`, a cached gate) reads stored paths only.
      moved? = moved? == true

      case note do
        %Note{vault_id: vid, kind: "note", deleted_at: nil} = live when vid == vault.id ->
          {:live, live, moved?}

        %Note{vault_id: vid, kind: "note"} = tombstone when vid == vault.id ->
          {:tombstone, tombstone, moved?}

        %Note{} ->
          :taken
      end
    else
      _ -> :none
    end
  end

  # The row by id, with whether its vault holds a folder moved without a
  # cascade riding the same statement (the `moved__` column): the shown-path
  # checks below cost nothing in a vault with none.
  defp classify_read(uuid) do
    Note
    |> where([n], n.id == ^uuid)
    |> NoteBody.select_map(NoteBody.note_fields(), %{
      moved__: dynamic([n], WalkSql.named_probe(n.vault_id))
    })
    |> Repo.one()
  end

  # `note.path` is a virtual field (real path lives encrypted in
  # path_ciphertext, indexed via path_hmac) — it's unset on a row fetched by
  # id that hasn't been through decrypt_or_raise!/2 yet, so a raw `==` against
  # it silently always mismatches. Compare path_hmac instead, same pattern as
  # recent_same_path_tombstone?/3. Returns {:ok, boolean} on a clean compare and
  # {:error, reason} when the filter key can't be derived — so the caller can
  # tell "definitely a different path" ({:ok, false} → id_conflict) apart from
  # "couldn't tell" ({:error, _} → create_failed). Collapsing a crypto error to
  # `false` here permanently rejected an idempotent retry as a spurious conflict.
  #
  # S5: decided by the note's SHOWN path (`Location.shown_path/2`, the one
  # rule every write uses): a moved note's stored key is its old path.
  # Unmoved vault: the stored key decides, no statement, no decrypt (`nil`
  # shown: the stored path). Moved vault: the shown path, derived. A
  # keyless note (release N's shape) has no stored key: once names are the
  # only address `moved?` is the moved-folder probe alone, so it is false
  # there too, and only the shown path can decide.
  defp same_path?(%Note{path_hmac: nil} = note, user, sanitized_path, false),
    do: same_path?(note, user, sanitized_path, true)

  defp same_path?(%Note{} = note, user, sanitized_path, false) do
    with {:ok, fk} <- Crypto.dek_filter_key(user),
         do: {:ok, note.path_hmac == Crypto.hmac_field(fk, sanitized_path), nil}
  end

  defp same_path?(%Note{} = note, user, sanitized_path, true) do
    case Location.shown_path(user, note, true) do
      nil -> {:error, :undecryptable}
      shown -> {:ok, shown == sanitized_path, shown}
    end
  end

  defp found_at(note, nil), do: note
  defp found_at(note, shown), do: Location.found_at(note, shown)

  # Resurrects a tombstone found by client id: reuses move_note's re-path +
  # deleted_at-clear + version/seq-bump pipeline, but feeds it the tombstone's
  # OWN decrypted content as the "incoming" content. move_note's crdt merge
  # (maybe_merge_crdt) diffs incoming content against the prior CRDT snapshot
  # — incoming == prior's own content is therefore a content-against-itself
  # identity merge (no-op diff), never the empty-string wipe that bit earlier
  # crdt_create attempts (feeding "" as incoming merges empty over the note).
  #
  # base_attrs must carry `title`/`tags`/`content_hash` keys (not just
  # `content`) because move_note rebuilds merged_attrs via the `%{base_attrs |
  # ...}` update syntax, which requires every replaced key to already exist —
  # sourcing them from `prior` also preserves them in case the merge is ever
  # a genuine no-op (mtime included for the same reason: don't regress it to
  # nil on resurrect).
  #
  # No notes_cap gate here (round-2 review, reverting round-1 FIX 4): REST's
  # resurrect path (upsert_pathless -> move_note) has no cap check either —
  # resurrecting your OWN tombstone is self-recovery, not new creation. Only
  # the genuinely-new-row leg (genesis_insert_bare) caps.
  #
  # Uses the non-raising Crypto.maybe_decrypt_note_fields/2 (not
  # decrypt_or_raise!/2): a DEK/KMS decrypt failure on the tombstone's
  # ciphertext must surface as a clean {:error, _} that the channel replies
  # create_failed for, not a raise that crashes/drops the socket.
  # Phase E2 (rename-as-move): relocate a LIVE note to a new FREE path when its
  # own id arrives via crdt_create at that path — the socket-native rename.
  # Mirrors genesis_resurrect_decrypted's move leg (identity content merge via
  # move_note: re-path + version/seq bump + :announce_moved fan-out) minus the
  # tombstone concerns. An occupied target keeps the pre-E2 id_conflict reply,
  # with the same greppable Loki tripwire as REST's upsert {:id_collision, live}
  # arm (a client-minted id reused at another OCCUPIED path is still the
  # 2026-07-06 wrong-mint corruption signature).
  # ── Phase 2 (#648/#1231) — CRDT-origin rename rewrite gate ─────────────────
  #
  # FLIPPED to "web" 2026-08-07 (#1301). The prior "obsidian" value was a
  # deliberate skew compromise: while plugins predating the client_type join
  # tag (< 1.20.0) were the majority, treating an untagged socket as
  # plugin-origin kept Obsidian the sole rewriter. Flipping early would have
  # had BOTH sides rewrite the same wikilinks — concurrent positional edits in
  # one Y-doc, which is exactly what the one-rewriter invariant exists to
  # prevent.
  #
  # "web" is the spec's safe default and is now the correct one: any NON-
  # Obsidian client that omits the tag (an old web build, a future mobile
  # client) previously got no rewrite at all and silently rotted links with no
  # error surface. Obsidian still opts out explicitly by tagging itself.
  #
  # Skew gate at flip time: plugin 1.20.0 shipped 2026-08-05 and 1.20.1 on
  # 2026-08-06, against a 2-5 day release cadence. Note the drain could not be
  # evidenced directly — client_type was threaded into this gate but never
  # logged, so "untagged joins in Loki" was unobservable. The join-time log now
  # carries client_type (see EngramWeb.CrdtChannel) so a straggler is greppable:
  #   {service_name="engram"} | json | metadata_client_type=`untagged`
  # Pinned by test/engram/notes_crdt_origin_gate_test.exs. Tracked in #648.
  @untagged_crdt_client_type "web"

  @doc false
  @spec untagged_crdt_client_type() :: String.t()
  def untagged_crdt_client_type, do: @untagged_crdt_client_type

  @doc """
  ONE-REWRITER INVARIANT gate for CRDT-origin renames — BOTH legs reached via
  `genesis_crdt_note/5`: live relocates (`genesis_relocate_live`) and
  resurrect-renames (`genesis_resurrect`). `"obsidian"` never triggers a
  server rewrite; any other PRESENT tag does; an ABSENT tag (nil) takes the
  `untagged_crdt_client_type/0` default (see attribute comment).
  """
  @spec crdt_rename_rewrites?(String.t() | nil) :: boolean()
  def crdt_rename_rewrites?(client_type) do
    (client_type || @untagged_crdt_client_type) != "obsidian"
  end

  defp genesis_relocate_live(
         {live, shown, moved?},
         user,
         vault,
         sanitized_path,
         folder,
         origin,
         recording
       ) do
    with {:ok, query} <- note_by_path_query(user, vault, sanitized_path, [:id]) do
      case Repo.one(query) do
        nil ->
          # At its SHOWN path: the old path the broadcast deletes and the
          # link rewriter reads (a moved note's stored path is its old one).
          decrypted = live |> decrypt_or_raise!(user) |> found_at(shown)

          base_attrs = %{
            content: decrypted.content,
            title: decrypted.title,
            tags: decrypted.tags,
            content_hash: decrypted.content_hash,
            mtime: FileTime.mtime(decrypted)
          }

          case move_note(decrypted, base_attrs, user, sanitized_path, folder, "sync", recording,
                 free_slot: moved?
               ) do
            {:ok, {:moved, _prev_hash, updated, _merged_text, _content_hash}} ->
              case Crypto.maybe_decrypt_note_fields(updated, user) do
                {:ok, moved} ->
                  Logger.info(
                    "note_id_relocated",
                    Metadata.with_category(:info, :sync,
                      user_id: user.id,
                      vault_id: vault.id,
                      note_id: moved.id,
                      server_version: moved.version
                    )
                    |> Metadata.ship_to_loki()
                  )

                  # #648/#1231 Phase 2 — server-side link rewrite for
                  # NON-obsidian CRDT-origin renames (the primary web rename
                  # path). Obsidian-origin relocates never enqueue: the plugin
                  # rewrites its own links (exactly-one-rewriter invariant).
                  # In-txn enqueue: the job commits atomically with the
                  # relocate; Enqueue.enqueue never raises.
                  _ =
                    if crdt_rename_rewrites?(origin) do
                      enqueue_crdt_rename_rewrite(user, vault, moved, decrypted.path)
                    end

                  # Carry the OLD path so the post-commit handler can fan an
                  # old-path delete to peers (a web receiver has no local mirror
                  # to drop the note from its old folder otherwise).
                  # A content change's finalize rides move_note's NoteCommitted.
                  {:ok, moved, {:announce_moved, decrypted.path}}

                {:error, reason} ->
                  log_resurrect_decrypt_failure(reason, user, updated)
                  {:error, reason}
              end

            {:error, _} = err ->
              err

            # move_note lost its snapshot fence (#1335). These CRDT callers were
            # written against a two-shape contract, so the bare atom would raise
            # CaseClauseError. Report it the way every other genesis failure is
            # reported and let the client re-handshake against fresh state.
            :stale_snapshot ->
              {:error, :stale_snapshot}
          end

        %Note{} = _occupant ->
          Logger.warning(
            "note_id_collision_rejected",
            Metadata.with_category(:warning, :sync,
              user_id: user.id,
              vault_id: vault.id,
              note_id: live.id,
              server_version: live.version
            )
          )

          {:error, :id_conflict, decrypt_or_raise!(live, user)}
      end
    end
  end

  # CRDT relocates repoint the row in place (move_note) — no old-path
  # tombstone exists for the worker to decrypt, so the old path rides the
  # job args as user-DEK AES-GCM ciphertext, AAD-bound to the renamed row's
  # id (T3.2: plaintext never enters oban_jobs.args). get_dek should never
  # fail here (decrypt_or_raise! already proved this user's DEK usable in
  # this very function), but this runs INSIDE the relocate transaction and
  # a rewrite failure must never fail the rename — so an error skips the
  # enqueue (ids-only warning) instead of crashing the transaction.
  defp enqueue_crdt_rename_rewrite(user, vault, %{id: note_id, seq: seq}, old_path) do
    case Crypto.get_dek(user) do
      {:ok, dek} ->
        aad = Crypto.aad_for_row("oban_rewrite_note_links", "old_path", note_id)
        {ct, nonce} = Envelope.encrypt(old_path, dek, aad)

        Enqueue.enqueue(
          RewriteNoteLinks.new_for(
            user.id,
            vault.id,
            :note,
            note_id,
            old_path_hmac_b64!(user, old_path),
            Base.encode64(Links.basename_hmac(user, Links.basename_key(old_path))),
            old_path_ciphertext: Base.encode64(ct),
            old_path_nonce: Base.encode64(nonce),
            seq: seq
          ),
          "rewrite_note_links"
        )

      {:error, reason} ->
        Logger.warning(
          "crdt rename rewrite enqueue skipped: dek unavailable",
          Metadata.with_category(:warning, :sync,
            user_id: user.id,
            vault_id: vault.id,
            note_id: note_id,
            reason: Metadata.safe_reason(reason)
          )
        )

        :ok
    end
  end

  defp genesis_resurrect({prior, moved?}, user, vault, sanitized_path, folder, origin, recording) do
    case Crypto.maybe_decrypt_note_fields(prior, user) do
      {:ok, prior} ->
        genesis_resurrect_decrypted(
          {prior, moved?},
          user,
          vault,
          sanitized_path,
          folder,
          origin,
          recording
        )

      {:error, reason} ->
        log_resurrect_decrypt_failure(reason, user, prior)
        {:error, reason}
    end
  end

  defp shown_by_other?(user, vault, path, id) do
    case located_ids_at(user, vault, [path]) do
      {%{^path => other}, _named?} -> other != id
      _ -> false
    end
  end

  defp genesis_resurrect_decrypted(
         {prior, moved?},
         user,
         vault,
         sanitized_path,
         folder,
         origin,
         recording
       ) do
    # FIX 1 — delete-wins (#970): a tombstone re-created at its OWN path within
    # the delete window is a stale device un-deleting a note another device
    # deleted. Mirror the REST upsert_pathless guard EXACTLY — refuse so the
    # delete stands; the client trashes its local copy on `recently_deleted`.
    # A rename (different path) lands outside this guard and resurrects below.
    if recent_same_path_tombstone?(prior, sanitized_path, user) do
      {:error, :recently_deleted}
    else
      # Test seam: where a stale `moved?` used to decide (`ResurrectRaceTest`).
      interleave_hook(:resurrect_before_lock)
      resurrect_move({prior, moved?}, user, vault, sanitized_path, folder, origin, recording)
    end
  end

  # A live note at the target, SHOWN there (by name under a moved folder, which
  # no unique key holds, `:conflict`) or KEYED there (`:taken`), is refused.
  # The keyed holder must be checked here: left to the path unique constraint,
  # the write aborts the transaction and the job discard after it raises,
  # crashing the channel. The two stay distinct because old plugins were told
  # `id_conflict` only for the first; the channel picks the wire reason. Run
  # by `move_note` right after its `next_seq!` takes the vault seq lock, so
  # no uncascaded move (S5) lands between check and write, and the merge,
  # encrypt and NoteCommitted insert stay outside the lock (#1710). `moved?`
  # (read with the row) can be a stale `false`: the vault's FIRST move may
  # commit before the lock, so the bit is re-read here, in the SAME statement as
  # the keyed-holder probe: an unmoved vault pays one statement, as it did
  # before the keyed check existed. In a moved vault the stored key alone proves
  # nothing: a note whose own folder moved keeps its stale key, which is no
  # holder (`ids_at/3` drops it and `move_note` frees it). There
  # `shown_by_other?/4` decides: a key that is still `here()`, or a name match.
  #
  # Release M: in a vault holding a live note with no stored path key
  # (release N's shape) `shown_by_other?/4` also runs after the keyed check:
  # its name arm finds such a holder, which is refused `:taken`, the reply a
  # keyed holder gets (N writes the path's holder without a key; it is the
  # same holder). The probe runs whatever the row's bit said (a named bit no
  # longer tells a moved folder from a keyless note).
  defp shown_check(user, vault, path, id) do
    if Location.names_only?(),
      do: shown_check_by_name(user, vault, path, id),
      else: shown_check_keyed(user, vault, path, id)
  end

  # Release O, names the only address (`Location.names_only?/0`): the holder
  # is found by folder row and name alone (`shown_by_other?/4`), never by a
  # stored path key, whose live index release P drops (a whole-vault read
  # on every move and rename without it). The moved bit is the folders
  # probe alone.
  defp shown_check_by_name(user, vault, path, id) do
    fn ->
      moved? = Location.folders_moved?(user.id, vault.id)

      cond do
        not shown_by_other?(user, vault, path, id) -> {:ok, moved?}
        moved? -> :conflict
        true -> :taken
      end
    end
  end

  defp shown_check_keyed(user, vault, path, id) do
    fn ->
      {moved?, keyless?, keyed?} = moved_or_keyed(user, vault, path, id)

      cond do
        moved? and shown_by_other?(user, vault, path, id) -> :conflict
        moved? -> {:ok, true}
        keyed? -> :taken
        keyless? and shown_by_other?(user, vault, path, id) -> :taken
        true -> {:ok, keyless?}
      end
    end
  end

  # One statement: has the vault a folder moved without a cascade
  # (`Location.named?/2`'s probe), and does another live note hold `path`'s
  # key (`notes_path_live`)? Unnamed like every keyed lookup
  # (`Keys.lookup?/1` cannot see a keyed read inside a SELECT expression):
  # a reused generic plan would read the whole vault under RLS
  # (notes-generic-plan-mis-pick.md).
  defp moved_or_keyed(user, vault, path, id) do
    case Crypto.dek_filter_key(user) do
      {:ok, fk} ->
        ids? = Keys.ids?()

        # `notes_path_live` is partial on `NOT is_folder`, which
        # `live_notes/3` adds when `ids?` (with `kind = 'note'`); without it
        # the probe reads the vault's notes instead.
        keyed =
          from(n in live_notes(user, vault, ids?),
            where: ^Keys.eq(:path, Crypto.hmac_field(fk, path), ids?),
            where: n.id != type(^id, Ecto.UUID),
            select: 1
          )

        Repo.with_tenant!(user.id, fn ->
          Repo.one(
            from(_ in fragment("(SELECT)"),
              select:
                {fragment(WalkSql.moved(), type(^vault.id, Ecto.UUID)),
                 fragment(WalkSql.keyless(), type(^vault.id, Ecto.UUID)),
                 fragment("EXISTS ?", subquery(keyed))}
            ),
            prepare: :unnamed
          )
        end)

      # No filter key: no holder can be proven, as `located_ids_at/3` answers.
      {:error, _} ->
        {Location.named?(user.id, vault.id), false, false}
    end
  end

  defp resurrect_move({prior, moved?}, user, vault, sanitized_path, folder, origin, recording) do
    # FIX 7 — did the path change? A rename restore must broadcast the
    # new-path upsert so peers converge; a same-path resurrect is covered by
    # announce_ready discovery alone. Decide by the decrypted prior path.
    renamed? = prior.path != sanitized_path

    # A trash-purge strip leaves no content (`HardDelete.strip_rows!/2`):
    # it comes back empty, and the client's doc fills it through the room.
    base_attrs = stored_attrs(%{prior | content: prior.content || ""})

    case move_note(prior, base_attrs, user, sanitized_path, folder, "sync", recording,
           free_slot: moved?,
           check: shown_check(user, vault, sanitized_path, prior.id)
         ) do
      {:ok, {:moved, _prev_hash, updated, _merged_text, _content_hash}} ->
        case Crypto.maybe_decrypt_note_fields(updated, user) do
          {:ok, decrypted} ->
            # #648 Phase 2 — a resurrect-rename IS a rename (move_note over a
            # tombstoned row), so it owes the same server-side link rewrite
            # genesis_relocate_live enqueues, under the same one-rewriter
            # gate. Same in-txn, never-raises discipline; the old path rides
            # as AAD-bound ciphertext because move_note repointed the row and
            # left no old-path tombstone for the worker to read.
            _ =
              if renamed? and crdt_rename_rewrites?(origin) do
                enqueue_crdt_rename_rewrite(user, vault, decrypted, prior.path)
              end

            # A rename-restore carries the OLD (tombstone) path so peers clear
            # it; a same-path resurrect just announces.
            tag = if renamed?, do: {:announce_moved, prior.path}, else: :announce
            {:ok, decrypted, tag}

          {:error, reason} ->
            log_resurrect_decrypt_failure(reason, user, updated)
            {:error, reason}
        end

      {:error, _} = err ->
        err

      # `shown_check/5` under the lock: a note is shown (or keyed) at the
      # target.
      {:error, reason, _} = err when reason in [:id_conflict, :path_taken] ->
        err

      # See genesis_relocate_live: move_note can now lose its snapshot fence.
      :stale_snapshot ->
        {:error, :stale_snapshot}
    end
  end

  # Same operator-triage signal decrypt_or_raise!/2 emits, minus the raise —
  # genesis_resurrect must reply the client a clean create_failed, never crash
  # the channel over a corrupt/undecryptable row.
  defp log_resurrect_decrypt_failure(reason, user, %Note{} = note) do
    DecryptFailure.log("decrypt_failed", reason, user_id: user.id, note_id: note.id)
  end

  # Bare-insert leg of genesis_crdt_note/4: a brand-new id at a brand-new
  # path. Shares the insert body with insert_new_note/7 via do_bare_insert/6,
  # differing only in two ways: content is hardcoded "" (CRDT room owns real
  # content, delivered later via crdt_msg — never merge/broadcast content here),
  # and the recently_deleted_twin? guard is dropped entirely (that guard exists
  # to refuse a stale full-content re-push racing a delete; a genesis row
  # carries no content to be stale, so the guard has nothing to protect).
  # The Billing.check_limit notes_cap gate is kept — a genesis row still
  # counts against the tenant's note cap like any other insert.
  #
  # `id` is guaranteed a valid, cast UUID string by genesis_crdt_note/4's
  # single up-front validation point — unlike insert_new_note/7's optional
  # client_id, this id is REQUIRED, so there is no mint_id() fallback here.
  # With `body` (the client's genesis doc, decoded by the channel) the row is
  # inserted WITH its content and the client's own CRDT state: one notes
  # version and no in-transaction checkpoint (#1409's seed used to UPDATE the
  # bare row it had just inserted). Without it the row is bare, as before.
  defp genesis_insert_bare(user, vault, id, sanitized_path, folder, lookup_query, body, create) do
    now = DateTime.utc_now()

    # A body is CRDT state encrypted under the user's current DEK, which a
    # rotation in flight must not get (#1341). Locked: insert bare, and the
    # seed's checkpoint skips exactly as it always did, so the client pushes.
    body = if body && RotationGate.check(user.id) == :ok, do: body

    base_attrs = %{
      kind: "note",
      content: if(body, do: CrdtBridge.project(body, sanitized_path), else: ""),
      crdt_doc: body,
      title: nil,
      tags: [],
      content_hash: nil,
      mtime: nil,
      user_id: user.id,
      vault_id: vault.id,
      created_at: now,
      updated_at: now,
      # The create's lane, for its NoteCommitted job (`commit_opts/2`).
      embed_opts: [lane: create.lane],
      folder_cap?: create.folder_cap?
    }

    with :ok <- check_notes_cap(user) do
      # Shared create leg with insert_new_note/7 (do_bare_insert/6) — genesis
      # decrypts inline and tags :announce (a real create), a version_conflict
      # on a concurrent-create race.
      # R6 outbox: do_bare_insert/7 queues the row's job, under whichever id
      # it lands (`remint_own_id/7` can re-mint on an id race).
      case do_bare_insert(base_attrs, user, sanitized_path, folder, id, lookup_query) do
        {:inserted, inserted, _crdt} when is_nil(body) ->
          {:ok, decrypt_or_raise!(inserted, user), :announce}

        {:inserted, inserted, _crdt} ->
          {:ok, decrypt_or_raise!(inserted, user), :announce_bodied}

        {:raced, existing} ->
          {:error, :version_conflict, shown_note(user, existing)}

        {:error, _} = err ->
          err
      end
    end
  end

  # R6 outbox: a write that changed the content inserts its NoteCommitted job
  # in the write's own transaction (this runs inside `with_tenant`, or inside
  # an MCP tool call's outer transaction), so the job commits or rolls back
  # with the write. A pure rename keeps its hash and queues nothing.
  # An insert: do_bare_insert/7 already queued its job. Untag to the plain
  # shape, where a nil prev hash means "created".
  defp commit_content({:ok, {:inserted, note, text, hash}}, _user, _opts, _recording),
    do: {:ok, {nil, note, text, hash}}

  defp commit_content({:ok, {prev_hash, note, _text, _hash}} = written, user, opts, recording),
    do: commit_content(written, prev_hash, note, user, opts, recording)

  defp commit_content({:ok, {:moved, prev_hash, note, _text, _hash}} = written, user, opts, rec),
    do: commit_content(written, prev_hash, note, user, opts, rec)

  defp commit_content(other, _user, _opts, _recording), do: other

  defp commit_content(written, prev_hash, note, user, opts, recording) do
    # `reindex:` the index may hold another text under this very hash
    # (`Engram.Notes.BodyRepair`), which an embed would take for done.
    reindex? = Keyword.get(opts, :reindex, false)
    _ = if reindex?, do: 1 = Engram.Indexing.flag_notes_for_rebuild([note.id], Repo)

    _ =
      if reindex? or prev_hash != note.content_hash do
        NoteCommitted.insert!(
          note.id,
          user.id,
          commit_opts(note, opts) ++
            [finalize?: Revisions.finalize?(recording, prev_hash, note.content_hash)]
        )
      end

    written
  end

  # The write's origin, for the jobs its NoteCommitted dispatches.
  #
  # #2294: an AI agent writes a whole note and searches for it seconds later,
  # so its writes skip most of the typing debounce (EmbedNote.new_debounced/3)
  # and rank as interactive even for a never-embedded note, which
  # `EmbedNote.priority_for/1` would otherwise file as backfill.
  #
  # `links_now?`: an MCP tool or an external REST caller (`require_base:`,
  # `EngramWeb.WriteActor.requires_base?/1`) writes whole notes, not bursts
  # of keystrokes, so its link extraction runs at once instead of after the
  # typing delay (`ExtractNoteLinks.new_debounced/3`): its backlinks follow
  # the write within the queue latency.
  defp commit_opts(note, opts) do
    links_now? = opts[:actor] == "mcp" or opts[:require_base] == true

    # `lane:` a crdt_create's admission (`SyncRateLimit.admit_vault_create/1`).
    # `first_index?`: a live create ranks 0 like a typed edit but is never
    # one, so it embeds dense at once (`ContentCommit`'s `defer_dense`).
    embed =
      if opts[:actor] == "mcp",
        do: [embed_priority: 0, embed_settle: :agent],
        else: EmbedNote.write_opts(note, opts[:lane])

    [links_now?: links_now?, embed_actor: Engram.Embedders.UsageLabels.actor_for(opts)] ++ embed
  end

  # Phase 0 stale-base gate: a writer that declares the content_hash it READ
  # (`base_hash`) gets compare-and-swap semantics — if the row moved, the
  # write 409s instead of CRDT-merging. The merge diffs incoming FULL content
  # against the stored snapshot, so a stale full-content push deletes newer
  # content "convergently" (prod incident 2026-07-07). Absent base_hash keeps
  # the merge behavior for legacy clients. Attachments upload through the same
  # option (#2163). "" is absent (a blank form field is not a hash), and
  # stored hashes are lowercase hex, so an uppercase echo still matches.
  @doc false
  def put_base_hash_opt(opts, attrs) do
    case attrs["base_hash"] || attrs[:base_hash] do
      base when is_binary(base) and base != "" ->
        Keyword.put(opts, :base_hash, String.downcase(base))

      _ ->
        opts
    end
  end

  # The stale-base check for notes and attachments alike: the live row moved
  # off the writer's declared base, and not onto the bytes being written. A
  # row that already holds the incoming content is the writer's own earlier
  # attempt (a retry after a lost response), not a conflict; the writer cannot
  # tell, since `content_hash` is keyed server-side. A nil base (none
  # declared) or nil current (legacy row) never conflicts.
  @doc false
  def stale_base?(current, base, incoming)
      when is_binary(current) and is_binary(base),
      do: current != base and current != incoming

  def stale_base?(_current, _base, _incoming), do: false

  @doc """
  Kill every live CRDT room belonging to `vault_id`'s notes (#954). A room
  must not outlive its vault: orphaned rooms kept ticking checkpoints against
  rows being purged (the 2026-07-07 error storms). Brutal-kill via
  CrdtRegistry.terminate_room — no unbind checkpoint runs, and nothing is
  lost (tail-log holds every update; the vault is deleted anyway). Runs its
  own tenant scope; lookups for room-less notes are cheap (:global whereis).
  """
  @spec kill_live_rooms_for_vault(String.t(), String.t()) :: :ok
  def kill_live_rooms_for_vault(user_id, vault_id) do
    {:ok, ids} =
      Repo.with_tenant(user_id, fn ->
        Repo.all(from(n in Note, where: n.vault_id == ^vault_id, select: n.id))
      end)

    :ok = Engram.Notes.CrdtRegistry.terminate_rooms(ids)

    # The vault's INDEX room (#1150) is keyed by vault, not note, so the loop
    # above cannot reach it. Same invariant, same reason (#954: a room must not
    # outlive its vault). The kill skips its #1151 checkpoint, which is correct
    # here — the vault is going, and vault_index_states cascades with it.
    Engram.Notes.CrdtIndexRegistry.terminate_room(vault_id)
    :ok
  rescue
    # Runs in delete_vault's post-commit tap: a raise here would surface as a
    # failure of an already-COMMITTED delete and skip the GateCache eviction
    # that follows. Cleanup never fails the write; orphaned rooms are killed
    # by deliver-time quarantine anyway.
    e ->
      Logger.warning(
        "crdt vault room teardown failed",
        Metadata.with_category(:warning, :sync,
          user_id: user_id,
          vault_id: vault_id,
          error: Metadata.safe_reason(e)
        )
      )

      :ok
  end

  # Id-keyed rename support (Phase I): the plugin renames a note by keeping
  # the same client-minted id across `DELETE old` -> `POST new {id: same}`.
  # `delete_note/3` is a soft delete, so the tombstone row still holds PK=id
  # when the re-push lands. Looking the id up here (instead of assuming it is
  # free) is what lets upsert_note tell "reused id, move it" apart from
  # "fresh id, insert it".
  #
  # Runs inside the caller's `Repo.with_tenant` txn, so RLS already scopes
  # `Repo.get` to this user; the vault_id check below additionally guards
  # against a cross-vault id (same user, different vault) and a folder
  # marker sharing the id space. `Repo.get` has no soft-delete default scope
  # (Note carries no query default, only `note_by_path_query` filters
  # `deleted_at` explicitly), so this returns tombstones as well as live rows.
  # No live note exists at this path. Route by the client-supplied note_id.
  # Must run inside the caller's `Repo.with_tenant` block (does tenant-scoped
  # reads/writes).
  defp upsert_pathless(%{
         client_id: client_id,
         vault: vault,
         base: base_attrs,
         user: user,
         path: sanitized_path,
         folder: folder,
         query: lookup_query,
         opts: opts
       }) do
    actor = Keyword.fetch!(opts, :actor)
    base_hash = Keyword.get(opts, :base_hash)

    {existing, moved?} = existing_by_client_id(client_id, vault)

    case existing do
      %Note{deleted_at: nil} = live ->
        # Live id-collision: this note_id already names a LIVE note at a
        # DIFFERENT path (there is no live note at THIS path — the lookup
        # missed). "rename A->B" and "a different note that reuses A's id" are
        # indistinguishable on the wire, and move_note would relocate +
        # crdt-merge A onto B, silently destroying A and bleeding its content
        # across notes (prod incident 2026-07-06). A real rename tombstones the
        # old path first (delete_note) and takes the resurrect branch below; a
        # live match here is a duplicate-id bug, so reject it as a conflict
        # rather than collapsing two distinct notes.
        {:id_collision, live}

      %Note{} = prior ->
        # `prior` is a TOMBSTONE (the live case took :id_collision above). Two
        # shapes share this branch and the path tells them apart:
        #   - id-keyed RENAME: same id re-pushed at a DIFFERENT path (delete old
        #     → push new) → resurrect via move_note.
        #   - DELETE-WINS conflict: same id re-pushed at its OWN path within the
        #     delete window — the note was deleted on another device and this is
        #     a stale re-push (possibly carrying local edits). Refuse so the
        #     delete stands; the client trashes its local copy on
        #     `recently_deleted` instead of wedging on a resurrect/409 forever.
        if recent_same_path_tombstone?(prior, sanitized_path, user) do
          {:error, :recently_deleted}
        else
          move_note(
            prior,
            base_attrs,
            user,
            sanitized_path,
            folder,
            actor,
            Keyword.fetch!(opts, :recording),
            embed_opts: opts,
            free_slot: moved?
          )
        end

      nil when is_binary(base_hash) ->
        # A base_hash declares "I am editing the version I read", but no live
        # note holds this path or this id (a folder rename moved it, or it was
        # purged). Creating here forked a duplicate and resurrected the
        # renamed-away folder (E7). Same answer as `rmw_note/5` gives the MCP
        # base_hash write: stale, re-read. A create declares no base.
        {:error, :stale_base}

      nil ->
        insert_new_note(
          Map.put(base_attrs, :embed_opts, opts),
          user,
          sanitized_path,
          folder,
          client_id,
          lookup_query
        )
    end
  end

  # A tombstone found by client id that sits at the SAME path as the incoming
  # push and was deleted within the delete-wins window — the local-edit-vs-
  # remote-delete signature. Distinguished from an id-keyed rename purely by
  # path (a rename lands at a different path). Best-effort: a filter-key error
  # falls back to false so a crypto hiccup never blocks a legitimate write.
  defp recent_same_path_tombstone?(%Note{deleted_at: nil}, _sanitized_path, _user), do: false

  defp recent_same_path_tombstone?(%Note{} = prior, sanitized_path, user) do
    cutoff = DateTime.add(DateTime.utc_now(), -@delete_tombstone_window_seconds, :second)

    DateTime.compare(prior.deleted_at, cutoff) != :lt and
      case Crypto.dek_filter_key(user) do
        {:ok, filter_key} -> prior.path_hmac == Crypto.hmac_field(filter_key, sanitized_path)
        _ -> false
      end
  end

  # `{row or nil, moved?}` view of classify_by_id/2, kept for upsert_pathless's legacy REST
  # branching. A projection rather than a second copy of the rule: both used to
  # spell out cast -> Repo.get -> vault+kind, so a change to what counts as
  # "this vault's note" had to be made twice or the CRDT genesis path and the
  # REST path would silently disagree.
  defp existing_by_client_id(nil, _vault), do: {nil, false}

  defp existing_by_client_id(client_id, vault) do
    case classify_by_id(vault, client_id) do
      {:live, note, moved?} -> {note, moved?}
      {:tombstone, note, moved?} -> {note, moved?}
      _ -> {nil, false}
    end
  end

  # Moves/resurrects an existing row (found by client id, not by path) to
  # `sanitized_path`. Mirrors `do_rewrite_note/5`'s crdt-merge / encrypt /
  # phase_b / okf / seq / version+1 pipeline exactly, with three differences:
  #
  #   1. Clears the tombstone (`deleted_at: nil`) unconditionally.
  #   2. Restores the usage counter when the row WAS tombstoned (delete_note
  #      decremented it); a live-note move must NOT double-count.
  #   3. Never short-circuits on hash equality like `do_update_note` does: a
  #      pure rename has identical content but a changed path, so the row
  #      must always be rewritten to move the path/path_hmac.
  #
  # `Note.changeset/2` already carries the `notes_user_vault_path_v2` unique
  # constraint, so a rare race (another live note grabbed the target path
  # between the lookup and this update) surfaces as `{:error, changeset}`
  # instead of raising and aborting the tenant transaction.
  defp move_note(
         prior,
         base_attrs,
         user,
         sanitized_path,
         folder,
         actor,
         recording,
         opts
       ) do
    # `:folder_refs` is the batch's up-front folder ids; `outbox: false` is a
    # caller that queues the revived notes' jobs itself (a trash restore, in
    # bulk); the rest goes to the write.
    {refs, opts} = Keyword.pop(opts, :folder_refs)
    # `free_slot: false`: the caller already knows no stale key holds the
    # target (a trash restore, whose plan skips held paths), so the probe
    # statement below is skipped.
    {free_slot?, opts} = Keyword.pop(opts, :free_slot, true)
    {outbox?, opts} = Keyword.pop(opts, :outbox, true)
    # `rebuild_attrs: false`: the caller rebuilds the revived notes' attrs
    # for its whole batch (a trash restore chunk).
    {rebuild_attrs?, opts} = Keyword.pop(opts, :rebuild_attrs, true)
    # `check:` a probe run under the vault seq lock, right after `next_seq!`:
    # `:conflict` refuses the write, `{:ok, moved?}` frees a stale key too
    # when the vault turned out to hold a moved folder (a resurrect).
    {check, opts} = Keyword.pop(opts, :check, fn -> {:ok, false} end)
    # The write's own opts (`actor`, MCP's agent settle), for a revived note's job.
    {write_opts, db_opts} = Keyword.pop(opts, :embed_opts, actor: actor)

    was_tombstoned = not is_nil(prior.deleted_at)

    with {:ok, crdt} <- merge_moved(prior, base_attrs.content, user, sanitized_path) do
      merged_attrs =
        keep_stored_ctime(
          %{
            base_attrs
            | content: crdt.merged_text,
              title: crdt.title,
              tags: crdt.tags,
              content_hash: crdt.content_hash
          },
          prior
        )

      with {:ok, encrypted} <- Crypto.encrypt_note_fields(merged_attrs, user, prior.id) do
        phase_b =
          inject_phase_b_fields(
            encrypted,
            user,
            prior.id,
            sanitized_path,
            folder,
            crdt.tags
          )
          |> inject_frontmatter_fields(user, prior.id, crdt.merged_text)
          |> put_crdt_state(crdt, user, prior.id, sanitized_path)

        # R6 outbox. A revived tombstone: the delete dropped its index
        # (embed hashes nulled, points gone), so it needs its jobs even when
        # the content is unchanged. A changed hash: the move folded the
        # uncheckpointed CRDT tail into the content, and the room's next
        # checkpoint then sees no change and queues nothing (R6 missed-18).
        # Every caller (REST id-keyed move, CRDT relocate and resurrect, trash
        # restore) goes through here. Before the seq bump, so it is not made
        # under the vault seq lock (#1710); a write that lands nothing
        # discards it.
        queue? = was_tombstoned or prior.content_hash != crdt.content_hash

        job =
          if queue? and outbox?,
            do:
              NoteCommitted.insert!(
                prior.id,
                user.id,
                commit_opts(prior, write_opts) ++
                  [
                    finalize?:
                      Revisions.finalize?(recording, prior.content_hash, crdt.content_hash)
                  ]
              )

        crdt = Map.put(crdt, :drifted, drifted_body(prior, nil, crdt, user))
        seq = Engram.Vaults.next_seq!(prior.vault_id)

        case check.() do
          :conflict ->
            :ok = discard_job(job)
            {:error, :id_conflict, prior}

          # A live note KEYED at the target (`shown_check/5`): refused before
          # the write, which the path unique constraint would abort.
          :taken ->
            :ok = discard_job(job)
            {:error, :path_taken, prior}

          {:ok, moved_now?} ->
            write_moved(
              {prior, phase_b, crdt, job, queue?, {was_tombstoned, rebuild_attrs?}},
              {seq, refs, user, folder, sanitized_path, free_slot? or moved_now?},
              {actor, recording, db_opts}
            )
        end
      end
    end
  end

  defp write_moved(
         {prior, phase_b, crdt, job, queue?, {was_tombstoned, rebuild_attrs?}},
         {seq, refs, user, folder, sanitized_path, free_slot?},
         {actor, recording, db_opts}
       ) do
    folder_ref = folder_ref_for(refs, user, prior.vault_id, folder)

    changeset =
      prior
      |> Note.changeset(Map.put(phase_b, :version, prior.version + 1))
      |> Ecto.Changeset.put_change(:seq, seq)
      # Every leg names its live row, a restore or resurrect included.
      |> Ecto.Changeset.put_change(:folder_ref_id, folder_ref)
      |> Ecto.Changeset.put_change(:deleted_at, nil)
      # Any undelete leaves the op that deleted it (#609), so a later
      # restore of that op cannot reach a row that has lived since.
      |> Ecto.Changeset.put_change(:delete_op_id, nil)

    # Same snapshot fence as do_rewrite_note, for the same reason: this
    # merges CRDT state from `prior.crdt_state` and then writes both
    # `content` and `crdt_state`, so a checkpoint committing in the gap
    # would be rolled back to the pre-checkpoint snapshot with its tail
    # already pruned. Fixing only do_rewrite_note left the rename and
    # id-keyed-move path clobbering checkpoints. #1335.
    #
    # `put_change(:deleted_at, nil)` means this can also resurrect a
    # tombstone, so the fence carries the whole pre-image, not just the id.
    # The target's key may still be held by a note moved away without a
    # cascade (S5): free it first, so the write below does not refuse.
    _ = if free_slot?, do: free_stale_slot(user, prior.vault_id, sanitized_path, prior.id)

    # `mode: :savepoint` for every caller: a live note still holding the
    # target (a resurrect onto a taken path, a race past the pre-checks) trips
    # a `PathUniques` index. Without the savepoint that aborts the caller's
    # tenant transaction and the next statement raises 25P02; with it the
    # write rolls back alone and returns the changeset's "has already been
    # taken", which every surface answers as a path-taken refusal
    # (docs/context/rls-enforcement-testing-traps.md, trap 8).
    db_opts = Keyword.put_new(db_opts, :mode, :savepoint)

    written =
      with :ok <- DriftedBody.keep(crdt.drifted),
           :ok <- DriftedBody.keep_text(prior, user, crdt.unseen),
           do: fenced_update(snapshot_fenced(changeset, prior), prior, :move, db_opts)

    case written do
      {:ok, updated} ->
        _ =
          if was_tombstoned do
            :ok = UsageMeters.inc_notes_count(user.id, 1)
            # E-F5: a trash drops the note's `note_attrs` (T3), so every
            # revival (trash restore, resurrect-by-id, resurrect-rename)
            # rebuilds them here rather than leave filters blind until the
            # re-embed. No key (`{:error, _}`): that pass does it.
            _ =
              if rebuild_attrs? do
                Engram.Indexing.rebuild_note_attrs(user, [
                  Map.put(updated, :content, crdt.merged_text)
                ])
              end
          end

        # #1710. AFTER the fenced write, same transaction: a lost fence
        # returns :stale_snapshot below and must record nothing. `prior` is
        # the PRE-write row. The hash check keeps a pure rename out of history.
        _ =
          if prior.content_hash != crdt.content_hash,
            do: Revisions.record_write(prior, actor, recording)

        :ok = WriteMetric.count(actor)

        # A queued job means the returned prev hash is the new one, so a
        # caller that queues on a hash change does not queue twice.
        prev_hash = if queue?, do: crdt.content_hash, else: prior.content_hash

        # Tagged `:moved` (not the plain 4-tuple do_rewrite_note returns) so
        # the caller broadcasts unconditionally: a rename keeps the same
        # content_hash but persisted a new path/seq/version, and the plain
        # `prev_hash != content_hash` broadcast guard would skip it — leaving
        # peers with the old-path delete but no new-path upsert (the note
        # vanishes on them until their next pull).
        # A keyless row (no stored path) keeps the struct's OLD path through
        # a later field decrypt, so every caller would answer the old one:
        # the row now lives at `sanitized_path`, say so here once.
        updated = Location.found_at(updated, sanitized_path)
        {:ok, {:moved, prev_hash, updated, crdt.merged_text, crdt.content_hash}}

      {:error, changeset} ->
        :ok = discard_job(job)
        {:error, changeset}

      :stale_snapshot ->
        :ok = discard_job(job)
        # Every move leg (relocate, resurrect, restore) reports drift here,
        # once, through the shared helper: a drifted row can never pass the
        # fence, so its misses must not stay silent.
        _ = PreImageFence.report_drift(prior.id, :move)
        :stale_snapshot
    end
  end

  # What a move of an unedited note passes `move_note` as its text: the stored one.
  defp stored_attrs(prior) do
    %{
      content: prior.content,
      title: prior.title,
      tags: prior.tags,
      content_hash: prior.content_hash,
      mtime: FileTime.mtime(prior)
    }
  end

  defp discard_job(nil), do: :ok
  defp discard_job(job), do: NoteCommitted.discard!(job)

  # A relocate, resurrect or restore passes the stored text back: no edit. Its
  # merge must keep every uncheckpointed tail edit, so it takes the
  # tail-replayed doc as it is. Diffing the stored text into it deleted them
  # wherever the snapshot did not hold that text (a bare row, a pre-CRDT row):
  # R6 missed-18. Everything else takes the normal merge, which writes the
  # stored text back: no tail, a non-markdown doc (a `.canvas` keeps its data
  # in Y.Maps, so its projection is "" and would wipe the board), or a
  # projection the feed would not trust either (`trust_projection?/5`).
  # The id-keyed REST rename (`upsert_pathless/1`) is the one caller that
  # passes client text, and it passes an undecrypted row: the virtual
  # `content` is nil, so it never takes this path.
  #
  # A canvas always takes its doc as it is (`unedited_canvas/3`).
  defp unedited_merge(%Note{content: content} = prior, content, user) when is_binary(content) do
    if CrdtBridge.shape(prior.path) == :canvas,
      do: unedited_canvas(prior, content, user),
      else: unedited_markdown(prior, content, user)
  end

  defp unedited_merge(_prior, incoming, _user), do: {incoming, nil}

  # A canvas never re-ingests its stored text on a move: a row whose body the
  # pre-F4 structural checkpoint left stale would reconcile the board down to
  # that body, deleting every node added since. The doc (snapshot + tail) is
  # the move's text; ingesting its own projection back changes nothing.
  defp unedited_canvas(prior, content, user) do
    case whole_doc(prior, user) do
      {:ok, state, doc, _} -> {doc_text(doc, state, prior.path, content), doc}
      _ -> {content, nil}
    end
  end

  # The row's state, its doc with the tail (`rows`) applied, minting under the
  # note's server id, and `{applied, rows}`. `:none` when the note has neither
  # state nor tail.
  defp whole_doc(note, user, rows \\ nil) do
    with {:ok, state} <- Crypto.open_crdt_state!(note, user),
         rows = rows || CrdtPersistence.tail_rows(note.id, note.vault_id),
         true <- is_binary(state) or rows != [],
         {:ok, doc} <- CrdtBridge.doc_from_state(state, CrdtBridge.lineage(note)) do
      {:ok, state, doc, {CrdtPersistence.apply_tail_rows(doc, user, note.id, rows), rows}}
    else
      false -> :none
      {:error, _} = err -> err
    end
  end

  # The merge of a move. To a type of the other shape (`CrdtBridge.shape/1`)
  # it converts the doc (`CrdtBridge.convert_doc/4`, #3492): left in the old
  # shape, the doc reads as blank and the first edit replaces the text. A note
  # with no doc yet, or one that does not load, takes the normal merge.
  #
  # The text and the doc come from one read of the log: an edit that commits
  # between two reads would be in the doc and missing from the text.
  defp merge_moved(prior, content, user, path) do
    from = type_path(user, prior)

    with true <- is_binary(from) and CrdtBridge.shape(from) != CrdtBridge.shape(path),
         {:ok, state, doc, replay} <- whole_doc(prior, user) do
      incoming =
        cond do
          is_nil(content) or prior.content != content ->
            content

          CrdtBridge.shape(from) == :canvas ->
            doc_text(doc, state, from, content)

          CrdtBridge.markdown_path?(from) ->
            tail_text(prior, user, doc, replay, content) || content

          true ->
            content
        end

      convert_crdt({prior, from}, incoming, user, path, doc)
    else
      _ ->
        {incoming, merge_doc} = unedited_merge(prior, content, user)
        maybe_merge_crdt(prior, incoming, user, prior.id, prior.vault_id, path, merge_doc)
    end
  end

  # The text of an unedited markdown note whose tail holds edits. Nil with no
  # tail, or for a projection the feed would not trust either.
  defp tail_text(_prior, _user, _doc, {_applied, []}, _stored), do: nil

  defp tail_text(prior, user, doc, {applied, rows}, stored) do
    text = CrdtBridge.project_doc(doc)

    if trust_projection?("move", prior.id, user, {text, applied, rows}, stored), do: text
  end

  defp convert_crdt({prior, from}, incoming, user, path, doc) do
    from_shape = CrdtBridge.shape(from)
    text = incoming |> unprojected_as_empty(prior, from_shape) |> LineEndings.for_path(path)

    merge_into(prior, user, {prior.id, path}, CrdtBridge.project(doc, from), fn ->
      with {:ok, key} <- Crypto.dek_content_hash_key(user) do
        opts = CrdtBridge.merge_opts(path, prior.id)
        hash = &Crypto.hmac_content_hash(key, &1)
        CrdtBridge.convert_doc(doc, text, from_shape, [{:hash, hash} | opts])
      end
    end)
  end

  # A canvas nobody projected yet and whose doc is blank: its board may only be
  # on the device so far (Engram#3209). The bare skeleton is not its text.
  defp unprojected_as_empty(text, %Note{content: ""}, :canvas),
    do: if(text == BodyDrift.blank_canvas(), do: "", else: text)

  defp unprojected_as_empty(text, _prior, _shape), do: text

  defp unedited_markdown(prior, content, user) do
    with true <- CrdtBridge.markdown_path?(prior.path),
         [_ | _] = rows <- CrdtPersistence.tail_rows(prior.id, prior.vault_id),
         {:ok, _state, doc, replay} <- whole_doc(prior, user, rows),
         text when is_binary(text) <- tail_text(prior, user, doc, replay, content) do
      {text, doc}
    else
      _ -> {content, nil}
    end
  end

  # base_hash == stored_hash with a different served_hash and read_source
  # crdt_tail means a CRDT edit landed after the writer read: a correct refusal
  # (#2541). A base matching neither is a read older than the row. A read torn
  # by a checkpoint would look the same, but `confirm_stale/5` re-checks those
  # before they get here; one that loses its retry logs
  # `note_write_snapshot_fence_lost` instead.
  defp log_stale_base(user, vault, existing, view, base_hash) do
    served = view || existing

    Logger.warning(
      "note_stale_base_rejected",
      Metadata.with_category(:warning, :sync,
        user_id: user.id,
        vault_id: vault.id,
        note_id: existing.id,
        server_version: existing.version,
        base_hash: hash_prefix(base_hash),
        stored_hash: hash_prefix(existing.content_hash),
        served_hash: hash_prefix(served.content_hash),
        read_source:
          if(served.content_hash == existing.content_hash, do: "row", else: "crdt_tail")
      )
    )
  end

  # Enough of a hash to tell two apart. A client's base_hash is untrusted and
  # can be anything, even note text or a secret, so only a whole hash is sliced.
  defp hash_prefix(hash) when is_binary(hash) do
    if hash =~ ~r/\A[0-9a-f]{64}\z/, do: binary_part(hash, 0, 16), else: "not_a_hash"
  end

  defp hash_prefix(nil), do: nil

  # PathSanitizer can silently rewrite an input path (drop `..`, strip illegal
  # chars, truncate). The note then lives at a path the client never asked for,
  # and the next pull's path_hmac won't match — the edit appears to "vanish".
  # Log it (note_id lets an operator pull the stored row) so the divergence is
  # not invisible. Plaintext paths stay out — they embed note titles/folders.
  defp maybe_log_path_rewrite(user, vault, original, sanitized, note_id) do
    if sanitized != original do
      Logger.warning(
        "note_path_rewritten",
        Metadata.with_category(:warning, :sync,
          user_id: user.id,
          vault_id: vault.id,
          note_id: note_id
        )
      )
    end
  end

  # The hashes that name the pushed body: its raw form (`base_attrs.content_hash`,
  # what a CRLF note no room has opened since LineEndings still stores), plus
  # its LF form when that differs (what every doc written since holds). The
  # body itself stays raw: the merge converts it (`maybe_merge_crdt`).
  defp pushed_hashes(_user, raw, raw, hash), do: {:ok, [hash]}

  defp pushed_hashes(user, _raw, lf, hash) do
    with {:ok, lf_hash} <- content_hash(user, lf), do: {:ok, [hash, lf_hash]}
  end

  defp read_pushed_hashes(base_attrs, opts),
    do: Keyword.get(opts, :pushed_hashes, [base_attrs.content_hash])

  # Whether `stored` is a hash of the pushed body, in either form.
  defp pushed_hash?(stored, base_attrs, opts),
    do: is_binary(stored) and stored in read_pushed_hashes(base_attrs, opts)

  # Whether the row already holds what this push would store. The hash check
  # first; then, only on a miss for a markdown body with frontmatter, the hash
  # of the text the doc would render it as: the doc keeps frontmatter as keys
  # and re-renders it (list style, spacing), so a body that does not round-trip
  # byte-identical never matched and every identical push rewrote the row
  # (2026-11-18: 12 notes at ~900 version bumps/hour). One fresh-doc parse of
  # this note, only on the path that would otherwise run the full rewrite.
  defp same_as_stored?(existing, base_attrs, user, path, opts) do
    pushed_hash?(existing.content_hash, base_attrs, opts) or
      (is_binary(existing.content_hash) and
         existing.content_hash == rendered_hash(user, base_attrs.content, path))
  end

  # A canvas renders through its codec (key order, whitespace), so a push of
  # the board the row already holds is a no-op whatever its formatting.
  defp rendered_hash(user, content, path) do
    if CrdtBridge.shape(path) == :canvas,
      do: canvas_rendered_hash(user, content, path),
      else: markdown_rendered_hash(user, content, path)
  end

  defp canvas_rendered_hash(user, content, path) do
    with {:ok, %{text: text}} <-
           CrdtBridge.merge_plaintext(nil, content, CrdtBridge.merge_opts(path)),
         {:ok, hash} <- content_hash(user, text) do
      hash
    else
      _ -> nil
    end
  end

  defp markdown_rendered_hash(user, content, path) do
    lf = LineEndings.to_lf(content)

    with true <- CrdtBridge.markdown_path?(path),
         {block, _body} when is_binary(block) <- Frontmatter.split(lf),
         doc = CrdtBridge.new_doc(),
         :ok <- CrdtBridge.ingest_plaintext(doc, lf),
         {:ok, hash} <- content_hash(user, CrdtBridge.project_doc(doc)) do
      hash
    else
      _ -> nil
    end
  end

  # The one definition of "this push changed nothing": the row already held the
  # pushed hash (what `idempotent_repush` returns) and the write was not forced.
  # `prev_hash` is the stored row's hash and `note` the row returned, so for a
  # no-op both are that stored hash (LF form, or raw CRLF for a legacy doc).
  defp unchanged_push?(prev_hash, note, opts),
    do:
      is_binary(prev_hash) and prev_hash == note.content_hash and
        not Keyword.get(opts, :force, false)

  # Opt-in (`lean_unchanged: true`): an unchanged push returns the raw row as
  # `{:unchanged, note}` with only the fields the lookup proved (the pushed path
  # and folder), skipping `decrypt_or_raise!`. Everything else is untouched.
  defp lean_unchanged(
         {:ok, {:ok, {prev_hash, note, _text, served_hash}}} = result,
         opts,
         path,
         folder
       ) do
    if Keyword.get(opts, :lean_unchanged, false) and unchanged_push?(prev_hash, note, opts) do
      {:ok, {:unchanged, %{note | path: path, folder: folder, served_hash: served_hash}}}
    else
      result
    end
  end

  defp lean_unchanged(result, _opts, _path, _folder), do: result

  # CRDT (Yjs) is the only content-sync path: merge_plaintext in do_update_note
  # IS the conflict resolution. A stale client_version never 409s — the diverging
  # write is merged convergently into crdt_state (no legacy conflict-copy flow).
  defp do_update_note(existing, base_attrs, user, sanitized_path, folder, opts) do
    base_hash = Keyword.get(opts, :base_hash)

    current_text = Keyword.get(opts, :current_text)

    cond do
      # A read-modify-write knows the authoritative text it rebuilt from, so a
      # no-op is "the result IS that text". The facade hash below can lag the
      # authority (an un-checkpointed tail edit), and comparing against it
      # skipped real edits, e.g. one that reverts a tail edit back to the facade.
      is_binary(current_text) ->
        if base_attrs.content == current_text and not Keyword.get(opts, :force, false),
          do: idempotent_repush(existing, base_attrs),
          else: rewrite(existing, base_attrs, user, sanitized_path, folder, opts)

      # The reply names the hash that matched, the stored one: with a CRLF body
      # over an LF doc that is the LF hash, not the raw body's.
      not Keyword.get(opts, :force, false) and
          same_as_stored?(existing, base_attrs, user, sanitized_path, opts) ->
        idempotent_repush(existing, %{base_attrs | content_hash: existing.content_hash})

      # #2480 (markdown and canvas notes): a writer that must not
      # blind-overwrite (MCP, external REST) declared no base. Creating stays
      # open; replacing needs the hash it read. A blind canvas write would
      # reconcile away every node it lacks. Other paths keep their pre-#2480
      # behaviour (#2497).
      is_nil(base_hash) and Keyword.get(opts, :require_base, false) and
          CrdtBridge.projectable?(sanitized_path) ->
        {:base_required, existing}

      # Stale base declared: the note moved since this writer read it. Refuse
      # to merge (see upsert_note — a stale full-content push deletes newer
      # content convergently); the writer re-reads and retries or surfaces a
      # conflict. A markdown or canvas base is checked against what a reader is served
      # (`base_check/5`).
      is_binary(base_hash) and CrdtBridge.projectable?(sanitized_path) ->
        case served_base(user, existing, base_hash, base_attrs) do
          {:stale, current, view} ->
            {:stale_base, current, view}

          :stale_snapshot ->
            :stale_snapshot

          :noop ->
            idempotent_repush(existing, base_attrs)

          {:ok, merge} ->
            rewrite(existing, base_attrs, user, sanitized_path, folder, merge ++ opts)
        end

      stale_base?(existing.content_hash, base_hash, base_attrs.content_hash) ->
        {:stale_base, existing, nil}

      true ->
        rewrite(existing, base_attrs, user, sanitized_path, folder, opts)
    end
  end

  defp rewrite(existing, base_attrs, user, sanitized_path, folder, opts) do
    do_rewrite_note(
      existing,
      base_attrs,
      user,
      sanitized_path,
      folder,
      Keyword.take(opts, [:db_mode, :merge_doc, :prepared, :actor, :recording])
    )
  end

  # #2480: the base a writer declares is checked against the hash a reader is
  # SERVED, from the one function every read path uses (`current_note/3`), so the
  # read, the check and the 409 body can never disagree. Against the stored
  # row, a writer whose read included an un-checkpointed edit got a false
  # conflict; against the raw tail projection, a note GET serves from the row
  # (a non-markdown path, or a projection `current_note/3` distrusts) could
  # never match, so the re-read-and-retry loop never ended.
  #
  # A matching base whose served text IS the tail-inclusive projection merges
  # two-way into that replayed doc (`merge_doc:`, as a read-modify-write
  # does): the default three-way merge against the snapshot would re-insert
  # the tail edit the writer already holds. When the row was served instead,
  # the default merge runs, as it did before #2480.
  #
  # The tail is read in its own statement, not with the row, so a checkpoint
  # landing in between pairs the OLD row with an EMPTY tail. On a match the
  # write loses its snapshot fence and `lookup_and_write/2` retries. A mismatch
  # never writes, so no fence sees it: `confirm_stale/5` re-checks it instead.
  defp served_base(user, %Note{} = row, base_hash, incoming) do
    tail = CrdtPersistence.tail_rows(row.id, row.vault_id)
    note = decrypt_or_raise!(row, user)

    case base_check(user, note, tail, base_hash) do
      {:match, _view, merge} -> {:ok, merge}
      {:stale, view} -> confirm_stale(user, note, view, base_hash, incoming)
    end
  end

  # The refusal path only, and once per attempt: re-reads row and tail in one
  # statement before a 409 goes out. A base that names the current view was
  # refused by a torn read, so the write retries from the lookup (its snapshot
  # moved, and the retry is bounded there).
  defp confirm_stale(user, note, view, base_hash, incoming) do
    {current, current_view} = untorn_view(user, note, view)

    cond do
      current_view.content_hash == base_hash -> :stale_snapshot
      # The writer's own retry: the note already holds what it sends.
      current_view.content == incoming.content -> :noop
      true -> {:stale, current, current_view}
    end
  end

  # A row that did not move cannot have been torn (a checkpoint rewrites the row
  # and prunes the tail in one transaction), so the first view stands and
  # nothing is rebuilt. A note gone since then keeps the first view too.
  defp untorn_view(user, note, view) do
    with {:ok, fresh, tail} <- get_note_with_tail(user, %{id: note.vault_id}, note.path),
         false <- same_row_state?(fresh, note) do
      {fresh, current_note(user, fresh, tail)}
    else
      _ -> {note, view}
    end
  end

  # #2480: the base check for a markdown note, REST and MCP alike. A base must
  # name the canonical view (`current_note/3`); anything else is
  # `{:stale, view}`, and `view` is the 409 body. A match means the writer saw
  # exactly `view`, so its write is a TWO-WAY change from `view` to its text,
  # applied to the doc `view` came from (`merge_doc:`).
  #
  # When `current_note/3` distrusts the doc's projection (an undecryptable
  # tail row, or a tail that empties the note) it serves the row, and the
  # change is applied relative to the snapshot instead: the default merge.
  # That is exact, because a markdown write or checkpoint always leaves the
  # row equal to the snapshot's projection.
  #
  # `authority` is the caller's replay of the doc (`authority/3`) when it has
  # one, else nil and it is read only if needed: a note with an empty tail
  # (almost every REST write) reads no doc, because its row is its doc and the
  # default merge is that same two-way change.
  defp base_check(user, note, tail, base_hash, authority \\ nil) do
    view = current_note(user, note, tail)

    cond do
      view.content_hash != base_hash -> {:stale, view}
      is_nil(authority) and tail == [] -> {:match, view, []}
      true -> {:match, view, base_merge(user, note, tail, view.content, authority)}
    end
  end

  # A key that did not load is not distrust: the text may well be the doc's,
  # and the default merge would insert its waiting edits again (#2373).
  defp base_merge(user, note, tail, seen, authority) do
    case authority || authority(user, note, tail) do
      {:ok, ^seen, doc} ->
        [merge_doc: doc || :empty_tail]

      {:error, reason} ->
        if Crypto.transient_dek_error?(reason), do: raise(Crypto.DekUnavailableError, reason)
        []

      _ ->
        []
    end
  end

  # The note a conflict hands back: what a GET returns now, so its
  # content_hash is a base the writer can retry with.
  defp served_note(user, %Note{} = row) do
    tail = Repo.with_tenant!(user.id, fn -> CrdtPersistence.tail_rows(row.id, row.vault_id) end)

    user
    |> current_note(decrypt_or_raise!(row, user), tail)
    |> then(&Location.with_shown_path(user, &1))
  end

  # A decrypted note at the path it is shown at (a folder moved without a
  # cascade leaves the stored one old).
  defp shown_note(user, row), do: Location.with_shown_path(user, decrypt_or_raise!(row, user))

  # Idempotent re-push (plugin retry, offline-queue replay, MCP re-write):
  # the incoming content hashes identically to the stored merged content,
  # so the CRDT diff is a provable no-op. Skip the whole pipeline — CRDT
  # decrypt/merge/re-encrypt, field re-encryption, the row rewrite (TOAST
  # + WAL churn on the content blob), the version bump, and the seq
  # allocation — and return the row unchanged. The caller skips the
  # note_changed broadcast on hash equality, so other devices don't
  # reconcile a phantom change. Tradeoff: a same-content push with a newer
  # mtime keeps the stored mtime; sync state is hash/seq-based, so nothing
  # keys off it. Tombstones never reach here (note_by_path_query filters
  # deleted_at), so delete → re-push still resurrects via the insert path.
  # Repair paths that re-derive persisted fields from unchanged content
  # (e.g. Utf8Backfill fixing corrupt tags) pass `force: true` to opt out.
  # Return shape matches do_rewrite_note's 4-tuple: merged_text is the
  # incoming content and the last field is its hash; the row is returned
  # unchanged. The `current_text` and `served_base` callers found that content
  # equal to what a reader is served, so the hash is the served one even with
  # a CRDT tail pending. The row-hash branch compares only the STORED row: a
  # blind write equal to the row while a live edit waits in the tail replies
  # with the older row hash, not what get_notes returns. A retry with that
  # hash gets a stale-base refusal, never an overwrite.
  # Checked BEFORE the stale-base gate: a hash-equal push is a no-op whatever
  # base the writer declared.
  defp idempotent_repush(existing, base_attrs) do
    {:ok, {existing.content_hash, existing, base_attrs.content, base_attrs.content_hash}}
  end

  # The whole read-then-write, retried ONCE when the write loses its snapshot
  # fence. #1335.
  #
  # The retry re-enters at the LOOKUP, not at `do_rewrite_note`. That matters:
  # everything between here and the write is a gate that has to be re-evaluated
  # against whatever is on disk now, not against the row we first read.
  #
  #   * the path lookup itself — the row may have been RENAMED in the gap, in
  #     which case this path no longer names it and re-reading by primary key
  #     would rewrite the OLD path's hmac/ciphertext and silently undo the
  #     rename. `note_by_path_query` also filters `deleted_at`, so a note
  #     deleted in the gap reads as absent instead of being rewritten and
  #     re-broadcast as an upsert.
  #   * `do_update_note`'s `base_hash` stale-base gate — the declared base may
  #     have been fresh against the first read and stale against this one.
  #   * `idempotent_repush` — the competing write may have made this push a
  #     provable no-op.
  #
  # ONE retry. The interleave is a genuine race, so a second loss means real
  # contention, and an unbounded loop against a hot note is a livelock.
  defp lookup_and_write(%{expected: %Note{} = expected} = w, _retries) do
    # The optimistic half of a read-modify-write: the merge and encryption ran
    # before any lock against `expected`. Lock the row now (vault first, like
    # every writer) and write only if it is still that row.
    interleave_hook(:before_expected_lock)

    case one_locked(
           w.query
           |> no_tail_since_replay(w.opts[:merge_doc])
           |> lock_for_write(w.vault.id)
         ) do
      %Note{} = existing ->
        if same_row_state?(existing, expected) do
          interleave_hook(:after_note_read)
          write_existing(existing, w)
        else
          :stale_expected
        end

      nil ->
        :stale_expected
    end
  end

  defp lookup_and_write(%{} = w, retries) do
    result =
      case w.locked || Repo.one(w.query) do
        nil ->
          upsert_pathless(w)

        existing ->
          # Test-only seam: parks here, between the row read and the write, so a
          # competing checkpoint can commit in the gap. `nil` in every
          # environment that does not set it, which is all of them outside
          # `test/support/checkpoint_interleave.ex`.
          interleave_hook(:after_note_read)
          write_existing(existing, w)
      end

    case result do
      :stale_snapshot when retries > 0 ->
        lookup_and_write(%{w | query: w.requery.()}, retries - 1)

      :stale_snapshot ->
        # Out of retries. Re-read so the conflict we hand back describes the row
        # as it actually is; `nil` means it was deleted, which the delete-wins
        # contract says must NOT come back as an authoritative "server note".
        case Repo.one(w.query) do
          nil ->
            {:error, :note_deleted}

          # A row the fence can never match (its CRDT nonce copies drifted):
          # a conflict would have the client retry forever. Reported, and a
          # distinct error.
          fresh ->
            if PreImageFence.report_drift(fresh.id, :rest),
              do: {:error, :crdt_state_drift},
              else: fence_lost_conflict(w, fresh)
        end

      other ->
        other
    end
  end

  # #3482: the id names one note, the path holds another.
  defp refusal_log_key(:other_note), do: "note_id_path_mismatch_rejected"

  # #2480: an overwrite of an existing note with no base_hash, from a writer
  # that must declare one (`require_base: true`): agents and scripts still
  # writing blind.
  defp refusal_log_key(:base_required), do: "note_base_hash_required"

  # #3482: every attempt checks the row it is about to write, a retry after a
  # lost fence included, so a rename in the gap cannot slip another note in.
  defp write_existing(existing, w) do
    if names_other_note?(w, existing),
      do: {:other_note, existing},
      else: do_update_note(existing, w.base, w.user, w.path, w.folder, w.opts)
  end

  # A save with `id` and `base_hash` edits one known note, and `existing` is not
  # it. Two notes can hold equal text, so the base alone cannot tell them apart.
  # Only an id of a note in this vault, live or deleted, names another note. An
  # id the vault does not know (the plugin mints one when it lost its own) is
  # ignored, as for any existing note. The lookup runs only when the ids differ.
  defp names_other_note?(%{client_id: client_id, vault: vault, opts: opts}, %Note{id: id}) do
    with true <- is_binary(opts[:base_hash]),
         {:ok, sent} when sent != id <- Ecto.UUID.cast(client_id),
         {%Note{}, _moved?} <- existing_by_client_id(sent, vault) do
      true
    else
      _ -> false
    end
  end

  defp fence_lost_conflict(w, fresh) do
    # Distinct key. `{:conflict, _}` is also how a concurrent-INSERT race
    # reports, and upsert_note logs that as `note_concurrent_insert_race` — a
    # signal operators grep to reason about duplicate creates. Emitting one
    # more of those for every lost snapshot fence would inflate that count and
    # leave fence contention with no signal of its own. #1335.
    Logger.warning(
      "note_write_snapshot_fence_lost",
      Metadata.with_category(:warning, :sync,
        user_id: w.user.id,
        note_id: fresh.id,
        server_version: fresh.version
      )
    )

    {:conflict, fresh}
  end

  # A legacy row (no crdt_state) whose tail was empty at the unlocked replay. A
  # tail that appeared since (a room's seed plus keystrokes) does not touch the
  # notes row, so same_row_state?/2 cannot see it, and writing the fresh
  # lineage would duplicate the text on the next replay. Require the tail still
  # empty; otherwise the row reads as moved and rmw_note recomputes under the
  # lock. Appends committing after this read are the locked path's accepted
  # window too (replay to COMMIT).
  defp no_tail_since_replay(query, :empty_tail) do
    where(
      query,
      [n],
      fragment("NOT EXISTS (SELECT 1 FROM crdt_update_log AS t WHERE t.note_id = ?)", n.id)
    )
  end

  defp no_tail_since_replay(query, _merge_doc), do: query

  # A locked row cannot move under us, so there is nothing to retry; an
  # expected row that moved is the caller's to recompute (rmw_note/5).
  defp write_retries(opts) do
    if Keyword.has_key?(opts, :locked_note) or Keyword.has_key?(opts, :expected_note),
      do: 0,
      else: 1
  end

  # The snapshot fence's fields (see snapshot_fenced/2) plus the content: equal
  # means a merge computed against `expected` is still a merge against `row`.
  defp same_row_state?(%Note{} = row, %Note{} = expected) do
    row.id == expected.id and row.seq == expected.seq and
      row.crdt_state_ciphertext == expected.crdt_state_ciphertext and
      row.content_hash == expected.content_hash
  end

  # Runs the merge and encryption for `expected_note:` BEFORE upsert_note opens
  # its transaction, so the row lock taken in lookup_and_write covers only the
  # write. A no-op (incoming == current text) has nothing to prepare.
  defp prepare_expected(opts, base_attrs, user, sanitized_path, folder) do
    case Keyword.get(opts, :expected_note) do
      %Note{} = expected ->
        if base_attrs.content == Keyword.get(opts, :current_text) do
          opts
        else
          prepared =
            prepare_rewrite(expected, base_attrs, user, sanitized_path, folder, opts[:merge_doc])

          Keyword.put(opts, :prepared, prepared)
        end

      nil ->
        opts
    end
  end

  # `query` plus the write locks, in the order every note writer takes them:
  # the vault's seq row first (an uncorrelated EXISTS, which Postgres runs as an
  # InitPlan before the notes scan), then the note row. FOR NO KEY UPDATE on
  # both: it serializes against every UPDATE of the row but not against the
  # FK KEY SHARE locks that crdt_update_log inserts take, so a live room's
  # keystroke appends are not blocked by it.
  defp lock_for_write(query, vault_id) do
    query
    |> where(
      fragment(
        "EXISTS (SELECT 1 FROM vaults WHERE id = ? FOR NO KEY UPDATE)",
        type(^vault_id, Ecto.UUID)
      )
    )
    |> exclude(:select)
    |> select([n], struct(n, ^@note_core_fields))
    |> lock("FOR NO KEY UPDATE OF n0")
  end

  # Runs a `lock_for_write/2` query, then reads the locked row's body from
  # `note_bodies` in a FRESH statement. The lock statement selects no body
  # column, so it never de-TOASTs the `notes` copy. Two statements, not a
  # join: when the lock statement WAITS, Postgres re-fetches only the locked
  # relation at its newest version (EvalPlanQual, READ COMMITTED), so a
  # joined body would be the pre-wait one and the write behind it would lose
  # its snapshot fence (LockedReadBodyTest). Holding the notes row lock is
  # enough for the second read: every body writer holds it too
  # (`Engram.Notes.NoteBody` moduledoc). Any select the query carried is
  # replaced; an unused LEFT JOIN is removed by the planner (unique key).
  # `OF n0` (Ecto's alias for the first source) keeps the lock on notes.
  defp one_locked(query) do
    case Repo.one(query) do
      nil -> nil
      %Note{id: id} = note -> struct(note, Map.get(NoteBody.locked_bodies([id], []), id, %{}))
    end
  end

  defp interleave_hook(point), do: Engram.InterleaveHook.run(point)

  defp do_rewrite_note(existing, base_attrs, user, sanitized_path, folder, opts) do
    # db_opts carries `mode: :savepoint` on the batch path so a failed SQL
    # statement here (next_seq!'s UPDATE, or the Repo.update) rolls back to a
    # per-statement savepoint instead of poisoning the shared batch tx into
    # 25P02 and falsely failing sibling entries. Empty (default) on the
    # single-note path, which owns its whole tx (no siblings to protect, no
    # savepoint round-trip to pay for).
    db_opts =
      case Keyword.get(opts, :db_mode) do
        nil -> []
        mode -> [mode: mode]
      end

    prepared =
      Keyword.get_lazy(opts, :prepared, fn ->
        prepare_rewrite(existing, base_attrs, user, sanitized_path, folder, opts[:merge_doc])
      end)

    with {:ok, {crdt, phase_b}} <- prepared do
      seq = Engram.Vaults.next_seq!(existing.vault_id, db_opts)

      changeset =
        existing
        |> Note.changeset(Map.put(phase_b, :version, existing.version + 1))
        |> Ecto.Changeset.put_change(:seq, seq)
        |> put_moved_folder_ref(phase_b, user, existing.vault_id, folder, opts[:folder_refs])

      # #1335. The WHERE was the primary key ALONE, so this write landed on
      # top of anything that committed after `existing` was read.
      #
      # The fence is on `crdt_state_ciphertext`, NOT on `version`. That is the
      # whole point: `crdt` above was merged against `existing.crdt_state`, so
      # the snapshot is what this write's correctness depends on, and the
      # checkpoint branches that cause the loss (compaction, and the
      # structural/.canvas branch) rewrite `crdt_state` and PRUNE THE TAIL
      # while deliberately leaving `version` and `seq` untouched, precisely so
      # legacy /changes pullers see no phantom edit. A version fence is blind
      # to exactly the writer it needs to catch: replay_tail finds the pruned
      # rows gone, the merge silently uses the stale snapshot, the version
      # still matches, and the checkpoint's ops are destroyed.
      written =
        with :ok <- DriftedBody.keep(crdt.drifted),
             do: fenced_update(snapshot_fenced(changeset, existing), existing, :rest, db_opts)

      case written do
        # Thread crdt.content_hash (HMAC of projection) alongside merged_text
        # so callers can include the stored hash in broadcast digests without
        # re-deriving it.
        {:ok, updated} ->
          # #1710. AFTER the fenced write, in the same transaction:
          # `lookup_and_write` retries a lost fence INSIDE this transaction,
          # so a history step placed before the write would commit a version
          # for the losing attempt. `existing` is the PRE-write row. The
          # hash check keeps a write that rewrote no text out of history.
          _ =
            if existing.content_hash != crdt.content_hash,
              do:
                Revisions.record_write(
                  existing,
                  Keyword.fetch!(opts, :actor),
                  Keyword.fetch!(opts, :recording)
                )

          :ok = WriteMetric.count(Keyword.fetch!(opts, :actor))
          {:ok, {existing.content_hash, updated, crdt.merged_text, crdt.content_hash}}

        # A changeset, or `:drifted_body_not_kept`.
        {:error, _} = error ->
          error

        :stale_snapshot ->
          :stale_snapshot
      end
    end
  end

  # The merge, field encryption and Phase B/frontmatter derivation of a rewrite:
  # everything that depends only on the pre-image row and the incoming text. Split
  # out so a read-modify-write can run it BEFORE taking the row lock
  # (`expected_note:` in upsert_note/4).
  defp prepare_rewrite(existing, base_attrs, user, sanitized_path, folder, merge_doc) do
    with {:ok, crdt} <-
           maybe_merge_crdt(
             existing,
             base_attrs.content,
             user,
             existing.id,
             existing.vault_id,
             sanitized_path,
             merge_doc
           ),
         merged_attrs =
           keep_stored_ctime(
             %{
               base_attrs
               | content: crdt.merged_text,
                 title: crdt.title,
                 tags: crdt.tags,
                 content_hash: crdt.content_hash
             },
             existing
           ),
         {:ok, encrypted} <- Crypto.encrypt_note_fields(merged_attrs, user, existing.id) do
      phase_b =
        inject_phase_b_fields(
          encrypted,
          user,
          existing.id,
          sanitized_path,
          folder,
          crdt.tags,
          existing
        )
        |> inject_frontmatter_fields(user, existing.id, crdt.merged_text)
        |> put_crdt_state(crdt, user, existing.id, sanitized_path)

      {:ok,
       {Map.put(crdt, :drifted, drifted_body(existing, sanitized_path, crdt, user)), phase_b}}
    end
  end

  # What a REST, MCP or move write must keep before it replaces the body.
  # `crdt.shown` is the doc's own text just before this write's edit, never the
  # text a caller read (that can be the stored body itself, `doc_text/4`). If
  # it hashes as the stored body, the edit was made against all of it, pending
  # tail edits or not, and nothing is built twice. Otherwise the row's state
  # alone decides.
  # `path`: what the note is now, nil to derive it. A move's target may be
  # another kind of file, and a row read by id carries no path.
  defp drifted_body(%Note{content_hash: hash}, _path, %{content_hash: hash}, _user), do: :clean

  defp drifted_body(%Note{} = existing, path, %{shown: shown}, user) do
    with {:ok, key} <- Crypto.dek_content_hash_key(user),
         false <- DriftedBody.stored?(existing, shown, key),
         {:ok, state} <- Crypto.decrypt_crdt_state(existing, user) do
      path = path || Location.with_keyless_path(user, existing).path
      DriftedBody.check(%{existing | path: path}, state, user, key)
    else
      true -> :clean
      # The merge read both a moment ago: refuse nothing, keep the body.
      _ -> DriftedBody.unjudged(existing)
    end
  end

  # The merged state onto the attrs, and with it the one decision whether
  # the text is stored as well (`BodyWrite`). Create, move and rewrite.
  defp put_crdt_state(attrs, crdt, user, note_id, path) do
    attrs
    |> Map.put(:crdt_state_ciphertext, crdt.crdt_state_ciphertext)
    |> Map.put(:crdt_state_nonce, crdt.crdt_state_nonce)
    |> BodyWrite.store(user, %{id: note_id, path: path, text: crdt.merged_text})
  end

  # Pin the write to the row pre-image the merge was computed against.
  #
  #
  # Set as changeset FILTERS rather than switching to `update_all`. Filters keep
  # `Repo.update`'s changeset validation — otherwise a failed cast is silently
  # dropped from `changes` and the write reports success — and its
  # `unique_constraint` mapping, which `do_move_note_inner`'s own comment relies
  # on to turn a path collision into `{:error, changeset}` rather than a raise
  # that aborts the tenant transaction. Ecto's Postgres adapter renders a nil
  # filter as `IS NULL`, so a never-checkpointed note is fenced correctly
  # instead of never matching.
  # `seq` is the always-present half. Every committing writer in this module
  # allocates a fresh one via `Vaults.next_seq!`, and `delete_note` bumps it
  # too — which is what makes a soft delete racing this write trip the fence
  # instead of getting the tombstone rewritten and re-broadcast as an upsert.
  # It is `NOT NULL`, so it can always be filtered on.
  #
  # `crdt_state_ciphertext` is the half that catches the checkpoint. Only added
  # when non-nil: Ecto renders a nil filter as `IS NULL` (correctly) but still
  # counts it when building the parameter list, so mixing one with a non-nil
  # filter raises `parameters must be of length N`. A stateless pre-image is
  # therefore fenced by `fenced_update/3`'s `PreImageFence.lock/3` instead.
  # The state is fenced by its nonce: every write of crdt_state encrypts it
  # under a fresh one, so the nonce names the version without sending (and
  # de-TOASTing) the whole state as a parameter on every edit.
  defp snapshot_fenced(changeset, %Note{crdt_state_nonce: nil} = pre) do
    %{changeset | filters: Map.put(changeset.filters, :seq, pre.seq)}
  end

  defp snapshot_fenced(changeset, %Note{} = pre) do
    %{
      changeset
      | filters:
          Map.merge(changeset.filters, %{
            seq: pre.seq,
            crdt_state_nonce: pre.crdt_state_nonce
          })
    }
  end

  # `Repo.update` RAISES `Ecto.StaleEntryError` when a filter matches zero rows;
  # it is not an `{:error, changeset}`. Turn it into a value so the caller can
  # decide. Nothing is suppressed — every caller either retries against a fresh
  # read or reports a conflict. The UPDATE itself succeeded (it matched no
  # rows), so there is no aborted-statement state and the enclosing transaction
  # stays usable, including on the `mode: :savepoint` batch path.
  #
  # A write that landed writes the body values it wrote to `note_bodies` in
  # the same transaction (`NoteBody.put!/2`); a lost fence or a failed write
  # wrote nothing, so it puts nothing.
  #
  # The filters alone cannot fence a STATELESS pre-image (a nil filter cannot
  # sit beside a non-nil one, above), and seq alone misses a writer that sets
  # state without bumping it: a genesis claim of a lineage-less row. So such a
  # row is first locked through the shared `PreImageFence` (`IS NULL`); the
  # update then runs on a row that can no longer move under it.
  defp fenced_update(changeset, %Note{} = pre, writer, db_opts) do
    with :ok <- lock_stateless(pre, writer, db_opts),
         {:ok, updated} <- Repo.update(changeset, db_opts) do
      _ = NoteBody.put!({updated.id, changeset.changes}, db_opts)
      {:ok, updated}
    else
      :stale -> :stale_snapshot
      error -> error
    end
  rescue
    Ecto.StaleEntryError -> :stale_snapshot
  end

  # Only a stateless pre-image takes the lock. A row with state is fenced by
  # the update's own `seq` + `crdt_state_nonce` filters (`snapshot_fenced/2`),
  # atomically, so a normal save pays no extra round trip. A stateless lock
  # that misses on a case A drifted row repairs it and locks again.
  defp lock_stateless(%Note{crdt_state_nonce: nil} = pre, writer, db_opts) do
    PreImageFence.retry_if_repaired(
      pre,
      writer,
      fn -> PreImageFence.lock(pre.id, pre, db_opts) end,
      &(&1 == :stale)
    )
  end

  defp lock_stateless(%Note{}, _writer, _db_opts), do: :ok

  # Posture C CRDT bridge — runs INSIDE the caller's Repo.with_tenant txn.
  #
  # Implements a three-way convergent merge: builds the snapshot doc (ancestor)
  # and the tail doc (snapshot + replayed update-log tail) separately, then
  # applies the incoming change as a Yjs operation computed relative to the
  # snapshot. This preserves concurrent tail edits (live typing in the settle
  # window) alongside the incoming REST/MCP plaintext — neither side loses
  # keystrokes when they modify non-overlapping regions.
  #
  # Without tail replay (the old two-way diff), the converge-diff would delete
  # tail keystrokes from the doc and deliver_out would push those deletions to
  # open editors — the stale-snapshot window bug.
  #
  # Returns the merged text, with its content_hash, title (`path` is the
  # fallback) and tags, all from the MERGED result — the public-API contract
  # is "server merges, never clobbers."
  #
  # The ONE door every REST/MCP/web write's text enters the doc through, so it
  # converts a markdown note to LF here (Engram.Notes.LineEndings); a canvas or
  # base note is merged byte-exact.
  defp maybe_merge_crdt(existing, incoming_content, user, note_id, vault_id, path, merge_doc) do
    incoming = LineEndings.for_path(incoming_content, path)
    opts = CrdtBridge.merge_opts(path, note_id) ++ served_opt(existing, user, path, merge_doc)
    merge_crdt(existing, incoming, user, {note_id, opts}, vault_id, path, merge_doc)
  end

  # What a reader was given for this note, for the properties a whole-text
  # write left alone (`CrdtBridge.ingest_plaintext/3`). A doc to merge into is
  # there because the writer saw that doc's own text (`base_merge/5`,
  # `projection/1`): what it spells another way, it changed. The same with an
  # edit waiting in the update log: reads serve the doc's text then, not the
  # stored one.
  defp served_opt(nil, _user, _path, _merge_doc), do: []
  defp served_opt(_existing, _user, _path, %Yex.Doc{}), do: []

  defp served_opt(%Note{} = existing, user, path, _merge_doc) do
    served = fn shown ->
      with text when is_binary(text) <- DriftedBody.served(existing, shown, user),
           [] <- waiting_edits(existing, user),
           do: LineEndings.for_path(text, path),
           else: (_ -> nil)
    end

    [served: served]
  end

  defp waiting_edits(note, user),
    do: Repo.with_tenant!(user.id, fn -> CrdtPersistence.tail_rows(note.id, note.vault_id) end)

  # A markdown merge diffs against the doc's LF view, so it never emits an op
  # on a CR already in the doc: only the room heals those (LineEndings).

  # A locked read-modify-write: `merge_doc` is this row's snapshot with the tail
  # already replayed, and `incoming_content` was derived from its projection.
  # Diffing two-way into it applies exactly the caller's edit. The three-way
  # path below would re-insert every tail edit, because the incoming text
  # already carries them and the snapshot ancestor does not.
  #
  # `doc` comes from the caller, so the stored clock is read from the row
  # itself (`stored_server_clock/3`): a doc built from anything but this
  # row's state is refused by the guard, not stored.
  defp merge_crdt(
         %Note{} = existing,
         incoming_content,
         user,
         {note_id, opts},
         _vault_id,
         path,
         %Yex.Doc{} = doc
       ) do
    # Before the merge changes the doc.
    shown = CrdtBridge.project(doc, path)

    merge_into(existing, user, {note_id, path}, shown, fn ->
      CrdtBridge.merge_plaintext_into_doc(doc, incoming_content, opts)
    end)
  end

  # A genesis insert with the client's doc: stored as the client built it, no
  # diff (re-ingesting would add server ops for nothing). Its own lineage, so
  # a retried frame merges as a no-op instead of doubling (#846).
  defp merge_crdt(nil, _incoming, user, {note_id, _opts}, _vault_id, path, %Yex.Doc{} = doc) do
    with {:ok, state} <- Yex.encode_state_as_update(doc),
         do:
           crdt_merge_result(
             %{state: state, text: CrdtBridge.project(doc, path), doc: doc},
             user,
             note_id,
             path,
             0
           )
  end

  # A read-modify-write of a legacy row (no crdt_state) whose tail was empty
  # when the new text was derived. A tail that appears since (a room's client
  # seed plus keystrokes) is text the rebuild never saw, and diffing into it
  # would delete those keystrokes: refuse, so the caller reads again.
  defp merge_crdt(%Note{}, incoming_content, user, {note_id, opts}, vault_id, path, :empty_tail) do
    {:ok, doc} = CrdtBridge.doc_from_state(nil)

    case CrdtPersistence.replay_tail(doc, user, note_id, vault_id) do
      [] ->
        with {:ok, merged} <-
               CrdtBridge.merge_plaintext_into_doc(
                 doc,
                 incoming_content,
                 opts
               ),
             do: crdt_merge_result(merged, user, note_id, path, 0)

      [_ | _] ->
        {:error, :stale_tail}
    end
  end

  defp merge_crdt(existing, incoming_content, user, {note_id, opts}, vault_id, path, nil) do
    prior_state =
      case existing do
        %Note{} = note ->
          case Crypto.decrypt_crdt_state(note, user) do
            {:ok, state} -> state
            {:error, _} = err -> throw({:crdt_decrypt, err})
          end

        nil ->
          nil
      end

    # When the note has no snapshot (prior_state == nil), the three-way path
    # would build an empty snapshot_doc ancestor while replay_tail fills
    # tail_doc with the bind-time seed of the full text. The incoming REST diff
    # is then computed against the empty ancestor ("insert everything") and
    # applied onto the already-full tail — producing a full-body duplication
    # ("shared base + LIVEshared base + REST"). Concurrency preservation is lost
    # only in this legacy/pre-CRDT window, but that is strictly better than
    # duplicating the body.
    #
    # Two sub-cases share prior_state == nil:
    # - Brand-new insert (existing == nil): no tail rows can exist yet; skip
    #   replay entirely and call merge_plaintext/2 directly.
    # - Pre-CRDT update (existing is a %Note{} with nil crdt_state columns):
    #   tail rows MAY exist (bind/3 could have seeded the full text into the
    #   tail-log before any checkpoint ran). Replay the tail, then two-way-diff
    #   the incoming text against the tail-inclusive doc to avoid duplication.
    #
    # Only a write that loads a stored snapshot mints under the note's server
    # client id (`CrdtBridge.doc_from_state/2`); the nil-snapshot legs start
    # a lineage and take a random one.
    {merge_result, stored_clock} =
      cond do
        is_nil(prior_state) and is_nil(existing) ->
          # Brand-new insert: no note row, no tail rows can exist yet. Skip the
          # replay entirely and call merge_plaintext/2 directly (restores the
          # simple two-way path that predates tail-aware merging).
          {CrdtBridge.merge_plaintext(
             nil,
             incoming_content,
             opts
           ), 0}

        is_nil(prior_state) ->
          # Pre-CRDT note (existing %Note{} with nil crdt_state columns): tail
          # rows MAY exist (bind/3 seeds the full text into the tail-log before
          # any checkpoint). Replay the tail, then two-way-diff the incoming
          # text against the tail-inclusive doc to avoid full-body duplication.
          {:ok, doc} = CrdtBridge.doc_from_state(nil)
          _count = CrdtPersistence.replay_tail(doc, user, note_id, vault_id)

          {CrdtBridge.merge_plaintext_into_doc(
             doc,
             incoming_content,
             opts
           ), 0}

        true ->
          merge_against_snapshot(
            prior_state,
            incoming_content,
            user,
            {note_id, CrdtBridge.lineage(existing), opts},
            vault_id,
            path
          )
      end

    with {:ok, merged} <- merge_result,
         do: crdt_merge_result(merged, user, note_id, path, stored_clock)
  catch
    {:crdt_decrypt, err} -> err
  end

  # The merge against a stored snapshot, minted under the note's server id,
  # and the clock that snapshot holds for it (the persist guard's floor).
  defp merge_against_snapshot(
         prior_state,
         incoming_content,
         user,
         {note_id, lineage, opts},
         vault_id,
         path
       ) do
    case CrdtBridge.doc_from_state(prior_state, lineage) do
      {:ok, snapshot_doc} ->
        stored_clock = {lineage, CrdtBridge.server_clock(snapshot_doc, lineage)}
        # Before the merge changes the doc.
        shown = CrdtBridge.project(snapshot_doc, path)

        merged =
          merge_snapshot_doc(
            snapshot_doc,
            prior_state,
            incoming_content,
            user,
            {note_id, opts},
            vault_id,
            path
          )

        {with({:ok, merged} <- merged, do: {:ok, Map.put(merged, :shown, shown)}), stored_clock}

      {:error, _} = err ->
        {err, 0}
    end
  end

  defp merge_snapshot_doc(
         snapshot_doc,
         prior_state,
         incoming_content,
         user,
         {note_id, opts},
         vault_id,
         path
       ) do
    if CrdtBridge.blank?(snapshot_doc, path) do
      # #1087 sibling of bind/3's seed guard: the ancestor check is
      # projected-BODY-emptiness, not snapshot-absence. A genesis row
      # stores an EMPTY-doc snapshot — three-way against that ancestor
      # turns the incoming diff into insert-everything, which unions
      # with a bind-time tail seed into a DOUBLED body. An
      # empty-projecting ancestor takes the same tail-inclusive
      # two-way path as a nil snapshot (reusing the hydrated doc keeps
      # the empty snapshot's lineage continuity).
      _count = CrdtPersistence.replay_tail(snapshot_doc, user, note_id, vault_id)

      CrdtBridge.merge_plaintext_into_doc(
        snapshot_doc,
        incoming_content,
        opts
      )
    else
      # Two independent docs from the same snapshot:
      # - snapshot_doc: the shared ancestor; the incoming diff is applied
      #   here to capture the minimal Yjs operations that encode the
      #   incoming change.
      # - tail_doc: snapshot + replayed tail; the captured incoming
      #   operations are applied here so Yjs merges them convergently
      #   with the tail operations. It only folds and receives ops, so its
      #   random client id never enters the state.
      with {:ok, tail_doc} <- CrdtBridge.doc_from_state(prior_state) do
        # Fold in updates logged since the last checkpoint. Runs inside
        # the caller's with_tenant txn — no nested tenant context needed.
        updates =
          CrdtPersistence.replay_updates(
            tail_doc,
            user,
            note_id,
            CrdtPersistence.tail_rows(note_id, vault_id)
          )

        CrdtBridge.merge_plaintext_relative_to_snapshot(
          snapshot_doc,
          tail_doc,
          incoming_content,
          seen_opt(updates) ++ opts
        )
      end
    end
  end

  # Without a `base_hash` the server is not told which waiting edits the writer
  # saw, only what it sent: the edits that text holds are not merged beside it
  # again (#3478).
  defp seen_opt([]), do: []

  defp seen_opt(rows) do
    {updates, deltas} = Enum.unzip(rows)
    [seen: &Enum.take(updates, SeenEdits.count(&1, deltas, &2))]
  end

  # The server clock the row's stored snapshot holds: the persist guard's
  # floor for a write whose doc the caller built. Read from the snapshot's
  # state vector, not a doc built from it, paid only on the
  # read-modify-write leg.
  defp stored_server_clock(%Note{} = existing, user, lineage) do
    with {:ok, state} <- Crypto.decrypt_crdt_state(existing, user),
         do: CrdtBridge.state_server_clock(state, lineage)
  end

  # `merge` changes the doc of `existing`; the clock it may not go below is read
  # first. `shown`: the doc's text before the merge.
  defp merge_into(existing, user, {note_id, path}, shown, merge) do
    lineage = CrdtBridge.lineage(existing)

    with {:ok, stored_clock} <- stored_server_clock(existing, user, lineage),
         {:ok, merged} <- merge.(),
         do:
           merged
           |> Map.put(:shown, shown)
           |> crdt_merge_result(user, note_id, path, {lineage, stored_clock})
  end

  # Every server write's state is stored through here, after the guard
  # (`CrdtBridge.guard_server_clock/3`) checks it against `stored_clock`:
  # 0 for a leg that starts a lineage, else `{lineage, clock}` of the row
  # the write loaded (its generation picks the server id, `CrdtBridge.lineage/1`).
  defp crdt_merge_result(merged, user, note_id, path, 0),
    do: crdt_merge_result(merged, user, note_id, path, {note_id, 0})

  defp crdt_merge_result(
         %{state: new_state, text: merged_text, doc: doc} = merged,
         user,
         note_id,
         path,
         {lineage, stored_clock}
       ) do
    with :ok <- CrdtBridge.guard_server_clock(lineage, stored_clock, doc),
         {:ok, {ct, nonce}} <- Crypto.encrypt_crdt_state(new_state, user, note_id),
         {:ok, key} <- Crypto.dek_content_hash_key(user) do
      {title, tags} = Helpers.extract_title_and_tags(merged_text, path)

      {:ok,
       %{
         crdt_state_ciphertext: ct,
         crdt_state_nonce: nonce,
         merged_text: merged_text,
         # The text the merge started from (`drifted_body/4`).
         shown: Map.get(merged, :shown),
         # What a conversion writes over and nobody saw (`convert_doc/4`).
         unseen: Map.get(merged, :unseen),
         content_hash: Crypto.hmac_content_hash(key, merged_text),
         title: title,
         tags: tags
       }}
    end
  end

  @doc """
  Gets a note by path for a user. Returns {:ok, note} or {:error, :not_found}.

  The note carries its CURRENT text: `content`, `content_hash`, `title` and
  `tags` include edits still in the CRDT tail (see `current_note/3`), so a
  reader right after a user's keystroke sees them, and the hash it gets is
  the hash of exactly that text (a `base_hash` for a later write).
  """
  @spec get_note(map(), map(), String.t()) :: {:ok, Note.t()} | {:error, :not_found}
  def get_note(user, vault, path) do
    with {:ok, note, tail} <- get_note_with_tail(user, vault, path),
         do: {:ok, current_note(user, note, tail)}
  end

  # The row as the user sees it now. An empty tail means the row IS current
  # (the hot path: no extra work). A tail means edits the checkpoint has not
  # folded yet, so the body is resolved exactly as the sync change feed
  # resolves it (`resolve_one/4`, with its tolerances: an unreadable snapshot,
  # a partial tail replay or an empty projection over a body all serve the
  # row). The hash, title and tags are then derived from that body the way the
  # checkpoint derives them (`CrdtCheckpoint.do_markdown_checkpoint/7`), so a
  # checkpoint of identical text stores the hash this read returned. Unlike the
  # feed, whose `content_hash` stays the row's, a reader's hash must name the
  # text it was served: it comes back as write_note's `base_hash`.
  #
  # #2480: for a markdown note this is the ONE canonical view: GET,
  # get_notes, the base_hash check and a 409 body all go through it, so a
  # hash a reader is given is a base a write accepts until the note's text
  # moves (`confirm_stale/5` keeps a checkpoint of that text from refusing it).
  # A canvas projects its board through `CanvasCodec` (`CrdtBridge.project/2`);
  # any other non-markdown doc never projects to `content`.
  defp current_note(user, note, tail) do
    if stored_current?(note, tail) or not CrdtBridge.projectable?(note.path),
      do: note,
      else: rebuilt_note(user, note, tail)
  end

  # THE empty-tail rule, shared by `current_note/3` and `current_text/3`: with
  # no tail, a markdown row's stored body IS its doc's text. Every write that
  # changes the doc's text writes the body projected from it in the same
  # UPDATE (checkpoint, upsert); the one exception, the `BackfillCrdtState`
  # seed, writes the state only, and its body differs from the projection
  # only in line endings and frontmatter rendering.
  #
  # One exception: a canvas whose stored body is "" was never projected (the
  # pre-F4 structural checkpoint left every plugin canvas that way), so its
  # board is read from the doc until a checkpoint stores it. A projected
  # canvas, even an empty board, is never "".
  defp stored_current?(note, tail),
    do: tail == [] and CrdtBridge.projectable?(note.path) and not unprojected_canvas?(note)

  defp unprojected_canvas?(note),
    do: CrdtBridge.shape(note.path) == :canvas and note.content in [nil, ""]

  # A doc's text for a row whose stored body is `stored`. A canvas doc with
  # no board serves the stored body when that holds one, or text that is not a
  # canvas (`CrdtBridge` `:opaque`): its only copy (`BodyDrift.only_stored?/5`,
  # the rule of the checkpoint guard). Not when `state`, the
  # row's own, held the board: the user emptied it in the tail, and serving the
  # stored body would let a move or an edit bring the cards back. So does a
  # canvas renamed to a text type, whose doc never held the text.
  defp doc_text(doc, state, path, stored) do
    text = CrdtBridge.project(doc, path)

    if BodyDrift.only_stored?(doc, state, text, stored || "", CrdtBridge.shape(path)),
      do: stored,
      else: text
  end

  defp rebuilt_note(user, note, tail) do
    :telemetry.execute([:engram, :notes, :read_rebuild], %{count: 1}, %{})
    %Note{content: text} = resolve_one(user, note, note, tail)

    if text == note.content do
      note
    else
      hash = user |> content_hash(text) |> Crypto.unwrap_key!()
      {title, tags} = Helpers.extract_title_and_tags(text, note.path)
      %{note | content: text, content_hash: hash, title: title, tags: tags}
    end
  end

  # The note row (facade content) plus its tail rows, from the same statement
  # (see with_tail/1).
  defp get_note_with_tail(user, vault, path) do
    with {:ok, note, tail, _named?} <- read_located(user, vault, path),
         do: {:ok, note, tail}
  end

  # `get_note_with_tail/3` plus the lookup's moved-folder answer
  # (`Location.named?/2`), for a read-modify-write to hand its write
  # (`named?:` in the upsert opts), so the operation probes once.
  defp read_located(user, vault, path) do
    case Repo.with_tenant(user.id, fn -> read_with_tail(user, vault, path) end) do
      {:ok, {{%Note{} = note, tail}, named?}} ->
        {:ok, decrypt_at(note, user, path), tail, named?}

      {:ok, {:error, reason}} ->
        no_key_no_note!(reason)

      _ ->
        {:error, :not_found}
    end
  end

  # A by-path lookup that got no filter key: a user without one has no note.
  # A key that does not load is no answer, so it raises.
  defp no_key_no_note!(:no_dek), do: {:error, :not_found}
  defp no_key_no_note!(reason), do: raise(Crypto.DekUnavailableError, reason)

  # Inside the tenant transaction, so the lookup's moved-folder probe
  # (`Location.named?/2`) is one statement there.
  defp read_with_tail(user, vault, path) do
    named? = Location.named?(user.id, vault_id(vault))

    case note_by_path_query(user, vault, path, :raw, named?: named?) do
      {:ok, query} -> {query |> with_tail() |> Repo.one() |> tail_result(), named?}
      error -> error
    end
  end

  # Selects the note row together with its tail (`crdt_update_log`, oldest
  # first) in ONE statement, so both come from one snapshot. Read in two, a
  # checkpoint committing in between (it rewrites crdt_state AND prunes the
  # rows it folded) gives the old snapshot with no tail: edits vanish. Three
  # array subqueries, aligned by the same total order.
  defp with_tail(query), do: NoteBody.select_map(query, NoteBody.note_fields(), tail_columns())

  defp batch_tail_columns, do: Map.merge(tail_columns(), tail_state_columns())

  # The three tail arrays as `select_map` extras (keys `@tail_keys`).
  @tail_keys [:tail_ids__, :tail_cts__, :tail_nonces__]
  defp tail_columns do
    %{
      tail_ids__:
        dynamic(
          [n],
          fragment(
            "ARRAY(SELECT l.id FROM crdt_update_log l WHERE l.note_id = ? AND l.vault_id = ? ORDER BY l.inserted_at, l.id)",
            n.id,
            n.vault_id
          )
        ),
      tail_cts__:
        dynamic(
          [n],
          fragment(
            "ARRAY(SELECT l.update_ciphertext FROM crdt_update_log l WHERE l.note_id = ? AND l.vault_id = ? ORDER BY l.inserted_at, l.id)",
            n.id,
            n.vault_id
          )
        ),
      tail_nonces__:
        dynamic(
          [n],
          fragment(
            "ARRAY(SELECT l.update_nonce FROM crdt_update_log l WHERE l.note_id = ? AND l.vault_id = ? ORDER BY l.inserted_at, l.id)",
            n.id,
            n.vault_id
          )
        )
    }
  end

  # For the batch read, whose rows carry no CRDT state: the state a rebuild
  # replays the tail on, selected only for a row that HAS a tail (else NULL).
  @tail_state_keys [:tail_state_ct__, :tail_state_nonce__]
  defp tail_state_columns do
    state = NoteBody.fields([:crdt_state_ciphertext, :crdt_state_nonce])

    for {field, key} <- [
          crdt_state_ciphertext: :tail_state_ct__,
          crdt_state_nonce: :tail_state_nonce__
        ],
        into: %{} do
      {key,
       dynamic(
         [n],
         fragment(
           "CASE WHEN EXISTS (SELECT 1 FROM crdt_update_log l WHERE l.note_id = ? AND l.vault_id = ?) THEN ? END",
           n.id,
           n.vault_id,
           ^state[field]
         )
       )}
    end
  end

  # A batch `{note, extras}` row as `{note, tail}`, the note carrying the CRDT
  # state its tail replays on.
  # The state rides along for a note with a tail; a state the read already
  # selected (the B2 body read, `BodyRead.fields/1`) is kept otherwise.
  defp batch_row({note, %{tail_state_ct__: ct, tail_state_nonce__: nonce} = extras}) do
    note =
      if ct || is_nil(note.crdt_state_ciphertext),
        do: %{note | crdt_state_ciphertext: ct, crdt_state_nonce: nonce},
        else: note

    {note, tail_rows(extras)}
  end

  defp tail_result(nil), do: nil

  defp tail_result(row) do
    {note, extras} = NoteBody.to_note(row, @tail_keys)
    {note, tail_rows(extras)}
  end

  defp tail_rows(%{tail_ids__: ids, tail_cts__: cts, tail_nonces__: nonces}) do
    [ids, cts, nonces]
    |> Enum.zip()
    |> Enum.map(fn {id, ct, nonce} ->
      %{id: Ecto.UUID.load!(id), update_ciphertext: ct, update_nonce: nonce}
    end)
  end

  @doc """
  Read-modify-write of the note at `path`: `rebuild` gets its current text from
  the authority (`authoritative_doc/2`, #1159) and returns the new text, `{text,
  meta}`, or `{:error, reason}` to refuse (nothing is written). Returns
  `{result, meta}`, where `result` is `upsert_note/4`'s result,
  `{:error, :not_found}`, `{:error, {:authority, reason}}` or the refusal.

  Optimistic first: the read takes no lock, and the rebuild (a section parse
  can take seconds), merge and encryption run unlocked. The write then re-reads
  the row locked and writes only if it has not moved. If it moved, the read and
  rebuild run again on the row locked by `get_note_for_update/3`, so a
  concurrent writer of this note is never overwritten and never retried
  against.

  Called outside a transaction, the optimistic attempt holds no pool
  connection while it rebuilds (each read and the write are their own short
  transactions), and only a lost race or a miss opens the locked one.
  `rebuild` is memoized on its input: when the locked re-read finds the text
  the optimistic attempt already rebuilt (the row moved, its text did not),
  the result is reused instead of re-parsing under the vault lock. So
  `rebuild` must be a pure function of the text.

  The locked path itself still computes under the vault and note locks: every
  note writer takes the vault lock BEFORE the note row (`get_note_for_update/3`),
  so locking the note alone, computing, and bumping the seq last would
  deadlock against them (40P01).

  A missing note returns `{:error, :not_found}` with the vault lock held until
  the caller's transaction ends, so a caller that creates the note in the same
  transaction cannot race another creator. Outside a transaction there is no
  such hold: open one first if you create on a miss.

  `opts` are `upsert_note/4`'s; `mtime:` defaults to the note's own.
  `base_hash:` (the `content_hash` the caller read) refuses the write with
  `{:error, :stale_base}` unless it still names the current text (the
  authority, or what `get_note/3` serves when that is the row), or the
  rebuild leaves the text as it is (a retry that already landed).
  """
  @spec rmw_note(map(), map(), String.t(), (String.t() -> term()), keyword()) ::
          {term(), term()}
  def rmw_note(user, vault, path, rebuild, opts) do
    key = {:rmw_rebuild, make_ref()}
    rebuild = memo_rebuild(rebuild, key)
    # `rebuilt:` (rmw_prepare/4's result, computed before the caller opened
    # its transaction) seeds the memo, so an unchanged note is not re-parsed.
    # Its note and tail are the optimistic snapshot, so the note is read once.
    {rebuilt, opts} = Keyword.pop(opts, :rebuilt)

    snapshot =
      rebuilt &&
        {:ok, rebuilt.note, {:replayed, rebuilt.tail, rebuilt.authority}, rebuilt.named?}

    if rebuilt, do: Process.put(key, {rebuilt.text, rebuilt.result})

    try do
      if Repo.in_transaction?() do
        Repo.with_tenant!(user.id, fn ->
          rmw_optimistic(user, vault, path, rebuild, opts, snapshot)
        end)
      else
        case rmw_optimistic(user, vault, path, rebuild, opts, snapshot) do
          :locked ->
            Repo.with_tenant!(user.id, fn -> rmw_locked(user, vault, path, rebuild, opts) end)

          done ->
            done
        end
      end
    after
      Process.delete(key)
    end
  end

  @doc """
  Runs `rebuild` on the note's current authority text, for a caller about to
  call `rmw_note/5` inside a transaction: `{:ok, prepared}` to pass as
  `rebuilt:` (the note and tail it read become rmw_note's optimistic snapshot), or `:none` (no note, or its authority is unreadable; the rmw
  then reads and rebuilds itself). Call it OUTSIDE any transaction, so a slow
  rebuild (a section parse) holds no connection and no lock.
  """
  @spec rmw_prepare(map(), map(), String.t(), (String.t() -> term())) :: {:ok, map()} | :none
  def rmw_prepare(user, vault, path, rebuild) do
    with {:ok, note, tail, named?} <- read_located(user, vault, path),
         {:ok, current, _doc} = authority <- authority(user, note, tail) do
      # The replayed doc rides along, so the transaction does not decrypt and
      # replay the same snapshot again (rebuild/1 never mutates it).
      {:ok,
       %{
         note: note,
         tail: tail,
         authority: authority,
         text: current,
         result: rebuild.(current),
         named?: named?
       }}
    else
      _ -> :none
    end
  end

  # Inside a transaction a lost race or a miss continues locked in it.
  # Outside one a lost race returns :locked for the caller to open one, and a
  # miss is answered as is: no lock would outlive the call anyway, so a
  # caller that creates on a miss opens its own transaction (REST append).
  # The read's moved-folder answer goes to the write (`named?:`): an
  # uncascaded move between them leaves the read row's stored path as it
  # was, so the write's lookup by that answer still finds the row it locks.
  # A lost race re-reads under the lock (`rmw_locked/5`), which probes anew.
  defp rmw_optimistic(user, vault, path, rebuild, opts, snapshot) do
    with {:ok, note, tail, named?} <- snapshot || read_located(user, vault, path),
         expected = [expected_note: note, named?: named?] ++ opts,
         {{:error, stale}, _} when stale in [:stale_note, :stale_tail] <-
           rmw_attempt(user, vault, path, {note, tail}, rebuild, expected) do
      locked_or_return(user, vault, path, rebuild, opts)
    else
      {:error, :not_found} = missing ->
        if Repo.in_transaction?(),
          do: rmw_locked(user, vault, path, rebuild, opts),
          else: {missing, nil}

      done ->
        done
    end
  end

  defp locked_or_return(user, vault, path, rebuild, opts) do
    if Repo.in_transaction?(), do: rmw_locked(user, vault, path, rebuild, opts), else: :locked
  end

  # rmw_prepare/4 already replayed this snapshot; :read reads the tail now.
  defp attempt_authority(_user, _note, {:replayed, _tail, authority}, _rows), do: authority
  defp attempt_authority(user, note, _tail, rows), do: authority(user, note, rows)

  defp attempt_tail(note, :read), do: CrdtPersistence.tail_rows(note.id, note.vault_id)
  defp attempt_tail(_note, {:replayed, tail, _authority}), do: tail
  defp attempt_tail(_note, tail), do: tail

  # #2480: compare-and-swap through `base_check/4`, outside the memoized
  # rebuild, so a `rebuilt:` seed cannot skip it. The rebuild runs over the
  # text the base names, the canonical view. A snapshot-relative merge
  # (`base_check/4`'s distrusted case) replays the tail itself and needs the
  # tenant, so an optimistic attempt (which prepares the merge outside the
  # request transaction) hands over to the locked one. A rebuild that
  # changes nothing is the caller's own retry, as in `stale_base?/3`.
  defp fenced(_user, _note, _rows, {:ok, current, _doc} = authority, rebuild, nil, _opts),
    do: {rebuild.(current), projection(authority)}

  defp fenced(user, note, rows, authority, rebuild, base_hash, opts) do
    if CrdtBridge.projectable?(note.path),
      do: fenced_markdown(user, note, rows, authority, rebuild, base_hash, opts),
      else: fenced_text(user, authority, rebuild, base_hash)
  end

  defp fenced_markdown(user, note, rows, {:ok, current, _doc} = authority, rebuild, base, opts) do
    case base_check(user, note, rows, base, authority) do
      {:match, view, []} ->
        if Keyword.has_key?(opts, :expected_note),
          do: :locked,
          else: {rebuild.(view.content), [current_text: view.content]}

      {:match, view, merge} ->
        {rebuild.(view.content), [current_text: view.content] ++ merge}

      {:stale, _view} ->
        {unchanged_or_stale(rebuild.(current), current), projection(authority)}
    end
  end

  # Not markdown: the pre-#2480 check against the text the rebuild runs on
  # (#2497 tracks bringing these paths under the canonical view).
  defp fenced_text(user, {:ok, current, _doc} = authority, rebuild, base_hash) do
    if content_hash(user, current) == {:ok, base_hash},
      do: {rebuild.(current), projection(authority)},
      else: {unchanged_or_stale(rebuild.(current), current), projection(authority)}
  end

  # No doc means a legacy row whose tail was empty at this read.
  defp projection({:ok, current, doc}), do: [merge_doc: doc || :empty_tail, current_text: current]

  defp unchanged_or_stale(rebuilt, current) do
    case rebuild_result(rebuilt) do
      {:ok, ^current, _meta} -> rebuilt
      _ -> {:error, :stale_base}
    end
  end

  defp memo_rebuild(rebuild, key) do
    fn current ->
      case Process.get(key) do
        {^current, result} ->
          result

        _ ->
          result = rebuild.(current)
          Process.put(key, {current, result})
          result
      end
    end
  end

  defp rmw_locked(user, vault, path, rebuild, opts) do
    named? = Location.named?(user.id, vault.id)

    case get_note_for_update(user, vault, path, named?) do
      {:ok, note} ->
        locked = [locked_note: note, named?: named?] ++ opts

        # The row lock does not block tail appends, so a legacy row's tail can
        # still appear after this read. Read once more: it replays now, and
        # nothing can prune it while we hold the row.
        # The tail is read in its own statement here: nothing can prune it
        # while we hold the row.
        case rmw_attempt(user, vault, path, {note, :read}, rebuild, locked) do
          {{:error, :stale_tail}, _} ->
            rmw_attempt(user, vault, path, {note, :read}, rebuild, locked)

          done ->
            done
        end

      {:error, :not_found} = missing ->
        {missing, nil}
    end
  end

  defp rmw_attempt(user, vault, path, {note, tail}, rebuild, opts) do
    {base_hash, opts} = Keyword.pop(opts, :base_hash)
    rows = attempt_tail(note, tail)

    with {:ok, _current, _doc} = authority <- attempt_authority(user, note, tail, rows),
         {rebuilt, merge} <- fenced(user, note, rows, authority, rebuild, base_hash, opts) do
      rmw_write(user, vault, path, note, rebuilt, opts ++ merge)
    else
      :locked ->
        {{:error, :stale_note}, nil}

      {:error, reason} ->
        {{:error, {:authority, reason}}, nil}
    end
  end

  defp rmw_write(user, vault, path, note, rebuilt, opts) do
    case rebuild_result(rebuilt) do
      {:ok, content, meta} ->
        {mtime, opts} = Keyword.pop(opts, :mtime)
        attrs = %{"path" => path, "content" => content, "mtime" => mtime || FileTime.mtime(note)}
        {upsert_note(user, vault, attrs, opts), meta}

      {:error, _} = refused ->
        {refused, nil}
    end
  end

  defp rebuild_result(content) when is_binary(content), do: {:ok, content, nil}
  defp rebuild_result({content, meta}) when is_binary(content), do: {:ok, content, meta}
  defp rebuild_result({:error, _} = refused), do: refused

  @doc """
  `get_note/3` for a read-modify-write: the row comes back locked `FOR NO KEY
  UPDATE` inside the caller's tenant transaction, so concurrent writers of this note
  serialize behind it until that transaction commits. Raises outside one.

  The vault row is locked first, in the same statement. Every other note writer
  takes the vault's seq lock (`Vaults.next_seq!/2`) BEFORE it updates the note
  row, so taking the note first would deadlock against them. Pass the result to
  `upsert_note/4` as `locked_note:`. `named?`: the moved-folder answer
  (`Engram.Notes.Location.named?/2`) the caller already read in this
  transaction; nil probes here.
  """
  @spec get_note_for_update(map(), map(), String.t(), boolean() | nil) ::
          {:ok, Note.t()} | {:error, :not_found}
  def get_note_for_update(user, vault, path, named? \\ nil) do
    unless Repo.in_transaction?() and Process.get(:engram_tenant) == user.id,
      do:
        raise(
          ArgumentError,
          "get_note_for_update/3 must run inside the user's tenant transaction"
        )

    with {:ok, query} <- note_by_path_query(user, vault, path, :all, named?: named?),
         locked = lock_for_write(query, vault.id),
         # A miss is read again once. The statement's snapshot predates its
         # wait on the vault lock, so a note another writer created while we
         # waited is invisible to it. A fresh statement, with the vault lock
         # now held, sees it, and nobody else can create the path after that.
         %Note{} = note <- one_or_reread(locked) do
      {:ok, decrypt_or_raise!(note, user)}
    else
      nil -> {:error, :not_found}
      {:error, reason} -> no_key_no_note!(reason)
    end
  end

  defp one_or_reread(query) do
    case one_locked(query) do
      nil -> one_locked(query)
      %Note{} = note -> note
    end
  end

  @doc """
  Note metadata by path, WITHOUT decrypting content/title/tags. For callers
  that only need plain columns (`id`, `user_id`, `vault_id`,
  `dense_indexed_hash`) — `get_note/3`'s `decrypt_or_raise!/2` would decrypt
  fields nobody here reads, and raise on a note whose ciphertext is corrupt
  for a caller that never needed the plaintext.

  Resolution (`find_note_by_path/3` → `scoped_live/2`) is still the same
  `user_id AND vault_id` app-level filter `get_note/3` uses, not just RLS.
  """
  @spec get_note_metadata(map(), map(), String.t()) :: {:ok, Note.t()} | {:error, :not_found}
  def get_note_metadata(user, vault, path) do
    case find_note_by_path(user, vault, path, @note_core_fields) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, note} -> {:ok, note}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Current text of `note` from the authority, for callers that must
  read-modify-write it.

  `notes.content` is the REST/search **façade**. Since the server stopped
  authoring content (#1141) it is materialized from the CRDT doc at checkpoint,
  so between a doc write and its checkpoint the column lags. Reading it and
  writing back a derived full-content string is therefore data loss: the merge
  in `upsert_note/4` faithfully applies the diff it is given, and a diff
  computed from a blank base deletes the body (#1159).

  Resolution mirrors `ensure_projection_safe/2` in `Notes.CrdtCheckpoint`, so
  the two agree on which side is authoritative:

    * no `crdt_state` — nothing has been written through the doc, so the façade
      IS the authority (legacy/pre-CRDT rows).
    * `crdt_state` present — the doc is the authority, including when it
      projects empty. A genuine "user deleted all the text" persists deletion
      ops, so an empty projection there is real and must not be second-guessed.

  Tail replay is included for the same reason `maybe_merge_crdt/4` does it:
  ops committed since the last checkpoint are part of the current text.

  Called per debounced extraction by the link-extraction worker
  (`Engram.Workers.ExtractNoteLinks`). Plain reads use `get_note/3` /
  `get_note_by_id/3`, which already serve this text (they rebuild only when
  the tail is non-empty, from the row and tail read in one statement), so they
  need no second read through here.
  """
  @spec authoritative_content(map(), Note.t()) :: {:ok, String.t()} | {:error, term()}
  def authoritative_content(user, %Note{} = note) do
    with {:ok, text, _doc} <- authoritative_doc(user, note), do: {:ok, text}
  end

  @doc """
  `authoritative_content/2` for a DECRYPTED note whose tail rows were read in
  the same statement as the row (`fetch_note_with_tail_for_worker/2`), so the
  row is not read a second time.
  """
  @spec authoritative_content(map(), Note.t(), [map()]) :: {:ok, String.t()} | {:error, term()}
  def authoritative_content(user, %Note{} = note, tail) when is_list(tail) do
    with {:ok, text, _doc} <- authority(user, note, tail), do: {:ok, text}
  end

  @doc """
  The current text of a RAW (undecrypted) row whose tail rows were read in the
  same statement (`fetch_note_with_tail_for_worker/2`), decrypting ONE copy of
  it: the same text `authoritative_content/3` gives.

    * A tail and a CRDT state: the doc (state + tail). The body is not
      decrypted, except a canvas's (`with_canvas_body/2`).
    * An empty tail on a markdown row: the stored body (`stored_current?/2`,
      the rule `get_note/3` serves). The state is not decrypted or rebuilt.
    * Anything else (no state, a canvas): decrypted, then resolved through
      the authority. A row with no state always has its body decrypted, so
      its text is never read as "".
  """
  @spec current_text(map(), Note.t(), [map()]) :: {:ok, String.t()} | {:error, term()}
  def current_text(user, %Note{crdt_state_ciphertext: state} = note, [_ | _] = tail)
      when is_binary(state) do
    with {:ok, note} <- with_canvas_body(user, note),
         {:ok, text, _doc} <- authority(user, note, tail),
         do: {:ok, text}
  end

  def current_text(user, %Note{} = note, tail) when is_list(tail) do
    with {:ok, decrypted} <- Crypto.maybe_decrypt_note_fields(note, user) do
      if stored_current?(%{decrypted | path: type_path(user, decrypted)}, tail),
        do: {:ok, decrypted.content || ""},
        else: authoritative_content(user, decrypted, tail)
    end
  end

  # A canvas doc with no board is read against the stored body (`doc_text/4`),
  # which on a raw row is still encrypted: read as empty, it made the board
  # blank and every link went. Markdown keeps the body undecrypted.
  defp with_canvas_body(user, note) do
    path = type_path(user, note)

    if path && CrdtBridge.shape(path) == :canvas,
      do: Crypto.maybe_decrypt_note_fields(note, user),
      else: {:ok, note}
  end

  @doc """
  `authoritative_content/2` plus the tail-replayed doc it projected (nil for a
  row with no `crdt_state`). A read-modify-write on a row it holds locked passes
  the doc to `upsert_note/4` as `merge_doc:`, so the write merges into the doc
  the new text was derived from instead of replaying the tail a second time.
  The doc is consumed by that merge; use it once.
  """
  @spec authoritative_doc(map(), Note.t()) ::
          {:ok, String.t(), Yex.Doc.t() | nil} | {:error, term()}
  def authoritative_doc(user, %Note{} = note) do
    # The caller's row may predate a checkpoint, so read the snapshot again,
    # with the tail, in one statement (with_tail/1).
    query = from(n in Note, where: n.id == ^note.id, where: ^checked_in_vault(note.vault_id))

    case Repo.with_tenant(user.id, fn -> query |> with_tail() |> Repo.one() |> tail_result() end) do
      {:ok, {%Note{} = fresh, tail}} -> authority(user, decrypt_or_raise!(fresh, user), tail)
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  # The authoritative text and doc of `note` given its tail rows, which must
  # come from the same statement as `note` (or be read while it is locked).
  # The doc is a read-modify-write's `merge_doc:`, so it mints under the
  # note's server id (`CrdtBridge.doc_from_state/2`).
  # The one read of a note's text from its doc. The doc's shape comes from the
  # note's type, so a row with no stored path (a worker's raw row) gives it
  # here: read as markdown, a canvas projects as "" (Engram#3195).
  defp authority(user, note, tail) do
    case type_path(user, note) do
      nil -> {:error, :unknown_note_type}
      path -> authority_of(user, %{note | path: path}, tail)
    end
  end

  @doc """
  What gives a note's type (`CrdtBridge.shape/1`), nil when nothing does: its
  path, the stored one decrypted on a raw row (a row may have one and no name
  yet), else its name (`Name.type_path/2`). Not where the note is shown.
  """
  @spec type_path(map(), Note.t()) :: String.t() | nil
  def type_path(_user, %Note{path: path}) when is_binary(path), do: path

  def type_path(user, %Note{path_ciphertext: ct} = note) when is_binary(ct) do
    case Crypto.maybe_decrypt_note_meta(note, user) do
      {:ok, %{path: path}} -> path
      {:error, _} -> nil
    end
  end

  def type_path(user, %Note{} = note) do
    case Crypto.get_dek(user) do
      {:ok, dek} -> Name.type_path(note, dek)
      _ -> nil
    end
  end

  defp authority_of(user, note, tail) do
    case Crypto.decrypt_crdt_state(note, user) do
      {:ok, nil} ->
        legacy_authority(user, note, tail)

      {:ok, state} ->
        with {:ok, doc} <- CrdtBridge.doc_from_state(state, CrdtBridge.lineage(note)) do
          _replayed = CrdtPersistence.apply_tail_rows(doc, user, note.id, tail)
          {:ok, doc_text(doc, state, note.path, note.content), doc}
        end

      {:error, _} = err ->
        err
    end
  end

  # A row with no crdt_state: the facade is the text unless tail rows exist
  # (bind seeds the full text into the tail before the first checkpoint). Then
  # the tail IS the newer text, exactly as maybe_merge_crdt's nil-snapshot
  # branch replays it, and the doc goes back so the merge diffs into it.
  defp legacy_authority(user, note, tail) do
    {:ok, doc} = CrdtBridge.doc_from_state(nil)

    if CrdtPersistence.apply_tail_rows(doc, user, note.id, tail) == [],
      do: {:ok, note.content || "", nil},
      else: {:ok, doc_text(doc, nil, note.path, note.content), doc}
  end

  @doc """
  Gets a note by its primary key id, scoped to the given user + vault.

  Returns `{:ok, note}` when found and owned by the caller, `{:error, :not_found}`
  otherwise (including cross-tenant lookups and soft-deleted rows). Mirrors the
  decrypt-on-read shape of `get_note/3` but keys by `notes.id` instead of
  `path_hmac` — used by URL-by-id endpoints where the client holds a stable id.

  RLS scopes the SELECT to the caller's tenant; the explicit
  `user_id`/`vault_id` predicate is belt-and-suspenders.
  """
  @spec get_note_by_id(map(), map(), String.t()) :: {:ok, Note.t()} | {:error, :not_found}
  def get_note_by_id(user, vault, id) when is_binary(id) do
    fetch_note_by_id(user, vault, id, :current)
  end

  @doc """
  `get_note_by_id/3` as STORED: `content`/`content_hash` are the facade the
  last checkpoint wrote, without the tail. For CRDT internals that fold the
  snapshot and tail themselves, or compare against what was written to the
  row; a user-facing read wants `get_note_by_id/3`.
  """
  @spec get_note_row_by_id(map(), map(), String.t()) :: {:ok, Note.t()} | {:error, :not_found}
  def get_note_row_by_id(user, vault, id) when is_binary(id) do
    fetch_note_by_id(user, vault, id, :all)
  end

  @doc """
  `get_note_row_by_id/3` without the content body or its decrypt: metadata plus
  the encrypted CRDT state, for callers that rebuild the doc and never read
  `content` (`CrdtTransport`'s read path).
  """
  @spec get_note_crdt_row_by_id(map(), map(), String.t()) ::
          {:ok, Note.t()} | {:error, :not_found}
  def get_note_crdt_row_by_id(user, vault, id) when is_binary(id) do
    fetch_note_by_id(user, vault, id, :crdt)
  end

  @doc """
  Bulk metadata-only variant of `get_note_by_id/3`: every live note among
  `ids`, in ONE tenant transaction, without the content column or its decrypt.

  Returns `{:ok, %{id => note}}` keyed by the id as the caller passed it. An id
  that is not a UUID, names a soft-deleted row, a folder marker or another
  vault's note is simply absent from the map, the same set `get_note_by_id/3`
  answers `:not_found` for.
  """
  @spec get_note_meta_by_ids(map(), map(), [String.t()]) ::
          {:ok, %{String.t() => Note.t()}} | {:error, term()}
  def get_note_meta_by_ids(user, vault, ids) when is_list(ids) do
    by_uuid = uuids_by_cast(ids)

    with {:ok, user} <- Crypto.ensure_user_dek(user) do
      rows =
        if map_size(by_uuid) == 0 do
          []
        else
          # Each id by primary key (`IdWindows.by_id/2`): as `id = ANY(ids)`
          # beside the vault filter the planner walked the whole vault on a
          # vault-leading index once the list held more than a few ids.
          query =
            from(n in scoped_live(user, vault),
              where: n.kind == "note",
              select:
                {struct(n, @note_meta_fields), WalkSql.named_probe(type(^vault.id, Ecto.UUID))}
            )
            |> IdWindows.by_id(Map.keys(by_uuid))

          Repo.with_tenant!(user.id, fn -> Repo.all(query) end)
        end

      {rows, moved} = Enum.unzip(rows)

      # Where each note is (`Location.put_paths/3`): the index projection
      # compares these paths to the index room's, and a note under a folder
      # moved without a cascade (S5) keeps its old stored path.
      {:ok,
       rows
       |> decrypt_or_raise!(user)
       |> then(&if(Enum.any?(moved), do: Location.put_paths(user, &1), else: &1))
       |> Map.new(&{Map.fetch!(by_uuid, &1.id), &1})}
    end
  end

  @doc """
  Which of `ids` name a note of `user` in a vault OTHER than `vault_id`, live
  or tombstoned. `ProjectVaultIndex` uses it to tell an index entry that leaked
  in from another vault apart from a create that never arrived. One by-id read.
  Another user's ids never match: the read is tenant-scoped (RLS plus the
  user predicate), so this cannot confirm that someone else's id exists.
  """
  @spec ids_in_other_vaults(map(), String.t(), [String.t()]) :: MapSet.t(String.t())
  def ids_in_other_vaults(_user, _vault_id, []), do: MapSet.new()

  def ids_in_other_vaults(user, vault_id, ids) when is_list(ids) do
    by_uuid = uuids_by_cast(ids)

    if map_size(by_uuid) == 0 do
      MapSet.new()
    else
      query =
        from(n in Note,
          where: n.user_id == ^user.id and n.vault_id != ^vault_id and n.kind == "note",
          select: n.id
        )
        |> IdWindows.by_id(Map.keys(by_uuid))

      Repo.with_tenant!(user.id, fn -> Repo.all(query) end)
      |> MapSet.new(&Map.fetch!(by_uuid, &1))
    end
  end

  # Cast up front: one non-UUID id would raise a CastError for the whole query.
  # Keyed by the cast UUID, valued by the caller's spelling of the id.
  defp uuids_by_cast(ids),
    do: for(id <- ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], into: %{}, do: {uuid, id})

  @doc """
  Worker-side note fetch from a job's args map. Picks the tenant-scoped path
  when the job carries a `user_id`, and the legacy unscoped one when it does
  not.

  Use this from `perform/1` rather than calling either arity directly — it is
  the single place that knows how to bridge jobs enqueued before `user_id`
  was added to the args.
  """
  @spec fetch_note_for_worker_job(map()) :: {:ok, Note.t()} | {:discard, String.t()}
  def fetch_note_for_worker_job(%{"note_id" => note_id} = args) do
    case Map.get(args, "user_id") do
      user_id when is_binary(user_id) ->
        fetch_note_for_worker(note_id, user_id)

      nil ->
        # Job predates the args change. The read this falls back to is filtered
        # under an RLS-enforcing role, so the note WILL discard — see the
        # legacy bridge's own docs. Counted and logged because that discard is
        # otherwise indistinguishable from a deleted note, which would make a
        # one-deploy mass drop invisible.
        :telemetry.execute(
          [:engram, :notes, :worker_fetch_legacy_args],
          %{count: 1},
          %{note_id: note_id}
        )

        Logger.warning(
          "worker note fetch has no tenant in job args; note #{note_id} will " <>
            "discard while RLS is enforced",
          Metadata.with_category(:warning, :search, note_id: note_id)
        )

        fetch_note_for_worker(note_id)

      other ->
        # Present but unusable. Deliberately NOT folded into the nil branch: a
        # malformed tenant is a bug at the enqueue site, not an old job, and
        # routing it to the legacy path would silently discard the note while
        # looking identical to a pre-change enqueue.
        raise ArgumentError,
              "job args carry a non-binary user_id (#{inspect(other)}) for note #{note_id}"
    end
  end

  @doc """
  Worker-side note fetch, tenant-scoped. Maps the two dead-end states to an
  Oban `{:discard, reason}` — a vanished or soft-deleted note is permanently
  un-processable, so retrying would only burn attempts.

  `notes` carries FORCE ROW LEVEL SECURITY, so this read needs a tenant. The
  worker cannot discover one from the note itself (that is the row it cannot
  read), which is why `user_id` travels in the job args instead: the enqueuer
  always knows it, because it just wrote the note.

  Observed on staging the moment the app pool dropped to `engram_app`: the
  unscoped read below returned nil for notes that plainly exist, and
  `EmbedNote` and `ExtractNoteLinks` both discarded with
  "note not found" before reaching any of their own logic.
  """
  @spec fetch_note_for_worker(String.t(), String.t()) :: {:ok, Note.t()} | {:discard, String.t()}
  def fetch_note_for_worker(note_id, user_id) when is_binary(user_id) do
    result = Repo.with_tenant!(user_id, fn -> Repo.one(worker_note_query(note_id)) end)
    classify_worker_note(note_id, result)
  end

  # No CRDT state (unless the B2 body read needs it): see
  # @note_fields_without_crdt.
  defp worker_note_query(note_id),
    do: Note |> where([n], n.id == ^note_id) |> NoteBody.select_note(note_fields_without_crdt())

  @doc """
  `fetch_note_for_worker/2` for many notes of one user: the live ones
  (kind note, not trashed) with their content, still encrypted. Joins the
  caller's tenant transaction (the kwsearch bulk read holds the note locks).
  """
  @spec live_notes_for_worker([String.t()], String.t()) :: [Note.t()]
  def live_notes_for_worker(note_ids, user_id) when is_binary(user_id) do
    Repo.with_tenant!(user_id, fn ->
      Note
      |> where([n], n.id in ^note_ids and n.kind == "note" and is_nil(n.deleted_at))
      |> NoteBody.select_note(note_fields_without_crdt())
      |> Repo.all()
    end)
  end

  @doc """
  `fetch_note_for_worker/2` plus the note's tail rows, from one statement (for
  `authoritative_content/3`).
  """
  @spec fetch_note_with_tail_for_worker(String.t(), String.t()) ::
          {:ok, Note.t(), [map()]} | {:discard, String.t()}
  def fetch_note_with_tail_for_worker(note_id, user_id) do
    with {:error, missing} <- fetch_note_with_tail(note_id, user_id),
         do: discard(note_id, missing)
  end

  @doc """
  `fetch_note_with_tail_for_worker/2`, with why there is no live note:
  `:trashed`, or `:not_found` (hard-deleted, not committed yet, or another
  tenant's).
  """
  @spec fetch_note_with_tail(String.t(), String.t()) ::
          {:ok, Note.t(), [map()]} | {:error, :trashed | :not_found}
  def fetch_note_with_tail(note_id, user_id) when is_binary(user_id) do
    query = from(n in Note, where: n.id == ^note_id)

    row =
      Repo.with_tenant!(user_id, fn -> query |> with_tail() |> Repo.one() |> tail_result() end)

    case row do
      {%Note{deleted_at: nil} = note, tail} -> {:ok, note, tail}
      {%Note{}, _tail} -> {:error, :trashed}
      nil -> {:error, :not_found}
    end
  end

  @doc """
  LEGACY BRIDGE — unscoped worker fetch, for jobs enqueued before `user_id`
  was part of the args.

  Returns nil (hence `{:discard, ...}`) under any role without BYPASSRLS, so
  under the `engram_app` pool it DISCARDS every job enqueued before the args
  change. That is deliberate and unavoidable — there is no tenant to recover,
  and a snooze would never heal — but it is real, bounded loss: those notes
  end with 0 chunks, 0 links and a NULL `embed_hash`, and the discard reason
  is byte-identical to that of a genuinely deleted note.

  So the branch that reaches this is logged and counted in
  `fetch_note_for_worker_job/1`, making the affected population observable for
  the one deploy cycle it spans (the `unique` windows here are minutes) rather
  than an invisible mass drop.

  Remove once no in-flight job predates the args change.
  """
  @spec fetch_note_for_worker(String.t()) :: {:ok, Note.t()} | {:discard, String.t()}
  def fetch_note_for_worker(note_id) do
    note = Repo.cross_tenant(fn -> Repo.one(worker_note_query(note_id)) end)
    classify_worker_note(note_id, note)
  end

  defp discard(note_id, :not_found), do: {:discard, "note #{note_id} not found"}
  defp discard(note_id, :trashed), do: {:discard, "note #{note_id} is soft-deleted"}

  defp classify_worker_note(note_id, nil), do: discard(note_id, :not_found)

  defp classify_worker_note(note_id, %Note{deleted_at: deleted_at}) when deleted_at != nil,
    do: discard(note_id, :trashed)

  defp classify_worker_note(_note_id, %Note{} = note), do: {:ok, note}

  @doc """
  True when a live note with `note_id` exists in `vault_id` for `user`.

  Ownership check for the CRDT channel: doc_id is now the note_id, so the
  channel validates the id belongs to the vault (no decrypt, no path_hmac).
  Tenant-scoped via `Repo.with_tenant/2` — a bare query would trip the
  tenant guard.
  """
  @spec note_in_vault?(map(), Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def note_in_vault?(user, vault_id, note_id) do
    query = scoped_live_id(user, vault_id, note_id)

    case Repo.with_tenant(user.id, fn -> Repo.exists?(query) end) do
      {:ok, exists?} -> exists?
      _ -> false
    end
  end

  @doc """
  `note_in_vault?/3` and the note's path in ONE read: `{:ok, path}` for a
  live row with `note_id` in `vault` (`path` nil on a folder marker, or when
  it does not decrypt), `{:error, :not_found}` otherwise. Reads the path
  columns only, never the body. The CRDT channel's room open (the ownership
  check and the announce's path were two transactions and a full-row
  decrypt).
  """
  @spec live_note_path(map(), map(), Ecto.UUID.t()) ::
          {:ok, String.t() | nil} | {:error, :not_found}
  def live_note_path(user, vault, note_id) do
    query =
      from(n in scoped_live_id(user, vault, note_id),
        select:
          {struct(n, ^Location.select_fields()), WalkSql.named_probe(type(^vault.id, Ecto.UUID))}
      )

    # Where the note is: its folder row's path plus its name (release M,
    # `Location`, one chain read, O(depth)); with names off only in a
    # vault the probe that rides the read says needs it (release L).
    read = fn ->
      case Repo.one(query) do
        {note, moved?} -> {note, Location.page_chains([%{moved__: moved?}], [note])}
        nil -> nil
      end
    end

    case Repo.with_tenant(user.id, read) do
      {:ok, {%Note{} = note, chains}} ->
        shown = Location.listing_paths(user, {[note], chains || []})

        case Map.fetch(shown, note.id) do
          {:ok, path} ->
            {:ok, path}

          :error ->
            case Crypto.decrypt_notes_batch([note], user) do
              [{:ok, %{path: path}}] -> {:ok, path}
              _ -> {:ok, nil}
            end
        end

      _ ->
        {:error, :not_found}
    end
  end

  # Shared shell for by-id fetches. `kind == "note"` excludes
  # folder-marker rows (they share the id space but aren't fetchable/
  # deletable through the by-id note API — CrdtTransport.load_doc and
  # delete_note_by_id both route through here, so neither can target a
  # folder marker).
  defp fetch_note_by_id(user, vault, id, fields) when is_binary(id) do
    with {:ok, user} <- Crypto.ensure_user_dek(user) do
      base = from(n in scoped_live_id(user, vault, id), where: n.kind == "note")

      query =
        case fields do
          :crdt -> NoteBody.select_note(base, @note_crdt_fields)
          :all -> NoteBody.select_note(base)
          :current -> with_tail(base)
        end

      # `:current` is the user-facing read: the note is shown where its folder
      # row and name put it (`Location`, its folder chain read in this
      # transaction). The stored-row reads (`:all`, `:crdt`) keep the stored
      # path their callers write back; a note with none (release N's shape)
      # gets its derived path (`Location.with_keyless_path/3`), its only one.
      {:ok, result} =
        Repo.with_tenant(user.id, fn ->
          case Repo.one(query) do
            %Note{} = note ->
              {:ok, Location.with_keyless_path(user, decrypt_or_raise!(note, user))}

            %{tail_ids__: _} = row ->
              {note, tail} = tail_result(row)
              {:ok, {note, tail, Location.chains([note])}}

            nil ->
              {:error, :not_found}
          end
        end)

      # The rebuild runs after the transaction, so no pooled connection is held
      # across a doc rebuild.
      case result do
        {:ok, {note, tail, chains}} ->
          [note] = Location.put_paths(user, [decrypt_or_raise!(note, user)], chains)
          {:ok, current_note(user, note, tail)}

        other ->
          other
      end
    end
  end

  @doc """
  Whether a live NOTE (not a folder marker) with this id exists in the vault,
  selecting nothing but the existence. For callers that need the yes/no only
  (the backlinks endpoint): `get_note_by_id/3` loads the body and decrypts the
  whole note to answer the same question.
  """
  @spec note_id_exists?(map(), map(), String.t()) :: boolean()
  def note_id_exists?(user, vault, id) when is_binary(id) do
    {:ok, found} =
      Repo.with_tenant(user.id, fn ->
        Repo.exists?(from(n in scoped_live_id(user, vault, id), where: n.kind == "note"))
      end)

    found
  end

  # Phase B.2: single normalization helper for path lookups.
  # All callers route through here so post-B.3 column drop is mechanical.
  # Opens its own tenant context — use note_by_path_query/3 directly when
  # already inside Repo.with_tenant (Repo.with_tenant does not nest safely:
  # the inner `after` Process.delete clobbers the parent's tenant key).
  @doc """
  Whether a live note exists at `path`, WITHOUT decrypting it.

  `get_note/3` decrypts via `decrypt_or_raise!`, so probing existence with it
  raises on a note whose content is corrupt. Callers that only need the yes/no
  use this so a damaged note stays cleanable (#1660 follow-up). A key that
  does not load raises (`Crypto.DekUnavailableError`): it is no answer.
  """
  @spec note_exists?(Engram.Accounts.User.t(), map(), String.t()) :: boolean()
  def note_exists?(user, vault, path) do
    case find_note_by_path(user, vault, path, [:id]) do
      {:error, :no_dek} -> false
      found -> Crypto.unwrap_key!(found) != nil
    end
  end

  @doc "Whether `id` is a live note of `user` in `vault`: one primary-key read, no decrypt."
  @spec live_id?(Engram.Accounts.User.t(), map(), Ecto.UUID.t()) :: boolean()
  def live_id?(user, vault, id) do
    Repo.with_tenant!(user.id, fn ->
      Repo.exists?(from(n in scoped_live_id(user, vault, id), where: n.kind == "note"))
    end)
  end

  defp find_note_by_path(user, vault, path, fields) do
    with {:ok, filter_key} <- Crypto.dek_filter_key(user) do
      Repo.with_tenant(user.id, fn ->
        {:ok, query} = note_by_path_query(user, vault, path, fields, filter_key: filter_key)
        Repo.one(query)
      end)
    end
  end

  # Builds the HMAC-based note lookup query. Caller runs it inside their own
  # tenant context (or via find_note_by_path/3 when none is active). Selects
  # the whole note, body from `note_bodies` (`NoteBody.select_note/2`), or
  # just `fields`; `:raw` leaves the select to the caller.
  #
  # `filter_key:` a key the caller already resolved (then this cannot fail).
  # `named?:` the moved-folder answer (`Location.named?/2`) the caller read
  # earlier in the same operation, so one operation probes once; without
  # it, the probe runs here, in the caller's tenant transaction.
  defp note_by_path_query(user, vault, path, fields \\ :all, opts \\ []) do
    with {:ok, filter_key} <- filter_key(user, opts) do
      ids? = Keys.ids?()
      named? = named?(user, vault, opts)

      query = live_at(user, vault, filter_key, [path], ids?, named?)

      {:ok,
       case fields do
         :raw -> query
         :all -> NoteBody.select_note(query)
         fields -> NoteBody.select_note(query, fields)
       end}
    end
  end

  # The live notes at any of `paths` (a few): one by-path lookup's rows.
  #
  # Names only, `at_any/7` is `n.id == (the id under the name key)`: a lookup by
  # id, so the tenant is a check (`scoped_live_id/3` has the why). Release N's
  # `path_id` lookup needs it as an index condition: only checked, it reads
  # every tenant's notes. So the scope and the filter share one read.
  defp live_at(user, vault, filter_key, paths, ids?, named?) do
    by_name? = Location.names_only?()
    scope = if by_name?, do: scoped_checked(user, vault), else: scoped(user, vault)

    from(n in only_live_notes(scope, ids?),
      where: ^Location.at_any(user, filter_key, vault_id(vault), paths, ids?, named?, by_name?)
    )
  end

  defp filter_key(user, opts) do
    case Keyword.fetch(opts, :filter_key) do
      {:ok, key} -> {:ok, key}
      :error -> Crypto.dek_filter_key(user)
    end
  end

  defp named?(user, vault, opts) do
    case Keyword.get(opts, :named?) do
      nil -> Location.named?(user.id, vault_id(vault))
      named? -> named?
    end
  end

  # Live `kind = 'note'` rows. Every lookup by `path_hmac` goes through this,
  # because the only live path index is the partial
  # `notes_user_vault_path_v2 ... WHERE deleted_at IS NULL AND kind = 'note'`
  # and Postgres uses it only when the query states both conditions (it does not
  # read `notes_kind_shape_v5_check`). Folder markers have `path_hmac IS NULL` by
  # that CHECK, so the kind filter drops nothing a path lookup could match.
  # NotesPathIndexPlanTest pins the plans.
  defp vault_id(%{id: id}), do: id
  defp vault_id(id), do: id

  defp live_notes(user, vault, ids?), do: only_live_notes(scoped(user, vault), ids?)

  defp only_live_notes(scope, ids?) do
    from(n in scope,
      where: is_nil(n.deleted_at) and n.kind == "note",
      where: ^Keys.kind_match(:note, ids?)
    )
  end

  @doc false
  # Bulk `path -> note_id` for the claim-validation paths. ONE query for N
  # paths, because the naive shape is a genuine N+1: a 500-note folder cascade
  # validating one path at a time issues 500 round trips, each opening its own
  # `Repo.with_tenant`.
  #
  # Paths never leave this function — only their HMACs reach the query, and only
  # ids come back, so nothing here can put plaintext anywhere it must not be.
  defp note_ids_at(_user, _vault, []), do: %{}

  defp note_ids_at(user, vault, paths) do
    case ids_at(user, vault, paths) do
      {:error, _} = err -> err
      {held, _moved?} -> held
    end
  end

  # `note_ids_at/3` plus whether the vault holds a folder moved without a
  # cascade, read in the stored-key statement itself (a sentinel row), so a
  # vault with none sends exactly the one statement it always did. In such a
  # vault the shown paths decide: a stale key is no holder (`moved_chain`),
  # and a note shown at a path by name alone is one
  # (`Location.named_ids_at/3`, two statements per batch).
  defp ids_at(user, vault, paths) do
    case Crypto.dek_filter_key(user) do
      # Release O, names the only address: by folder row and name alone,
      # never the stored-key read below, whose live indexes release P drops.
      {:ok, _} ->
        if Location.names_only?() do
          vid = vault_id(vault)
          {Location.named_ids_at(user, vid, paths), Location.folders_moved?(user.id, vid)}
        else
          keyed_ids_at(user, vault, paths)
        end

      {:error, _} = err ->
        err
    end
  end

  defp keyed_ids_at(user, vault, paths) do
    case Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        by_hmac = Map.new(paths, fn path -> {Crypto.hmac_field(filter_key, path), path} end)
        hmacs = Map.keys(by_hmac)
        ids? = Keys.ids?()
        vid = vault_id(vault)

        probe =
          from(_ in fragment("(SELECT)"),
            select: {
              type(^nil, :binary),
              type(^nil, Ecto.UUID),
              WalkSql.named_probe(type(^vid, Ecto.UUID))
            }
          )

        query =
          from(n in live_notes(user, vault, ids?),
            where: ^Keys.in_any(:path, hmacs, ids?),
            # A stale key (its own chain moved) holds nothing; the moved
            # probe is an InitPlan, so a vault with no moved folder walks no
            # chain.
            where:
              ^dynamic(
                [n],
                not fragment(WalkSql.moved(), type(^vid, Ecto.UUID)) or ^Location.here()
              ),
            select: {n.path_hmac, n.id, false},
            union_all: ^probe
          )

        rows = Repo.with_tenant!(user.id, fn -> Repo.all(query) end)
        moved? = Enum.any?(rows, fn {h, _id, m} -> is_nil(h) and m == true end)
        held = for {h, id, _} <- rows, h != nil, into: %{}, do: {Map.fetch!(by_hmac, h), id}

        if moved? do
          free = Enum.reject(paths, &Map.has_key?(held, &1))
          {Map.merge(Location.named_ids_at(user, vid, free), held), true}
        else
          {held, false}
        end

      # No filter key means no way to look anything up. Answering "nothing is
      # taken" would let a claim through unvalidated, which is the failure this
      # validation exists to prevent — so callers treat :error as fatal.
      {:error, _} = err ->
        err
    end
  end

  # `note_ids_at/3` through the row checks' own lookup (`Location.at_any/7`,
  # what `note_by_path_query/4` reads), for the claim checks that guard one
  # rename or relocate: a claim decided on a different lookup than the row
  # check after it strands a durable Identity claim (#2523 review M5). A few
  # paths only (one folder walk each). Rows are keyed back to the asked paths
  # as `get_notes_within/4` keys them; with no moved folder (`named?/2`, in
  # the same tenant transaction) nothing more is read.
  defp located_ids_at(user, vault, paths) do
    case Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        ids? = Keys.ids?()
        hmacs = Enum.map(paths, &Crypto.hmac_field(filter_key, &1))

        {named?, rows} =
          Repo.with_tenant!(user.id, fn ->
            named? = Location.named?(user.id, vault_id(vault))

            {named?,
             Repo.all(
               from(n in live_at(user, vault, filter_key, paths, ids?, named?),
                 select: map(n, ^@located_fields)
               )
             )}
          end)

        asked = asked_paths(filter_key, paths, hmacs, named?)
        key = path_key_of(user, filter_key, rows, asked)
        path_of = Map.new(Enum.zip(hmacs, paths))

        held =
          for row <- rows,
              {_, k} <- key.(row),
              path = path_of[k],
              path != nil,
              into: %{},
              do: {path, row.id}

        {held, named?}

      {:error, _} = err ->
        err
    end
  end

  # True when `path` holds a note tombstoned within the delete-wins window whose
  # stored content_hash equals the incoming push's — the resurrection signature
  # (a stale re-push of the exact note just deleted). A byte-different note or a
  # tombstone older than the window returns false, so a genuine re-create at the
  # same path is allowed. Best-effort: a filter-key error falls back to false
  # (never blocks a write on a crypto hiccup).
  defp recently_deleted_twin?(user, vault_id, path, content_hashes) do
    case Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        hmac = Crypto.hmac_field(filter_key, path)
        cutoff = DateTime.add(DateTime.utc_now(), -@delete_tombstone_window_seconds, :second)

        Repo.exists?(
          from(n in scoped(user, vault_id),
            where: ^Keys.eq(:path, hmac),
            where:
              n.kind == "note" and not is_nil(n.deleted_at) and
                n.deleted_at >= ^cutoff and n.content_hash in ^content_hashes
          )
        )

      _ ->
        false
    end
  end

  @doc """
  Returns a map of `path => id` for the given paths, scoped to a single user.

  Used by callers (e.g. search) that hold a path list (from Qdrant) and need
  the DB primary keys without decrypting full notes. Cross-vault: when
  `vault_id` is nil, scans across all of the user's vaults.

  Missing paths are simply absent from the returned map. The caller is
  expected to fall back to nil for ids it can't resolve.
  """
  @spec note_ids_for_paths(map(), map() | nil, [String.t()]) :: %{String.t() => integer()}
  def note_ids_for_paths(_user, _vault, []), do: %{}

  def note_ids_for_paths(user, vault, paths) when is_list(paths) do
    case Crypto.dek_filter_key(user) do
      # Release O: by folder row and name alone once names are the only
      # address (`Location.names_only?/0`); release P drops the live path
      # indexes the stored-key read below probes.
      {:ok, filter_key} ->
        if match?(%{id: _}, vault) and Location.names_only?(),
          do: Location.named_ids_at(user, vault.id, Enum.uniq(paths)),
          else: do_note_ids_for_paths(user, vault, paths, filter_key)

      _ ->
        %{}
    end
  end

  defp do_note_ids_for_paths(user, vault, paths, filter_key) do
    hmac_to_path =
      paths
      |> Enum.uniq()
      |> Map.new(fn p -> {Crypto.hmac_field(filter_key, p), p} end)

    hmacs = Map.keys(hmac_to_path)
    ids? = Keys.ids?()

    query =
      from(n in Note,
        # `kind` for the partial path index; see live_notes/2.
        where: n.user_id == ^user.id and is_nil(n.deleted_at) and n.kind == "note",
        where: ^Keys.in_any(:path, hmacs, ids?),
        where: ^Keys.kind_match(:note, ids?),
        select: {n.path_hmac, n.id}
      )

    # Every path index leads with vault_id, so an all-vaults lookup names the
    # user's vaults rather than scanning their notes.
    query =
      case vault do
        %{id: vault_id} ->
          from(n in query, where: n.vault_id == ^vault_id)

        _ ->
          from(n in query,
            where:
              n.vault_id in subquery(from(v in Vault, where: v.user_id == ^user.id, select: v.id))
          )
      end

    rows =
      case Repo.with_tenant(user.id, fn -> Repo.all(query) end) do
        {:ok, rows} when is_list(rows) -> rows
        rows when is_list(rows) -> rows
        _ -> []
      end

    held =
      Enum.reduce(rows, %{}, fn {hmac, id}, acc ->
        case Map.fetch(hmac_to_path, hmac) do
          {:ok, path} -> Map.put(acc, path, id)
          :error -> acc
        end
      end)

    Map.merge(keyless_ids_at(user, vault, Map.values(hmac_to_path) -- Map.keys(held)), held)
  end

  # Release M: the notes with no stored path key (release N's shape) at
  # `paths` in one vault, found by name (`Location.named_ids_at/4`: one
  # walk of the distinct folders and one name-key probe set). Only when the
  # vault holds such a note (`Location.named?/2`, one probe). An all-vaults
  # call (no vault) does not see them: search names a vault on every path
  # it resolves for display. ponytail: per-vault probe for the all-vaults
  # call if a caller ever needs it.
  defp keyless_ids_at(_user, _vault, []), do: %{}

  defp keyless_ids_at(user, %{id: vault_id}, paths) do
    if Location.named?(user.id, vault_id),
      do: Location.named_ids_at(user, vault_id, paths),
      else: %{}
  end

  defp keyless_ids_at(_user, _vault, _paths), do: %{}

  @doc """
  Renames a note to a new path. The new path must pass
  `PathSanitizer.validate/1` (`{:error, :invalid_path}` otherwise, nothing
  claimed or moved); the sanitized form is stored, with folder and title.
  Returns {:ok, updated_note} or {:error, :not_found}.

  `note_id:` renames only if THAT note is at `old_path`, `{:error, :not_found}`
  otherwise. For a caller holding a path from an earlier read: the note may
  have moved and another note taken its old path since.
  """
  @spec rename_note(map(), map(), String.t(), String.t(), keyword()) ::
          {:ok, Note.t()} | {:error, :not_found | :conflict | :invalid_path | term()}
  def rename_note(user, vault, old_path, new_path, opts \\ []) do
    case PathSanitizer.validate(new_path) do
      {:ok, new_path} -> do_rename_note(user, vault, old_path, new_path, opts)
      {:error, :invalid_path} = error -> error
    end
  end

  defp do_rename_note(user, vault, old_path, new_path, opts) do
    new_folder = Helpers.extract_folder(new_path)
    now = DateTime.utc_now()

    with :ok <- PathSanitizer.check(new_path),
         {:ok, user} <- Crypto.ensure_dek_loaded(user),
         {:ok, claimed, named?} <- claim_rename(user, vault, old_path, new_path, opts) do
      # Settled onto the committed row after the transaction, success, failure
      # or a SeqGate shed alike (`with_settle/4`).
      entries = if claimed, do: [{claimed, old_path, new_path}], else: []

      with_settle(user, vault, entries, fn ->
        # A row the target pre-check cannot see (a stale name key holding
        # `notes_name_live`) still refuses the write: the same conflict.
        PathUniques.conflict(
          fn ->
            do_rename_note(user, vault, {old_path, new_path, new_folder}, now, opts, named?)
          end,
          "note rename"
        )
      end)
    end
  end

  # The `filemeta_v0` map owns which note is at which path, and the path columns
  # are DERIVED from it (docs/context/crdt-identity-authority.md). So a rename
  # claims the path first — that is the commit — and the row follows. Claiming
  # after the row moves is the dual-write this design replaced, whose failure
  # mode is projection silently REVERTING a completed rename.
  #
  # `index: :skip` exists for exactly one caller: ProjectVaultIndex, which is
  # deriving rows FROM the map and would otherwise feed itself. Claiming is the
  # DEFAULT so that a new call site is fail-safe rather than fail-silent.
  #
  # Returns `{:ok, claimed, named?}` (`claimed` is the note id, or false) so the caller can tell a rename that
  # failed having committed a claim from one that failed before committing
  # anything. `named?` is the claim lookup's moved-folder answer
  # (`Location.named?/2`, nil when nothing was looked up): the row checks
  # reuse it, so the rename probes once and its claim and row checks read
  # the vault the same way.
  defp claim_rename(user, vault, old_path, new_path, opts) do
    if Keyword.get(opts, :index, :claim) == :skip or old_path == new_path do
      {:ok, false, nil}
    else
      claim_for_note(user, vault, old_path, new_path)
    end
  end

  defp claim_for_note(user, vault, old_path, new_path) do
    # ONE query for both ends. Looking the source and the target up separately
    # doubled the query count on the hottest path in the module. The lookup
    # the row checks use (`located_ids_at/3`), so the two never disagree.
    case located_ids_at(user, vault, [old_path, new_path]) do
      {:error, reason} ->
        {:error, reason}

      {held, named?} ->
        with {:ok, claimed?} <- decide_claim(user, vault, held, old_path, new_path),
             do: {:ok, claimed?, named?}
    end
  end

  defp decide_claim(user, vault, held, old_path, new_path) do
    case Map.get(held, old_path) do
      # No note there. do_rename_note reports :not_found for it — claiming a
      # path for a note that does not exist would put a lie in the authority.
      nil ->
        {:ok, false}

      note_id ->
        # THE ROW CHECK IS LOAD-BEARING, not a duplicate of do_rename_note's.
        # `Identity.claim/3` can only see collisions recorded IN THE MAP, and
        # until Engram-obsidian#362 no client writes the map — so in production
        # essentially every collision is invisible to it. Letting the claim
        # through and discovering the conflict at the row is not "an error
        # slightly later": the claim is already durable, so the target path
        # becomes permanently unclaimable by any note, and if the row holding it
        # is ever deleted, projection performs the rename this call rejected.
        case Map.get(held, new_path) do
          nil -> claim_one(user, vault, new_path, note_id)
          ^note_id -> claim_one(user, vault, new_path, note_id)
          _other -> {:error, :conflict}
        end
    end
  end

  # `{:ok, note_id}` once claimed: the caller settles that note afterwards.
  defp claim_one(user, vault, new_path, note_id) do
    with :ok <- Identity.claim(user, vault.id, [{new_path, note_id}]), do: {:ok, note_id}
  end

  @doc false
  # Shared by the single-rename path and both BULK paths. It used to be reachable
  # only from `rename_note/5`, which meant every orphan produced by a batch move
  # or a folder cascade was silent: those claim outside `rename_note` and then
  # apply rows with `index: :skip`, so `claimed?` is always false for them.
  defp orphan_claim(user, vault, entries, reason) do
    :telemetry.execute(
      [:engram, :crdt, :index_claim],
      %{count: 1, entries: entries},
      %{op: :claim, route: :orphan, phase: :orphan_claim}
    )

    Logger.error(
      "crdt index claim committed for an operation that failed: #{Metadata.safe_reason(reason)}",
      Metadata.with_category(:error, :sync, user_id: user.id, vault_id: vault.id)
    )

    # `unique: false` deliberately. ProjectVaultIndex dedups on `[:vault_id]`
    # across `:incomplete`, which INCLUDES `:executing` — so an orphan raised
    # while a projection pass is already running would be silently collapsed
    # into that run, which had already read the snapshot and cannot see the new
    # claim. A projection pass is exactly what tends to be running when renames
    # are churning, so the dedup would swallow this on its most likely trigger.
    #
    # `schedule_in` lets the in-flight pass finish first rather than racing it.
    _ =
      Enqueue.enqueue(
        Engram.Workers.ProjectVaultIndex.new(
          %{user_id: user.id, vault_id: vault.id},
          unique: Engram.Jobs.unique(:none),
          schedule_in: 5
        ),
        "project_vault_index"
      )

    :ok
  end

  defp do_rename_note(user, vault, {old_path, new_path, new_folder}, now, opts, named?) do
    note_id = opts[:note_id]
    refs = opts[:folder_refs]

    # To a type of the other shape the text is written too, as a move writes
    # it, so history is asked before the transaction (`Revisions`).
    retype =
      if CrdtBridge.shape(old_path) != CrdtBridge.shape(new_path),
        do: %{recording: Revisions.recording?(user)}

    result =
      SeqGate.with_tenant(user.id, vault.id, fn ->
        # Inside the tenant transaction, so the moved-folder probe
        # (`Location.named?/2`, unless the claim already read it) is one
        # statement, and both lookups share its answer.
        named? = if is_nil(named?), do: Location.named?(user.id, vault.id), else: named?
        by_path = &Crypto.unwrap_key!(note_by_path_query(user, vault, &1, &2, named?: named?))
        lookup_query = by_path.(old_path, :all)

        lookup_query =
          if note_id, do: from(n in lookup_query, where: n.id == ^note_id), else: lookup_query

        target_query = by_path.(new_path, [:id])

        cond do
          # No-op rename: same path. Skip target conflict check so the
          # request becomes idempotent rather than reporting a conflict
          # against itself.
          old_path == new_path ->
            case Repo.one(lookup_query) do
              nil -> :not_found
              note -> {:no_change, note}
            end

          Repo.one(target_query) ->
            # Pre-check the unique (user, vault, path_hmac) constraint so
            # the caller gets {:error, :conflict} instead of a Postgrex
            # unique_violation crash deeper in the encrypt/update path.
            :conflict

          true ->
            # A moved vault: the target's key may still be held by a note
            # moved away without a cascade (S5).
            # Vault seq lock first (vaults.ex LOCK ORDER): the free locks a
            # note row, and every writer takes the vault row before note rows.
            _ = if named?, do: :ok = Engram.Vaults.lock_seq!(vault.id)
            _ = if named?, do: free_stale_slot(user, vault.id, new_path)
            target = {new_path, new_folder, retype}
            rename_with_retry({lookup_query, old_path}, user, target, now, refs, 1)
        end
      end)

    case result do
      {:ok, {:ok, note}} ->
        # #746: no re-embed, and no Qdrant write either (R3a: a point holds
        # no path, so its index is already right after a rename).

        # #648/#1231 — server-side link rewrite for REST/MCP-origin renames.
        # Plugin-origin renames never reach rename_note (Obsidian rewrites
        # those itself): exactly one party rewrites. Fire-and-forget: a
        # rewrite failure must never fail the rename.
        _ =
          Enqueue.enqueue(
            Engram.Workers.RewriteNoteLinks.new_for(
              user.id,
              vault.id,
              :note,
              note.id,
              old_path_hmac_b64!(user, old_path),
              Base.encode64(Links.basename_hmac(user, Links.basename_key(old_path))),
              seq: note.seq
            ),
            "rewrite_note_links"
          )

        # #976 (same invariant as the folder-rename cascade): the note still
        # exists under the new path, so the old-path delete leg carries its id
        # for delete+upsert relocation correlation on receivers. Emit the
        # new-path upsert BEFORE the old-path delete: the receiver must
        # relocate the note's id to the new path first, so it recognizes the
        # delete as a relocation leg (id now lives elsewhere) instead of
        # tearing the note's CRDT room down by id before it can materialize.
        decrypted = decrypt_or_raise!(note, user)
        # The shared post-write name-terms hook (rename and move).
        :ok = NameTerms.on_note_written(user, decrypted)

        :ok = broadcast_change(user.id, vault.id, "upsert", note.path, decrypted, [])
        :ok = broadcast_change(user.id, vault.id, "delete", old_path, note.id, seq: note.seq)
        {:ok, decrypted}

      {:ok, {:no_change, note}} ->
        {:ok, decrypt_or_raise!(note, user)}

      {:ok, :conflict} ->
        {:error, :conflict}

      {:ok, :not_found} ->
        {:error, :not_found}

      # A retype that did not land (`do_rename_note_inner/5`).
      {:ok, {:error, reason}} ->
        {:error, reason}

      _ ->
        {:error, :not_found}
    end
  end

  # Retry ONCE on a lost fence, re-reading the row first — the mirror of
  # `lookup_and_write/2` on the write path. #1335.
  #
  # Without this a routine compaction checkpoint (which rewrites crdt_state on
  # every room exit whose text is unchanged) turns a rename of a note that
  # plainly exists into a 404. Worse for batch moves: `reduce_move_notes/4` maps
  # `{:error, :not_found}` to `Repo.rollback({:not_found, id})`, so ONE note
  # losing its fence aborts the entire atomic move.
  #
  # Re-reading is what makes the retry meaningful: `do_rename_note_inner`
  # rebuilds every ciphertext column from the row it was handed, so retrying
  # with the stale struct would just lose the fence again and write pre-read
  # plaintext if it did not.
  # `old_path` is the path the lookup matched: the note's SHOWN path, which
  # its tombstone carries (a moved note's stored path is its old one).
  defp rename_with_retry(
         {lookup_query, old_path} = lookup,
         user,
         target,
         now,
         refs,
         retries
       ) do
    case Repo.one(lookup_query) do
      nil ->
        :not_found

      note ->
        case do_rename_note_inner({note, old_path}, user, target, now, refs) do
          :stale_snapshot when retries > 0 ->
            rename_with_retry(lookup, user, target, now, refs, retries - 1)

          :stale_snapshot ->
            Logger.warning(
              "note_rename_snapshot_fence_lost",
              Metadata.with_category(:warning, :sync, user_id: user.id, note_id: note.id)
            )

            _ = PreImageFence.report_drift(note.id, :move)
            :not_found

          other ->
            other
        end
    end
  end

  # The shared pre-image fence (`PreImageFence`): seq plus the state nonce,
  # `IS NULL` for a stateless row.
  defp rename_fence(%Note{id: id} = note), do: PreImageFence.query(id, note)

  defp do_rename_note_inner({note, old_path}, user, {new_path, new_folder, nil}, now, refs) do
    decrypted_note = decrypt_at(note, user, old_path)
    new_title = Helpers.extract_title(decrypted_note.content || "", new_path)
    body = stored_body!(note, user)

    # T3.6 — rename converges the row to AAD-bound. We have content
    # and tags decrypted in memory already; re-encrypt them with the
    # row-id-bound AAD so all five ciphertext columns share a
    # consistent dek_version=2 stamp. Skipping content/tags would
    # leave the row mixed (path/folder/title bound, content/tags
    # legacy) and the read-side AAD dispatch keys off a single
    # row.dek_version — a mixed row breaks decrypt for whichever
    # group disagrees with the stamped version.
    full_kw =
      full_aad_bound_kw(
        user,
        note.id,
        body,
        new_title,
        new_path,
        new_folder,
        decrypted_note.tags || []
      )
      # The state is not rewritten: the row's own, which `rename_fence/1` pins.
      # `body`, never the derived text: that always agrees with the state, and
      # what only the stored body holds would be dropped.
      |> BodyWrite.store(user, %{
        id: note.id,
        path: new_path,
        text: body,
        row: note
      })

    seq = Engram.Vaults.next_seq!(note.vault_id)
    folder_ref = folder_ref_for(refs, user, note.vault_id, new_folder)

    # Fenced on the row pre-image this rename derived from. #1335, same class.
    # `full_kw` rebuilds ALL five ciphertext columns from `decrypted_note`,
    # which was read at the top of this function, so anything committing in
    # between — a checkpoint materializing live text, or a concurrent
    # `upsert_note` — was overwritten by that pre-read plaintext under the old
    # primary-key-only WHERE.
    #
    # `seq` is the always-present half; `crdt_state_ciphertext` catches the
    # checkpoint branches that rewrite the snapshot without touching seq, and is
    # only compared when non-nil because `= NULL` is never true.
    set =
      [updated_at: now, seq: seq, folder_ref_id: folder_ref] ++ NoteBody.notes_row(full_kw)

    {count, _} =
      PreImageFence.retry_if_repaired(
        note,
        :move,
        fn -> note |> rename_fence() |> Repo.update_all(set: set) end,
        &match?({0, _}, &1)
      )

    if count == 1 do
      # Insert a soft-deleted tombstone for the OLD path so the seq-cursor
      # change feed carries a durable `{old_path, deleted: true}` delete
      # signal. Without it, an offline client that reconnects and pulls by
      # cursor sees only the repointed live row at `new_path` and keeps a
      # duplicate at `old_path` (#614, single-note analogue). Mirrors the
      # `do_rename_folder/5` cascade: a fresh row-id-bound full-row insert,
      # stamped with the SAME `seq` as the repoint above so a cursor pull
      # (`WHERE seq > cursor`) can't observe the repoint at seq S, advance
      # past S, and miss the tombstone (also S). Built from in-memory data so
      # it folds into this same `Repo.with_tenant` transaction. The tombstone
      # never enqueues EmbedNote — only the renamed live note does.
      tombstone = put_rename_tombstone(note, user, decrypted_note.path, seq, now)
      _ = NoteBody.put!([{note.id, full_kw} | tombstone])

      # Splice the freshly-encrypted ciphertext + dek_version=2
      # into the in-memory struct so callers (broadcast, MCP,
      # controllers) read the new plaintext without re-decrypting
      # through maybe_decrypt_note_fields.
      {:ok,
       note
       |> struct!(full_kw)
       |> struct!(
         content: decrypted_note.content,
         tags: decrypted_note.tags || [],
         path: new_path,
         folder: new_folder,
         title: new_title,
         embed_hash: nil,
         updated_at: now,
         seq: seq
       )}
    else
      # Zero rows means one of two things, and they want different handling:
      # the row is genuinely gone, or the snapshot fence caught a write that
      # committed under us (#1335). Only probe on this rare miss path.
      #
      # `is_nil(deleted_at)`: a concurrent DELETE bumps seq and so also loses the
      # fence, and without this filter it would report as a fence loss —
      # destroying the exact distinction this probe exists to draw.
      if Repo.exists?(from(n in Note, where: n.id == ^note.id and is_nil(n.deleted_at))) do
        # Live row, stale pre-image. `rename_with_retry/7` re-reads and tries
        # again; only if THAT loses too does the caller see :not_found.
        :stale_snapshot
      else
        :not_found
      end
    end
  end

  # A rename that changes the doc's shape writes the note as a move does: its
  # text merged into the doc in the new shape, with the hash, title, tags,
  # history and embed job that follow from it (`merge_moved/5`, #3492).
  defp do_rename_note_inner({note, old_path}, user, {new_path, folder, retype}, now, refs) do
    prior = decrypt_at(note, user, old_path)
    # The merge tells "the stored text, unedited" by equality.
    prior = %{prior | content: prior.content || ""}

    # `free_slot: false`: the caller freed the target's stale key.
    case move_note(prior, stored_attrs(prior), user, new_path, folder, "sync", retype.recording,
           folder_refs: refs,
           free_slot: false
         ) do
      {:ok, {:moved, _prev_hash, updated, _text, _hash}} ->
        _ = NoteBody.put!(put_rename_tombstone(note, user, old_path, updated.seq, now))
        {:ok, updated}

      # A row the target check could not see holds the path (`PathUniques`).
      {:error, %Ecto.Changeset{errors: errors} = changeset} ->
        if Enum.any?(errors, fn {_, {_, meta}} -> meta[:constraint] == :unique end),
          do: :conflict,
          else: {:error, changeset}

      stale_or_error ->
        stale_or_error
    end
  end

  # The soft-deleted row at a renamed note's old path (why: the same-type
  # `do_rename_note_inner/5`). Returns its body for the caller to write: `[]`
  # when the insert made no row (a no-op insert names a row that is not ours).
  defp put_rename_tombstone(note, user, old_path, seq, now) do
    tomb_id = mint_id()

    tomb_kw =
      full_aad_bound_kw(
        user,
        tomb_id,
        "",
        "",
        old_path,
        Helpers.extract_folder(old_path),
        [],
        :keyed
      )

    tombstone =
      Map.merge(
        %{
          id: tomb_id,
          content_hash: "",
          mtime_at: FileTime.to_at!(DateTime.to_unix(now)),
          user_id: user.id,
          vault_id: note.vault_id,
          created_at: now,
          updated_at: now,
          deleted_at: now,
          seq: seq
        },
        Map.new(tomb_kw)
      )

    # `on_conflict: :nothing` is belt-and-suspenders — the tombstone has a
    # fresh UUIDv7 PK and `deleted_at != nil` excludes it from the partial
    # unique path index, so a conflict is structurally impossible today. Log
    # if that ever stops holding (e.g. an index-semantics change), since a
    # dropped tombstone silently reopens the offline-resurrection gap.
    {inserted, _} =
      Repo.insert_all(Note, [NoteBody.notes_row(tombstone)], on_conflict: :nothing)

    if inserted == 1 do
      [{tomb_id, tomb_kw}]
    else
      Logger.warning(
        "rename_note tombstone dropped on conflict",
        Metadata.with_category(:warning, :sync, vault_id: note.vault_id)
      )

      []
    end
  end

  @doc """
  Soft-deletes a note. Idempotent — returns :ok even if note doesn't exist.
  Also cleans up Qdrant points and chunk records for the deleted note.
  `{:error, reason}` when the user's key could not be loaded: nothing was
  looked for and nothing was deleted (`Crypto.transient_dek_error?/1` says
  whether a retry can clear it).

  Options:
    * `:origin_device_id` — opaque device identity of the caller (from the
      X-Device-Id header), stamped into the `note_changed` broadcast so the
      originating device can drop its own echo (#970).
    * `:op_id` — undo id stamped on the tombstone (#609), restored by
      `Engram.Folders.restore_op/3`.
    * `:gate_timeout` — how long to queue on the vault's `SeqGate` before
      raising `BusyError` (default `SeqGate.wait_ms/0`).
  """
  @spec delete_note(Engram.Accounts.User.t(), map(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def delete_note(user, vault, path, opts \\ []) do
    case delete_note_reporting(user, vault, path, opts) do
      {:error, _reason} = err -> err
      _deleted_or_absent -> :ok
    end
  end

  @doc """
  `delete_note/4`, reporting whether a live note was there: `:deleted` or
  `:absent` (also for a user with no key, who has no notes), or `{:error,
  reason}` when the key could not be loaded, so nobody knows. The find and the
  tombstone share one tenant transaction, so a caller that needs the answer
  does not probe first.
  """
  @spec delete_note_reporting(map(), map(), String.t(), keyword()) ::
          :deleted | :absent | {:error, term()}
  def delete_note_reporting(user, vault, path, opts \\ []) do
    # The filter key before the transaction: a DekCache miss unwraps through
    # KMS. The query inside it, so its moved-folder probe is one statement.
    case delete_key(user) do
      {:ok, user, filter_key} ->
        SeqGate.with_vault(
          vault.id,
          fn ->
            Repo.with_tenant!(user.id, fn ->
              {:ok, query} =
                note_by_path_query(user, vault, path, @note_core_fields, filter_key: filter_key)

              case Repo.one(query) do
                %Note{} = note -> tombstone_note(user, vault, path, note, opts)
                nil -> :absent
              end
            end)
          end,
          timeout: Keyword.get_lazy(opts, :gate_timeout, &SeqGate.wait_ms/0)
        )

      :no_key ->
        :absent

      {:error, _reason} = err ->
        err
    end
  end

  # What a delete finds its note with. A user with no key has no notes; a key
  # that exists and will not load says nothing about the note (#3459). Asked of
  # `fresh_user/1`: a socket opened before the first write holds a user with no
  # key.
  defp delete_key(user) do
    user = Crypto.fresh_user(user)

    case Crypto.dek_filter_key(user) do
      {:ok, filter_key} -> {:ok, user, filter_key}
      {:error, :no_dek} -> :no_key
      {:error, _reason} = err -> err
    end
  end

  # No-op deletes (unknown / already-deleted path) announce nothing (#971):
  # nothing changed, and the empty-id delete events they used to fan out
  # were pure noise at best (mirrors do_delete_attachment's `if deleted?`).
  defp tombstone_note(user, vault, path, note, opts) do
    now = DateTime.utc_now()
    seq = Engram.Vaults.next_seq!(vault.id)
    note = %{note | path: path}
    {[note], formats} = lock_delete_rows([note])
    keyed = keyless_cols(user, note, formats)

    {updated, _} =
      from(n in Note, where: n.id == ^note.id and is_nil(n.deleted_at))
      |> IndexState.update_all(
        set:
          [
            deleted_at: now,
            updated_at: now,
            seq: seq,
            embed_hash: nil,
            dense_indexed_hash: nil,
            delete_op_id: Keyword.get(opts, :op_id)
          ] ++ keyed
      )

    note = Map.merge(note, Map.new(keyed))

    # 0 rows: a concurrent delete won between our unlocked read and this
    # UPDATE. Nothing changed here, so nothing is counted, enqueued or
    # announced, and the caller hears :absent.
    if updated == 0 do
      :absent
    else
      [note] = repath_shown!(user, [note], formats, seq, now)
      finish_tombstone(user, vault, path, note, Keyword.put(opts, :seq, seq))
    end
  end

  defp finish_tombstone(user, vault, path, note, opts) do
    :ok = UsageMeters.dec_notes_count(user.id, 1)

    :ok = stop_rooms_after_commit([note.id])

    _ = Enqueue.enqueue(delete_note_index_job(note), "delete_note_index")

    # Release the note's claim on its path. Projection never resurrects a
    # deleted note (get_note_by_id is scoped_live, so the entry reads as an
    # unknown note): but a stale entry then warns and counts as
    # `unresolved` on every checkpoint forever, which is how a real
    # disagreement gets lost in noise.
    #
    # After the row is gone, not before: releasing is not a commit the way
    # claiming is. A release that lands while the delete then fails would
    # strand a LIVE note with no entry in the authority, and projection
    # never acts on absence, so it would stay unclaimed forever.
    #
    # A job rather than an inline call, uniformly with the bulk paths: the
    # enqueue joins this transaction, so the release cannot outrun the
    # delete, and a failure retries instead of being discarded. It joins the
    # vault's pending release, so deleting K notes one request at a time is
    # one index rewrite, not K. See ReleaseIndexEntries.enqueue/3.
    _ =
      ReleaseIndexEntries.enqueue(user.id, vault.id, [note.id])

    broadcast_change(user.id, vault.id, "delete", path, note.id, opts)
    :deleted
  end

  # A room open on a deleted note would keep taking writes and checkpoint them
  # into the trashed row (content, seq bump, jobs, announce). Stop it once the
  # tombstone commits; a rolled-back delete leaves it alone. Loss-free: the
  # tail holds every update the room appended, and a later open of a deleted
  # note is refused at bind.
  defp stop_rooms_after_commit(note_ids) do
    Repo.after_commit(fn -> Engram.Notes.CrdtRegistry.terminate_rooms(note_ids) end)
  end

  @doc """
  Soft-deletes a note by its primary key id, scoped to the given user + vault.

  Returns `:ok` on success, `{:error, :not_found}` when the id doesn't resolve
  to a live note owned by the caller (unlike `delete_note/4` which is
  idempotent — callers of URL-by-id endpoints want a hard 404 signal). Any
  other `{:error, reason}` is a key that could not be loaded, as there.

  Tombstones THE row it read, by id, at its shown path (`tombstone_note/5`,
  as `delete_note/4` does once it found the row), so the index cleanup,
  usage-meter decrement and `note_changed` broadcast all run. Never by
  re-resolving the path: another live row holding that path's key (a drift
  row) would be the one deleted (review of eeecf151e).

  `base_sv:` (a Yjs state vector) makes the delete conditional on the caller
  having seen every insert the note holds: `{:error, :stale_base}` and
  nothing deleted otherwise (`CrdtTransport.unseen_by?/4`). A plugin sends it
  on an offline delete, which is delivered however old (Engram-obsidian#745).
  Checked under the vault gate, so no write lands between check and delete.
  A doc that cannot be read (damaged) is deleted as before: refusing would
  make the note undeletable from that device. A key that does not load is no
  such doc: it is the call's own error, and nothing is deleted.
  """
  @spec delete_note_by_id(Engram.Accounts.User.t(), map(), String.t(), keyword()) ::
          :ok | {:error, :not_found | :stale_base | :bad_base | term()}
  def delete_note_by_id(user, vault, id, opts \\ []) when is_binary(id) do
    # No key is provisioned on a delete.
    case delete_key(user) do
      {:ok, user, _filter_key} -> delete_by_id(user, vault, id, opts)
      :no_key -> {:error, :not_found}
      {:error, _reason} = err -> err
    end
  rescue
    e in Crypto.DekUnavailableError -> {:error, e.reason}
  end

  defp delete_by_id(user, vault, id, opts) do
    SeqGate.with_vault(
      vault.id,
      fn ->
        Repo.with_tenant!(user.id, fn ->
          query =
            from(n in scoped_live_id(user, vault, id), where: n.kind == "note")
            |> select([n], struct(n, ^@note_core_fields))

          with %Note{} = note <- Repo.one(query),
               :ok <- check_delete_base(user, vault, id, Keyword.get(opts, :base_sv)),
               :deleted <- tombstone_note(user, vault, tombstone_path(user, note), note, opts) do
            :ok
          else
            {:error, _reason} = err -> err
            _ -> {:error, :not_found}
          end
        end)
      end,
      timeout: Keyword.get_lazy(opts, :gate_timeout, &SeqGate.wait_ms/0)
    )
  end

  # Always the full check (rebuild the doc, compare vectors). A fast path that
  # trusted the stored `crdt_head` was dropped: every way that column can lag
  # the log is a wrongly accepted delete, for ~2-5 ms saved. Revisit only if
  # this check's p95 passes ~20 ms on
  # `engram_prom_ex_crdt_delete_base_check_duration_milliseconds`.
  defp check_delete_base(_user, _vault, _id, nil), do: :ok

  # A raise or exit mid-check (a DB error or checkout timeout during the
  # rebuild) is still counted and timed, as `exception`, then re-raised
  # unchanged: those are the slow tail the duration exists to show.
  defp check_delete_base(user, vault, id, base_sv) do
    t0 = System.monotonic_time()

    {result, outcome} =
      try do
        check_delete_base_by_rebuild(user, vault, id, base_sv)
      catch
        kind, reason ->
          emit_delete_base_check(t0, :exception)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    emit_delete_base_check(t0, outcome)
    result
  end

  defp emit_delete_base_check(t0, outcome) do
    :telemetry.execute(
      [:engram, :crdt, :delete_base_check],
      %{duration: System.monotonic_time() - t0},
      %{outcome: outcome}
    )
  end

  defp check_delete_base_by_rebuild(user, vault, id, base_sv) do
    case CrdtTransport.unseen_by?(user, vault, id, base_sv) do
      {:ok, false} ->
        {:ok, :ok}

      {:ok, true} ->
        {{:error, :stale_base}, :stale_base}

      {:error, :bad_since} ->
        {{:error, :bad_base}, :bad_base}

      {:error, kind} when kind in [:unreadable, :not_found] ->
        Logger.warning(
          "delete base unchecked, doc unreadable",
          Metadata.with_category(:warning, :sync, doc_id: id, error_kind: kind)
        )

        {:ok, :unreadable}

      # The key did not load, so nobody knows what the note holds.
      {:error, _reason} = err ->
        {err, :key_unavailable}
    end
  end

  @doc """
  One note's row exactly as the seq feed (`list_changes_by_seq/4`) serves it,
  tombstones included, or nil. Lets a refused delete hand the client the live
  note to restore through its usual feed apply.
  """
  @spec change_by_id(map(), map(), String.t()) :: map() | nil
  def change_by_id(user, vault, id) do
    base = feed_rows(scoped_id(user, vault, id))

    case serve_feed(user, vault, base, 1, :all, page_max_bytes(), nil) do
      {[change], _} -> change
      _ -> nil
    end
  end

  # Where a tombstone of `note` (an undecrypted row) records it: its shown
  # path; a note with no stored path whose chain does not resolve (no shown
  # path) at its name with its id under the root (`Location.tombstone_path/2`).
  defp tombstone_path(user, note) do
    case {Location.shown_path(user, note), note.path_hmac} do
      {path, _} when is_binary(path) -> path
      {nil, nil} -> Location.tombstone_path(user, note)
      # A keyed row whose path will not decrypt: as before, a loud failure.
      {nil, _} -> raise "note #{note.id} path decrypt failed"
    end
  end

  @doc """
  Atomically soft-deletes a list of notes by id, scoped to the caller's
  user + vault. All-or-nothing: if any id names no note of this vault (never
  existed, another vault's, a folder marker), nothing is deleted and the
  first such id is returned as `{:error, {:not_found, id}}`. An id whose note
  is ALREADY deleted is a no-op, not a failure (the same idempotent-delete
  contract as the socket's `crdt_delete`), so a retried batch succeeds.

  At most `Engram.Batch.batch_request_max/0` ids (`{:error, :batch_too_large}`
  above it): the whole batch is one transaction under the vault lock.

  Set-based (#863): ONE meta-projected `id IN (...)` fetch (no content read
  or decrypt), ONE shared seq for the whole batch, ONE `update_all`, and a
  bulk `Oban.insert_all` for the index cleanup jobs. The missing-id check runs
  BEFORE any write. The job insert runs before the seq bump, so the vault lock
  covers only the tombstone update and the meter.

  Broadcasts fire after the commit, one per deleted note, stamped with
  `origin_device_id:` (#970) so the calling device can drop its own echo.

  Duplicate ids collapse to a single delete; `deleted` counts distinct live
  notes this call deleted.
  """
  @spec batch_delete_notes(map(), map(), [String.t()], keyword()) ::
          {:ok, %{deleted: non_neg_integer()}}
          | {:error, {:not_found, String.t()} | :batch_too_large | term()}
  def batch_delete_notes(user, vault, ids, opts \\ [])

  def batch_delete_notes(_user, _vault, [], _opts), do: {:ok, %{deleted: 0}}

  def batch_delete_notes(_user, _vault, ids, _opts)
      when is_list(ids) and length(ids) > @max_batch_request,
      do: {:error, :batch_too_large}

  def batch_delete_notes(user, vault, ids, opts) when is_list(ids) do
    ids = Enum.uniq(ids)

    # Loaded, not only there: the shown paths and the broadcasts below decrypt.
    with {:ok, user} <- Crypto.ensure_dek_loaded(user) do
      # Gated (Vaults.SeqGate): concurrent batches to one vault queue without
      # a pool connection instead of waiting on the vault lock inside one.
      {:ok, result} =
        SeqGate.with_tenant(user.id, vault.id, fn ->
          # kind filter: folder-marker rows share the notes table but have
          # nil path_hmac and their own delete API — a marker id here must
          # read as not_found, not tombstone the marker + crash on encode64.
          # Tombstones are read too: an already-deleted id is a no-op.
          {rows, moved} =
            from(n in scoped(user, vault),
              where: n.id in ^ids and n.kind == "note",
              select:
                {struct(n, @note_meta_fields), WalkSql.named_probe(type(^vault.id, Ecto.UUID))}
            )
            |> Repo.all()
            |> Enum.unzip()

          moved? = Enum.any?(moved)

          found = MapSet.new(rows, & &1.id)

          case Enum.find(ids, &(not MapSet.member?(found, &1))) do
            nil -> tombstone_batch(user, vault, Enum.filter(rows, &is_nil(&1.deleted_at)), moved?)
            missing -> {:error, {:not_found, missing}}
          end
        end)

      case result do
        {:ok, %{deleted: deleted, notes: notes, seq: seq}} ->
          after_batch_delete(user, vault, notes, seq, opts)
          {:ok, %{deleted: deleted}}

        {:error, _} = err ->
          err
      end
    end
  end

  defp tombstone_batch(_user, _vault, [], _moved?), do: {:ok, %{deleted: 0, notes: [], seq: nil}}

  defp tombstone_batch(user, vault, notes, moved?) do
    live_ids = Enum.map(notes, & &1.id)

    # Release M: a note with no stored path (release N's shape) is
    # tombstoned at its shown path (`keyless_cols/3`); its index job names
    # that path's key.
    keyless = keyless_shown(user, notes)

    # Jobs insert inside the txn, so a failure rolls them back with the
    # tombstones; before the seq bump, so the vault lock does not cover them.
    # insert_all trades Enqueue.enqueue's per-job telemetry for one statement
    # (insert_all raises on error).
    _ =
      notes
      |> Enum.map(&(keyless_key(user, keyless, &1) |> delete_note_index_job()))
      |> Jobs.insert_chunked()

    :ok = stop_rooms_after_commit(live_ids)

    seq = Engram.Vaults.next_seq!(vault.id)
    now = DateTime.utc_now()

    notes = Enum.map(notes, &%{&1 | path: keyless[&1.id] || &1.path})
    {notes, formats} = lock_delete_rows(notes)
    {bare, keyed} = Enum.split_with(notes, &(&1.kind == "note" and is_nil(&1.path_hmac)))

    # One shared timestamp for every tombstone — the seq feed orders by
    # (seq, id), so same-stamp runs are harmless.
    tombstone = [
      deleted_at: now,
      updated_at: now,
      seq: seq,
      embed_hash: nil,
      dense_indexed_hash: nil
    ]

    keyed_ids = Enum.map(keyed, & &1.id)

    {updated, _} =
      from(n in Note, where: n.id in ^keyed_ids and is_nil(n.deleted_at))
      |> IndexState.update_all(set: tombstone)

    # A keyless note: its shown path's columns in its tombstone statement
    # (one per such note, none before release N).
    {updated, bare} =
      Enum.reduce(bare, {updated, []}, fn note, {count, acc} ->
        cols = keyless_cols(user, note, formats)

        {n, _} =
          from(n in Note, where: n.id == ^note.id and is_nil(n.deleted_at))
          |> IndexState.update_all(set: tombstone ++ cols)

        {count + n, [Map.merge(note, Map.new(cols)) | acc]}
      end)

    by_id = Map.new(bare, &{&1.id, &1})
    notes = Enum.map(notes, &Map.get(by_id, &1.id, &1))

    # In a vault holding a folder moved without a cascade only (the probe
    # rode the read): their shown paths (`Location.put_paths/3`), written to
    # the rows that sat under such a folder.
    notes = if moved?, do: repath_batch!(user, notes, formats, seq, now), else: notes

    # After the vault lock (canonical order: vaults, then usage_meters).
    :ok = UsageMeters.dec_notes_count(user.id, updated)
    {:ok, %{deleted: updated, notes: notes, seq: seq}}
  end

  defp repath_batch!(user, notes, formats, seq, now) do
    shown = notes |> decrypt_stored!(user) |> then(&Location.put_paths(user, &1))
    path_of = Map.new(shown, &{&1.id, &1.path})
    repath_shown!(user, Enum.map(notes, &%{&1 | path: path_of[&1.id]}), formats, seq, now)
  end

  defp after_batch_delete(_user, _vault, [], _seq, _opts), do: :ok

  defp after_batch_delete(user, vault, notes, seq, opts) do
    # Release every deleted note's claim, for the same reason delete_note/4
    # does — and at N scale. A stale entry naming a dead note is not just
    # `unresolved` noise: Identity.claim/3 refuses that path for every LIVE
    # note forever, even though the rows are free.
    _ = ReleaseIndexEntries.enqueue(user.id, vault.id, Enum.map(notes, & &1.id))

    # Post-commit: same per-note delete events clients already handle.
    # Meta rows decrypt cheaply (path envelope only — no content).
    broadcast_opts = [seq: seq, origin_device_id: opts[:origin_device_id]]
    zipped = notes |> Crypto.decrypt_notes_batch(user) |> Enum.zip(notes)

    Enum.each(zipped, fn
      {{:ok, note}, raw} ->
        broadcast_change(user.id, vault.id, "delete", note.path, raw.id, broadcast_opts)

      {{:error, reason}, raw} ->
        # The tombstone committed; only the broadcast is lost. Fail LOUD in
        # logs so a corrupt path envelope doesn't vanish silently — other
        # devices reconcile on their next pull via the seq feed.
        Logger.error(
          "batch_delete broadcast skipped: undecryptable path envelope",
          Metadata.with_category(:error, :crypto,
            user_id: user.id,
            vault_id: vault.id,
            note_id: raw.id,
            reason: Metadata.safe_reason(reason)
          )
        )
    end)
  end

  # Single builder (`DeleteNoteIndex.job/2`) shared by delete_note/3,
  # batch_delete_notes/3, the folder-delete cascade and OrphanSweep, so an
  # arg change cannot drift between sites (silently orphaning Qdrant points).
  defp delete_note_index_job(note), do: DeleteNoteIndex.job(note)

  @doc """
  Atomic batch move. Each note in `ids` is moved into the folder identified
  by `target_folder_id` (a folder-marker row's id, scoped to the caller's
  user + vault).

  Semantics:

  - **Rows are all-or-nothing; CLAIMS are not.** Every failure this function can
    detect — a missing or cross-vault id, a missing target marker, a
    destination collision in the rows or in the map, two ids targeting one path
    — is detected BEFORE anything is committed, so the ordinary failure modes
    move nothing. What cannot be rolled back is the CRDT claim: it is the
    commit (`docs/context/crdt-identity-authority.md`), so if a row write still
    fails after validation passed (a race, a lost fence), the rows revert and
    the claim stands. That case is counted as `:orphan_claim` and converged by
    a `ProjectVaultIndex` pass rather than left silent.
  - Returns `{:ok, %{moved: n}}` on success (n = `length(ids)`).
  - Returns `{:error, {:not_found, id}}` for a missing or cross-vault note id,
    or for a missing target folder marker (with `id == target_folder_id`).
  - Returns `{:error, {:conflict, id}}` when the destination path is already
    taken by another note in the same vault.

  Empty list short-circuits to `{:ok, %{moved: 0}}` without opening a
  transaction or resolving the marker.

  At most `Engram.Batch.batch_request_max/0` ids
  (`{:error, :batch_too_large}` above it): the rows move in one transaction
  under the vault lock. Broadcasts and room stops wait for that transaction's
  commit (`Repo.transaction_after_commit/1`), so a batch that rolls back
  announces nothing.
  """
  @spec batch_move_notes(map(), map(), [String.t()], String.t() | {:path, String.t()}) ::
          {:ok, %{moved: non_neg_integer()}}
          | {:error, {:not_found | :conflict, String.t()} | term()}
  def batch_move_notes(_user, _vault, [], _target_folder_id), do: {:ok, %{moved: 0}}

  def batch_move_notes(_user, _vault, ids, _target)
      when is_list(ids) and length(ids) > @max_batch_request,
      do: {:error, :batch_too_large}

  # Move into a folder given by PATH. No marker is required — a "derived" folder
  # exists purely as a path on its notes. `folder == ""` means the vault root.
  def batch_move_notes(user, vault, ids, {:path, folder})
      when is_list(ids) and is_binary(folder) do
    with {:ok, folder} <- PathSanitizer.sanitize_target(folder),
         {:ok, user} <- Crypto.ensure_dek_loaded(user) do
      move_notes_claimed(user, vault, ids, folder)
    end
  end

  def batch_move_notes(user, vault, ids, "root") when is_list(ids) do
    batch_move_notes(user, vault, ids, {:path, ""})
  end

  def batch_move_notes(user, vault, ids, target_folder_id)
      when is_list(ids) and is_binary(target_folder_id) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, folder} <- explicit_folder_path(user, vault, target_folder_id, dek) do
      move_notes_claimed(user, vault, ids, folder)
    else
      {:error, :not_found} -> {:error, {:not_found, target_folder_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Shared move loop (runs inside a transaction): move each id into
  # `target_folder` (a path), rolling the whole batch back on the first failure.
  # validate_move_targets wraps a path collision as {:error, {:conflict, id}};
  # the bare :not_found from the inner get_note_by_id is tagged with its id here.
  # Three phases, and the ORDER is the correctness argument.
  #
  # The map is the authority for paths and a claim is the commit
  # (docs/context/crdt-identity-authority.md), but a CRDT op cannot join a
  # Postgres transaction — so a claim CANNOT be rolled back. The old shape
  # claimed inside the per-id loop, which meant a batch failing on id 7 had
  # already committed 1-6 in the authority: the rows rolled back, and the next
  # projection run moved them anyway. The API reported a failed batch that then
  # happened regardless.
  #
  # So: resolve every id first (nothing committed yet), then claim the whole
  # batch in ONE atomic call, then derive the rows. Every failure mode that can
  # abort the batch is detected before anything is committed.
  #
  # Resolve, validate and claim all run OUTSIDE the row transaction, which is
  # not a style choice. `Identity` reaches Postgres through `Repo.with_tenant`,
  # and that JOINS an in-flight transaction — so claiming inside would make the
  # snapshot write roll back with a failed batch while the live-room write
  # survived. The same call would have different durability depending on
  # whether the user happens to have a socket open.
  defp move_notes_claimed(user, vault, ids, target_folder) do
    # The gate is taken BEFORE the claim: a claim cannot be rolled back, so a
    # batch the gate would shed must not have claimed anything. The gate holds
    # no connection, so resolving and claiming under it costs the pool nothing.
    SeqGate.with_vault(vault.id, fn ->
      with {:ok, moves} <- resolve_moves(user, vault, ids, target_folder),
           :ok <- validate_move_targets(user, vault, moves),
           :ok <- claim_moves(user, vault, moves),
           # Test seam (nil outside tests): claimed, rows not yet moved.
           :ok <- interleave_hook(:batch_move_claimed) do
        apply_claimed_moves(user, vault, moves)
      end
    end)
  end

  # A transaction that owns the after-commit queue: the per-note renames'
  # broadcasts and room stops wait for THIS commit, not each nested
  # with_tenant's return. Past the claim, ANY failure (a refused row, a request
  # DB bound shed, a raise, an exit) rolled every row back, so the claims are
  # undone, each only if still ours: a batch that answered an error must not
  # move later through projection.
  defp apply_claimed_moves(user, vault, moves) do
    with_claim_undo(user, vault, moves, fn ->
      Repo.transaction_after_commit(fn ->
        refs = ensure_move_folders!(user, vault, moves)
        moved = apply_moves(user, vault, moves, refs)
        # Test seam (nil outside tests): the last point before commit.
        :ok = interleave_hook(:batch_move_applied)
        moved
      end)
    end)
  end

  # Runs `fun` (a transaction whose claims `moves`, `[{note, claimed_path}]`,
  # were made before it), then settles the moved notes' index entries onto
  # their committed rows (`with_settle/4`).
  defp with_claim_undo(user, vault, moves, fun) do
    entries = for {note, path} <- moves, note.path != path, do: {note.id, note.path, path}
    with_settle(user, vault, entries, fun)
  end

  # Runs `fun` (a row transaction whose claims were made before it), then
  # settles each `{note_id, pre_path, claimed_path}` onto its committed row,
  # whatever `fun` did: returned, failed, raised, exited or threw. The one
  # after-transaction step of every server claimant (folder ops, batch note
  # move, `rename_note/5`, the crdt_create relocate); `Identity.settle/4` has
  # the argument for why it is enough.
  defp with_settle(_user, _vault, [], fun), do: fun.()

  defp with_settle(user, vault, entries, fun) do
    result =
      try do
        fun.()
      catch
        kind, reason ->
          settle_claims(user, vault, entries, kind)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    settle_claims(user, vault, entries, settle_why(result))
    result
  end

  defp settle_why({:error, reason}), do: reason
  defp settle_why(_ok), do: :committed

  # Bounds one serialized index step (its row read and path decrypts run inside
  # it, holding the room's queue).
  @settle_chunk 500

  # Never raises and never changes the caller's result. A chunk whose settle
  # fails is retried by a job (`SettleIndexEntries`), NOT by projection:
  # projection converges rows to the index, so after a failed op it would
  # execute the move the API just refused.
  defp settle_claims(user, vault, entries, why) do
    entries
    |> Enum.chunk_every(@settle_chunk)
    |> Enum.each(&settle_chunk(user, vault, &1, why))
  end

  defp settle_chunk(user, vault, entries, why) do
    # Test seam (nil outside tests): the transaction is done, not yet settled.
    :ok = interleave_hook(:claims_settle)
    allowed = Map.new(entries, fn {id, pre, claimed} -> {id, [pre, claimed]} end)

    case settle_index(user, vault, Map.keys(allowed), &(&2 in Map.fetch!(allowed, &1))) do
      :ok -> :ok
      error -> settle_later(user, vault, entries, {why, error})
    end
  rescue
    _ -> settle_later(user, vault, entries, {why, :settle_raised})
  catch
    kind, _ -> settle_later(user, vault, entries, {why, kind})
  end

  @doc """
  `Identity.settle/4` for `note_ids`, reading their committed rows inside the
  index step. Shared by the inline settle and `SettleIndexEntries`.
  """
  @spec settle_index(map(), map(), [String.t()], (String.t(), String.t() -> boolean())) ::
          :ok | {:error, term()}
  def settle_index(user, vault, note_ids, allowed?),
    do: Identity.settle(user, vault.id, committed_paths(user, vault, note_ids), allowed?)

  @doc """
  `Identity.dedupe/4` for `seen` (`%{note_id => [path]}`), a chunk per index
  step. Stops at the first chunk that fails; the next projection run retries.
  """
  @spec dedupe_index(map(), map(), %{String.t() => [String.t()]}) :: :ok | {:error, term()}
  def dedupe_index(user, vault, seen) do
    seen
    |> Enum.chunk_every(@settle_chunk)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      chunk = Map.new(chunk)

      case Identity.dedupe(user, vault.id, chunk, committed_paths(user, vault, Map.keys(chunk))) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The live rows' paths, read when the index step calls it.
  defp committed_paths(user, vault, note_ids) do
    fn ->
      {:ok, by_id} = get_note_meta_by_ids(user, vault, note_ids)
      for {id, note} <- by_id, do: {id, note.path}
    end
  end

  defp settle_later(user, vault, entries, reason) do
    :telemetry.execute(
      [:engram, :crdt, :index_claim],
      %{count: 1, entries: length(entries)},
      %{op: :claim, route: :orphan, phase: :orphan_claim}
    )

    Logger.error(
      "crdt index settle failed, retrying by job: #{Metadata.safe_reason(reason)}",
      Metadata.with_category(:error, :sync, user_id: user.id, vault_id: vault.id)
    )

    Engram.Workers.SettleIndexEntries.enqueue(user, vault.id, entries)
  rescue
    _ -> :ok
  end

  # One meta read for the whole batch (was one transaction per id).
  defp resolve_moves(user, vault, ids, target_folder) do
    with {:ok, by_id} <- get_note_meta_by_ids(user, vault, ids) do
      case Enum.find(ids, &(not Map.has_key?(by_id, &1))) do
        nil ->
          {:ok,
           Enum.map(ids, fn id ->
             note = Map.fetch!(by_id, id)
             {note, move_target(note, target_folder)}
           end)}

        missing ->
          {:error, {:not_found, missing}}
      end
    end
  end

  defp move_target(note, ""), do: Path.basename(note.path)
  defp move_target(note, folder), do: Path.join(folder, Path.basename(note.path))

  # Same reason `claim_rename/5` checks the row: `Identity.claim/3` only sees
  # collisions recorded in the MAP, and until a client populates it the rows are
  # where collisions actually live. A target held by a note that is NOT itself
  # moving would otherwise be discovered at the row — after the claim committed,
  # leaving that path permanently unclaimable.
  #
  # Movers are excluded because they are all leaving their current paths in this
  # same batch; a genuine collision between two movers is caught by
  # `Identity.claim/3`'s duplicate-target refusal.
  defp validate_move_targets(user, vault, moves) do
    real_moves = Enum.reject(moves, fn {note, new_path} -> note.path == new_path end)

    # Movers are only the notes whose rows ACTUALLY move. Building this from all
    # `moves` was a real bug: a note already sitting at the target path is a
    # no-op, claims nothing, and never vacates — but it was still excluded from
    # the collision scan, so it suppressed the conflict for a DIFFERENT note
    # targeting its path.
    #
    #   A at "t/n.md", B at "y/n.md", batch-move both into "t"
    #   → A is a no-op; B targets "t/n.md" which A holds
    #   → A was in `movers`, so no collision was reported
    #   → B's claim committed, B's row write hit A and rolled back
    #   → "t/n.md" permanently unclaimable, and deleting A later makes
    #     projection perform the move the API rejected
    movers = MapSet.new(real_moves, fn {note, _new_path} -> note.id end)

    case note_ids_at(user, vault, Enum.map(real_moves, fn {_note, path} -> path end)) do
      {:error, reason} ->
        {:error, reason}

      held ->
        real_moves
        |> Enum.find_value(fn {note, new_path} ->
          case Map.get(held, new_path) do
            nil ->
              nil

            id when id == note.id ->
              nil

            other ->
              if MapSet.member?(movers, other), do: nil, else: {:error, {:conflict, note.id}}
          end
        end)
        |> Kernel.||(:ok)
    end
  end

  # Row validation + claim for a folder cascade. `claims` is where each note
  # ends up, `moves` every step that takes it there. A target held by ANY other
  # live note is a conflict, including one that is itself moving, as for
  # attachments (`Attachments.move_pairs/5`): the change feed would carry a live
  # row and a tombstone for one path at one seq, and a device that applies the
  # tombstone last deletes the live note's file; the link rewrite would take a
  # link to the second note for one to the first.
  defp claim_cascade(user, vault, claims, moves) do
    with nil <- MoveClash.find(claims, moves),
         held when is_map(held) <-
           note_ids_at(user, vault, Enum.map(claims, fn {path, _id} -> path end)),
         true <- Enum.all?(claims, fn {path, id} -> Map.get(held, path, id) == id end) do
      Identity.claim(user, vault.id, claims)
    else
      {:error, _} = err -> err
      _collision -> {:error, :conflict}
    end
  end

  defp claim_moves(user, vault, moves) do
    claims =
      moves
      |> Enum.reject(fn {note, new_path} -> note.path == new_path end)
      |> Enum.map(fn {note, new_path} -> {new_path, note.id} end)

    Identity.claim(user, vault.id, claims)
  end

  # `index: :skip` because claim_moves/3 already committed the whole batch in
  # the authority.
  #
  # A failure here is now genuinely exceptional — resolve, validate and claim
  # have between them ruled out missing ids, row collisions and intra-batch
  # duplicates. What remains is a race or a lost fence, and it leaves an orphan
  # claim that `rename_note/5` counts and enqueues projection for.
  # Every distinct target folder of the batch, resolved once, before the
  # per-note renames (vault seq lock first, like the writers).
  defp ensure_move_folders!(user, vault, moves) do
    folders =
      for {note, new_path} <- moves, note.path != new_path, uniq: true do
        new_path |> PathSanitizer.sanitize() |> Helpers.extract_folder()
      end

    {:ok, refs} =
      Repo.with_tenant(user.id, fn ->
        :ok = Engram.Vaults.lock_seq!(vault.id)
        refs = Rows.ensure_all!(user, vault.id, folders, root: true)
        refs
      end)

    refs
  end

  defp apply_moves(user, vault, moves, refs) do
    Enum.reduce_while(moves, %{moved: 0}, fn {note, new_path}, acc ->
      case rename_note(user, vault, note.path, new_path, index: :skip, folder_refs: refs) do
        {:ok, _} ->
          {:cont, Map.update!(acc, :moved, &(&1 + 1))}

        {:error, reason} ->
          # The claim for the WHOLE batch already committed in `claim_moves/3`;
          # apply_claimed_moves/3 undoes it once this rolls back.
          tagged = if reason == :conflict, do: {:conflict, note.id}, else: reason
          {:halt, Repo.rollback(tagged)}
      end
    end)
  end

  @doc false
  # The resolve-then-count-then-check shape all three create paths share. Was
  # copy-pasted at each of them, which is three places for the ordering below to
  # be got wrong independently.
  #
  # `extra` is how many ADDITIONAL rows the operation inserts beyond the first:
  # batch upsert passes `to_insert - 1`, the single-note paths pass 0.
  #
  # THE ORDER IS LOAD-BEARING. `check_limit/3` answers `:ok` for an unmetered
  # plan without ever reading the count, so `limit_enforced?/2` gates the COUNT
  # rather than the reverse — otherwise every Starter/Pro create pays a
  # `usage_meters` aggregate and discards it (#1502).
  #
  # Best-effort, not a hard guarantee: read-then-insert is non-atomic, so
  # concurrent creates can land slightly over. A hard cap needs a conditional
  # `UPDATE ... WHERE notes_count < limit` gating the insert.
  defp check_notes_cap(user, extra \\ 0) do
    if Billing.limit_enforced?(user, :notes_cap) do
      current = UsageMeters.notes_count(user.id)

      case Billing.check_limit(user, :notes_cap, current + extra) do
        :ok ->
          :ok

        # Free-tier launch §4.5 — carry the resolved limit + current count back
        # to the controller so the 402 body can populate them.
        {:error, :limit_reached} ->
          {:error, {:notes_cap_reached, Billing.cap(user, :notes_cap), current}}
      end
    else
      :ok
    end
  end

  # Resolve the note by id (ownership + cross-vault check) and delegate to
  # rename_note/4 with the recomposed path. rename_note takes the OLD path
  # string, sanitizes the new path, and pre-checks the unique
  # (user, vault, path_hmac) constraint, surfacing {:error, :conflict}
  # instead of crashing on a Postgrex unique_violation.
  @changes_page_max_limit 500

  # The rows the op-log feed serves: every note row with a seq except folder
  # rows. One definition for the page and for its head (`feed_head_seq/2`).
  defp feed_rows(user, vault), do: feed_rows(scoped(user, vault))

  defp feed_rows(query),
    do: from(n in query, where: not is_nil(n.seq) and n.kind != "folder")

  @doc """
  The highest seq `list_changes_by_seq/4` can serve, or 0. Lower than the
  vault's `change_seq` whenever its last bump was a folder row. One index seek.
  """
  @spec feed_head_seq(map(), map()) :: non_neg_integer()
  def feed_head_seq(user, vault) do
    Repo.one(from(n in feed_rows(user, vault), order_by: [desc: n.seq], limit: 1, select: n.seq)) ||
      0
  end

  @doc """
  Seq-cursor change feed: rows with `(seq, id) > (after_seq, after_id)`,
  ordered by `(seq, id)`, paginated.

  Unlike the retired timestamp feed (`list_changes_page/4`, removed with
  `GET /notes/changes`) this carries the full note change set including
  tombstones (no `deleted_at` filter), so deletes and renames all flow
  through the unified seq-feed pull. Folder-marker
  rows (`kind == "folder"`) are EXCLUDED (#976): they carry `path: nil`,
  which crashed tombstone apply on pre-#216 plugins, and clients sync
  markers via the dedicated folder-marker endpoint, never this feed.
  Per-vault `seq` is monotonic and unique, so `(seq, id)` is a stable keyset
  that never loses or duplicates rows across pages.

  Options:

    * `after_id:` — the keyset tiebreak id from the previous page's `next`
      (the `id` component); required to resume mid-`seq`, harmless otherwise.
    * `limit:` — page size, clamped to 1..#{@changes_page_max_limit}
      (default #{@changes_page_max_limit}).
    * `fields: :meta` — skip the content column + its decrypt; entries carry
      `content_hash` and `content: nil`.

  Each change_map carries an extra `:seq` key. Returns
  `{:ok, %{changes: [...], has_more: bool, next: {seq, id} | nil}}`.
  """
  @spec list_changes_by_seq(map(), map(), integer(), keyword()) ::
          {:ok, %{changes: [map()], has_more: boolean(), next: {integer(), binary()} | nil}}
  def list_changes_by_seq(user, vault, after_seq, opts \\ []) when is_integer(after_seq) do
    limit =
      opts
      |> Keyword.get(:limit, @changes_page_max_limit)
      |> min(@changes_page_max_limit)
      |> max(1)

    fields = Keyword.get(opts, :fields, :all)
    after_id = Keyword.get(opts, :after_id)
    max_bytes = Keyword.get(opts, :max_bytes) || page_max_bytes()

    base =
      from(n in feed_rows(user, vault),
        order_by: [asc: n.seq, asc: n.id],
        limit: ^(limit + 1)
      )

    base =
      if after_id do
        # A row comparison, not `seq > s OR (seq = s AND id > i)`: only this
        # form is an index range on (vault_id, seq, id), so a page seeks to its
        # cursor instead of walking the feed from seq 0 (SeqFeedKeysetPlanTest).
        from(n in base,
          where: keyset_gt(n.seq, n.id, after_seq, after_id)
        )
      else
        from(n in base, where: n.seq > ^after_seq)
      end

    {changes, has_more} = serve_feed(user, vault, base, limit, fields, max_bytes, nil)

    # Derived from `changes`, NOT the rows read. The post-resolution trim can
    # drop rows the read still holds, and a cursor taken from the read would
    # then point past them: the client resumes after rows it was never sent
    # and they are skipped permanently. Same shape as the merge watermark in
    # Engram.Sync, one layer down.
    next =
      if has_more do
        last = List.last(changes)
        if last, do: {last.seq, last.id}
      end

    {:ok, %{changes: changes, has_more: has_more, next: next}}
  end

  # compat(plugin): moved_folder_feed - remove when plugin floor reaches WriteStop.s4_plugin/0 (#2523)
  @doc """
  The moved-folder feed: what a plugin older than the S4 one (which learns a
  folder move from `folder_changed` and the manifest's `folders`) needs to
  learn a folder rename or move S5 wrote as ONE folder row
  (`Engram.Folders.WriteStop`). Those notes keep their seq, so the seq feed
  (`list_changes_by_seq/4`) never serves them again; this serves each live
  note in the CURRENT subtree of every folder moved without a cascade at a
  seq past the cursor, as an upsert at its shown path, AT THE FOLDER'S SEQ,
  in id order, through the same page pipeline. The old plugin moves the
  file by id (`moveIfIdRelocated`), as it does for a single-note rename.

  Same cursor and options as `list_changes_by_seq/4` (`after_id:`, `limit:`,
  `fields:`, `max_bytes:`); merged with it by `Engram.Sync` under the same
  watermark. `room:` (a function of the picked folder's seq) answers what is
  left of the page below that seq, `{rows, bytes}`, or `:skip` when nothing
  of it would be sent: decided before any body is read, so one page budget
  covers every feed. A page serves one folder's rows (the first past the cursor that
  has any), in note-id order, resumed by `id > after_id`: 1.39.x builds its
  cursor from the max `(seq, id)` it has seen. A folder moved twice keeps
  its last seq, which covers the earlier one; nested moves serve a note
  twice (an idempotent upsert); a note moved in or out, or edited, since the
  move has its own later row (`seq < folder seq` here).

  A note that died under the folder after the move is served too, as an
  upsert at its tombstone path, to a client with a cursor (see
  `moved_rows/5`), so it moves the file by id before the tombstone trashes
  it, as the cascade's old-path tombstone did.

  Accepted costs, until S6: a first sync's later pages cannot be told from a
  client behind the move, so a first sync also gets those dead-note upserts
  (each file is created, then trashed: a junk trash entry) and pulls each
  live note under a moved folder twice, at its own seq and at the folder's.
  Both are idempotent.

  Cost per page: one range on `folders_moved_seq`, then per folder tried a
  subtree walk (O(subfolders)) and, per leg, a Merge Append
  (`MovedFeedSql.ids/6`: `k + F + R` index entries), then the page read. Nothing
  is written.
  """
  @spec list_moved_changes(map(), map(), integer(), keyword()) ::
          {:ok, %{changes: [map()], has_more: boolean(), next: {integer(), binary()} | nil}}
  def list_moved_changes(user, vault, after_seq, opts \\ []) when is_integer(after_seq) do
    limit =
      opts
      |> Keyword.get(:limit, @changes_page_max_limit)
      |> min(@changes_page_max_limit)
      |> max(1)

    fields = Keyword.get(opts, :fields, :all)
    after_id = Keyword.get(opts, :after_id)
    max_bytes = Keyword.get(opts, :max_bytes) || page_max_bytes()

    {:ok, picked} =
      Repo.with_tenant(user.id, fn ->
        pick_moved({user.id, vault_id(vault)}, after_seq, after_id, limit)
      end)

    case picked do
      nil ->
        {:ok, %{changes: [], has_more: false, next: nil}}

      {folder, ids, later?} ->
        case Keyword.get(opts, :room, fn _seq -> {limit, max_bytes} end).(folder.seq) do
          # Nothing of it would be sent on this page (the caller's other feeds
          # stop below its seq, or fill the page first): no body is read.
          :skip ->
            {:ok, %{changes: [], has_more: true, next: nil}}

          {room, bytes} ->
            serve_moved(
              user,
              vault,
              folder,
              {Enum.take(ids, room + 1), later?},
              room,
              fields,
              bytes
            )
        end
    end
  end

  defp serve_moved(user, vault, folder, {ids, later?}, limit, fields, max_bytes) do
    stamps = Map.new(ids, &{&1, {folder.seq, folder.updated_at}})

    base =
      from(n in feed_rows(user, vault),
        where: n.id in ^ids,
        order_by: [asc: n.id],
        limit: ^(limit + 1)
      )

    {changes, has_more} = serve_feed(user, vault, base, limit, fields, max(max_bytes, 1), stamps)
    has_more = has_more or later?

    next =
      if has_more do
        last = List.last(changes)
        if last, do: {last.seq, last.id}
      end

    {:ok, %{changes: changes, has_more: has_more, next: next}}
  end

  # Folders a moved subtree may hold: the walk's answer cap (the walk itself
  # visits them all, `Rows.descendant_ids/4`).
  @moved_subtree_cap 1_000_000

  @doc """
  The highest seq above `after_seq` at which the moved-folder feed would
  serve a row (`list_moved_changes/4` to a client with a cursor), or 0: a
  moved folder with nothing to serve is never reached by a client's cursor,
  so it must not count toward a feed head (`Engram.Sync.feed_head/3`).
  Inside the caller's tenant transaction. Reads the moved folders past
  `after_seq`, newest first, until one has a row.
  """
  @spec moved_head(map(), Ecto.UUID.t(), integer()) :: non_neg_integer()
  def moved_head(user, vault_id, after_seq) do
    vault_id
    |> Rows.moved_since(after_seq, false, dead: true)
    |> Enum.reverse()
    |> Enum.find_value(0, fn f ->
      if moved_rows({user.id, vault_id}, f, nil, 1, true) != [], do: f.seq
    end)
  end

  # The first moved folder past the cursor with a note to serve:
  # `{folder, note ids in id order (at most limit + 1), dead ids, whether a
  # moved folder follows}`, or nil. A folder with nothing left (every note
  # written since, or the cursor on its last note) falls through to the next
  # one, so the caller never reports more with no row to hold it.
  #
  # Id order inside the folder's seq, resumed by `id > after_id`: a 1.39.x
  # client sends back the max `(seq, id)` it has seen as its cursor
  # (`cursorAdvances`), so any other order stalls it.
  #
  # ponytail: a page tries the moved folders past the cursor in turn (two
  # subtree walks and two Merge Appends each) until one has a row, so a
  # vault whose moved folders were all edited since pays O(moved folders past
  # the cursor) a page. Pruned by a cascade over them (`Rows` resets the
  # bit) and gone at S6.
  defp pick_moved({user_id, vault_id}, after_seq, after_id, limit) do
    folders = Rows.moved_since(vault_id, after_seq, after_id != nil, dead: after_seq > 0)
    last = length(folders) - 1

    folders
    |> Enum.with_index()
    |> Enum.find_value(fn {f, i} ->
      from_id = if f.seq == after_seq, do: after_id

      case moved_rows({user_id, vault_id}, f, from_id, limit + 1, after_seq > 0) do
        [] -> nil
        ids -> {f, ids, i < last}
      end
    end)
  end

  # The first `k` ids `pick_moved/4` serves for folder `f` past `from_id`:
  # its live notes, and (`dead?`, a cursor past 0: a first sync's first page
  # holds no file; its later pages look like a client behind the move, see
  # `list_moved_changes/4`) the notes that died under it after the move, served as
  # upserts at their tombstone path so the client moves the file there by
  # id and the tombstone then trashes it (the cascade's sequence).
  defp moved_rows({user_id, vault_id}, f, from_id, k, dead?) do
    live =
      if f.dead,
        do: [],
        else:
          MovedFeedSql.ids(
            vault_id,
            Rows.descendant_ids(vault_id, f.id, @moved_subtree_cap, user_id: user_id),
            :live,
            f.seq,
            from_id,
            k
          )

    dead =
      if dead? do
        refs =
          Rows.descendant_ids(vault_id, f.id, @moved_subtree_cap, dead: true, user_id: user_id)

        MovedFeedSql.ids(vault_id, refs, :dead, f.seq, from_id, k)
      else
        []
      end

    (live ++ dead) |> Enum.sort() |> Enum.dedup() |> Enum.take(k)
  end

  # The feed page pipeline for `base` (a LIMIT limit + 1 query in the page's
  # order): byte budget, decrypt, stale-body resolution, shown paths, change
  # maps, second budget pass. Returns `{changes, has_more}`.
  #
  # `stamps` (the moved-folder feed, `list_moved_changes/4`): `%{id =>
  # {seq, updated_at}}`, the folder's seq and move time each row is served
  # at instead of its own; `base` is then in id order. nil: each row's own
  # seq, `base` in (seq, id) order.
  defp serve_feed(user, vault, base, limit, fields, max_bytes, stamps) do
    query =
      case fields do
        :meta -> from(n in base, select: struct(n, @note_meta_fields))
        :all -> NoteBody.select_note(base, note_fields_without_crdt())
      end

    # Byte budget. `limit` caps ROWS; nothing capped BYTES, and POST /notes
    # accepts a 10 MB note — so a 500-row page could try to build ~5 GB inside
    # the prod container, OOM the BEAM and take the ECS task down with
    # every other user on it. The budget was sized against the old 820 MB cap
    # and still holds, with headroom, at the current `container_mib`
    # (engram-infra main/envs/prod/ecs.tf).
    #
    # The budget has to bound the READ: trimming after Repo.all would already
    # have transferred and decrypted the rows it was meant to exclude. So the
    # page query cuts itself (`budgeted_page/4`): the stored sizes and their
    # running sum come from the same statement, and a row past the budget is
    # never returned, so its body is never de-TOASTed. (This was a separate
    # probe transaction, 4 round trips per page.)
    #
    # The budget counts the stored text size, or the CRDT state's when the page
    # loads one that is larger (`NoteBody.read_length/1`).
    #
    # The budget bounds the STORED ciphertext read only. Stored size is NOT
    # the plaintext size (format 1 rows are zstd-compressed, so a few KB can
    # inflate to tens of MB); the plaintext budget is enforced incrementally
    # while decrypting, see `decrypt_within_budget/4`.
    #
    # :meta carries no content, so it has no byte hazard and no budget.
    #
    # `chains`: the folder rows the page's live notes are placed by
    # (`Location.chains/1`), in the page's own tenant transaction. The
    # budgeted page statement itself says whether the vault holds a folder
    # moved without a cascade (`Location.moved_column/1`), so the chains are
    # read only then.
    moved = Location.moved_column(vault_id(vault))

    {notes, budget_more, chains} =
      case {fields, max_bytes} do
        {:all, b} when is_integer(b) and b > 0 ->
          budgeted_page(base, user, limit, b, moved, stamps)

        _ ->
          # Unbudgeted (`:meta`, or no byte budget): the chains statement
          # itself probes for a moved folder.
          {:ok, {notes, chains}} =
            Repo.with_tenant(user.id, fn ->
              notes = Repo.all(query)
              {notes, Location.chains(notes)}
            end)

          {notes, false, chains}
      end

    {page, has_more} =
      if length(notes) > limit do
        {Enum.take(notes, limit), true}
      else
        {notes, budget_more}
      end

    {decrypted, budget_cut} = decrypt_within_budget(page, user, fields, max_bytes)
    :ok = Unreadable.confirm!(decrypted, page, user)
    # One folder read for the page, before anything looks at a path (the
    # stale resolution below picks its notes by extension).
    # `with_paths/2` after it: a names ledger reopened between the page's two
    # `Location.on?/0` checks leaves a keyless page with no chains, and a row
    # served with no path is one the cursor passes. No statement when every
    # row has a path.
    decrypted =
      user |> Location.put_paths(decrypted, chains) |> then(&Location.with_paths(user, &1))

    has_more = has_more or budget_cut

    # #1339: `notes.content` is a FAÇADE that materializes at checkpoint, so a
    # note with uncheckpointed ops serves a body that lags — and when it lags
    # all the way to "", the client creates a 0-byte file and pushes the empty
    # hash back. Resolve the authority for exactly those notes, once per page.
    # Interleave point (tests only; the hook is nil everywhere else). A
    # checkpoint committing HERE — after the page SELECT, before resolution —
    # folds the tail into a new snapshot and prunes it. The resolution must
    # therefore re-read the row rather than trust what the page captured, or it
    # rebuilds from a pre-checkpoint snapshot with an empty tail and projects
    # "". See `notes_feed_interleave_test.exs`.
    interleave_hook(:feed_after_page_read)

    resolved = resolve_stale_page(user, decrypted, fields)
    names? = Location.on?()

    # The resolved row replaces the page's copy wholesale, so every field in
    # the emitted change comes from one coherent DB row, EXCEPT `seq`,
    # which stays the page's below because it is the cursor this page is
    # keyed on and moving it would break pagination. So a checkpoint landing
    # mid-page yields post-checkpoint content under a pre-checkpoint seq, and
    # the plugin fences CRDT rows by seq alone. Self-healing: the
    # checkpoint's new seq is above this page's max, so the row is
    # re-delivered on a later page.
    #
    # Live rows are served where their folder row and name put them
    # (`Location.put_paths/2`, one folder read for the page); tombstones keep
    # the path they were deleted at.
    located =
      decrypted
      |> Enum.map(&if(fields == :all, do: Map.get(resolved, &1.id, &1), else: &1))
      |> then(&Location.put_paths(user, &1, chains))
      |> Enum.map(&stamp(&1, stamps))

    changes =
      Enum.zip_with(decrypted, located, fn note, resolved_note ->
        resolved_note
        |> change_map(fields)
        |> Map.merge(Location.wire_fields(resolved_note, names?))
        |> Map.put(:seq, stamped_seq(note, stamps))
      end)

    # Second budget pass, on what the page ACTUALLY carries.
    #
    # The pre-read probe measures pg_column_size(content_ciphertext) — the
    # FAÇADE. `resolve_stale_page` then replaces that content with the body
    # rebuilt from the CRDT doc, and for the notes it exists to fix the façade is
    # "" while the entire body lives in the tail (genesis_insert_bare writes
    # content: ""). So the probe scores a genesis page at ~0 bytes, waves all 500
    # rows through, and resolution inflates them to their real size afterwards —
    # the exact page blow-up the budget exists to prevent, arriving by the one
    # route the probe cannot see. Not a corner case: it is #1339's primary shape.
    #
    # Resolution has already run by here, so this does not save that work (it is
    # chunked by @resolve_chunk, which bounds its own peak). What it bounds is
    # the frame — the Elixir term, its JSON encoding and the transport buffer,
    # which is where the multiple lives.
    trim_to_budget(changes, has_more, fields, max_bytes)
  end

  defp stamped_seq(note, nil), do: note.seq
  defp stamped_seq(note, stamps), do: stamps |> Map.fetch!(note.id) |> elem(0)

  # The move time, when later than the note's own: the plugin drops an
  # id-keyed move whose time is older than the last one it applied for that
  # id (`moveIfIdRelocated`), and the cascade this row replaces stamped now.
  # A note that died after the move (`pick_moved/4`) is served as an upsert
  # at its tombstone path: the client moves the file there by id, and the
  # tombstone, at its own later seq, then trashes it.
  defp stamp(note, nil), do: note

  defp stamp(note, stamps) do
    {_seq, at} = Map.fetch!(stamps, note.id)
    # A stripped dead note (`HardDelete.strip_rows!/2`) has no body: served
    # live here, it carries "" as a rename tombstone does, never null.
    note = %{note | deleted_at: nil, content: note.content || ""}

    if note.updated_at && DateTime.compare(at, note.updated_at) != :gt,
      do: note,
      else: %{note | updated_at: at}
  end

  # Trim an already-built page to the byte budget, reporting whether anything
  # was dropped. Mirrors count_within_budget's first-row rule: one oversized
  # note ships alone rather than producing an empty page the feed can never
  # drain past.
  @doc false
  # Also `Engram.Sync`'s merged page, which joins two budgeted feeds.
  def trim_to_budget(changes, has_more, :all, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    kept =
      changes
      |> Enum.reduce_while({[], 0}, fn change, {acc, used} ->
        size = byte_size(change[:content] || "")

        cond do
          acc == [] -> {:cont, {[change], size}}
          used + size > max_bytes -> {:halt, {acc, used}}
          true -> {:cont, {[change | acc], used + size}}
        end
      end)
      |> elem(0)
      |> Enum.reverse()

    {kept, has_more or length(kept) < length(changes)}
  end

  def trim_to_budget(changes, has_more, _fields, _max_bytes), do: {changes, has_more}

  # Decrypts the page row by row against the PLAINTEXT budget and stops at the
  # first row that does not fit, so the decrypt peak is the budget plus one row
  # whatever the stored (possibly compressed) sizes were. Same rule as
  # count_within_budget: the first row always ships, however large, so one huge
  # note syncs alone instead of stranding the feed. Returns {decrypted,
  # cut?}; rows after the cut are never decrypted and are re-served next page.
  defp decrypt_within_budget(page, user, :all, max_bytes)
       when is_integer(max_bytes) and max_bytes > 0 do
    start = System.monotonic_time(:microsecond)

    {kept, _used, cut} =
      Enum.reduce_while(page, {[], 0, false}, fn row, {acc, used, _cut} ->
        # One row at a time: no per-row telemetry. One event per page below.
        note = decrypt_for_feed(row, user)
        size = byte_size(note.content || "")

        if acc != [] and used + size > max_bytes,
          do: {:halt, {acc, used, true}},
          else: {:cont, {[note | acc], used + size, false}}
      end)

    # Same event shape as Crypto.measure_decrypt_batch/3 (count = rows actually
    # decrypted, including the one that overflowed). Skipped for an empty page,
    # like its count-zero rule.
    decrypted_count = length(kept) + if(cut, do: 1, else: 0)

    if decrypted_count > 0 do
      :telemetry.execute(
        [:engram, :crypto, :decrypt_batch],
        %{count: decrypted_count, duration_us: System.monotonic_time(:microsecond) - start},
        %{kind: :notes}
      )
    end

    {Enum.reverse(kept), cut}
  end

  defp decrypt_within_budget(page, user, _fields, _max_bytes) do
    notes =
      page
      |> Crypto.decrypt_notes_batch(user)
      |> Enum.zip(page)
      |> Enum.map(fn
        {{:ok, note}, _row} -> note
        {{:error, reason}, row} -> unopened!(row, user, reason)
      end)

    {notes, false}
  end

  # A feed row, or what can be served of it when its text does not open
  # (`Unreadable`). A key that cannot be loaded fails the page here
  # (`Unreadable.closed!/3`); `Unreadable.confirm!/3` then decides on the page
  # whether the note is damaged or the key is wrong.
  defp decrypt_for_feed(row, user) do
    case Crypto.maybe_decrypt_note_fields(row, user) do
      {:ok, note} -> note
      {:error, reason} -> unopened!(row, user, reason)
    end
  end

  defp unopened!(row, user, reason) do
    :ok = Unreadable.closed!(row, user, reason)
    Unreadable.without_body(row, user)
  end

  # Default ceiling on the note content one catch-up page may carry. 4 MB keeps
  # a typical vault a single page (a 316-note real vault measured 1.5 MB) while
  # holding the worst case to ~4 MB per in-flight page instead of ~5 GB. The
  # frame is copied about three times on the way out (Elixir term, JSON string,
  # transport buffer), so the live cost is a small multiple of this, not this.
  @default_page_max_bytes 4 * 1024 * 1024

  @doc false
  # The feed page byte budget, shared with `Engram.Sync`'s merged page.
  def page_max_bytes do
    Application.get_env(:engram, :sync_page_max_bytes, @default_page_max_bytes)
  end

  # The next page (up to `limit + 1` rows of `base`), cut at the byte budget
  # (`budget_cut/5`), and whether the budget (not the row limit) is what
  # stopped it.
  defp budgeted_page(base, user, limit, max_bytes, moved, stamps) do
    # The moved-folder feed serves one folder's notes at its one seq, in id
    # order: a first key constant over the page (its vault) keeps the cut so.
    ord1 = if stamps, do: dynamic([n], n.vault_id), else: dynamic([n], n.seq)

    {rows, total, _spent, chains} =
      budget_cut_rows(
        base,
        ord1,
        note_fields_without_crdt(),
        user,
        max_bytes,
        moved,
        &Location.page_chains/1
      )

    notes = Enum.map(rows, &elem(&1, 0))
    fits = length(notes)
    {notes, fits <= limit and total > fits, chains}
  end

  # ONE statement for a byte-budgeted read of `base` (a notes query, maybe
  # LIMITed) in the order (`ord1`, id): a NARROW pass (id, order, stored
  # content size; `octet_length` reads varlena headers, nothing is
  # de-TOASTed) takes the running sum of the sizes over that order, and the
  # rows are kept while it stays within `max_bytes`. The first row always
  # ships, however large (a catch-up page of zero rows with has_more never
  # drains; a read of one huge note returns it). The sum only grows, so the
  # cut is a prefix. Only the kept ids are then joined back for `fields`, so
  # only kept rows' bodies are read; the window buffers narrow rows only.
  #
  # Returns `{rows, total, spent, aside}`: the kept rows in order, how many
  # `base` matched, the kept rows' summed stored size, and `aside`'s result.
  #
  # `extra` (`select_map` extras) is read in the same statement: the kept
  # rows come back as `{note, extras}`. `aside` runs on the raw kept rows
  # inside the same tenant transaction (the feed's `Location.chains/1`), its
  # result returned fourth.
  defp budget_cut_rows(base, ord1, fields, user, max_bytes, extra, aside \\ fn _ -> nil end) do
    sized =
      base
      |> NoteBody.join()
      |> select([n], %{id: n.id})
      |> select_merge(^%{ord1__: ord1, size__: NoteBody.read_length(fields)})

    windowed =
      from(p in subquery(sized),
        windows: [w: [order_by: [asc: p.ord1__, asc: p.id]]],
        select: %{
          id: p.id,
          ord1__: p.ord1__,
          run__: over(sum(p.size__), :w),
          rn__: over(row_number(), :w),
          total__: over(count(p.id))
        }
      )

    kept = from(w in subquery(windowed), where: w.run__ <= ^max_bytes or w.rn__ == 1)

    query =
      from(n in Note,
        join: k in subquery(kept),
        on: k.id == n.id,
        order_by: [asc: k.ord1__, asc: n.id]
      )
      |> NoteBody.select_map(
        fields,
        Map.merge(extra, %{
          run__: dynamic([_, k], k.run__),
          total__: dynamic([_, k], k.total__)
        })
      )

    {:ok, {rows, aside}} =
      Repo.with_tenant(user.id, fn ->
        rows = Repo.all(query)
        {rows, aside.(rows)}
      end)

    {total, spent} = Enum.reduce(rows, {0, 0}, fn row, _ -> {row.total__, row.run__} end)
    keys = [:run__, :total__ | Map.keys(extra)]
    {Enum.map(rows, &NoteBody.to_note(&1, keys)), total, spent, aside}
  end

  @doc """
  The live notes at `paths` (at most a few dozen; MCP `get_notes`), in ONE
  statement while their stored content fits `max_bytes` (the first always
  does). Returns `[{path, fetch}]` in `paths` order, where `fetch.()`
  decrypts the note on demand (so a caller holds one plaintext at a time:
  stored sizes are compressed, plaintext can be far larger), or answers
  `nil` for a path with no live note and `:over_budget` for a note past the
  budget, which is not read.

  The cut in that statement is a prefix (`budget_cut/3`). A call whose
  notes do not all fit then continues greedily, as the per-path reads did: a
  note past the budget is skipped and a smaller one after it still ships if
  it fits. That costs two more statements, only on overflow: one narrow read
  of the unread paths' ids and stored sizes, one read of the notes the
  greedy pass picks. Each runs in a tenant block; inside an MCP tool call
  (one tenant transaction) all three share it.

  Each path's own read used to make a 20-path call 20 statements.
  """
  @spec get_notes_within(map(), map(), [String.t()], pos_integer()) ::
          [{String.t(), (-> Note.t() | nil | :over_budget)}]
  def get_notes_within(user, vault, paths, max_bytes) do
    # A key that does not load raises: nil says that the note does not exist.
    case Crypto.filter_key_or_nil!(user) do
      nil -> Enum.map(paths, &{&1, fn -> nil end})
      filter_key -> notes_within(user, vault, paths, filter_key, max_bytes)
    end
  end

  defp notes_within(user, vault, paths, filter_key, max_bytes) do
    hmacs = Enum.map(paths, &Crypto.hmac_field(filter_key, &1))
    ids? = Keys.ids?()
    named? = Location.named?(user.id, vault_id(vault))
    at = &Location.at_any(user, filter_key, vault_id(vault), &1, ids?, named?)

    base = from(n in live_notes(user, vault, ids?), where: ^at.(paths))

    ord =
      dynamic(
        [n],
        coalesce(
          fragment("array_position(?, ?)", type(^hmacs, {:array, :binary}), n.path_hmac),
          ^keyless_ord(user, filter_key, vault, paths)
        )
      )

    # No CRDT state unless the note has a tail: nothing on the render path reads
    # it, and every kept note stays referenced for the whole call. The tail (and
    # the state it replays on) rides in the same statement: `get_notes` serves
    # the current text (`current_note/3`), and a second read would break the
    # statement budget of this hot path.
    {rows, total, spent, _} =
      budget_cut_rows(
        base,
        ord,
        note_fields_without_crdt(),
        user,
        max_bytes,
        batch_tail_columns()
      )

    notes = Enum.map(rows, &elem(&1, 0))
    asked = asked_paths(filter_key, paths, hmacs, named?)
    key = path_key_of(user, filter_key, notes, asked)
    read = keyed(rows, &key.(elem(&1, 0)), &batch_row/1)

    {{held, named}, over} =
      if total > length(notes) do
        ctx = %{
          ids?: ids?,
          at: at,
          key: &path_key_of(user, filter_key, &1, asked),
          read: Enum.map(notes, & &1.id)
        }

        past_the_cut(user, vault, Enum.zip(paths, hmacs), read, spent, max_bytes, ctx)
      else
        {read, MapSet.new()}
      end

    # The note that holds a path answers it, then a budget miss, and only
    # then a note whose folder and name put it there.
    Enum.zip_with(paths, hmacs, fn path, hmac ->
      cond do
        is_map_key(held, hmac) -> {path, serve(user, held[hmac], path)}
        MapSet.member?(over, hmac) -> {path, fn -> :over_budget end}
        is_map_key(named, hmac) -> {path, serve(user, named[hmac], path)}
        true -> {path, fn -> nil end}
      end
    end)
  end

  # A keyless row's place in the request (it has no `path_hmac`), so the
  # budget cut keeps request order and the first asked note always fits: by
  # its name, or, where two asked paths share a name, by name and folder row
  # (`Location.name_folder_keys/4`, one folder read, only then).
  defp keyless_ord(user, filter_key, vault, paths) do
    names = Enum.map(paths, &Name.hmac(filter_key, Name.of_path(&1)))

    uniq = Enum.uniq(paths)

    if uniq |> Enum.uniq_by(&Name.of_path/1) |> length() == length(uniq) do
      dynamic([n], fragment("array_position(?, ?)", type(^names, {:array, :binary}), n.name_hmac))
    else
      keys = Location.name_folder_keys(user, filter_key, vault_id(vault), paths)
      # An unresolved folder holds no note: an empty key matches no row.
      keys = Enum.map(paths, &Map.get(keys, &1, <<>>))

      dynamic(
        [n],
        fragment(
          "array_position(?, ? || uuid_send(?))",
          type(^keys, {:array, :binary}),
          n.name_hmac,
          n.folder_ref_id
        )
      )
    end
  end

  # Shown at the path that found it (`decrypt_at/3`), as `get_note/3` is:
  # a note found by its folder row and name under a folder moved without a
  # cascade still stores its old path. The served note drops its stored
  # body (`content_ciphertext`) once it is decrypted: nothing on the render
  # path reads it, and while the caller renders the note (escaping its body
  # allocates about the body's size again) a collection can then free it.
  # A note whose text does not decrypt is `:unreadable`, so the call still
  # answers the others.
  defp serve(user, {note, tail}, path) do
    fn ->
      case Crypto.maybe_decrypt_note_fields(note, user) do
        {:ok, decrypted} ->
          decrypted = Location.found_at(decrypted, path)
          current_note(user, %{decrypted | content_ciphertext: nil}, tail)

        {:error, reason} ->
          :ok = Unreadable.closed!(note, user, reason)
          :ok = Unreadable.confirm!([%{note | unreadable: true}], [note], user)
          :unreadable
      end
    end
  end

  # `{held, named}`: each row by the path it is shown at (`path_key_of/4`):
  # held at its stored key, a name hit at a derived one, so a name hit never
  # displaces a holder. A row shown at no asked path answers nothing.
  defp keyed(rows, key, value \\ & &1) do
    Enum.reduce(rows, {%{}, %{}}, fn row, acc ->
      v = value.(row)

      Enum.reduce(key.(row), acc, fn
        {:held, k}, {held, named} -> {Map.put(held, k, v), named}
        {:named, k}, {held, named} -> {held, Map.put(named, k, v)}
      end)
    end)
  end

  # The paths no read note holds, in request order: each note there not
  # read yet that still fits the budget (stored sizes, `spent` so far) is
  # read; the rest are over budget. Returns `{held, named}` with the read
  # notes merged in, and the over-budget HMACs.
  defp past_the_cut(user, vault, pairs, {held, named}, spent, max_bytes, ctx) do
    %{ids?: ids?, at: at, key: key, read: read_ids} = ctx

    unread_pairs =
      for {_path, hmac} = p <- pairs, not is_map_key(held, hmac), uniq: true, do: p

    unread = Enum.map(unread_pairs, &elem(&1, 1))

    sizes =
      from(n in live_notes(user, vault, ids?),
        where: ^at.(Enum.map(unread_pairs, &elem(&1, 0))),
        where: n.id not in ^read_ids
      )
      |> NoteBody.join()
      |> select([n], map(n, ^@located_fields))
      |> select_merge(^%{size: NoteBody.read_length(note_fields_without_crdt())})

    {:ok, rows} = Repo.with_tenant(user.id, fn -> Repo.all(sizes) end)
    {by_path, by_name} = keyed(rows, key.(rows))
    by_unread = Map.merge(by_name, by_path)

    {pick, over, _spent} =
      Enum.reduce(unread, {[], MapSet.new(), spent}, fn hmac, {pick, over, spent} ->
        case by_unread do
          %{^hmac => %{size: size, id: id}} when spent + size <= max_bytes ->
            {[id | pick], over, spent + size}

          %{^hmac => _} ->
            {pick, MapSet.put(over, hmac), spent}

          _ ->
            {pick, over, spent}
        end
      end)

    read =
      if pick == [] do
        []
      else
        {:ok, notes} =
          Repo.with_tenant(user.id, fn ->
            from(n in live_notes(user, vault, ids?), where: n.id in ^pick)
            |> NoteBody.select_map(note_fields_without_crdt(), batch_tail_columns())
            |> Repo.all()
          end)

        notes
      end

    pairs = Enum.map(read, &NoteBody.to_note(&1, @tail_keys ++ @tail_state_keys))
    key_of = key.(Enum.map(pairs, &elem(&1, 0)))
    {fresh_held, fresh_named} = keyed(pairs, &key_of.(elem(&1, 0)), &batch_row/1)

    {{Map.merge(held, fresh_held), Map.merge(fresh_named, named)}, over}
  end

  # What `get_notes_within/4` keys a row by: the path hashes it answers,
  # so it lands on every path it was asked for.
  #
  # With names off or no moved folder (`asked` nil, `Location.named?/2`)
  # and names not the only address, its stored `path_hmac`: the lookup was
  # by stored key, so every row has one. Once names are the only address
  # (`Location.names_only?/0`) the lookup is by name, and `named?` is only
  # the moved-folder probe: a keyless row (no `path_hmac`, release N's
  # write shape) is found there too, so `asked` is always built.
  # With them on, a row read by its path (`Location.derivable?/1` false) is
  # at its stored path too. A row read by its folder and name matched SOME
  # asked path with its name; when its stored path is asked and no other
  # asked path has that name, that is the one (writers still cascade in S3,
  # so this is every row, and nothing more is read). Otherwise (its stored
  # path is stale, or two asked paths share the name) only those rows get
  # their path derived (`Location.paths/2`, one folder read, and only in
  # a vault with a folder moved without a cascade).
  defp asked_paths(filter_key, paths, hmacs, named?) do
    if named? or Location.names_only?(),
      do: %{
        hmacs: MapSet.new(hmacs),
        names: Enum.frequencies_by(paths, &Name.hmac(filter_key, Name.of_path(&1)))
      }
  end

  defp path_key_of(_user, _filter_key, _rows, nil), do: &[{:held, &1.path_hmac}]

  defp path_key_of(user, filter_key, rows, %{hmacs: hmacs, names: names}) do
    paths =
      rows
      |> Enum.filter(fn row ->
        Location.derivable?(row) and
          (not MapSet.member?(hmacs, row.path_hmac) or Map.get(names, row.name_hmac, 0) > 1)
      end)
      |> case do
        [] -> %{}
        moved -> Location.paths(user, moved)
      end

    # A row answers only the path it is shown at (`Location.shown_path/3`'s
    # rule): its derived path when it has one, else its stored path. A
    # moved row's stored key is its OLD path: answering it too served one
    # note at two paths (e2e run 44284939927, MCP get_notes with both). A
    # derived path another row holds by its stored key answers that row,
    # but only a row shown at its stored key holds it: a stale key (a
    # folder swap leaves one at another row's shown path) holds nothing.
    held =
      for row <- rows,
          path = paths[row.id],
          not is_binary(path) or Crypto.hmac_field(filter_key, path) == row.path_hmac,
          into: MapSet.new(),
          do: row.path_hmac

    fn row ->
      case paths[row.id] do
        path when is_binary(path) ->
          derived = Crypto.hmac_field(filter_key, path)

          cond do
            derived == row.path_hmac -> [{:held, derived}]
            MapSet.member?(held, derived) -> []
            true -> [{:named, derived}]
          end

        # A keyless row with no derived path is shown at no path.
        _ when is_nil(row.path_hmac) ->
          []

        _ ->
          [{:held, row.path_hmac}]
      end
    end
  end

  # Resolves the authority for every note on this page whose façade lags,
  # returning %{note_id => note}. The value is the freshly-read row with
  # `content` replaced by the resolved body; `content_hash` is left as that row's
  # stored checkpoint hash, so the feed and `/sync/manifest` still agree. Notes
  # absent from the map keep their page row.
  #
  # `fields: :meta` never resolves: its projection does not even select
  # `crdt_state_ciphertext`, and it promises `content: nil` with the row's own
  # `content_hash`.
  defp resolve_stale_page(_user, _notes, :meta), do: %{}

  defp resolve_stale_page(user, notes, :all) do
    # Projectable docs only (`CrdtBridge.projectable?/1`): markdown, and a
    # canvas through its codec (an empty doc serves the façade, `doc_text/4`).
    #
    # Tombstones are excluded in the same pass: they never prune their tail
    # (`delete_note/4` only sets deleted_at; the FK cascade is hard-delete
    # only), so a tombstone would be permanently "stale" — rebuilding a doc on
    # every page that carries it, and shipping a resurrected body on a
    # `deleted: true` row.
    candidates =
      Enum.filter(
        notes,
        &(&1.kind == "note" and not &1.unreadable and CrdtBridge.projectable?(&1.path) and
            is_nil(&1.deleted_at))
      )

    case candidates do
      [] ->
        %{}

      candidates ->
        resolve_stale_candidates(user, candidates)
    end
  end

  # Resolution runs in chunks, each in its own transaction, and each chunk
  # re-reads its rows rather than trusting the page SELECT.
  #
  # It is NOT one snapshot: `Repo.with_tenant` is a plain transaction, so at READ
  # COMMITTED every statement takes its own. What makes the result stable is
  # holding the tail ROWS (fetched with the chunk, replayed from memory) instead
  # of re-querying them, plus degrading to the freshly-read row rather than the
  # page's copy.
  #
  # Both properties are load-bearing. `checkpoint_write` persists the new
  # snapshot and prunes the tail in one transaction, so with a page-captured
  # struct a checkpoint committing between the tail read and the rebuild leaves
  # `replay_tail` with nothing to replay AND a pre-checkpoint snapshot — which
  # for a genesis note whose body lives entirely in the tail projects "". With
  # the hash recomputed to match, the client would accept that as authoritative
  # and write a 0-byte file: #1339 again, through a narrower window. Reading
  # snapshot and tail together closes it.
  #
  # The single transaction also bounds the pool cost. `authoritative_content/2`
  # opens its own `with_tenant` per call, and a folder rename is exactly the
  # event that leaves MANY notes stale at once, so per-note resolution would be
  # hundreds of serial checkouts inside one channel `handle_in` — the shape
  # behind `../engram-workspace/docs/context/crdt-sync-pool-exhaustion-loop-2026-07-09.md`.
  #
  # ponytail: one query + N in-transaction rebuilds per page. When `content`
  # gains a `crdt_head`-style invalidate-on-write flag (BEFORE UPDATE trigger +
  # lazy self-heal), staleness becomes a column read and this collapses. See
  # `docs/context/worker-reads-stale-content-facade.md`.
  defp resolve_stale_candidates(user, candidates) do
    by_id = Map.new(candidates, &{&1.id, &1})

    by_id
    |> Map.keys()
    |> Enum.chunk_every(@resolve_chunk)
    |> Enum.reduce(%{}, fn chunk, acc -> Map.merge(acc, resolve_chunk(user, by_id, chunk)) end)
  end

  defp resolve_chunk(user, by_id, ids) do
    {:ok, {fresh_rows, tails}} =
      Repo.with_tenant(user.id, fn ->
        # Fetch the tail ROWS, not a count. Replaying from these buffers is what
        # makes the resolution race-free: `Repo.with_tenant` is a plain
        # transaction, so at READ COMMITTED each statement takes its own
        # snapshot, and re-querying the tail later would let a checkpoint prune
        # it between the fetch and the replay — leaving an empty replay against a
        # snapshot that predates the fold, which for a genesis note projects "".
        # Yjs updates are idempotent and commutative, so replaying rows a
        # checkpoint has since folded in is harmless. Holding them is strictly
        # safer than re-reading them, and it collapses one query per note into
        # one per chunk.
        # Vault-scoped like every other tail read (the DEK-rotation rewrap is the
        # one documented exemption). `ids` is a chunk of this user's notes and
        # can span vaults, so the filter is the chunk's OWN vault set rather
        # than a single id — note_id alone would fold a foreign vault's updates
        # into this note's doc if an id ever appeared in two vaults (#1318).
        chunk_vault_ids =
          ids
          |> Enum.map(&Map.get(by_id, &1))
          |> Enum.reject(&is_nil/1)
          |> Enum.map(& &1.vault_id)
          |> Enum.uniq()

        # Vault-filter ONLY when the candidates actually carried a vault_id.
        # `candidates` can be a partial select, in which case chunk_vault_ids is
        # empty and `l.vault_id in []` matches nothing — silently dropping every
        # tail row and, with it, the room's unfolded ops (caught by #847's
        # stale-fence test). Falling back to the unscoped read is exactly the
        # prior behaviour, never worse.
        tail_query =
          if chunk_vault_ids == [] do
            from(l in CrdtUpdateLog, where: l.note_id in ^ids, order_by: [asc: l.inserted_at])
          else
            from(l in CrdtUpdateLog,
              where: l.note_id in ^ids and l.vault_id in ^chunk_vault_ids,
              order_by: [asc: l.inserted_at]
            )
          end

        tails =
          tail_query
          |> Repo.all()
          |> Enum.group_by(& &1.note_id)

        # Re-read rows that still have a tail OR were captured with an empty
        # façade.
        #
        # The second group is the one an earlier cut missed. A checkpoint
        # committing between the page SELECT and here folds the tail into a new
        # snapshot, materializes the body back into `notes.content` and prunes
        # the tail — so the note stops looking stale, the resolution skips it,
        # and the page's captured façade stands. For a genesis note that façade
        # is "", which is #1339 exactly.
        #
        # This does re-read every genuinely-empty .md note on the page, not only
        # ones that raced a checkpoint — there is no cheaper test, since "was
        # this checkpointed since the SELECT?" is the question the re-read
        # answers. The bound is empty-façade notes, not all notes: a
        # page-captured NON-empty façade is real content at worst one checkpoint
        # old, so it is left alone.
        refresh_ids =
          for n <- ids,
              Map.has_key?(tails, n) or (by_id[n].content || "") == "",
              do: n

        # Nothing to refresh is common (no tail, no empty facade): no query.
        rows =
          if refresh_ids == [],
            do: [],
            else: Repo.all(NoteBody.select_note(from(n in Note, where: n.id in ^refresh_ids)))

        {rows, tails}
      end)

    # Rebuild OUTSIDE the transaction. The race only requires that the note rows
    # and their tail rows be READ together; both are in memory now, and
    # `doc_from_state` + per-row AES decrypt + `Yex.apply_update` + `project_doc`
    # are pure NIF/CPU work with no DB access. Doing them inside would hold a
    # pooled connection across up to @resolve_chunk doc rebuilds on a channel
    # `handle_in` — with N devices in `crdt_catchup_since` at once, that is the
    # pool-exhaustion shape in
    # `../engram-workspace/docs/context/crdt-sync-pool-exhaustion-loop-2026-07-09.md`.
    raw_by_id = Map.new(fresh_rows, &{&1.id, &1})
    # A row still under the name and folder the page saw is at the page's
    # path. Only one that moved since is read again.
    fresh_by_id =
      fresh_rows
      |> decrypt_stored!(user)
      |> Enum.map(&at_page_path(&1, by_id[&1.id]))
      |> then(&Location.with_paths(user, &1))
      |> Map.new(&{&1.id, &1})

    Enum.reduce(Map.keys(raw_by_id), %{}, fn id, acc ->
      case Map.fetch(fresh_by_id, id) do
        {:ok, fresh} ->
          # Re-check the tombstone on the FRESH row: a delete committing between
          # the page SELECT and here would otherwise ship a resurrected body on
          # a `deleted: true` change, which the page-copy filter above cannot
          # see.
          if is_nil(fresh.deleted_at) do
            Map.put(acc, id, resolve_one(user, fresh, raw_by_id[id], Map.get(tails, id, [])))
          else
            acc
          end

        :error ->
          acc
      end
    end)
  end

  defp at_page_path(
         %{path: nil, folder_ref_id: ref, name_ciphertext: name} = fresh,
         %{folder_ref_id: ref, name_ciphertext: name, path: path}
       )
       when is_binary(path),
       do: Location.found_at(fresh, path)

  defp at_page_path(fresh, _page), do: fresh

  # Every path returns a NOTE — the freshly-read one, with `content` replaced by
  # the resolved body where there was one to resolve. Returning the whole row
  # rather than a {content, hash} pair keeps the emitted change coherent: an
  # earlier cut mixed a fresh body with the page's `version`/`updated_at`, so a
  # checkpoint landing mid-page made the feed serve newer bytes under an older
  # version, and the plugin's anti-stale guard (`known >= change.version`)
  # recorded a version that understated the content it held.
  defp resolve_one(user, fresh, row, tail_rows) do
    case Crypto.open_crdt_state!(row, user) do
      # `state` may be nil — a note that has never been checkpointed holds its
      # ENTIRE body in the tail (`genesis_insert_bare` writes content: "",
      # content_hash: nil, no snapshot). That is the primary #1339 shape, so
      # bailing here would serve "" for exactly the notes this exists to fix.
      # `doc_from_state(nil)` returns an empty doc and the tail fills it, which
      # is what `CrdtPersistence.bind/3` does on the write side.
      {:ok, state} ->
        project_resolved(user, fresh, row, state, tail_rows)

      # Degrade to the freshly-read row rather than fail the page. An earlier cut
      # raised here; that was wrong. The feed is keyset-ordered by seq, so one
      # note with an undecodable crdt_state fails identically on EVERY retry — it
      # would wedge the vault's catch-up permanently and crash
      # `crdt_catchup_since` into a rejoin loop. The row is the last good
      # checkpoint: stale, but real content the user wrote. The permanently
      # unreadable case has its own quarantine track in #959. A key that does not
      # load is not that: it raises, and the retry gets the text.
      {:error, reason} ->
        Logger.error(
          "feed: CRDT authority unreadable, serving last checkpoint",
          Metadata.with_category(:error, :sync,
            note_id: row.id,
            user_id: user.id,
            reason_label: Metadata.safe_reason(reason)
          )
        )

        fresh
    end
  end

  defp project_resolved(user, fresh, row, state, tail_rows) do
    case CrdtBridge.doc_from_state(state) do
      {:ok, doc} ->
        applied = CrdtPersistence.apply_tail_rows(doc, user, row.id, tail_rows)
        stored = fresh.content || ""
        # From the feed, `row` is the raw re-read: its path is nil, a canvas
        # projects as "" and `trust_projection?/5` serves the stored body. Kept
        # so on purpose (Engram#3195): a canvas's doc can hold fewer cards than
        # its body, and a plugin with no CRDT channel writes what the feed
        # sends. A GET gets here with a path (`rebuilt_note/3`).
        # Nor is the text a note kept from before it was renamed to a canvas.
        text =
          if is_nil(row.path) and CrdtBridge.shape(fresh.path) == :canvas and
               CrdtBridge.converted_to(doc) == :canvas,
             do: "",
             else: doc_text(doc, state, row.path, stored)

        text = or_board(text, doc, fresh)

        if trust_projection?("feed", row.id, user, {text, applied, tail_rows}, stored),
          do: %{fresh | content: text},
          else: fresh

      {:error, reason} ->
        Logger.error(
          "feed: CRDT doc rebuild failed, serving last checkpoint",
          Metadata.with_category(:error, :sync,
            note_id: row.id,
            user_id: user.id,
            reason_label: Metadata.safe_reason(reason)
          )
        )

        fresh
    end
  end

  # The board in place of a canvas row the feed would send as "" (Engram#3209):
  # one never checkpointed, or whose body was never projected. A plugin with no
  # CRDT channel writes that "" over its file. Only "" is replaced, so no other
  # row changes, and with nothing stored there is no card to lose. A doc with
  # no board, new or emptied by its user, stays "". No query and no second
  # rebuild: one projection of the doc already built, for these rows only.
  defp or_board("", doc, %Note{} = fresh) do
    if unprojected_canvas?(fresh) and not CrdtBridge.blank?(doc, fresh.path),
      do: CrdtBridge.project(doc, fresh.path),
      else: ""
  rescue
    # A board the codec cannot read fails the same way on every retry, and the
    # feed is ordered by seq: a raise here stops the vault's catch-up for good.
    # Not in `resolve_one/4`: a GET shares it, and should fail, not answer "".
    err ->
      Logger.error(
        "feed: canvas board unreadable, serving last checkpoint",
        Metadata.with_category(:error, :sync,
          note_id: fresh.id,
          reason_label: Metadata.safe_reason(err)
        )
      )

      ""
  end

  defp or_board(text, _doc, _fresh), do: text

  # The ONE rule for trusting a tail-replayed projection over the stored
  # facade, shared by the sync feed (`project_resolved/5`) and move_note's
  # no-edit merge (`unedited_merge/3`). `replay` is {text, applied ids, rows}.
  #
  #   * A short replay: a tail row would not decrypt and was logged and
  #     SKIPPED, so the projection is missing ops, non-empty but truncated. A
  #     DEK fault mid-rotation would otherwise ship (or store) a body with the
  #     newest edits missing. Race-free: the caller holds the rows it applied,
  #     so a short replay means a decrypt failed, not that a checkpoint pruned
  #     the tail underneath it. The facade wins, unless it has no body: a
  #     never-checkpointed note keeps its whole body in the tail, and "" is
  #     #1339 (a 0-byte file the client pushes back). A truncated projection is
  #     strictly better: the room heals the missing ops, and a 0-byte file
  #     does not.
  #   * The mirror of `ensure_projection_safe/2`: "" over a facade that holds
  #     a body is pure data loss. The facade wins.
  defp trust_projection?(source, note_id, user, {text, applied, rows}, stored) do
    cond do
      length(applied) < length(rows) ->
        Logger.warning(
          "#{source}: partial CRDT tail replay",
          Metadata.with_category(:warning, :sync,
            note_id: note_id,
            user_id: user.id,
            applied: length(applied),
            tail_rows: length(rows)
          )
        )

        stored == ""

      text == "" and stored != "" ->
        Logger.warning(
          "#{source}: CRDT projection is empty over a non-empty facade, serving the facade",
          Metadata.with_category(:warning, :sync, note_id: note_id, user_id: user.id)
        )

        false

      true ->
        true
    end
  end

  # A live row whose text did not open (`Unreadable`) has no `content` key at
  # all: a client must not take "" or null for the note's new text. A
  # tombstone needs no text and is served as the delete it is.
  defp change_map(%{unreadable: true, deleted_at: nil} = note, fields) do
    %{note | unreadable: false}
    |> change_map(fields)
    |> Map.drop([:content, :content_hash])
    |> Map.put(:unreadable, true)
  end

  # `fields: :meta` promises `content: nil` AND the row's `content_hash` — its
  # projection selects the hash on purpose, and a hash-free feed reads as "every
  # row diverged" to the client.
  defp change_map(note, fields) do
    %{
      id: note.id,
      path: note.path,
      title: note.title,
      folder: note.folder,
      tags: note.tags,
      version: note.version,
      mtime: FileTime.mtime(note),
      content: if(fields == :meta, do: nil, else: note.content),
      content_hash: note.content_hash,
      deleted: not is_nil(note.deleted_at),
      updated_at: note.updated_at,
      parse_status: note.parse_status,
      parse_reason: note.parse_reason
    }
  end

  @doc """
  Returns unique tags across all non-deleted notes for a user.

  The names of `list_tags_with_counts/2`, which it shares a cache entry with.
  """
  @spec list_tags(map(), map()) :: {:ok, [String.t()]}
  def list_tags(user, vault) do
    {:ok, counts} = list_tags_with_counts(user, vault)
    {:ok, Enum.map(counts, & &1.name)}
  end

  @doc """
  Returns the unique OKF `type` values across all non-deleted notes for a user.

  Powers the type suggestions in the search filter panel. `type_hmac` is a
  blind index — it answers "does this note match?" but cannot be enumerated —
  so the inventory has to come from decrypting `type_ciphertext`, the same
  round-trip `list_tags/2` makes for tags.

  Values are normalised through `OkfFields.normalize_type/1` before dedup
  because the HMAC normalises before hashing: `Playbook` and `playbook` are
  ONE filter bucket, so offering both as separate suggestions would show two
  choices that return identical results.

  Unlike `list_tags/2`, this does NOT decrypt once per note. `type_hmac` is a
  deterministic hash of the normalised type, so distinct hmacs are exactly the
  distinct types — `DISTINCT ON` collapses to one representative row per type
  in the database (riding the existing `{user_id, vault_id, type_hmac}` index)
  and only those get decrypted. A 10k-note vault with a dozen types costs a
  dozen decrypts, not ten thousand. The DISTINCT ON still reads every live
  row, so the answer is cached per vault seq (`VaultScanCache`).
  """
  @spec list_types(map(), map()) :: {:ok, [String.t()]}
  def list_types(user, vault) do
    case Crypto.dek_or_nil!(user) do
      dek when is_binary(dek) ->
        # notes_type (vault_id, type_id) is partial on `type_id IS NOT NULL`:
        # only typed notes (about 5%) are read.
        type_col = Keys.col(:type)

        raw = fn ->
          Repo.all(
            from(n in scoped_live(user, vault),
              where: not is_nil(field(n, ^type_col)) and not is_nil(n.type_ciphertext),
              distinct: [asc: field(n, ^type_col)],
              select: {n.id, n.dek_version, n.type_ciphertext, n.type_nonce}
            )
          )
        end

        # Enum.uniq/1 is NOT redundant after the DISTINCT ON. The hmac is keyed
        # by the user's filter key, so rows written either side of a filter-key
        # rotation carry different hmacs for the same logical type and survive
        # the database dedup as separate rows. Normalising and uniq'ing the
        # plaintext collapses them.
        finish = fn rows ->
          rows
          |> Enum.map(fn {id, dv, ct, nonce} ->
            decrypt_envelope!(ct, nonce, dek, Crypto.row_aad(:notes, :type, id, dv))
            |> OkfFields.normalize_type()
          end)
          |> Enum.uniq()
          |> Enum.sort()
        end

        {:ok, VaultScanCache.read(user, vault, :types, raw, finish)}

      nil ->
        {:ok, []}
    end
  end

  @doc """
  Returns unique non-empty folder paths for a user's notes: the folders that hold
  a live note or marker. The same set as `list_folders_with_counts/2`, minus the
  root and the counts.
  """
  @spec list_folders(map(), map()) :: {:ok, [String.t()]}
  def list_folders(user, vault) do
    {:ok, counts} = list_folders_with_counts(user, vault)
    {:ok, for(%{folder: folder} <- counts, folder != "", do: folder)}
  end

  @doc """
  The explicit folders' paths (sorted, decrypted): folders created on purpose,
  which exist while empty. Used by the plugin's GET /folders/explicit consumer
  to maintain its disk-side explicitFolders set. Derived folders (those
  inferred from notes living under a path) are excluded. Read from
  `folders.explicit` (`raw_explicit_folder_rows/2`).
  """
  @spec list_explicit_folders(map(), map()) :: {:ok, [String.t()]}
  def list_explicit_folders(user, vault) do
    case Crypto.dek_or_nil!(user) do
      dek when is_binary(dek) ->
        raw = Repo.with_tenant!(user.id, fn -> raw_explicit_folder_rows(user, vault) end)
        {:ok, raw |> decrypt_explicit_folder_rows(dek) |> Enum.map(& &1.folder) |> Enum.sort()}

      nil ->
        {:ok, []}
    end
  end

  @doc """
  Raw rows for the explicit folders of `vault` (an empty folder a user or
  plugin created, as opposed to one derived from note paths): the live
  `folders` rows flagged `explicit` (`Engram.Folders.Rows.explicit_rows/3`)
  once `Rows.explicit_reads?/0`, else the `kind = 'folder'` marker rows.
  MUST run inside the caller's `Repo.with_tenant/2`; pair with
  `decrypt_explicit_folder_rows/2` outside it (#1211).
  """
  @spec raw_explicit_folder_rows(map(), map()) ::
          {:folders, {[Ecto.UUID.t()], [map()]}} | {:markers, [Note.t()]}
  def raw_explicit_folder_rows(user, vault) do
    # compat: the marker read serves a self-host whose FolderTable ledger is
    # still open; it goes with the marker rows (S6 step 4, phase 3, #2523).
    if Rows.explicit_reads?(),
      do: {:folders, Rows.explicit_rows(user.id, vault.id)},
      else: {:markers, raw_folder_marker_rows(user, vault)}
  end

  @doc "`[%{id, folder}]` from `raw_explicit_folder_rows/2`. Pure: no DB access."
  @spec decrypt_explicit_folder_rows(
          {:folders, {[Ecto.UUID.t()], [map()]}} | {:markers, [Note.t()]},
          binary()
        ) :: [%{id: Ecto.UUID.t(), folder: String.t()}]
  def decrypt_explicit_folder_rows({:folders, {ids, rows}}, dek) do
    paths = Rows.chain_paths(dek, rows, ids)

    warn_explicit_dropped(length(ids) - map_size(paths))

    for {id, path} <- paths, do: %{id: id, folder: path}
  end

  def decrypt_explicit_folder_rows({:markers, markers}, dek),
    do: Enum.map(markers, &(&1 |> hydrate_folder_marker(dek) |> Map.take([:id, :folder])))

  # A row whose name or ancestor chain will not open is left out, as the
  # folder counts leave it out; say so (a count, no ids or names), since an
  # empty folder missing from the list is one the plugin may trash locally.
  defp warn_explicit_dropped(0), do: :ok

  defp warn_explicit_dropped(dropped) do
    Logger.warning(
      "explicit folders: rows whose path did not open left out of the listing",
      Metadata.with_category(:warning, :sync, count: dropped)
    )
  end

  @doc """
  Returns hydrated folder marker rows (kind="folder", non-deleted) for the
  user/vault, with `.folder` decrypted. Structs are sparsely loaded — only
  `.id`, `.folder` and `.folder_hmac` are populated (plus the decrypt
  inputs); callers needing other columns must fetch the row themselves. Used by
  Materialization, a marker WRITER, to compute the existing-marker set.
  Listings read `raw_explicit_folder_rows/2` instead.
  """
  @spec list_folder_markers(map(), map()) :: [Note.t()]
  def list_folder_markers(user, vault) do
    user = user |> Crypto.ensure_user_dek() |> Crypto.unwrap_key!()
    dek = Crypto.dek!(user)
    markers = Repo.with_tenant!(user.id, fn -> raw_folder_marker_rows(user, vault) end)
    decrypt_folder_marker_rows(markers, dek)
  end

  @doc """
  Raw rows for `list_folder_markers/2`. MUST run inside the caller's
  `Repo.with_tenant/2` — pair with `decrypt_folder_marker_rows/2`, which
  does the decrypt work OUTSIDE any transaction (#1211).
  """
  @spec raw_folder_marker_rows(map(), map()) :: [Note.t()]
  def raw_folder_marker_rows(user, vault) do
    # Callers only consume `.id` + `.folder` (hydrated below) — project
    # just the decrypt inputs instead of full rows so a marker-heavy
    # vault doesn't pay for ~20 unused columns per row.
    Repo.all(
      from(n in scoped_live(user, vault),
        where: n.kind == "folder",
        select: %Note{
          id: n.id,
          dek_version: n.dek_version,
          folder_ciphertext: n.folder_ciphertext,
          folder_nonce: n.folder_nonce,
          folder_hmac: n.folder_hmac
        }
      )
    )
  end

  @doc "Decrypts `raw_folder_marker_rows/2`'s rows. Pure — no DB access."
  @spec decrypt_folder_marker_rows([Note.t()], binary()) :: [Note.t()]
  def decrypt_folder_marker_rows(markers, dek) do
    Enum.map(markers, &hydrate_folder_marker(&1, dek))
  end

  @doc """
  Folders with id/name/count/parent_id — the shape both `GET /folders`
  (FoldersController) and `GET /vault/tree` (VaultTreeController) return.
  Shared so the two never drift on parent-path semantics: root and
  top-level folders get `parent_id: nil`, never `""` — a `""` parent_id
  would make the root its own parent if a root marker ever exists, handing
  a cycle to the tree renderer.
  """
  @spec folders_payload(Engram.Accounts.User.t(), map()) :: [map()]
  def folders_payload(user, vault) do
    # Decrypt after the transaction (no connection held across CPU work). No
    # DEK means no notes, as in list_folders_with_counts/2.
    case Crypto.dek_or_nil!(user) do
      dek when is_binary(dek) ->
        cached_folders(user, vault, dek)

      nil ->
        []
    end
  end

  # The one cached folder listing of a vault: `list_folders_with_counts/2` is
  # a view of it, so the two share the read and keep one copy.
  defp cached_folders(user, vault, dek) do
    VaultScanCache.read(
      user,
      vault,
      :folder_counts,
      fn -> raw_folder_count_rows(user, vault) end,
      fn rows ->
        listing = folder_listing(rows, dek)
        combine_folders_payload(listing.counts, listing.explicit)
      end
    )
  end

  @doc """
  Combines `folder_listing/2`'s `counts` and `explicit` into the id/name/count/
  parent_id shape `folders_payload/2` returns. Pure, no DB access. Split out
  so `VaultTreeController` serves the same rule from its own transaction
  (#1211).
  """
  @spec combine_folders_payload([%{folder: String.t(), count: integer()}], [
          %{id: Ecto.UUID.t(), folder: String.t()}
        ]) :: [map()]
  def combine_folders_payload(folders, explicit) do
    id_by_path = Map.new(explicit, fn m -> {m.folder, m.id} end)

    Enum.map(folders, fn f ->
      %{
        id: Map.get(id_by_path, f.folder),
        name: f.folder,
        count: f.count,
        parent_id: Map.get(id_by_path, folder_parent_path(f.folder))
      }
    end)
  end

  @doc """
  Every live `kind == "note"` row in a vault, with `id`, decrypted `path`,
  and both timestamps — the notes leg of `GET /vault/tree`
  (VaultTreeController). Folder markers are excluded: a marker's
  `path_ciphertext` is nil, and `PathCrypto.decrypt!/4` would raise on that
  regardless of what else is in the vault.

  Unlike `Attachments.list_attachments/2`, a row whose path fails AAD-bound
  decrypt is NOT skipped here — it raises. A note silently missing from the
  sidebar reads as data loss to the user, with no code path today that
  degrades a note listing gracefully (only attachments have that
  precedent); a loud 500 is the more honest failure for primary content,
  and the caller still has the per-folder fallback to fall back on. See PR
  #1316 review finding 3.
  """
  @spec list_tree_notes(map(), map()) :: {:ok, [map()]}
  def list_tree_notes(user, vault) do
    rows = Repo.with_tenant!(user.id, fn -> raw_tree_note_rows(user, vault) end)
    dek = Crypto.dek!(user)
    {:ok, decrypt_tree_note_rows(rows, dek)}
  end

  @doc """
  Raw rows for `list_tree_notes/2`. MUST run inside the caller's
  `Repo.with_tenant/2` — pair with `decrypt_tree_note_rows/2`, which does
  the decrypt work OUTSIDE any transaction (holding a DB connection across
  CPU-bound decrypt is the 2026-07-09 CRDT pool-exhaustion shape — see
  #1211). Extracted so `VaultTreeController` can fetch this alongside the
  folder-count/folder-marker/attachment queries in one transaction.
  """
  @spec raw_tree_note_rows(map(), map()) :: [tuple()]
  def raw_tree_note_rows(user, vault) do
    Repo.all(
      from(n in scoped_live(user, vault),
        where: n.kind == "note",
        # uuid_send: the raw 16 bytes the AAD binds, so no per-row
        # Ecto.UUID.dump (a third of the old decrypt pass at 50k rows).
        select:
          {n.id, fragment("uuid_send(?)", n.id), n.dek_version, n.path_ciphertext, n.path_nonce,
           n.created_at, n.updated_at}
      )
    )
  end

  @doc """
  Decrypts `raw_tree_note_rows/2`'s rows. Pure — no DB access. A row in
  `shown` (`Location.listing_paths/2`) is served at its derived path and not
  decrypted (`PathCrypto.listing_paths!/5`); a row with no path at all
  raises, as one whose path will not decrypt does.
  """
  @spec decrypt_tree_note_rows([tuple()], binary(), map()) :: [map()]
  def decrypt_tree_note_rows(rows, dek, shown \\ %{}) do
    # One native call for the whole column (one key schedule, AAD built in
    # Rust). Parallel was measured SLOWER: copying results back to the
    # caller's heap rivals the AES-GCM work.
    Crypto.measure_decrypt_batch(:vault_tree_notes, length(rows), fn ->
      fields = Enum.map(rows, fn {_, raw_id, v, ct, nonce, _, _} -> {raw_id, v, ct, nonce} end)

      paths = PathCrypto.listing_paths!(:notes, Enum.map(rows, &elem(&1, 0)), fields, shown, dek)

      for {{id, _, _, _, _, created, updated}, path} <- Enum.zip(rows, paths),
          do: %{id: id, path: path, created_at: created, updated_at: updated}
    end)
  end

  # nil for top-level ("Projects") and root (""). Joined parent path for
  # nested ("Projects/Engram" -> "Projects").
  defp folder_parent_path(""), do: nil

  defp folder_parent_path(folder) do
    case Rows.parent_path(folder) do
      "" -> nil
      parent -> parent
    end
  end

  @doc """
  Returns the distinct set of cleartext folder paths *implied* by
  non-folder notes (kind="note") in this vault. Folder marker rows are
  intentionally excluded — this is the "where do notes live" view.
  Root ("") is excluded — only non-root parents are returned.

  Each distinct folder row (`folder_ref_id`) is placed by its chain
  (`Rows.paths_by_ids/3`), never by a note's folder envelope (T2d, #2523
  C7): a row whose chain does not open (a dead ancestor, a name that does
  not decrypt) is left out. Plus the drift notes (`drift_note_folders/3`).
  Batch-grade: intended for backfill workflows (`Notes.Materialization`),
  not per-request paths.
  """
  @spec list_folders_implied_by_notes(map(), map()) :: {:ok, [String.t()]}
  def list_folders_implied_by_notes(user, vault) do
    case Crypto.dek_or_nil!(user) do
      dek when is_binary(dek) ->
        # One snapshot (`Repo.with_tenant_snapshot!/2`); the drift first all
        # the same, so a heal between the two reads is seen at READ COMMITTED
        # too (a caller already in a transaction).
        {{refs, current}, {drift, _undecryptable}} =
          Repo.with_tenant_snapshot!(user.id, fn ->
            drift = drift_note_folders(user, vault, dek)

            refs =
              Repo.all(
                from(n in scoped_live(user, vault),
                  # Not the root row's notes (`Rows.root_id/1`): the root is
                  # no implied folder.
                  where:
                    n.kind == "note" and not is_nil(n.folder_ref_id) and
                      n.folder_ref_id != ^Rows.root_id(vault.id),
                  distinct: n.folder_ref_id,
                  select: n.folder_ref_id
                )
              )

            {{refs, Rows.paths_by_ids(dek, vault.id, refs)}, drift}
          end)

        folders = for ref <- refs, path = current[ref], is_binary(path), do: path

        {:ok, Enum.uniq(folders ++ Enum.map(drift, &elem(&1, 1)))}

      nil ->
        {:ok, []}
    end
  end

  @doc """
  Returns tags with counts across all non-deleted notes for a user.

  Tags are envelope-encrypted per note, so the counting happens here, not in
  SQL. But `tags_hmac` is the note's tag list hashed in order, so notes with
  the same hmac list hold the same tags: Postgres groups by it, and one
  representative per distinct tag set is decrypted, weighted by how many
  notes share it. A vault where most notes repeat a few tag sets costs a few
  decrypts, not one per note. Cached per vault seq (`VaultScanCache`).
  """
  @spec list_tags_with_counts(map(), map()) :: {:ok, [%{name: String.t(), count: integer()}]}
  def list_tags_with_counts(user, vault) do
    case Crypto.dek_or_nil!(user) do
      dek when is_binary(dek) ->
        counts =
          VaultScanCache.read(
            user,
            vault,
            :tag_counts,
            fn ->
              Repo.all(
                from(n in scoped_live(user, vault),
                  where: not is_nil(n.tags_ciphertext) and n.tags_hmac != ^[],
                  group_by: n.tags_hmac,
                  select: {
                    fragment(
                      "any_value(ROW(?, ?, ?, ?))",
                      n.id,
                      n.dek_version,
                      n.tags_ciphertext,
                      n.tags_nonce
                    ),
                    count()
                  }
                )
              )
            end,
            &tag_counts_from_sets(&1, dek)
          )

        {:ok, counts}

      nil ->
        {:ok, []}
    end
  end

  # One `{representative row, notes sharing its tag set}` per distinct
  # tags_hmac. Two hmac lists can still hold the same tags (written either
  # side of a filter-key rotation), so the sum is over plaintext names.
  defp tag_counts_from_sets(sets, dek) do
    sets
    |> Enum.reduce(%{}, fn {{id, dv, ct, nonce}, notes}, acc ->
      # A record's fields skip Ecto's type casting, so the uuid is raw bytes.
      aad = Crypto.row_aad(:notes, :tags, Ecto.UUID.load!(id), dv)

      decrypt_envelope!(ct, nonce, dek, aad)
      |> TagsTerm.decode!()
      |> Enum.reduce(acc, fn name, acc -> Map.update(acc, name, notes, &(&1 + notes)) end)
    end)
    |> Enum.map(fn {name, count} -> %{name: name, count: count} end)
    |> Enum.sort_by(& &1.name)
  end

  @doc """
  Returns folders with note counts for a user. Includes root folder (empty string).
  """
  @spec list_folders_with_counts(map(), map()) ::
          {:ok, [%{folder: String.t(), count: integer()}]}
  def list_folders_with_counts(user, vault) do
    case Crypto.dek_or_nil!(user) do
      dek when is_binary(dek) ->
        {:ok, for(f <- cached_folders(user, vault, dek), do: %{folder: f.name, count: f.count})}

      nil ->
        {:ok, []}
    end
  end

  @doc """
  Raw rows for `list_folders_with_counts/2`: SQL-side counts, decrypted by
  `decrypt_folder_count_rows/2`. MUST run inside the caller's
  `Repo.with_tenant/2`. Extracted so `VaultTreeController` can fetch this
  alongside the note/folder-marker/attachment queries in one transaction
  (#1211) WITHOUT losing the SQL-side aggregation.

  The count MUST equal what `list_notes_in_folder/3` returns for the same
  folder (both place a note by its `folder_ref_id`, and a drift note by its
  decrypted folder) — the MCP `list_folders` vs `list_folder` contract (#728).
  Guarded by the "invariant vs list_notes_in_folder/3 (#728)" tests in
  notes_test.exs.
  """
  @spec raw_folder_count_rows(map(), map()) :: [map()]
  def raw_folder_count_rows(user, vault) do
    # ONE statement, so one snapshot whatever the caller's isolation (a heal
    # or a rename committing between two reads could otherwise count a note
    # in neither group or in both, and the cache would keep that under the
    # same seq). A `UNION ALL`, each leg on its own index and
    # decrypted outside Postgres:
    #  * the live notes grouped by `folder_ref_id` (leg 4), the folder ROW
    #    they sit in, on `notes_folder_ref_live_id` (no folder envelope is
    #    touched for them). The NULL group is the root plus the drift; the
    #    root row's group (`Rows.root_id/1`) names the empty path, so the
    #    two root groups sum into one entry;
    #  * the drift notes (`drift_query/2`, leg 1, count 1 each), placed by
    #    their own folder envelope: 0 rows in steady state;
    #  * the vault's folder rows (leg 5; `ref:` is the parent, `count:` 1 when
    #    live), which name those references (a folder's name is one segment,
    #    so a path is assembled from its ancestors). `explicit:` marks the
    #    explicit folders, listed even while empty;
    #  * until `Rows.explicit_reads?/0`, the folder markers' envelopes (leg 3)
    #    say which folders are explicit instead.
    # The root is the NULL group minus the drift: the same rows as the root
    # page of `list_notes_in_folder_page/4`.
    explicit_rows? = Rows.explicit_reads?()
    drift = drift_query(user, vault)
    # compat: goes with the marker rows (S6 step 4, phase 3, #2523).
    markers = drift_select(from(n in scoped_live(user, vault), where: n.kind == "folder"), 3, 0)

    # The order is `notes_folder_ref_live_id`'s own, so that index needs no
    # sort. Grouped without it the planner took `notes_recent_index`, which
    # lacks `folder_ref_id`: one heap fetch per live note, up to the 5 s
    # statement timeout on a cold cache (prod 2026-12-27).
    by_reference =
      from(n in scoped_live(user, vault),
        where: n.kind == "note",
        order_by: [n.vault_id, n.folder_ref_id, n.id],
        select: %{folder_ref_id: n.folder_ref_id}
      )

    groups =
      from(n in subquery(by_reference),
        group_by: n.folder_ref_id,
        select: %{
          leg: fragment("4"),
          id: fragment("NULL::uuid"),
          vault_id: fragment("NULL::uuid"),
          ref: n.folder_ref_id,
          dv: fragment("NULL::int"),
          ct: fragment("NULL::bytea"),
          nonce: fragment("NULL::bytea"),
          count: count(),
          explicit: fragment("false"),
          cascaded: fragment("NULL::boolean"),
          seq: fragment("NULL::bigint")
        }
      )

    folders =
      from(f in Rows.scoped(user.id, vault.id),
        select: %{
          leg: fragment("5"),
          id: f.id,
          vault_id: f.vault_id,
          ref: f.parent_id,
          dv: f.dek_version,
          ct: f.name_ciphertext,
          nonce: f.name_nonce,
          count: fragment("CASE WHEN ? IS NULL THEN 1 ELSE 0 END", f.deleted_at),
          explicit: f.explicit,
          cascaded: f.notes_cascaded,
          seq: f.seq
        }
      )

    by_leg =
      if(explicit_rows?, do: drift, else: union_all(drift, ^markers))
      |> union_all(^groups)
      |> union_all(^folders)
      # Unnamed: a generic plan costs an average tenant and reads leg 5 on
      # `folders_user`, every folder of every vault of the user
      # (`ExplicitReadsTest`, docs/context/notes-generic-plan-mis-pick.md).
      |> Repo.all(prepare: :unnamed)
      |> Enum.group_by(& &1.leg)

    envelopes =
      for %{vault_id: vid} = e <- Map.get(by_leg, 1, []) ++ Map.get(by_leg, 3, []),
          vid == vault.id,
          do: e

    root_id = Rows.root_id(vault.id)

    {folder_rows, live} =
      Map.get(by_leg, 5, [])
      |> Enum.reduce({[], MapSet.new()}, fn f, {rows, live} ->
        live? = f.count == 1

        row = %{
          id: f.id,
          parent_id: f.ref,
          dek_version: f.dv,
          ct: f.ct,
          nonce: f.nonce,
          cascaded: f.cascaded,
          seq: f.seq,
          # On a note's chain (`live_folder_rows/1`): the root row too.
          chain: live?,
          # The root row is no folder a listing shows (`Rows.live_rows/2`).
          live: live? and f.id != root_id,
          explicit: live? and explicit_rows? and f.explicit
        }

        {[%{folder_row: row} | rows], if(live?, do: MapSet.put(live, f.id), else: live)}
      end)

    # A group whose reference names a dead row (none since
    # `folders_release_refs`) is not listed.
    {root, by_ref} =
      Enum.reduce(Map.get(by_leg, 4, []), {0, []}, fn
        %{ref: nil, count: count}, {_, refs} ->
          {count, refs}

        %{ref: ref, count: count}, {root, refs} ->
          entry =
            if ref == root_id, do: %{folder: "", count: count}, else: %{ref: ref, count: count}

          {root, if(MapSet.member?(live, ref), do: [entry | refs], else: refs)}
      end)

    root = root - Enum.count(envelopes, &(&1.leg == 1))

    by_ref ++
      folder_rows ++
      Enum.map(envelopes, fn e ->
        e |> Map.take([:id, :dv, :ct, :nonce, :count]) |> Map.put(:marker, e.leg == 3)
      end) ++
      if(root > 0, do: [%{folder: "", count: root}], else: [])
  end

  @doc "Every live folder row, the root's too, among `raw_folder_count_rows/2`'s rows."
  @spec live_folder_rows([map()]) :: [map()]
  def live_folder_rows(rows), do: for(%{folder_row: %{chain: true} = row} <- rows, do: row)

  @doc "The `counts` of `folder_listing/2`."
  @spec decrypt_folder_count_rows([map()], <<_::256>>) :: [
          %{folder: String.t(), count: integer()}
        ]
  def decrypt_folder_count_rows(rows, dek), do: folder_listing(rows, dek).counts

  @doc """
  Everything a folder listing shows, from `raw_folder_count_rows/2`'s rows
  (one read, each name opened once, each path built once from its parent's):

    * `tree`: every live folder, `Rows.decrypt_tree/2`'s shape;
    * `counts`: `[%{folder, count}]`, sorted: the folders holding a note and
      the explicit ones;
    * `explicit`: `[%{id, folder}]`, the explicit folders.

  A vault of 64,000 folders used to pay the read, the decrypt and the path
  building three times per tree request (prod 2026-12-23). Pure, no DB access.
  """
  @spec folder_listing([map()], binary()) :: %{
          tree: [map()],
          counts: [%{folder: String.t(), count: integer()}],
          explicit: [%{id: Ecto.UUID.t(), folder: String.t()}]
        }
  def folder_listing(rows, dek) do
    tree = Rows.decrypt_tree(dek, for(%{folder_row: %{live: true} = row} <- rows, do: row))
    path_of = Map.new(tree, &{&1.id, &1.path})

    explicit_ids = for %{folder_row: %{explicit: true, id: id}} <- rows, do: id
    explicit = for id <- explicit_ids, path = path_of[id], do: %{id: id, folder: path}
    warn_explicit_dropped(length(explicit_ids) - length(explicit))

    refs = Enum.map(explicit_ids, &%{ref: &1, count: 0})
    {counts, markers} = folder_counts(refs ++ rows, path_of, dek)

    %{tree: tree, counts: counts, explicit: explicit ++ markers}
  end

  # `{counts, the marker rows' [%{id, folder}]}`. A reference the tree does not
  # place (a dead ancestor, a name that will not open) takes the row-by-row
  # walk, which still names it or reports it.
  defp folder_counts(rows, path_of, dek) do
    by_id =
      if Enum.any?(rows, &(is_map_key(&1, :ref) and not is_map_key(path_of, &1.ref))),
        do: for(%{folder_row: row} <- rows, into: %{}, do: {row.id, row}),
        else: %{}

    {entries, memo} =
      Enum.flat_map_reduce(rows, %{}, fn
        %{folder_row: _}, memo ->
          {[], memo}

        %{folder: folder, count: count}, memo ->
          {[{folder, count, nil}], memo}

        %{ref: ref, count: count}, memo when is_map_key(path_of, ref) ->
          {[{Map.fetch!(path_of, ref), count, nil}], memo}

        %{ref: ref, count: count}, memo ->
          # One that will not open is logged (ids only) and left out of the
          # listing: the rest of the vault keeps being served.
          case folder_row_path(ref, by_id, dek, memo) do
            {:ok, path, memo} -> {[{path, count, nil}], memo}
            {:error, memo} -> {[], memo}
          end

        # A drift or marker envelope that will not open is left out (and
        # counted), as the listing leaves it out: the rest of the vault keeps
        # being served.
        %{id: id, dv: dv, ct: ct, nonce: nonce, count: count, marker: marker?}, memo ->
          case Envelope.decrypt(ct, nonce, dek, Crypto.row_aad(:notes, :folder, id, dv)) do
            {:ok, folder} -> {[{folder, count, if(marker?, do: id)}], memo}
            :error -> {[], Map.update(memo, :undecryptable, 1, &(&1 + 1))}
          end
      end)

    if n = memo[:undecryptable],
      do:
        Logger.warning(
          "folder counts: folder envelopes did not decrypt; left out of the listing",
          Metadata.with_category(:warning, :sync, count: n)
        )

    counts =
      entries
      # One folder can arrive twice (a reference group, a drift note, a marker,
      # its explicit flag), so sum by name.
      |> Enum.reduce(%{}, fn {folder, count, _}, acc ->
        Map.update(acc, folder, count, &(&1 + count))
      end)
      |> Enum.map(fn {folder, count} -> %{folder: folder, count: count} end)
      |> Enum.sort_by(& &1.folder)

    {counts, for({folder, _, id} when id != nil <- entries, do: %{id: id, folder: folder})}
  end

  # `{:ok, full path, memo}` for the folder row `id`, assembled from its
  # ancestors' segment names, or `{:error, memo}` when a name in the chain (or
  # the chain itself) is missing or does not open. `memo` caches paths and
  # failures so a bad row is reported once per listing.
  defp folder_row_path(id, by_id, dek, memo, depth \\ 0) do
    case memo do
      %{^id => {:ok, path}} ->
        {:ok, path, memo}

      %{^id => :error} ->
        {:error, memo}

      _ ->
        folder_row_path_uncached(id, by_id, dek, memo, depth)
    end
  end

  # The first folder on a chain that cannot be read is reported; everything
  # below it is marked failed silently, so a bad row with K children logs once.
  defp folder_row_path_uncached(id, by_id, dek, memo, depth) do
    with %{} = row <- Map.get(by_id, id),
         true <- depth < WalkSql.max_depth() do
      case parent_path(row, by_id, dek, memo, depth) do
        {:ok, parent_path, memo} ->
          case Envelope.decrypt(
                 row.ct,
                 row.nonce,
                 dek,
                 Crypto.row_aad(:folders, :name, id, row.dek_version)
               ) do
            {:ok, name} ->
              path = if parent_path, do: parent_path <> "/" <> name, else: name
              {:ok, path, Map.put(memo, id, {:ok, path})}

            :error ->
              report_undecryptable_folder(id)
              {:error, Map.put(memo, id, :error)}
          end

        {:error, memo} ->
          {:error, Map.put(memo, id, :error)}
      end
    else
      _ ->
        report_undecryptable_folder(id)
        {:error, Map.put(memo, id, :error)}
    end
  end

  defp parent_path(%{parent_id: nil}, _by_id, _dek, memo, _depth), do: {:ok, nil, memo}

  defp parent_path(%{parent_id: parent}, by_id, dek, memo, depth) do
    case folder_row_path(parent, by_id, dek, memo, depth + 1) do
      {:ok, path, memo} -> {:ok, path, memo}
      {:error, memo} -> {:error, memo}
    end
  end

  # Ids only: a folder name is plaintext once opened, and this one did not.
  defp report_undecryptable_folder(id) do
    Logger.error(
      "folder row did not decrypt; its notes are left out of the listing",
      Metadata.with_category(:error, :crypto, row_id: id)
    )

    :telemetry.execute([:engram, :folders, :row_undecryptable], %{count: 1}, %{})
  end

  @doc """
  Most recently updated live notes in `vault`, newest first, metadata only.
  Backs `search_notes` with no query ("what changed recently") and pages
  MCP `resources/list` via `before: {updated_at, id}` (keyset, so a deep page
  costs the same as the first). `notes_recent_index` serves both. `:where`
  narrows it with a dynamic over the note (`Engram.Search.NoteFilter.page/4`).
  """
  @spec list_recent_notes(map(), map(), pos_integer(), keyword()) :: {:ok, [Note.t()]}
  def list_recent_notes(user, vault, limit, opts \\ []) when is_integer(limit) and limit > 0 do
    query =
      from(n in scoped_live(user, vault),
        where: n.kind == "note",
        where: ^Keyword.get(opts, :where, dynamic(true)),
        order_by: [desc: n.updated_at, desc: n.id],
        limit: ^limit,
        select: map(n, ^@note_meta_fields)
      )
      # Whether the vault holds a folder moved without a cascade rides the
      # page read (`Location.moved_column/1`), so an unmoved vault reads no
      # chains: zero extra statements.
      |> select_merge(^Location.moved_column(vault_id(vault)))

    query =
      case Keyword.get(opts, :before) do
        nil ->
          query

        {updated_at, id} ->
          where(
            query,
            [n],
            n.updated_at < ^updated_at or (n.updated_at == ^updated_at and n.id < ^id)
          )
      end

    # A moved vault's folder chains (`Location.chains/1`), so each note is
    # listed where its folder row puts it, not at its stored path. Read in
    # the page's tenant transaction but a second statement: under READ
    # COMMITTED a folder move committing between the two shows the page at
    # the newer location (where the folder now is), never a stale one.
    {:ok, {notes, chains}} =
      Repo.with_tenant(user.id, fn ->
        rows = Repo.all(query)
        notes = Enum.map(rows, &elem(NoteBody.to_note(&1, [:moved__]), 0))
        {notes, Location.page_chains(rows, notes)}
      end)

    # `with_paths/2`: as in `serve_feed/7`.
    shown = Location.put_paths(user, decrypt_stored!(notes, user), chains)
    {:ok, Location.with_paths(user, shown)}
  end

  @doc """
  One page of the non-deleted notes directly in `folder` ("" = root), metadata
  only. Keyset-paged on `id` (the title is encrypted, so SQL cannot order by
  it); each page is sorted by title in BEAM. Options: `:limit` (see
  `Engram.Pager.limit/1`), `:cursor` (a `next_cursor` from the previous page;
  none means the first page), `:fit` (given the page's notes, how many of them
  to keep, at least one; the cursor then resumes after those). `next_cursor` is
  nil on the last page.
  """
  @spec list_notes_in_folder_page(map(), map(), String.t(), keyword()) ::
          {:ok, %{notes: [Note.t()], next_cursor: String.t() | nil}}
          | {:error, :invalid_cursor}
  def list_notes_in_folder_page(user, vault, folder, opts \\ []) do
    limit = Pager.limit(opts[:limit])

    # R9.5: a note is in `folder` by its `folder_ref_id` (`directly_in/4`).
    # The folder's HMAC only binds the cursor.
    case Crypto.dek_or_nil!(user) do
      dek when is_binary(dek) ->
        target_hmac = dek |> Crypto.dek_filter_key_from_bytes() |> Crypto.hmac_field(folder)

        # The cursor is bound to this folder (a short hash of its HMAC, never
        # the path): a cursor from folder A used on folder B would silently
        # skip B's rows with a smaller id.
        scope = Pager.scope({:folder_notes, binary_part(target_hmac, 0, 16)}, user, vault)

        with {:ok, after_id} <- Pager.decode(scope, opts[:cursor]) do
          rows =
            Repo.with_tenant_snapshot!(user.id, fn ->
              # The root never holds drift (it is a non-root folder envelope),
              # so its page reads none.
              drift = if folder == "", do: [], else: placed_drift(user, vault, dek)

              # Metadata projection: every caller serializes summaries (path,
              # title, tags, ...) — content is never returned, so don't fetch
              # or decrypt it.
              query =
                from(n in scoped_live(user, vault),
                  where: n.kind == "note",
                  order_by: [asc: n.id],
                  limit: ^(limit + 1),
                  select: struct(n, @note_meta_fields)
                )

              query = if after_id, do: where(query, [n], n.id > ^after_id), else: query

              # One keyset read per arm, each on its own index range, merged:
              # an `OR` of the arms reads all of them or walks the vault.
              rows =
                directly_in_arms(user, vault, folder, drift)
                |> Enum.flat_map(&Repo.all(where(query, ^&1)))
                |> Enum.sort_by(& &1.id)
                |> Enum.take(limit + 1)

              # Their folder chains, in this snapshot (`Location.chains/1`).
              {rows, Location.chains(rows)}
            end)

          {rows, chains} = rows
          {page, next_cursor} = Pager.paginate(rows, limit, scope, & &1.id)

          # Phase B.4: title is virtual — sort the page by decrypted title in
          # BEAM since SQL can't order by encrypted columns. Pages themselves
          # are id-ordered; a client wanting a global title order sorts the
          # concatenated pages.
          notes =
            page
            |> decrypt_stored!(user)
            |> then(&Location.put_paths(user, &1, chains))

          {notes, next_cursor} = fit_page(notes, next_cursor, scope, opts[:fit])

          {:ok, %{notes: Enum.sort_by(notes, & &1.title), next_cursor: next_cursor}}
        end

      nil ->
        # Mirrors the list_folders (B.2.2) defensive empty: no DEK = no
        # encrypted notes possible = empty result.
        {:ok, %{notes: [], next_cursor: nil}}
    end
  end

  # `notes` are still in cursor (id) order here.
  defp fit_page([_ | _] = notes, next_cursor, scope, fit) when is_function(fit, 1) do
    case Enum.split(notes, fit.(notes)) do
      {_all, []} -> {notes, next_cursor}
      {kept, _rest} -> {kept, Pager.encode(scope, List.last(kept).id)}
    end
  end

  defp fit_page(notes, next_cursor, _scope, _fit), do: {notes, next_cursor}

  # The notes directly in `folder` ("" = the root), as a `where` on a notes
  # query. `drift` MUST be read before this is called (it reads the rows):
  # see `scan_with_drift/3` for why the order matters. Those whose
  # `folder_ref_id` names the live row at `folder`
  # (`notes_folder_ref_live_id`), plus the drift notes (`drift`, `placed_drift/3`) whose
  # envelope says `folder`. The root is a NULL reference that is not drift
  # (the drain predicate's complement within the NULL group), or a
  # reference to the root row, so a page and `raw_folder_count_rows/2`'s
  # root agree. MUST run inside the tenant block.
  defp directly_in(user, vault, folder, drift),
    do:
      user
      |> directly_in_arms(vault, folder, drift)
      |> Enum.reduce(&dynamic(^&2 or ^&1))

  # `directly_in/4` as its disjoint arms, each one index range. The root is
  # two (S6 step 1): the NULL references that are not drift, and the
  # references to the vault's root row (`Rows.root_id/1`), which a writer
  # from step 1b on sets and a previous-release writer does not.
  defp directly_in_arms(_user, vault, "", _drift),
    do: [
      dynamic(
        [n],
        is_nil(n.folder_ref_id) and
          fragment("coalesce(octet_length(?) <= 16, true)", n.folder_ciphertext)
      ),
      dynamic([n], n.folder_ref_id == ^Rows.root_id(vault.id))
    ]

  defp directly_in_arms(user, vault, folder, drift),
    do: [directly_in_folder(user, vault, folder, drift)]

  defp directly_in_folder(user, vault, folder, drift) do
    by_ref =
      case Rows.ids_at(user, vault.id, [folder]) do
        # The usual case, one live row: an equality, costed per folder as the
        # old hash match was. `= ANY($n)` is costed as 10 values, which on a
        # paged `ORDER BY id LIMIT` makes the generic plan walk the primary key.
        [] -> dynamic(false)
        [id] -> dynamic([n], n.folder_ref_id == ^id)
        ids -> dynamic([n], n.folder_ref_id in ^ids)
      end

    case for({id, ^folder} <- drift, do: id) do
      [] -> by_ref
      ids -> dynamic([n], ^by_ref or n.id in ^ids)
    end
  end

  @doc """
  Every non-deleted note directly in `folder`, by draining
  `list_notes_in_folder_page/4`. Unbounded: for callers that must act on the
  whole folder (tests, repair). Request paths page instead.
  """
  @spec list_notes_in_folder(map(), map(), String.t()) :: {:ok, [Note.t()]}
  def list_notes_in_folder(user, vault, folder) do
    {:ok, notes} = drain_folder_pages(user, vault, folder, nil, [])
    {:ok, Enum.sort_by(notes, & &1.title)}
  end

  defp drain_folder_pages(user, vault, folder, cursor, acc) do
    {:ok, %{notes: notes, next_cursor: next}} =
      list_notes_in_folder_page(user, vault, folder, cursor: cursor, limit: Batch.page_max())

    acc = acc ++ notes
    if next, do: drain_folder_pages(user, vault, folder, next, acc), else: {:ok, acc}
  end

  @doc """
  One page (see `list_notes_in_folder_page/4`, same options) of the non-deleted
  notes living directly under the folder identified by `marker_id` (an
  explicit folder's id, as the folder listings hand out). Id-keyed counterpart to
  `list_notes_in_folder_page/4` — used by tree data loaders that already hold a
  folder id and shouldn't have to round-trip cleartext folder paths.

  Returns `{:error, :not_found}` when the id doesn't resolve to a live
  explicit folder owned by `user`/`vault`.
  """
  @spec list_folder_notes_by_id(map(), map(), String.t(), keyword()) ::
          {:ok, %{notes: [Note.t()], next_cursor: String.t() | nil}}
          | {:error, :not_found | :invalid_cursor | term()}
  def list_folder_notes_by_id(user, vault, marker_id, opts \\ []) when is_binary(marker_id) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, folder} <- explicit_folder_path(user, vault, marker_id, dek) do
      list_notes_in_folder_page(user, vault, folder, opts)
    end
  end

  # The path of the explicit folder `id` (`explicit_folder_paths/4`).
  @spec explicit_folder_path(map(), map(), String.t(), binary()) ::
          {:ok, String.t()} | {:error, :not_found}
  defp explicit_folder_path(user, vault, id, dek) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{^uuid => path} <- explicit_folder_paths(user, vault, [uuid], dek) do
      {:ok, path}
    else
      _ -> {:error, :not_found}
    end
  end

  # `%{id => path}` for the explicit folders among `uuids` (cast ids): the
  # id a listing hands out (`raw_explicit_folder_rows/2`). A live explicit
  # folder row once `Rows.explicit_reads?/0`; else, or for an id no such row
  # has, a live folder marker of that id (an id the previous release listed:
  # a marker made after its folder's row keeps its own id, the row its own).
  # An id that is neither is absent. Two primary-key reads plus the chain
  # walk, O(ids x depth).
  defp explicit_folder_paths(_user, _vault, [], _dek), do: %{}

  defp explicit_folder_paths(user, vault, uuids, dek) do
    uuids = Enum.uniq(uuids)

    {{found, rows}, markers} =
      Repo.with_tenant!(user.id, fn ->
        by_row =
          if Rows.explicit_reads?(),
            do: Rows.explicit_rows(user.id, vault.id, uuids),
            else: {[], []}

        # compat: the marker-id read goes with the marker rows (S6 step 4, phase 3, #2523).
        {by_row, folder_markers_by_id(user, vault, uuids -- elem(by_row, 0))}
      end)

    markers
    |> Map.new(&{&1.id, hydrate_folder_marker(&1, dek).folder})
    |> Map.merge(Rows.chain_paths(dek, rows, found))
  end

  defp folder_markers_by_id(_user, _vault, []), do: []

  defp folder_markers_by_id(user, vault, uuids) do
    Repo.all(from(n in scoped_live(user, vault), where: n.id in ^uuids and n.kind == "folder"))
  end

  @doc """
  The cascade: renames a folder by rewriting the path, folder and title of
  every note under it (including subfolders). Returns `{:ok, count}` with
  the number of notes affected.

  Since release Q2 a folder rename or move takes it only to merge into a
  live folder at the target (`Folders.rename/5`, `rename_folder_uncascaded/4`
  returns `{:merge, reason}`); every other one writes one folder row. Its
  engine also serves `batch_move_folders/4` (`Folders.batch_move/4`, by
  marker id), and tests use it as the cascading writer of a release a
  rollback lands on.
  """
  @spec rename_folder(map(), map(), String.t(), String.t()) ::
          {:ok, integer()} | {:error, :conflict | term()}
  def rename_folder(user, vault, old_folder, new_folder) do
    with {:ok, user} <- Crypto.ensure_user_dek(user) do
      rename_folder_gated(user, vault, old_folder, new_folder, nil, nil)
    end
  end

  # The folder-rename UPDATE column set for marker rows (see the per-class
  # sets by `do_rename_folder/6`); the S5 leg rewrites markers too.
  @marker_rename_cols [:folder_ciphertext, :folder_nonce, :folder_hmac]

  # Every column a note's metadata decrypt reads (`lock_delete_rows/1`).
  @envelope_fields Location.select_fields([
                     :dek_version,
                     :title_ciphertext,
                     :title_nonce,
                     :tags_ciphertext,
                     :tags_nonce,
                     :path_ciphertext,
                     :path_nonce,
                     :folder_ciphertext,
                     :folder_nonce,
                     :name_ciphertext,
                     :name_nonce,
                     :type_ciphertext,
                     :type_nonce
                   ])

  @doc """
  S5 of the O(1) folder rename plan (Engram#2523, `Engram.Folders.WriteStop`):
  renames or moves `old_folder` to `new_folder` by updating ONE folder row
  (`Rows.rename/5` with `uncascaded:`) at one seq. No note row is written, no
  tombstone inserted, nothing broadcast per note: every reader derives the
  notes' paths from the folder chain plus their names (`Location`). Since
  release Q2 it is the only folder rename but one: a merge into a live
  folder at the target. Returns:

    * `{:ok, n}`: the row moved; `n` counts the live notes and markers now
      under the new path;
    * `{:bare, n}`: nothing under the path carried a move, so nothing
      moved here: no folder row at `old_folder` and nothing under it (REST
      and MCP answer 404), a folder row with nothing under it (the caller
      moves the row alone, `Folders.move_bare_row/7`), or a no-op (the same
      path: nothing written, `n` counted, the planned claims consumed);
    * `{:merge, reason}`: a live folder holds `new_folder`
      (`new_folder_exists`), or one appeared there during the locked move
      (`merge_raced`). A merge re-points the notes into the target's rows,
      which one folder row cannot do: the caller runs the cascade
      (`rename_folder/4`), which merges, and logs `reason`;
    * `{:refuse, reason}` for a branch it cannot serve (the caller refuses
      the op and logs `reason`, `WriteStop.log_op/5`): `drift` (placed drift in the vault, or under a path with no folder
      row: a drift note the stored-folder filter dropped may still name the
      folder and would move silently; 0 rows in steady state, the drain
      heals it), `not_derivable` (a note under it no reader can derive: a
      stale name stamp or no folder reference), `unkeyed` (a note the
      name-key trigger cannot key), `not_ready` (a move of a folder with
      notes under it while `ready?:` is false,
      `Engram.Folders.WriteStop.on?/0`: a no-op, a folder with no note under
      it and a merge never ask), `raced` (after the scan a note was added or moved
      under it, or a scanned one renamed, moved or deleted: the caller
      re-plans once; an edit to a note's body is not a race);
    * `{:error, term}`.

  A note with no `name_key` yet (written before 20261113100000) has it
  filled first (`key_names/3`): one statement, once per such row.

  Still O(notes under the folder), all reads and CPU, no row writes: the
  scan that decides the above, the `filemeta_v0` re-claim old plugins'
  index room needs (one `Identity.claim`, the plan's condition C5, until
  the vault's index projects from `filemeta_v1`), and the link-rewrite
  targets (ids and HMACs, one `RewriteNoteLinks` chain per 1,000 notes).
  Folder markers under it (explicit folders, O(subfolders)) are still
  rewritten: their writers and readers key on the stored folder path. The
  descendant folder rows are not: the move writes one folder row and reads
  only it (`Rows.rename/5`).

  Runs in the caller's transaction (`Folders.rename/5`).
  """
  @spec rename_folder_uncascaded(map(), map(), String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()}
          | {:bare, non_neg_integer()}
          | {:merge, :new_folder_exists | :merge_raced}
          | {:refuse, atom()}
          | {:error, term()}
  def rename_folder_uncascaded(user, vault, old_folder, new_folder, opts \\ []) do
    old_folder = String.trim_trailing(old_folder, "/")
    new_folder = String.trim_trailing(new_folder, "/")

    with {:ok, user} <- Crypto.ensure_user_dek(user) do
      case plan_uncascaded(user, vault, old_folder, new_folder) do
        # Readiness is about notes: with none under the folder (only
        # explicit-folder markers, keyed by their stored path and rewritten
        # here) no reader has anything to derive.
        {:move, folder_id, notes, markers} ->
          if notes == [] or Keyword.get_lazy(opts, :ready?, &Engram.Folders.WriteStop.on?/0),
            do: move_keyed(user, vault, folder_id, {old_folder, new_folder}, notes, markers),
            else: {:refuse, :not_ready}

        {:same, notes, markers} ->
          same_folder(user, vault, notes, markers)

        other ->
          other
      end
    end
  end

  defp move_keyed(user, vault, folder_id, folders, notes, markers) do
    case key_names(user, vault, notes) do
      :ok ->
        move_folder_row(user, vault, folder_id, folders, notes, markers)

      # A row the trigger cannot key (no name hash): no reader would
      # find it once its stored path goes stale.
      :unkeyed ->
        {:refuse, :unkeyed}
    end
  end

  # What the leg may do: `{:move, folder_id, notes, markers}`, `{:same,
  # notes, markers}` (a no-op), `{:bare, 0}` (nothing to move), `{:merge,
  # :new_folder_exists}` or `{:refuse, reason}`. The decisions are the ones
  # the leg documents.
  defp plan_uncascaded(user, vault, folder, folder) do
    {rows, _drift} = scan_with_drift(user, vault, [folder])
    {markers, notes} = Enum.split_with(rows, &(&1.kind == "folder"))
    {:same, notes, markers}
  end

  defp plan_uncascaded(user, vault, old_folder, new_folder) do
    ids =
      Repo.with_tenant!(user.id, fn ->
        Rows.ids_by_path(user, vault.id, [old_folder, new_folder])
      end)

    if ids[new_folder] != nil,
      do: {:merge, :new_folder_exists},
      else: plan_scanned(user, vault, ids[old_folder], old_folder)
  end

  defp plan_scanned(user, vault, folder_id, old_folder) do
    {rows, drift} = scan_with_drift(user, vault, [old_folder])
    {markers, notes} = Enum.split_with(rows, &(&1.kind == "folder"))

    cond do
      # Nothing under it: nothing moves here (REST's 404 for a path with no
      # row or an empty path-made folder; the wire's bare-row move).
      notes == [] and markers == [] -> {:bare, 0}
      # Rows under a path with no folder row can only be drift notes.
      not is_binary(folder_id) -> {:refuse, :drift}
      not Enum.all?(notes, &uncascadable?/1) -> {:refuse, :not_derivable}
      # Any placed drift in the vault (0 in steady state): a drift row the
      # stored-folder filter dropped may still name this folder by
      # reference, and would move silently.
      drift != [] -> {:refuse, :drift}
      true -> {:move, folder_id, notes, markers}
    end
  end

  defp uncascadable?(note), do: Location.derivable?(note)

  # A rename onto its own path writes nothing. Inside `with_folder_claims/4`
  # the planned step (every note at its own path) is consumed, so the op
  # commits; a direct call claims those same paths (a no-op claim).
  defp same_folder(user, vault, notes, markers) do
    moves = Enum.map(notes, &{&1.path, &1.path, &1.id})

    with :ok <- claim_or_consume(user, vault, moves),
         do: {:bare, length(notes) + length(markers)}
  end

  # Fills `name_key` for any of `notes` that has none (`Name.fill_keys/2`):
  # the by-name lookup must find each of them once its stored path goes
  # stale. A row it cannot key (no name hash, a stale stamp, a lock a writer
  # held) is `:unkeyed`, and the op is refused.
  defp key_names(_user, _vault, []), do: :ok

  defp key_names(user, vault, notes) do
    ids = Enum.map(notes, & &1.id)

    Repo.with_tenant!(user.id, fn ->
      unkeyed =
        Repo.all(
          from(n in Note,
            where: n.vault_id == ^vault.id and n.id in ^ids and fragment("name_key IS NULL"),
            select: n.id
          )
        )

      # One read, and a write and a re-check only when there are unkeyed
      # rows: a vault pays it once per legacy row. The re-check, not the
      # touched count: a row a writer keyed in between is not touched.
      if unkeyed == [] do
        :ok
      else
        _ = Name.fill_keys(Repo, unkeyed)
        still = from(n in Note, where: n.id in ^unkeyed and fragment("name_key IS NULL"))
        if Repo.exists?(still), do: :unkeyed, else: :ok
      end
    end)
  end

  # The planned claims of the folder op in flight (`with_folder_claims/4`).
  @preclaim_key :engram_folder_preclaim

  defp move_folder_row(user, vault, folder_id, {old_folder, new_folder}, notes, markers) do
    old_len = String.length(old_folder)
    relocate = fn path -> new_folder <> String.slice(path, old_len..-1//1) end
    moves = Enum.map(notes, &{&1.path, relocate.(&1.path), &1.id})
    claims = move_claims(moves)

    grouped =
      markers
      |> Enum.map(&{&1, nil, nil, relocate.(&1.folder)})
      |> then(&group_rename_updates(user, &1))

    links =
      Enum.map(notes, fn n ->
        {:note, n.id, old_path_hmac_b64!(user, n.path),
         Base.encode64(Links.basename_hmac(user, Links.basename_key(n.path)))}
      end)

    # C5: the index room's path-keyed map is re-keyed before the row moves.
    # Inside `with_folder_claims/4` (`Folders.rename/5`) that claim was made
    # before the transaction: this leg consumes the planned step once the
    # row moved (a mismatch is `:claims_stale`, which re-plans). The caller
    # undoes the claim on any failure, so only a claim made here is reported.
    preclaimed? = Process.get(@preclaim_key) != nil

    claimed =
      if claims == [] or preclaimed?, do: :ok, else: Identity.claim(user, vault.id, claims)

    orphan = fn reason ->
      _ = unless preclaimed?, do: orphan_claim(user, vault, length(claims), reason)
    end

    with :ok <- claimed,
         {:ok, :ok} <-
           write_claimed(
             {user, vault, folder_id},
             {old_folder, new_folder},
             notes,
             {grouped, links},
             orphan
           ),
         :ok <- if(preclaimed?, do: claim_or_consume(user, vault, moves), else: :ok) do
      # Every row under the folder, markers included (REST and MCP answer
      # 404 for 0).
      {:ok, length(notes) + length(markers)}
    else
      # A folder appeared at the target: the caller runs the cascade, which
      # merges and consumes (or, called directly, re-claims) every note it
      # scans.
      {:ok, {:error, :merge}} ->
        {:merge, :merge_raced}

      # A note under this folder was written after the scan: refused, and
      # the caller re-plans once (`with_folder_claims/4`). A scanned note
      # that moved out or died since keeps the entry this claim gave it:
      # report it, so projection repairs it.
      {:ok, {:error, :raced}} ->
        orphan.(:raced)
        {:refuse, :raced}

      {:ok, {:error, reason}} ->
        # The claim committed but no row moved: report it, as the cascade
        # does (projection converges the map back to the rows).
        orphan.(reason)
        {:error, reason}

      {:error, _} = err ->
        err
    end
  end

  # The row write after a committed claim, reported like the cascade's if it
  # raises (`orphan_claim/4`).
  defp write_claimed({user, vault, folder_id}, folders, notes, {grouped, links}, orphan) do
    write_folder_row(user, vault, folder_id, folders, notes, grouped, links)
  rescue
    e ->
      orphan.(e)
      reraise e, __STACKTRACE__
  end

  # Under the vault seq lock: one seq, then a re-check that nothing under the
  # folder changed since the scan (a note written there since has a higher
  # seq, and so does a scanned note written, moved out or deleted since; such
  # a note would miss the claim and the link targets), then the folder row,
  # the markers, the link chain. Returns `{:ok, :ok}` or `{:ok, {:error, _}}`.
  defp write_folder_row(
         user,
         vault,
         folder_id,
         {old_folder, new_folder},
         notes,
         grouped,
         links
       ) do
    Repo.with_tenant(user.id, fn ->
      seq = Engram.Vaults.next_seq!(vault.id)

      # Test seam (nil outside tests): the folder lock and the seq are held.
      :ok = interleave_hook(:folder_move_locked)

      with false <- raced?(user, vault, old_folder, notes),
           :ok <- Rows.rename(user, vault.id, old_folder, new_folder, uncascaded: seq) do
        legacy = seal_legacy_rows(user, Map.get(grouped, :legacy, []))
        marker_rows = Map.get(grouped, :marker, []) ++ legacy.marker
        BulkRename.update!(marker_rows, @marker_rename_cols, seq, DateTime.utc_now())

        user.id
        |> RewriteNoteLinks.new_for_folder(vault.id, links,
          seq: seq,
          folder_move: RewriteNoteLinks.folder_move_args(user, folder_id, old_folder)
        )
        |> Enqueue.enqueue_all("rewrite_note_links")

        :ok
      else
        true -> {:error, :raced}
        {:error, _} = err -> err
      end
    end)
  end

  # A race is a change to WHERE a note is, never to its body (review of Q2,
  # M1: a content edit or CRDT checkpoint under the folder re-planned, then
  # refused, the move). Two indexed probes, each bounded by the writes since
  # the scan (`seq > max_seq`): a live note under the subtree
  # (`notes_folder_ref_live_id`) the scan did not see (added or moved in),
  # and the scanned notes written since, by primary key: deleted, moved to
  # another folder row, or renamed (its `name_hmac` no longer the scanned
  # name's) is a race; the same folder and name is an edit.
  defp raced?(user, vault, old_folder, notes) do
    max_seq = notes |> Enum.map(& &1.seq) |> Enum.max(fn -> 0 end)
    ids = Enum.map(notes, & &1.id)
    refs = user |> Rows.subtree_refs(vault.id, [old_folder]) |> Enum.map(& &1.id)

    Repo.exists?(
      from(n in Note,
        where:
          n.vault_id == ^vault.id and is_nil(n.deleted_at) and n.kind == "note" and
            n.folder_ref_id in ^refs and n.seq > ^max_seq and n.id not in ^ids
      )
    ) or relocated?(user, notes, ids, max_seq)
  end

  defp relocated?(_user, [], _ids, _max_seq), do: false

  defp relocated?(user, notes, ids, max_seq) do
    case Repo.all(
           from(n in Note,
             where: n.id in ^ids and n.seq > ^max_seq,
             select: {n.id, n.folder_ref_id, n.name_hmac, n.deleted_at}
           )
         ) do
      [] ->
        false

      written ->
        dek = Crypto.dek!(user)
        fk = Crypto.dek_filter_key_from_bytes(dek)
        scanned = Map.new(notes, &{&1.id, &1})

        Enum.any?(written, fn {id, ref, name_hmac, deleted_at} ->
          was = scanned[id]

          deleted_at != nil or ref != was.folder_ref_id or
            name_hmac != Name.hmac(fk, Name.of_path(was.path))
        end)
    end
  end

  # Conflict-gated rename shared by the public entry point (rows = nil →
  # do_rename_folder scans the vault itself) and the batch-move path (rows =
  # the ONE decrypted scan shared across all K markers). Caller must have run
  # `Crypto.ensure_user_dek/1` already.
  defp rename_folder_gated(user, vault, old_folder, new_folder, rows, drift) do
    new_folder = String.trim_trailing(new_folder, "/")

    with :ok <- gate_folder_rename(user, vault, old_folder, new_folder, drift) do
      do_rename_folder(user, vault, old_folder, old_folder <> "/", new_folder, rows)
    end
  end

  defp gate_folder_rename(user, vault, old_folder, new_folder, drift) do
    cond do
      # A folder cannot move into itself or its own subtree (it would become
      # its own ancestor), by path or by row. Refused before anything is read
      # or written: past the claim below, a refusal would leave it committed.
      old_folder != new_folder and
          Repo.with_tenant!(user.id, fn ->
            Rows.check_move(user, vault.id, old_folder, new_folder)
          end) != :ok ->
        {:error, :invalid_path}

      # No-op rename: same folder. Skip the target conflict check so the
      # call is idempotent rather than colliding with itself.
      old_folder == new_folder ->
        :ok

      folder_target_exists?(user, vault, new_folder, drift) ->
        # Pre-check the unique (user, vault, path_hmac) constraint so
        # the caller gets {:error, :conflict} instead of a Postgrex
        # unique_violation crash deeper in the cascade. Matches by
        # folder_hmac (exact match on the immediate folder) — covers
        # the common case of renaming onto a populated folder or an
        # existing folder marker.
        {:error, :conflict}

      true ->
        :ok
    end
  end

  # ---- claiming a folder op BEFORE its transaction ---------------------------
  #
  # `Engram.Folders` runs a rename or batch move as ONE transaction (notes and
  # attachments roll back together, under the folder-write lock). A claim
  # cannot join it (docs/context/crdt-identity-authority.md): inside, the
  # snapshot route rolled back with the caller while the live-room route did
  # not, and the snapshot route held the index fold lock to the commit. So the
  # caller claims first, outside (`claim_folder_rename/4`,
  # `claim_folder_batch_move/4`), then runs its transaction inside
  # `with_folder_claims/4`.
  #
  # Inside, the cascade re-scans under the lock as before and, instead of
  # claiming, CONSUMES the plan: each cascade step's moves must equal the
  # planned step's (so a landing `claim_cascade/4` refuses in the plan cannot
  # appear under the lock either), and every planned step must be consumed
  # before commit (`folder_claims_consumed/0`). A row that appeared or left
  # between the plan and the lock makes the attempt `:claims_stale`: it is
  # settled, re-planned and re-claimed ONCE, and a second disagreement is a `:conflict`. Never a
  # moved row the index did not claim. After the transaction, whatever it did,
  # the moved notes are settled onto their committed rows (`settle_claims/4`,
  # shared with the batch note move and `rename_note/5`): an op the API reports
  # as failed is not executed later by projection, and no op reverts another's
  # committed move.
  #
  # Cost: one more meta scan of the moved subtree, outside the transaction.
  # (`@preclaim_key` is set above `move_folder_row/6`, its first reader.)

  @typedoc "A folder op's claims, made before its transaction."
  @type folder_claims :: %{
          steps: [[{String.t(), String.t(), String.t()}]],
          moves: [{map(), String.t()}]
        }

  @typedoc """
  The caller's own refusals, run on the planned `[{old_folder, new_folder}]`
  pairs before anything is claimed (a refused op must never show clients a
  move and its revert). Its transaction re-checks them under the lock.
  """
  @type precheck :: ([{String.t(), String.t()}] -> :ok | {:error, term()})

  @doc """
  Claims what `rename_folder/4` will move, outside any transaction. Run the
  rename itself inside `with_folder_claims/4`.
  """
  @spec claim_folder_rename(map(), map(), String.t(), String.t(), precheck()) ::
          {:ok, folder_claims()} | {:error, term()}
  def claim_folder_rename(user, vault, old_folder, new_folder, precheck \\ fn _ -> :ok end) do
    new_folder = String.trim_trailing(new_folder, "/")

    with {:ok, user} <- Crypto.ensure_user_dek(user),
         :ok <- gate_folder_rename(user, vault, old_folder, new_folder, nil) do
      rows = fetch_decrypted_live_rows(user, vault, [old_folder])
      claim_planned(user, vault, rows, [{old_folder, new_folder}], precheck)
    end
  end

  @doc """
  Claims what `batch_move_folders/4` will move, outside any transaction. The
  batch's later markers see its earlier moves (in memory, as the batch does).
  """
  @spec claim_folder_batch_move(map(), map(), [String.t()], term(), precheck()) ::
          {:ok, folder_claims()} | {:error, term()}
  def claim_folder_batch_move(user, vault, marker_ids, target, precheck \\ fn _ -> :ok end) do
    with {:ok, user, target_folder, dek} <- resolve_move_target(user, vault, target),
         {:ok, sources} <- resolve_move_folders(user, vault, marker_ids, target_folder, dek) do
      # resolve_move_folders/5 prepends: back to marker order.
      sources = Enum.reverse(sources)
      {rows, drift} = scan_with_drift(user, vault, sources)

      # Each marker's folder as `move_folder_into/6` will read it, after the
      # batch's earlier moves (its own row moves with an ancestor's).
      {pairs, _done} =
        Enum.map_reduce(sources, [], fn source, done ->
          now = Enum.reduce(done, source, fn {o, n}, f -> moved_folder(f, o, n) end)

          new =
            if target_folder == "",
              do: Path.basename(now),
              else: target_folder <> "/" <> Path.basename(now)

          {{now, new}, done ++ [{now, new}]}
        end)

      with :ok <- gate_batch_pairs(user, vault, marker_ids, pairs, drift) do
        claim_planned(user, vault, rows, pairs, precheck)
      end
    end
  end

  # Each marker's rename gate, as `move_folder_into/6` maps it, against the
  # state before the batch; the cascade gates again under the lock.
  defp gate_batch_pairs(user, vault, marker_ids, pairs, drift) do
    marker_ids
    |> Enum.zip(pairs)
    |> Enum.find_value(:ok, fn {id, {old, new}} ->
      case gate_folder_rename(user, vault, old, new, drift) do
        :ok -> nil
        {:error, :conflict} -> {:error, {:conflict, id}}
        {:error, :invalid_path} -> {:error, {:cycle, id}}
      end
    end)
  end

  @doc """
  Claims with `claim_fun` (`claim_folder_rename/4` or
  `claim_folder_batch_move/4`), then runs `fun` (the caller's transaction)
  against those claims, undoing them when it fails, raises or exits.

  A cascade whose locked re-scan disagrees with the plan (a row appeared or
  left in between) is retried ONCE: unclaim, re-plan, re-claim, run again. A
  second disagreement is `{:error, :conflict}`.
  """
  @spec with_folder_claims(
          map(),
          map(),
          (-> {:ok, folder_claims()} | {:error, term()}),
          (-> result)
        ) ::
          result
        when result: {:ok, term()} | {:error, term()}
  def with_folder_claims(user, vault, claim_fun, fun, attempts \\ 2) do
    with {:ok, claims} <- claim_fun.() do
      case run_claimed(user, vault, claims, fun) do
        {:error, :claims_stale} when attempts > 1 ->
          with_folder_claims(user, vault, claim_fun, fun, attempts - 1)

        {:error, :claims_stale} ->
          {:error, :conflict}

        result ->
          result
      end
    end
  end

  defp run_claimed(user, vault, %{steps: steps, moves: moves}, fun) do
    # Test seam (nil outside tests): claimed, transaction not yet open.
    :ok = interleave_hook(:folder_claimed)

    with_claim_undo(user, vault, moves, fn ->
      Process.put(@preclaim_key, steps)

      try do
        fun.()
      after
        Process.delete(@preclaim_key)
      end
    end)
  end

  @doc "`:ok` when the cascade consumed every claimed step; call before commit."
  @spec folder_claims_consumed() :: :ok | {:error, :claims_stale}
  def folder_claims_consumed,
    do: if(Process.get(@preclaim_key) == [], do: :ok, else: {:error, :claims_stale})

  # One claim for the op's FINAL paths (a note an earlier step moved and a
  # later one moves again claims only where it ends), validated against the
  # rows like every cascade claim.
  defp claim_planned(user, vault, rows, pairs, precheck) do
    {steps, _rows} =
      Enum.map_reduce(pairs, rows, fn {old, new}, rows ->
        {step_moves(rows, old, new), advance_renamed_rows(rows, old, new)}
      end)

    steps = Enum.reject(steps, &(&1 == []))
    moves = Enum.concat(steps)
    final = Map.new(moves, fn {_from, to, id} -> {id, to} end)
    claims = Enum.map(final, fn {id, path} -> {path, id} end)
    from = Map.new(rows, &{&1.id, &1.path})

    with :ok <- precheck.(pairs),
         :ok <- claim_cascade(user, vault, claims, moves) do
      {:ok,
       %{
         steps: steps,
         moves: Enum.map(final, fn {id, path} -> {%{id: id, path: from[id]}, path} end)
       }}
    end
  end

  # The `{from, to, id}` of the notes `do_rename_folder/6` moves in one step,
  # from the same arithmetic (`advance_renamed_rows/3` mirrors it).
  defp step_moves(rows, old, new) do
    notes = Enum.filter(rows, &(&1.kind != "folder" and folder_in?(&1.folder || "", [old])))

    notes
    |> Enum.zip_with(advance_renamed_rows(notes, old, new), &{&1.path, &2.path, &1.id})
    |> Enum.sort()
  end

  defp move_claims(moves), do: Enum.map(moves, fn {_from, to, id} -> {to, id} end)

  defp moved_folder(folder, old, new) do
    cond do
      folder == old ->
        new

      String.starts_with?(folder, old <> "/") ->
        new <> String.slice(folder, String.length(old)..-1//1)

      true ->
        folder
    end
  end

  # Inside `with_folder_claims/4`, consume the next planned step instead of
  # claiming; otherwise claim (a direct `rename_folder/4` call, outside any
  # transaction).
  defp claim_or_consume(user, vault, moves) do
    case Process.get(@preclaim_key) do
      nil -> claim_cascade(user, vault, move_claims(moves), moves)
      _steps when moves == [] -> :ok
      [step | rest] -> consume_step(step, Enum.sort(moves), rest)
      [] -> {:error, :claims_stale}
    end
  end

  defp consume_step(step, step, rest) do
    Process.put(@preclaim_key, rest)
    :ok
  end

  defp consume_step(_planned, _moves, _rest), do: {:error, :claims_stale}

  # True if any non-deleted row lives directly in `folder`: a note by its
  # reference (`directly_in/4`), a folder marker by its path hash (markers
  # carry no reference). Used as the pre-check for rename_folder/4's
  # conflict gate.
  #
  # Catches DIRECT-CHILD collisions cheaply, decrypting only drift.
  #
  # It does NOT catch nested collisions (renaming `src` → `dst` where both
  # `src/sub/x.md` and `dst/sub/x.md` exist), because with opaque HMAC fields a
  # prefix scan is impossible (`WHERE folder LIKE 'dst/%'` cannot run against
  # ciphertext) and a full decrypt-and-scan would be O(notes) per rename.
  #
  # THAT GAP IS COVERED DOWNSTREAM, in two parts. A nested NOTE collision:
  # `claim_cascade/4` resolves each cascade target against the rows before
  # claiming, so it returns `{:error, :conflict}` (O(moved notes), and needed
  # anyway: the claim commits before the rows move). A nested MARKER collision
  # (`src/sub` onto an existing `dst/sub` marker; markers are never claimed)
  # merges into the destination's marker (`merge_landed_markers!/5`). A row
  # that lands after both reads still raises a `unique_violation` from
  # `BulkRename.update!`, which `Folders.atomic/2` answers as `:conflict`.
  # This check stays because it is the cheaper one and it short-circuits first.
  #
  # Optimistic `{:ok, _} = dek_filter_key(user)` match: the only caller
  # (`rename_folder/4`) gates on `Crypto.ensure_user_dek/1` first, so
  # `:no_dek` is unreachable. Any other crypto failure (KMS down, provider
  # error) crashes loudly here rather than being silently masked.
  # `drift`: `drift_note_folders/3`'s placed rows, read once by a batch
  # (`do_reduce_move_folders/6`) for all its markers; nil reads it here.
  defp folder_target_exists?(user, vault, folder, drift) do
    filter_key = Crypto.filter_key!(user)
    target_hmac = Crypto.hmac_field(filter_key, folder)

    # The notes leg and the marker leg in ONE statement, each arm on its own
    # index, in one snapshot with the drift read; then the explicit folder row,
    # all an empty folder has once markers stop.
    Repo.with_tenant_snapshot!(user.id, fn ->
      live = scoped_live(user, vault)
      drift = drift || placed_drift(user, vault)

      notes =
        from(n in live,
          where: n.kind == "note",
          where: ^directly_in(user, vault, folder, drift),
          select: %{id: n.id}
        )

      markers =
        from(n in live,
          where: n.kind == "folder",
          where: ^Keys.eq(:folder, target_hmac),
          select: %{id: n.id}
        )

      Repo.one(from(u in subquery(union_all(notes, ^markers)), select: true, limit: 1)) == true or
        Rows.explicit_id(user, vault.id, folder) != nil
    end)
  end

  @doc """
  The live notes the folder rows cannot place yet: no `folder_ref_id`, but a
  non-root folder envelope (a write the trigger could not resolve, a row
  `folders_release_refs` released when its folder row died). 0 rows in steady
  state, O(drift) otherwise. Every folder reader merges them by their
  decrypted folder, so a note never leaves a listing while the drain (or
  `FolderTable`) has not healed it.

  The WHERE is `Engram.Folders.Drift.notes_unresolved_sql/0`, the drain
  probe's and the index's text, so the planner reads `notes_unresolved_folder
  (user_id)`. Scoped to the USER, as the index is: with `vault_id` in the
  WHERE the planner prefers `notes_user_vault_live` and filters every root
  note of the vault. Callers keep `vault.id`'s rows.

  A live reference to a DEAD row is not drift: `folders_release_refs` NULLs
  every live reference in the statement that soft-deletes the row
  (20261106100200), and `FolderTable` version 3 released the older ones.

  `drift_select/3`'s map. MUST run inside the caller's tenant block.
  """
  @spec drift_query(map(), map()) :: Ecto.Query.t()
  def drift_query(user, _vault) do
    # ponytail: unbounded by design (a note must never be hidden); the ceiling
    # is the user's drift, which the drain keeps at 0.
    from(n in Note, where: n.user_id == ^user.id, where: ^Drift.notes_unresolved())
    |> drift_select(1, 1)
  end

  # The envelope a folder reader decrypts, per row of `query` (notes as the
  # first binding), tagged with its `leg:` and a fixed `count:` for the
  # folder counts (`raw_folder_count_rows/2`).
  defp drift_select(query, leg, count) do
    from(n in query,
      select: %{
        leg: fragment("?::int", ^leg),
        id: n.id,
        vault_id: n.vault_id,
        ref: n.folder_ref_id,
        dv: n.dek_version,
        ct: n.folder_ciphertext,
        nonce: n.folder_nonce,
        count: fragment("?::bigint", ^count),
        explicit: fragment("false"),
        cascaded: fragment("NULL::boolean"),
        seq: fragment("NULL::bigint")
      }
    )
  end

  @doc """
  `drift_query/2`'s notes in `vault`, with their decrypted folder:
  `{[{id, folder}], undecryptable}`. A row whose envelope will not open is
  counted (and logged), not placed. MUST run inside the caller's tenant block.
  """
  @spec drift_note_folders(map(), map(), binary()) ::
          {[{Ecto.UUID.t(), String.t()}], non_neg_integer()}
  def drift_note_folders(user, vault, dek) do
    rows = Repo.all(drift_query(user, vault))

    {placed, bad} =
      for(%{vault_id: vid} = r <- rows, vid == vault.id, do: {r.id, r.dv, r.ct, r.nonce})
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reduce({[], 0}, fn {id, dv, ct, nonce}, {placed, bad} ->
        case Envelope.decrypt(ct, nonce, dek, Crypto.row_aad(:notes, :folder, id, dv)) do
          {:ok, folder} -> {[{id, folder} | placed], bad}
          :error -> {placed, bad + 1}
        end
      end)

    if bad > 0,
      do:
        Logger.warning(
          "folder drift: note folder envelopes did not decrypt",
          Metadata.with_category(:warning, :sync,
            user_id: user.id,
            vault_id: vault.id,
            count: bad
          )
        )

    {placed, bad}
  end

  # `drift_note_folders/3`'s placed rows (undecryptable ones are logged
  # there). MUST run inside the caller's tenant block.
  defp placed_drift(user, vault, dek \\ nil) do
    dek = dek || Crypto.dek!(user)
    {placed, _undecryptable} = drift_note_folders(user, vault, dek)
    placed
  end

  @doc """
  The ids of the drift notes (`drift_note_folders/3`) in `folders` or under
  them. MUST run inside the caller's tenant block.
  """
  @spec drift_note_ids_under(map(), map(), [String.t()]) :: [Ecto.UUID.t()]
  def drift_note_ids_under(user, vault, folders) do
    case Crypto.dek_or_nil!(user) do
      nil -> []
      dek -> for {id, f} <- placed_drift(user, vault, dek), folder_in?(f, folders), do: id
    end
  end

  # Fetch + decrypt the live rows in `folders` or under them, at any depth,
  # for a folder cascade (rename, move, delete). The folders are found by their
  # rows (`Folders.Rows.subtree_refs/3`: a walk over folder rows, no decrypt),
  # the notes by `folder_ref_id`, folder markers (no reference) by the rows'
  # path hashes. Two bounded fallbacks, empty in steady state: the drift notes
  # (`drift_note_folders/3`, by decrypted folder, then by id) and the markers
  # with no live row (`folder_markers_in/2`). A drift envelope that will not
  # open raises: a cascade must not report a folder done while a note it
  # could not place survives under it. The final `folder_in?` filter keeps
  # the stored path authoritative: a reference only narrows what is read.
  # Markers hydrate their single folder envelope; real notes go through the
  # parallel batch decryptor. Always meta-projected (#863): callers only need
  # path/folder/kind; content decrypt is targeted per-id where actually
  # required.
  defp fetch_decrypted_live_rows(user, vault, folders),
    do: user |> scan_with_drift(vault, folders) |> elem(0)

  # `fetch_decrypted_live_rows/3` plus the vault's placed drift it read, for a
  # batch that also checks targets (`do_reduce_move_folders/6`).
  defp scan_with_drift(user, vault, folders) do
    dek = Crypto.dek!(user)

    # ONE snapshot (`Repo.with_tenant_snapshot!/2`: REPEATABLE READ at the top
    # level; inline in a folder write, which holds the vault seq lock the
    # heal also takes): the drift page, the folder walk, then one indexed
    # read per kind of evidence (not one OR across kinds: each arm has its
    # own index), the by-id ones skipped when empty. Drift first all the
    # same: harmless, and it keeps a READ COMMITTED caller right. Only the
    # drift (0 rows in steady state) is decrypted inside the block.
    {rows, drift, chains} =
      Repo.with_tenant_snapshot!(user.id, fn ->
        {drift, undecryptable} = drift_note_folders(user, vault, dek)
        if undecryptable > 0, do: raise("Phase B envelope decryption failed")
        # Each subtree row's CURRENT path (its chain of names, decrypted:
        # folder names only, O(subtree folders)), never a stored path hash,
        # which goes stale below a folder renamed in one row (S6 step 3).
        row_path = Rows.subtree_paths(user, vault.id, folders)
        fk = Crypto.dek_filter_key_from_bytes(dek)

        ids = Map.keys(row_path)
        row_hmacs = for {_id, p} when is_binary(p) <- row_path, do: Rows.path_hmac(fk, p)
        drift_ids = for {id, folder} <- drift, folder_in?(folder, folders), do: id
        # `folder_ref_id` too: the delete fence re-checks the scanned row's
        # folder reference (`fenced_delete_query/1`).
        live =
          from(n in scoped_live(user, vault),
            select: struct(n, ^@note_meta_fields)
          )

        by_ref =
          if ids == [],
            do: [],
            else:
              from(n in live, where: n.kind == "note" and n.folder_ref_id in ^ids)
              |> Repo.all()
              |> Enum.map(&%{&1 | folder_row_path: row_path[&1.folder_ref_id]})

        drifted = if drift_ids == [], do: [], else: Repo.all(where(live, [n], n.id in ^drift_ids))

        rows =
          Enum.uniq_by(
            by_ref ++ folder_markers_in(live, row_hmacs) ++ drifted,
            & &1.id
          )

        # The moved chains in this same snapshot (`put_paths/3` below).
        {rows, drift, Location.chains(Enum.reject(rows, &(&1.kind == "folder")))}
      end)

    # Marker rows have nil path_ciphertext, so the standard decrypt path
    # short-circuits before unwrapping the folder envelope — they go
    # through the dedicated hydrate path instead.
    {markers, real} = Enum.split_with(rows, &(&1.kind == "folder"))

    # Each note where its folder row puts it (`Location.put_paths/3`): under
    # a folder moved without a cascade (S5) the stored path is the old one,
    # and filtering on it would drop the very notes this op must move or
    # delete.
    real = Location.put_paths(user, decrypt_stored!(real, user), chains)

    rows =
      (Enum.map(markers, &hydrate_folder_marker(&1, dek)) ++ real)
      |> Enum.filter(&folder_in?(&1.folder || "", folders))

    {rows, drift}
  end

  # The live folder markers a cascade must see, in one read on
  # `notes_user_vault_folder_marker` (the vault's markers, not its notes): those
  # at the subtree rows' current path hashes, plus those whose own row (a
  # marker's row keeps its UUID, `Rows.ensure_markers/3`) is not live, which
  # nothing else finds. That also returns a marker made on an existing row (its
  # id names none): a superset, which the caller's final path filter cuts to the
  # target's. No folder path hash read (S6 step 3, release J). One probe
  # per marker of the vault; none once S6 step 4 deleted the vault's markers.
  defp folder_markers_in(live, row_hmacs) do
    live_row =
      from(f in Engram.Folders.Folder,
        where: f.id == parent_as(:n).id and is_nil(f.deleted_at)
      )

    Repo.all(
      from(n in live,
        as: :n,
        where: n.kind == "folder",
        where: ^dynamic([n], ^Keys.in_any(:folder, row_hmacs) or not exists(live_row))
      )
    )
  end

  defp folder_in?(folder, folders),
    do: folder in folders or Enum.any?(folders, &String.starts_with?(folder, &1 <> "/"))

  # Fetch + decrypt the plaintext content for the given note ids.
  # Returns %{note_id => plaintext content}; empty for an empty id list.
  defp fetch_note_contents(_user, []), do: %{}

  defp fetch_note_contents(user, ids) do
    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(
          NoteBody.select_note(from(n in Note, where: n.id in ^ids), note_fields_without_crdt())
        )
      end)

    rows
    |> decrypt_or_raise!(user)
    |> Map.new(fn n -> {n.id, n.content || ""} end)
  end

  # Per-class column sets for the folder-rename batch UPDATE. Each list MUST
  # equal the keys the matching kw builder returns (marker_row /
  # phase_b_path_folder_for / full_aad_bound_kw), plus the `folder_ref_id` the
  # cascade adds for notes (markers have no reference) — values are fetched
  # from the kw by these names when the VALUES rows are built.
  @v2_rename_cols [
    :folder_ref_id,
    :path_ciphertext,
    :path_nonce,
    :path_hmac,
    :basename_hmac,
    :link_keys_stamp,
    :name_ciphertext,
    :name_nonce,
    :name_hmac,
    :name_ci_hmac,
    :name_stamp,
    :folder_ciphertext,
    :folder_nonce,
    :folder_hmac
  ]
  # No `content_ciphertext` (R8(b2)): the content goes to `note_bodies`
  # only (`BulkRename` puts the class's kw, which still carries it).
  @v1_rename_cols [
    :folder_ref_id,
    :content_nonce,
    :title_ciphertext,
    :title_nonce,
    :path_ciphertext,
    :path_nonce,
    :path_hmac,
    :basename_hmac,
    :link_keys_stamp,
    :name_ciphertext,
    :name_nonce,
    :name_hmac,
    :name_ci_hmac,
    :name_stamp,
    :folder_ciphertext,
    :folder_nonce,
    :folder_hmac,
    :tags_ciphertext,
    :tags_nonce,
    :tags_hmac,
    :dek_version
  ]

  # The path columns a re-path writes: every column a note path derives
  # (`phase_b_path_folder_for/4`), the folder reference untouched.
  @repath_cols @v2_rename_cols -- [:folder_ref_id]

  # S5: a note deleted from under a folder moved without a cascade still
  # holds its OLD stored path, and its tombstone (feed, trash, restore,
  # broadcast) must say where it was shown. Rewrites the path columns of
  # just those rows, at the delete's seq, in the delete's transaction, and
  # returns `rows` with the new columns merged (so a later decrypt reads the
  # shown path). `rows` carry their shown `path` and stored `path_hmac`.
  defp repath_shown!(_user, [], _formats, _seq, _now), do: []

  defp repath_shown!(user, rows, formats, seq, now) do
    fk = Crypto.filter_key!(user)

    kws =
      for %{kind: "note", path: path} = row <- rows,
          is_binary(path) and row.path_hmac != Crypto.hmac_field(fk, path),
          into: %{},
          do:
            {row.id,
             phase_b_path_folder_for(
               user,
               formats[row.id],
               path,
               Helpers.extract_folder(path),
               :keyed
             )}

    :ok = BulkRename.update!(Enum.to_list(kws), @repath_cols, seq, now)
    Enum.map(rows, &if(kw = kws[&1.id], do: Map.merge(&1, Map.new(kw)), else: &1))
  end

  # Release M (N's rollback target): the path columns of a live note with
  # no stored path (release N's write shape), for its `path` (the shown
  # one), to set IN the statement that tombstones it: release L's v5 CHECK
  # lets only a LIVE note lack `path_hmac`, and a tombstone is outside the
  # unique `notes_path_live`, so the key can collide with no live holder (a
  # stale or drift key, review of 354f19978). `[]` for any other row. A
  # keyless note with no shown path (its chain will not resolve) is
  # tombstoned at its name under the root (`Location.tombstone_path/2`), so
  # it stays removable (review of eeecf151e).
  defp keyless_cols(user, %{kind: "note", path_hmac: nil, path: path} = row, formats) do
    path = path || Location.tombstone_path(user, row)

    Keyword.take(
      phase_b_path_folder_for(user, formats[row.id], path, Helpers.extract_folder(path), :keyed),
      @repath_cols
    )
  end

  defp keyless_cols(_user, _row, _formats), do: []

  # `%{id => shown path}` for the keyless rows of `notes` (undecrypted
  # rows): one decrypt and one chain read, none when no row is keyless.
  defp keyless_shown(user, notes) do
    case Enum.filter(notes, &is_nil(&1.path_hmac)) do
      [] ->
        %{}

      keyless ->
        keyless
        |> decrypt_or_raise!(user)
        |> Map.new(&{&1.id, &1.path || Location.tombstone_path(user, &1)})
    end
  end

  # A keyless row as its index job names it: the key of its shown path.
  defp keyless_key(user, keyless, note) do
    case Map.get(keyless, note.id) do
      path when is_binary(path) ->
        fk = Crypto.filter_key!(user)
        %{note | path_hmac: Crypto.hmac_field(fk, path)}

      _ ->
        note
    end
  end

  # Statement-size bound for the VALUES join: 500 rows × ≤25 params stays
  # well under Postgres's 65535-bind-param protocol limit.
  @rename_update_chunk 500

  # `{rows, cols}` statements for `delete_scanned`: the keyed rows in chunks
  # of `@rename_update_chunk` with no extra columns, each keyless row alone
  # with its path columns (`keyless_cols/3`).
  defp tombstone_chunks(matches) do
    {keyed, bare} = Enum.split_with(matches, fn {_row, cols} -> cols == [] end)

    keyed
    |> Enum.map(&elem(&1, 0))
    |> Enum.chunk_every(@rename_update_chunk)
    |> Enum.map(&{&1, []})
    |> Kernel.++(Enum.map(bare, fn {row, cols} -> {[row], cols} end))
  end

  # Rows per tombstone `insert_all` in rename_folder/4. A tombstone binds 29
  # parameters (9 base columns + 20 from full_aad_bound_kw/7), so 65535 allows
  # 2259; 1000 keeps a margin so a new column cannot re-arm the overflow.
  @tombstone_insert_chunk 1000

  defp do_rename_folder(user, vault, old_folder, old_prefix, new_folder, rows) do
    # :meta scan (#863 review): the v2 branch below never reads content —
    # a folder rename preserves the basename so the title can't change and
    # content/tags AADs key on note_id. Decrypting every content blob in
    # the vault kept rename O(vault-content-size); only legacy v1 rows
    # (full AAD rebind) read content, under the vault lock
    # (`seal_legacy_rows/2`). `rows` (batch-move path) reuses a scan the caller
    # already holds instead of re-scanning per marker.
    decrypted = rows || fetch_decrypted_live_rows(user, vault, [old_folder])

    notes =
      Enum.filter(decrypted, fn n ->
        n.folder == old_folder or String.starts_with?(n.folder || "", old_prefix)
      end)

    if notes == [] do
      {:ok, 0}
    else
      now = DateTime.utc_now()
      # The new path and folder of every row. Markers carry no path, so their
      # new_path is nil.
      updates =
        Enum.map(notes, fn note ->
          new_note_folder = moved_folder(note.folder, old_folder, new_folder)

          new_path =
            if note.kind != "folder",
              do: new_note_folder <> String.slice(note.path, String.length(note.folder)..-1//1)

          {note, note.path, new_path, new_note_folder}
        end)

      real_note_updates =
        Enum.reject(updates, fn {note, _, _, _} -> note.kind == "folder" end)

      # Claim every new path for the WHOLE cascade BEFORE any row moves — the
      # map is the authority and this claim is the commit
      # (docs/context/crdt-identity-authority.md). Claiming after the rows move
      # is the dual-write this design replaced: a refused claim would leave the
      # rows already moved, and projection would revert every one of them.
      #
      # ONE claim, not N. A folder rename moves N notes through update_all
      # rather than N rename_note/4 calls, so it needs its own hook — and doing
      # it in a single call makes the cascade atomic in the authority the way it
      # already is in Postgres, at the cost of one snapshot rewrite instead of N.
      note_moves =
        Enum.map(real_note_updates, fn {n, old, new_path, _f} -> {old, new_path, n.id} end)

      # Validate against the ROWS before claiming, for the same reason
      # `claim_rename/5` does: `Identity.claim/3` only sees collisions recorded
      # in the map, and until a client populates it the rows are where
      # collisions live. This also closes the note half of the NESTED-COLLISION
      # GAP documented at `folder_target_exists?`: unchecked, a nested note
      # collision raises a unique_violation from `BulkRename.update!` BELOW the
      # claim, leaving the cascade claimed at paths the rows never took, and
      # projection would then apply whichever of them do not collide. Markers
      # are not claimed: a landed one merges (`merge_landed_markers!/5`).

      # A caller holding claims made before its transaction (`Engram.Folders`)
      # owns undoing them, so only a claim made HERE is reported as orphaned.
      preclaimed? = Process.get(@preclaim_key) != nil

      case claim_or_consume(user, vault, note_moves) do
        {:error, reason} ->
          {:error, reason}

        :ok ->
          # Everything below runs with the cascade's claim ALREADY COMMITTED, so
          # a raise here (BulkRename.update! can still surface a Postgrex
          # unique_violation for a row that landed after the checks) leaves
          # the map claiming N paths the rows never took. Report it before it
          # propagates — projection is what converges the divergence, and
          # nothing else would enqueue a pass.
          try do
            # One seq for the whole folder-rename op — shared across every touched
            # row (renamed updates + old-path tombstones). The cascade row-updates
            # AND the tombstone insert commit in a SINGLE transaction so a
            # cursor-based pull (`WHERE seq > cursor`) can never observe the renamed
            # rows at seq S, advance past S, and then miss the tombstones (also S,
            # excluded by `seq > cursor`) → lost delete / resurrection (#614).
            # seq is allocated inside the txn that holds the vault row lock; the
            # tombstone rows are built from in-memory data (no re-query of committed
            # state) so they fold cleanly into the same transaction.
            # Ciphertext for bound rows and tombstones is built BEFORE the
            # transaction: none of it reads state the lock protects. Legacy rows
            # alone are sealed under the lock (`seal_legacy_rows/2`), from what
            # they hold then.
            #
            # Batched write side: rows are partitioned by the column set each
            # class updates and applied as chunked `UPDATE ... FROM (VALUES ...)`:
            #   markers -> folder envelope only;
            #   AAD-bound v2 notes (#863) -> path + folder envelopes only
            #     (content/tags AADs key on note_id and the basename can't
            #     change, so re-encrypting content was pure TOAST/WAL churn);
            #   legacy v1 rows -> full rebind (the rename is their upgrade to
            #     AAD-bound encryption, dek_version stamped to 2).
            #
            # One shared `now` for every row this cascade writes, renamed rows
            # AND tombstones; the seq feed orders by (seq, id), so same-stamp
            # runs are harmless.
            grouped = group_rename_updates(user, updates)
            marker_rows = grouped[:marker] || []
            v2_rows = grouped[:v2] || []

            # Soft-deleted tombstones for old paths so the seq feed
            # (list_changes_by_seq, no deleted_at filter) carries delete
            # signals; without them catch-up clients keep stale files at old
            # paths. Full-row inserts, so each carries encrypted path/folder/
            # tags fields too (T3.6: a pre-allocated id, so the row-id-bound
            # AAD can be built before insert; empty content/title/tags).
            # Marker rows have no path to tombstone. The seq is stamped in the
            # transaction.
            tombstones =
              Enum.map(real_note_updates, fn {_note, old_path, _new_path, _new_folder} ->
                tomb_id = mint_id()
                old_path_folder = Helpers.extract_folder(old_path)

                full_kw =
                  full_aad_bound_kw(
                    user,
                    tomb_id,
                    "",
                    "",
                    old_path,
                    old_path_folder,
                    [],
                    :keyed
                  )

                Map.merge(
                  %{
                    id: tomb_id,
                    content_hash: "",
                    mtime_at: FileTime.to_at!(DateTime.to_unix(now)),
                    user_id: user.id,
                    vault_id: vault.id,
                    created_at: now,
                    updated_at: now,
                    deleted_at: now
                  },
                  Map.new(full_kw)
                )
              end)

            # HMACs for the fan-out jobs, also before the lock (a DekCache
            # miss unwraps through KMS). T3.2: hmac-only args, never plaintext.
            moves =
              Enum.map(real_note_updates, fn {note, old_note_path, new_path, new_note_folder} ->
                {note, old_note_path, new_path, new_note_folder,
                 old_path_hmac_b64!(user, old_note_path)}
              end)

            # One seq for the whole folder-rename op, shared across every
            # touched row (renamed updates + old-path tombstones), in a SINGLE
            # transaction so a cursor-based pull (`WHERE seq > cursor`) can
            # never observe the renamed rows at seq S, advance past S, and then
            # miss the tombstones (#614). That is also why the cascade is not
            # split across transactions: a chunk boundary would be exactly that
            # split, and would show a renamed folder row over notes still at the
            # old path. Statements are chunked instead (BulkRename, tombstones).
            {:ok, seq} =
              Repo.with_tenant(user.id, fn ->
                seq = Engram.Vaults.next_seq!(vault.id)

                # Folder rows first: the renamed subtree keeps its rows (and
                # ids) under the new path hashes, so every note below keeps
                # (or, after a merge, gets) its own folder's id.
                # Descendant FOLDERS only; the notes join by id.
                # The row-level move guard runs again here, in the write
                # transaction: a concurrent move can make it refuse after the
                # check at the top of this function passed. Throwing rolls the
                # transaction back; the claim already committed is reported
                # below, like any other failure past it.
                case Rows.rename(user, vault.id, old_folder, new_folder) do
                  :ok -> :ok
                  {:error, reason} -> throw({:rename_refused, reason})
                end

                refs =
                  Rows.ensure_all!(
                    user,
                    vault.id,
                    Enum.map(updates, fn {_n, _old, _new, folder} -> folder end),
                    root: true
                  )

                # Each moved note names its folder row in the same statement;
                # the trigger is only the previous release's backstop.
                ref_of =
                  Map.new(updates, fn {n, _old, _new, folder} ->
                    {n.id, refs[folder] && Ecto.UUID.dump!(refs[folder])}
                  end)

                with_ref = fn rows ->
                  Enum.map(rows, fn {id, kw} -> {id, [{:folder_ref_id, ref_of[id]} | kw]} end)
                end

                legacy = seal_legacy_rows(user, Map.get(grouped, :legacy, []))
                marker_rows = marker_rows ++ legacy.marker
                marker_rows = merge_landed_markers!(user, vault, marker_rows, seq, now)
                BulkRename.update!(marker_rows, @marker_rename_cols, seq, now)
                BulkRename.update!(with_ref.(v2_rows ++ legacy.v2), @v2_rename_cols, seq, now)
                BulkRename.update!(with_ref.(legacy.v1), @v1_rename_cols, seq, now)

                # Batched: one tombstone per note under the folder, so a big
                # folder overflows the protocol's 65535 bind cap in one statement.
                tombstones
                |> Enum.map(&Map.put(&1, :seq, seq))
                |> Enum.chunk_every(@tombstone_insert_chunk)
                |> Enum.each(fn rows ->
                  # Bodies only for the rows this insert made (`returning`
                  # skips a conflicting row, which is not ours).
                  {_, made} =
                    Repo.insert_all(Note, Enum.map(rows, &NoteBody.notes_row/1),
                      on_conflict: :nothing,
                      returning: [:id]
                    )

                  made = MapSet.new(made, & &1.id)
                  NoteBody.put!(for r <- rows, r.id in made, do: {r.id, r})
                end)

                # The link-rewrite fan-out commits with the rows it
                # covers (bulk inserts, bounded by Engram.Batch.insert_rows/0).
                enqueue_rename_cascade_jobs(user, vault, moves, seq)

                seq
              end)

            # Content for the upsert broadcast (e2e test_34 "received=yes
            # materialized=no"): the cascade scans meta columns only (#863), so the
            # `note` struct carries content: nil. Broadcasting that omits the inline
            # body, forcing receivers to wait ~30-60s for a pull to materialize the
            # renamed path. Decrypt each renamed note's body once here so the upsert
            # ships it inline, exactly like do_rename_note. Content is unchanged by a
            # rename, so the stored content_hash stays consistent with this body.
            # ponytail: decrypts every renamed note — a very large folder rename pays
            # O(content) here; accepted vs the pull-latency correctness bug.
            #
            # After the commit, read and broadcast: Folders.rename/4 runs this
            # inside its own transaction, which still holds the vault lock
            # here, so a decrypt of every renamed note's content would hold it
            # too. `Repo.after_commit/1` runs it once that transaction commits
            # (at once when there is none).
            :ok =
              Repo.after_commit(fn ->
                broadcast_renamed(user, vault, moves, real_note_updates, seq)
              end)

            {:ok, length(notes)}
          rescue
            e ->
              _ = unless preclaimed?, do: orphan_claim(user, vault, length(note_moves), e)
              reraise e, __STACKTRACE__
          catch
            {:rename_refused, reason} ->
              _ = unless preclaimed?, do: orphan_claim(user, vault, length(note_moves), reason)
              {:error, reason}
          end
      end
    end
  end

  # The folder-rename cascade's broadcasts (the jobs committed with the rows).
  defp broadcast_renamed(user, vault, moves, real_note_updates, seq) do
    broadcast_contents =
      fetch_note_contents(user, Enum.map(real_note_updates, fn {n, _, _, _} -> n.id end))

    Enum.each(moves, fn {note, old_note_path, new_path, new_note_folder, _old_hmac} ->
      # #976: carry the moved note's id on the old-path delete leg. The note
      # still exists (same id, new path, upsert leg below), so receivers can
      # correlate the delete+upsert pair by id instead of resolving by path
      # mid-relocation — the ambiguity window the resurrection bug lived in.
      #
      # Emit the new-path upsert BEFORE the old-path delete: the receiver
      # must relocate the note's id to the new path first, so the delete
      # reads as a relocation leg (id now lives elsewhere) instead of
      # tearing the note's CRDT room down by id before the new path can
      # materialize from it (e2e test_34 "received=yes materialized=no").
      #
      # Root cause of a dropped CRDT rebind on cross-tab folder rename: the
      # 4-arity clause below carries no `id`, so a client's id-keyed
      # `useNote(id)` cache never invalidates and its editor stays bound to
      # the pre-rename CRDT doc path. Pass the note (id included) through
      # the 6-arity clause instead, same as single-note rename does.
      :ok =
        broadcast_change(
          user.id,
          vault.id,
          "upsert",
          new_path,
          %{
            note
            | path: new_path,
              folder: new_note_folder,
              content: Map.get(broadcast_contents, note.id),
              seq: seq
          },
          []
        )

      :ok =
        broadcast_change(user.id, vault.id, "delete", old_note_path, note.id, seq: seq)
    end)
  end

  # The folder-rename cascade's link-rewrite: ONE chain for the whole move
  # (#2523 S5), grouped by linking note, so a note linking N moved notes is
  # written once, not N times. Up to 1,000
  # moved notes a chain; past it, one chain per chunk.
  #
  # `moves` is `{note, old_path, new_path, new_folder, old_path_hmac_b64}`.
  # T3.2 - hmac-only args, never plaintext.
  #
  # No index job: a move makes no Qdrant write (R3a, a point holds no path).
  #
  # #648/#1231 Phase 3 - a folder rename is N note renames (basename
  # unchanged): qualified [[old-folder/...]] occurrences get the new prefix;
  # bare [[basename]] occurrences plan no edit (idempotence guard in
  # Rewriter.plan_edits/5). Old-path recovery = the tombstone this cascade
  # inserted in the same transaction. Origin safety is by construction: the
  # plugin never calls the folder-rename REST surface, so every caller here
  # is web/MCP and must rewrite. Gated on a real move: the idempotent
  # same-folder branch reaches this with old == new.
  defp enqueue_rename_cascade_jobs(user, vault, moves, seq) do
    moves
    |> Enum.filter(fn {_n, old, new, _f, _hmac} -> old != new end)
    |> Enum.map(fn {note, old, _new, _folder, old_hmac} ->
      {:note, note.id, old_hmac,
       Base.encode64(Links.basename_hmac(user, Links.basename_key(old)))}
    end)
    |> then(&RewriteNoteLinks.new_for_folder(user.id, vault.id, &1, seq: seq))
    |> Enqueue.enqueue_all("rewrite_note_links")
  end

  # A moved marker that lands on a live marker (S/sub onto an existing D/sub,
  # a collision `gate_folder_rename/5` and `claim_or_consume/4` cannot see:
  # neither looks below the target or at markers) MERGES, like the folder rows
  # do (#2468, `Rows.merge_subtree`): the destination's marker stays, the
  # moving one is tombstoned at this op's seq. Both only say "this empty folder
  # exists", so nothing is lost. A NOTE collision is still a conflict
  # (`claim_or_consume/4`). One statement on the folder-marker unique index,
  # O(moved markers), rows the cascade rewrites anyway. A marker that lands
  # between this read and the write is left to the unique index, which
  # `Folders.atomic/2` answers as a conflict. Returns the markers left to move.
  defp merge_landed_markers!(_user, _vault, [], _seq, _now), do: []

  defp merge_landed_markers!(user, vault, rows, seq, now) do
    ids = Enum.map(rows, &elem(&1, 0))
    hmacs = Enum.map(rows, fn {_id, kw} -> Keyword.fetch!(kw, :folder_hmac) end)

    taken =
      from(n in scoped_live(user, vault),
        where: n.kind == "folder" and n.folder_hmac in ^hmacs and n.id not in ^ids,
        select: n.folder_hmac
      )
      |> Repo.all()
      |> MapSet.new()

    {merged, moving} =
      Enum.split_with(rows, fn {_id, kw} -> MapSet.member?(taken, kw[:folder_hmac]) end)

    if merged != [] do
      merged_ids = Enum.map(merged, &elem(&1, 0))

      Repo.update_all(from(n in Note, where: n.id in ^merged_ids),
        set: [deleted_at: now, seq: seq, updated_at: now]
      )
    end

    moving
  end

  # Extracted from `do_rename_folder/6` so the claim above it can guard the row
  # writes without pushing this past the nesting limit. Pure: partitions the
  # cascade's rows by which column set each class rewrites.
  defp group_rename_updates(user, updates) do
    # Test seam (nil outside tests): lets a test see whether this, the
    # cascade's per-row encryption, runs inside a transaction.
    :ok = interleave_hook(:folder_rename_seal)

    updates
    |> Enum.map(fn {note, _old_path, new_path, new_note_folder} ->
      # A legacy row may be upgraded or edited before the write: it is sealed
      # under the vault lock (`seal_legacy_rows/2`).
      cond do
        not Crypto.aad_bound?(note.dek_version) ->
          {:legacy, {note, new_path, new_note_folder}}

        note.kind == "folder" ->
          {:marker, marker_row(user, RowFormat.fresh(note.id), new_note_folder)}

        true ->
          format = RowFormat.fresh(note.id)
          {:v2, {note.id, phase_b_path_folder_for(user, format, new_path, new_note_folder)}}
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  Soft-deletes a folder and every descendant (sub-markers and real notes).
  Mirrors `rename_folder/4`'s cascade shape: decrypts all live rows,
  filters by exact-match-or-prefix on `folder`, then bulk-updates
  `deleted_at` in one `update_all`.

  Returns `{:ok, %{deleted: count}}` where count is what was ACTUALLY
  soft-deleted: the folder marker (if present) plus every descendant note and
  sub-marker that still belonged to the folder at write time. Since #1346 a row
  that moved between the scan and the write is fenced out, so this can be lower
  than the scan matched — it is a count of removals, not of candidates. A folder
  that doesn't exist (no marker AND no notes underneath) returns
  `{:ok, %{deleted: 0}}` — same idempotency contract as `rename_folder/4`,
  which returns `{:ok, 0}` for an empty target.

  Side effects per real note:
  - Decrement usage meter.
  - Enqueue `DeleteNoteIndex` worker to clean up Qdrant points.
  - Broadcast `note_changed` with `event_type: "delete"`.

  Side effects per deleted marker (folder itself, and any sub-marker caught
  by the prefix scan): broadcast `note_changed` with `event_type: "delete"`
  and `path` set to the marker's own folder path. No index cleanup (markers
  carry no embedding). This is the empty-folder fix: without it, deleting a
  folder with no descendant notes emitted zero broadcasts and other clients
  never learned the folder was gone.

  PubSub disclosure: broadcasts are not transactional. A batch caller that
  composes this on top of `Repo.transaction` (see `batch_delete_folders/2`)
  will leak per-note and per-marker delete events for cascades that get
  rolled back. Same caveat as `batch_delete_notes/3`, the systemic fix
  (after-commit hooks) is tracked as a follow-up.
  """
  @spec delete_folder(map(), map(), String.t()) ::
          {:ok, %{deleted: non_neg_integer(), notes: non_neg_integer()}} | {:error, term()}
  def delete_folder(user, vault, folder) when is_binary(folder) do
    with {:ok, user} <- Crypto.ensure_user_dek(user) do
      do_delete_folder(user, vault, folder)
    end
  end

  defp do_delete_folder(user, vault, folder), do: do_delete_folders(user, vault, [folder])

  # Shared-scan cascade delete for one or more folders: ONE vault fetch
  # (metadata projection — deletes never touch content) + one parallel
  # batch decrypt + one update_all, regardless of how many folders the
  # batch names. Overlapping folders (parent + child in the same batch)
  # naturally dedupe through the union filter.
  defp do_delete_folders(user, vault, folders) do
    with {:ok, matches} <- scan_folders(user, vault, folders) do
      delete_scanned(user, vault, matches)
    end
  end

  @doc """
  One decrypt pass over the vault, returning the live rows under `folders` —
  the folder markers themselves plus every descendant, at any depth.

  Split out from the cascade so a caller that must DECIDE before deleting
  (`Engram.Folders.delete/4`'s emptiness guard) can count and then delete from
  the SAME row set. Counting via a separate scan cost a second full-vault
  fetch + batch decrypt per side, and left a window — under READ COMMITTED
  each statement takes its own snapshot — where a row committed between the
  count and the cascade was deleted without ever being counted. Handing the
  scanned rows straight to `delete_scanned/3` closes that gap outright: the
  guard now decides on exactly the rows that will be deleted.

  Returns `{:error, {:dek_unavailable, reason}}` rather than an empty list when
  the vault cannot be read — an unreadable vault is not an empty folder, and
  this feeds a delete guard. A transient load failure returns its bare reason
  (`{:error, :dek_load_timeout}`), which the web layer answers with a 503.
  """
  @spec scan_folders(map(), map(), [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def scan_folders(user, vault, folders) do
    user = Crypto.fresh_user(user)

    case Crypto.get_dek(user) do
      {:ok, _dek} ->
        {:ok, fetch_decrypted_live_rows(user, vault, folders)}

      {:error, :no_dek} ->
        {:ok, []}

      {:error, reason} ->
        Logger.error(
          "folder scan: DEK unavailable, refusing to report contents",
          Metadata.with_category(:error, :crypto,
            user_id: user.id,
            vault_id: vault.id,
            folder_count: length(folders),
            reason: Crypto.format_dek_error(reason)
          )
        )

        key_error(reason)
    end
  end

  # A transient one keeps its reason, so the web layer answers the
  # retryable 503 (`Crypto.transient_dek_error?/1`) rather than a 500.
  defp key_error(reason) do
    if Crypto.transient_dek_error?(reason),
      do: {:error, reason},
      else: {:error, {:dek_unavailable, Crypto.format_dek_error(reason)}}
  end

  @doc """
  Soft-deletes rows produced by `scan_folders/3`, with the usual meter
  decrement, Qdrant cleanup enqueue and `note_changed` broadcasts.

  Re-asserts folder membership at write time (#1346), so a row that moved
  between the scan and here is skipped rather than deleted from a folder the
  caller never named. `:deleted` counts every row removed (notes + markers),
  `:notes` only the content notes — both measured from what the write actually
  touched, which is what the side effects here are driven from.

  `op_id:` stamps every row this call deletes with that undo id (#609, see
  `Engram.Folders.restore_op/3`).
  """
  # No error branch: every failure inside is a raise, not a tuple.
  @spec delete_scanned(map(), map(), [map()], keyword()) ::
          {:ok, %{deleted: non_neg_integer(), notes: non_neg_integer()}}
  def delete_scanned(user, vault, matches, opts \\ []) do
    # `Links.basename_hmac/2` below needs the DEK, and callers reach here with
    # the struct they started with — the same staleness `scan_folders/3`
    # reloads for. Reload rather than let a stale copy fail mid-cascade.
    user = Crypto.fresh_user(user)

    if matches == [] do
      {:ok, %{deleted: 0, notes: 0}}
    else
      now = DateTime.utc_now()
      # Before the vault lock: a DEK load (a KMS call on a cold cache) must
      # not run while every folder writer of the vault waits on the lock.
      dek = Crypto.dek!(user)

      {:ok, {deleted_ids, seq, matches}} =
        Repo.with_tenant(user.id, fn ->
          seq = Engram.Vaults.next_seq!(vault.id)
          placed_ok = placed_now(dek, vault.id, matches)
          # Release M: a note with no stored path gets its shown path's
          # columns IN its tombstone statement (`keyless_cols/3`).
          {matches, formats} = lock_delete_rows(matches)
          matches = Enum.map(matches, &{&1, keyless_cols(user, &1, formats)})

          # Chunked for the reason `@rename_update_chunk` already documents in
          # this module: each statement binds its rows' ids AND their fence
          # keys (`fenced_delete_query/1`), so an unchunked delete of a deep
          # tree walks into Postgres's 65535-parameter ceiling. Chunking
          # `matches` rather than `ids` keeps each statement's keys scoped to
          # its own rows.
          deleted =
            matches
            |> tombstone_chunks()
            |> Enum.reduce(MapSet.new(), fn {chunk, cols}, acc ->
              {_updated, returned_ids} =
                chunk
                |> fenced_delete_query(placed_ok)
                |> Repo.update_all(
                  set:
                    [
                      deleted_at: now,
                      updated_at: now,
                      seq: seq,
                      embed_hash: nil,
                      dense_indexed_hash: nil,
                      delete_op_id: Keyword.get(opts, :op_id)
                    ] ++ cols
                )

              _ = IndexState.sync!(returned_ids)
              MapSet.union(acc, MapSet.new(returned_ids))
            end)

          matches = Enum.map(matches, fn {row, cols} -> Map.merge(row, Map.new(cols)) end)

          # Each deleted note's tombstone at its shown path (the scan's).
          gone = Enum.filter(matches, &MapSet.member?(deleted, &1.id))
          _ = repath_shown!(user, gone, formats, seq, now)

          # A deleted marker's folder is no longer explicit, whatever happens
          # to its row (a row kept for content written meanwhile, or a caller
          # that deletes no rows): listings read the flag (S6 step 4).
          :ok =
            Rows.unmark_explicit(
              user,
              vault.id,
              for(
                %{kind: "folder", folder: f} = r <- matches,
                MapSet.member?(deleted, r.id),
                do: f
              )
            )

          # Decrement only real notes — markers don't count against the meter.
          real_count =
            Enum.count(matches, fn r -> r.kind == "note" and MapSet.member?(deleted, r.id) end)

          if real_count > 0, do: :ok = UsageMeters.dec_notes_count(user.id, real_count)
          :ok = stop_rooms_after_commit(MapSet.to_list(deleted))
          {deleted, seq, matches}
        end)

      log_fenced_skips(user, vault, matches, deleted_ids)

      {real_notes, markers} =
        matches
        |> Enum.filter(&MapSet.member?(deleted_ids, &1.id))
        |> Enum.split_with(fn r -> r.kind == "note" end)

      # Release every deleted note's claim — markers hold no path claim, so only
      # real notes.
      #
      # MUST be a job here, not an inline call. batch_delete_folders/3 wraps
      # this in a transaction (Folders' chunked cascade no longer does, #2159,
      # but any caller may), and Identity joins an in-flight transaction
      # through Repo.with_tenant.
      # Inline, a live-room release would NOT roll back with a failing
      # attachment leg, so the notes would come back with their entries gone —
      # live notes the authority does not mention, which projection can never
      # fix because it never acts on absence.
      _ =
        ReleaseIndexEntries.enqueue(user.id, vault.id, Enum.map(real_notes, & &1.id))

      # Side effects outside the transaction context, so they never fire if
      # the update_all above rolled back. Qdrant cleanup + broadcasts.
      # Markers carry no embedding, so they skip the index-cleanup enqueue.
      #
      # One chunked bulk insert, not one insert (pool checkout) per note
      # (#2169). DeleteNoteIndex has no `unique`, so insert_all drops nothing
      # the per-note insert deduped. The per-note delete EVENTS stay one per
      # note: clients dispatch on each event's id and path.
      Enqueue.enqueue_all(Enum.map(real_notes, &delete_note_index_job/1), "delete_note_index")

      Enum.each(real_notes, fn note ->
        :ok = broadcast_change(user.id, vault.id, "delete", note.path, note.id, seq: seq)
      end)

      # Root cause of the empty-folder-lingers-in-tab-B bug: an empty folder's
      # cascade matches ONLY its own marker row (no descendant notes), so
      # skipping markers here left this branch with zero broadcasts. The web
      # client's note_changed handler invalidates the folders list on ANY
      # event regardless of path, so a minimal delete event carrying the
      # marker's own folder path is enough for other tabs to drop it. Same
      # emission style and position as the real-note loop above: after the
      # Repo.with_tenant transaction returns, so it never fires on rollback.
      Enum.each(markers, fn marker ->
        :ok = broadcast_change(user.id, vault.id, "delete", marker.folder, nil, seq: seq)
      end)

      # The counts the caller reports to the user. `length(matches)` was the
      # scanned set, which equals the deleted set only when nothing raced.
      # `:notes` excludes markers so `Folders.delete/4` can report content
      # notes without recounting a set it no longer owns.
      {:ok, %{deleted: MapSet.size(deleted_ids), notes: length(real_notes)}}
    end
  end

  # ── Restore an undoable delete (#609) ──────────────────────────────────────

  # Notes per restore transaction. Each one goes through `move_note/7`
  # (decrypt, CRDT merge, re-encrypt), far heavier than a delete's flag flip,
  # so the chunk is well under `Attachments.delete_chunk_size/0`.
  @restore_chunk 100

  @typedoc "Which trashed rows a restore is about."
  @type restore_which :: Ecto.UUID.t() | {:ids, [Ecto.UUID.t()]}

  @doc """
  The notes half of `Engram.Folders.restore_op/3`, read-only: the rows
  `which` names in this vault's trash (an `op_id`: what that undoable
  delete stamped; `{:ids, ids}`: those trashed notes, however they were
  deleted), split into what can come back and what
  is skipped. A note whose path a live note now holds is skipped as
  `:path_taken`; a row deleted before `cutoff` (past trash retention) as
  `:expired`. Folder markers come back as folder names.

  Refuses with `{:error, {:limit_reached, :notes_cap, limit, current}}` when
  the restorable notes would take the user past `notes_cap`.
  """
  @spec plan_restore(map(), map(), restore_which(), DateTime.t()) ::
          {:ok, %{notes: [Note.t()], folders: [String.t()], skipped: [map()]}}
          | {:error, term()}
  def plan_restore(user, vault, which, cutoff) do
    user = Crypto.fresh_user(user)

    case Crypto.get_dek(user) do
      {:ok, dek} -> plan_restore(user, vault, which, cutoff, dek)
      {:error, :no_dek} -> {:ok, %{notes: [], folders: [], skipped: []}}
      {:error, reason} -> key_error(reason)
    end
  end

  defp plan_restore(user, vault, which, cutoff, dek) do
    rows =
      Repo.with_tenant!(user.id, fn ->
        Repo.all(from(n in restorable(user, vault, which), select: struct(n, @note_meta_fields)))
      end)

    {rows, expired} = Enum.split_with(rows, &(DateTime.compare(&1.deleted_at, cutoff) != :lt))
    {markers, real} = Enum.split_with(rows, &(&1.kind == "folder"))

    # Non-raising (#609 review N2): one damaged row is a skip, not a restore
    # that fails at the same row on every retry.
    {real, bad_notes} =
      real
      |> Crypto.decrypt_notes_batch(user)
      |> Enum.zip(real)
      |> Enum.split_with(&match?({{:ok, _}, _}, &1))

    real = Enum.map(real, fn {{:ok, note}, _raw} -> note end)

    {folders, bad_markers} =
      markers
      |> Enum.map(&{marker_folder(&1, dek), &1})
      |> Enum.split_with(&match?({{:ok, _}, _}, &1))

    unreadable =
      Enum.map(bad_notes ++ bad_markers, fn {_err, row} ->
        %{id: row.id, kind: row.kind, reason: :unreadable}
      end)

    with held when is_map(held) <- note_ids_at(user, vault, Enum.map(real, & &1.path)) do
      {free, taken} = Enum.split_with(real, &(not Map.has_key?(held, &1.path)))

      with :ok <- restore_cap(user, length(free)) do
        {:ok,
         %{
           notes: free,
           folders: folders |> Enum.map(fn {{:ok, f}, _} -> f end) |> Enum.uniq(),
           skipped:
             Enum.map(taken, &%{path: &1.path, kind: "note", reason: :path_taken}) ++
               Enum.map(expired, &%{id: &1.id, kind: &1.kind, reason: :expired}) ++ unreadable
         }}
      end
    end
  end

  # A rename's old-path tombstone is never restorable: it is unstamped, and
  # `only_trashed/1` leaves it out by id.
  defp restorable(user, vault, op_id) when is_binary(op_id),
    do:
      from(n in scoped(user, vault), where: n.delete_op_id == ^op_id and not is_nil(n.deleted_at))

  defp restorable(user, vault, {:ids, ids}),
    do: from(n in HardDelete.only_trashed(scoped(user, vault)), where: n.id in ^ids)

  # Restoring is not exempt from `notes_cap` the way a sync resurrect is: an
  # undo of a 5,000-note delete brings back 5,000 notes at once.
  defp restore_cap(_user, 0), do: :ok

  defp restore_cap(user, n) do
    case check_notes_cap(user, n - 1) do
      :ok ->
        :ok

      {:error, {:notes_cap_reached, limit, current}} ->
        {:error, {:limit_reached, :notes_cap, limit, current}}
    end
  end

  @doc """
  Brings back `notes` (from `plan_restore/4`) at their own paths, through the
  same `move_note/7` resurrect leg an id-keyed re-push takes, minus the
  delete-wins window (`recent_same_path_tombstone?/3`): an undo is the user
  asking for the note back, not a stale device.

  The paths are claimed in the index authority FIRST, outside any
  transaction (see `docs/context/crdt-create-is-a-rename.md`), then the rows
  come back in chunks of #{@restore_chunk}, each its own transaction, each
  row re-checked against `which` so a row that changed since the plan is
  left alone. Each restored note gets a fresh seq, an upsert broadcast and
  an index pass, which embeds only what has no vector any more (all of it,
  unless `Engram.Indexing.TrashedVectors` kept them).

  Returns the restored notes and any that could not come back (`:changed`).
  `Crypto.key_ready/1`'s error when the key is lost partway: the chunks before
  that stay restored, and the same call brings back the rest.
  """
  @spec restore_notes(map(), map(), restore_which(), [Note.t()]) ::
          {:ok, %{restored: [Note.t()], skipped: [map()]}} | {:error, term()}
  def restore_notes(_user, _vault, _which, []), do: {:ok, %{restored: [], skipped: []}}

  def restore_notes(user, vault, which, notes) do
    user = Crypto.fresh_user(user)

    with {:ok, claimed, taken} <- claim_restore_paths(user, vault, Enum.sort_by(notes, & &1.path)),
         {:ok, restored, skipped} <- restore_chunks(user, vault, which, claimed) do
      {:ok, %{restored: restored, skipped: Enum.map(taken, &path_taken/1) ++ skipped}}
    end
  end

  # Every path was claimed up front, so a row that does not come back (a skip,
  # or every row from a chunk that failed on) would leave a durable claim
  # naming a tombstone: a path nothing can be renamed into again
  # (crdt-create-is-a-rename.md). Release those after each chunk, and for the
  # rest when the restore stops. `ReleaseIndexEntries` re-checks the note is
  # still gone, so a later retry that restores the row is not undone.
  defp restore_chunks(user, vault, which, claimed) do
    claimed
    |> Enum.chunk_every(restore_chunk_size())
    |> Enum.reduce_while({:ok, [], [], claimed}, fn chunk, {:ok, restored, skipped, pending} ->
      case releasing(user, vault, pending, fn -> restore_ready(user, vault, which, chunk) end) do
        {:ok, {r, s}} ->
          back = MapSet.new(r, & &1.id)
          release_claims(user, vault, Enum.reject(chunk, &MapSet.member?(back, &1.id)))
          {:cont, {:ok, restored ++ r, skipped ++ s, Enum.drop(pending, length(chunk))}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, restored, skipped, _pending} -> {:ok, restored, skipped}
      {:error, _} = err -> err
    end
  end

  # The key is asked for before EVERY chunk: lost between two, it would make
  # every note of the later ones read as damaged (`decrypt_tomb/2`).
  defp restore_ready(user, vault, which, chunk) do
    with :ok <- Crypto.key_ready(user),
         do: {:ok, restore_chunk(user, vault, which, chunk)}
  end

  # `fun`'s answer; `notes` lose their claims when it is an error or `fun`
  # does not return.
  defp releasing(user, vault, notes, fun) do
    result = fun.()
    if match?({:error, _}, result), do: release_claims(user, vault, notes)
    result
  catch
    kind, reason ->
      release_claims(user, vault, notes)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp release_claims(_user, _vault, []), do: :ok

  defp release_claims(user, vault, notes) do
    _ = ReleaseIndexEntries.enqueue(user.id, vault.id, Enum.map(notes, & &1.id))
    :ok
  end

  # `:restore_chunk` lowers it (tests).
  defp restore_chunk_size, do: Application.get_env(:engram, :restore_chunk, @restore_chunk)

  defp path_taken(note), do: %{path: note.path, kind: "note", reason: :path_taken}

  # One batch claim, outside any transaction. The batch is refused whole when
  # ANY path is held in the index by another note (a map-only collision the
  # plan's row check cannot see), so on that refusal claim one by one and skip
  # the held paths: one stale index entry must not fail the whole undo. Returns
  # `{:ok, claimed, taken}`.
  defp claim_restore_paths(user, vault, notes) do
    case claim_cascade(user, vault, Enum.map(notes, &{&1.path, &1.id}), []) do
      :ok ->
        {:ok, notes, []}

      {:error, :conflict} ->
        Enum.reduce_while(notes, {:ok, [], []}, fn note, {:ok, claimed, taken} ->
          case releasing(user, vault, claimed, fn -> claim_restore_path(user, vault, note) end) do
            :ok -> {:cont, {:ok, claimed ++ [note], taken}}
            :taken -> {:cont, {:ok, claimed, taken ++ [note]}}
            {:error, _} = err -> {:halt, err}
          end
        end)

      {:error, _} = err ->
        err
    end
  end

  defp claim_restore_path(user, vault, note) do
    case claim_cascade(user, vault, [{note.path, note.id}], []) do
      {:error, :conflict} -> :taken
      other -> other
    end
  end

  # One transaction per chunk, and every row in its own savepoint
  # (`restore_one/2`), so a path a live note took since the plan is a skip,
  # not an aborted chunk. Broadcasts go out after the chunk commits.
  defp restore_chunk(user, vault, which, chunk) do
    ids = Enum.map(chunk, & &1.id)

    {:ok, results} =
      Repo.with_tenant(user.id, fn ->
        from(n in restorable(user, vault, which), where: n.id in ^ids and n.kind == "note")
        # The restored body is the one `note_bodies` holds (`NoteBody`). The
        # vault's moved-folder bit rides the read (`moved__`): a vault with
        # none frees no stale key, one statement per note less.
        |> NoteBody.select_map(NoteBody.note_fields(), %{
          moved__: dynamic([n], WalkSql.named_probe(n.vault_id))
        })
        |> Repo.all()
        |> Enum.map(&NoteBody.to_note(&1, [:moved__]))
        |> then(fn rows ->
          moved? = Enum.any?(rows, fn {_n, %{moved__: m}} -> m == true end)
          rows |> Enum.map(&elem(&1, 0)) |> restore_rows(user, vault, moved?)
        end)
        |> tap(&rebuild_restored_attrs(user, &1))
        |> tap(&enqueue_restored_jobs(user, &1))
      end)

    restored = for {_id, {:ok, note}} <- results, do: note
    Enum.each(restored, &(:ok = broadcast_change(user, vault.id, "upsert", &1.path, &1, [])))

    skipped =
      for n <- chunk,
          reason = skip_reason(Map.get(results, n.id)),
          reason != nil,
          do: %{path: n.path, kind: "note", reason: reason}

    {restored, skipped}
  end

  # Gone from the trash since the plan (restored or deleted again elsewhere).
  defp skip_reason(nil), do: :changed
  defp skip_reason({:ok, _note}), do: nil
  defp skip_reason({:skip, reason}), do: reason

  # E-F5: a trash drops the note's `note_attrs` (T3), so the chunk's restored
  # notes get them rebuilt in the chunk's own transaction, in one batch
  # (`Indexing.rebuild_note_attrs/2`), not per note.
  defp rebuild_restored_attrs(user, results) do
    _ = Engram.Indexing.rebuild_note_attrs(user, for({_id, {:ok, note}} <- results, do: note))
    :ok
  end

  # The delete cleared embed_hash, so every restored note gets an index pass
  # (it embeds what has no vector any more). One bulk insert for the chunk
  # (#2169), inside its transaction: a rolled-back chunk queues nothing, and a
  # row skipped above (its savepoint rolled back) is not in `results` as
  # `{:ok, _}`.
  defp enqueue_restored_jobs(user, results) do
    entries = for {_id, {:ok, note}} <- results, do: {note.id, EmbedNote.priority_for(note)}
    ContentCommit.enqueue_jobs_bulk(entries, user.id)
  end

  # Decrypt the whole chunk, resolve its distinct folders ONCE (vault seq lock
  # first, outside the per-row savepoints, so a skipped row cannot take a
  # folder row with it), then write each row against that map.
  defp restore_rows(tombs, user, vault, moved?) do
    decrypted = Map.new(tombs, &{&1.id, decrypt_tomb(user, &1)})

    folders =
      for {_id, {:ok, prior}} <- decrypted, uniq: true, do: Helpers.extract_folder(prior.path)

    refs =
      if folders == [] do
        %{}
      else
        :ok = Engram.Vaults.lock_seq!(vault.id)
        refs = Rows.ensure_all!(user, vault.id, folders, root: true)
        refs
      end

    Map.new(decrypted, fn
      {id, {:ok, prior}} -> {id, restore_decrypted(user, prior, refs, moved?)}
      {id, skip} -> {id, skip}
    end)
  end

  defp decrypt_tomb(user, tomb) do
    case Crypto.maybe_decrypt_note_fields(tomb, user) do
      {:ok, prior} ->
        {:ok, prior}

      {:error, reason} ->
        DecryptFailure.log("decrypt_failed", reason, user_id: user.id, note_id: tomb.id)
        {:skip, :unreadable}
    end
  end

  defp restore_decrypted(user, prior, refs, moved?) do
    folder = Helpers.extract_folder(prior.path)

    # A unique violation (a live note took the path after the plan) rolls
    # back this row only: `write_moved/3` writes under a savepoint.
    case move_note(
           prior,
           stored_attrs(prior),
           user,
           prior.path,
           folder,
           "restore",
           false,
           folder_refs: refs,
           # In a moved vault the plan counts a stale key as free (the
           # shown-path rule), so the free re-paths its holder first.
           free_slot: moved?,
           # restore_notes queues every restored note's jobs in one bulk insert.
           outbox: false,
           rebuild_attrs: false
         ) do
      {:ok, {:moved, _prev_hash, updated, _merged_text, _content_hash}} ->
        {:ok, decrypt_or_raise!(updated, user)}

      {:error, %Ecto.Changeset{}} ->
        {:skip, :path_taken}

      # The CRDT merge or re-encrypt refused the row; it stays in trash.
      {:error, _reason} ->
        {:skip, :unreadable}

      :stale_snapshot ->
        {:skip, :changed}
    end
  end

  # The fence skipping a row is the ONLY in-prod evidence that the #1346 race
  # is real, and the row it spares becomes a live note whose ancestor folder
  # markers were just deleted — an orphan, exactly the shape
  # `Folders.log_orphaned_attachments/4` refuses to let pass silently.
  #
  # Two distinct causes land here and the log does not try to tell them apart,
  # because the operator response is the same (look at the note, it is intact):
  #
  #   1. A move OUT of the tree — the case this fence exists for.
  #   2. A move deeper INSIDE the tree, into a folder created after the scan.
  #      The predicate is membership in the hmacs the scan OBSERVED, not "under
  #      the target prefix" — and it cannot be the latter, because `folder` is
  #      HMAC'd and SQL cannot prefix-match a keyed hash. So `Docs/a.md` moving
  #      to `Docs/new-sub/a.md` mid-delete is skipped even though it is still
  #      inside the tree the user asked to delete. Fail-safe (the note lives)
  #      and self-healing (a fresh scan sees it), but it is a real skip class.
  defp log_fenced_skips(user, vault, matches, deleted_ids) do
    skipped = Enum.reject(matches, &MapSet.member?(deleted_ids, &1.id))

    if skipped != [] do
      Logger.warning(
        "folder delete: membership fence skipped rows — they moved between scan and delete",
        Metadata.with_category(:warning, :sync,
          user_id: user.id,
          vault_id: vault.id,
          scanned: length(matches),
          deleted: MapSet.size(deleted_ids),
          skipped: length(skipped)
        )
      )
    end

    :ok
  end

  # The membership fence itself, one arm per kind of scanned row, each keyed
  # by the row's primary key and re-asserting what placed it in the scan:
  #
  #   * a note with a folder reference: it still names one of the scanned
  #     folder rows, and that row is live at the path the scan walked it at
  #     (`folder_row_path`). A folder row renamed or moved in place (same id,
  #     new path: its own rename or an ancestor's) fails the second half, so a
  #     stale delete of the old path removes nothing. The second half is
  #     `placed_now/3`, read after the vault row lock every folder writer
  #     takes, so no rename lands between it and the update. Never
  #     `notes.folder_hmac` (R9) nor a stored folder path hash (S6 step 3).
  #   * a drift note (no reference at scan, or one to a row the scan did not
  #     walk; placed by its own folder envelope): its `folder_nonce` is
  #     unchanged. Every path change
  #     re-encrypts the envelope (new nonce); a drain heal that sets the
  #     reference meanwhile does not, so the note still goes. (A legacy
  #     `AadRebind` re-encrypt in between also changes the nonce: that note
  #     is skipped, logged, and a fresh delete takes it.)
  #   * a folder marker: its `folder_hmac`, which is a marker's path identity.
  #
  # Cost per row: one primary-key probe on `notes`. `placed_now/3` costs the
  # distinct folder rows referenced and their ancestors (one chain read).
  defp fenced_delete_query(chunk, placed_ok) do
    {markers, notes} = Enum.split_with(chunk, &(&1.kind == "folder"))
    # Placed = its reference names a folder row the scan walked. A note read
    # with a reference to a row the scan did not walk (a heal landed between
    # the scan's statements) is fenced like drift: by its own envelope.
    {placed, drift} =
      Enum.split_with(notes, &(&1.folder_ref_id != nil and is_binary(&1.folder_row_path)))

    # A placed note whose folder row has moved since the scan is not deleted.
    placed = Enum.filter(placed, &MapSet.member?(placed_ok, &1.folder_ref_id))

    fence =
      [placed_arm(placed), drift_arm(drift), marker_arm(markers)]
      |> Enum.reject(&is_nil/1)
      # Every placed row of the chunk moved since the scan: nothing to delete.
      |> Enum.reduce(dynamic(false), &dynamic([n], ^&2 or ^&1))

    # Every row's id at the top level too, so the plan is a primary-key
    # lookup: an OR of the arms alone is planned as an index scan with the
    # arms as a filter.
    ids = Enum.map(chunk, & &1.id)

    from(n in Note,
      as: :n,
      where: n.id in ^ids,
      where: ^fence,
      where: is_nil(n.deleted_at),
      select: n.id
    )
  end

  defp placed_arm([]), do: nil

  defp placed_arm(rows) do
    ids = Enum.map(rows, & &1.id)
    refs = rows |> Enum.map(& &1.folder_ref_id) |> Enum.uniq()
    dynamic([n], n.id in ^ids and n.folder_ref_id in ^refs)
  end

  # The folder rows (referenced by the scanned placed notes) still live at
  # the path the scan walked them at: their chain read now, after the
  # caller took the vault row lock. One chain read for all of them, O(the
  # distinct rows and their ancestors), never notes.
  defp placed_now(dek, vault_id, matches) do
    scanned =
      for %{kind: "note", folder_ref_id: ref, folder_row_path: p} <- matches,
          ref != nil and is_binary(p),
          into: %{},
          do: {ref, p}

    now = Rows.paths_by_ids(dek, vault_id, Map.keys(scanned))
    for {ref, p} <- scanned, now[ref] == p, into: MapSet.new(), do: ref
  end

  defp drift_arm([]), do: nil

  defp drift_arm(rows) do
    ids = Enum.map(rows, & &1.id)
    nonces = Enum.map(rows, & &1.folder_nonce)
    dynamic([n], n.id in ^ids and n.folder_nonce in ^nonces)
  end

  # `folder_hmac` is NOT NULL on a marker (`notes_kind_shape_v5_check`), so
  # the list never holds a nil that would drop a row from the match set.
  defp marker_arm([]), do: nil

  defp marker_arm(rows) do
    ids = Enum.map(rows, & &1.id)
    hmacs = rows |> Enum.map(& &1.folder_hmac) |> Enum.uniq()
    dynamic([n], n.id in ^ids and n.folder_hmac in ^hmacs)
  end

  @doc """
  Atomic batch cascading delete for folder markers identified by id.

  For each id in `marker_ids`: resolves the folder marker (ownership-checked),
  decrypts its folder name, then runs `delete_folder/3` to soft-delete the
  marker plus every descendant. All-or-nothing: any missing/cross-vault id
  rolls the entire transaction back.

  Returns `{:ok, %{deleted: total}}` where `total` is the SUM of per-folder
  cascade counts (markers + real notes) across the batch. Returns
  `{:error, {:not_found, id}}` for the first missing or cross-vault id.

  Empty list short-circuits to `{:ok, %{deleted: 0}}` without opening a
  transaction.

  PubSub disclosure (same caveat as `batch_delete_notes/3`): `delete_folder/3`
  fires `note_changed` broadcasts per affected real note and marker inside the
  transaction. Subscribers may receive delete events for cascades that get rolled back when
  a later id in the batch fails. After-commit hooks are tracked as a follow-up.
  """
  @spec batch_delete_folders(map(), map(), [integer()]) ::
          {:ok, %{required(:deleted) => non_neg_integer(), optional(:folders) => [String.t()]}}
          | {:error, {:not_found, integer()} | term()}
  def batch_delete_folders(_user, _vault, []), do: {:ok, %{deleted: 0}}

  def batch_delete_folders(user, vault, marker_ids) when is_list(marker_ids) do
    # Owns the after_commit queue: the cascade stops the deleted notes' rooms
    # only once this transaction really commits (a room stopped earlier can be
    # re-bound to the still-live row and survive the delete).
    Repo.transaction_after_commit(fn ->
      # Resolve every marker first (cheap indexed lookups), then run ONE
      # shared-scan cascade for all folders — the old per-id shape
      # re-fetched and re-decrypted the entire vault once per marker.
      with {:ok, folders} <- resolve_folder_markers(user, vault, marker_ids),
           # do_delete_folders/3 can return {:error, {:dek_unavailable, _}}
           # (scan_folders re-checks the DEK, and a rotation can land between
           # the resolve's get_dek and that one). Hard-matching turned that
           # into a MatchError + 500 instead of the clean rollback this
           # transaction is shaped to give.
           {:ok, %{deleted: n}} <- do_delete_folders(Crypto.fresh_user(user), vault, folders) do
        %{deleted: n, folders: folders}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  The decrypted folder path of each explicit folder in `marker_ids`, the ids
  the folder listings hand out (ownership-checked, `explicit_folder_paths/4`).
  `{:error, {:not_found, id}}` for the first id that is not a live explicit
  folder in this vault.
  """
  @spec resolve_folder_markers(map(), map(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, {:not_found, String.t()} | term()}
  def resolve_folder_markers(user, vault, marker_ids) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      # One read for every valid id (not one per id), ids checked in
      # order; a malformed id is "not found", like any other missing one.
      cast = Map.new(marker_ids, &{&1, Ecto.UUID.cast(&1)})
      valid = for {_id, {:ok, uuid}} <- cast, do: uuid
      paths = explicit_folder_paths(user, vault, valid, dek)

      Enum.reduce_while(marker_ids, {:ok, []}, fn id, {:ok, acc} ->
        with {:ok, uuid} <- cast[id],
             {:ok, path} <- Map.fetch(paths, uuid) do
          {:cont, {:ok, [path | acc]}}
        else
          _ -> {:halt, {:error, {:not_found, id}}}
        end
      end)
    end
  end

  @doc """
  Atomic batch folder move. Each source folder marker in `marker_ids` is
  moved into the folder identified by `target_folder_id` (another marker's id).

  For each source: resolves the marker, computes the new folder path as
  `target_folder <> "/" <> Path.basename(source_folder)`, then delegates to
  `rename_folder/4` — which already cascades through descendants and
  re-encrypts path/folder/tags.

  **Per folder, not all-or-nothing** (changed with #1151 step 2). Each folder's
  cascade claims its paths in the CRDT authority BEFORE moving rows, and a claim
  cannot be rolled back — so a batch-wide transaction could only ever revert the
  rows, leaving the claims committed and the next projection run re-applying the
  moves the API had just reported as failed. Wrapping the batch was therefore
  not providing atomicity, it was hiding its absence. The loop still halts on
  the first failure; folders already moved stay moved.

  Returns `{:ok, %{moved: n}}` on success (n = `length(marker_ids)`).
  Returns `{:error, {:not_found, id}}` for a missing/cross-vault source or for a
  missing target marker (with `id == target_folder_id`). Returns
  `{:error, {:conflict, id}}` when `rename_folder/4` rejects the destination
  (rows already present at the immediate target folder).

  Empty list short-circuits to `{:ok, %{moved: 0}}` without opening a
  transaction or resolving the target.

  PubSub: each folder's broadcasts now fire for a cascade that actually
  committed, since there is no batch-wide rollback left to invalidate them.
  """
  @spec batch_move_folders(map(), map(), [String.t()], String.t() | {:path, String.t()}) ::
          {:ok,
           %{
             required(:moved) => non_neg_integer(),
             optional(:pairs) => [{String.t(), String.t()}]
           }}
          | {:error, {:not_found | :conflict | :cycle, String.t()} | term()}
  def batch_move_folders(_user, _vault, [], _target_folder_id), do: {:ok, %{moved: 0}}

  # Move folders under a parent given by PATH. No marker is required at the
  # target — a "derived" parent exists purely as a path. `folder == ""` is root.
  def batch_move_folders(user, vault, marker_ids, target) when is_list(marker_ids) do
    with {:ok, user, target_folder, dek} <- resolve_move_target(user, vault, target) do
      reduce_move_folders(user, vault, marker_ids, target_folder, dek)
    end
  end

  # The batch target as a folder path, with the user (dek ensured) and dek.
  defp resolve_move_target(user, _vault, {:path, folder}) when is_binary(folder) do
    with {:ok, folder} <- PathSanitizer.sanitize_target(folder),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      {:ok, user, folder, dek}
    end
  end

  defp resolve_move_target(user, vault, "root"), do: resolve_move_target(user, vault, {:path, ""})

  defp resolve_move_target(user, vault, target_folder_id) when is_binary(target_folder_id) do
    with {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, folder} <- explicit_folder_path(user, vault, target_folder_id, dek) do
      {:ok, user, folder, dek}
    else
      {:error, :not_found} -> {:error, {:not_found, target_folder_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Shared move loop (runs inside a transaction): move each marker under
  # `target_folder` (a path), rolling the whole batch back on the first failure.
  #
  # ONE shared vault scan for the whole batch (mirrors do_delete_folders/3) —
  # the old shape re-ran fetch_decrypted_live_rows (a vault fetch + decrypt)
  # inside EVERY marker's rename cascade. The scan is advanced IN MEMORY after
  # each successful rename so a batch containing a parent and its own
  # descendant still filters against post-move state (the per-marker re-scan
  # got that for free by re-reading the DB inside the same transaction).
  defp reduce_move_folders(user, vault, marker_ids, target_folder, dek) do
    with {:ok, sources} <- resolve_move_folders(user, vault, marker_ids, target_folder, dek) do
      do_reduce_move_folders(user, vault, marker_ids, target_folder, dek, sources)
    end
  end

  # Pre-flight EVERY marker before moving any of them.
  #
  # This batch used to be wrapped in one transaction, which is no longer
  # possible: each folder's cascade claims its paths in the CRDT authority
  # before touching rows, and a claim cannot be rolled back — so a batch-wide
  # transaction could only revert rows while the claims stood, and the next
  # projection run would re-apply the very moves the API reported as failed.
  #
  # Dropping the transaction without this would half-apply a batch on an
  # unresolvable or cyclic id, which is worse than either. So the failures that
  # are knowable up front — a missing or cross-vault marker, and a cycle — are
  # detected here, with nothing moved. What genuinely cannot be pre-checked is a
  # path collision that only exists once earlier folders in the batch have
  # moved; that still halts mid-batch, and the folders already moved stay moved.
  # Returns the markers' folders, which bound the batch's shared scan.
  defp resolve_move_folders(user, vault, marker_ids, target_folder, dek) do
    Enum.reduce_while(marker_ids, {:ok, []}, fn id, {:ok, sources} ->
      case explicit_folder_path(user, vault, id, dek) do
        {:ok, source} ->
          if target_folder == source or String.starts_with?(target_folder, source <> "/") do
            {:halt, {:error, {:cycle, id}}}
          else
            {:cont, {:ok, [source | sources]}}
          end

        {:error, :not_found} ->
          {:halt, {:error, {:not_found, id}}}
      end
    end)
  end

  # The scan holds every row under any marker's folder as resolved. A marker
  # that sits under an earlier one in the batch moves with it in memory
  # (advance_renamed_rows/3), and its rows were already under the earlier
  # folder, so later lookups by its current folder still find them.
  defp do_reduce_move_folders(user, vault, marker_ids, target_folder, dek, sources) do
    # The drift is read once for every marker's target check. A moved drift
    # note is re-pointed by its cascade, so it leaves the list.
    {rows, drift} = scan_with_drift(user, vault, sources)

    marker_ids
    |> Enum.reduce_while({%{moved: 0, pairs: []}, {rows, drift}}, fn id, {acc, {rows, drift}} ->
      case move_folder_into(user, vault, id, target_folder, dek, {rows, drift}) do
        {:ok, {old_folder, new_folder}} ->
          acc = %{acc | moved: acc.moved + 1, pairs: [{old_folder, new_folder} | acc.pairs]}
          drift = Enum.reject(drift, fn {_id, f} -> folder_in?(f, [old_folder]) end)
          {:cont, {acc, {advance_renamed_rows(rows, old_folder, new_folder), drift}}}

        {:error, :not_found} ->
          {:halt, {:rollback, {:not_found, id}}}

        {:error, :conflict} ->
          {:halt, {:rollback, {:conflict, id}}}

        {:error, :cycle} ->
          {:halt, {:rollback, {:cycle, id}}}

        # The plan disagreed with the locked scan: `with_folder_claims/5` retries.
        {:error, :claims_stale} ->
          {:halt, {:rollback, :claims_stale}}
      end
    end)
    |> case do
      {:rollback, reason} -> {:error, reason}
      {%{pairs: pairs} = acc, _rows} -> {:ok, %{acc | pairs: Enum.reverse(pairs)}}
    end
  end

  # In-memory mirror of what do_rename_folder/6 just committed, applied to the
  # shared batch scan: rows under `old_folder` get folder/path rewritten and
  # (real notes) dek_version bumped to AAD-bound — exactly the DB-visible
  # outcome — so the next marker in the batch sees current state without a
  # re-scan. Filter + rewrite arithmetic MUST match do_rename_folder/6.
  defp advance_renamed_rows(rows, old_folder, new_folder) do
    old_prefix = old_folder <> "/"

    Enum.map(rows, fn n ->
      folder = n.folder || ""

      if folder == old_folder or String.starts_with?(folder, old_prefix) do
        new_note_folder = moved_folder(folder, old_folder, new_folder)

        new_path =
          case n.kind do
            "folder" -> n.path
            _ -> new_note_folder <> String.slice(n.path, String.length(folder)..-1//1)
          end

        dek_version =
          if n.kind == "note", do: Crypto.row_version_aad_bound(), else: n.dek_version

        %{n | folder: new_note_folder, path: new_path, dek_version: dek_version}
      else
        n
      end
    end)
  end

  # Resolve source marker → compute new folder under target → delegate to
  # the gated rename (which cascades through descendants, reusing the shared
  # batch scan). Mirrors apply_moves/3's contract: returns {:ok, _}
  # or {:error, atom}.
  defp move_folder_into(user, vault, id, target_folder, dek, {rows, drift}) do
    case explicit_folder_path(user, vault, id, dek) do
      {:ok, source_folder} ->
        # Cycle guard: moving a folder into itself or any descendant would
        # produce a path that's a strict suffix of the source, which both
        # `do_rename_folder/6`'s prefix scan can't reason about and is
        # semantically nonsense ("a" cannot live under "a/b"). Catch it
        # before the cascade runs so the caller gets a stable `:cycle`
        # signal instead of partial moves or a Postgrex crash.
        if target_folder == source_folder or
             String.starts_with?(target_folder, source_folder <> "/") do
          {:error, :cycle}
        else
          leaf = Path.basename(source_folder)

          new_folder =
            case target_folder do
              "" -> leaf
              tf -> tf <> "/" <> leaf
            end

          # rename_folder_gated's errors are :conflict and (unreachable here, the
          # batch has its own :cycle guard above) :invalid_path — the batch entry
          # point already ran ensure_user_dek, so rename_folder/4's wider
          # error surface can't arise here (dialyzer proves the coverage).
          case rename_folder_gated(user, vault, source_folder, new_folder, rows, drift) do
            # Nothing under it carried the move: an empty explicit folder's
            # row moves alone (`Rows.move_bare_explicit/4`, S6 step 4).
            {:ok, 0} -> move_bare_folder(user, vault, source_folder, new_folder)
            {:ok, _count} -> {:ok, {source_folder, new_folder}}
            {:error, :conflict} -> {:error, :conflict}
            {:error, :claims_stale} = stale -> stale
            {:error, :invalid_path} -> {:error, :cycle}
          end
        end

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Private
  # ---------------------------------------------------------------------------

  defp move_bare_folder(user, vault, source, target) do
    case Repo.with_tenant!(user.id, fn ->
           Rows.move_bare_explicit(user, vault.id, source, target)
         end) do
      {:ok, _} -> {:ok, {source, target}}
      {:error, :conflict} -> {:error, :conflict}
      {:error, :invalid_path} -> {:error, :cycle}
      # Content landed under it since the scan: the batch re-plans.
      {:error, :claims_stale} = stale -> stale
    end
  end

  # T3.2 helper — base64-encoded HMAC of a plaintext path under the user's
  # filter key. Used at Oban-enqueue boundaries so plaintext path / old_path
  # never enters `oban_jobs.args` JSONB. Raises on filter-key load failure
  # (Phase B.4 invariant: every authenticated request has a usable DEK).
  defp old_path_hmac_b64!(user, path) do
    filter_key = Crypto.filter_key!(user)
    filter_key |> Crypto.hmac_field(path) |> Base.encode64()
  end

  # The decrypt of a note row found by a path lookup: shown at that `path`
  # (`Location.found_at/2`), whatever its stored path still says (S5, a
  # folder moved without a cascade). Two by-path reads skip it on purpose:
  # - `get_note_for_update/4`: its row is the `locked_note:` a write takes,
  #   and that write decides old and new paths by `Location.shown_path/3`
  #   (`same_path?/4`), which needs the row's STORED path to compare.
  # - `find_note_by_path/4` (`note_exists?/3`, `get_note_metadata/3`):
  #   raw rows for an id, hash or existence check; it never decrypts, so
  #   no path is shown from it.
  defp decrypt_at(note, user, path),
    do: note |> decrypt_stored!(user) |> Location.found_at(path)

  # Phase B.3: decryption MUST raise on failure. Returning the un-decrypted
  # struct (with virtual path/folder/tags = nil) silently serializes
  # `{"path": null, "tags": []}` over a 200 OK and ships malformed sync events
  # to every connected device. Decrypt failure on persisted ciphertext means
  # real data corruption — surface it as a 5xx with a Sentry hit so operators
  # can intervene, never paper over it.
  defp decrypt_or_raise!(nil, _user), do: nil

  # Release M: a note with no stored path (release N's shape) comes back
  # with its derived path (`Location.with_keyless_path/3`, `with_paths/2`), so every
  # read here that shows, compares or re-writes a path has one; a note with
  # a stored path costs nothing more. A read that places its notes itself
  # (`Location.put_paths/3`, `found_at/2`) takes `decrypt_stored!/2` instead,
  # or the folders are walked once per note (#3202).
  # The path is part of that rule: it has a key load of its own, which raises
  # here rather than handing back a note with no path.
  defp decrypt_or_raise!(%Note{} = note, user) do
    case decrypt_stored!(note, user) do
      %Note{path: nil} = bare -> Location.with_keyless_path(user, bare, Crypto.dek!(user))
      note -> note
    end
  end

  defp decrypt_or_raise!(notes, user) when is_list(notes),
    do: Location.with_paths(user, decrypt_stored!(notes, user))

  # Decrypted with the path the row stores: nil for a keyless one.
  defp decrypt_stored!(%Note{} = note, user) do
    case Crypto.maybe_decrypt_note_fields(note, user) do
      {:ok, decrypted} -> decrypted
      {:error, reason} -> Unreadable.raise_undecryptable!(note, user, reason)
    end
  end

  defp decrypt_stored!(notes, user) when is_list(notes) do
    notes
    |> Crypto.decrypt_notes_batch(user)
    |> Enum.zip(notes)
    |> Enum.map(fn
      {{:ok, decrypted}, _note} -> decrypted
      {{:error, reason}, note} -> Unreadable.raise_undecryptable!(note, user, reason)
    end)
  end

  # The text a rename writes back under the row's new AAD: the stored body,
  # never the text a read may derive from the CRDT state (`:body_from_state`).
  # A rename edits no text, so what only the stored body holds stays there.
  defp stored_body!(%Note{} = note, user) do
    case Crypto.decrypt_note_body_stored(note, user) do
      {:ok, %Note{content: stored}} -> stored || ""
      {:error, reason} -> Unreadable.raise_undecryptable!(note, user, reason)
    end
  end

  # Decrypts an envelope (ciphertext + nonce) with the user's DEK and the
  # supplied AAD. Raises if decryption fails — used in Phase B aggregations
  # where a failure means data corruption, not a recoverable condition.
  defp decrypt_envelope!(ct, nonce, dek, aad) do
    case Envelope.decrypt(ct, nonce, dek, aad) do
      {:ok, plaintext} -> plaintext
      :error -> raise "Phase B envelope decryption failed"
    end
  end

  defp validate_path(nil),
    do:
      {:error, Note.changeset(%Note{}, %{}) |> Ecto.Changeset.add_error(:path, "can't be blank")}

  defp validate_path(""),
    do:
      {:error, Note.changeset(%Note{}, %{}) |> Ecto.Changeset.add_error(:path, "can't be blank")}

  # The one write gate for a note path. Outside the vault (`file:/Users/a/n.md`,
  # `/abs`, a drive, `..`: `PathSanitizer.validate/1`) is `:invalid_path`, never
  # cleaned into a vault path that syncs back to every device. Reserved names
  # and the size caps (`PathSanitizer.check/1`) are a 422 changeset on the path,
  # like a blank one. Returns the sanitized path, so callers never run the
  # fixed-point sanitize twice.
  defp validate_path(path) do
    with {:ok, clean} <- PathSanitizer.validate(path) do
      case PathSanitizer.check(clean) do
        :ok ->
          {:ok, clean}

        {:error, :invalid_path} ->
          {:error,
           Note.changeset(%Note{}, %{})
           |> Ecto.Changeset.add_error(:path, "is not allowed (reserved name or too long)")}
      end
    end
  end

  @doc """
  The `content_hash` of `content` for `user`: what reads return and what a
  writer's `base_hash` is compared against.
  """
  @spec content_hash(map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def content_hash(user, content) do
    with {:ok, key} <- Crypto.dek_content_hash_key(user) do
      {:ok, Crypto.hmac_content_hash(key, content)}
    end
  end

  @spec broadcast_change(
          Ecto.UUID.t() | Engram.Accounts.User.t(),
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          Note.t(),
          keyword()
        ) ::
          :ok
  # The notes both `vault_populated` probes count: live notes (no folder
  # markers, no tombstones) other than the seeded welcome note.
  #
  # The welcome note is excluded because every vault created in the web app gets
  # it FIRST (`Engram.Vaults.WelcomeNote`), as /link vaults did before #2116. Its own write
  # suppresses the event, but counting it afterwards made the user's first real
  # note #2, so the 0->1 probe never fired and the /link success page and the
  # wizard's Obsidian step waited forever. `note_count` still counts the
  # welcome note; the vault JSON's `populated` flag is the client-facing twin
  # of THIS predicate (`Vaults.do_content_counts/2`), so a page deciding
  # whether to wait for the event must read `populated`, not `note_count`.
  #
  # Matched by its root name key (`WelcomeNote.real_note/1`), so a user's own
  # `Welcome to Engram.md` takes the seed's slot and does not count either; the
  # event then fires on their next note.
  defp populating_notes(user, vault) do
    notes = from(n in scoped_live(user, vault), where: n.kind == "note")

    case Engram.Vaults.WelcomeNote.real_note(user) do
      nil -> notes
      real -> where(notes, ^real)
    end
  end

  # Emits `vault_populated` only when this insert took the vault from 0
  # to 1 notes (see `populating_notes/2` for what counts). Subsequent inserts skip the broadcast; the FTUX listener
  # is one-shot anyway, but avoiding extra channel traffic keeps the
  # invariant readable from the server side too.
  # `note_created`'s `surface`: where the note came from. "welcome" is our own
  # seed note, so activation queries can tell it apart from a user's first note.
  defp created_surface(opts) do
    case Keyword.get(opts, :actor) do
      "mcp" -> "mcp"
      "system" -> "welcome"
      "api" <> _ -> "api"
      "sync" -> Keyword.get(opts, :surface, "other")
      _ -> "other"
    end
  end

  defp maybe_broadcast_vault_populated(user, vault) do
    # "Exactly one row?" via LIMIT 2 instead of COUNT(*): the aggregate
    # visits every matching row, so a bulk first-sync paid an O(vault)
    # count on every insert. The probe touches at most two index entries
    # regardless of vault size. Scope stays per-vault (NOT the per-user
    # usage_meters counter — multi-vault users must still get the event
    # for a new vault's first note).
    #
    # Predicates must MATCH the `populated` flag from `Vaults.do_content_counts/2`,
    # because the page this event unblocks decides whether to wait on THAT.
    # `scoped/2` alone counts folder markers and tombstones, which live in
    # this same table — and the plugin's catch-up seeds folder
    # rows BEFORE the first note, so any vault with one empty folder saw 2
    # rows here, skipped the broadcast, and left the web page spinning on a
    # `note_count` of 0 forever. Two "count the notes" predicates that
    # disagree is the bug; keep them identical.
    #
    # `with_tenant/2`, NOT `skip_tenant_check:`. An earlier version of this
    # comment argued the opposite — "the query already filters user_id AND
    # vault_id, so the tenant round-trip buys nothing" — which inverts the
    # order of operations: the policy filters FIRST, so the app-level
    # predicate never gets a chance to be correct. Unscoped, this probe
    # returned `[]`, `length(ids) == 1` was never true, and the broadcast
    # never fired — stranding the `/link` success page and onboarding's
    # install-the-plugin step forever, which is the exact bug this event was
    # ADDED to fix.
    #
    # The cost that comment was guarding against is real but small, and
    # `with_tenant/2` is RE-ENTRANT for the same tenant: the REST upsert
    # caller is already inside the block opened in `upsert_note/4`, so it pays
    # nothing. The CRDT genesis caller used to run it post-commit with no
    # tenant in force, which is precisely why it was the broken caller; it now
    # probes inside its own row transaction too (probe_vault_populated/2).
    ids =
      Repo.with_tenant!(user.id, fn ->
        Repo.all(from(n in populating_notes(user, vault), select: n.id, limit: 2))
      end)

    _ =
      if length(ids) == 1 do
        Repo.after_commit(fn ->
          _ =
            EngramWeb.Endpoint.broadcast("user:#{user.id}", "vault_populated", %{
              vault_id: vault.id
            })

          # The first-content timestamp, whether or not a page is open to see it.
          Engram.Analytics.track(user, "vault_populated", %{vault_id: vault.id})
        end)
      end

    :ok
  end

  defp broadcast_change(user, vault_id, "upsert", path, %Note{} = note, opts) do
    # Protocol rev — dual-field transition: the payload carries BOTH
    # `content` and `content_hash` for one release. `content` is dropped the
    # release after the plugin min-version floor covers the hash-only
    # handler (self-host backends and plugins update on independent
    # cadences — do NOT remove early).
    # `note` here is normally either freshly written (upsert/batch scrub its
    # content) or loaded through Crypto.maybe_decrypt_note_fields (read-boundary
    # scrub), so its text fields are usually already valid UTF-8. The egress
    # scrub below is the last line of defense (#738): a caller that reaches this
    # site with unscrubbed content (a direct DB or CRDT write) would otherwise
    # ship invalid bytes that crash the V2 JSON serializer and take down PubSub.
    # `content: nil` means the row is meta-projected (the folder-rename
    # cascade reads meta columns only, #863) — the body exists but was never
    # loaded. Fabricating `""` here shipped an empty body next to the REAL
    # content_hash, and receivers materialized 0-byte files that then read
    # as converged forever (e2e test_34). Omit the key instead: the plugin's
    # hash-only branch fetches the body when `content` is absent.
    base = %{
      "event_type" => "upsert",
      "id" => note.id,
      "path" => path,
      "vault_id" => vault_id,
      "content_hash" => note.content_hash,
      "title" => note.title || "",
      "folder" => note.folder || "",
      "tags" => note.tags || [],
      "mtime" => FileTime.mtime(note),
      "updated_at" => note.updated_at,
      "version" => note.version,
      # The row's committed seq, the same value a later seq replay returns, so
      # a receiver can fence a stale pre-delete upsert against a delete
      # exactly (Engram-obsidian#642). Additive: older plugins ignore it.
      "seq" => note.seq
    }

    base = if is_binary(note.content), do: Map.put(base, "content", note.content), else: base
    payload = Helpers.scrub_broadcast_payload(base)

    user_id = if is_binary(user), do: user, else: user.id
    topic = "sync:#{user_id}:#{vault_id}"

    _ =
      case Keyword.get(opts, :broadcast_from) do
        pid when is_pid(pid) ->
          # `broadcast_from` excludes the pushing socket; it is never used from
          # the folder cascade (which has no socket to exclude), so it goes
          # straight through (not subject to deferral). Routed through Broadcast
          # so this socket-origin leg logs the same delivery breadcrumb.
          Broadcast.emit_from(pid, topic, "note_changed", payload)

        nil ->
          Broadcast.emit(topic, "note_changed", payload)
      end

    # Deliver-out to CRDT clients (gap ③): push the merged plaintext to a live
    # room's observers and announce the doc so clients lacking it pull. Runs
    # post-commit, best-effort. CRDT-origin writes never reach here (the
    # checkpoint writes the DB directly), so this fires solely for
    # REST/MCP/web/cascade writes — no double-delivery.
    #
    # After commit: the room push is a GenServer.call into a process with its
    # own connection, which would wait on this transaction's row locks.
    #
    # A caller holding the user struct (upsert_note) also holds the full row
    # it just wrote, so deliver-out takes both and reads neither back. Callers
    # passing an id (rename, folder cascade) may hold a meta-only row whose
    # crdt_state was never loaded, so deliver-out re-reads it.
    deliver_note = if is_binary(user), do: note.id, else: note

    Repo.after_commit(fn ->
      CrdtDeliver.deliver_out(user, vault_id, path, deliver_note, note.content || "")
    end)

    :ok
  end

  # `id` may be nil: only the folder-marker delete legitimately has no note
  # id to carry (it's a folder, not a note). Rename old-path "delete" legs
  # (single-note + folder cascade) DO carry the moved note's id since #976,
  # so receivers can correlate the delete+upsert pair as a relocation.
  # When a note is genuinely gone (delete_note/3, batch_delete_notes/3, the
  # folder-delete cascade's real-note loop), callers MUST pass the id: the web
  # client's useNote(id) cache is keyed by id, not path, since the URL-by-id
  # refactor, and only invalidates it `if payload.id !== undefined`. Omitting
  # id here left a currently-open deleted note's editor stuck showing stale
  # content forever in any OTHER tab watching the same note, never re-fetched,
  # never errored. See e2e "deleting the open note" test.
  @spec broadcast_change(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          String.t(),
          String.t(),
          Ecto.UUID.t() | nil,
          keyword()
        ) :: :ok
  defp broadcast_change(user_id, vault_id, event_type, path, id, opts) do
    payload = %{
      "event_type" => event_type,
      "path" => path,
      "vault_id" => vault_id,
      # Parity with the upsert branch, which has always carried "folder".
      # Receivers route a change to the right cached folder listing by this
      # field; omitting it forced every client to re-derive it from the path,
      # and the web app's re-derivation then had to map folder NAME -> folder
      # ID, where a derived folder's null id silently invalidated nothing (the
      # sidebar kept showing notes deleted from another device until reload).
      # The server already knows the folder — send it. Note this is parity for
      # NOTE changes only: attachments.ex builds its own note_changed payloads
      # and still omits the field (harmless — its consumers re-derive).
      "folder" => Helpers.extract_folder(path)
    }

    payload = if id, do: Map.put(payload, "id", id), else: payload

    # The committed seq of the write this event announces (the tombstone, or
    # the rename that vacated the path). Same reason as the upsert's "seq".
    payload =
      case Keyword.get(opts, :seq) do
        seq when is_integer(seq) -> Map.put(payload, "seq", seq)
        _ -> payload
      end

    # Origin attribution (#970): REST-driven changes have no socket pid to
    # exclude via broadcast_from, so the fanout reaches the very device that
    # made the change. Carrying the caller's X-Device-Id lets that device
    # drop its own echo (the 2026-07-08 replace-remote wipe applied its own
    # delete fanout and trashed the local vault).
    payload =
      case Keyword.get(opts, :origin_device_id) do
        device_id when is_binary(device_id) -> Map.put(payload, "device_id", device_id)
        _ -> payload
      end

    _ = Broadcast.emit("sync:#{user_id}:#{vault_id}", "note_changed", payload)

    :ok
  end

  # Phase B.1 dual-write — computes HMAC + envelope-encrypts each filterable field.
  # Returns the original attrs map merged with phase_b_* fields.
  # Callers MUST call ensure_user_dek/1 before invoking this helper.
  # If get_dek still fails after ensure, that is a real bug — raises rather
  # than silently skipping to enforce the "Phase B is mandatory" contract.
  # T3.6 — note_id is required to construct the AAD bind string for path /
  # folder / tags ciphertext.
  #
  # `stored` (the row being rewritten, or nil for a new row): when it already
  # stores this path, AAD-bound (`stored_path?/3`), the path, folder and name
  # columns are not rebuilt at all: no encrypt, no derived HMAC, no column in
  # the write. Re-encrypting them only swapped nonces, and `path_nonce`,
  # `link_keys_stamp` and `name_stamp` sit in index keys and predicates, so no
  # content write (every CRDT checkpoint) could be a HOT update. A rename, a
  # legacy (pre-AAD) row or a filter-key change rebuilds them.
  defp inject_phase_b_fields(
         attrs,
         user,
         note_id,
         path,
         folder,
         tags,
         stored \\ nil,
         row \\ :live
       ) do
    Map.merge(attrs, Map.new(phase_b_keyword_for(user, note_id, path, folder, tags, stored, row)))
  end

  # OKF fields AND parse_status from ONE parse of the persisted content. Both
  # read the same frontmatter block; YamlElixir is ~1.5 ms per 10-key block,
  # so parsing it twice per write was a measurable share of a REST write (#1877).
  defp inject_frontmatter_fields(attrs, user, note_id, content) do
    {block, _body} = Frontmatter.split(content)
    parsed = block && Frontmatter.parse(block)

    attrs
    |> put_okf_fields(user, note_id, OkfFields.from_parse(parsed))
    |> put_fm_dates(parsed)
    |> put_parse_status(block, parsed)
  end

  # The v5 frontmatter dates (`FlatFields.dates/1`, the payload's parser,
  # not the OKF one above), on every save: `Note.changeset/2` derives the
  # stored effective dates from them. This write is already non-HOT, so they
  # cost no extra row version.
  defp put_fm_dates(attrs, parsed) do
    %{fm_updated: up, fm_created: cr} = parsed |> OkfFields.values() |> FlatFields.dates()
    Map.merge(attrs, %{fm_updated: up, fm_created_s: cr})
  end

  # OKF v0.1 fields. Sets ALL columns on every write: nil when the key is
  # absent, so removing frontmatter clears previously stored values.
  defp put_okf_fields(attrs, user, note_id, okf) do
    dek = Crypto.dek!(user)
    filter_key = Crypto.filter_key!(user)

    type_hmac =
      case okf.type do
        nil -> nil
        t -> Crypto.hmac_field(filter_key, OkfFields.normalize_type(t))
      end

    attrs
    |> Map.merge(okf_envelope(dek, note_id, :type, okf.type))
    |> Map.merge(okf_envelope(dek, note_id, :description, okf.description))
    |> Map.merge(okf_envelope(dek, note_id, :resource, okf.resource))
    |> Map.merge(%{
      type_hmac: type_hmac,
      fm_timestamp: okf.fm_timestamp,
      fm_created: okf.fm_created
    })
  end

  defp okf_envelope(_dek, _note_id, field, nil) do
    {ciphertext_key, nonce_key} = okf_envelope_keys(field)
    %{ciphertext_key => nil, nonce_key => nil}
  end

  defp okf_envelope(dek, note_id, field, value) do
    {ct, nonce} = Envelope.encrypt(value, dek, Crypto.aad_for_row(:notes, field, note_id))
    {ciphertext_key, nonce_key} = okf_envelope_keys(field)
    %{ciphertext_key => ct, nonce_key => nonce}
  end

  # Explicit mapping instead of interpolated atoms (`:"#{field}_ciphertext"`)
  # so we never call binary_to_atom/2 at runtime; field is always one of the
  # three OKF fields below, so the atoms are already known at compile time.
  defp okf_envelope_keys(:type), do: {:type_ciphertext, :type_nonce}
  defp okf_envelope_keys(:description), do: {:description_ciphertext, :description_nonce}
  defp okf_envelope_keys(:resource), do: {:resource_ciphertext, :resource_nonce}

  @doc false
  # Public delegate so `CrdtCheckpoint` can reuse the single source of truth
  # for HMAC + envelope computation without duplicating the phase-B logic.
  # The `defp` counterpart cannot be called across module boundaries; this
  # thin wrapper exposes it without promoting it to an official public API.
  def inject_phase_b_fields_pub(attrs, user, note_id, path, folder, tags, stored \\ nil) do
    inject_phase_b_fields(attrs, user, note_id, path, folder, tags, stored)
  end

  # Equal path hmacs under the current filter key mean equal plaintext (the
  # folder is the path's, so it is equal too; never the folder hash, which a
  # note may not carry, R9).
  defp stored_path?(nil, _filter_key, _path), do: false

  # A keyless row (release N) keeps its location when its current name is
  # `path`'s and the shown path it carries, if any, is `path`: nothing to
  # rebuild, as for a stored path. Callers pass the row they found AT `path`
  # (the upsert's lookup, a checkpoint's own note), so its folder is
  # `path`'s; the shown-path check guards any that is not.
  defp stored_path?(%Note{path_ciphertext: nil, path_hmac: nil} = stored, filter_key, path),
    do:
      stored.dek_version == Crypto.row_version_aad_bound() and stored.path in [nil, path] and
        is_binary(stored.folder_ciphertext) and is_binary(stored.folder_ref_id) and
        NameKeys.current?(stored.name_stamp, nil, stored.name_nonce) and
        stored.name_hmac == Name.hmac(filter_key, Name.of_path(path))

  defp stored_path?(%Note{} = stored, filter_key, path),
    do:
      stored.dek_version == Crypto.row_version_aad_bound() and
        is_binary(stored.path_ciphertext) and is_binary(stored.folder_ciphertext) and
        stored.path_hmac == Crypto.hmac_field(filter_key, path)

  @doc false
  # Public delegate so `CrdtCheckpoint` re-runs frontmatter derivation (OKF
  # v0.1 fields AND parse_status/parse_reason, from one parse) on every
  # changed-text checkpoint, the same way it re-runs Phase B. A frontmatter
  # edit made in the live editor must refresh type_hmac/fm_timestamp AND clear
  # a stale 'degraded' status. The `defp` counterpart cannot be called across
  # module boundaries; this thin wrapper exposes it without promoting it to an
  # official public API.
  def inject_frontmatter_fields_pub(attrs, user, note_id, content) do
    inject_frontmatter_fields(attrs, user, note_id, content)
  end

  # Frontmatter-resilience (Task 5): stamp parse_status/parse_reason from the
  # note's ACTUAL persisted content (the CRDT-merged text, same input the OKF
  # fields use at every call site), not the raw incoming push. A clean
  # re-write of a previously degraded note must reset both fields: every call
  # site re-derives from scratch rather than patching prior state, so a fix
  # silently self-heals on the next ingest. `block`/`parsed` come from
  # inject_frontmatter_fields/4 (nil block = no frontmatter).
  defp put_parse_status(attrs, nil, _parsed),
    do: Map.merge(attrs, %{parse_status: "ok", parse_reason: nil})

  defp put_parse_status(attrs, block, parsed) do
    case parsed do
      {:ok, _order, _values, []} ->
        Map.merge(attrs, %{parse_status: "ok", parse_reason: nil})

      {:ok, _order, _values, degraded} ->
        Map.merge(attrs, %{
          parse_status: "degraded",
          parse_reason: Frontmatter.reason_for(degraded)
        })

      :error ->
        Map.merge(attrs, %{
          parse_status: "degraded",
          parse_reason: Frontmatter.invalid_yaml_reason(block)
        })
    end
  end

  # Returns a keyword list of Phase B field updates suitable for splicing into
  # `Repo.update_all(set: [...])` or `Repo.insert_all` rows. Single source of
  # truth for HMAC + envelope computation across upsert and rename paths.
  # Caller MUST have ensured the user has a DEK.
  #
  # Phase B.3: tags are always envelope-encrypted into tags_ciphertext +
  # tags_nonce regardless of vault.encrypted. Before B.3 the plaintext `tags`
  # column was the system of record for unencrypted vaults; that column is
  # now gone, so this helper is the only place tags get persisted.
  defp phase_b_keyword_for(user, note_id, path, folder, tags, stored, row) when is_list(tags) do
    dek = Crypto.dek!(user)
    filter_key = Crypto.filter_key!(user)
    tags_aad = Crypto.aad_for_row(:notes, :tags, note_id)

    {tags_ct, tags_n} =
      Envelope.encrypt(:erlang.term_to_binary(tags), dek, tags_aad)

    path_cols =
      if stored_path?(stored, filter_key, path),
        do: [],
        else:
          phase_b_path_folder_for(
            user,
            RowFormat.fresh(note_id),
            path,
            folder,
            row
          )

    path_cols ++
      [
        tags_ciphertext: tags_ct,
        tags_nonce: tags_n,
        tags_hmac: Enum.map(tags, &Crypto.hmac_field(filter_key, &1)),
        dek_version: Crypto.row_version_aad_bound()
      ]
  end

  # A folder marker's rewritten folder envelope, in the row's own format, with
  # its `folder_hmac`. No content, title, path or tags: markers have none.
  defp marker_row(user, %RowFormat{} = format, folder) do
    dek = Crypto.dek!(user)
    filter_key = Crypto.filter_key!(user)
    {ct, nonce} = Envelope.encrypt(folder, dek, RowFormat.aad(format, :notes, :folder))

    {format.id,
     [
       folder_ciphertext: ct,
       folder_nonce: nonce,
       folder_hmac: Crypto.hmac_field(filter_key, folder)
     ]}
  end

  # The rows a folder rename read as legacy, locked in one id-ordered
  # statement (the order `AadRebind` takes) and sealed by what they are now:
  # `%{marker: rows, v2: rows, v1: rows}`. A note still legacy is sealed whole,
  # from text read under that lock, so an edit made since the scan stays.
  defp seal_legacy_rows(user, legacy) do
    formats = RowFormat.lock(Note, Enum.map(legacy, &elem(&1, 0)))

    {markers, notes} = Enum.split_with(legacy, fn {n, _path, _folder} -> n.kind == "folder" end)

    {bound, unbound} =
      Enum.split_with(notes, fn {n, _, _} -> Crypto.aad_bound?(formats[n.id].dek_version) end)

    current = current_rows(Enum.map(unbound, fn {n, _, _} -> n.id end))

    %{
      marker: Enum.map(markers, fn {n, _, folder} -> marker_row(user, formats[n.id], folder) end),
      v2:
        Enum.map(bound, fn {n, path, folder} ->
          {n.id, phase_b_path_folder_for(user, formats[n.id], path, folder)}
        end),
      v1:
        for {n, path, folder} <- unbound, row = current[n.id] do
          content = stored_body!(row, user)
          tags = legacy_tags!(row, user)
          title = Helpers.extract_title(content, path)

          {n.id, full_aad_bound_kw(user, n.id, content, title, path, folder, tags || [])}
        end
    }
  end

  defp legacy_tags!(row, user) do
    case Crypto.maybe_decrypt_note_meta(row, user) do
      {:ok, %{tags: tags}} -> tags
      {:error, reason} -> Unreadable.raise_undecryptable!(row, user, reason)
    end
  end

  defp current_rows([]), do: %{}

  defp current_rows(ids) do
    from(n in Note, where: n.id in ^ids)
    |> NoteBody.select_note(note_fields_without_crdt())
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  # `RowFormat.lock/2` for rows a delete read earlier. A row upgraded since is
  # given its current envelopes too, so the struct is never part one format and
  # part the other (a later decrypt of it would fail). Its body is dropped: a
  # delete reads none.
  defp lock_delete_rows(rows) do
    formats = RowFormat.lock(Note, rows)
    changed = for r <- rows, formats[r.id].dek_version != r.dek_version, do: r.id

    now =
      if changed == [] do
        %{}
      else
        from(n in Note, where: n.id in ^changed, select: {n.id, map(n, ^@envelope_fields)})
        |> Repo.all()
        |> Map.new()
      end

    rows =
      Enum.map(rows, fn row ->
        case now[row.id] do
          nil -> row
          cols -> Map.merge(row, Map.merge(cols, %{content_ciphertext: nil, content_nonce: nil}))
        end
      end)

    {rows, formats}
  end

  # T3.6 — full re-encrypt of every encrypted column on a note, with row-id
  # bound AAD on each. Returns a keyword list suitable for Repo.update_all
  # `set: ...` or struct! splicing. Stamps `dek_version=2` so the read path
  # picks up AAD-bound semantics for the whole row in one atomic update.
  # `row`: `:live`, or `:keyed` (always stores its path, `path_kw/5`).
  defp full_aad_bound_kw(user, note_id, content, title, path, folder, tags, row \\ :live) do
    dek = Crypto.dek!(user)
    filter_key = Crypto.filter_key!(user)

    {content_ct, content_n} =
      Envelope.encrypt(
        content,
        dek,
        Crypto.aad_for_row(:notes, :content, note_id)
      )

    {title_ct, title_n} =
      Envelope.encrypt(
        title,
        dek,
        Crypto.aad_for_row(:notes, :title, note_id)
      )

    {folder_ct, folder_n} =
      Envelope.encrypt(
        folder,
        dek,
        Crypto.aad_for_row(:notes, :folder, note_id)
      )

    {tags_ct, tags_n} =
      Envelope.encrypt(
        :erlang.term_to_binary(tags || []),
        dek,
        Crypto.aad_for_row(:notes, :tags, note_id)
      )

    [
      content_ciphertext: content_ct,
      content_nonce: content_n,
      title_ciphertext: title_ct,
      title_nonce: title_n
    ] ++
      path_kw(dek, filter_key, note_id, path, row) ++
      [
        folder_ciphertext: folder_ct,
        folder_nonce: folder_n,
        # A note carries no folder hash (release Q2): nothing at or above the
        # rollback floor reads one; its folder is its `folder_ref_id`. A
        # marker keeps its hash (`marker_row/3`).
        folder_hmac: nil,
        tags_ciphertext: tags_ct,
        tags_nonce: tags_n,
        tags_hmac: Enum.map(tags || [], &Crypto.hmac_field(filter_key, &1)),
        dek_version: Crypto.row_version_aad_bound()
      ]
  end

  # Same as phase_b_keyword_for/5 but only re-keys path + folder. Used by
  # rename paths that don't change tags — preserves the existing tags_hmac /
  # tags_ciphertext on the row.
  # `row`: `:live`, or `:keyed` (always stores its path, `path_kw/5`).
  # `format`: how the row being rewritten is sealed (`RowFormat`). Its other
  # envelopes are not rewritten, so these keep it.
  defp phase_b_path_folder_for(user, %RowFormat{} = format, path, folder, row \\ :live) do
    dek = Crypto.dek!(user)
    filter_key = Crypto.filter_key!(user)
    folder_aad = RowFormat.aad(format, :notes, :folder)
    {folder_ct, folder_n} = Envelope.encrypt(folder, dek, folder_aad)

    path_kw(dek, filter_key, format.id, path, row, RowFormat.aad(format, :notes, :path)) ++
      [
        folder_ciphertext: folder_ct,
        folder_nonce: folder_n,
        folder_hmac: nil
      ]
  end

  # Every column a note's path derives, from one encryption of it: the path
  # envelope and hashes, the link resolution keys, and the row's own name
  # (`Name.keys/6`, O(1) folder rename plan S2). The one place a note path is
  # written: both builders above call it, so every note writer stamps the name
  # from the same nonce as the path.
  #
  # Release N (`PathWrites.stop?/0`): a LIVE row stores no path. Every path
  # column is written NULL (an UPDATE clears a stale one), the name stamp is
  # anchored on the name's own nonce, and the folder reference the writer
  # puts beside it plus the name are the address. `:keyed` always stores the
  # path: a tombstone (the shape CHECK needs it on a deleted note).
  # Public for the test fixtures, whose rows must have the shape the writers store.
  @doc false
  def path_kw(dek, filter_key, note_id, path, row, path_aad \\ nil) do
    if row == :live and PathWrites.stop?(),
      do: keyless_kw(dek, filter_key, note_id, path),
      else: keyed_kw(dek, filter_key, note_id, path, path_aad)
  end

  defp keyless_kw(dek, filter_key, note_id, path) do
    [
      path_ciphertext: nil,
      path_nonce: nil,
      path_hmac: nil,
      basename_hmac: Crypto.hmac_field(filter_key, Links.basename_key(path)),
      link_keys_stamp: nil
    ] ++ Name.keys(:notes, dek, filter_key, note_id, path, nil)
  end

  defp keyed_kw(dek, filter_key, note_id, path, path_aad) do
    path_aad = path_aad || Crypto.aad_for_row(:notes, :path, note_id)
    {path_ct, path_n} = Envelope.encrypt(path, dek, path_aad)

    [
      path_ciphertext: path_ct,
      path_nonce: path_n,
      path_hmac: Crypto.hmac_field(filter_key, path),
      basename_hmac: Crypto.hmac_field(filter_key, Links.basename_key(path))
    ] ++
      Links.note_keys() ++
      Name.keys(:notes, dek, filter_key, note_id, path, path_n)
  end
end
