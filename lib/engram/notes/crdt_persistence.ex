defmodule Engram.Notes.CrdtPersistence do
  @moduledoc """
  `Yex.Sync.SharedDoc.PersistenceBehaviour` impl, posture C.

  * `bind/3`  — on room start, decrypt the note's `crdt_state` snapshot and
    apply it, then replay the encrypted tail-log. The room's doc is then the
    authoritative merge of snapshot + all updates since.
  * `update_v1/4` — append each incoming update to the encrypted tail-log
    (cheap, frequent). The full snapshot is rewritten on debounced checkpoints
    (`Engram.Notes.CrdtCheckpoint`), NOT here — keeps the hot path O(append).
  * `unbind/3` — on graceful room exit (last observer disconnect with
    `auto_exit: true`), run a full synchronous checkpoint: materializes
    content/content_hash/seq into the notes row and enqueues a debounced
    embed. When text is unchanged the checkpoint degrades to a
    snapshot-compaction write with no version/seq churn.
  """
  @behaviour Yex.Sync.SharedDoc.PersistenceBehaviour

  # INVARIANT (load-bearing since tail reads became vault-scoped): the vault_id
  # threaded through this module's state MUST equal the vault_id on the note's
  # own row.
  #
  # `update_v1/4` stamps every tail row with the state's vault_id, and every
  # read filters on it, so the two are self-consistent. The risk is a room
  # started under the WRONG vault: before scoping, reads were vault-agnostic and
  # such a mismatch was harmless; now it silently truncates the note's history
  # to whatever that room wrote.
  #
  # Nothing enforces this at runtime — the room's vault comes from
  # `CrdtRegistry.ensure_started/4`, which the channel calls with the socket's
  # vault after `resolve_note_id/3` has already proven the note belongs to it.
  # `tail_rows/2` logs when a note has rows that are ALL foreign, which is the
  # observable symptom if that ever stops holding.

  import Ecto.Query
  alias Engram.{Accounts, Crypto, Native, Repo}
  alias Engram.Crypto.{HMAC, RotationGate, RotationInProgressError}
  alias Engram.Logger.Metadata

  alias Engram.Notes.{
    CanvasHeal,
    CheckpointGate,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtCheckpointTimer,
    CrdtGeneration,
    CrdtRegistry,
    CrdtRoom,
    CrdtText,
    CrdtTransport,
    CrdtUpdateLog,
    Enqueue,
    Location,
    Note,
    NoteBody
  }

  alias Engram.Workers.CheckpointNote

  require Logger

  # `bind/3`'s return value becomes the `persistence_state` threaded to every
  # subsequent `update_v1/4` and `unbind/3` call. We resolve the user ONCE here
  # and cache it in the state so the per-update hot path does NOT do an
  # `Accounts.get_user!` DB round-trip on every keystroke.
  # What bind reads: ownership, the snapshot (and its AAD inputs) and the
  # stored content hash `projects?/3` compares. Never the content body.
  # The location (`Location.select_fields/1`: the stored path, else the
  # folder row and name of a keyless note) says whether this is a markdown
  # doc for the room-open heal below.
  @bind_fields Location.select_fields([
                 :content_hash,
                 :crdt_state_ciphertext,
                 :crdt_state_nonce,
                 :crdt_generation
               ])

  @impl true
  def bind(%{user_id: user_id, vault_id: vault_id, note_id: note_id} = state, _doc_name, doc) do
    # bind/3 runs INSIDE the room (SharedDoc.init): trap exits (so a deploy's
    # :shutdown checkpoints through unbind) and label the room.
    :ok = CrdtRoom.enter(:note)

    # Cached (Engram.Cache, evicted on any users UPDATE, so a DEK rotation is
    # seen). A missing user must not get a room: raise, like get_user!/1 did.
    user = Accounts.get_user(user_id) || raise "CrdtPersistence.bind/3: user #{user_id} not found"

    {:ok, presence} =
      Repo.with_tenant(user_id, fn ->
        # NO lock here, deliberately (#1409). bind/3 runs INLINE inside the one
        # DynamicSupervisor process per node (start_child is a synchronous call
        # whose handle_call runs the child's init), so anything that blocks here
        # stalls EVERY other room start on this node. A detached genesis seed
        # racing this read is instead resolved by the seed itself: it commits,
        # then terminates whatever room appeared in its window
        # (`EngramWeb.CrdtChannel.evict_racing_room/1`), so the replacement room
        # binds against the committed row.
        #
        # This read is also the existence check (it replaced a separate
        # `Notes.note_in_vault?/3` transaction on the room-free path): a note
        # outside this user's vault, or deleted, gets no room. See below.
        case NoteBody.get(note_id, @bind_fields) do
          %Note{user_id: ^user_id, vault_id: ^vault_id, deleted_at: nil} = note ->
            # Hydrate the snapshot when present. Absent one, the doc stays
            # empty: nothing here re-seeds it from `notes.content` (see the
            # NOTE below). CrdtCheckpoint guards against that empty doc being
            # materialized back over the body.
            case Crypto.open_crdt_state!(note, user) do
              {:ok, snapshot} when is_binary(snapshot) ->
                case apply_loaded(doc, snapshot) do
                  :ok ->
                    :ok

                  # FAIL LOUD, same policy as a decrypt failure below: a
                  # snapshot we cannot load must not become an empty doc
                  # that a later checkpoint writes back over the body.
                  error ->
                    Logger.error(
                      "crdt bind refused: crdt_state snapshot does not apply for note #{note_id}",
                      Metadata.with_category(:error, :sync,
                        note_id: note_id,
                        reason: Metadata.safe_reason(error)
                      )
                    )

                    raise "CrdtPersistence.bind/3: crdt_state snapshot does not apply for note #{note_id} — refusing to bind an empty doc over existing state"
                end

              # No snapshot yet (`crdt_state_ciphertext` is nil): legitimate for
              # a note that has never been checkpointed. The doc stays empty and
              # `replay_tail/3` below fills it from the log.
              {:ok, nil} ->
                :ok

              # FAIL LOUD. This used to fall into the clause above via a
              # catch-all `_`, which is the opposite policy from
              # `Notes.maybe_merge_crdt/4` — that one refuses on the same signal
              # (`throw {:crdt_decrypt, err}`). bind/3 was the fail-OPEN sibling.
              #
              # Continuing here starts a FRESH lineage for a note that already
              # has state: the tail replays onto an empty doc, the room looks
              # converged, and the next checkpoint writes that truncated doc back
              # over the real content. A *transient* decrypt failure (DEK cache
              # miss, a read mid-DEK-rotation) would become permanent data loss.
              #
              # Raising fails the room start instead. A key that did not load
              # raises its own error (`open_crdt_state!/2`), which the client is
              # told to retry (`CrdtRegistry.ensure_started/4`); a genuinely
              # corrupt snapshot is this loud, repeated failure rather than
              # silent truncation.
              {:error, reason} ->
                Logger.error(
                  "crdt bind refused: crdt_state decrypt failed for note #{note_id}",
                  Metadata.with_category(:error, :sync,
                    note_id: note_id,
                    reason: Metadata.safe_reason(reason)
                  )
                )

                raise "CrdtPersistence.bind/3: crdt_state decrypt failed for note #{note_id} (#{inspect(reason)}) — refusing to bind an empty doc over existing state"
            end

            applied = apply_tail_rows(doc, user, note_id, tail_rows(note_id, vault_id))

            # y_ex installs the doc's update monitor BEFORE bind/3 runs
            # (doc_server_worker.ex: monitor_update_v1, then module.init), so
            # every apply above queued an `{:update_v1, ...}` event for this
            # room (y_ex 0.14: in the worker's event buffer, handled right
            # after init), which update_v1/4 would re-append to the tail and fan
            # out to every device on each room start. Relay loads first and
            # observes after; y_ex gives no hook for that, so the loads run in
            # transactions tagged @load_origin and their echoes are taken out
            # here, by that tag. Nothing else carries it, so no
            # real update can be dropped (the counter this replaced could
            # swallow one if it miscounted). The normalize below is not tagged:
            # it writes new ops, which must be appended.
            drop_load_echoes()
            if in_room?(), do: Process.put(:crdt_tail_ids, applied)

            # The lineage this room's doc is, read in the same row read as
            # its state. Fixed for the room's life: a compaction kills every
            # room of the note (`CrdtCompaction`), and every frame, tail
            # append and checkpoint of this room is fenced on it
            # (`CrdtGeneration`).
            if in_room?(), do: CrdtGeneration.put_room_generation(note.crdt_generation || 0)

            # NOTE: the server no longer seeds the doc from `notes.content`
            # here. That seed made the SERVER a third writer of note content,
            # and reconciling three representations (doc / notes.content / disk)
            # is the shape of every "which copy is authoritative" bug we have
            # shipped. Non-CRDT writes (REST / MCP / web) already merge their
            # plaintext INTO the persisted CRDT state at WRITE time, roomlessly
            # — `Notes.upsert_note` -> doc_from_state -> replay_tail ->
            # merge_plaintext_* — so a bound room already holds the body and
            # `notes.content` is a DERIVED projection maintained by the
            # checkpoint materializer.

            path = doc_path(note, user)
            markdown? = path == :unknown or CrdtBridge.markdown_path?(path)
            if markdown?, do: :ok = CrdtBridge.normalize_doc(doc, log_id: note_id)
            # A canvas whose board only the stored body holds is seeded from it
            # (#3136, the one exception to the NOTE above), behind a kill switch
            # (`CanvasHeal`, default off). Any other repair is the sweep's.
            _ =
              if CrdtBridge.shape(path) == :canvas,
                do: CanvasHeal.heal_bound(user, note_id, note.content_hash, doc)

            # The room's update path heals CRs live updates insert (update_v1/4).
            if in_room?(), do: Process.put(:crdt_markdown, markdown?)

            if in_room?() do
              clean? = applied == [] and projects?(doc, path, note, user)
              Process.put(:crdt_clean, clean?)
              # Outlives the first edit, unlike `:crdt_clean`.
              Process.put(:crdt_body_checked, if(clean?, do: CrdtText.kind(path)))
            end

            :present

          _absent ->
            :absent
        end
      end)

    if in_room?() do
      # Refuse the room rather than start one bound to ids that do not own the
      # note: rooms are keyed by note id alone, so it would be found by the
      # note's real owner and append their edits under the wrong tenant. A
      # `{:shutdown, _}` exit fails the start quietly (no crash report);
      # `CrdtRegistry.ensure_started/4` answers `{:error, :not_found}`.
      if presence == :absent, do: exit({:shutdown, :note_not_found})

      # Who this room is for. A caller that finds the room already running
      # checks it (`owned_by?/2`) instead of re-reading the note.
      Process.put(:crdt_owner, {user_id, vault_id})
    end

    # Cache the resolved user in the threaded state for update_v1/4 and unbind/3.
    Map.put(state, :user, user)
  end

  # Uses the user cached by bind/3 when present (the live room path); falls back
  # to a lazy fetch when called with a bare state map (direct unit-test calls).
  @impl true
  def update_v1(state, update, name, doc) do
    # Any doc change after bind ends the read-only close skip (`unbind/3`),
    # even one whose append raises before it is counted.
    Process.put(:crdt_clean, false)
    state = append_update(state, update, name, doc)
    heal_inserted_cr(update, doc)
    state
  end

  # The room is the ONE actor that removes CRs already in a markdown doc (see
  # `Engram.Notes.LineEndings`). An old plugin seeds a CRLF disk file as raw
  # `\r` inserts while the room is open, and the room may stay open for hours,
  # so the open-time heal alone is not enough. The check is O(update) (the
  # NIF reads what the update inserted), so a keystroke never scans the body.
  # The heal is its own transaction: its update comes back through here to be
  # appended and broadcast, and inserts no CR, so it stops there.
  defp heal_inserted_cr(update, doc) do
    if Process.get(:crdt_markdown, false) and Native.yjs_inserts_cr(update) == {:ok, true},
      do: :ok = CrdtBridge.heal_line_endings(doc)

    :ok
  end

  # A row this big is a whole body inserted through the room (genesis
  # fallback, a reseed), not a keystroke: checkpoint now, so it folds into the
  # snapshot in seconds rather than after the settle delay, as the
  # append-failure path below does.
  @big_update_bytes 65_536

  # The append's update size (PromEx `crdt_update_bytes`), the only view of
  # the log's write stream: the table keeps just the unfolded survivors.
  defp note_appended(bytes) do
    :telemetry.execute([:engram, :crdt, :update_appended], %{bytes: bytes}, %{})

    with true <- bytes > @big_update_bytes,
         pid when is_pid(pid) <- Process.get(:crdt_timer_pid),
         do: send(pid, :tick)

    :ok
  end

  defp append_update(
         %{user_id: user_id, vault_id: vault_id, note_id: note_id} = state,
         update,
         _name,
         doc
       ) do
    user = state[:user] || Accounts.get_user!(user_id)
    interleave_hook(:before_tail_append)

    append_update_checked(state, update, doc, user, note_id, vault_id, user_id)
  catch
    {:lineage_moved, state} ->
      Process.put(:crdt_append_failures, append_failures() + 1)
      state
  end

  defp append_update_checked(state, update, doc, user, note_id, vault_id, user_id) do
    row_id = UUIDv7.generate()

    with :ok <- append_fault(),
         {:ok, seq} <- sealed_append(update, user, row_id, state) do
      if seq == :lineage_moved, do: lineage_moved!(note_id, state)

      # The id is now in the room's doc AND durably in the tail, so a
      # checkpoint of this room may prune it (see known_tail_ids/0). Only a
      # room: a direct call's `doc` is whatever the caller passed.
      if in_room?(), do: remember_tail_id(row_id)
      :ok = note_appended(byte_size(update))

      # Fan out the update to every device on this vault over the single
      # per-vault sync channel (the `document.updated` model). This is
      # what lets an IDLE note (one the client never STEP1-enrolled) converge
      # without opening its own CRDT room: the client applies these pushed
      # bytes straight to the note's Y.Doc. Fires on EVERY update source
      # (channel, REST /updates, deliver-out) because they all funnel here.
      # base64 because the JSON serializer can't carry raw binary; `head` lets
      # the client advance its per-note watermark without a REST round-trip.
      # Self-echo is harmless: the client applies with REMOTE_ORIGIN (no
      # re-broadcast) and Yjs re-apply is a no-op.
      #
      # NOTE — `b64` here is the DELTA (this single update), paired with the
      # FULL post-apply `head`. `CrdtDeliver.fanout_idle` sends FULL state under
      # the same contract. A device behind the delta's causal deps (it never
      # STEP1-enrolled and missed an earlier update) PENDS the delta in Yjs, so
      # it does NOT actually reach `head`. The client MUST NOT blind-trust `head`
      # in that case: `applyPushedNoteUpdate` checks `hasPendingGap` post-apply
      # and, on a gap, pulls the full delta from its real state vector and
      # advances the watermark only to the head it truly reached (plugin
      # `e2304ed`). Without that client guard, the cheap cold-reconcile hash gate
      # would skip a silently-partial note.
      # GUARANTEE BOUNDARY (review 2026-07-22): this seq does not advance per
      # socket delta (checkpoint owns it), so a same-note burst of live deltas
      # shares ONE seq — the plugin's behind-detector cannot see a loss WITHIN
      # such a burst; those heal via checkpoint/announce instead. Seq gap-heal
      # covers seq-BUMPING edits (REST/MCP/checkpoint-driven). And a nil seq
      # (row deleted concurrently, the Repo.get fallback) is no signal at all:
      # omit the key rather than ship "seq" => nil to the behind-detector.
      payload = %{
        "note_id" => note_id,
        "b64" => Engram.Native.encode64(update),
        "head" => CrdtTransport.head_marker(doc)
      }

      payload = if is_integer(seq), do: Map.put(payload, "seq", seq), else: payload

      # A compacted note's delta goes out under its own event
      # (`CrdtGeneration.fanout/2`), so a plugin that predates generations
      # never applies it to an old-lineage doc.
      {event, payload} = CrdtGeneration.fanout(append_generation(state), payload)
      Engram.Notes.FanoutPacer.emit("sync:#{user_id}:#{vault_id}", event, payload, note_id)
    else
      {:error, reason} ->
        # The update is in the doc but in no durable row. Every acknowledgement
        # (`CrdtTransport.confirm_appended/2`) is refused until a checkpoint of
        # this room commits the doc, so clients keep retrying; a retry is a
        # no-op apply and appends nothing, so clearing on the next confirm
        # would ack it while it is still only in memory. Check point now
        # rather than after the settle delay.
        Process.put(:crdt_append_failures, append_failures() + 1)

        case Process.get(:crdt_timer_pid) do
          pid when is_pid(pid) -> send(pid, :tick)
          _ -> :ok
        end

        Logger.error(
          "crdt_update_log encrypt failed note_id=#{note_id} reason=#{Metadata.safe_reason(reason)}",
          Metadata.with_category(:error, :sync, note_id: note_id)
        )
    end

    # Signal the checkpoint timer so it can debounce a snapshot flush.
    # update_v1 is called inside the room GenServer process; the timer pid
    # was stored there by CrdtDoc.start_link via Process.put(:crdt_timer_pid).
    case Process.get(:crdt_timer_pid) do
      pid when is_pid(pid) -> CrdtCheckpointTimer.notify_activity(pid)
      _ -> :ok
    end

    state
  end

  # ONE statement per keystroke (this is the hot path): the tail insert, the
  # crdt_head reset and the seq read for the fanout below. A second one
  # (`NoteBody.put!/2`) only when the head was reset.
  #
  # crdt_head: this update advanced the doc, so a stored head is stale. NULL it
  # in the same transaction (the BackfillCrdtHead worker re-warms it from
  # snapshot + full tail), guarded on not-NULL so an already-invalidated note
  # skips the write, and setting ONLY crdt_head (checkpoint owns
  # version/seq/updated_at). Either copy counts: with the copy trigger gone a
  # body head left set over a NULL notes head would otherwise be served as
  # current after this append. The body probe is an index-only lookup on
  # `note_bodies_user_note_head`, and only runs once the notes head is NULL.
  #
  # seq: the note's current vault-global change seq, carried on the fanout for
  # gap-heal (spec §3 Phase D2). Read by the outer SELECT, which sees the row as
  # of the statement start: the CTE changes only crdt_head, so that is the
  # current seq. Never a full Note load (crdt_state is KBs to MBs). An absent
  # row (deleted concurrently) reads as nil, which the fanout omits.
  #
  # A data-modifying CTE runs to completion whether or not the outer query
  # reads it.
  #
  # locked: the head reset must read the head AFTER any head self-heal that
  # holds the note row (`CrdtTransport.store_head_if_unchanged/4`, FOR
  # UPDATE). The statement snapshot cannot: it predates the heal's commit, so
  # a head stored under this append would read as NULL and never be cleared,
  # and the tail row's own foreign-key lock comes only at the end of the
  # statement. A locking read waits for the heal and returns the row as
  # committed. It is the same key-share lock the foreign key takes anyway,
  # so it costs no extra write.
  #
  # generation: the insert lands only while the row is still the lineage this
  # room bound ($7, `CrdtGeneration`). The `FOR KEY SHARE` read conflicts with
  # a compaction's `FOR UPDATE`, so an append either commits before the
  # compaction reads the tail or sees the bumped generation and inserts
  # nothing: an old-lineage update never reaches the new lineage's tail. A
  # missing row (hard-deleted) keeps the old behaviour (COALESCE).
  @append_sql """
  WITH locked AS (
    SELECT crdt_head, crdt_generation FROM notes WHERE id = $2 FOR KEY SHARE
  ), appended AS (
    INSERT INTO crdt_update_log (id, note_id, user_id, vault_id, update_ciphertext, update_nonce)
    SELECT $1, $2, $3, $4, $5, $6
    WHERE COALESCE((SELECT crdt_generation FROM locked), $7) = $7
    RETURNING 1
  ), head_reset AS (
    UPDATE notes SET crdt_head = NULL
    WHERE id = $2 AND kind = 'note' AND EXISTS (SELECT 1 FROM appended)
      AND ((SELECT crdt_head FROM locked) IS NOT NULL OR EXISTS (
        SELECT 1 FROM note_bodies b
        WHERE b.note_id = $2 AND b.user_id = $3 AND b.crdt_head IS NOT NULL))
    RETURNING 1
  )
  SELECT seq, EXISTS (SELECT 1 FROM head_reset), EXISTS (SELECT 1 FROM appended)
  FROM notes WHERE id = $2
  """

  # Gated: a frame can arrive after a key rotation took the lock and before
  # its disconnect closes the socket. Refused like any failed append, so the
  # client is not acknowledged, keeps the edit and sends it again.
  defp sealed_append(update, user, row_id, %{user_id: user_id, note_id: note_id} = state) do
    RotationGate.gated(fn ->
      with {:ok, {ct, nonce}} <- Crypto.encrypt_crdt_state(update, user, note_id),
           do: Repo.with_tenant(user_id, fn -> append_row(row_id, state, ct, nonce) end)
    end)
  rescue
    RotationInProgressError -> {:error, :rotation_in_progress}
  end

  defp append_row(
         row_id,
         %{user_id: user_id, vault_id: vault_id, note_id: note_id} = state,
         ct,
         nonce
       ) do
    params = [
      Ecto.UUID.dump!(row_id),
      Ecto.UUID.dump!(note_id),
      Ecto.UUID.dump!(user_id),
      Ecto.UUID.dump!(vault_id),
      ct,
      nonce,
      append_generation(state)
    ]

    case Repo.query!(@append_sql, params) do
      # The row moved to another lineage under this room: nothing appended.
      %{rows: [[_seq, _reset, false]]} ->
        :lineage_moved

      %{rows: [[seq, false, true]]} ->
        seq

      # The head was reset: its body row too, in this transaction. Only the
      # first append after a head was stored, not every keystroke.
      %{rows: [[seq, true, true]]} ->
        _ = NoteBody.put!({note_id, crdt_head: nil})
        seq

      %{rows: []} ->
        nil
    end
  end

  # The generation the appended bytes are: a room's own, or, for a direct
  # (roomless) call, the one the caller read with the doc it authored the
  # update on (`:generation` in the state map, the link rewriter). Absent in
  # a room's state, so a room always answers with its bind-time generation.
  defp append_generation(state),
    do: Map.get_lazy(state, :generation, &CrdtGeneration.room_generation/0)

  # This room's lineage was compacted away under it: its doc is the old
  # lineage, and the update it just took must never become durable. Die now,
  # without the unbind checkpoint (which would refuse anyway, on generation):
  # the channel sees the room go, the client's ack is refused, and its retry
  # meets a room of the new generation and is told `lineage_stale`.
  @spec lineage_moved!(String.t(), map()) :: no_return()
  defp lineage_moved!(note_id, state) do
    :telemetry.execute([:engram, :crdt, :generation_fence], %{count: 1}, %{at: :tail_append})

    Logger.warning(
      "crdt room outlived its lineage: append refused, room exits",
      Metadata.with_category(:warning, :sync, note_id: note_id)
    )

    # In a room this never returns. A direct call (tests) has no room to
    # end: refuse like an append failure, so nothing acks the update.
    if in_room?(), do: CrdtRegistry.terminate_room(note_id)
    throw({:lineage_moved, state})
  end

  # The tail row ids this room's doc holds: the rows bind/3 replayed and the
  # rows this room appended. In the room's process dictionary, because the
  # checkpoint timer reads them from inside the room (`SharedDoc.update_doc`),
  # where the persistence state is out of reach. Never a row that failed to
  # decrypt or a row another writer appended: those stay in the tail.
  defp remember_tail_id(id), do: Process.put(:crdt_tail_ids, [id | known_tail_ids()])

  @doc false
  # The note's path, which picks the room-open heal: markdown's, a canvas's,
  # none for other types. A path that cannot be read is `:unknown` and treated
  # as markdown: the heal is what bind has always run. Public for
  # `CrdtCompaction`, which needs the same answer for the same row. No
  # @spec: a hand-written one is a contract_supertype of the inferred typing.
  def doc_path(note, user) do
    with {:ok, %Note{} = note} <- Crypto.maybe_decrypt_note_fields(note, user),
         %Note{path: path} when is_binary(path) <- Location.with_keyless_path(user, note) do
      path
    else
      _ -> :unknown
    end
  end

  # Whether the bound doc projects the row's stored content (so a checkpoint
  # of it would change nothing). A key error answers no: checkpoint as before.
  defp projects?(doc, path, %Note{content_hash: hash}, user) do
    case Crypto.dek_content_hash_key(user) do
      {:ok, key} -> Crypto.hmac_content_hash(key, CrdtBridge.project(doc, path)) == hash
      _ -> false
    end
  end

  @doc false
  # Whether this room was bound for `user_id`'s note in `vault_id`. Runs in the
  # room.
  @spec owned_by?(String.t(), String.t()) :: boolean()
  def owned_by?(user_id, vault_id), do: Process.get(:crdt_owner) == {user_id, vault_id}

  @doc false
  @spec known_tail_ids() :: [Ecto.UUID.t()]
  def known_tail_ids, do: Process.get(:crdt_tail_ids, [])

  @doc false
  # A checkpoint pruned these: stop offering them. Runs in the room.
  @spec forget_tail_ids([Ecto.UUID.t()]) :: :ok
  def forget_tail_ids(ids) do
    Process.put(:crdt_tail_ids, known_tail_ids() -- ids)
    :ok
  end

  @doc false
  # Appends that failed since the last committed checkpoint of this room. Runs
  # in the room (see `CrdtTransport.confirm_appended/2`).
  @spec append_failures() :: non_neg_integer()
  def append_failures, do: Process.get(:crdt_append_failures, 0)

  @doc false
  # The file times the plugin attached to this room's frames, kept in memory
  # until the next checkpoint writes them (no per-frame DB write): the latest
  # mtime wins, the first ctime stays. `m` / `c` are already-validated
  # DateTimes or nil. Runs in the room.
  @spec put_file_times(DateTime.t() | nil, DateTime.t() | nil) :: :ok
  def put_file_times(m, c) do
    {om, oc} = file_times()
    Process.put(:crdt_file_times, {later(om, m), oc || c})
    :ok
  end

  defp later(nil, b), do: b
  defp later(a, nil), do: a
  defp later(a, b), do: if(DateTime.compare(b, a) == :gt, do: b, else: a)

  @doc false
  @spec file_times() :: {DateTime.t() | nil, DateTime.t() | nil}
  def file_times, do: Process.get(:crdt_file_times, {nil, nil})

  @doc false
  # The kind of file as which the row's stored body was seen to match its
  # state since bind (nil: not yet), so a checkpoint of this room need not ask
  # again (`Engram.Notes.DriftedBody`): every later write keeps the two alike.
  # Runs in the room.
  @spec body_checked() :: CrdtText.kind() | nil
  def body_checked, do: Process.get(:crdt_body_checked)

  @doc false
  # A checkpoint of a snapshot taken when `append_failures/0` was `seen`
  # committed: those failed updates are durable now, and its pruned rows are
  # gone. A failure after the snapshot keeps the count. `kind`: the file kind
  # whose text it left alike in both copies, nil for a file it stores no text
  # of. Runs in the room.
  @spec checkpointed([Ecto.UUID.t()], non_neg_integer(), CrdtText.kind() | nil) :: :ok
  def checkpointed(pruned, seen, kind) do
    if append_failures() == seen, do: Process.put(:crdt_append_failures, 0)
    Process.put(:crdt_body_checked, kind)
    forget_tail_ids(pruned)
  end

  # Test-only fault seam: nil outside tests.
  defp append_fault do
    case Application.get_env(:engram, :crdt_tail_append_fault) do
      nil -> :ok
      fun when is_function(fun, 0) -> fun.()
    end
  end

  # Runs on graceful room terminate (SharedDoc `auto_exit: true`). Materializes
  # content/content_hash/seq into the notes row and enqueues a debounced embed.
  # When text is unchanged, checkpoint degrades to a snapshot-compaction write
  # with no version/seq churn (the content_hash no-op guard).
  #
  # Concurrency-bounded (2026-07-09 pool-exhaustion fix): a socket drop with
  # `auto_exit: true` terminates ALL of that client's rooms at once, so up to
  # N synchronous checkpoints would fight the 10-connection pool and time out
  # (`DBConnection.ConnectionError`). CheckpointGate caps inline checkpoints;
  # under the cap we checkpoint synchronously as before (preserving
  # materialization timing for the common single-note-close case), and beyond
  # it we overflow to the durable, bounded `crdt_checkpoint` Oban queue so the
  # storm drains without exhausting the pool. Loss-free either way: the tail-WAL
  # is pruned only on a successful checkpoint. Any raise inside checkpoint is
  # caught and logged there, so unbind always returns :ok.
  @impl true
  def unbind(%{user_id: user_id, vault_id: vault_id, note_id: note_id}, _doc_name, doc) do
    _ =
      cond do
        # Nothing to fold: bind found the row clean (no tail, the snapshot
        # projects the stored content), the room appended nothing and no
        # update failed to append. The doc IS the stored snapshot, so the
        # checkpoint would only rewrite it: a whole tenant transaction (6-7
        # round trips) for a read-only open.
        Process.get(:crdt_clean, false) and known_tail_ids() == [] and append_failures() == 0 ->
          CheckpointNote.retime_snoozed(note_id)

        CheckpointGate.acquire() ->
          try do
            # Prunes exactly the rows this doc holds (known_tail_ids/0). Rows
            # it never folded (another writer's, or undecryptable at bind) stay.
            CrdtCheckpoint.checkpoint(user_id, vault_id, note_id, doc,
              prune_ids: known_tail_ids(),
              file_times: file_times(),
              body_checked: body_checked(),
              generation: CrdtGeneration.room_generation()
            )
          after
            CheckpointGate.release()
          end

          # A job snoozed behind this room would otherwise read as owed for up
          # to a minute after the room is gone.
          CheckpointNote.retime_snoozed(note_id)

        true ->
          Enqueue.enqueue(
            CheckpointNote.for_room_exit(%{
              user_id: user_id,
              vault_id: vault_id,
              note_id: note_id
            }),
            "crdt_checkpoint"
          )
      end

    :ok
  end

  # Replays the encrypted tail-log onto `doc` and returns the ids of the rows
  # that were ACTUALLY applied (decrypted successfully), in insertion order. A
  # caller that persists `doc` can then prune EXACTLY those rows — never a row
  # it did not fold in (a later concurrent append) and never a row that failed
  # to decrypt (which stays in the log for a future successful replay). `[]`
  # means nothing applied, which bind/3 reads as "fresh room".
  #
  # Returning applied ids (not a count) is the #285 fix substrate: an
  # `inserted_at`/id RANGE watermark can tie or reorder within a clock tick and
  # prune an unfolded row; an exact-id prune cannot.
  #
  # Public so `maybe_merge_crdt/4` in `Engram.Notes` can reuse this function
  # when building the REST merge base: snapshot + tail ≡ bind/3's recipe.
  # Must be called inside the caller's `Repo.with_tenant` transaction — it
  # queries `CrdtUpdateLog` which is tenant-scoped by RLS.
  @doc false
  @spec replay_tail(Yex.Doc.t(), map(), String.t(), String.t()) :: [Ecto.UUID.t()]
  def replay_tail(doc, user, note_id, vault_id) do
    apply_tail_rows(doc, user, note_id, tail_rows(note_id, vault_id))
  end

  @doc """
  A note's tail rows, oldest first. The caller supplies the tenant (this issues
  a bare `Repo.all`, like the rest of this module's reads).

  Split out so a caller can find out whether there is anything to fold BEFORE
  paying to materialize a doc to fold it into. Most notes in a bulk import have
  an empty tail, and for those the fold is pure overhead.
  """
  @spec tail_rows(String.t(), String.t()) :: [struct()]
  def tail_rows(note_id, vault_id) do
    # Read by note only and split by vault in memory: the foreign-vault check
    # below then costs no second query. Foreign rows only exist in the #1318
    # corruption shape, so the extra rows fetched are almost always none.
    {rows, foreign} =
      CrdtUpdateLog
      |> where([l], l.note_id == ^note_id)
      |> order_by([l], asc: l.inserted_at)
      |> Repo.all()
      |> Enum.split_with(&(&1.vault_id == vault_id))

    warn_on_foreign_vault_rows(note_id, vault_id, rows, length(foreign))
    rows
  end

  # Vault-scoping made a corrupt state SILENT. Before it, a row stamped with the
  # wrong vault was folded (wrong content, but visible) and pruned by the
  # watermark. Now it is invisible to BOTH the fold and the prune: it can never
  # be read and can never be deleted, so it accumulates forever with no symptom.
  # That is better for correctness and worse for diagnosis, which is only an
  # acceptable trade if the state is detectable — hence this.
  #
  # Only warns when the scoped rows are EMPTY, i.e. the case where an invisible
  # row would otherwise be indistinguishable from "no tail at all". A note with
  # rows is already proving the filter matches.
  defp warn_on_foreign_vault_rows(_note_id, _vault_id, [_ | _], _hidden), do: :ok
  defp warn_on_foreign_vault_rows(_note_id, _vault_id, [], 0), do: :ok

  defp warn_on_foreign_vault_rows(note_id, vault_id, [], hidden) do
    Logger.warning(
      "crdt tail rows exist for this note but ALL belong to another vault — " <>
        "they can neither be folded nor pruned (#1318 corruption shape): " <>
        "note_hmac=#{HMAC.hash_id(note_id)} vault_hmac=#{HMAC.hash_id(vault_id)} " <>
        "hidden_rows=#{hidden}",
      Metadata.with_category(:warning, :sync, note_hmac: HMAC.hash_id(note_id))
    )
  end

  @doc """
  Applies already-fetched tail rows to `doc`, returning the ids that decrypted.

  Split out of `replay_tail/3` so a BATCH caller can fetch one page's tail in a
  single query and replay from those buffers. That is not just an N+1 fix: it
  removes a race. Fetching rows and replaying them in separate statements at
  READ COMMITTED lets a checkpoint prune the tail in between, so the replay
  comes up empty against a snapshot that predates the fold. Yjs updates are
  idempotent and commutative, so replaying a buffer a checkpoint has since
  folded in is harmless — holding the rows is strictly safer than re-reading
  them.

  `key`: the user, or a DEK the caller already holds.

  A row that will not open or apply is skipped: nothing can ever read it, so it
  never folds in later. A key that did not load is another matter: the rows are
  fine and the next replay folds them, so skipping them now would show the log
  as empty and a write would store its text a second time, as new (#2373). That
  raises `Crypto.DekUnavailableError`.
  """
  @spec apply_tail_rows(Yex.Doc.t(), map() | <<_::256>>, String.t(), [struct()]) ::
          [Ecto.UUID.t()]
  def apply_tail_rows(doc, key, note_id, rows),
    do: replay_loaded(doc, key, note_id, rows, &with(:ok <- apply_loaded(doc, &2), do: {:ok, &1}))

  @doc """
  `apply_tail_rows/4`, returning each update it applied, decrypted and with what
  it did to the body (`CrdtBridge.body_delta/2`), oldest first.
  """
  @spec replay_updates(Yex.Doc.t(), map() | <<_::256>>, String.t(), [struct()]) ::
          [{binary(), Yex.Text.delta()}]
  def replay_updates(doc, key, note_id, rows) do
    replay_loaded(doc, key, note_id, rows, fn _id, update ->
      with {:ok, delta} <- CrdtBridge.body_delta(doc, fn -> apply_loaded(doc, update) end),
           do: {:ok, {update, delta}}
    end)
  end

  # Test-only seam (`Engram.CheckpointInterleave`): nil outside those tests.
  defp interleave_hook(point), do: Engram.InterleaveHook.run(point)

  defp in_room?, do: match?({Yex.DocServer.Worker, _, _}, Process.get(:"$initial_call"))

  # Whether applying `update` changed `doc`, i.e. whether it posted an
  # `{:update_v1, ...}`. The state vector advances iff new items integrated. A
  # delete-only update can emit without advancing it: that under-counts, which
  # only re-appends an idempotent row. Over-counting would drop a real update.
  #
  # Returns the apply's own result too: only an update that applied is in the
  # doc, so only its row may be pruned by this room's checkpoints.
  # Origin of the transactions bind/3 loads persisted state in: their update
  # echoes are dropped (drop_load_echoes/0), never appended.
  @load_origin :crdt_persistence_load

  defp apply_loaded(doc, update),
    do: Yex.Doc.transaction(doc, @load_origin, fn -> Yex.apply_update(doc, update) end)

  # The room's update monitor writes to the worker's `Yex.EventBuffer` (y_ex
  # 0.14), which the worker drains right after init, before any message. The
  # key is y_ex's private one; the room-start test in crdt_persistence_test
  # fails if it moves. Every event in it at this point comes from a load:
  # bind/3 changes the doc only through apply_loaded/2 before this runs.
  @worker_event_buffer {Yex.DocServer.Worker, :event_buffer}

  defp drop_load_echoes do
    case Process.get(@worker_event_buffer) do
      nil -> drop_load_echo_messages()
      buffer -> buffer |> Yex.EventBuffer.take() |> Enum.each(&drop_load_echo/1)
    end
  end

  defp drop_load_echo({:update_v1, _update, @load_origin, _meta}), do: :ok

  # Not reachable today (see above). Logged, since the take cannot put it back.
  defp drop_load_echo({:update_v1, _update, _origin, _meta}) do
    Logger.error(
      "crdt bind dropped a non-load update while dropping load echoes",
      Metadata.with_category(:error, :sync)
    )
  end

  # Awareness at bind: no observer has joined, so its broadcast reaches nobody.
  defp drop_load_echo(_awareness_event), do: :ok

  # Without a buffer (a monitor that reports by message), the echoes are in
  # the mailbox once the apply returns, so a zero-timeout receive takes all.
  defp drop_load_echo_messages do
    receive do
      {:update_v1, _update, @load_origin, _meta} -> drop_load_echo_messages()
    after
      0 -> :ok
    end
  end

  @doc """
  Decrypts one tail row's update, as `apply_tail_rows/4` does:
  `Crypto.decrypt_crdt_state/2`'s result. For a caller that must tell a row
  that will not decrypt from one that decrypts but will not apply.
  """
  @spec decrypt_tail_row(struct(), map() | <<_::256>>, String.t()) ::
          {:ok, binary() | nil} | {:error, term()}
  def decrypt_tail_row(row, dek, note_id) when is_binary(dek),
    do: row |> tail_note(note_id) |> Crypto.decrypt_crdt_state_under(dek)

  def decrypt_tail_row(row, user, note_id),
    do: row |> tail_note(note_id) |> Crypto.decrypt_crdt_state(user)

  defp tail_note(row, note_id) do
    %Note{
      id: note_id,
      dek_version: Crypto.row_version_aad_bound(),
      crdt_state_ciphertext: row.update_ciphertext,
      crdt_state_nonce: row.update_nonce
    }
  end

  @doc """
  The doc of a stored `state` with its tail `rows` applied, or why it cannot
  be had in full. For a reader that must not judge a partial doc, where
  `apply_tail_rows/4` skips a bad row. Logs nothing.

  Every stored byte passes `CrdtTransport.safe_update?/1` before y_ex sees it
  (`:unsafe`): crafted bytes can end the whole BEAM, which no rescue stops.
  """
  @spec strict_doc(binary() | nil, map(), String.t(), [struct()]) ::
          {:ok, Yex.Doc.t()} | {:error, :unsafe | :undecodable | :decrypt}
  def strict_doc(state, user, note_id, rows) do
    doc = CrdtBridge.new_doc()

    with :ok <- if(state, do: apply_strict(doc, state), else: :ok),
         :ok <- replay_strict(doc, user, note_id, rows),
         do: {:ok, doc}
  end

  defp replay_strict(doc, user, note_id, rows) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      with {:ok, update} when is_binary(update) <- decrypt_tail_row(row, user, note_id),
           :ok <- apply_strict(doc, update) do
        {:cont, :ok}
      else
        {:error, reason} when reason in [:unsafe, :undecodable] -> {:halt, {:error, reason}}
        _ -> {:halt, {:error, :decrypt}}
      end
    end)
  end

  defp apply_strict(doc, update) do
    cond do
      not CrdtTransport.safe_update?(update) -> {:error, :unsafe}
      Yex.apply_update(doc, update) == :ok -> :ok
      true -> {:error, :undecodable}
    end
  end

  # apply_tail_rows/4 in @load_origin transactions: what
  # `apply` returned for each row that applied.
  # One key load for the whole log, and none for an empty one. With rows
  # there, a key that does not load raises, `:no_dek` too: the doc would show
  # a body that is behind, or none, as the note's text.
  defp replay_loaded(_doc, _key, _note_id, [], _apply), do: []

  defp replay_loaded(doc, %{id: _} = user, note_id, rows, apply),
    do: replay_loaded(doc, Crypto.dek!(user), note_id, rows, apply)

  defp replay_loaded(_doc, key, note_id, rows, apply) do
    rows
    |> Enum.reduce([], fn row, applied ->
      case decrypt_tail_row(row, key, note_id) do
        {:ok, upd} when is_binary(upd) ->
          case apply.(row.id, upd) do
            {:ok, held} ->
              [held | applied]

            # Decrypted but did not apply: not in the doc, so never "held".
            # It stays in the tail for a later replay to retry.
            _ ->
              Logger.warning(
                "crdt replay_tail apply failed note_id=#{note_id}",
                Metadata.with_category(:warning, :sync, note_id: note_id, reason: "apply_failed")
              )

              applied
          end

        {:error, :decrypt_failed} ->
          Logger.warning(
            "crdt replay_tail decrypt failed note_id=#{note_id} reason=decrypt_failed",
            Metadata.with_category(:warning, :sync, note_id: note_id, reason: "decrypt_failed")
          )

          applied

        unexpected ->
          Logger.warning(
            "crdt replay_tail unexpected decrypt result note_id=#{note_id} result=#{Metadata.safe_reason(unexpected)}",
            Metadata.with_category(:warning, :sync,
              note_id: note_id,
              reason: "unexpected_shape"
            )
          )

          applied
      end
    end)
    |> Enum.reverse()
  end
end
