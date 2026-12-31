defmodule Engram.Notes.CrdtCheckpoint do
  @moduledoc """
  Flush a live CRDT room to durable state. Encodes the doc, encrypts the
  snapshot into `notes.crdt_state`, re-materializes the plaintext snapshot
  (content / content_hash / title / tags) so the REST + search façade stays
  current, bumps `seq`, prunes the consumed tail-log, and enqueues a debounced
  embed. Runs on a debounced timer (5s idle / 60s ceiling) — NEVER per update.

  ## Virtual field materialization

  `note.path`, `note.folder`, and `note.title` are VIRTUAL columns — a bare
  `Repo.get!` leaves them nil. Without materialization through
  `Crypto.maybe_decrypt_note_fields/2`, `extract_title` falls back to the note
  UUID, and `inject_phase_b_fields_pub` receives nil path/folder which corrupts
  path_hmac and folder_hmac, making the row unresolvable by path. We always
  decrypt the existing row FIRST, extract virtual fields, then re-derive title
  from the decrypted path before building the new changeset.
  """
  import Ecto.Query

  alias Engram.{Accounts, Crypto, FileTime, Notes, Repo, Vaults}
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata

  alias Engram.Notes.{
    BodyDrift,
    BodyWrite,
    CanvasHeal,
    CrdtBloat,
    CrdtBridge,
    CrdtDeliver,
    CrdtText,
    CrdtTransport,
    CrdtUpdateLog,
    DriftedBody,
    Helpers,
    Location,
    Note,
    NoteBody,
    PreImageFence,
    Revisions
  }

  alias Engram.Workers.{EmbedNote, NoteCommitted}
  alias EngramWeb.SyncRateLimit

  require Logger

  # #959. A checkpoint that cannot READ the row's stored state aborts rather
  # than overwrite state it cannot prove it contains. That is correct, and for a
  # transient cause (KMS blip, pool starvation) it self-heals on the next tick.
  #
  # For a PERMANENT cause — a lost DEK version, a botched AAD rebind — it never
  # heals: every debounce tick appends a tail row via `update_v1` and aborts, so
  # `crdt_update_log` grows without bound while `notes.content` is frozen at the
  # last good checkpoint and embeddings never refresh. Nothing distinguished
  # that from the transient case but a repeating error line.
  #
  # The tail depth IS the distinguisher, and it needs no new state to track: it
  # only grows while the abort persists, and a successful checkpoint prunes it.
  # Past the threshold the note is quarantined-in-place — still aborting, but now
  # loudly and on its own greppable key, so ops can find it before the log does
  # real damage. Deliberately not auto-repaired: every repair overwrites state we
  # just admitted we cannot read.
  @abort_event [:engram, :crdt, :checkpoint_abort]
  @quarantine_tail_depth 500

  # #1706. The shape of `crdt_state` against the text it encodes was entirely
  # unobserved, so every storage estimate in the history workstream was a guess.
  #
  # Two of the three values are locals the checkpoint already holds. The third,
  # `client_count/1`, is a real call into a bang NIF. Cheap (it decodes one
  # leading varint), but cheap is not the same as infallible — see
  # `emit_doc_stats/3`.
  @doc_event [:engram, :crdt, :checkpoint_doc]

  @doc """
  Checkpoint the live doc into the `notes` row. Encrypts the full Yjs v1
  state, prunes the tail-log, and — when the projected text actually changed —
  re-materializes plaintext columns, bumps version/seq, and enqueues a
  debounced embed. When the text is unchanged (hash match) it degrades to a
  snapshot-compaction write with NO version/seq churn, so calling it on every
  room exit is cheap.

  Options:
    * `:prune_ids` — the EXACT ids of the tail rows folded into `doc` (from
      `CrdtPersistence.replay_tail/3`). Prune deletes only these. Required for
      DETACHED-doc callers (`CheckpointNote`) whose `doc` reflects a fixed
      replay set, not the live tail: an id-range/watermark prune can tie within
      a clock tick and destroy a concurrent append (#285).
    * `:watermark` — a pre-captured `inserted_at` prune boundary for LIVE-room
      callers (timer / unbind), whose `doc` is the live NIF ref and so reflects
      every tail row up to now. When both are omitted, the watermark is captured
      here BEFORE the doc is encoded, so rows landing mid-encode survive the
      prune. `:prune_ids` takes precedence when present.
    * `:format_only`: `{stored_hash, canonical_hash}` from a caller that
      proved the change is frontmatter formatting only
      (`Engram.Workers.NormalizeFrontmatter`, #3065). The write lands only
      when the row still holds `stored_hash` and the doc projects to
      `canonical_hash`; anything else is skipped. It is still a normal
      content write (version, seq, fanout, announce), but it records no
      edit in history (`DriftedBody` still keeps the replaced text), queues
      no embed or link job (the chunks and links are unchanged), and carries
      the embed stamps forward: `embed_hash` and `dense_indexed_hash` move to
      the new hash where they equalled the old. `updated_at` stays: nobody
      edited the note, so it must not lead the recent lists.

  Never called per-keystroke — driven by `CrdtCheckpointTimer` (debounced)
  and by `CrdtPersistence.unbind/3` on room exit. Never raises: any internal
  failure is logged and returns `:ok` (safe in the room's terminate path).
  """
  @spec checkpoint(String.t(), String.t(), String.t(), Yex.Doc.t() | binary(), keyword()) :: :ok
  def checkpoint(user_id, vault_id, note_id, live, opts \\ []) do
    _ = checkpoint_pruning(user_id, vault_id, note_id, live, opts)
    :ok
  end

  @doc """
  `checkpoint/5`, telling the caller whether the doc's state was committed:
  `{:written, pruned_ids, kind}` (the tail rows it pruned, `[]` for a
  `:watermark` prune; the kind of file whose text it left alike in both copies,
  nil for one it stores no text of), `:stale` (lost the snapshot fence: a
  newer write committed between the row read and the write, so retrying
  re-reads, merges and lands it; or refused because the history copy it
  needs failed, `Engram.Notes.DriftedBody`), or
  `:skipped` (skipped or aborted; retrying would not help). `live`
  is the doc or its already-encoded state, so a caller that encoded the doc
  inside its room (the checkpoint timer) need not rebuild one. A room uses the
  answer to stop offering pruned rows and to learn its doc is durable.
  """
  @spec checkpoint_pruning(String.t(), String.t(), String.t(), Yex.Doc.t() | binary(), keyword()) ::
          {:written, [Ecto.UUID.t()], CrdtText.kind() | nil} | :stale | :skipped
  def checkpoint_pruning(user_id, vault_id, note_id, live, opts \\ [])
      when is_binary(live) or is_struct(live, Yex.Doc) do
    # Deleted user/note are EXPECTED lifecycle states here (vault force-purge
    # deletes rows while rooms are still exiting) — skip quietly at :warning,
    # never raise. Raising turned every room tick during a purge into a
    # caught-but-logged error storm (Sentry + Loki, 2026-07-07 19:03, #954).
    case Accounts.get_user(user_id) do
      nil ->
        Logger.warning(
          "crdt checkpoint skipped — user deleted note_id=#{note_id}",
          Metadata.with_category(:warning, :sync, note_id: note_id)
        )

        :skipped

      user ->
        # #1341. A checkpoint encrypts crdt_state with the user's CURRENT DEK.
        # Run one mid-rotation and it writes an old-DEK snapshot over a row the
        # sweep has already rewrapped, or over one the flip is about to move to
        # the new generation — either way the note can never be bound again.
        #
        # The gate lives HERE, not in the callers, because all four legs funnel
        # through this function: the room-unbind path (which
        # `SessionInvalidator.disconnect_user/1` triggers at the TOP of a
        # rotation, so it is the likeliest one to race), the debounce timer, the
        # channel, and the CheckpointNote worker. Gating only the worker leg
        # left the one that actually fires open.
        #
        # The lock is read fresh, not off `user` (the `:user` cache learns of
        # a lock taken on another node only when its eviction lands): `gated/1`
        # reads it in the checkpoint transaction's own tenant_enter, and a
        # locked user raises RotationInProgressError before anything is written
        # (do_checkpoint's rescue reports :skipped). Skipping prunes nothing,
        # so every edit stays in the tail-WAL and replays on the next bind.
        RotationGate.gated(fn -> do_checkpoint(user, user_id, vault_id, note_id, live, opts) end)
    end
  rescue
    # The user resolve and the lock read above are the only DB calls outside
    # do_checkpoint's rescue. Under pool starvation either raises
    # DBConnection.ConnectionError
    # straight out of terminate/2 (the 2026-07-09 incident frame). Swallow ANY
    # raise here so unbind/checkpoint always degrades to :ok — the tail-WAL is
    # untouched (nothing pruned), so the flush replays on the next room bind.
    err ->
      # safe_reason/1 + format_location/1. This path projects the CRDT doc into
      # notes.content, so note plaintext is in scope.
      #
      # NOT Exception.format_stacktrace/1. An earlier version of this comment
      # claimed a stacktrace is "module/function/arity, not values" — it is not.
      # BEAM puts the failing call's ARGUMENT LIST in the top frame for
      # FunctionClauseError, UndefinedFunctionError and any BIF/NIF badarg, and
      # the formatter inspects each at :printable_limit (4096). A
      # FunctionClauseError in Crypto.hmac_content_hash(key, text) printed ~4 KB
      # of the note body — right next to the safe_reason/1 call that had just
      # suppressed it.
      Logger.error(
        "crdt checkpoint raised resolving user note_id=#{note_id} " <>
          "error=#{Metadata.safe_reason(err)} " <>
          "at=#{Metadata.format_location(__STACKTRACE__)}",
        Metadata.with_category(:error, :sync, note_id: note_id)
      )

      :skipped
  end

  defp do_checkpoint(user, user_id, vault_id, note_id, live, opts) do
    # Determine the prune boundary. `:prune_ids` is the exact set of rows this
    # caller FOLDED into `doc`, and it is the only boundary that is safe on its
    # own terms: a row nobody folded is never in the set, so it survives.
    #
    # Omitting it used to fall back to capturing an `inserted_at` watermark and
    # pruning everything at or below it. That deletes rows regardless of whether
    # the snapshotted doc contains them, which is safe ONLY while the caller is
    # the sole tail writer — a property of who else may append, not of the
    # checkpoint. #1391 established the same rule for the index room ("a
    # checkpoint that prunes without that list deletes exactly the claims the
    # tail log exists to protect"), and #1146 spec 0a showed the note-room path
    # has the identical hole the moment a second writer exists.
    #
    # So the DEFAULT is now: prune nothing. Keeping rows is always recoverable
    # (they replay on next bind, and apply_update is idempotent); deleting an
    # unfolded row is not. A caller that wants compaction must say what it
    # folded. `CrdtCheckpointTimer.do_checkpoint/1` folds the tail explicitly
    # and passes the ids.
    #
    # `:watermark` remains as an EXPLICIT opt-in and carries the sole-writer
    # assumption with it. Prefer `:prune_ids`; see the follow-up to retire this.
    prune =
      case Keyword.fetch(opts, :prune_ids) do
        {:ok, ids} when is_list(ids) ->
          {:ids, ids}

        :error ->
          case Keyword.fetch(opts, :watermark) do
            {:ok, wm} -> {:watermark, wm}
            :error -> {:ids, []}
          end
      end

    # #1710: decided once, before the transaction (see Revisions moduledoc), so
    # the billing lookup never runs under the vault row lock next_seq! takes.
    recording = recording?(user, opts)
    opts = Keyword.put(opts, :recording, recording)
    generation = Keyword.get(opts, :generation, 0)

    # Phase 0 monotonicity (identity-as-CRDT): never materialize the live doc's
    # state directly. Encode it ONCE (read-only — the room's doc is never
    # mutated from here), then fold the row's STORED state into a scratch doc
    # and materialize the union. The stored state is the same lineage
    # deliver_out pushes, so the fold is idempotent; a room that missed a
    # deliver_out (decrypt blip, KMS outage) is BEHIND writes that committed
    # before any fence capture, and without the union its checkpoint would
    # overwrite content AND crdt_state with the stale doc — destroying the
    # REST/MCP write entirely (prod incident 2026-07-07: MCP appends erased).
    # With the union the persisted state only ever grows; deletions still win
    # (causally newer ops), and the version CAS below still guards the
    # mid-checkpoint race window.
    case live_state(live) do
      {:ok, live_state} ->
        # with_tenant wraps the fun's return in {:ok, _} (Ecto transaction). The
        # fun returns {prev_hash, path} on a write (prev_hash drives the
        # embed/deliver guard, path feeds the post-commit announce) or
        # {:abort, reason} when the stored state is unreadable — overwriting a
        # state we cannot prove we contain could destroy data, so we write
        # nothing (unreadable ≠ absent).
        {:ok, outcome} =
          Repo.with_tenant(user_id, fn ->
            # `note.path` / `note.folder` / `note.title` are VIRTUAL — a bare
            # Repo.get! leaves them nil. Materialize through the decrypt path so
            # they are populated BEFORE we re-derive title + re-HMAC path/folder.
            # Without this, extract_title falls back to the UUID and
            # inject_phase_b_fields_pub gets nil path/folder → corrupts
            # path_hmac/folder_hmac so the row stops resolving by path.
            case note_row(note_id, row_fields(recording), generation) do
              # Deleted note (vault force-purge race), or a row of another
              # lineage: quiet skip, see `note_row/3`.
              {:skip, _reason} = skip ->
                skip

              raw_note ->
                # Every field but the body: nothing here reads the old text
                # unless history is recording (`had_text?/3`).
                {:ok, note} = Crypto.maybe_decrypt_note_meta(raw_note, user)
                # Release M: a note with no stored path is checkpointed (markdown
                # or structural) by its derived path.
                note = Location.with_keyless_path(user, note)

                # Test-only seam, mirroring the one Notes calls at
                # :after_note_read. Parks here, between the row read and the
                # fenced write, so a competing REST/MCP write can commit in the
                # gap. `nil` in every environment that does not set it, which is
                # all of them outside test/support/checkpoint_interleave.ex.
                interleave_hook(:after_row_read)

                # Before the write takes the vault seq lock (`next_seq!`), so
                # the probe adds nothing under it (#1710).
                shown = shown_path(user, note, Location.named?(user.id, note.vault_id))

                result =
                  if CrdtBridge.projectable?(note.path) do
                    do_markdown_checkpoint(note, vault_id, note_id, live_state, prune, opts, user)
                  else
                    do_structural_checkpoint(note, vault_id, note_id, live_state, prune, user)
                  end

                # Carry the PRE-checkpoint embed state out for the post-commit
                # enqueue below. This is the primary create path for web and
                # plugin (#1229: CRDT genesis bypasses `upsert_note` entirely),
                # so a first sync's whole flood is ranked here or nowhere — and
                # reading `note` again after the commit would both cost a query
                # and see the wrong (post-write) row.
                carry_out(result, note, shown)
            end
          end)

        case outcome do
          {prev_hash, new_hash, {path, moved_row, kind}, _embed_priority, renamed_title, pruned,
           fanout} ->
            :ok =
              post_commit(note_id, fn ->
                interleave_hook(:post_commit)
                deliver? = deliver?(fanout, prev_hash, new_hash)
                announce? = renamed_title != nil or deliver?
                path = reresolve(user, moved_row, path, announce?)

                # Post-commit, like the announce below: the name index learns a
                # title the checkpoint just re-derived.
                _ =
                  if renamed_title,
                    do: Engram.Notes.NameIndex.announce(vault_id, note_id, path, renamed_title)

                if deliver? do
                  # Deliver-out gap: a web-editor edit lands ONLY via this checkpoint,
                  # which (unlike REST/MCP writes) never announced. A client not
                  # actively enrolled in the room — e.g. Obsidian — thus never
                  # discovered the edit, live or on next pull. Announce so it opens a
                  # room and pulls the just-persisted state. Announce-ONLY (not full
                  # deliver_out): live observers already converged via real-time frame
                  # relay, and the room-state push would `GenServer.call` self on the
                  # unbind path (checkpoint runs inside the room process there).
                  # `deliver?` holds only on a committed content change or canvas repair
                  # (compaction and the #902 stale-abort return equal hashes and no fanout),
                  # so idle compactions and aborted writes raise no spurious re-pull.
                  #
                  # The announce alone does not deliver: a device with the note idle
                  # and on disk only discovers it (no pull). A device that was offline
                  # for the edit's live note_yjs_update (a plugin reload) is such a
                  # device, and without this it waits for its 5 min fallback poll.
                  # So the bytes go first, then the announce, like deliver_out. The
                  # state is what this transaction just wrote: no re-read, no
                  # decrypt, no second user fetch, so nothing here touches the DB
                  # pool the CheckpointGate guards. Cost per content-changing
                  # checkpoint: one base64 + one broadcast of the note's full state
                  # (same bytes REST/MCP fan out); the checkpoint cadence (250 ms
                  # eager after quiet, 5 s settle, 60 s ceiling) caps the rate and
                  # FanoutPacer paces COLD notes. Frame size is not capped.
                  _ = if fanout, do: CrdtDeliver.fanout_state(user_id, vault_id, note_id, fanout)
                  CrdtDeliver.announce_ready(user_id, vault_id, path, note_id)
                end
              end)

            case pruned do
              :not_written -> :stale
              :deleted -> :skipped
              ids -> {:written, ids, kind}
            end

          {:skip, reason} ->
            Logger.warning(
              "crdt checkpoint skipped — #{Metadata.safe_reason(reason)} note_id=#{note_id}",
              Metadata.with_category(:warning, :sync, note_id: note_id)
            )

            :skipped

          # The tag arrives NESTED, and only nested. `union_with_row_state`
          # returns `{:error, {:row_state_unreadable, _}}`, and both callers'
          # `with` else-clauses wrap whatever they got in `{:abort, _}`. Matching
          # the bare tuple instead silently fell through to the generic branch,
          # which is exactly the indistinguishability this removes.
          {:abort, {:error, {:row_state_unreadable, _}} = err} ->
            report_unreadable_state(user_id, note_id, err)
            :skipped

          {:abort, err} ->
            report_abort(note_id, err)
        end

      err ->
        Logger.error(
          "crdt checkpoint failed note_id=#{note_id} reason=#{Metadata.safe_reason(err)}",
          Metadata.with_category(:error, :sync, note_id: note_id)
        )

        :skipped
    end
  rescue
    Engram.Crypto.RotationInProgressError ->
      Logger.warning(
        "crdt checkpoint skipped — dek rotation in progress note_id=#{note_id}",
        Metadata.with_category(:warning, :sync, note_id: note_id)
      )

      :skipped

    err ->
      Logger.error(
        "crdt checkpoint raised note_id=#{note_id} " <>
          "error=#{Metadata.safe_reason(err)} " <>
          "at=#{Metadata.format_location(__STACKTRACE__)}",
        Metadata.with_category(:error, :sync, note_id: note_id)
      )

      :skipped
  end

  # A content change, or `fanout` with equal hashes: a canvas repair
  # (`checkpoint_write/6`).
  defp deliver?(fanout, prev_hash, new_hash), do: fanout != nil or prev_hash != new_hash

  defp report_abort(note_id, err) do
    :telemetry.execute(@abort_event, %{count: 1}, %{phase: :other})

    Logger.error(
      "crdt checkpoint aborted note_id=#{note_id} reason=#{Metadata.safe_reason(err)}",
      Metadata.with_category(:error, :sync, note_id: note_id)
    )

    # A failed history copy can be a blip, and the edit waits in the tail:
    # worth the caller's capped retry, unlike the rest.
    if err == {:error, :drifted_body_not_kept}, do: :stale, else: :skipped
  end

  # The write is committed: a raise or exit in its follow-up work must not
  # reach do_checkpoint's rescue and report :skipped (the room would keep
  # refusing acks for a durable state). Logged as a post-commit failure; the
  # outcome stays written. Its jobs are already in the table (checkpoint_write/6).
  # Deferred through Repo.after_commit/1: the checkpoint can run INSIDE an
  # enclosing transaction (the genesis seed runs in its row's transaction,
  # Notes.genesis_crdt_note/5 `:seed`), and its announce must not reach peers
  # before that commit. Outside one it runs now, as before.
  defp post_commit(note_id, fun) do
    Repo.after_commit(fn -> run_post_commit(note_id, fun) end)
  end

  defp run_post_commit(note_id, fun) do
    _ = fun.()
    :ok
  rescue
    err ->
      log_post_commit_failure(note_id, Metadata.safe_reason(err), __STACKTRACE__)
  catch
    :exit, reason ->
      log_post_commit_failure(note_id, Metadata.safe_exit_reason(reason), __STACKTRACE__)
  end

  defp log_post_commit_failure(note_id, reason, stacktrace) do
    Logger.error(
      "crdt checkpoint post-commit work failed; the write is committed note_id=#{note_id} " <>
        "error=#{reason} at=#{Metadata.format_location(stacktrace)}",
      Metadata.with_category(:error, :sync, note_id: note_id)
    )

    :ok
  end

  # The row the checkpoint reads. The old body (`content_ciphertext`, a full
  # ciphertext copy of the note) has two readers, `had_text?/3` and
  # `Revisions.record_write/3`, and both run only when history records this
  # write. Unrecorded (the prod default), it was fetched from Postgres and
  # held for nothing on every checkpoint. `content_nonce` stays: it is a
  # 13-byte prefix read, and the fences compare the notes-side columns.
  # The row to checkpoint, or `{:skip, reason}`: `:note_deleted` (vault
  # force-purge race, see checkpoint/5), or `:lineage_moved` when the row is
  # another lineage than the doc (`:generation`, the room's, default 0): a
  # compaction rebuilt it after this doc was bound. Folding the two would
  # union two lineages, which is the #958 doubling. Never write; the room is
  # being killed and its clients rebase (`CrdtGeneration`).
  defp note_row(note_id, fields, generation) do
    case NoteBody.get(note_id, fields) do
      nil ->
        {:skip, :note_deleted}

      %Note{crdt_generation: row_gen} when row_gen != generation ->
        :telemetry.execute([:engram, :crdt, :generation_fence], %{count: 1}, %{at: :checkpoint})
        {:skip, :lineage_moved}

      note ->
        note
    end
  end

  # A format-only write is not the user's edit, so it records none. The text
  # it replaces is still kept: `DriftedBody.check/4` copies it.
  defp recording?(user, opts),
    do: not Keyword.has_key?(opts, :format_only) and Revisions.recording?(user)

  defp row_fields(true = _recording), do: NoteBody.note_fields()
  defp row_fields(false), do: NoteBody.note_fields() -- [:content_ciphertext]

  defp live_state(state) when is_binary(state), do: {:ok, state}
  defp live_state(%Yex.Doc{} = doc), do: encode(doc)

  # Markdown checkpoint (unchanged behaviour): materialize the projected body into
  # content/content_hash/title/tags, bump version/seq on a real change, else
  # degrade to a snapshot-compaction write. Returns the same {prev, new, path}
  # outcome tuple the caller's `case outcome` matches on.
  # What a written checkpoint carries out of the transaction: the hashes and
  # path, the PRE-write embed priority, and the title
  # the checkpoint re-derived when it differs from the stored one (for the
  # post-commit name-index announce). Anything else passes through.
  # `path` out is `{shown, moved_row}`: the path the note is shown at (read
  # before the lock), and the pre-write row when the vault holds a moved
  # folder (nil otherwise), for `reresolve/4`, with the kind of file it was
  # written as.
  defp carry_out({prev_hash, new_hash, path, title, pruned}, note, shown),
    do: carry_out({prev_hash, new_hash, path, title, pruned, nil}, note, shown)

  # `fanout` is `{state, head, seq, generation}` of a content-changing write or
  # of a canvas repair, else nil.
  defp carry_out(
         {prev_hash, new_hash, path, title, pruned, fanout},
         note,
         {shown, moved?}
       ) do
    {prev_hash, new_hash, {shown || path, if(moved?, do: note), CrdtText.kind(path)},
     EmbedNote.priority_for(note), if(title && title != note.title, do: title), pruned, fanout}
  end

  defp carry_out(other, _note, _shown), do: other

  # The room saw the two copies alike as this kind of file. A note renamed to
  # another kind in an open room is judged anew: its body is another text.
  defp body_checked?(nil, _path), do: false
  defp body_checked?(kind, path), do: kind == CrdtText.kind(path)

  # The rank of a content checkpoint's jobs. An embedded note's edit is
  # live (`EmbedNote.priority_for/1`). A never-embedded one is a person
  # typing into a note whose first embed is still settling, unless its
  # vault is bulk-creating: a first sync sends a body over the genesis cap
  # after its create, through the room. Ranking on "never embedded" alone
  # filed every typed edit of a new note as backfill (staging 2026-12-04:
  # 21 of 25). One ETS peek, only for a never-embedded note.
  defp checkpoint_lane(%{embed_hash: nil}, vault_id), do: SyncRateLimit.vault_lane(vault_id)
  defp checkpoint_lane(_note, _vault_id), do: nil

  # The path the post-commit announces carry: the one the note is SHOWN at.
  # Under a folder moved without a cascade (S5) the stored path is the old
  # one, and a plugin handed it re-maps the id there and moves the file back
  # (`discoverAnnouncedNote`). One index probe (`Location.named?/2`), plus
  # the chain read only in a vault holding such a folder. In the
  # checkpoint's transaction (no extra BEGIN/COMMIT), before its lock.
  defp shown_path(user, row, moved?), do: {Location.shown_path(user, row, moved?), moved?}

  # A folder move that commits between that read and this checkpoint's
  # commit leaves the read stale, and a plugin handed the pre-move path
  # re-maps the note id onto it. So after the commit, a vault that holds a
  # moved folder re-reads the chain (its own tenant transaction, outside the
  # vault seq lock) before announcing. A vault with none pays nothing.
  # ponytail: a vault's FIRST uncascaded move landing in that same window is
  # not re-read (the bit said false); covering it costs every checkpoint a
  # post-commit probe. Add it if the plugin still corrupts its id map there.
  defp reresolve(_user, nil, path, _announce?), do: path
  defp reresolve(_user, _row, path, false), do: path

  # A re-read that hits a database or key error after the commit falls back to
  # the path read before the lock, so the announces still go out.
  defp reresolve(user, row, path, true) do
    # Test seam (nil outside tests): the re-read is about to run.
    interleave_hook(:reresolve)
    Location.shown_path(user, row, true) || path
  rescue
    # These only: anything else is a bug and raises as before.
    err in [DBConnection.ConnectionError, Postgrex.Error, Crypto.DekUnavailableError] ->
      reresolve_failed(row.id, Metadata.safe_reason(err), path)
  catch
    # A pool checkout that timed out.
    :exit, {reason, _} = exit
    when reason == :timeout or is_struct(reason, DBConnection.ConnectionError) ->
      reresolve_failed(row.id, Metadata.safe_exit_reason(exit), path)
  end

  defp reresolve_failed(note_id, reason, path) do
    Logger.warning(
      "crdt checkpoint announce path re-read failed; announcing the pre-commit path " <>
        "note_id=#{note_id} error=#{reason}",
      Metadata.with_category(:warning, :sync, note_id: note_id)
    )

    path
  end

  # #1710: finalize only an update of a note that HAD text (a create, or the
  # first checkpoint of a CRDT-created row, has none to copy). Asked last, so
  # with recording off (the prod default) or no content change the old body
  # is never read. The row's body was not decrypted (`maybe_decrypt_note_meta/2`).
  defp finalize?(note, recording, prev_hash, new_hash, m),
    do: Revisions.finalize?(recording, prev_hash, new_hash) and had_text?(note, prev_hash, m)

  defp had_text?(%Note{content_ciphertext: nil}, _prev_hash, _m), do: false

  # The hash of empty text answers without a decrypt. Any other hash cannot:
  # a DEK rotation leaves `content_hash` on the old key (UserDekRotation), so
  # an empty note may hold a hash that is not this one. The body decides then.
  defp had_text?(note, prev_hash, %{user: user, content_key: key}) do
    if prev_hash == Crypto.hmac_content_hash(key, "") do
      false
    else
      case Crypto.maybe_decrypt_note_body(note, user) do
        {:ok, %Note{content: text}} -> text not in [nil, ""]
        {:error, reason} -> old_body_unreadable!(note.id, reason)
      end
    end
  end

  # The finalize decision cannot be made without the old text, so the
  # checkpoint raises (and is skipped) as it always has; this names it.
  @spec old_body_unreadable!(Ecto.UUID.t(), term()) :: no_return()
  defp old_body_unreadable!(note_id, reason) do
    Logger.warning(
      "crdt checkpoint old body unreadable, finalize undecidable " <>
        "note_id=#{note_id} reason=#{Metadata.safe_reason(reason)}",
      Metadata.with_category(:warning, :sync, note_id: note_id)
    )

    raise ArgumentError, "crdt checkpoint old body unreadable note_id=#{note_id}"
  end

  # `expect_no_state: true` (a genesis claiming a lineage-less row): the row
  # must still have no state when read here, or another writer already gave it
  # a lineage and the union below would fold ours in as a rival. A miss writes
  # nothing and reports `:stale`, so the caller re-reads and judges again.
  defp do_markdown_checkpoint(note, vault_id, note_id, live_state, prune, opts, user) do
    if (Keyword.get(opts, :expect_no_state, false) and not is_nil(note.crdt_state_nonce)) or
         state_moved?(note, opts),
       do: fence_missed(note, note_id),
       else: do_markdown_checkpoint_union(note, vault_id, note_id, live_state, prune, opts, user)
  end

  # `captured_state:` (a canvas repair, `CanvasHeal`): the nonce of the state
  # the doc was built from. Any other state here may hold rival ops under the
  # repair's client id, which the union would drop or mix without a word.
  # `snapshot_fence/2` holds it from here to the write.
  defp state_moved?(note, opts) do
    case Keyword.fetch(opts, :captured_state) do
      {:ok, nonce} -> note.crdt_state_nonce != nonce
      :error -> false
    end
  end

  defp do_markdown_checkpoint_union(note, vault_id, note_id, live_state, prune, opts, user) do
    with {:ok, row_state} <- row_state(note, user),
         {:ok, union_doc} <- union_with_row_state(row_state, live_state),
         text = CrdtBridge.project(union_doc, note.path),
         :ok <- ensure_projection_safe(note, union_doc, text),
         :ok <- ensure_stored_kept(note, union_doc, text, user),
         {:ok, raw_state} <- encode(union_doc),
         :ok <- emit_doc_stats(union_doc, raw_state, text),
         {:ok, {ct, nonce}} <- state_to_write(note, raw_state, user, prune, opts),
         {:ok, key} <- Crypto.dek_content_hash_key(user) do
      content_hash = Crypto.hmac_content_hash(key, text)

      checkpoint_write(note, vault_id, note_id, prune, opts, %{
        text: text,
        content_hash: content_hash,
        ct: ct,
        nonce: nonce,
        user: user,
        content_key: key,
        row_state: row_state,
        repaired?:
          CrdtBridge.shape(note.path) == :canvas and
            CanvasHeal.repaired?(row_state, union_doc, Keyword.get(opts, :repaired, false)),
        fanout: {raw_state, CrdtTransport.head_marker(union_doc)}
      })
    else
      {:skip, _} = skip -> skip
      err -> {:abort, err}
    end
  end

  # A row with NO persisted CRDT state whose doc projects nothing is the
  # "legacy note, not opened since the crdt_state wipe" case: bind produced an
  # empty doc because there was nothing to load, not because the user emptied
  # the note. `notes.content` is authoritative there, so materializing "" over
  # it is pure data loss — and the announce would propagate the blanking to
  # every other device.
  #
  # Migration 20260706210000 NULLed crdt_state for EVERY note, on the premise
  # that bind would re-seed it from notes.content. Now that the server no longer
  # authors content, nothing re-seeds, so this is reachable for any note not
  # written since that cutover.
  #
  # A genuine "user deleted all the text" does NOT hit this: those deletion ops
  # are themselves persisted state, so crdt_state_ciphertext is non-nil and real
  # emptying still materializes.
  #
  # CheckpointNote applies the same guard off the live path
  # (`has_state?`, lib/engram/workers/checkpoint_note.ex), and the structural
  # branch below never projects text at all. Markdown-on-unbind was the one
  # path without it.
  #
  # A canvas doc projects a skeleton (`{"nodes": [], "edges": []}`) even when
  # empty, so for a canvas "projects nothing" is `CrdtBridge.blank?/2`.
  defp ensure_projection_safe(%Note{crdt_state_ciphertext: nil} = note, doc, text) do
    if text == "" or
         (CrdtBridge.shape(note.path) == :canvas and CrdtBridge.blank?(doc, note.path)),
       do: {:skip, :no_crdt_state},
       else: :ok
  end

  defp ensure_projection_safe(_note, _doc, _text), do: :ok

  # A canvas whose board is only in the stored body (`BodyDrift`
  # `:canvas_blank_with_body`): the doc never held it, so its empty projection
  # is not an edit and must not replace the only copy. Nor is the empty text of
  # a canvas renamed to `.md`: its doc still holds the board, and only the body
  # holds the text (#3490). One rule, `BodyDrift.only_stored?/5`. The row's own state
  # tells it from a board the user emptied: that state still held the board
  # at the last checkpoint, or `CanvasHeal` seeded the board and the user
  # emptied it then (`BodyDrift.never_held_board?/2`). "No board" is asked of the
  # projections (`BodyDrift.no_board?/1`), so top-level keys count as none
  # wherever the doc holds them, the old `content` text included. The stored
  # body is read only when the projection is blank and the row's hash is not
  # this text's (a DEK rotation leaves the hash on the old key, so the hash
  # alone cannot decide).
  defp ensure_stored_kept(%Note{} = note, doc, text, user) do
    kind = CrdtBridge.shape(note.path)

    with true <- BodyDrift.blank_projection?(text, kind),
         {:ok, key} <- Crypto.dek_content_hash_key(user),
         false <- note.content_hash == Crypto.hmac_content_hash(key, text),
         {:ok, state} <- Crypto.decrypt_crdt_state(note, user),
         # `row_fields/1` leaves it out while history is not recording.
         {:ok, %Note{content: stored}} <-
           note |> DriftedBody.with_stored_body() |> Crypto.decrypt_note_body_stored(user),
         true <- BodyDrift.only_stored?(doc, state, text, stored || "", kind) do
      {:skip, :board_only_in_body}
    else
      {:error, _} = err -> err
      _ -> :ok
    end
  end

  # Non-projectable checkpoint (`CrdtBridge.projectable?/1` false: neither
  # markdown nor canvas; a canvas projects through its codec in the markdown
  # branch since F4). Persist the Yjs snapshot opaquely (union-folded for
  # monotonicity, same as markdown), prune the tail, and leave
  # content/title/tags/version/seq untouched. Returns equal hashes so the
  # caller skips embed + announce.
  defp do_structural_checkpoint(note, vault_id, note_id, live_state, prune, user) do
    if legacy_row?(note) do
      {:skip, :legacy_row_needs_rebind}
    else
      do_structural_checkpoint_bound(note, vault_id, note_id, live_state, prune, user)
    end
  end

  defp do_structural_checkpoint_bound(note, vault_id, note_id, live_state, prune, user) do
    with {:ok, row_state} <- row_state(note, user),
         {:ok, union_doc} <- union_with_row_state(row_state, live_state),
         {:ok, raw_state} <- encode(union_doc),
         {:ok, {ct, nonce}} <- Crypto.encrypt_crdt_state(raw_state, user, note_id) do
      case fenced_update_all(snapshot_fence(note_id, note), note,
             set: [
               crdt_state_nonce: nonce,
               dek_version: Crypto.row_version_aad_bound()
             ]
           ) do
        {1, _} ->
          _ = NoteBody.put!({note_id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce})

          {note.content_hash, note.content_hash, note.path, nil,
           prune_tail(note_id, vault_id, prune)}

        {0, _} ->
          fence_missed(note, note_id)
      end
    else
      err -> {:abort, err}
    end
  end

  # `keep_state:` (a re-projection, `CanvasHeal`): with no tail to fold, the
  # stored state is the doc, so its bytes are written back untouched. Encoding
  # it again would reorder map keys.
  defp state_to_write(note, raw_state, user, prune, opts) do
    if Keyword.get(opts, :keep_state, false) and prune == {:ids, []} and
         is_binary(note.crdt_state_ciphertext),
       do: {:ok, {note.crdt_state_ciphertext, note.crdt_state_nonce}},
       else: Crypto.encrypt_crdt_state(raw_state, user, note.id)
  end

  # Folds the row's stored CRDT state with the live doc's encoded state into a
  # fresh scratch doc (Yjs union — idempotent, shared lineage). Absent stored
  # state (legacy/lazy row) degrades to the live state alone; an UNREADABLE
  # stored state is an error, never a degrade.
  defp union_with_row_state(nil, live_state), do: CrdtBridge.doc_from_state(live_state)

  defp union_with_row_state(row_state, live_state) do
    with {:ok, union_doc} <- CrdtBridge.doc_from_state(row_state),
         :ok <- Yex.apply_update(union_doc, live_state) do
      {:ok, union_doc}
    end
  end

  # The row's decrypted state, or nil for a row without one.
  defp row_state(%Note{crdt_state_ciphertext: nil}, _user), do: {:ok, nil}

  defp row_state(%Note{} = note, user) do
    case Crypto.decrypt_crdt_state(note, user) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:error, {:row_state_unreadable, reason}}
    end
  end

  # The two persistence branches (compaction vs. materialize), unchanged in
  # behavior except that they now persist the UNION doc's text/state. Runs
  # inside the caller's tenant txn; returns {prev_hash, new_hash, path, title, pruned} —
  # equal hashes mean "no content change committed" (compaction / stale abort),
  # which suppresses the caller's embed + announce.
  defp checkpoint_write(note, vault_id, note_id, prune, opts, m) do
    %{text: text, content_hash: content_hash, ct: ct, nonce: nonce, user: user} = m
    {fanout_state, fanout_head} = Map.get(m, :fanout, {nil, nil})
    prev = note.content_hash

    cond do
      prev == content_hash and legacy_row?(note) ->
        # Compaction writes crdt_state and NOTHING else, so on a legacy row it
        # can only half-migrate (see legacy_row?/1). It is an optimisation --
        # the tail stays unpruned and the next bind re-checkpoints -- so
        # skipping costs nothing, while writing costs the whole vault's
        # decryptability.
        {:skip, :legacy_row_needs_rebind}

      format_only_moved?(opts, prev, content_hash) ->
        # The row or the doc moved since the caller proved the change is
        # format only: never stamp embeds over a real edit.
        {:skip, :format_only_moved}

      prev == content_hash ->
        # Text unchanged: compact the snapshot + prune, but do NOT touch
        # version/seq/content — legacy /changes pullers must not see phantom edits.
        # Except a canvas repair (`CanvasHeal.repaired?/3`): the text is the
        # same, but the state holds a board devices could not see before, so
        # it takes a seq and goes out. Still no NoteCommitted job: the text is
        # what is already embedded.
        seq = if m[:repaired?], do: Vaults.next_seq!(vault_id)
        moved = if seq, do: [seq: seq, crdt_head: nil], else: []

        case fenced_update_all(snapshot_fence(note_id, note), note,
               set:
                 [
                   crdt_state_nonce: nonce,
                   dek_version: Crypto.row_version_aad_bound()
                 ] ++ moved ++ file_times_set(note, opts)
             ) do
          {1, _} ->
            head = Keyword.take(moved, [:crdt_head])

            _ =
              NoteBody.put!(
                {note_id, [crdt_state_ciphertext: ct, crdt_state_nonce: nonce] ++ head}
              )

            {prev, content_hash, note.path, nil, prune_tail(note_id, vault_id, prune),
             seq && {fanout_state, fanout_head, seq, note.crdt_generation}}

          {0, _} ->
            fence_missed(note, note_id)
        end

      true ->
        # Only a content change needs title and tags. The title falls back
        # to the note's decrypted (sanitized-at-write) path.
        {title, tags} = Helpers.extract_title_and_tags(text, note.path)

        merged = %{content: text, title: title, tags: tags, content_hash: content_hash}
        {:ok, encrypted} = Crypto.encrypt_note_fields(merged, user, note_id)

        phase_b =
          Notes.inject_phase_b_fields_pub(
            encrypted,
            user,
            note_id,
            note.path,
            note.folder,
            tags,
            note
          )
          |> Notes.inject_frontmatter_fields_pub(user, note_id, text)
          |> Map.put(:crdt_state_ciphertext, ct)
          |> Map.put(:crdt_state_nonce, nonce)
          |> BodyWrite.store(user, %{id: note_id, path: note.path, text: text})
          |> Map.put(:content_hash, content_hash)
          # The frame times the room held, through the changeset so the
          # effective dates follow (`FileTime.advance/2`: forward only).
          |> Map.merge(FileTime.advance(note, Keyword.get(opts, :file_times, {nil, nil})))

        # #902 fence. When the caller captured the doc at a known row version,
        # persist only if the row is STILL at that version. A REST/MCP write
        # that committed after the snapshot bumped `version`, so the CAS matches
        # zero rows and we ABORT — never overwriting the newer committed content
        # with our stale encoding. `captured_version` nil (e.g. the unbind path)
        # drops THIS layer only — `snapshot_fence/2` below still applies, so
        # there is no unfenced write path left (#1360). The field set is derived through
        # Note.changeset (identical casting to the previous Repo.update!) and
        # applied via a version-fenced update_all, mirroring the compaction branch.
        # Before the seq bump: it derives, and may read the stored body.
        drifted =
          if body_checked?(opts[:body_checked], note.path),
            do: :clean,
            else: DriftedBody.check(note, m[:row_state], user, m.content_key)

        # Test seam: a second save commits here, after this one judged the body.
        interleave_hook(:body_judged)

        captured = Keyword.get(opts, :captured_version)
        fence_version = captured || note.version

        # R6 outbox: the content change's one NoteCommitted job, in this
        # transaction but BEFORE the seq bump, so the insert is not made under
        # the vault seq lock `next_seq!` takes (#1710 kept that lock short).
        # A lost fence below changed nothing and discards it.
        # A format-only write has no job: its chunks and links are unchanged
        # and its embed stamps move with the row (`format_only_columns/3`).
        job =
          if not Keyword.has_key?(opts, :format_only),
            do:
              NoteCommitted.insert!(
                note_id,
                user.id,
                EmbedNote.write_opts(note, checkpoint_lane(note, vault_id)) ++
                  [
                    # Only the user's own CRDT clients reach a checkpoint (the
                    # "sync" history actor below). It runs off a timer or a job,
                    # so it cannot tell the web editor from the plugin.
                    embed_actor: Engram.Embedders.UsageLabels.actor_for(actor: "sync"),
                    finalize?:
                      finalize?(note, Keyword.fetch!(opts, :recording), prev, content_hash, m)
                  ]
              )

        changeset =
          note
          |> Note.changeset(Map.put(phase_b, :version, fence_version + 1))
          |> Ecto.Changeset.put_change(:seq, Vaults.next_seq!(vault_id))

        # The snapshot fence applies ALWAYS, and the #902 version CAS is layered
        # on top when the caller captured one. This branch is the most damaging
        # writer in the module — it rewrites content AND crdt_state and then
        # prunes the tail — and `captured` is nil on exactly the legs where that
        # matters most: `CrdtPersistence.unbind/3` (every room exit) and
        # `Workers.CheckpointNote.finalize/1` (every overflow job). Fencing only
        # when `captured` was present left those two writing primary-key-only,
        # so an MCP/REST append committing in the gap was overwritten and its
        # tail rows pruned. #1335.
        fenced_query = snapshot_fence(note_id, note)

        fenced_query =
          if captured, do: where(fenced_query, [n], n.version == ^captured), else: fenced_query

        # update_all does NOT auto-manage timestamps (Repo.update! does), and
        # `updated_at` is never cast into changeset.changes. Set it explicitly,
        # matching every sibling notes update_all, so the row's recency stays
        # truthful for everything that orders/filters on updated_at. (The
        # /api/notes/changes timestamp feed this originally guarded is retired.)
        # `mtime` / `ctime` are virtual (the `*_at` twins are what is stored).
        set =
          changeset.changes
          |> Map.drop([:mtime, :ctime])
          |> Map.put(:updated_at, DateTime.utc_now())
          |> Map.merge(repaired_columns(m))
          # Bookkeeping columns `Note.changeset/2` does not cast.
          |> Map.merge(format_only_columns(opts, note, content_hash))
          |> Map.to_list()

        # After the seq bump, before the write: see `DriftedBody`.
        kept = DriftedBody.keep(drifted)

        written =
          if kept == :ok,
            do: fenced_update_all(fenced_query, note, set: NoteBody.notes_row(set)),
            else: kept

        case written do
          {:error, _} ->
            if job, do: :ok = NoteCommitted.discard!(job)
            {:abort, kept}

          {1, _} ->
            _ = NoteBody.put!({note_id, set})
            pruned = prune_tail(note_id, vault_id, prune)

            # #1710. AFTER the fenced write, in the same transaction: the {0, _}
            # arm below commits the transaction too, so a history step placed
            # before the write would record a version for a save that never
            # happened. `note` is the PRE-write row, so its content_ciphertext
            # is exactly the text this checkpoint replaced. Every edit that
            # reaches a checkpoint is the user's own CRDT clients: actor "sync".
            _ = Revisions.record_write(note, "sync", Keyword.fetch!(opts, :recording))
            :ok = Engram.Notes.WriteMetric.count("checkpoint")

            # The re-derived title rides out for the post-commit name-index
            # announce (a checkpoint broadcasts nothing else that carries it).
            {prev, content_hash, note.path, title, pruned,
             {fanout_state, fanout_head, changeset.changes.seq, note.crdt_generation}}

          {0, _} ->
            # The row advanced since our snapshot — a newer write is already
            # committed. Do NOT prune (its tail rows may be unmerged) and do NOT
            # revert. Discard this write's job and return equal hashes. The
            # caller sees `:stale`; the room timer re-arms a tick on it, which
            # re-reads this row, merges and writes. Nothing else would: a
            # folder rename bumps seq without touching the room, so no edit,
            # and so no tick, follows.
            if job, do: :ok = NoteCommitted.discard!(job)
            fence_missed(note, note_id)
        end
    end
  end

  # A stored canvas repair resets the head marker with its seq.
  defp repaired_columns(%{repaired?: true}), do: %{crdt_head: nil}
  defp repaired_columns(_m), do: %{}

  # `:format_only` (see `checkpoint/5`): the write must replace exactly the
  # stored hash the caller classified, with exactly the canonical text's.
  defp format_only_moved?(opts, prev, content_hash) do
    case Keyword.fetch(opts, :format_only) do
      {:ok, {^prev, ^content_hash}} -> false
      {:ok, _moved} -> true
      :error -> false
    end
  end

  # A format-only write carries each embed stamp that was current at the old
  # hash to the new one, so no reconcile sweep re-embeds the note. A stamp
  # that was already behind stays behind (its pass is still owed). It keeps
  # `updated_at`, which orders the recent notes and is the "updated" date of a
  # note with no date of its own.
  defp format_only_columns(opts, note, content_hash) do
    if Keyword.has_key?(opts, :format_only) do
      for {field, stamp} <- [
            embed_hash: note.embed_hash,
            dense_indexed_hash: note.dense_indexed_hash
          ],
          stamp != nil and stamp == note.content_hash,
          into: %{updated_at: note.updated_at},
          do: {field, content_hash}
    else
      %{}
    end
  end

  # The compaction write's share of the room's frame times: the `*_at` columns
  # and effective dates `Note.changeset/2` derives for them. `[]` when the
  # times add nothing (the common case), so the write is unchanged.
  defp file_times_set(note, opts) do
    case FileTime.advance(note, Keyword.get(opts, :file_times, {nil, nil})) do
      attrs when map_size(attrs) == 0 ->
        []

      attrs ->
        note
        |> Note.changeset(attrs)
        |> Map.fetch!(:changes)
        |> Map.take([:mtime_at, :ctime_at, :eff_updated, :eff_created])
        |> Map.to_list()
    end
  end

  # Every fenced write that matched no row ends here (the materialize,
  # compaction and structural/`.canvas` branches), so `checkpoint_pruning/5`
  # maps them to one result. Equal hashes: nothing to embed or announce.
  # `:not_written` becomes `:stale` (lost a race; the room timer retries). A
  # trashed row misses the fence by design (`deleted_at IS NULL`): that is not a
  # lost race and a retry would only miss again, so it reports `:skipped`.
  defp fence_missed(note, note_id) do
    Logger.info(
      "crdt checkpoint skipped stale write note_id=#{note_id} captured_seq=#{note.seq}",
      Metadata.with_category(:info, :sync, note_id: note_id)
    )

    _ = PreImageFence.report_drift(note_id, :checkpoint)

    {note.content_hash, note.content_hash, note.path, nil,
     if(note.deleted_at, do: :deleted, else: :not_written)}
  end

  defp encode(doc) do
    case Yex.encode_state_as_update(doc) do
      {:ok, s} -> {:ok, s}
      {:error, reason} -> {:error, {:encode_failed, reason}}
    end
  end

  # Never lets a measurement fail the write it is measuring. This sits INSIDE the
  # `with` that persists the checkpoint, and `client_count/1` calls a bang NIF —
  # a raise there would unwind to the function-level rescue, which logs and
  # returns `:ok`, so the caller would see success while `crdt_state` went
  # unpersisted and the tail unpruned. Losing a telemetry sample is the correct
  # trade against losing a checkpoint.
  #
  # `catch :exit` as well as `rescue`: `Yex.encode_state_vector!/1` runs through
  # `Yex.Doc.run_in_worker_process/2`, which GenServer.calls the owner when the
  # doc belongs to ANOTHER process — and a call exits rather than raising, which
  # `rescue` does not catch. Every doc on this path is built by
  # `CrdtBridge.doc_from_state/1` in this process, so the block runs inline and
  # the exit arm is unreachable today. It is here so that stops being an
  # invariant nobody wrote down.
  #
  # Not a silent swallow: both arms log on their own greppable key, WITH the
  # stacktrace location — `safe_reason/1` alone renders most exceptions as bare
  # module names (RuntimeError, which is what the NIF raises, is not in its
  # safe-message list), so without `at=` the line says a failure happened and
  # nothing about where.
  defp emit_doc_stats(%Yex.Doc{} = doc, state, text) do
    do_emit_doc_stats(doc, state, text)
    :ok
  rescue
    e ->
      # safe_reason/1, not Exception.message/1: note content is in scope on this
      # module, and an exception message can carry a row value. Enforced by
      # Engram.Logger.LogCallComplianceTest.
      log_doc_stats_failure(Metadata.safe_reason(e), __STACKTRACE__)
  catch
    :exit, reason ->
      log_doc_stats_failure(Metadata.safe_exit_reason(reason), __STACKTRACE__)
  end

  defp log_doc_stats_failure(reason, stacktrace) do
    Logger.warning(
      "crdt checkpoint_doc telemetry failed err=#{reason} " <>
        "at=#{Metadata.format_location(stacktrace)}",
      Metadata.with_category(:warning, :sync, [])
    )

    :ok
  end

  # NO metadata. note_id / vault_id / user_id are unbounded labels (2026-07-02
  # cardinality audit) — the distribution is the whole answer here.
  defp do_emit_doc_stats(%Yex.Doc{} = doc, state, text) do
    state_bytes = byte_size(state)
    content_bytes = byte_size(text)

    # `:bloat_ratio` is nil, not zeroed and not omitted, for a doc too small to
    # divide by. The reporter skips a nil measurement, so the ratio histogram
    # takes no sample while the byte histograms still take one. Omitting the key
    # is NOT equivalent: the Peep storage adapter records 1 for an absent key,
    # which would file every sub-floor note as a perfect 1.0 ratio. An empty
    # note emits a couple of bytes of Yjs framing over zero content; recorded,
    # that framing reads as tombstone bloat. See `CrdtBloat`.
    measurements = %{
      state_bytes: state_bytes,
      content_bytes: content_bytes,
      client_count: CrdtBridge.client_count(doc),
      bloat_ratio: CrdtBloat.ratio(state_bytes, content_bytes)
    }

    :telemetry.execute(@doc_event, measurements, %{})
  end

  @doc """
  Read the current `notes.version` for a note (tenant-scoped), or nil on any
  failure. Captured by the channel's detached genesis seed BEFORE it builds its
  doc, so the value fences the subsequent checkpoint write
  (`:captured_version`). The room timer no longer needs it: see
  `CrdtCheckpointTimer.do_checkpoint/1`.

  Capturing version before the snapshot closes the dominant snapshot-then-commit
  gap: a commit landing after the read bumps the version, so the CAS aborts. It
  does NOT make a revert impossible — `version` bumps at REST commit while the
  live room doc only converges later at `CrdtDeliver.deliver_out`, so a commit
  inside that narrow commit→deliver window can still be captured-then-overwritten.
  That residual self-heals: deliver_out applies the merged state, which fires
  `update_v1` → a follow-up tick re-checkpoints the merged content.

  Returns nil on read failure, which drops the version CAS — but NOT the fence.
  Since #1360 every checkpoint write path is fenced unconditionally on
  `snapshot_fence/2` (the row's `seq` + `crdt_state_ciphertext` pre-image), and
  the version CAS is layered on top of it. Degrading to nil is therefore safe:
  it is indistinguishable from the unbind path's absent `captured_version`, and
  a transient version-read blip is rare + self-heals on the next tick.
  """
  @spec current_version(String.t(), String.t()) :: integer() | nil
  def current_version(user_id, note_id) do
    case Repo.with_tenant(user_id, fn ->
           Repo.one(
             from(n in Note, where: n.id == ^note_id and n.kind == "note", select: n.version)
           )
         end) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  # Returns max(inserted_at) for all crdt_update_log rows for note_id at this
  # moment, or nil when the log is empty. Uses inserted_at (timestamptz, usec
  # precision) because Postgres does not support max() on UUID columns.
  # The existing index on (note_id, inserted_at) makes this a fast index scan.
  # Called at the START of the checkpoint so the watermark marks the exact
  # boundary the snapshot covers.
  @doc false
  def tail_watermark(note_id, vault_id) do
    CrdtUpdateLog
    |> where([l], l.note_id == ^note_id and l.vault_id == ^vault_id)
    |> select([l], max(l.inserted_at))
    |> Repo.one()
  end

  # Unreadable stored state (#959). Distinct from the generic abort on BOTH
  # channels: its own greppable log key, and its own telemetry phase, so a
  # permanently frozen note is separable from a transient decrypt blip without
  # reading stack traces.
  #
  # The depth read is best-effort. It is diagnostics for an abort that has
  # already happened, so a failure to count must not turn a logged abort into a
  # raised one — nil simply means "depth unknown" and the line still goes out.
  defp report_unreadable_state(user_id, note_id, err) do
    depth = safe_tail_depth(user_id, note_id)
    quarantined = is_integer(depth) and depth >= @quarantine_tail_depth

    # ADDITIVE, never a replacement. Escalation used to swap the phase and the
    # log key, which meant the one alert this change exists to enable ("any
    # unreadable_state in the last 15m") RESOLVED the moment a note got bad
    # enough to cross the threshold, while it was still frozen and still
    # growing. The worst notes went quiet. `:unreadable_state` is therefore
    # emitted for every abort, and `quarantined` is a dimension on it.
    :telemetry.execute(@abort_event, %{count: 1}, %{
      phase: :unreadable_state,
      quarantined: to_string(quarantined)
    })

    Logger.error(
      "crdt_checkpoint_state_unreadable note_id=#{note_id} " <>
        "tail_depth=#{depth || "unknown"} threshold=#{@quarantine_tail_depth} " <>
        "quarantined=#{quarantined} reason=#{Metadata.safe_reason(err)}",
      Metadata.with_category(:error, :sync, note_id: note_id)
    )

    # A SECOND line rather than a different one, for the same reason: a Loki
    # alert on the key above must not stop matching once this one starts.
    if quarantined do
      Logger.error(
        "crdt_checkpoint_quarantine note_id=#{note_id} tail_depth=#{depth} " <>
          "threshold=#{@quarantine_tail_depth} — needs an operator, not another tick",
        Metadata.with_category(:error, :sync, note_id: note_id)
      )
    end
  end

  # Depth is DIAGNOSTICS for an abort that already happened, so it must not be
  # able to escalate that abort into a raise. `Repo.with_tenant/2` RAISES on
  # DBConnection errors rather than returning them, and pool starvation is
  # exactly when mass aborts happen — without the rescue the distinct log key
  # and the telemetry event were both lost into the generic `raised` path,
  # precisely when the signal matters most. nil means "unknown", never zero.
  defp safe_tail_depth(user_id, note_id) do
    case Repo.with_tenant(user_id, fn -> tail_depth(note_id) end) do
      {:ok, n} when is_integer(n) -> n
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # Rows in the note's unfolded tail, CAPPED at the threshold.
  #
  # The uncapped count was a full scan of the very table whose unbounded growth
  # is the failure being measured, re-run every debounce tick, forever, per
  # broken note: the diagnostic scaled with the pathology. The value is only
  # ever compared against `@quarantine_tail_depth`, so counting past it buys
  # nothing. `:count` (count(*)) rather than `:count, :id` keeps it on the
  # (note_id, inserted_at) index instead of forcing heap fetches for a column
  # that index does not cover.
  defp tail_depth(note_id) do
    CrdtUpdateLog
    |> where([l], l.note_id == ^note_id)
    |> select([l], 1)
    |> limit(^(@quarantine_tail_depth + 1))
    |> Repo.all()
    |> length()
  end

  defp interleave_hook(point), do: Engram.InterleaveHook.run(point)

  # Pin the write to the row pre-image this checkpoint derived from. #1335,
  # mirror direction.
  #
  # Both branches above write `crdt_state` and then PRUNE THE TAIL, with what
  # used to be a primary-key-only WHERE. A REST/MCP write committing between
  # this checkpoint's row read and its update therefore had its `crdt_state`
  # overwritten by a union of the PRE-REST row, while `notes.content` kept the
  # REST text: doc and facade diverge, the next bind projects the older doc, and
  # the REST edit reverts on every device — with the tail rows that held it
  # already pruned.
  #
  # `seq` is the always-present half: NOT NULL, and every write that materializes
  # or deletes allocates a fresh one, so it catches those. It is NOT sufficient
  # alone — `BackfillCrdtState` and a sibling compaction both rewrite crdt_state
  # without touching seq, which is exactly why the second half exists.
  #
  # That second half compares `crdt_state_NONCE`, not the ciphertext. The nonce
  # is 12 random bytes regenerated by every single write of the column (the
  # ciphertext cannot change without it), so it discriminates identically while
  # keeping a TOASTed KB-to-MB bytea out of the bind parameters of every
  # compaction checkpoint.
  #
  # Both halves come from the ONE shared fence, `PreImageFence` (also the REST,
  # move and rename writers'): a stateless pre-image is fenced with `IS NULL`,
  # so a writer of ANY kind that read the row before a lineage claim (a
  # compaction that sets state without bumping seq) matches zero rows instead
  # of overwriting the claimed lineage. A row whose body and `notes` nonce have
  # drifted apart is fenced out in both directions; `fence_missed/2` reports
  # that case (`PreImageFence.report_drift/2`) instead of retrying in silence.
  #
  # On a miss we skip WITHOUT pruning. That is the whole safety property: the
  # tail is the only durable copy of anything this doc holds that the newer row
  # does not, so a checkpoint that cannot prove it read the current row must not
  # delete it. The caller gets `:stale` and the room timer retries (re-read,
  # merge, write).
  # `deleted_at IS NULL`: a tick in flight when a delete commits reads the row
  # AFTER the delete's seq bump, so seq alone matches and the checkpoint would
  # materialize, bump seq and enqueue jobs for the trashed note.
  # `Repo.update_all` under a snapshot fence query, repairing a case A drifted row
  # once (`PreImageFence.retry_if_repaired/4`) when it misses.
  defp fenced_update_all(fenced_query, note, opts) do
    PreImageFence.retry_if_repaired(
      note,
      :checkpoint,
      fn -> Repo.update_all(fenced_query, opts) end,
      &match?({0, _}, &1)
    )
  end

  defp snapshot_fence(note_id, %Note{} = note) do
    from(n in PreImageFence.query(note_id, note), where: is_nil(n.deleted_at))
  end

  # `Crypto.encrypt_crdt_state/3` ALWAYS binds the AAD to the row id, so writing
  # crdt_state forces `dek_version` up to the AAD-bound version. On a legacy row
  # that leaves content/title/path/folder/tags bound under the EMPTY AAD while
  # the row claims bound: they never decrypt again, `list_tree_notes` raises
  # through `PathCrypto.decrypt!` so ONE row 500s the WHOLE vault tree, and
  # `AadRebind` (which selects on the legacy version) can no longer see the row
  # to repair it. #1336.
  #
  # `<`, not `!=`: UserDekRotation stamps `user.dek_version + 1`, so a rotated
  # row carries 3, 4, ... and is still AAD-bound. An equality test against 2
  # would treat every rotated user's rows as legacy.
  #
  # Only the branches that write crdt_state WITHOUT re-encrypting the rest need
  # this guard. The materialize branch re-encrypts every envelope, so it migrates
  # the row wholesale and is the one path that may run on a legacy row.
  defp legacy_row?(%Note{dek_version: v}) when is_integer(v),
    do: v < Crypto.row_version_aad_bound()

  # Unknown version => treat as legacy, i.e. SKIP. This is unreachable today
  # (`dek_version` is NOT NULL DEFAULT 1 and the checkpoint always loads a full
  # row), but it is the guard's only safety net, so it has to fail the safe way.
  # `Crypto.row_aad/3` makes the same call: its catch-all reads an unknown
  # version as legacy. Answering `false` here would let a partially-selected
  # `%Note{}` be READ as legacy and WRITTEN as bound — the exact half-migration
  # above. Skipping costs one deferred compaction and cannot lose data.
  defp legacy_row?(_note), do: true

  # Prune the consumed tail-log rows. Two boundary shapes:
  #
  #   * `{:ids, ids}` — delete EXACTLY these rows (detached callers). A concurrent
  #     append is not in the set, so it survives regardless of clock ties; a row
  #     that failed to decrypt was excluded by replay_tail, so it is never pruned
  #     unfolded. This is the #285 root fix.
  #   * `{:watermark, wm}` — delete rows at/below the `inserted_at` watermark
  #     (live-room callers whose doc reflects the whole tail). nil / empty set is
  #     a no-op (nothing folded yet).
  #
  # Runs inside the same `Repo.with_tenant` transaction as the notes UPDATE for
  # atomicity. Returns the ids it was asked to prune (`[]` for a watermark).
  # Chunked: a room that could not checkpoint for a long session holds one id
  # per keystroke, and Postgres caps a statement at 65_535 parameters.
  defp prune_tail(_note_id, _vault_id, {:ids, []}), do: []

  defp prune_tail(note_id, vault_id, {:ids, ids}) do
    for chunk <- Enum.chunk_every(ids, 10_000) do
      CrdtUpdateLog
      |> where([l], l.note_id == ^note_id and l.vault_id == ^vault_id and l.id in ^chunk)
      |> Repo.delete_all()
    end

    ids
  end

  defp prune_tail(_note_id, _vault_id, {:watermark, nil}), do: []

  defp prune_tail(note_id, vault_id, {:watermark, watermark}) do
    CrdtUpdateLog
    |> where(
      [l],
      l.note_id == ^note_id and l.vault_id == ^vault_id and l.inserted_at <= ^watermark
    )
    |> Repo.delete_all()

    []
  end
end
