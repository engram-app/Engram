defmodule Engram.Notes.Identity do
  @moduledoc """
  The only writer of a vault's `filemeta_v0` map from server code.

  This map owns "which note is at which path" — see
  `docs/context/crdt-identity-authority.md` for the decision and what it
  supersedes. `Engram.Workers.ProjectVaultIndex` derives the `notes.path_*`
  columns from it.

  So a server-side rename does not change a path and then tell the index. It
  CLAIMS the path here — that is the commit — and the row is brought into line
  afterwards. The ordering is the entire point: a claim that lands and a row
  that does not converges toward the rename the user asked for, whereas a row
  that moves and a claim that does not gets REVERTED by the next projection run.

  ## The map cannot enforce uniqueness on its own

  `claim/3` refuses a path another note already holds IN THE MAP. That check is
  necessary and not sufficient, because until Engram-obsidian#362 no client
  writes `filemeta_v0`, so in production almost every note has no entry and the
  map cannot see a collision with a ROW.

  Callers must therefore validate against the rows BEFORE claiming
  (`Engram.Notes.claim_rename/5` and the batch/cascade equivalents). Getting
  that wrong is not a stale entry: the claim is durable, the row write then
  fails, and the path becomes permanently unclaimable — every later claim on it
  is refused even though the rows are free, and if the row holding it is ever
  deleted, projection executes the rename the API rejected.

  ## Not best effort

  Every other side effect on the rename path (link rewrites, Qdrant repath,
  broadcasts) is fire-and-forget, because it is derived and can be rebuilt. This
  one is not derived — it IS the record. `claim/3` and `release/3` return errors
  and the caller must fail the operation on one.

  The converse cannot be enforced here: a claim that lands against a row write
  that then fails is durable, because a CRDT op cannot join the transaction the
  row write runs in. Callers narrow that window by validating first, and report
  what is left through `Engram.Notes`' `:orphan_claim` counter rather than
  hiding it.

  ## Call it OUTSIDE a transaction

  `CrdtIndexPersistence.load_doc/2` and `persist_doc/3` go through
  `Repo.with_tenant/2`, which JOINS an in-flight transaction. Claiming inside
  one therefore makes the snapshot write roll back with the caller while the
  live-room write survives — the same call having different durability
  depending on whether the user happens to have a socket open. Callers claim
  before they open their transaction.

  ## Removals are id-keyed, never path-keyed

  Entries are removed by matching `note_id`, not by deleting whatever sits at a
  path. Deleting by path clobbers the entry of whichever OTHER note legitimately
  holds it — and projection triggers exactly that against itself on its chain
  case (note A moving to the path note B is vacating): a path-keyed removal of
  A's old path deletes B's live entry before the fixpoint loop reaches it.

  ## Where it writes

  If the vault's index room is live the update goes through the room, and the
  room's own checkpoint persists it. Otherwise the persisted snapshot is
  rewritten in place.

  Deliberately NOT `ensure_started/2`: `auto_exit` is `:DOWN`-driven, so a room
  started here with no observer would never exit — an immortal orphan per
  rename.

  ## Telemetry

      [:engram, :crdt, :index_claim]
        measurements: %{count: 1, entries: n}
        metadata:     %{op: :claim | :release | :settle | :dedupe,
                        route: :room | :snapshot | :recheck,
                        phase: :ok | :conflict | :rotation | :room_exit |
                               :load_failed | :persist_failed}

  This is the WRITE side of the authority that `CrdtIndexPersistence` and
  `ProjectVaultIndex` read from, and both argue in their own moduledocs that an
  unobserved subsystem is indistinguishable from an idle one. A vault where
  every rename is refused mid-rotation must not look identical to a vault nobody
  renamed.
  """
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata
  alias Engram.Notes.{CrdtIndexDoc, CrdtIndexPersistence, CrdtRoom}

  require Logger

  @event [:engram, :crdt, :index_claim]

  # Tags every server-originated update so a client can tell our writes from
  # another device's, and so the whole batch arrives as ONE transaction.
  @origin "engram_server"

  @typedoc "A path claim: this note now lives here."
  @type claim :: {path :: String.t(), note_id :: String.t()}

  @doc """
  Claim `entries` (`[{path, note_id}]`) for their notes.

  Applied as one Yjs transaction, so a folder cascade or a batch move reaches
  observers as a single update rather than 2N. Any other entry naming one of
  these notes is dropped, which is what makes a claim a MOVE rather than a copy.

  Returns `{:error, :conflict}` if a target path is held by a different note, or
  if two entries in the SAME call name one path — the whole batch is refused
  either way. Remember this only sees the MAP; see "The map cannot enforce
  uniqueness on its own".
  """
  @spec claim(map(), String.t(), [claim()]) :: :ok | {:error, term()}
  def claim(user, vault_id, entries)

  def claim(_user, _vault_id, []), do: :ok

  def claim(user, vault_id, entries) when is_map(user) do
    apply_targets(user, vault_id, Enum.map(entries, fn {path, id} -> {id, path} end), :claim)
  end

  @doc """
  Undo claims of this caller's own: `entries` is `[{note_id, held_path,
  path}]`, and each note moves to `path` only if its entry is STILL at
  `held_path` (the claim being undone). A note whose entry moved since (a
  concurrent rename claimed it elsewhere) is left alone. Compare-and-set per
  entry, in the same one Yjs transaction as `claim/3`.
  """
  @spec unclaim(map(), String.t(), [{String.t(), String.t(), String.t()}]) ::
          :ok | {:error, term()}
  def unclaim(user, vault_id, entries)

  def unclaim(_user, _vault_id, []), do: :ok

  def unclaim(user, vault_id, entries) when is_map(user) do
    targets = Enum.map(entries, fn {id, held, path} -> {id, path, {:if_at, held}} end)
    apply_targets(user, vault_id, targets, :claim)
  end

  @doc """
  Point each note's entry at its COMMITTED row path, but only where this op
  still owns it. `rows_fun` returns `[{note_id, path}]` for the live rows and
  is called INSIDE the index's serialized step (the room's `update_doc`, or
  `fold_roomless/3`'s lock), so its row read is ordered with every other index
  write. `allowed?.(note_id, entry_path)` says whether an entry at that path
  is this op's to move (its claimed path or its pre-op path); an absent entry
  always is.

  Every server claimant runs it after its row transaction, success or failure.
  An entry anywhere else was written by another writer since: a client (whose
  rename projection will move the row) or another server op (which settles
  itself). Leaving it alone is what keeps settle from overwriting a newer
  rename. An entry whose path another note holds in the map is skipped, and
  one that already matches writes nothing.
  """
  @spec settle(map(), String.t(), (-> [{String.t(), String.t()}]), (String.t(), String.t() ->
                                                                      boolean())) ::
          :ok | {:error, term()}
  def settle(user, vault_id, rows_fun, allowed?)
      when is_map(user) and is_function(rows_fun, 0) and is_function(allowed?, 2) do
    apply_targets(user, vault_id, [{:settle, rows_fun, allowed?}], :settle)
  end

  @doc """
  Remove the extra entries of notes the index names at more than one path
  (#3216), keeping the one at the note's COMMITTED row path. `seen` is
  `%{note_id => [path]}`, the entries the caller found; `rows_fun` is
  `settle/4`'s, and is read inside the same serialized step.

  Deletes only, and only what the caller saw: a note is left alone when none
  of its entries is at its row path, when it has one entry by now, or when it
  has an entry the caller did not see (a client claimed it since, and that
  claim may be a rename not projected yet). The kept entry is not rewritten.
  """
  @spec dedupe(map(), String.t(), %{String.t() => [String.t()]}, (-> [{String.t(), String.t()}])) ::
          :ok | {:error, term()}
  def dedupe(user, vault_id, seen, rows_fun)

  def dedupe(_user, _vault_id, seen, _rows_fun) when seen == %{}, do: :ok

  def dedupe(user, vault_id, seen, rows_fun)
      when is_map(user) and is_map(seen) and is_function(rows_fun, 0) do
    apply_targets(user, vault_id, [{:dedupe, seen, rows_fun}], :dedupe)
  end

  @doc """
  Drop every entry naming any of `note_ids` — the note is gone.

  Idempotent: releasing a note with no entries is a no-op, not an error.

  A LOST release is not just noise. The stale entry keeps naming a dead note, so
  `claim/3` refuses that path for every live note forever, even though the rows
  are free — a deleted file becomes a permanent path reservation.
  """
  @spec release(map(), String.t(), [String.t()]) :: :ok | {:error, term()}
  def release(user, vault_id, note_ids)

  def release(_user, _vault_id, []), do: :ok

  def release(user, vault_id, note_ids) when is_map(user) do
    apply_targets(user, vault_id, Enum.map(note_ids, &{&1, :gone}), :release)
  end

  # ONE fallback, never a loop. An earlier shape had `via_room` fall back to
  # `via_snapshot` and `via_snapshot` re-enter `via_room` through
  # `recheck_room`. Against a room that is ALIVE but unresponsive — a
  # `GenServer.call` timeout exits the caller too, it is not only `:noproc` —
  # that recursed without bound, at 5s plus a full snapshot decrypt/re-encrypt
  # per lap. Routing is decided once, here.
  defp apply_targets(user, vault_id, targets, op) do
    # Checked HERE, before routing, not inside the snapshot path. It used to sit
    # in `do_via_snapshot`, which meant it could never fire for a vault with a
    # live index room — i.e. never for a connected user. That is exactly
    # inverted: the gap it exists to expose is "durability differs depending on
    # whether a socket is open", and the room route is the open-socket half.
    warn_if_in_transaction(user, vault_id, op)

    # Gated BEFORE routing, so both routes fail closed. This used to sit only on
    # the snapshot route, on the reasoning that "the room path needs no gate —
    # it only mutates memory, and the room's own checkpoint is already gated."
    # The tail log killed that: a room write now has to become durable through
    # `append_tail`, which is gated, and the checkpoint that was supposed to
    # rescue the in-memory claim afterwards is gated too and runs only at
    # process death. So the ungated room route returned :ok, wrote no tail row,
    # wrote no snapshot, and lost the claim outright when the room drained —
    # while the caller had already committed the notes row against it.
    #
    # Refusing is the documented contract: "a rename during a DEK rotation fails
    # rather than half-applying."
    case rotation_gate(user) do
      :ok ->
        route_targets(user, vault_id, targets, op)

      {:error, :rotation_in_progress} = err ->
        emit(op, :gate, :rotation, targets)
        log(user, vault_id, op, "refused — dek rotation in progress")
        err
    end
  end

  defp route_targets(user, vault_id, targets, op) do
    case :global.whereis_name({:crdt_index, vault_id}) do
      pid when is_pid(pid) ->
        case via_room(pid, vault_id, targets) do
          {:error, {:room_exit, _}} = err ->
            # The room died or stopped answering. Its checkpoint may or may not
            # have run, so the snapshot is the only place left to write.
            emit(op, :room, :room_exit, targets)
            log(user, vault_id, op, "index room unavailable: #{sanitize(err)}")
            via_snapshot(user, vault_id, targets, op)

          # Same treatment, different cause. A remote room whose copy of this
          # module was compiled from different source cannot invoke the closure
          # we shipped it — funs travel as {module, md5, index} — which is live
          # during every rolling deploy. Losing the claim outright over a deploy
          # window is worse than writing the snapshot.
          {:error, :mailbox_empty} ->
            emit(op, :room, :mailbox_empty, targets)
            log(user, vault_id, op, "room gave no answer; falling back to snapshot")
            via_snapshot(user, vault_id, targets, op)

          # The write fun raised inside the room (y_ex >= 0.13 returns it
          # instead of crashing the room; `CrdtRoom.update_doc/3` logged it).
          # `mutate/2` builds every op before it opens the transaction, so a
          # raise here is either before any write or a NIF failure mid-batch.
          # The snapshot write re-applies the WHOLE batch and `recheck_room`
          # re-applies it through the room; see `mutate/2` for what a failure
          # that repeats leaves behind.
          {:error, {:room_raised, _}} = err ->
            emit(op, :room, :room_raised, targets)
            log(user, vault_id, op, "room write raised: #{sanitize(err)}")
            via_snapshot(user, vault_id, targets, op)

          result ->
            emit(op, :room, phase(result), targets)

            case result do
              :ok -> :ok
              other -> log(user, vault_id, op, "room write refused: #{sanitize(other)}")
            end

            result
        end

      # apply_targets/4 checked just now, but only the gate holds a rotation
      # off until the write commits.
      :undefined ->
        gated_snapshot(user, vault_id, targets, op)
    end
  end

  # `update_doc` returns `:ok` and DISCARDS the fun's value, so a refusal has
  # to be posted back out of the room process. Since y_ex 0.13 a fun that
  # raises no longer crashes the room; `CrdtRoom.update_doc/3` logs it and
  # returns `{:error, {:room_raised, tag}}`, never a silent `:ok`.
  #
  # `after 0` is deliberate and is NOT a race: `handle_call({:update_doc, fun})`
  # runs the fun and only then replies, so when `update_doc/2` returns `:ok` the
  # message is already in the mailbox. An earlier version used `after 5_000`,
  # which was unreachable: the enclosing `GenServer.call` has its own 5s timeout
  # and exits first. `:mailbox_empty` after an `:ok` therefore means a y_ex
  # contract change, and should fail loudly rather than masquerade as a slow
  # room.
  defp via_room(room, vault_id, targets) do
    caller = self()
    ref = make_ref()

    write = fn doc -> send(caller, {ref, written(mutate(doc, targets))}) end

    case CrdtRoom.update_doc(room, write, metadata: [vault_id: vault_id]) do
      :ok ->
        receive do
          {^ref, result} -> result
        after
          0 -> {:error, :mailbox_empty}
        end

      {:error, {:room_raised, _}} = err ->
        err
    end
  catch
    # Broad, but never silent — the caller logs `reason` before falling back.
    # This catches `:noproc` (room gone between the lookup and the call) and a
    # `:timeout` from an overloaded or cross-node room. (`mutate/2` raising no
    # longer lands here: y_ex 0.13 returns it from `update_doc/2`, see above.)
    # Those must not be reduced to an anonymous slow request.
    #
    # KNOWN GAP on the timeout case: the room still has our message queued and
    # will apply it later, while we go on to mutate the persisted snapshot. Two
    # divergent decisions from one call, resolved by whichever writes last.
    # Narrowing this needs a claim token y_ex does not offer today.
    :exit, reason ->
      {:error, {:room_exit, reason}}
  end

  # The snapshot path ENCRYPTS, so it carries #1341: `users.encrypted_dek` holds
  # the OLD wrapped dek until `final_flip`, the last rotation phase, so a write
  # landing mid-rotation encrypts under a key that is about to retire and lands
  # on a row the sweep already re-wrapped — unreadable afterwards by anything.
  #
  # Because the claim is the commit, this cannot be skipped-and-continued the
  # way a derived side effect could: half-applying a rename is worse than
  # refusing it.
  #
  # `apply_targets/4` now gates BOTH routes before it picks one, so this is a
  # second line rather than the only one. It is kept because `via_snapshot` is
  # also the fallback target of a room that died mid-write, and a rotation can
  # begin in that window.
  #
  # Matching `:ok` EXPLICITLY, not `_`. This gate stands between a write and
  # permanent unreadability; a future third return from `check_user/1` must
  # break the build here rather than silently open it.
  defp via_snapshot(user, vault_id, targets, op) do
    case rotation_gate(user) do
      :ok ->
        gated_snapshot(user, vault_id, targets, op)

      {:error, :rotation_in_progress} = err ->
        refused(user, vault_id, targets, op, err)
    end
  end

  # A rotation can start between the check and the write.
  defp gated_snapshot(user, vault_id, targets, op) do
    case RotationGate.run(fn -> do_via_snapshot(user, vault_id, targets, op) end) do
      {:error, :rotation_in_progress} = err -> refused(user, vault_id, targets, op, err)
      result -> result
    end
  end

  defp refused(user, vault_id, targets, op, err) do
    emit(op, :snapshot, :rotation, targets)
    log(user, vault_id, op, "refused — dek rotation in progress")
    err
  end

  # Reads the lock fresh: a socket's user struct is from connect time and
  # predates any rotation that started since. Anything that is not a `%User{}`
  # FAILS CLOSED rather than crashing or, worse, proceeding: this gate stands
  # between a write and permanent unreadability, so "I cannot tell whether a
  # rotation is running" must mean "do not write".
  defp rotation_gate(user) when is_struct(user, Engram.Accounts.User) do
    case RotationGate.check(user.id) do
      :ok -> :ok
      {:error, _} -> {:error, :rotation_in_progress}
    end
  end

  defp rotation_gate(_other), do: {:error, :rotation_in_progress}

  defp do_via_snapshot(user, vault_id, targets, op) do
    # fold_roomless owns the load -> mutate -> persist -> PRUNE contract. Doing
    # the first three by hand here is what left folded tail rows behind.
    case CrdtIndexPersistence.fold_roomless(user, vault_id, &mutate(&1, targets)) do
      done when done in [:ok, :unchanged] ->
        emit(op, :snapshot, :ok, targets)
        recheck_room(user, vault_id, targets, op)

      {:error, :conflict} = err ->
        emit(op, :snapshot, :conflict, targets)
        err

      {:error, reason} = err ->
        emit(op, :snapshot, snapshot_phase(reason), targets)
        log(user, vault_id, op, "snapshot write failed: #{sanitize({:error, reason})}")
        err
    end
  end

  # See "Call it OUTSIDE a transaction". No caller should trip this any more, so
  # it is a TRIPWIRE for a future call site rather than a known gap.
  #
  # Getting here used to be routine and the comment named only ONE offender.
  # There were three: `batch_move_folders/4` (which dropped its batch-wide
  # transaction) plus both folder-DELETE paths, `Engram.Folders.delete/4` and
  # `batch_delete_folders/3`, whose releases now go through
  # `Engram.Workers.ReleaseIndexEntries` so they run after the commit instead of
  # inside it. Two more were still live after that: `Engram.Folders.rename/5`
  # (REST, MCP `rename_folder`, the folder-op wire) and `Folders.batch_move/4`
  # claimed from inside their `atomic/2` transaction, once per call on staging.
  # They now claim before it (`Engram.Notes.with_folder_claims/4`).
  #
  # It warns rather than refuses because a write reaching here has already been
  # validated by its caller; refusing would turn a durability question into a
  # failed user operation.
  defp warn_if_in_transaction(user, vault_id, op) do
    if Engram.Repo.in_transaction?() do
      # A DISTINCT event. Folding this into `index_claim` polluted `count` with
      # a non-outcome and zeroed `entries`, so the two measurements disagreed by
      # construction.
      :telemetry.execute([:engram, :crdt, :index_in_transaction], %{count: 1}, %{op: op})
      log(user, vault_id, op, "ran inside a transaction — durability is not guaranteed")
    end

    :ok
  end

  defp snapshot_phase(reason) when reason in [:decrypt_failed, :corrupt_snapshot],
    do: :load_failed

  defp snapshot_phase(_reason), do: :persist_failed

  # Pushes a roomless claim into a room that bound the OLD snapshot while we
  # were between our read and our write, so the room's clients see it now
  # rather than at the next bind. The claim itself is already durable: the
  # room's folds merge the stored snapshot instead of replacing it, and bind
  # re-reads the snapshot after its replay (#2306). Re-applying is safe
  # because `mutate` is idempotent (it asserts "this id lives at this path").
  #
  # The result is DISCARDED on purpose. The snapshot write already succeeded, so
  # the claim is durable and the caller must not be told it failed; a refusal
  # here means a client wrote a competing entry, which projection reconciles.
  # Returning it would also mean reporting failure after committing.
  defp recheck_room(user, vault_id, targets, op) do
    case :global.whereis_name({:crdt_index, vault_id}) do
      pid when is_pid(pid) ->
        result = via_room(pid, vault_id, targets)

        # A DISTINCT event, not another `index_claim`. `do_via_snapshot` already
        # emitted the outcome for this claim; counting again here made a single
        # logical claim register 2-4 times, and made a `phase` breakdown report
        # the same claim as both :ok and :conflict.
        :telemetry.execute(
          [:engram, :crdt, :index_recheck],
          %{count: 1},
          %{op: op, phase: phase(result)}
        )

        case result do
          :ok -> :ok
          other -> log(user, vault_id, op, "recheck after snapshot write: #{sanitize(other)}")
        end

        :ok

      :undefined ->
        :ok
    end
  end

  # ONE Yjs transaction for the whole batch: without it every `set`/`delete`
  # auto-commits and a 200-note folder cascade broadcasts ~400 frames, letting an
  # observer read the map with a note deleted from its old path and not yet set
  # at its new one.
  #
  # Every op is computed BEFORE the transaction opens. Since y_ex 0.13 a
  # transaction commits in `after`, so a raise inside it would commit and
  # broadcast the ops applied so far. Building the list first leaves only the
  # `Yex.Map` NIF calls inside. A NIF failure mid-batch that is transient
  # converges: the room route falls back to the snapshot write, whose fold
  # re-applies the whole batch, and `recheck_room` re-applies it through the
  # room. A failure that repeats on the same op cannot converge, which is why
  # each target SETS its new path before it DELETES the old ones (see
  # `target_ops/3`): stopping between the two leaves the note claimed at both
  # paths, a duplicate the next claim's `stale_entries/3` removes, rather than
  # claimed nowhere.
  # `:unchanged` when nothing differs: `fold_roomless/3` then persists nothing,
  # and the room writes no Yjs update (`written/1` reports it as `:ok`).
  defp mutate(doc, targets) do
    map = Yex.Doc.get_map(doc, CrdtIndexDoc.map_name())
    current = Yex.Map.to_map(map)
    by_note = entries_by_note(current)
    targets = Enum.flat_map(targets, &resolve(&1, current, by_note))

    case refusal(current, targets) do
      nil ->
        case Enum.flat_map(targets, &target_ops(&1, current, by_note)) do
          [] ->
            :unchanged

          ops ->
            Yex.Doc.transaction(doc, @origin, fn ->
              Enum.each(ops, fn
                {:delete, key} -> Yex.Map.delete(map, key)
                {:set, key, value} -> Yex.Map.set(map, key, value)
              end)
            end)

            :ok
        end

      _path ->
        {:error, :conflict}
    end
  end

  defp written(:unchanged), do: :ok
  defp written(result), do: result

  # unclaim/3's compare-and-set, read inside the same room transaction as the
  # write: kept only while the note's entry is still at the held path.
  defp resolve({note_id, path, {:if_at, held}}, current, _by_note) do
    case Map.get(current, held) do
      %{"note_id" => ^note_id} -> [{note_id, path}]
      _ -> []
    end
  end

  # settle/4: the committed rows, read here, inside the serialized step. Only
  # entries this op still owns move; a path another note holds in the map is
  # skipped rather than refusing the rest.
  defp resolve({:settle, rows_fun, allowed?}, current, by_note) do
    for {note_id, path} <- rows_fun.(),
        owned?(by_note, note_id, allowed?),
        match?(%{"note_id" => ^note_id}, Map.get(current, path)) or
          not Map.has_key?(current, path),
        do: {note_id, path}
  end

  defp resolve({:dedupe, seen, rows_fun}, _current, by_note) do
    for {note_id, path} <- rows_fun.(),
        paths = for({key, _value} <- Map.get(by_note, note_id, []), do: key),
        length(paths) > 1,
        path in paths,
        paths -- Map.get(seen, note_id, []) == [],
        do: {note_id, {:keep, path}}
  end

  defp resolve(target, _current, _by_note), do: [target]

  defp owned?(by_note, note_id, allowed?) do
    case Map.get(by_note, note_id, []) do
      [] -> true
      entries -> Enum.all?(entries, fn {key, _value} -> allowed?.(note_id, key) end)
    end
  end

  # A claim is refused when the path is held by a note OUTSIDE this batch, or
  # when two entries INSIDE it name the same path. Both produce the same
  # unrecoverable state if allowed through.
  #
  # Displacing deadlocks: the loser's entry is overwritten, leaving it
  # unclaimed — and projection is additive-corrective, so it never acts on a
  # note the map does not mention. The loser's ROW therefore never moves, never
  # releases the row-level unique constraint it holds, and the winner can never
  # derive either. Both notes stuck, permanently.
  #
  # The intra-batch half is not hypothetical: `batch_move_notes/4` moving two
  # same-basename notes from different folders into one target generates exactly
  # it, and the row-level `{:conflict, id}` backstop cannot undo a claim.
  defp refusal(current, targets) do
    occupied_by_another(current, targets) || duplicate_target(targets)
  end

  defp occupied_by_another(current, targets) do
    Enum.find_value(targets, fn
      {_note_id, :gone} ->
        nil

      {_note_id, {:keep, _path}} ->
        nil

      {note_id, path} ->
        case Map.get(current, path) do
          %{"note_id" => held} when held != note_id -> path
          _ -> nil
        end
    end)
  end

  defp duplicate_target(targets) do
    targets
    |> Enum.flat_map(fn
      {_note_id, :gone} -> []
      {_note_id, {:keep, _path}} -> []
      {_note_id, path} -> [path]
    end)
    |> Enum.frequencies()
    |> Enum.find_value(fn {path, count} -> if count > 1, do: path end)
  end

  # note_id => every entry naming it, in map order, built ONCE per batch.
  # Scanning `current` per target made a batch O(targets x entries): a 15k-id
  # release against a 15k-entry index is ~225M compares inside the room
  # process, well past the 5s `GenServer.call` a room write runs under. A
  # non-map value never matches, so a malformed entry is left alone rather than
  # crashing a rename.
  defp entries_by_note(current) do
    current
    |> Enum.filter(&match?({_key, %{"note_id" => _}}, &1))
    |> Enum.group_by(fn {_key, %{"note_id" => id}} -> id end)
  end

  # dedupe/4: deletes only. The kept entry stays as the client wrote it, where
  # a claim would carry the retired entry's fields onto it.
  defp target_ops({note_id, {:keep, path}}, _current, by_note) do
    for {key, _value} <- stale_entries(by_note, note_id, path), do: {:delete, key}
  end

  # Every entry naming this note EXCEPT one already at its target path.
  defp target_ops({note_id, path}, current, by_note) do
    stale = stale_entries(by_note, note_id, path)
    deletes = Enum.map(stale, fn {key, _value} -> {:delete, key} end)

    # Set FIRST (see `mutate/2`). Same final state either way: `stale` never
    # contains `path`, so no delete below can remove the entry just set.
    value = path != :gone && entry(current, stale, path, note_id)

    cond do
      path == :gone -> deletes
      # Already there with the same fields: no write (a settle in the common,
      # non-racing case, or a repeated claim).
      Map.get(current, path) == value -> deletes
      true -> [{:set, path, value} | deletes]
    end
  end

  defp stale_entries(by_note, note_id, path) do
    by_note |> Map.get(note_id, []) |> Enum.reject(fn {key, _value} -> key == path end)
  end

  # Carry the moved entry's other fields across. The doc shape is
  # `path -> %{note_id, type, hash}` and only `note_id` is ours to assert, so
  # synthesizing a fresh single-field map would silently drop a `hash` the
  # client wrote — invisible today because nothing reads it, and a real
  # regression once Engram-obsidian#362/#363 does.
  #
  # The fields travel WITH the note, so they come from the entry being retired,
  # not from whatever happens to sit at the destination.
  defp entry(current, stale, path, note_id) do
    carried =
      case stale do
        [{_key, value} | _] -> value
        [] -> Map.get(current, path)
      end

    carried = if is_map(carried), do: carried, else: %{}
    Map.put(carried, "note_id", note_id)
  end

  defp phase(:ok), do: :ok
  defp phase({:error, :conflict}), do: :conflict
  defp phase({:error, :mailbox_empty}), do: :mailbox_empty
  defp phase({:error, {:room_exit, _}}), do: :room_exit
  defp phase({:error, {:room_raised, _}}), do: :room_raised
  # Only reached from the snapshot route; the room route's shapes are all
  # matched above. Labelling a room failure `:persist_failed` sent an operator
  # hunting a DB or encryption fault on a path that never touched the snapshot.
  defp phase({:error, _}), do: :persist_failed

  defp emit(op, route, phase, targets) do
    :telemetry.execute(
      @event,
      %{count: 1, entries: length(targets)},
      %{op: op, route: route, phase: phase}
    )

    :ok
  end

  # Reduce a failure to a bounded TAG before it reaches a log message.
  #
  # `inspect(exit_reason)` is not safe here. `mutate/2` calls Yex.Map.set/delete
  # with the plaintext path as an argument, and those are NIF-backed: a :badarg
  # puts the full argument list in the top stacktrace frame, so inspecting the
  # exit reason would render the path itself. `RedactFilter` scrubs metadata but
  # explicitly NOT `event.msg`, so that lands in Loki in cleartext. A Postgrex
  # error would likewise inspect the encrypted snapshot blob as a bind param.
  defp sanitize({:error, {:room_exit, {:timeout, _}}}), do: "room_exit:timeout"
  defp sanitize({:error, {:room_exit, :noproc}}), do: "room_exit:noproc"
  defp sanitize({:error, {:room_exit, _}}), do: "room_exit:other"
  defp sanitize({:error, reason}) when is_atom(reason), do: to_string(reason)
  defp sanitize({:error, {tag, _, _}}) when is_atom(tag), do: to_string(tag)
  defp sanitize({:error, {tag, _}}) when is_atom(tag), do: to_string(tag)
  defp sanitize(_), do: "unknown"

  # Never the path: `RedactFilter` scrubs metadata but explicitly NOT
  # `event.msg`. Same rule as `ProjectVaultIndex`.
  defp log(user, vault_id, op, message) do
    Logger.warning(
      "crdt index #{op} #{message}",
      Metadata.with_category(:warning, :sync, user_id: user.id, vault_id: vault_id)
    )

    :ok
  end
end
