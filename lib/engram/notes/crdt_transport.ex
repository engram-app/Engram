defmodule Engram.Notes.CrdtTransport do
  @moduledoc """
  REST transport for Yjs update bytes over the canonical server Y.Doc.

  Phase 1 of the single-authority sync redesign (spec 2026-07-09). Provides the
  same lossless-merge apply path the `crdt:` channel uses, but over REST, so a
  client can flush queued CRDT ops when the channel is down and pull deltas for
  cold notes. No client consumes these yet.

  Writes go through the canonical `:global` `SharedDoc` room (its persistence
  callback encrypts + logs the update). Reads rebuild the doc read-only from the
  persisted snapshot + tail. Never span-diffs, never applies a base_hash CAS.
  """
  import Bitwise
  import Ecto.Query

  alias Engram.{Crypto, Native, Notes, Repo}
  alias Engram.Crypto.RotationGate
  alias Engram.Logger.Metadata

  alias Engram.Notes.{
    CrdtBridge,
    CrdtGeneration,
    CrdtPersistence,
    CrdtRegistry,
    CrdtRoom,
    Note,
    NoteBody
  }

  require Logger

  @doc """
  THE head marker: the doc's state vector through `vector_head/1`.

  The vector is hashed with its clients sorted, because yrs encodes them in
  hash-table order, which for colliding client ids is the order the updates
  were applied: two rebuilds of one state could hash differently. A one-client
  doc hashes exactly as the raw vector did before.
  """
  @spec head_marker(Yex.Doc.t()) :: String.t()
  def head_marker(doc) do
    {:ok, head} = vector_head(Yex.encode_state_vector!(doc))
    head
  end

  @doc """
  The head marker of a v1 state vector: sha256 of it re-encoded with its
  clients sorted, url-safe base64 without padding (`Engram.Native.yjs_sv_head/1`).
  Equal to a note's `crdt_head` exactly when the vector is the note's state
  vector at the time that head was stored. `:error` for bytes that are not one
  well-formed vector. Safe on client bytes.
  """
  @spec vector_head(binary()) :: {:ok, String.t()} | :error
  def vector_head(sv) when is_binary(sv), do: Native.yjs_sv_head(sv)

  @doc """
  Return the Yjs update the client is missing plus the current head marker.

  `since_sv == nil` returns the full state; otherwise the delta after the
  client's state vector (`Yex.encode_state_as_update(doc, since_sv)`).

  A `since_sv` that is valid base64 but not a real Yjs state vector (the
  controller only checks base64-ness) can hit the NIF in two different ways,
  confirmed empirically: most malformed byte sequences make it return
  `{:error, {:encoding_exception, _}}`, which we map to `{:error, :bad_since}`
  below — BUT a small, easily-crafted subset (e.g. `<<128, 128, 128, 128,
  15>>`, 5 bytes) decodes as a ~2^31-entry state vector and makes the NIF
  request a ~150 GB allocation. Rust's default OOM handler for that doesn't
  panic (catchable); it calls `abort()`, which kills the ENTIRE BEAM VM
  process — every user, every connection, not just this request. No
  try/rescue in Elixir can intercept an abort(). `plausible_state_vector?/1`
  rejects implausible shapes BEFORE the bytes ever reach the NIF, which is
  the only place this can actually be stopped.
  """
  @spec read_delta(map(), map(), String.t(), binary() | nil) ::
          {:ok, %{update: binary(), head: String.t(), generation: non_neg_integer()}}
          | {:error, :not_found | :bad_since | :unreadable | term()}
  def read_delta(user, vault, note_id, since_sv) do
    # `generation`: the lineage the bytes are, read in the same row read as
    # the state (`CrdtGeneration`). A caller must not hand them to a client
    # of another generation.
    with {:ok, doc, generation} <- load_doc_gen(user, vault, note_id) do
      case encode_update(doc, since_sv) do
        {:ok, update} ->
          {:ok, %{update: update, head: head_marker(doc), generation: generation}}

        {:error, _} ->
          {:error, :bad_since}
      end
    end
  end

  @doc """
  Does the note hold content a client whose state vector is `base_sv` never
  saw? The guard on a delete that may have waited offline for days
  (Engram-obsidian#745): deleting a note another device edited since would
  silently lose that edit.

  True when the diff against `base_sv` carries any struct, i.e. the server
  has an insert the client lacks. A client AHEAD of the server (its own
  unsent edits) is not stale. A pure text deletion elsewhere advances no
  state vector, so it reads as seen; deleting the note then loses nothing
  this client did not see. Reuses `read_delta/4`'s diff and its guard against
  crafted vectors, so an implausible one is `{:error, :bad_since}`.
  """
  @spec unseen_by?(map(), map(), String.t(), binary()) ::
          {:ok, boolean()} | {:error, :not_found | :bad_since | :unreadable | term()}
  def unseen_by?(user, vault, note_id, base_sv) do
    with {:ok, %{update: diff}} <- read_delta(user, vault, note_id, base_sv) do
      # An update opens with varUint(number of clients with structs in it).
      {:ok, match?({:ok, n, _} when n > 0, read_leb128_varuint(diff))}
    end
  end

  @doc """
  What a client whose delete was refused needs to decide whether to send it
  again (Engram#3229): `state_vector` of the note's doc as it is now, and
  `unsaved_edits`, whether the log holds edits no checkpoint has written to
  the row. The row shows no sign of those: `updated_at` is still the old one,
  and the feed already mixes their text into `content`.

  Read it BEFORE the row that goes with it. Then an edit and its checkpoint in
  between show as a newer `updated_at`; read after, their vector would come
  with the older date, and the client would delete an edit it never showed.

  `{:ok, map}`, or `{:error, :not_found | :unreadable}`, or the error of a
  key that does not load.
  """
  def delete_retry_base(user, vault, note_id) do
    with {:ok, doc, _generation, tail} <- load_doc_tail(user, vault, note_id) do
      {:ok, %{state_vector: Yex.encode_state_vector!(doc), unsaved_edits: tail != []}}
    end
  end

  defp encode_update(doc, nil), do: Yex.encode_state_as_update(doc)

  defp encode_update(doc, sv) do
    if plausible_state_vector?(sv) do
      Yex.encode_state_as_update(doc, sv)
    else
      {:error, :implausible_state_vector}
    end
  end

  @doc """
  True when `sv` is a plausibly-sized y-protocols v1 state vector: the
  declared client count is backed by enough remaining bytes (2 per client).
  Guards y_ex against a crafted vector whose count would size a huge
  allocation (P0 #989). Rules in native/engram_native/src/yjs_bounds.rs.
  """
  @spec plausible_state_vector?(binary()) :: boolean()
  def plausible_state_vector?(sv), do: Engram.Native.yjs_sv_ok?(sv)

  @doc """
  True when a client's Yjs sync frame is safe to hand to y_ex. Every entry
  point that takes client Yjs bytes calls this first (the channel's
  `guard_frame/1`, the genesis seed, the index room).

  A step1 carries a state vector (checked as `plausible_state_vector?/1`);
  a step2 or update carries an update, walked in full in Rust
  (`Engram.Native.yjs_frame_ok?/1`): every count must be backed by the bytes
  left and `Any` nesting is capped, because yrs sizes buffers from wire
  counts and recurses per nesting level, and either can end the whole BEAM
  before any decode error. Awareness frames are bounded the same way. A sync
  or awareness frame that does not walk cleanly fails closed; other message
  types pass.
  """
  @spec safe_wire_frame?(binary()) :: boolean()
  def safe_wire_frame?(frame), do: Engram.Native.yjs_frame_ok?(frame)

  @doc """
  `safe_wire_frame?/1` for a bare update or stored state, outside any frame.
  """
  @spec safe_update?(binary()) :: boolean()
  def safe_update?(update) when is_binary(update),
    do: safe_wire_frame?(<<0, 2>> <> leb128(byte_size(update)) <> update)

  defp leb128(n) when n < 0x80, do: <<n>>

  defp leb128(n),
    do: <<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>> <> leb128(Bitwise.bsr(n, 7))

  # LEB128 varuint reader, capped at 10 continuation bytes (enough for any
  # 64-bit value) so a run of 0x80 bytes can't loop unbounded either.
  # Public (@doc false) so CrdtBridge.client_count/1 shares the bounded
  # decoder instead of keeping its own unbounded reimplementation.
  @max_varuint_bytes 10
  @doc false
  @spec read_leb128_varuint(binary()) :: {:ok, non_neg_integer(), binary()} | :error
  def read_leb128_varuint(bin), do: read_leb128_varuint(bin, 0, 0, @max_varuint_bytes)

  defp read_leb128_varuint(_bin, _acc, _shift, 0), do: :error
  defp read_leb128_varuint(<<>>, _acc, _shift, _budget), do: :error

  defp read_leb128_varuint(<<byte, rest::binary>>, acc, shift, budget) do
    value = bor(acc, bsl(band(byte, 0x7F), shift))

    if band(byte, 0x80) == 0 do
      {:ok, value, rest}
    else
      read_leb128_varuint(rest, value, shift + 7, budget - 1)
    end
  end

  @doc """
  Apply a Yjs update to the canonical server doc through its live room.

  Idempotently starts the `:global` room, applies the update inside it (the
  room's persistence callback encrypts + appends it to the tail log and
  fastlanes it to live observers), and returns the new head marker.

  A malformed update yields `{:error, :invalid_update}` and mutates nothing.

  `generation` is the lineage the update is (`CrdtGeneration`, the client's
  `gen`); a room of another generation refuses it, inside the room.

  `source` is attached to the room_start telemetry so a room allocated by this
  path is attributable in `engram_prom_ex_crdt_room_start_total` rather than
  landing in `:unknown` — the question #1493 is actually about.
  """
  @spec apply_update(
          map(),
          map(),
          String.t(),
          binary(),
          atom(),
          {DateTime.t() | nil, DateTime.t() | nil},
          non_neg_integer()
        ) ::
          {:ok, %{head: String.t()}}
          | {:error,
             :not_found
             | :invalid_update
             | :note_too_large
             | :missing_dependencies
             | :room_unavailable
             | :rotation_in_progress
             | {:lineage_stale, non_neg_integer()}}
  def apply_update(
        user,
        vault,
        note_id,
        update,
        source \\ :unknown,
        times \\ {nil, nil},
        generation \\ 0
      ) do
    # No separate existence check: a cold room's bind/3 reads the note and
    # refuses one outside this vault, or deleted ({:error, :not_found}), and a
    # running room is checked for its owner inside the apply.
    #
    # ensure_observed (not ensure_started): registers THIS process (the
    # per-request caller) as a SharedDoc observer so the room's lifetime is
    # bounded by ours. auto_exit is :DOWN-driven — a room started via
    # ensure_started has no observer and never reaps, leaking an immortal
    # :global room + linked CrdtCheckpointTimer per distinct note_id POSTed
    # here. With an observer, when this process exits (end of request, or
    # here in tests, the spawned caller), the room checkpoints and exits
    # unless a live channel is also observing it.
    #
    # `_as_owner`: a running room of another tenant is refused before this
    # process observes it, not only inside the apply.
    with {:ok, room} <-
           CrdtRegistry.ensure_observed_as_owner(user.id, vault.id, note_id, source),
         {:ok, head} <-
           apply_in_room(room, {user.id, vault.id}, note_id, update, {times, generation}) do
      {:ok, %{head: head}}
    else
      {:error, reason}
      when reason in [:not_found, :invalid_update, :note_too_large, :missing_dependencies] ->
        {:error, reason}

      # The room's doc is another lineage than the update (`CrdtGeneration`).
      {:error, {:lineage_stale, _current}} = stale ->
        stale

      # A key rotation refuses the append: the client waits it out, a new
      # handshake would be refused too.
      {:error, :append_failed} ->
        if RotationGate.check(user.id) == {:error, :rotation_in_progress},
          do: {:error, :rotation_in_progress},
          else: {:error, :room_unavailable}

      # ensure_started failure, or a room that timed out / died mid-apply.
      {:error, _reason} ->
        {:error, :room_unavailable}
    end
  end

  # Apply `update` to the room's doc and read the resulting head marker in the
  # SAME synchronous in-room call, so a successful return is confirmed (never a
  # false :ok from a raced timeout) and we never touch a possibly-dead pid
  # afterwards. A malformed update yields {:error, :invalid_update}; a timed-out
  # or gone room yields {:error, :room_unavailable}. Mirrors the benign-exit
  # tolerance of CrdtDeliver.room_apply/3 but, unlike that fire-and-forget path,
  # REPORTS failures instead of swallowing them — this is a write contract, not
  # best-effort delivery.
  @spec apply_in_room(
          pid(),
          {String.t(), String.t()},
          String.t(),
          binary(),
          {{DateTime.t() | nil, DateTime.t() | nil}, non_neg_integer()}
        ) ::
          {:ok, String.t()}
          | {:error,
             :not_found
             | :invalid_update
             | :note_too_large
             | :missing_dependencies
             | :room_unavailable
             | :append_failed
             | {:lineage_stale, non_neg_integer()}}
  defp apply_in_room(room, owner, note_id, update, times) do
    parent = self()
    ref = make_ref()

    # An explicit `try` rather than the function-level form: `ref` has to be in
    # scope in the catch clauses so they can drain a reply the room already
    # sent. The function-level `catch` cannot see body bindings at all, which is
    # what silently made that drain impossible to write.
    try do
      # A raise in the room returns `{:error, {:room_raised, _}}` (already
      # logged) before any reply was sent, so drain_reply/1 below answers it.
      _ = apply_in_room_call(room, parent, ref, owner, update, times)

      # Acknowledge only once the room's tail append committed: a success here
      # lets the client drop its queued copy.
      with {:ok, _head} = ok <- drain_reply(ref),
           :ok <- confirm_appended(room),
           do: ok
    catch
      :exit, {:noproc, _} ->
        drain_reply(ref)

      :exit, {:normal, _} ->
        drain_reply(ref)

      :exit, {:shutdown, _} ->
        drain_reply(ref)

      :exit, reason ->
        Logger.error(
          "crdt transport room apply exited",
          Metadata.with_category(:error, :sync,
            note_id: note_id,
            reason: Metadata.safe_exit_reason(reason)
          )
        )

        drain_reply(ref)
    end
  end

  defp apply_in_room_call(room, parent, ref, {user_id, vault_id}, update, {{m, c}, generation}) do
    # SharedDoc.update_doc is a synchronous GenServer.call: the fun runs to
    # completion inside the room before this returns, so the {ref, result}
    # message is already in our mailbox when we receive it.
    #
    # NO explicit timeout here, deliberately, even though the channel waits on
    # this with a budget of its own (`CrdtChannel.@room_free_apply_ms`). A
    # `GenServer.call` timeout is a CALLER-side give-up, not a cancellation: the
    # room still holds the message and still runs the fun. So a short inner
    # bound cannot deliver the thing it looks like it delivers, and it costs two
    # live defects.
    #
    # First, it manufactures the failure it claims to prevent. An apply that
    # completes at 2.5s inside a 3s outer budget is a correct SUCCESS today; cap
    # the inner call at 2s and the same apply answers `doc_update_failed` while
    # the write lands anyway — and the client's fallback is a full room
    # handshake, allocating the room this frame exists to avoid, precisely when
    # the node is already slow.
    #
    # Second, it can LOSE the write. `update_doc` is a call, and y_ex drains the
    # doc monitor's `{:update_v1, ...}` self-send only from its two
    # `handle_cast` clauses ("Process update messages immediately"), never from
    # `handle_call`. So `update_v1` sits at the room's mailbox TAIL. If the
    # applier task has already exited on the inner timeout, its `:DOWN` is
    # queued AHEAD of that self-send: the room removes its last observer, hits
    # `auto_exit`, and stops with the tail-WAL append unprocessed. Nothing
    # reaches `crdt_update_log`, and `CheckpointNote` — which rebuilds from
    # snapshot + tail-log and cannot see the in-memory doc — has no row to
    # replay. `CheckpointGate`'s loss-free claim assumes every applied update
    # has a WAL row; this is the path where it does not.
    #
    # The outer `Task.yield` already bounds the channel, which is the process
    # that actually needs bounding.
    #
    # A raise inside the fun comes back as `{:error, {:room_raised, _}}`
    # (logged by CrdtRoom) before the fun sent anything, so `drain_reply/1`
    # answers `:room_unavailable` and the client resends.
    CrdtRoom.update_doc(room, fn doc ->
      # The generation check runs here, in the room, atomically with the
      # apply: an update of another lineage never enters the doc.
      result =
        with true <- CrdtPersistence.owned_by?(user_id, vault_id) || {:error, :not_found},
             :ok <- CrdtGeneration.check(generation, CrdtGeneration.room_generation()),
             true <- CrdtBridge.fits?(doc, update) || {:error, :note_too_large} do
          apply_checked(doc, update)
        end

      _ = with {:ok, _} <- result, do: CrdtPersistence.put_file_times(m, c)

      send(parent, {ref, result})
      :ok
    end)
  end

  @doc """
  Hands the room the file times a frame carried (validated `DateTime`s or nil),
  for its next checkpoint to write. One in-room call, no DB.
  """
  @spec put_file_times(pid(), DateTime.t() | nil, DateTime.t() | nil) :: :ok
  def put_file_times(room, m, c) do
    _ = CrdtRoom.update_doc(room, fn _doc -> CrdtPersistence.put_file_times(m, c) end)
    :ok
  catch
    :exit, _ -> :ok
  end

  # A delivery diffed against a state vector the doc no longer has (a stored
  # lineage the client never saw) has missing dependencies, and
  # yrs parks those structs as pending instead of applying them. Acknowledged,
  # the client would drop an edit the server does not hold; refused, it
  # resends its full state, which carries its own dependencies. Pending
  # structs never leave the doc: a state encode (the checkpoint) and the update
  # event (the tail append) both carry only integrated ones, so refusing after
  # the apply keeps nothing of them, and costs nothing on the common path.
  defp apply_checked(doc, update) do
    before = pending(doc)

    cond do
      Yex.apply_update(doc, update) != :ok -> {:error, :invalid_update}
      pending(doc) not in [before, {nil, nil}] -> {:error, :missing_dependencies}
      true -> {:ok, head_marker(doc)}
    end
  end

  @doc """
  True only when `update` would change NOTHING in the note's persisted doc
  (snapshot + tail), so a caller may drop it without starting a room (#658).

  Not a state-vector comparison: a delete-only update leaves the state vector
  where it was, so that check would call a real deletion "covered" and lose it.
  The fingerprint is state vector + delete set + pending structs. Any error, or
  any doubt, answers `false`: the caller then applies, which is idempotent, so
  the only cost of a wrong `false` is a room this check meant to save.
  """
  @spec covered?(map(), map(), String.t(), binary(), non_neg_integer()) :: boolean()
  def covered?(user, vault, note_id, update, generation \\ 0) do
    # Only a doc of the update's own lineage can prove it covered: against
    # another lineage the answer is "no", and the apply's fence refuses it.
    case load_doc_gen(user, vault, note_id) do
      {:ok, doc, ^generation} ->
        before = fingerprint(doc)
        Yex.apply_update(doc, update) == :ok and fingerprint(doc) == before

      _ ->
        false
    end
  rescue
    # ponytail: fail toward applying, never toward dropping.
    _ -> false
  end

  @doc """
  `apply_update/5`, skipped when `covered?/4` proves the update changes nothing:
  `{:ok, :covered}` then, and no room is started (#658).
  """
  @spec apply_unless_covered(map(), map(), String.t(), binary(), atom(), non_neg_integer()) ::
          {:ok, :covered | %{head: String.t()}} | {:error, term()}
  def apply_unless_covered(user, vault, note_id, update, source, generation \\ 0) do
    if covered?(user, vault, note_id, update, generation),
      do: {:ok, :covered},
      else: apply_update(user, vault, note_id, update, source, {nil, nil}, generation)
  end

  # Encoding the diff against the doc's OWN state vector carries no structs,
  # only the full delete set.
  defp fingerprint(doc) do
    sv = Yex.encode_state_vector!(doc)
    {sv, Yex.encode_state_as_update!(doc, sv), pending(doc)}
  end

  defp pending(doc) do
    {:ok, structs} = Yex.Doc.get_pending_update(doc)
    {:ok, ds} = Yex.Doc.get_pending_ds(doc)
    {structs, ds}
  end

  @doc """
  Returns once `room` has appended every update it applied before this call to
  the tail log, so the caller may acknowledge them.

  The room appends in `CrdtPersistence.update_v1/4`, which y_ex (0.14) runs
  at the end of the callback that made the change (after an `update_doc`
  call's reply), before the room takes its next message. So this call
  returns after it. `{:error, :append_failed}` means an append of this room
  failed and no checkpoint has committed the doc since, so this update may not
  be durable; `{:error, :room_unavailable}` that the room died or did not
  answer in `timeout`. Retrying is safe: Yjs updates are idempotent.
  """
  @spec confirm_appended(pid(), timeout()) :: :ok | {:error, :append_failed | :room_unavailable}
  def confirm_appended(room, timeout \\ 5_000) do
    parent = self()
    ref = make_ref()

    try do
      # A raise is logged by CrdtRoom; nothing was sent, so drain_confirm/1
      # answers `:room_unavailable`.
      _ =
        CrdtRoom.update_doc(
          room,
          fn _doc -> send(parent, {ref, CrdtPersistence.append_failures() > 0}) end,
          timeout: timeout
        )

      drain_confirm(ref)
    catch
      :exit, _ -> drain_confirm(ref)
    end
  end

  defp drain_confirm(ref) do
    receive do
      {^ref, false} -> :ok
      {^ref, true} -> {:error, :append_failed}
    after
      0 -> {:error, :room_unavailable}
    end
  end

  # The in-room fun sends `{ref, result}` BEFORE returning, and gen_server sends
  # its own call reply only after `handle_call` returns — so on a room that dies
  # in that gap the apply may have SUCCEEDED with its head already in our
  # mailbox. That message is a plain send to a raw pid with a plain `make_ref()`,
  # not a call alias, so nothing discards it. The `catch` is function-level and
  # unwinds past the receive, so every exit clause has to drain before it can
  # honestly answer `:room_unavailable` — otherwise proof of a completed write
  # sits unread while we report failure.
  defp drain_reply(ref) do
    receive do
      {^ref, result} -> result
    after
      0 -> {:error, :room_unavailable}
    end
  end

  @doc """
  Rebuild a note's doc once, compute its head marker, persist it to the
  `crdt_head` column, and return it. The self-heal path for a NULL column
  (pre-migration notes, or notes never CRDT-written since the column landed).

  Called by the `BackfillCrdtHead` worker to warm NULL columns, so the
  O(doc-rebuild) cost is paid at most once per note. The head equals what
  `read_delta/4` computes for the same state (both are sha256 of the same state
  vector), so self-healed heads never disagree with the transport's own.

  CONCURRENCY: the tail high-watermark is snapshotted BEFORE the rebuild, and
  the write is a compare-and-set (`store_head_if_unchanged/4`). A room edit that
  lands after this reads the tail appends a row and — finding `crdt_head` already
  NULL — no-op-invalidates; without the CAS this self-heal could clobber that
  NULL with a now-stale head (silent missed cold-sync). If the tail advanced, we
  leave the column NULL and the next poll re-heals. Returns `{:error, :not_found}`
  if the note was deleted between selection and rebuild, and logs and returns
  any other load error (`{:error, :unreadable}`) without raising.

  No @spec: the `BackfillCrdtHead` worker calls this with concrete
  `%User{}`/`%Vault{}`, so a hand-written `map()/map()` contract is a supertype
  of what Dialyzer infers (contract_supertype) — same reason `load_doc/3` omits
  its spec.
  """
  def backfill_head(user, vault, note_id) do
    watermark = tail_watermark(user, note_id)

    case load_doc(user, vault, note_id) do
      {:ok, doc} ->
        head = head_marker(doc)
        _ = store_head_if_unchanged(user, note_id, head, watermark)
        {:ok, head}

      {:error, :not_found} ->
        {:error, :not_found}

      # A note whose state will not decrypt or apply. Raising would strand every
      # later note in the backfill batch behind a retrying job; leave its head
      # NULL and let the batch move on.
      {:error, reason} ->
        Logger.warning(
          "crdt_head backfill skipped note_id=#{note_id} reason=#{Metadata.safe_reason(reason)}",
          Metadata.with_category(:warning, :sync, note_id: note_id)
        )

        {:error, reason}
    end
  end

  @doc """
  The note's snapshot and tail as `snapshot nonce:tail row count`, captured
  BEFORE a rebuild so `store_head_if_unchanged/4` can detect a doc that moved
  under it. Every crdt_state write takes a fresh nonce (the same fence
  `Notes` writers use), and every tail prune is a checkpoint that writes
  one, so between two nonces the tail only grows: an append moves the count
  and a checkpoint moves the nonce. Row ids are not part of it: they come
  from each node's clock, so during a room handoff a row can commit with an
  id below the tail's newest, and a prune of one row plus such an append
  leaves count and newest id both unchanged. Public for the CAS regression
  tests. (No @spec, see backfill_head/3.)
  """
  def tail_watermark(user, note_id) do
    {:ok, wm} =
      Repo.with_tenant(user.id, fn ->
        Repo.one(
          from n in Note,
            where: n.id == ^note_id,
            select:
              fragment(
                "coalesce(encode(?, 'hex'), '') || ':' || (SELECT count(*) FROM crdt_update_log l WHERE l.note_id = ?)::text",
                n.crdt_state_nonce,
                n.id
              )
        )
      end)

    wm || ""
  end

  @doc """
  Persist the head ONLY if the column is still NULL (don't overwrite a peer
  self-heal) AND the tail is still `watermark` (don't persist a head computed
  from a now-stale tail). A losing CAS leaves NULL for the next poll — bounded
  one-poll staleness instead of a persisted stale head. Clients compare
  stored heads to skip a sync (the plugin's open-note heal), so a stale one
  hides edits from them.

  The note row is locked first, and a note already locked is skipped: an
  append in flight holds a key-share lock on it until it commits, and its
  row is invisible to this transaction until then, so without the lock a
  watermark match could not tell it apart from no append. Holding the lock,
  the tail is re-read in a fresh statement (READ COMMITTED). An append that
  starts meanwhile waits on the lock (its first step, `CrdtPersistence`'s
  `locked`) and then reads the head this stores, so it clears it.
  Returns `{:ok, {count, nil}}` (count is 0 when the CAS rejects). Public for
  the CAS regression tests. (No @spec — see backfill_head/3.)
  """
  def store_head_if_unchanged(user, note_id, head, watermark) do
    Repo.with_tenant(user.id, fn ->
      locked =
        Repo.one(
          from n in Note,
            where: n.id == ^note_id and n.kind == "note",
            lock: "FOR UPDATE SKIP LOCKED",
            select: true
        )

      if locked == true do
        stored =
          if tail_watermark(user, note_id) == watermark do
            from(n in Note,
              where: n.id == ^note_id and n.kind == "note" and is_nil(n.crdt_head)
            )
            |> Repo.update_all(set: [crdt_head: head])
          else
            {0, nil}
          end

        # Won or lost, the body head follows the notes one: a lost CAS over a
        # split (body NULL or different, notes set) heals it, so the next warm
        # does not rebuild the doc again (`NoteBody.head_cold/0`). In step, it
        # writes nothing. Only under the row lock: on a note a writer holds,
        # the sync would wait on the body row that writer resets, then copy
        # the notes head as of its own snapshot over that reset. The writer
        # leaves both copies in step itself.
        NoteBody.sync!(note_id, [:crdt_head])
        stored
      else
        {0, nil}
      end
    end)
  end

  # Read-only reconstruction of the canonical doc: persisted snapshot + tail
  # replay, exactly the recipe bind/3 and maybe_merge_crdt use. Spawns no room
  # and has no side effects.
  #
  # An unreadable snapshot answers `{:error, :unreadable}` and must NEVER
  # fabricate an empty doc — a caller reads that as "the server holds nothing"
  # and pushes a full body into it. The bare matches this replaces existed to be
  # "loud rather than silently empty"; an explicit error is equally loud without
  # requiring every caller to be crash-tolerant.
  #
  # `:unreadable` means damaged. A key that does not load is its own error: a
  # delete goes ahead on a damaged note, never on one nobody could look at
  # (`Notes.delete_note_by_id/4`). One DEK, loaded once, opens the snapshot and
  # the tail, so a key lost in between cannot drop the tail's edits.
  #
  # Being TOTAL is load-bearing now: `read_delta/4` had no caller after its REST
  # route was deleted (#1088), so a raise only ever unwound into a Task. It is
  # reachable from a socket frame today, where a raise kills the channel, takes
  # `socket.assigns.rooms` and every monitor with it, and makes the client
  # re-handshake EVERY note — the room storm #1409 exists to prevent, on a loop.
  # No @spec: Dialyzer infers the concrete
  # %User{}/%Vault{} arg types from the private call sites, and a hand-written
  # map()/map() contract is a supertype of that (contract_supertype); the public
  # read_delta/2..4 specs already document the boundary types.
  # ONE flat `with`, not a `case` wrapping a `with`.
  #
  # The nested shape needed an explicit `{:error, _}` arm on the outer `case` to
  # be total, and Dialyzer rejects that arm as dead: it infers
  # `get_note_by_id/3` as returning exactly `{:ok, %Note{}} | {:error,
  # :not_found}` today. Deleting the arm to satisfy it would give up the
  # totality this function was made total FOR — `ensure_user_dek` and the KMS
  # path can grow error terms, and a CaseClauseError here kills the channel,
  # taking `socket.assigns.rooms` and every monitor with it.
  #
  # Flattened, every leg answers `{:ok, _}` or `{:error, _}`, so it is total
  # with no `else`; `readable_doc/2` folds the decrypt and decode errors.
  defp load_doc(user, vault, note_id) do
    with {:ok, doc, _generation} <- load_doc_gen(user, vault, note_id), do: {:ok, doc}
  end

  # `load_doc/3` with the lineage generation of the row it read.
  defp load_doc_gen(user, vault, note_id) do
    with {:ok, doc, generation, _tail} <- load_doc_tail(user, vault, note_id),
         do: {:ok, doc, generation}
  end

  # `load_doc_gen/3` with the log rows found, those that would not decrypt too.
  defp load_doc_tail(user, vault, note_id) do
    with {:ok, note} <- Notes.get_note_crdt_row_by_id(user, vault, note_id),
         {:ok, dek} <- Crypto.get_dek(Crypto.fresh_user(user)),
         {:ok, doc} <- readable_doc(note, dek) do
      {:ok, tail} =
        Repo.with_tenant(user.id, fn ->
          tail = CrdtPersistence.tail_rows(note_id, vault.id)
          _applied = CrdtPersistence.apply_tail_rows(doc, dek, note_id, tail)
          tail
        end)

      {:ok, doc, note.crdt_generation || 0, tail}
    end
  end

  defp readable_doc(note, dek) do
    with {:ok, snapshot} <- Crypto.decrypt_crdt_state_under(note, dek),
         {:ok, doc} <- CrdtBridge.doc_from_state(snapshot) do
      {:ok, doc}
    else
      _ -> {:error, :unreadable}
    end
  end
end
