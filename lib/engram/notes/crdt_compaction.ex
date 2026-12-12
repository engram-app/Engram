defmodule Engram.Notes.CrdtCompaction do
  @moduledoc """
  Rebuilds a bloated note's Yjs doc as a fresh lineage, and lets a device
  still holding the old lineage bring its unsynced edits over, exactly once.

  Spec: `docs/superpowers/specs/2026-12-10-crdt-compaction-epoch.md`. Context:
  `docs/context/crdt-lineage-generation.md`. Read both before changing this:
  the checkpoint flatten this replaces (#958, removed in 0.60.1) duplicated
  text because nothing stopped the old lineage meeting the new one. Here the
  lineage generation (`Engram.Notes.CrdtGeneration`) fences every entry point.

  ## compact/3

  One tenant transaction with the note row locked `FOR UPDATE` (which also
  excludes the room's tail append, `FOR KEY SHARE`): rebuild the doc from
  its own projection under the next generation's server client id, refuse
  unless the rebuilt doc projects byte-identically, archive the old state
  (`Engram.Notes.CrdtLineageArchive`), write the new state with a fresh
  nonce and the next generation (`CrdtGeneration.next/2`: above the old one
  and clock-floored, never reissued after a restore). One statement writes the state and the
  generation, so a crash leaves either the old row or the new one. After the
  commit every room of the note is killed without a checkpoint.

  Only a settled note is compacted: markdown, no tail rows, and a stored
  `content_hash` that matches the doc. With a tail the stored body lags the
  doc, and every reader that serves the body for an empty tail would then
  serve (and rewrite) stale text.

  ## rebase/5

  A device on an older generation sends its whole local doc. Merged into the
  archived state (the same lineage, so an exact Yjs merge: every op the
  server already had dedupes) it gives the text the server would have held
  had the device synced before the compaction. If that differs from the
  archived text, the difference is three-way-merged onto the current text
  through `Engram.Notes.rmw_note/5`, the one locked read-modify-write every
  MCP and REST edit uses, and the merged state becomes the archive in the
  same transaction, so the same ops are never carried over twice.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.{Crypto, Notes, Repo}
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata

  alias Engram.Notes.{
    CrdtBloat,
    CrdtBridge,
    CrdtGeneration,
    CrdtLineageArchive,
    CrdtPersistence,
    CrdtRegistry,
    CrdtTransport,
    CrdtUpdateLog,
    Note,
    NoteBody,
    PreImageFence
  }

  require Logger

  @event [:engram, :crdt, :compaction]
  @rebase_event [:engram, :crdt, :rebase]

  # How long an archived lineage is kept for a stale device to rebase
  # against. Also the shortest interval between two compactions of one note:
  # a note with a live archive row for its current generation is skipped.
  @retention_days 90

  # Content floor below which a ratio means nothing (Trap 1 of
  # docs/context/crdt-bloat-measurement-traps.md).
  @min_ratio 3.0

  # A rebase update larger than this is refused. A device's whole doc for
  # one note; the wire caps frames well below it anyway.
  @max_rebase_bytes 16 * 1024 * 1024

  @type outcome ::
          :compacted
          | :not_found
          | :not_markdown
          | :no_state
          | :legacy_row
          | :tail_pending
          | :not_checkpointed
          | :under_threshold
          | :recently_compacted
          | :room_live
          | :projection_mismatch
          | :no_gain

  # No @spec: a constant body makes any wider spec a contract_supertype.
  @doc "Days an archived lineage is kept (`expires_at`)."
  def retention_days, do: @retention_days

  @doc "Ratio over which a note is a candidate (state bytes / content bytes)."
  @spec min_ratio() :: float()
  def min_ratio, do: @min_ratio

  @doc """
  Compact note `note_id` of `user` when it is over threshold. Returns
  `{:ok, %{generation, state_bytes_before, state_bytes_after}}`,
  `{:skip, outcome}` (nothing written), or `{:error, reason}`.

  Options: `:min_state_bytes` (default `CrdtBloat.alert_min_state_bytes/0`)
  and `:min_ratio` (default #{@min_ratio}), for tests and hand runs;
  `:generation_floor` (default `CrdtGeneration.clock_floor/0`, see
  `CrdtGeneration.next/2`), for tests.
  """
  @spec compact(map(), String.t(), keyword()) ::
          {:ok, map()} | {:skip, outcome()} | {:error, term()}
  def compact(user, note_id, opts \\ []) when is_binary(note_id) do
    result =
      if CrdtRegistry.lookup(note_id) do
        {:skip, :room_live}
      else
        # A compaction writes crdt_state under the user's CURRENT DEK, exactly
        # like a checkpoint: never mid-rotation (#1341).
        RotationGate.gated(fn ->
          case Repo.with_tenant(user.id, fn -> compact_locked(user, note_id, opts) end) do
            {:ok, result} -> result
            {:error, reason} -> {:error, reason}
          end
        end)
      end

    # After the commit: a room bound to the old generation must not live on.
    # `:global` registers a room's name before its bind reads the row, so a
    # room that read the old state is registered by now and dies here.
    if match?({:ok, _}, result), do: CrdtRegistry.terminate_rooms([note_id])

    emit(result)
    result
  rescue
    e ->
      Logger.error(
        "crdt compaction raised",
        Metadata.with_category(:error, :sync, note_id: note_id, reason: Metadata.safe_reason(e))
      )

      emit({:error, :raised})
      {:error, :raised}
  end

  defp compact_locked(user, note_id, opts) do
    with {:ok, note} <- lock_note(note_id),
         :ok <- not_legacy(note),
         :ok <- no_tail(note),
         {:ok, state} <- stored_state(note, user),
         :ok <- no_live_archive(note),
         {:ok, path} <- markdown_path(note, user),
         {:ok, old_doc} <- CrdtBridge.doc_from_state(state),
         text = CrdtBridge.project(old_doc, path),
         :ok <- over_threshold(state, text, opts),
         :ok <- checkpointed(note, user, text),
         generation = CrdtGeneration.next(note.crdt_generation, generation_floor(opts)),
         {:ok, new_state} <- rebuild(note.id, generation, text, path),
         :ok <- smaller(new_state, state) do
      write(user, note, state, new_state, generation)
    end
  end

  defp generation_floor(opts),
    do: Keyword.get_lazy(opts, :generation_floor, &CrdtGeneration.clock_floor/0)

  # The row, locked for the rest of the transaction, body fields included.
  # Two statements, as the DEK rotation does: a joined body read in the
  # locking statement would be the pre-wait version (`Notes.one_locked/1`).
  defp lock_note(note_id) do
    locked =
      from(n in Note,
        where: n.id == ^note_id and n.kind == "note" and is_nil(n.deleted_at),
        select: struct(n, ^(Note.__schema__(:fields) -- NoteBody.body_fields())),
        lock: "FOR UPDATE"
      )
      |> Repo.one()

    case locked do
      nil -> {:skip, :not_found}
      note -> {:ok, struct(note, Map.get(NoteBody.locked_bodies([note.id], []), note.id, %{}))}
    end
  end

  # Same rule as the checkpoint's compaction branch (`legacy_row?/1`): a row
  # whose fields are bound under the empty AAD cannot take an AAD-bound state
  # write alone.
  defp not_legacy(%Note{dek_version: v}) when is_integer(v) do
    if v >= Crypto.row_version_aad_bound(), do: :ok, else: {:skip, :legacy_row}
  end

  defp not_legacy(_note), do: {:skip, :legacy_row}

  # An existence probe, not `CrdtPersistence.tail_rows/2`: that loads every
  # row's ciphertext, and the notes picked here are the busiest ones. Any row
  # of the note counts, a foreign-vault one (#1318) included.
  defp no_tail(%Note{id: id}) do
    if Repo.exists?(from(l in CrdtUpdateLog, where: l.note_id == ^id)),
      do: {:skip, :tail_pending},
      else: :ok
  end

  defp stored_state(note, user) do
    case Crypto.decrypt_crdt_state(note, user) do
      {:ok, state} when is_binary(state) -> {:ok, state}
      {:ok, nil} -> {:skip, :no_state}
      {:error, reason} -> {:error, {:state_unreadable, reason}}
    end
  end

  # Measured on the decoded doc's own text, which `checkpointed/3` then
  # proves is the stored body.
  defp over_threshold(state, text, opts) do
    min_state = Keyword.get(opts, :min_state_bytes, CrdtBloat.alert_min_state_bytes())
    min_ratio = Keyword.get(opts, :min_ratio, @min_ratio)
    content_bytes = byte_size(text)
    state_bytes = byte_size(state)

    if state_bytes >= min_state and content_bytes >= CrdtBloat.min_content_bytes() and
         state_bytes > min_ratio * content_bytes,
       do: :ok,
       else: {:skip, :under_threshold}
  end

  # One generation is archived at a time per note: a second compaction waits
  # until the first one's archive has expired, so a device behind by one
  # generation can always rebase.
  # One live archive per note: a note compacted within the retention window
  # is not compacted again, so there is never more than one older lineage a
  # device can still be on.
  defp no_live_archive(%Note{id: id}) do
    now = DateTime.utc_now()

    live? =
      Repo.exists?(from(a in CrdtLineageArchive, where: a.note_id == ^id and a.expires_at > ^now))

    if live?, do: {:skip, :recently_compacted}, else: :ok
  end

  defp markdown_path(note, user) do
    case CrdtPersistence.doc_path(note, user) do
      path when is_binary(path) ->
        if CrdtBridge.markdown_path?(path), do: {:ok, path}, else: {:skip, :not_markdown}

      :unknown ->
        {:skip, :not_markdown}
    end
  end

  # The stored body is the doc's projection. Otherwise a checkpoint is still
  # owed, and the readers that serve the stored body for an empty tail would
  # serve stale text against the rebuilt doc.
  defp checkpointed(%Note{content_hash: hash}, user, text) do
    case Crypto.dek_content_hash_key(user) do
      {:ok, key} ->
        if Crypto.hmac_content_hash(key, text) == hash, do: :ok, else: {:skip, :not_checkpointed}

      {:error, reason} ->
        {:error, {:content_key, reason}}
    end
  end

  # The fresh lineage: the text ingested through the one ingest every write
  # uses, minted under the new generation's server id. Refused unless it
  # projects back byte-identically (frontmatter the codec re-renders, CRs).
  defp rebuild(note_id, generation, text, path) do
    doc = CrdtBridge.server_doc({note_id, generation})

    with {:ok, %{state: state}} <-
           CrdtBridge.merge_plaintext_into_doc(doc, text, CrdtBridge.merge_opts(path)) do
      if CrdtBridge.project(doc, path) == text,
        do: {:ok, state},
        else: {:skip, :projection_mismatch}
    end
  end

  defp smaller(new_state, state),
    do: if(byte_size(new_state) < byte_size(state), do: :ok, else: {:skip, :no_gain})

  defp write(user, note, old_state, new_state, generation) do
    with {:ok, {archive_ct, archive_nonce}} <- Crypto.encrypt_crdt_state(old_state, user, note.id),
         {:ok, {ct, nonce}} <- Crypto.encrypt_crdt_state(new_state, user, note.id) do
      now = DateTime.utc_now()

      {1, _} =
        Repo.insert_all(CrdtLineageArchive, [
          %{
            note_id: note.id,
            generation: note.crdt_generation,
            user_id: note.user_id,
            vault_id: note.vault_id,
            state_ciphertext: archive_ct,
            state_nonce: archive_nonce,
            inserted_at: now,
            expires_at: DateTime.add(now, @retention_days * 86_400, :second)
          }
        ])

      interleave_hook(:compaction_before_state_write)

      # ONE statement moves the state's nonce and the generation together. A
      # fresh nonce makes every writer that read the old state miss its
      # `PreImageFence` and retry on the new one.
      fenced =
        from(n in PreImageFence.query(note.id, note),
          where: is_nil(n.deleted_at) and n.crdt_generation == ^note.crdt_generation
        )

      case Repo.update_all(fenced,
             set: [
               crdt_state_nonce: nonce,
               crdt_generation: generation,
               crdt_head: nil,
               dek_version: Crypto.row_version_aad_bound()
             ]
           ) do
        {1, _} ->
          _ =
            NoteBody.put!(
              {note.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce, crdt_head: nil}
            )

          interleave_hook(:compaction_after_state_write)

          {:ok,
           %{
             generation: generation,
             state_bytes_before: byte_size(old_state),
             state_bytes_after: byte_size(new_state)
           }}

        {0, _} ->
          # Cannot happen under the row lock unless the row drifted
          # (`PreImageFence`). Undo the archive insert with it.
          Repo.rollback({:skip, :fence_missed})
      end
    end
  end

  @doc """
  Rebase a device's doc of an older generation onto note `note_id`.

  `client_gen` is the generation the device's doc is; `update` its whole
  local state (a v1 update). Returns `{:ok, %{generation, outcome}}` where
  outcome is `:unchanged` (every local op was already folded in) or
  `:rebased` (its unsynced edits were written onto the current text).
  `{:error, {:lineage_expired, current}}` when no archive of `client_gen` is
  left: the device keeps its text as a conflict copy and adopts.
  `{:error, {:lineage_current, current}}` when the device is not behind.

  ## Exactly once

  One tenant transaction, with the archive row locked `FOR UPDATE`: merge
  the device's doc into the archived state (same lineage, so Yjs dedups
  every op the server already had), write the difference through
  `Notes.rmw_note/5`, and store the merged state back as the archive. The
  archive is therefore "every op of this lineage already carried over": a
  retry, or a second device holding the same ops, merges to the archive's
  own text and is `:unchanged`. Text write and archive write commit
  together, so a crash leaves neither.
  """
  @spec rebase(map(), map(), String.t(), non_neg_integer(), binary(), keyword()) ::
          {:ok, %{generation: non_neg_integer(), outcome: :unchanged | :rebased}}
          | {:error, term()}
  def rebase(user, vault, note_id, client_gen, update, opts \\ [])
      when is_binary(note_id) and is_integer(client_gen) and is_binary(update) do
    result =
      with :ok <- update_size(update),
           {:ok, note} <- Notes.get_note_row_by_id(user, vault, note_id),
           :ok <- behind(client_gen, note.crdt_generation),
           true <- CrdtBridge.markdown_path?(note.path) || {:error, :not_markdown} do
        interleave_hook(:rebase_before_write)

        # Writes the archive under the user's current DEK: never mid-rotation.
        RotationGate.gated(fn ->
          case Repo.with_tenant(user.id, fn ->
                 rebase_locked(user, vault, note, client_gen, update, opts)
               end) do
            {:ok, result} -> result
            {:error, reason} -> {:error, reason}
          end
        end)
      end

    :telemetry.execute(@rebase_event, %{count: 1}, %{outcome: rebase_outcome(result)})
    result
  rescue
    Engram.Crypto.RotationInProgressError ->
      :telemetry.execute(@rebase_event, %{count: 1}, %{outcome: :busy})
      {:error, :busy}
  end

  defp update_size(update),
    do: if(byte_size(update) <= @max_rebase_bytes, do: :ok, else: {:error, :frame_too_large})

  defp behind(client, current) when client < current, do: :ok
  defp behind(_client, current), do: {:error, {:lineage_current, current}}

  defp rebase_locked(user, vault, note, client_gen, update, opts) do
    current = note.crdt_generation

    with :ok <- of_lineage(update, note.id, client_gen, current),
         {:ok, archive} <- lock_archive(note.id, client_gen, current),
         {:ok, prior} <- open_archive(archive, user, current),
         {:ok, doc, base, ours} <- merge_into_archive(prior, update, note.path) do
      if ours == base do
        {:ok, %{generation: current, outcome: :unchanged}}
      else
        with {:ok, written} <- write_rebase(user, vault, note, base, ours, opts),
             :ok <- store_archive(archive, user, doc) do
          {:ok, written}
        else
          # Undo the text write with it: the archive must name exactly what
          # was carried over.
          {:error, reason} -> Repo.rollback(reason)
        end
      end
    end
  end

  # A doc that holds ops of the CURRENT generation's server client id is not
  # of `client_gen` at all: a device that lost its generation record while
  # keeping its adopted doc. Merged into the archive it would double the
  # text, so it is answered `lineage_current` (adopt the current generation,
  # write nothing). Every rebuilt lineage starts with exactly that one client
  # id. Only `current` is checked, never a range: generations are sparse
  # (`CrdtGeneration.next/2`), and while `client_gen`'s archive lives no
  # other compaction can have run (`no_live_archive/1`), so `current` is the
  # only newer lineage there is.
  defp of_lineage(update, note_id, client_gen, current) do
    with true <-
           CrdtTransport.safe_wire_frame?(sync_update_frame(update)) || {:error, :bad_update},
         {:ok, doc} <- CrdtBridge.doc_from_state(update) do
      newer? = current > client_gen and CrdtBridge.server_clock(doc, {note_id, current}) > 0

      if newer?, do: {:error, {:lineage_current, current}}, else: :ok
    else
      _ -> {:error, :bad_update}
    end
  end

  defp lock_archive(note_id, client_gen, current) do
    now = DateTime.utc_now()

    locked =
      from(a in CrdtLineageArchive,
        where: a.note_id == ^note_id and a.generation == ^client_gen and a.expires_at > ^now,
        lock: "FOR UPDATE"
      )
      |> Repo.one()

    if locked, do: {:ok, locked}, else: {:error, {:lineage_expired, current}}
  end

  # Encrypted like the note's own state (note-id AAD): decrypt through the
  # same path.
  defp open_archive(%CrdtLineageArchive{} = a, user, current) do
    case Crypto.decrypt_crdt_state(sealed(a), user) do
      {:ok, state} when is_binary(state) -> {:ok, state}
      _ -> {:error, {:lineage_expired, current}}
    end
  end

  defp sealed(%CrdtLineageArchive{} = a) do
    %Note{
      id: a.note_id,
      crdt_state_ciphertext: a.state_ciphertext,
      crdt_state_nonce: a.state_nonce,
      dek_version: Crypto.row_version_aad_bound()
    }
  end

  defp store_archive(%CrdtLineageArchive{} = a, user, doc) do
    with {:ok, state} <- Yex.encode_state_as_update(doc),
         {:ok, {ct, nonce}} <- Crypto.encrypt_crdt_state(state, user, a.note_id) do
      {1, _} =
        Repo.update_all(
          from(x in CrdtLineageArchive,
            where: x.note_id == ^a.note_id and x.generation == ^a.generation
          ),
          set: [state_ciphertext: ct, state_nonce: nonce]
        )

      :ok
    end
  end

  # The archived text (`base`: every op of this lineage already carried
  # over), and the text once the device's doc is merged in (`ours`), with the
  # merged doc. The update is bounds-checked like any wire update before the
  # NIF decodes it.
  defp merge_into_archive(prior, update, path) do
    with true <-
           CrdtTransport.safe_wire_frame?(sync_update_frame(update)) || {:error, :bad_update},
         {:ok, doc} <- CrdtBridge.doc_from_state(prior) do
      base = CrdtBridge.project(doc, path)

      case Yex.apply_update(doc, update) do
        :ok -> {:ok, doc, base, CrdtBridge.project(doc, path)}
        {:error, _} -> {:error, :bad_update}
      end
    end
  end

  defp sync_update_frame(update), do: <<0, 2>> <> leb128(byte_size(update)) <> update

  defp leb128(n) when n < 0x80, do: <<n>>

  defp leb128(n),
    do: <<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>> <> leb128(Bitwise.bsr(n, 7))

  # The device's edits, three-way-merged onto whatever the note holds now,
  # through the one locked read-modify-write, inside the rebase transaction
  # (its side effects run after the commit, `Repo.after_commit/1`).
  #
  # The write finds the note by the path read before this transaction. A
  # rename since, with another note created at that path, would land this
  # note's edits on that other note: the written row must be this note, or
  # the whole rebase rolls back and the device retries on a fresh read.
  defp write_rebase(user, vault, %Note{id: id} = note, base, ours, opts) do
    rebuild = fn current -> three_way(base, ours, current, note.path) end
    write_opts = [actor: "sync"] ++ Keyword.take(opts, [:surface, :broadcast_from])

    case Notes.rmw_note(user, vault, note.path, rebuild, write_opts) do
      {{:ok, %Note{id: ^id} = written}, _meta} ->
        {:ok, %{generation: written.crdt_generation, outcome: :rebased}}

      {{:ok, {:unchanged, %{id: ^id}}}, _meta} ->
        {:ok, %{generation: note.crdt_generation, outcome: :unchanged}}

      {{:ok, _another_note}, _meta} ->
        {:error, :note_moved}

      {{:error, reason}, _meta} ->
        {:error, reason}

      {{:error, reason, _note}, _meta} ->
        {:error, reason}
    end
  end

  @doc """
  The three-way merge of text `ours` and text `theirs` over their common
  ancestor `base`, with the server's existing Yjs three-way
  (`CrdtBridge.merge_plaintext_relative_to_snapshot/4`): both sides are
  diffed onto a doc holding `base` and Yjs merges them as concurrent edits.
  Nothing either side wrote is dropped; an edit made on both sides at one
  spot keeps both.
  """
  @spec three_way(String.t(), String.t(), String.t(), String.t()) :: String.t() | {:error, term()}
  def three_way(base, ours, theirs, path) do
    opts = CrdtBridge.merge_opts(path)

    with {:ok, %{state: base_state}} <- CrdtBridge.merge_plaintext(nil, base, opts),
         {:ok, theirs_doc} <- CrdtBridge.doc_from_state(base_state),
         {:ok, _} <- CrdtBridge.merge_plaintext_into_doc(theirs_doc, theirs, opts),
         {:ok, snapshot} <- CrdtBridge.doc_from_state(base_state),
         {:ok, %{text: merged}} <-
           CrdtBridge.merge_plaintext_relative_to_snapshot(snapshot, theirs_doc, ours, opts) do
      merged
    end
  end

  @doc """
  Delete the archived lineages past `expires_at`. Cross-tenant: run from the
  maintenance job only.
  """
  @spec purge_expired(DateTime.t()) :: non_neg_integer()
  def purge_expired(now \\ DateTime.utc_now()) do
    {count, _} =
      Repo.cross_tenant(fn ->
        Repo.maintenance().delete_all(from(a in CrdtLineageArchive, where: a.expires_at <= ^now))
      end)

    count
  end

  defp emit({:ok, %{state_bytes_before: before, state_bytes_after: after_bytes}}) do
    :telemetry.execute(
      @event,
      %{count: 1, state_bytes_before: before, state_bytes_after: after_bytes},
      %{outcome: :compacted}
    )
  end

  defp emit({:skip, outcome}), do: :telemetry.execute(@event, %{count: 1}, %{outcome: outcome})
  defp emit({:error, _}), do: :telemetry.execute(@event, %{count: 1}, %{outcome: :error})

  defp rebase_outcome({:ok, %{outcome: outcome}}), do: outcome
  defp rebase_outcome({:error, {reason, _gen}}) when is_atom(reason), do: reason
  defp rebase_outcome({:error, reason}) when is_atom(reason), do: reason
  defp rebase_outcome(_), do: :error

  defp interleave_hook(point), do: Engram.InterleaveHook.run(point)

  @doc false
  # The generation a fresh read of `note_id` holds, for callers without a row.
  @spec current(map(), String.t()) :: {:ok, CrdtGeneration.t()} | {:error, :not_found}
  def current(user, note_id) do
    Repo.with_tenant!(user.id, fn ->
      case Repo.one(
             from(n in Note,
               where: n.id == ^note_id and n.kind == "note" and is_nil(n.deleted_at),
               select: n.crdt_generation
             )
           ) do
        nil -> {:error, :not_found}
        gen -> {:ok, gen}
      end
    end)
  end
end
