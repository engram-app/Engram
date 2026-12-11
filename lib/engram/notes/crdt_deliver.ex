defmodule Engram.Notes.CrdtDeliver do
  @moduledoc """
  Deliver-out bridge: propagate non-CRDT-origin content writes (REST / MCP /
  web SPA / folder cascade) to connected CRDT clients.

  The write path (`Notes.upsert_note/4`) merges incoming plaintext into the
  note's persisted Yjs state, but a write that does NOT arrive over the `crdt:`
  channel never reaches the live in-memory room nor any client observing it.
  This module closes that gap (spec §4.3 deliver-out / handoff gap ③) with two
  complementary, best-effort, post-commit steps:

    1. If a room is already live for the note (an Obsidian client has it open),
       apply the note's just-committed merged CRDT state onto the room's owned
       doc via `SharedDoc.update_doc/2`. Applying the STORED STATE (not a
       plaintext re-diff) keeps the room on the same Yjs lineage as the
       snapshot: the write path already encoded this change once
       (`maybe_merge_crdt`), and re-encoding it here with the room's own
       client-id would create a second, concurrent encoding of the same edit.
       The next REST merge then replays that room-lineage encoding from the
       update-log tail onto a snapshot that already carries the merge-lineage
       encoding — Yjs unions both and the text doubles ("Iteration 2" →
       "Iteration 22" → the e2e "Iteration 67" interleave). The room's
       `handle_update_v1` broadcasts the resulting v1 frame to every observer
       (and appends it to the durable update-log — now a subset of the stored
       snapshot, so tail replay is idempotent). Routing through the owner
       process keeps the single-owner invariant.

    2. ALWAYS announce `crdt_doc_ready` on the vault topic so any client that
       does not yet hold a room for this note (including a brand-new note just
       created via REST/MCP) opens one and pulls via sync step-1. Step 1 alone
       is insufficient: the plugin's enrollment is once-per-session, so an
       already-enrolled client only converges from a pushed frame, while a
       not-yet-enrolled client only converges from the announce.

  Called unconditionally from the write path (CRDT is the only content-sync
  path); this module always delivers when invoked. It never raises — a delivery
  failure must not fail the write.
  """

  alias Engram.{Accounts, Crypto, Repo}
  alias Engram.Logger.Metadata

  alias Engram.Notes.{
    CrdtBridge,
    CrdtGeneration,
    CrdtRegistry,
    CrdtRoom,
    CrdtTransport,
    Note,
    NoteBody
  }

  require Logger

  @doc """
  Propagate a committed plaintext write for a note to CRDT clients on
  `vault_id`. `content` is the post-merge plaintext (the note's materialized
  body); `path` is the note's vault-relative path. Returns `:ok` regardless of
  per-step outcome.

  Takes ids, or the writer's `%User{}` and the full `%Note{}` row it just
  committed, which then is not read back.
  """
  @spec deliver_out(
          String.t() | Accounts.User.t(),
          String.t(),
          String.t(),
          String.t() | Note.t(),
          String.t()
        ) :: :ok
  def deliver_out(user, vault_id, path, note, content)
      when is_binary(content) do
    # CRDT rooms hold markdown and canvas docs (`CrdtBridge.projectable?/1`,
    # the plugin's `isCrdtEligiblePath`): both sync through the Yjs transport,
    # a canvas through the structural maps. Since F4 a REST/MCP/web canvas
    # write lands in those maps, so it is delivered like markdown: an open
    # board converges live instead of staying stale until it is reopened.
    # Other types never get a room.
    if CrdtBridge.projectable?(path) do
      push_to_live_room(user, note, Engram.Notes.LineEndings.for_path(content, path), path)
      # fanout_idle ALWAYS runs, even when a live room exists. It is NOT redundant
      # with the room's `update_v1`: `update_v1` broadcasts a DELTA (converges a
      # device that already holds the note, via gap-heal), while `fanout_idle`
      # broadcasts FULL STATE — the only thing that makes a device which has NEVER
      # seen the note history-FULL. Gating this off when a room exists left a
      # first-delivery device history-LESS (delta into an empty doc), so a
      # concurrent edit resolved to keep-both instead of a clean CRDT merge
      # (e2e test_concurrent_edits_both_survive). The two broadcasts serve
      # different device populations; the double-delivery for a device that has
      # both is an idempotent Yjs re-apply.
      fanout_idle(user, vault_id, note)
      announce(id_of(user), vault_id, path, id_of(note))
    end

    :ok
  end

  # Vault-channel fan-out for a NON-CRDT-origin write (REST / MCP / web / cascade):
  # broadcast the note's just-committed Yjs state over the per-vault `sync:` topic
  # so an IDLE device (one with no open room for this note) converges room-free by
  # applying these bytes (`applyPushedNoteUpdate` on the client). This is the
  # FIRST-DELIVERY leg the room's `update_v1` fan-out cannot cover: a REST/MCP/web
  # create+update never enters a live room, so without this an idle device only
  # ever learns the note through slow pull discovery (the announce enrolls it, but
  # the plugin now leaves idle notes room-free under the fan-out model).
  #
  # Broadcasts the FULL committed state (not a delta) so a device that has never
  # seen the note converges from an empty doc. It is delivered to EVERY device on
  # the vault topic, live-bound ones included — `applyPushedNoteUpdate` applies
  # while live-bound too (#256/#224), it does not skip. That is safe rather than
  # merely tolerable: the bytes are the note's own committed lineage, so a
  # device that already holds them re-applies a Yjs no-op. Emitted AFTER the
  # `note_changed` upsert
  # broadcast, on the SAME `sync:` topic (ordered delivery), so the client has
  # already mapped + confirmed the note_id before these bytes arrive. Best-effort
  # and post-commit like the rest of deliver-out: a state-less (legacy/lazy) row
  # or a load failure simply skips — the announce still fires for enrolled clients.
  #
  # PUBLIC for one more caller (#1409): the detached genesis seed in
  # `EngramWeb.CrdtChannel` writes a note's body WITHOUT opening a room, so the
  # room's `CrdtPersistence.update_v1/4` fan-out — which runs inside the room
  # GenServer — never fires for it. That is the same first-delivery gap this
  # function already covers for REST/MCP writes, so it reuses this rather than
  # growing a second emitter. No origin filtering here or there: the `sync:`
  # topic is per-vault, so the originating device receives its own bytes back
  # and suppresses client-side by applying with REMOTE_ORIGIN (no re-broadcast)
  # — and a Yjs re-apply of state it already holds is a no-op.
  @doc """
  Broadcast a note's committed Yjs state on the vault's `sync:` topic so
  devices with no open room for it converge room-free. Paced by `FanoutPacer`.
  Best-effort: a state-less row or a load failure skips silently. Returns `:ok`.

  Takes ids, or a caller's already-loaded `%User{}` and `%Note{}` (the detached
  genesis seed holds both from its post-commit read-back) so neither is read
  a second time.
  """
  @spec fanout_idle(String.t() | Accounts.User.t(), String.t(), String.t() | Note.t()) :: :ok
  def fanout_idle(user, vault_id, note) do
    _ =
      with {:ok, state, {seq, gen}} when is_binary(state) <- load_merged_state(user, note) do
        emit_idle(id_of(user), vault_id, id_of(note), state, seq, gen)
      end

    :ok
  end

  @doc """
  `fanout_idle/3` for a caller that already holds the committed state: the
  CRDT checkpoint passes what it just wrote as `{state, head, seq}`, so there is
  no second user fetch, tenant transaction or decrypt.
  """
  @spec fanout_state(
          String.t(),
          String.t(),
          String.t(),
          {binary(), term(), integer()} | {binary(), term(), integer(), non_neg_integer()}
        ) :: :ok
  def fanout_state(user_id, vault_id, note_id, {state, head, seq}),
    do: fanout_state(user_id, vault_id, note_id, {state, head, seq, 0})

  def fanout_state(user_id, vault_id, note_id, {state, head, seq, gen}) do
    _ = emit_idle(user_id, vault_id, note_id, state, head, seq, gen)
    :ok
  end

  defp id_of(%{id: id}), do: id
  defp id_of(id) when is_binary(id), do: id

  defp emit_idle(user_id, vault_id, note_id, state, seq, gen) do
    head =
      case CrdtBridge.doc_from_state(state) do
        {:ok, doc} -> CrdtTransport.head_marker(doc)
        _ -> nil
      end

    emit_idle(user_id, vault_id, note_id, state, head, seq, gen)
  end

  # A compacted note's bytes go out under their own event
  # (`CrdtGeneration.fanout/2`): a plugin that predates generations would
  # apply them to its old-lineage doc.
  defp emit_idle(user_id, vault_id, note_id, state, head, seq, gen) do
    {event, payload} =
      CrdtGeneration.fanout(gen, %{
        "note_id" => note_id,
        "b64" => Engram.Native.encode64(state),
        "head" => head,
        "seq" => seq
      })

    Engram.Notes.FanoutPacer.emit("sync:#{user_id}:#{vault_id}", event, payload, note_id)
  end

  @doc """
  Discovery-only delivery: announce `crdt_doc_ready` (doc_id = note_id) without
  the live-room state push. For the CRDT checkpoint — a CRDT-origin write whose
  live observers already converged via real-time frame relay, so the room push
  is redundant AND unsafe from the room's own unbind process (it would
  `GenServer.call` self). The announce is the only missing piece: it lets a
  client NOT enrolled in the room (e.g. Obsidian with the note closed) open one
  and pull the just-persisted edit. Path-gated like `deliver_out/5`
  (`CrdtBridge.projectable?/1`).
  """
  @spec announce_ready(String.t(), String.t(), String.t(), String.t()) :: :ok
  def announce_ready(user_id, vault_id, path, note_id) do
    if CrdtBridge.projectable?(path), do: announce(user_id, vault_id, path, note_id)
    :ok
  end

  # Step 1 — converge a live room onto the just-committed state, if one exists.
  # Non-creating lookup so an external write never spins a room for a note
  # nobody is observing.
  #
  # Applies the stored merged state (shared lineage — see moduledoc). The
  # plaintext re-diff runs ONLY for rows that have no CRDT state at all
  # (legacy/lazy rows) — there is no competing lineage to double. A note whose
  # state exists but fails to load (decrypt error, KMS outage, missing row)
  # SKIPS the push instead: re-encoding its content on the room's lineage is
  # the doubling corruption this module exists to prevent, and the announce
  # (step 2) still fires so enrolled clients re-pull. Every skip is logged at
  # :error (Sentry-visible) — a sustained fallback rate must be loud.
  defp push_to_live_room(user, note, content, path) do
    note_id = id_of(note)

    case CrdtRegistry.lookup(note_id) do
      nil ->
        # Nothing to push: `upsert_note` has ALREADY merged this content into
        # the note's persisted CRDT state (doc_from_state -> replay_tail ->
        # merge_plaintext_*), so the doc is authoritative without a room.
        :ok

      room ->
        case load_merged_state(user, note) do
          {:ok, state, {_seq, gen}} when is_binary(state) ->
            # The apply runs inside the room process (update_doc discards the
            # fun's return), so failure is signalled back by message. The
            # message is tagged with a per-call ref: if update_doc TIMES OUT,
            # the room may run the fun later and send the signal after our
            # receive already returned — an untagged message would then linger
            # in this (possibly long-lived channel) process's mailbox and be
            # consumed by the NEXT deliver for the same note, false-quarantining
            # a healthy room (#953 retro-review F4). A stale ref never matches.
            parent = self()
            ref = make_ref()

            # The state is generation `gen`; the room's doc may be another
            # lineage (bound just before a compaction committed). Checked in
            # the room, atomically with the apply: folding a state into a doc
            # of another lineage is the #958 doubling. A room of another
            # generation is killed instead; its clients rebase.
            room_apply(room, note_id, fn doc ->
              cond do
                CrdtGeneration.room_generation() != gen ->
                  send(parent, {ref, :crdt_deliver_lineage_moved})

                apply_state(doc, state, note_id) == :apply_failed ->
                  send(parent, {ref, :crdt_deliver_apply_failed})

                true ->
                  :ok
              end

              :ok
            end)

            receive do
              {^ref, :crdt_deliver_apply_failed} ->
                quarantine_room(room, note_id, :apply_update_failed)

              {^ref, :crdt_deliver_lineage_moved} ->
                :telemetry.execute([:engram, :crdt, :generation_fence], %{count: 1}, %{
                  at: :deliver
                })

                quarantine_room(room, note_id, :lineage_moved)
            after
              0 -> :ok
            end

          {:ok, nil, _seq_gen} when content == "" ->
            # Empty content on a room with NO persisted CRDT state is ambiguous:
            # either a genuinely empty note (ingesting "" is a no-op anyway) or a
            # caller that reached deliver-out with UNLOADED content. The
            # folder-rename cascade is the latter: it scans meta columns only, so
            # `note.content` is nil -> "". Ingesting "" would diff the live doc's
            # body down to empty and clear its frontmatter: a silent wipe of an
            # open, unedited note. Skip the plaintext push; the announce (step 2)
            # still fires so enrolled clients re-pull. A real clear-to-empty
            # arrives as a CRDT edit, never through this deliver-out fallback.
            :ok

          {:ok, nil, _seq_gen} ->
            room_apply(room, note_id, fn doc -> CrdtBridge.ingest_for(doc, content, path) end)

          {:error, reason} ->
            # Already logged in load_merged_state. Deliberately no ingest —
            # and the room must not survive: see quarantine_room/3.
            quarantine_room(room, note_id, reason)
        end
    end
  end

  # Phase 0 (identity-as-CRDT): a live room we could not converge onto the
  # committed state is a poisoned cache. Left alive, it (a) serves its stale
  # doc to every client the announce triggers to re-pull — blocking delivery
  # of the committed write indefinitely — and (b) would checkpoint that stale
  # doc on exit. Unregister the name first (so lookups stop resolving to the
  # dying pid), then kill BRUTALLY: `:kill` is untrappable and skips
  # terminate/2 → unbind → checkpoint, which must not run for a doc we could
  # not converge. Nothing is lost: every room update was already appended to
  # the durable tail-log by update_v1, and the next join re-binds a fresh room
  # hydrated from the row's merged state + tail replay.
  defp quarantine_room(_room, note_id, reason) do
    Logger.error(
      "crdt deliver quarantined stale room — killed for rebind from row",
      Metadata.with_category(:error, :sync,
        note_id: note_id,
        reason: Metadata.safe_reason(reason)
      )
    )

    # terminate_room unregisters the INNER :global term before the kill —
    # the previous inline version passed global_name/1's {:global, …} wrapper
    # to unregister_name, a silent no-op (#953 retro-review F2).
    CrdtRegistry.terminate_room(note_id)
  end

  # `:global.whereis_name` can hand back a room that is mid auto-exit, so the
  # GenServer.call is guarded against benign exits (the announce still lets
  # clients re-pull when the push could not land). Every OTHER exit reason —
  # call timeout, a crash of the room while running our fun — is a real bug
  # signal and is logged at :error rather than swallowed: with
  # `restart: :temporary` a crashed room drops all observers, and a repeating
  # crash loop would otherwise produce zero log lines from this module.
  #
  # A fun that RAISES inside the room (y_ex >= 0.13 returns it instead of
  # crashing the room) leaves a room that may hold a partly applied state it
  # did not converge to: quarantined, like a failed apply.
  defp room_apply(room, note_id, fun) do
    case CrdtRoom.update_doc(room, fun, metadata: [note_id: note_id]) do
      :ok -> :ok
      {:error, {:room_raised, _}} -> quarantine_room(room, note_id, :room_raised)
    end
  catch
    :exit, {:noproc, _} ->
      :ok

    :exit, {:normal, _} ->
      :ok

    :exit, {:shutdown, _} ->
      :ok

    :exit, reason ->
      Logger.error(
        "crdt deliver room push exited",
        Metadata.with_category(:error, :sync,
          note_id: note_id,
          reason: Metadata.safe_exit_reason(reason)
        )
      )

      :ok
  end

  defp apply_state(doc, state, note_id) do
    case Yex.apply_update(doc, state) do
      :ok ->
        :ok

      {:error, reason} ->
        # The just-committed state failed to apply — the doc or the state is
        # already suspect, so plaintext-diffing into that same doc would be
        # the worst possible response (foreign-lineage re-encode on top of a
        # broken doc). Report failure; the caller quarantines the room so the
        # announce → re-pull lands on a FRESH room hydrated from the row.
        Logger.error(
          "crdt deliver apply_update failed — skipping push",
          Metadata.with_category(:error, :sync,
            note_id: note_id,
            reason: Metadata.safe_reason(reason)
          )
        )

        :apply_failed
    end
  end

  # Loads + decrypts the note's committed CRDT snapshot AND its current
  # vault-global change seq (Vaults.next_seq!-assigned, the same field
  # `list_changes_by_seq` orders by — carried on the fan-out payload for
  # gap-heal, spec §3 Phase D2) in a SINGLE row read. Runs post-commit in the
  # writer process, so the row read here is the state the write just
  # persisted. Returns:
  #   {:ok, binary, seq} — the merged state to apply (shared lineage) + seq
  #   {:ok, nil, seq}    — the row has NO CRDT state (legacy/lazy row);
  #                        plaintext ingest is the only delivery available
  #                        and is safe
  #   {:error, r}        — the state exists but could not be read
  #                        (decrypt/KMS/missing row/raise) — logged here at
  #                        :error; the caller must NOT fall back to a
  #                        plaintext re-encode. No seq: the fan-out is
  #                        skipped entirely in this case (see fanout_idle).
  # Never raises/exits/throws (delivery must not fail the write).
  defp load_merged_state(user, note) do
    case read_merged_state(user, note) do
      {:ok, _state_or_nil, _seq} = ok ->
        ok

      {:error, reason} = error ->
        log_state_load_failure(id_of(note), reason)
        error
    end
  rescue
    err ->
      # `:reason` is NOT scrubbed by RedactFilter — its own moduledoc calls that
      # out and tells call sites that might log an error struct there to use a
      # different key. This loads CRDT state, so the term that blew up can be a
      # Yjs doc or note content.
      log_state_load_failure(id_of(note), Metadata.safe_reason(err))
      {:error, :raised}
  catch
    kind, reason ->
      log_state_load_failure(id_of(note), "#{kind}: #{Metadata.safe_reason(reason)}")
      {:error, :caught}
  end

  # A socket's user can predate its first-write DEK; ensure_user_dek/1 is free
  # when the struct already carries one.
  defp read_merged_state(%Accounts.User{} = user, %Note{} = note) do
    with {:ok, user} <- Crypto.ensure_user_dek(user), do: merged_state_of(note, user)
  end

  defp read_merged_state(user, note) do
    {user_id, note_id} = {id_of(user), id_of(note)}
    user = Accounts.get_user!(user_id)

    result =
      Repo.with_tenant(user_id, fn ->
        case NoteBody.get(note_id) do
          nil -> {:error, :missing_row}
          %Note{} = note -> merged_state_of(note, user)
        end
      end)

    # with_tenant wraps the fun's return in {:ok, _} (Ecto transaction).
    case result do
      {:ok, inner} -> inner
      {:error, reason} -> {:error, {:tenant_txn, reason}}
    end
  end

  # `{seq, generation}`: the lineage rides with the state it was read with.
  defp merged_state_of(%Note{crdt_state_ciphertext: nil, seq: seq} = note, _user),
    do: {:ok, nil, {seq, note.crdt_generation || 0}}

  defp merged_state_of(%Note{seq: seq} = note, user) do
    gen = note.crdt_generation || 0

    case Crypto.decrypt_crdt_state(note, user) do
      {:ok, state} when is_binary(state) -> {:ok, state, {seq, gen}}
      {:ok, nil} -> {:ok, nil, {seq, gen}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Two shapes reach here: a pre-filtered binary from the rescue/catch arms,
  # and a plain `{:error, reason}` / `{:tenant_txn, reason}` from the case above,
  # where `reason` is a Repo/transaction term. Both are narrowed the same way —
  # `:reason` is a metadata key RedactFilter documents as deliberately NOT
  # scrubbed, so nothing downstream will do it for us.
  defp log_state_load_failure(note_id, reason) when is_binary(reason) do
    emit_state_load_failure(note_id, reason)
  end

  defp log_state_load_failure(note_id, {tag, reason}) when is_atom(tag) do
    emit_state_load_failure(note_id, "#{tag}: #{Metadata.safe_reason(reason)}")
  end

  defp log_state_load_failure(note_id, reason) do
    emit_state_load_failure(note_id, Metadata.safe_reason(reason))
  end

  defp emit_state_load_failure(note_id, reason) do
    Logger.error(
      "crdt deliver state load failed — skipping room push (announce still fires)",
      Metadata.with_category(:error, :sync, note_id: note_id, reason: reason)
    )
  end

  # Step 2 — discovery announce. Mirrors the channel's own `crdt_doc_ready`
  # event (CrdtChannel.ensure_room/2); the plugin handles both identically.
  # doc_id is the note_id (a UUID), matching the channel's doc_id keying.
  #
  # Carries the note's `path` too: an EMPTY note (genesis create) integrates
  # zero Y.Doc ops, so no `note_yjs_update` fan-out ever fires — this announce
  # is the ONLY live signal a not-yet-enrolled receiver gets, and without the
  # path it holds an id it cannot materialize until the ~30s pull (e2e
  # test_27). The path is metadata, not content, so this respects genesis's
  # bare-row "never content-broadcasts" rule.
  defp announce(user_id, vault_id, path, note_id) do
    _ =
      EngramWeb.Endpoint.broadcast(
        "crdt:#{user_id}:#{vault_id}",
        "crdt_doc_ready",
        %{"doc_id" => note_id, "path" => path}
      )

    :ok
  end
end
