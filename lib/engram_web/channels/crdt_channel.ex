defmodule EngramWeb.CrdtChannel do
  @moduledoc """
  Base64-in-JSON Yjs sync transport (posture C, file-level), spec §12a.

  ONE topic per vault: `crdt:{user_id}:{vault_id}`. The document is
  identified by `doc_id = "{note_id}"` inside each `crdt_msg`
  payload; `b64` base64-decodes to a standard y-protocols messageSync frame.
  doc_id IS the note_id; the channel validates it belongs to the vault,
  lazily starts + observes the singleton `CrdtDoc` room per doc, and relays
  y-protocols broadcasts back out as `crdt_msg` events tagged with the
  originating `doc_id`. Auth mirrors SyncChannel.

  The same topic also carries the per-vault **index** room (#1150) as
  `crdt_index_msg`. Those frames have NO `doc_id` — the vault is implicit in the
  topic and there is exactly one index room per connection. See
  `docs/context/crdt-index-room.md`.
  """

  use Phoenix.Channel

  alias Engram.Crypto.{DekUnavailableError, HMAC, RotationGate}
  alias Engram.FileTime
  alias Engram.Folders.Wire
  alias Engram.Logger.Metadata
  alias Engram.{Notes, Repo, Vaults}
  alias Engram.Notes.CrdtBridge
  alias Engram.Notes.CrdtCheckpoint
  alias Engram.Notes.CrdtCompaction
  alias Engram.Notes.CrdtDeliver
  alias Engram.Notes.CrdtGeneration
  alias Engram.Notes.CrdtIndexRegistry
  alias Engram.Notes.CrdtPersistence
  alias Engram.Notes.CrdtRegistry
  alias Engram.Notes.CrdtRoom
  alias Engram.Notes.CrdtTransport
  alias Engram.Notes.DocUpdateDedup
  alias Engram.Notes.PathSanitizer
  alias Engram.Notes.PathUniques
  alias EngramWeb.ChannelGate
  alias EngramWeb.LargeFrame
  alias EngramWeb.SyncRateLimit
  alias Yex.Sync.SharedDoc

  require Logger

  # socket assigns:
  #   rooms    :: %{doc_id => %{room: pid, note_id: binary, ref: reference, gen: integer}}
  #   room_doc :: %{room_pid => doc_id}  (reverse map for broadcast routing)

  # 5 MB decoded-frame ceiling — stops a single client from flooding RDS with
  # INSERT payloads that dwarf normal Yjs updates (which are sub-KB).
  @max_frame_bytes 5_000_000

  # Base64 expands ~4/3, so a b64 string longer than this cannot decode to a
  # frame within the cap — reject before allocating the decoded copy.
  @max_b64_bytes div(@max_frame_bytes * 4, 3) + 8

  # How long `crdt_doc_update` waits on its applier task before answering an
  # error and letting the client fall back to the room handshake.
  #
  # This runs ON the channel process, so the budget is also the worst case that
  # one note's write can hold up every other frame on the socket. It has to
  # cover a cold room start plus an apply plus a `SharedDoc.update_doc` call, on
  # a node whose pool may be busy — the genesis path measured 7.5-101 ms for
  # comparable work — so 3 s is a wide margin over the expected case rather than
  # a tuned figure. It is a CEILING, not a target: exceeding it is already a
  # capacity problem, and the fallback converges anyway.
  @room_free_apply_ms 3_000

  # Liveness-probe timeout before unobserving a drained room (see release_room/1).
  # Generous enough that a room merely busy in a NIF still answers, short enough
  # that a genuinely wedged one cannot hold this channel for y_ex's 5 s default.
  # Overridable (like @default_max_rooms) so the wedged-room test can assert
  # against a short probe instead of racing a 1 s wall-clock on a loaded runner.
  @room_probe_ms 1_000

  # Ceiling on the per-socket drained-doc_id set (see remember_drained/3).
  @max_drained 1_024

  @drain_event [:engram, :crdt, :room_drain]

  # Per-socket ceiling on distinct rooms (notes) a single connection may enroll.
  # Each room pins a server Y.Doc + checkpoint timer, so an unbounded client
  # (buggy or hostile) could STEP1 endlessly and exhaust node RAM + the DB pool.
  # ponytail: sized as a high ABUSE ceiling, not a working limit — 4096 clears a
  # 2400-note vault under today's enroll-everything client with headroom. Tighten
  # toward the real active-set (~256) once lazy enrollment is the plugin default.
  # Runtime-overridable via config so it can be lowered without a redeploy.
  @default_max_rooms 4096

  # Default page size for crdt_catchup_since when the client sends no `limit`.
  # Matches the seq feeds' internal 500-row cap (larger values clamp to it).
  @catchup_page_limit 500

  @impl true
  def join("crdt:" <> ids, params, socket) do
    proto = Map.get(params, "crdt_proto", 1)

    if proto < Engram.Notes.CrdtBridge.doc_schema_version() do
      {:error, %{reason: "crdt_proto_too_old", min: Engram.Notes.CrdtBridge.doc_schema_version()}}
    else
      join_authenticated("crdt:" <> ids, assign(socket, :client_type, client_type(params)))
    end
  end

  # Trust boundary: client_type is client-supplied and only ever feeds a
  # string equality in Notes.crdt_rename_rewrites?/1. Bound the shape here;
  # anything non-binary or oversized degrades to nil (= untagged, which takes
  # the Notes.untagged_crdt_client_type/0 compromise default). Unknown-but-
  # present strings pass through deliberately — a future client that tags
  # itself anything other than "obsidian" gets server rewrites (safe default).
  defp client_type(%{"client_type" => t}) when is_binary(t) and byte_size(t) <= 32, do: t
  defp client_type(_params), do: nil

  # T3.7 (#1092): the crdt: channel is the live write path and must not open
  # while a DEK rotation holds the user's lock. That check now lives in
  # `EngramWeb.ChannelGate` (#1434) so `sync:` gets it too — it used to be
  # open-coded here, and `SyncChannel` had none. In-flight sockets are drained
  # separately (UserDekRotation).
  defp join_authenticated("crdt:" <> ids, socket) do
    user = socket.assigns.current_user

    join_vault("crdt:" <> ids, user, to_string(user.id), socket)
  end

  # Plugs never run on a socket, so every vault-pipeline access gate is
  # re-expressed in `EngramWeb.ChannelGate` and applied here. Read that
  # moduledoc before adding a plug to the vault pipeline.
  #
  # Deliberately positioned AFTER the topic ownership match: the match is
  # free, so a `crdt:<other-user>:<uuid>`
  # probe must not buy the gate's DB round-trips (there is no join rate
  # limiter), and a user mid-DEK-rotation must still get `rotation_in_progress`
  # rather than this. The plugin's identity self-heal also keys on
  # `unauthorized` specifically (channel.ts, e2e test_84) — gating ahead of the
  # match would have replaced that reason and wedged the heal.
  defp join_vault("crdt:" <> ids, user, user_id_str, socket) do
    case String.split(ids, ":") do
      [^user_id_str, _vid] ->
        case ChannelGate.check(
               user,
               socket.assigns[:current_api_key],
               socket.assigns[:plugin_version],
               socket.assigns[:obsidian_client] == true,
               "crdt:" <> ids
             ) do
          :ok -> join_gated_vault("crdt:" <> ids, user, user_id_str, socket)
          {:error, payload} -> {:error, payload}
        end

      _ ->
        {:error, %{reason: "unauthorized"}}
    end
  end

  defp join_gated_vault("crdt:" <> ids, user, user_id_str, socket) do
    case String.split(ids, ":") do
      [^user_id_str, vid_str] ->
        case Ecto.UUID.cast(vid_str) do
          {:ok, vault_id} ->
            case Vaults.get_vault(user, vault_id) do
              {:ok, vault} ->
                # Every crdt: frame can change a note, so this needs write: a
                # read-level vault is read through REST, MCP or sync:.
                case ChannelGate.vault_access(socket, vault, :write) do
                  :ok ->
                    Logger.info(
                      "crdt join",
                      Metadata.with_category(:info, :websocket,
                        conn_id: socket.assigns[:conn_id],
                        device_id: socket.assigns[:device_id],
                        topic: Metadata.redact_topic(socket.topic),
                        # Skew tripwire for the Notes.untagged_crdt_client_type/0
                        # default, flipped to "web" in #1301. An untagged socket
                        # now gets a SERVER-side link rewrite on rename, which is
                        # wrong for a pre-1.20.0 plugin (it rewrites its own links
                        # — both sides editing one Y-doc is the double-rewrite the
                        # one-rewriter invariant forbids). Before this field the
                        # gate's own input was unobservable, so "has the skew
                        # drained?" had no answer. nil is materialised as the
                        # literal "untagged" rather than left absent: a MISSING
                        # field is indistinguishable from a log line predating
                        # this change, which would make the tripwire query lie.
                        # Safe to echo — client_type/1 above already bounds it to
                        # a ≤32-byte binary, and this is a JSON field, not a Loki
                        # stream label, so an odd value costs no index cardinality.
                        client_type: socket.assigns[:client_type] || "untagged",
                        user_id: HMAC.hash_user_id(to_string(user.id))
                      )
                    )

                    # ONE drain subscription for the whole connection (#1152).
                    # Per-room would cost a subscription per note the client
                    # enrolls — 309 bytes each, ~725 KB per socket on a
                    # 2400-note vault — which is the very memory pressure the
                    # drain exists to relieve. Nothing extra is needed to route
                    # it: the drain carries the room pid, and handle_info
                    # already no-ops on a pid this channel does not hold.
                    :ok =
                      Phoenix.PubSub.subscribe(Engram.PubSub, CrdtRegistry.drain_topic(vault.id))

                    {:ok,
                     assign(socket,
                       vault: vault,
                       rooms: %{},
                       room_doc: %{},
                       # doc_ids released by an idle drain (#1152), so the
                       # re-spin does not re-announce crdt_doc_ready. See
                       # start_and_observe_room.
                       drained: MapSet.new()
                     )}

                  refused ->
                    refused
                end

              _ ->
                {:error, %{reason: "vault_not_found"}}
            end

          :error ->
            {:error, %{reason: "unauthorized"}}
        end

      _ ->
        {:error, %{reason: "unauthorized"}}
    end
  end

  @impl true
  def handle_in("crdt_msg", %{"doc_id" => doc_id, "b64" => b64} = payload, socket) do
    # Classify (O(1), first 4 b64 chars) BEFORE the rate check so sync
    # handshakes ride their own, larger bucket than edit frames: connect-time
    # enrollment fires one STEP1 (+ tiny STEP2 echo) per note, so on a
    # ~230-note vault a single per-frame budget let enrollment starve the
    # user's real edits for the whole window (2026-07-07 cross-file-overwrite
    # incident trigger). The full base64 decode runs only AFTER the limiter
    # allows the frame, so an over-budget flood is still rejected at ETS-lookup
    # cost, never at MB-scale decode cost.
    with :ok <- check_rate(socket, frame_class_b64(b64)),
         {:ok, gen} <- CrdtGeneration.from_payload(payload),
         {:ok, frame} <- decode_frame(b64),
         :ok <- guard_frame(frame),
         {:ok, socket} <- deliver(socket, doc_id, frame, frame_class_b64(b64), gen) do
      if frame_class_b64(b64) == :edit do
        note_sync_activity(socket)
        hand_room_times(socket, doc_id, payload)
      end

      # ACK the push. Clients attach reply handlers to distinguish delivery
      # from loss; with no ack every successful push "times out" client-side —
      # the web SPA re-handshook every open note every ~3.5s forever
      # (2026-07-14). A frame carrying updates is acked only once the room's
      # update_v1 has committed them to the tail log (confirm_appended/2):
      # acked at routed-to-room, a node crash before the append lost an edit
      # the client had already let go of.
      {:reply, {:ok, %{}}, socket}
    else
      {:error, :rate_limited} ->
        {:reply, {:error, %{reason: "rate_limited"}}, socket}

      # The note was compacted to a newer lineage than this client's doc
      # (`CrdtGeneration`). Its bytes never reach the room; the client rebases
      # (`crdt_rebase`) and resets. Only reachable once `doc_id` resolved to a
      # note, so echoing it is safe. The room was released (`fence_room/4`).
      {:error, {:fenced, {:lineage_stale, current}, socket}} ->
        log_dropped(socket, doc_id, :lineage_stale)
        {:reply, {:error, CrdtGeneration.stale_reply(doc_id, current)}, socket}

      # A client AHEAD of the room: a room bound just before a compaction
      # committed, killed after it (the retry meets a fresh room), or a
      # database restored from before a compaction (it never will). The reply
      # names the room's generation so the client can ask the row which.
      {:error, {:fenced, {:lineage_ahead, room_gen}, socket}} ->
        log_dropped(socket, doc_id, :room_unavailable)
        {:reply, {:error, CrdtGeneration.ahead_reply(doc_id, room_gen)}, socket}

      # The released STEP2 path (room-free): no room was observed.
      {:error, {:lineage_stale, current}} ->
        log_dropped(socket, doc_id, :lineage_stale)
        {:reply, {:error, CrdtGeneration.stale_reply(doc_id, current)}, socket}

      {:error, :bad_generation} ->
        {:reply, {:error, %{reason: "bad_generation"}}, socket}

      {:error, :implausible_state_vector} ->
        # A sync frame whose state vector or update fails the bounds walk
        # (CrdtTransport.safe_wire_frame?/1, P0 #989): decoding it could end
        # the whole VM in the y_ex NIF. Rejected before it reaches SharedDoc.
        log_dropped(socket, doc_id, :implausible_state_vector)
        {:reply, {:error, %{reason: "implausible_state_vector"}}, socket}

      {:error, :frame_too_large} ->
        log_dropped(socket, doc_id, :frame_too_large)
        {:reply, {:error, %{reason: "frame_too_large"}}, socket}

      {:error, :note_too_large} ->
        log_dropped(socket, doc_id, :note_too_large)
        {:reply, {:error, %{reason: "note_too_large"}}, socket}

      {:error, :room_limit} ->
        # This socket hit the per-connection room cap (abuse backstop). Reply so
        # the client stops hammering; log_dropped emits an alertable :sync warn.
        log_dropped(socket, doc_id, :room_limit)
        {:reply, {:error, %{reason: "room_limit"}}, socket}

      {:error, :not_found} = err ->
        # Unknown note_id: the frame is undeliverable, and the SENDER is the
        # one who must act — this is the create-race cross-wire signature
        # (client keyed to an id the server never adopted, 2026-07-07). Reply
        # so the plugin can trigger its live id-map reconcile immediately
        # (ensureNoteIdMapped, plugin v1.11.22) instead of talking into the
        # void until a cold-start reconcile (#955).
        log_dropped(socket, doc_id, err)
        {:reply, {:error, %{reason: "note_not_found", doc_id: doc_id}}, socket}

      {:error, reason} = err when reason in [:room_unavailable, :append_failed] ->
        # The room auto-exited out from under every observe_with_retry attempt
        # (or its tail append failed: same heal, the client resends).
        # This used to fall through to the reply-less clause below, on the
        # reasoning that the sender "has no actionable heal" — defensible when a
        # room only vanished on a crash. The drain (#1152) makes teardown the
        # STEADY STATE, so this is now a routine race, and a retry is exactly
        # the right heal: the next attempt re-resolves through ensure_room and
        # lands on a fresh room. Reply so the client can take it, instead of
        # dropping the edit and leaving the push to time out client-side.
        #
        # Deliberately NOT fixed by widening observe_with_retry's budget: a room
        # checkpoints inside terminate/2, so it can hold its :global name for far
        # longer than the retry sleep, and every extra millisecond spent looping
        # there blocks EVERY other note on this socket. Bounce it to the client,
        # which can retry without holding the channel.
        log_dropped(socket, doc_id, err)
        {:reply, {:error, %{reason: "room_unavailable", doc_id: doc_id}}, socket}

      {:error, :doc_update_failed} = err ->
        # A released doc's STEP2 (#658) that will not land on a resend. The
        # doc_id is a proven UUID by then, so echoing it is safe.
        log_dropped(socket, doc_id, err)
        {:reply, {:error, %{reason: "doc_update_failed", doc_id: doc_id}}, socket}

      err ->
        # Surface drops rather than swallowing them silently — a dropped frame
        # (bad base64, or a non-UUID doc_id from a stale path-keyed client)
        # means a lost edit. These stay reply-less: a non-UUID doc_id may be a
        # cleartext path, and echoing it back would leak it.
        log_dropped(socket, doc_id, err)
        {:noreply, socket}
    end
  end

  # Per-vault INDEX room frames (#1150). No `doc_id`: the vault is implicit in
  # the channel topic and there is exactly one index room per connection, so
  # addressing it by id would be a second way to name the same thing — and a
  # doc_id-addressable index room would bypass note_in_vault? validation.
  #
  # Rides the existing channel — no new transport, per the issue — and is rate
  # limited EXACTLY like a note frame: `frame_class_b64/1` puts step1 and small
  # step2 on the handshake lane and everything else, including every
  # `sync_update`, on the edit lane.
  #
  # An earlier comment here claimed index frames ride the handshake bucket
  # outright, on the reasoning that index sync is once-per-connect. That is true
  # of the handshake and false of the writes #1151 will add: a rename or create
  # writes `filemeta_v0`, which is a `sync_update`, which bills the user's edit
  # budget. Deciding whether that is right belongs to #1151, where those writes
  # exist and their volume is known — putting ALL index traffic on the handshake
  # lane just moves the starvation risk onto handshakes, which is the shape
  # behind the 2026-07-07 cross-file-overwrite incident.
  @impl true
  def handle_in("crdt_index_msg", %{"b64" => b64}, socket) do
    with :ok <- check_rate(socket, frame_class_b64(b64)),
         {:ok, frame} <- decode_frame(b64),
         :ok <- guard_frame(frame),
         {:ok, socket, room} <- ensure_index_room(socket),
         :ok <- relay_frame(room, frame) do
      {:reply, {:ok, %{}}, socket}
    else
      {:error, :rate_limited} ->
        {:reply, {:error, %{reason: "rate_limited"}}, socket}

      {:error, reason} ->
        # The index IS load-bearing as of #1151 step 2: a persisted index entry
        # is projected onto the notes path columns by
        # Engram.Workers.ProjectVaultIndex, so a frame accepted here can move a
        # real note. It relays any well-formed frame from any authenticated
        # socket on this vault — user-scoped, but not otherwise gated. A dropped
        # frame is therefore a lost identity write, not a lost hint.
        log_index_dropped(socket, reason)
        {:reply, {:error, %{reason: "index_frame_rejected"}}, socket}
    end
  end

  # `crdt_delete`/`crdt_catchup_since` (below) carry no b64 payload, so
  # frame_class_b64 doesn't apply to them — they ride the :handshake lane
  # unconditionally (see check_rate/2). `crdt_create` is different since
  # #1409: it MAY carry a genesis-seed `b64`, sized-gated by
  # `state_frame_class/1` exactly like frame_class_b64/1 gates a large
  # STEP2 — small (or absent) rides :handshake, oversized pays :edit. All are
  # still bounded either way (not exempt): the 2400/10s ceiling applies same
  # as real STEP1s.
  @impl true
  def handle_in("crdt_create", %{"doc_id" => doc_id, "path" => path} = payload, socket) do
    gated_reply(socket, "create_failed", fn ->
      b64 = Map.get(payload, "b64")

      with :ok <- check_rate(socket, state_frame_class(b64)),
           {:ok, note_id} <- cast_doc_id(doc_id),
           :ok <- validate_create_path(path),
           {:ok, lane} <- admit_create(socket, note_id) do
        user = socket.assigns.current_user
        vault = socket.assigns.vault

        # The frame is decoded once, up front (pure, no DB). A fresh row is
        # inserted WITH it (`:body`); every other leg seeds it after the fact.
        # Either way the seed runs inside the row's own transaction when the row
        # is new, so the vault's other devices are never told about a note
        # before its body exists (#1409; see Notes.genesis_crdt_note/5 `:seed`).
        body = genesis_body(b64, path)

        seed = fn
          {:inserted, note} -> seeded_by_insert(user, vault, note)
          note -> maybe_seed_detached(user, vault, note, body)
        end

        case Notes.genesis_crdt_note(user, vault, note_id, path,
               origin: socket.assigns[:client_type],
               seed: seed,
               body: body_doc(body),
               lane: lane,
               # `new: true`: this only makes a note, it never moves or revives one.
               only_new: payload["new"] == true,
               folder_cap: folder_refusal_known?(socket.assigns[:plugin_version]),
               # The reply's folder chain (`Wire.create_reply/3`), read in the
               # row transaction rather than a tenant transaction of its own.
               in_txn: &Wire.put_create_reply(user, vault, &1)
             ) do
          # A bulk import creates notes without ever sending an edit frame, so
          # count the create itself or an import-only user never shows as active.
          # `:seeded` is the one leg that made (or revived) a row: a create,
          # so it alone spends the vault's create budget.
          {:seeded, note, outcome} ->
            :ok = SyncRateLimit.charge_vault_create(vault.id)
            note_created_activity(socket)
            put_frame_times(socket, note.id, payload)
            reply_created(note, reconcile_with_row(outcome, note), socket)

          {:ok, note} ->
            note_created_activity(socket)
            put_frame_times(socket, note.id, payload)
            reply_created(note, note |> seed.() |> reconcile_with_row(note), socket)

          {:adopted, note} ->
            put_frame_times(socket, note.id, payload)
            # Unchanged behaviour for the single create: the client's crdtCreate
            # promise resolves to the authoritative id and pushFile's ADOPT then
            # transfers the local body onto that lineage. Only the BATCH leg has to
            # distinguish this from a create (it reports frame-applied, not id).
            #
            # #1409: seeded is ALWAYS false here even when the client sent a b64:
            # adopting means the path is owned by a different live note, and applying our
            # frame to it would overwrite that note's body. The ADOPT path transfers
            # the body deliberately; this must not shortcut it.
            # `occupied`, not `absent`: the row at this path holds ANOTHER note's
            # body. The ADOPT path transfers ours onto that lineage deliberately;
            # a blind push would union two bodies into one note (#476).
            reply_created(note, :occupied, socket)

          {:error, :id_conflict, note} ->
            sync_error(socket, :id_conflict)
            {:reply, {:error, %{reason: "id_conflict", doc_id: note.id}}, socket}

          {:error, :version_conflict, note} ->
            sync_error(socket, :version_conflict)
            {:reply, {:error, %{reason: "version_conflict", doc_id: note.id}}, socket}

          {:error, {:notes_cap_reached, limit, _count}} ->
            Engram.Analytics.track_limit_hit(socket.assigns.current_user, :notes_cap, %{
              surface: Atom.to_string(activity_surface(socket.assigns[:client_type]))
            })

            {:reply, {:error, %{reason: "notes_cap_reached", limit: limit}}, socket}

          {:error, {:folders_cap_reached, limit, _count}} ->
            Engram.Analytics.track_limit_hit(socket.assigns.current_user, :folders_cap, %{
              surface: Atom.to_string(activity_surface(socket.assigns[:client_type]))
            })

            {:reply, {:error, %{reason: "folders_cap_reached", limit: limit}}, socket}

          {:error, :recently_deleted} ->
            sync_error(socket, :recently_deleted)

            # Delete-wins (#970): a stale device tried to un-delete a note within
            # the delete window. The delete stands; the client trashes its local
            # copy on this reply instead of wedging on a resurrect forever.
            {:reply, {:error, %{reason: "recently_deleted"}}, socket}

          # A live note KEYED at the path a resurrect asked for
          # (`Notes.shown_check/5`), refused before the write.
          {:error, :path_taken, note} ->
            reply_name_taken(socket, note.id, "keyed_holder")

          {:error, :conflict} ->
            # The index refused the claim. Final only when a LIVE note holds the
            # path: a just-deleted note's entry is released by
            # ReleaseIndexEntries, so a retry succeeds and must stay retryable.
            if live_at?(user, vault, path) do
              reply_name_taken(socket, note_id, "index_claim")
            else
              log_create_failed(socket, note_id, "index claim conflict, no live holder")
              {:reply, {:error, %{reason: "create_failed"}}, socket}
            end

          {:error, %Ecto.Changeset{} = cs} ->
            # A "target taken" index (`PathUniques`, e.g. a stale name key
            # holding `notes_name_live`) is a taken name; any other changeset
            # failure stays a clean create_failed.
            case taken_by(cs) do
              nil ->
                log_create_failed(socket, note_id, "changeset: #{inspect(cs.errors)}")
                {:reply, {:error, %{reason: "create_failed"}}, socket}

              constraint ->
                reply_name_taken(socket, note_id, constraint)
            end

          {:error, reason} ->
            # Catch-all for the crypto/KMS error class (a first-write user whose
            # DEK wrap fails, an encrypt or filter-key error): genesis_crdt_note/4
            # can return a bare {:error, term} that matches none of the arms above.
            # Without this the case raised CaseClauseError and crashed the channel.
            # {:error, term()} is in genesis_crdt_note/4's @spec, so dialyzer sees
            # this arm as reachable (it was wrongly removed before on a lying spec).
            #
            # error_kind/1, never inspect(reason): this is precisely the crypto/KMS
            # class, whose error terms can embed a wrapped DEK or an AWS response
            # body, and RedactFilter scrubs metadata keys only, never the message.
            log_create_failed(socket, note_id, inspect(Engram.Telemetry.error_kind(reason)))
            {:reply, {:error, %{reason: "create_failed"}}, socket}
        end
      else
        {:error, :rate_limited} ->
          {:reply, {:error, %{reason: "rate_limited"}}, socket}

        # Retryable, and nothing was written: the client sends the same create
        # again after `retry_after_ms` (docs/api-contract.md, workspace repo).
        {:error, {:rate_limited, retry_after_ms}} ->
          {:reply, {:error, %{reason: "rate_limited", retry_after_ms: retry_after_ms}}, socket}

        {:error, :bad_doc_id} ->
          {:reply, {:error, %{reason: "bad_doc_id"}}, socket}

        # `reason: "bad_doc_id"` on purpose: it is in every released plugin's
        # TERMINAL list (crdt-op-dispatch.ts), so the op is dropped and logged and
        # no local file is touched. Any reason a plugin does not know (the old
        # `bad_path` included) reads as a server fault and pauses EVERY create in
        # the vault with backoff. `error` names the real cause for new clients.
        {:error, :invalid_path} ->
          {:reply, {:error, %{reason: "bad_doc_id", error: "invalid_path"}}, socket}
      end
    end)
  end

  # Room-FREE full-state read for a cold note (#1409).
  #
  # This is the whole point of the frame: `crdt_msg` routes every syncStep1
  # through `ensure_room`, so the only way for a client to obtain a note's Yjs
  # state was to start a server room for it. A bulk first sync converges most
  # notes over fan-out, but every note that falls through to catch-up diverged
  # and cold took the STEP1 path — one room per such note, for a note nobody
  # has open in an editor. Attribution on a 250-note import put 100% of the
  # rooms at exactly that one client call site (`catchup-diverged-cold`).
  #
  # `CrdtTransport.read_delta/4` was built for this in Phase 1 of the
  # single-authority redesign ("pull deltas for cold notes") and never got a
  # caller: it rebuilds the doc read-only from the persisted snapshot + tail
  # replay, spawning no room and taking no locks. Its REST route was deleted in
  # Phase E3 (#1088) on the rule that Yjs bytes travel ONLY over this topic —
  # hence a frame here rather than a route back in the router.
  #
  # `since_sv` is deliberately NOT accepted. A cold note is one this device has
  # no doc for, so the only useful answer is the full state, and refusing the
  # parameter keeps the NIF-abort surface (`plausible_state_vector?` — a
  # crafted 5-byte vector aborts the whole BEAM) off this frame entirely.
  #
  # Applying the reply is a Yjs MERGE, not an overwrite, so a checkpoint-lagged
  # snapshot is safe here in a way the catch-up feed's plaintext `content` is
  # not — that snapshot can revert a fresher live merge (the D2 stomp class),
  # which is why the client site this replaces refused to write it.
  #
  # Handshake lane: this is the frame that REPLACES a handshake, so it must
  # bill the same budget or it would be a way to dodge it.
  @impl true
  def handle_in("crdt_doc_state", %{"doc_id" => doc_id} = payload, socket) do
    with :ok <- check_rate(socket, :handshake),
         {:ok, gen} <- CrdtGeneration.from_payload(payload),
         {:ok, note_id} <- cast_doc_id(doc_id),
         {:ok, %{update: update, head: head, generation: current}} <-
           CrdtTransport.read_delta(
             socket.assigns.current_user,
             socket.assigns.vault,
             note_id,
             nil
           ),
         # A stale client gets no bytes: applying them to its old-lineage doc
         # is the #958 doubling. A client that is adopting (`"adopt": true`,
         # it has just dropped its doc) takes them whatever its generation.
         :ok <- doc_state_generation(payload, gen, current) do
      {:reply,
       {:ok, %{doc_id: note_id, b64: Engram.Native.encode64(update), head: head, gen: current}},
       socket}
    else
      {:error, :rate_limited} ->
        {:reply, {:error, %{reason: "rate_limited"}}, socket}

      {:error, {:lineage_stale, current}} ->
        {:reply, {:error, CrdtGeneration.stale_reply(doc_id, current)}, socket}

      {:error, :bad_generation} ->
        {:reply, {:error, %{reason: "bad_generation"}}, socket}

      {:error, :bad_doc_id} ->
        {:reply, {:error, %{reason: "bad_doc_id"}}, socket}

      # Same signal `crdt_msg` sends for an unknown id, so the client's existing
      # id-map reconcile (backend #955) fires on it unchanged.
      {:error, :not_found} ->
        {:reply, {:error, %{reason: "note_not_found", doc_id: doc_id}}, socket}

      # Everything else — `:unreadable` (undecryptable snapshot), a key that
      # did not load, and `:bad_since`, which had NO arm and raised WithClauseError.
      # Answering is not optional here: this frame runs ON the channel process,
      # so an unmatched clause costs the whole socket its rooms, not one note.
      {:error, _} ->
        log_doc_state_failed(note_id_or_nil(doc_id), :read_failed)
        {:reply, {:error, %{reason: "doc_state_failed"}}, socket}
    end
  rescue
    # Defense in depth for anything below `read_delta/4` that still raises —
    # `replay_tail`, the encoder, a NIF. Same discipline as `apply_detached/1`
    # in this module: a bad note costs this READ, never the channel. The reason
    # term is never echoed to the client (it can embed a wrapped DEK).
    e ->
      log_doc_state_failed(note_id_or_nil(doc_id), Engram.Telemetry.error_kind(e))
      {:reply, {:error, %{reason: "doc_state_failed"}}, socket}
  end

  # Room-FREE write for an idle note (#1493) — the SEND half of the pair
  # `crdt_doc_state` opened on the read side.
  #
  # `crdt_msg` routes EVERY frame through `ensure_room`, including a plain
  # `sync_update` for a note nobody has open. That is fine for live editing,
  # where the room is the point, and wrong for the durable op-queue drain: the
  # plugin's `fireCrdtReHandshake` hands one queued edit per note to a full
  # re-handshake, so a 1.4k-note flush asked for 1.4k rooms and prod measured
  # residency at 314 against a cap of 64. Gating that client call site is not
  # available — it is the DELIVERY path for idle notes' queued edits, and
  # skipping it is data loss — so the fix has to be a delivery route that does
  # not leave a room behind.
  #
  # ## Why this is not just `crdt_msg` without `ensure_room`
  #
  # The apply still needs a room: a Yjs merge happens inside the doc, and the
  # room's persistence callback is what appends to the tail log AND fastlanes to
  # live observers. Skipping it would fork the lineage of any note someone has
  # open. What changes is WHO OWNS the room. `CrdtRegistry.ensure_observed`
  # binds a room's lifetime to the observing process, and today that is the
  # channel — so the room lives as long as the socket. Running the apply on a
  # `Task.Supervisor` task instead gives it an observer that exits immediately:
  # the room checkpoints and goes away, or, if a live editor is also observing,
  # stays exactly as it was. Peak residency drops from O(notes pushed) to
  # O(applies in flight).
  #
  # ## What it costs
  #
  # A room that would have batched several updates before one checkpoint now
  # checkpoints per apply. For the queue drain that is parity — one delivery per
  # note either way — but it means this frame is the wrong tool for a stream of
  # edits to one note. Live editing keeps its room and keeps using `crdt_msg`.
  #
  # `sync_update` ONLY. A syncStep1 would decode perfectly well here and
  # answering it means materialising the doc to build a STEP2 — the room
  # allocation this frame exists to avoid, reachable by sending the wrong
  # message type. Handshakes belong on `crdt_msg`.
  #
  # `is_binary(b64)` is a GUARD, not a validation step: `decode_frame/1` reaches
  # `Engram.Native.decode64/1`, which raises FunctionClauseError on a non-binary, and a
  # raise in `handle_in` costs the whole channel — every room it owns, every
  # monitor — for one malformed frame. A non-binary falls to the catch-all
  # `handle_in/3` and gets a `bad_frame` reply instead.
  @impl true
  def handle_in("crdt_doc_update", %{"doc_id" => doc_id, "b64" => b64} = payload, socket)
      when is_binary(b64) do
    with :ok <- check_rate(socket, state_frame_class(b64)),
         {:ok, note_id} <- cast_doc_id(doc_id),
         {:ok, %{head: head}} <- deduped_doc_update(socket, note_id, b64, payload) do
      note_sync_activity(socket)
      {:reply, {:ok, %{doc_id: note_id, head: head}}, socket}
    else
      {:error, :rate_limited} ->
        {:reply, {:error, %{reason: "rate_limited"}}, socket}

      {:error, :bad_doc_id} ->
        {:reply, {:error, %{reason: "bad_doc_id"}}, socket}

      {:error, {:lineage_stale, current}} ->
        log_dropped(socket, doc_id, :lineage_stale)
        {:reply, {:error, CrdtGeneration.stale_reply(doc_id, current)}, socket}

      {:error, :bad_generation} ->
        {:reply, {:error, %{reason: "bad_generation"}}, socket}

      {:error, :frame_too_large} ->
        log_dropped(socket, doc_id, :frame_too_large)
        {:reply, {:error, %{reason: "frame_too_large"}}, socket}

      {:error, :implausible_state_vector} ->
        log_dropped(socket, doc_id, :implausible_state_vector)
        {:reply, {:error, %{reason: "implausible_state_vector"}}, socket}

      # Includes a syncStep1 sent to the wrong frame. Named distinctly so the
      # client can fall back to `crdt_msg` rather than retry into the same wall.
      {:error, :not_sync_update} ->
        {:reply, {:error, %{reason: "not_sync_update"}}, socket}

      # Not "doc_update_failed": that sends the client to the room handshake,
      # which the same cap refuses.
      {:error, :note_too_large} ->
        log_dropped(socket, doc_id, :note_too_large)
        {:reply, {:error, %{reason: "note_too_large"}}, socket}

      # Same signal `crdt_msg` sends for an unknown id, so the client's existing
      # id-map reconcile (backend #955) fires on it unchanged. `doc_id` echoes
      # safely: `cast_doc_id` already proved it is a UUID, never a cleartext
      # path.
      {:error, :not_found} ->
        {:reply, {:error, %{reason: "note_not_found", doc_id: doc_id}}, socket}

      # Every remaining shape is "the write did not land" — a malformed update,
      # a room that died mid-apply, an applier that crashed or outran its
      # budget. One reason for all of them ON PURPOSE: the client's response to
      # each is identical (fall back to the room handshake, which is always
      # correct and merely more expensive), and the diagnostic detail rides the
      # log line where it cannot be echoed to a caller.
      {:error, :rotation_in_progress} ->
        {:reply, {:error, %{reason: "busy"}}, socket}

      {:error, reason} ->
        log_doc_update_failed(note_id_or_nil(doc_id), reason)
        {:reply, {:error, %{reason: "doc_update_failed"}}, socket}
    end
  rescue
    # Defense in depth, same discipline as `crdt_doc_state`: `message_decode`
    # and the y_ex NIF below it run on THIS process, so an unmatched raise costs
    # the socket its rooms rather than costing one note its write. The reason
    # term is never echoed (it can embed a wrapped DEK).
    e ->
      log_doc_update_failed(note_id_or_nil(doc_id), Engram.Telemetry.error_kind(e))
      {:reply, {:error, %{reason: "doc_update_failed"}}, socket}
  end

  # A device whose doc is an older lineage generation than the note (it got
  # `lineage_stale`) sends its whole doc here, once, before it drops it
  # (`Engram.Notes.CrdtCompaction.rebase/6`). `gen` is the generation of
  # that doc, `b64` its full state as a v1 update (not a sync frame).
  #
  # Replies `{ok, gen, outcome}` (`unchanged` or `rebased`): the device then
  # drops its doc and adopts generation `gen` from `crdt_doc_state`.
  # `lineage_expired` (no archive left): the device keeps its text as a
  # conflict copy, then adopts. `lineage_current`: it is not behind.
  #
  # Runs on a task like `crdt_doc_update` (decrypt, a merge and a write must
  # not stall the socket's other rooms). A timeout answers `busy`; the rebase
  # may still commit, and the retry is then `unchanged` (the archive holds
  # what was carried over).
  @impl true
  def handle_in("crdt_rebase", %{"doc_id" => doc_id, "b64" => b64} = payload, socket)
      when is_binary(b64) do
    with :ok <- check_rate(socket, :handshake),
         {:ok, gen} <- CrdtGeneration.from_payload(payload),
         {:ok, note_id} <- cast_doc_id(doc_id),
         {:ok, update} <- decode_frame(b64),
         {:ok, %{generation: current, outcome: outcome}} <-
           apply_room_free(socket, fn user, vault ->
             CrdtCompaction.rebase(user, vault, note_id, gen, update)
           end) do
      {:reply, {:ok, %{doc_id: note_id, gen: current, outcome: Atom.to_string(outcome)}}, socket}
    else
      {:error, {reason, current}} when reason in [:lineage_expired, :lineage_current] ->
        {:reply, {:error, %{reason: Atom.to_string(reason), gen: current, doc_id: doc_id}},
         socket}

      {:error, :rate_limited} ->
        {:reply, {:error, %{reason: "rate_limited"}}, socket}

      {:error, :bad_doc_id} ->
        {:reply, {:error, %{reason: "bad_doc_id"}}, socket}

      {:error, :bad_generation} ->
        {:reply, {:error, %{reason: "bad_generation"}}, socket}

      {:error, :not_found} ->
        {:reply, {:error, %{reason: "note_not_found", doc_id: doc_id}}, socket}

      {:error, :frame_too_large} ->
        log_dropped(socket, doc_id, :frame_too_large)
        {:reply, {:error, %{reason: "frame_too_large"}}, socket}

      {:error, reason} ->
        log_dropped(socket, doc_id, {:rebase_failed, safe_kind(reason)})
        {:reply, {:error, %{reason: "busy"}}, socket}
    end
  rescue
    e ->
      log_dropped(socket, doc_id, {:rebase_failed, Engram.Telemetry.error_kind(e)})
      {:reply, {:error, %{reason: "busy"}}, socket}
  end

  @impl true
  # One delete in flight per channel. A second one before the first replied is
  # answered `busy` at once (retryable): no task, no DB work. The web and plugin
  # op queues never send one before the last replied, so only a broken or
  # hostile client is refused, and it cannot pile up gate waiters and decrypts.
  def handle_in("crdt_delete", _payload, %{assigns: %{delete_in_flight: ref}} = socket)
      when is_reference(ref),
      do: {:reply, {:error, %{reason: "busy"}}, socket}

  def handle_in("crdt_delete", %{"doc_id" => doc_id} = payload, socket) do
    with :ok <- check_rate(socket, :handshake),
         {:ok, note_id} <- cast_doc_id(doc_id),
         {:ok, base_sv} <- cast_base_sv(payload["base_sv"]) do
      # The delete queues on the vault's SeqGate. Waiting HERE would stall
      # every other room on this socket for the whole wait, so it runs on a
      # task and replies through the socket ref.
      #
      # What stays ordered: the op queues (web and plugin) send one structural
      # op and await its reply, so their create/delete sequence is unchanged.
      # What is NOT: this channel no longer holds back OTHER frames behind the
      # delete. A frame sent while it waits (a catch-up read, a crdt_create
      # sent outside the queue) can run first. `Task.Supervisor` propagates
      # `$callers`, which is what reaches the Repo (and the test sandbox).
      {:noreply,
       assign(socket,
         delete_in_flight: delete_off_channel(socket, note_id, base_sv),
         delete_reply_to: socket_ref(socket)
       )}
    else
      {:error, :rate_limited} -> {:reply, {:error, %{reason: "rate_limited"}}, socket}
      {:error, :bad_doc_id} -> {:reply, {:error, %{reason: "bad_doc_id"}}, socket}
      {:error, :bad_base} -> {:reply, {:error, %{reason: "bad_base"}}, socket}
    end
  end

  # Single-path catch-up (Phase B): replay the seq-ordered op-log over the
  # socket from a client cursor. Reuses `list_changes_by_seq` — the same
  # seq-ordered feed, so each op carries FULL content (not an SV-diff; a note
  # damaged at rest comes `unreadable`, `Engram.Notes.Unreadable`) and is
  # causally complete: it can never pend the way `crdt_catchup_delta` did (the
  # e2e test_85 deaf-note bug).
  # Tombstones ride the same feed (deletes replay as ops). Paginated: the client
  # advances its cursor by `next_seq` and re-requests until `has_more` is false.
  @impl true
  def handle_in("crdt_catchup_since", payload, socket) do
    with :ok <- check_rate(socket, :handshake),
         {:ok, cursor} <- cast_cursor(Map.get(payload, "cursor_seq", 0)) do
      # Composite keyset cursor: `cursor_id` pairs with `cursor_seq` so the next
      # page continues at `(seq, id) > (cursor_seq, cursor_id)` instead of the
      # seq-only `seq > cursor_seq`. An attachment move writes two rows at ONE
      # seq (#614); a seq-only cursor paging between them skips the second (#312).
      # Invalid/absent cursor_id degrades to seq-only (nil) rather than rejecting.
      cursor_id = cast_cursor_id(Map.get(payload, "cursor_id"))

      limit =
        case Map.get(payload, "limit") do
          # Clamp to the feed cap: merged_changes_page warns callers to bound
          # limit to @catchup_page_limit or rows past the cap silently drop
          # (SyncController does the same). An unclamped client `limit` was a
          # pre-existing silent-loss path.
          n when is_integer(n) and n > 0 -> min(n, @catchup_page_limit)
          # Match the feed page cap when the client sends no limit (prior
          # behaviour: opts = [] → list_changes_by_seq defaulted to its max).
          _ -> @catchup_page_limit
        end

      # Merged notes + attachments seq feed (each row carries its real
      # `:note`/`:attachment` type). seq is vault-global so the integer cursor
      # paginates both feeds as one ordered stream. The client's applySyncChange
      # already dispatches per type → attachments apply through the same path.
      %{page: changes, has_more: has_more, next: next} =
        Engram.Sync.merged_changes_page(
          socket.assigns.current_user,
          socket.assigns.vault,
          cursor,
          cursor_id,
          limit,
          :all,
          nil,
          # compat(plugin): moved_folder_feed - remove when plugin floor reaches WriteStop.s4_plugin/0 (#2523)
          moved: Engram.Sync.moved_feed?(socket.assigns[:plugin_version])
        )

      {next_seq, next_id} =
        case next do
          {seq, id} -> {seq, id}
          _ -> {nil, nil}
        end

      {:reply,
       {:ok, %{changes: changes, has_more: has_more, next_seq: next_seq, next_id: next_id}},
       socket}
    else
      {:error, :rate_limited} -> {:reply, {:error, %{reason: "rate_limited"}}, socket}
      {:error, :bad_cursor} -> {:reply, {:error, %{reason: "bad_cursor"}}, socket}
    end
  rescue
    # The client keeps its cursor on any refusal, and asks again.
    e in DekUnavailableError -> key_lost(socket, "catchup_failed", e)
  end

  # Channel-wide fallback (MUST stay last — Elixir matches handle_in top-down).
  # Every crdt_* frame above pattern-matches its required keys, so a frame
  # missing one (e.g. crdt_create with no "path") would otherwise raise
  # FunctionClauseError and crash the whole channel. Reply so the client learns
  # the frame was malformed instead of silently losing the socket.
  #
  # Gated on the same :handshake rate budget as every real frame above — an
  # unguarded fallback let malformed/unknown frames flood the channel outside
  # any budget.
  # #1409: the client is DONE with this note — release it now instead of holding
  # it for `idle_exit_ms`.
  #
  # A room is `auto_exit: true`, so it dies when its last observer leaves. The
  # channel becomes an observer on first contact and the ONLY thing that ever
  # released it was the room's own idle drain, five minutes after the last
  # frame. That is right for an open editor and badly wrong for a bulk first
  # sync, where each note needs its room for milliseconds and held it for
  # minutes — 2,000 rooms resident, bounded only by the LRU force-evicting them.
  #
  # A separate frame rather than a flag on `crdt_msg`, because releasing inside
  # that handler would race the reply: `relay_frame` is a cast and the room
  # answers observers asynchronously, so unobserving on the way out of a STEP1
  # can drop the STEP2 the client is waiting for. Only the client knows the
  # exchange is finished.
  #
  # Reuses the idle drain's own release + bookkeeping (`handle_note_room_drain`)
  # rather than adding a second teardown: that path unobserves and lets
  # `auto_exit` run `terminate/2` -> unbind -> checkpoint, so the body is
  # persisted. `CrdtRegistry.terminate_room/1` would NOT do — it brutal-kills to
  # avoid unioning a second lineage, which is correct for eviction and would
  # silently drop this room's edits.
  #
  # Rides the :handshake bucket: it is once-per-note connection bookkeeping, the
  # same shape as the STEP1 that opened the room.
  @impl true
  def handle_in("crdt_release", %{"doc_id" => doc_id}, socket) do
    case check_rate(socket, :handshake) do
      {:error, :rate_limited} ->
        {:reply, {:error, %{reason: "rate_limited"}}, socket}

      :ok ->
        case Map.get(socket.assigns.rooms, doc_id) do
          # Never observed here (already released, another channel's, or an id we
          # do not know). A no-op, not an error: the client releases
          # optimistically and must not have to track what the server holds.
          nil ->
            {:reply, {:ok, %{}}, socket}

          %{room: room} ->
            {:noreply, socket} = handle_note_room_drain(room, socket)
            {:reply, {:ok, %{}}, socket}
        end
    end
  end

  # The plugin's folder op (#2523 S4), owned by `Engram.Folders.Wire`.
  @impl true
  def handle_in("folder_op", payload, socket) when is_map(payload) do
    gated_reply(socket, "failed", fn ->
      case check_rate(socket, :handshake) do
        :ok ->
          %{current_user: user, vault: vault} = socket.assigns

          case Wire.apply_op(user, vault, payload, socket.assigns[:device_id]) do
            {:ok, ack} -> {:reply, {:ok, ack}, socket}
            {:error, reason} -> {:reply, {:error, %{reason: reason}}, socket}
          end

        {:error, :rate_limited} ->
          {:reply, {:error, %{reason: "rate_limited"}}, socket}
      end
    end)
  end

  def handle_in(_event, _payload, socket), do: unknown_event(socket)

  defp doc_state_generation(%{"adopt" => true}, _gen, _current), do: :ok

  defp doc_state_generation(_payload, gen, current) do
    case CrdtGeneration.check(gen, current) do
      # A client ahead of the row (a restore) has nothing to merge here
      # either; it adopts like a stale one.
      {:error, :room_unavailable} -> {:error, {:lineage_stale, current}}
      other -> other
    end
  end

  defp unknown_event(socket) do
    case check_rate(socket, :handshake) do
      :ok -> {:reply, {:error, %{reason: "bad_frame"}}, socket}
      {:error, :rate_limited} -> {:reply, {:error, %{reason: "rate_limited"}}, socket}
    end
  end

  # Carries the doc_id, unlike the genesis-seed rescue it mirrors — without it
  # an operator cannot tell WHICH note is poisoned, and a poisoned note is
  # exactly the thing that needs finding. Distinct telemetry event so this is
  # alertable separately from the benign genesis declines (review MEDIUM-3).
  defp log_doc_state_failed(note_id, kind) do
    Logger.warning(
      "crdt doc_state read failed",
      Metadata.with_category(:warning, :sync, doc_id: note_id, error_kind: kind)
    )

    :telemetry.execute([:engram, :crdt, :doc_state_failed], %{count: 1}, %{reason: kind})
  end

  # Returns the task's ref. The task RETURNS its reply and the channel sends
  # it (`handle_info({ref, reply})`), in the same step that frees the slot: a
  # task that replied to the socket itself raced its own :DOWN against the
  # client's next delete, which then hit the in-flight guard as `busy`.
  # The join refuses a user whose key is being rotated, but a frame can arrive
  # after that lock and before the disconnect. `rate_limited` with a wait, not
  # `busy`: the plugin takes any other reason for a folder op as final, and a
  # create that is only told to wait spends none of its attempts.
  #
  # A key lost partway raises (`DekUnavailableError`): answered with the
  # event's own retryable `failed_reason`. Unrescued it would end the socket
  # with every room on it.
  @rotation_retry_ms 10_000
  defp gated_reply(socket, failed_reason, fun) do
    case RotationGate.run(fun) do
      {:error, :rotation_in_progress} ->
        reply = %{reason: "rate_limited", retry_after_ms: @rotation_retry_ms}
        {:reply, {:error, reply}, socket}

      result ->
        result
    end
  rescue
    e in DekUnavailableError -> key_lost(socket, failed_reason, e)
  end

  defp key_lost(socket, failed_reason, %DekUnavailableError{reason: reason}) do
    Logger.warning(
      "crdt channel: #{failed_reason}, key unavailable",
      Metadata.with_category(:warning, :websocket,
        vault_id: socket.assigns.vault.id,
        reason: Engram.Crypto.format_dek_error(reason)
      )
    )

    {:reply, {:error, %{reason: failed_reason}}, socket}
  end

  defp delete_off_channel(socket, note_id, base_sv) do
    user = socket.assigns.current_user
    vault = socket.assigns.vault
    device_id = socket.assigns[:device_id]

    task =
      Task.Supervisor.async_nolink(Engram.TaskSupervisor, fn ->
        try do
          # Idempotent: a :not_found means the row is already gone, the
          # desired end state, so it still replies :ok. origin_device_id
          # (#970) lets THIS device drop its own note_changed echo.
          case RotationGate.gated(fn ->
                 Notes.delete_note_by_id(user, vault, note_id,
                   origin_device_id: device_id,
                   gate_timeout: Engram.Vaults.SeqGate.channel_wait_ms(),
                   base_sv: base_sv
                 )
               end) do
            # The note gained content this device never saw (#745): it stays,
            # and the client gets the live row to restore it. Terminal for the
            # plugin. The web may send it once more (`delete_retry_fields/3`).
            {:error, :stale_base} ->
              retry = delete_retry_fields(user, vault, note_id)

              {:error,
               Map.merge(retry, %{
                 reason: "stale_base",
                 change: Notes.change_by_id(user, vault, note_id)
               })}

            {:error, :bad_base} ->
              {:error, %{reason: "bad_base"}}

            result when result in [:ok, {:error, :not_found}] ->
              {:ok, %{doc_id: note_id}}

            # The key could not be loaded: the note is still live (#3459).
            {:error, reason} ->
              delete_failed(reason)
          end
        rescue
          # A shed wait is load, not a fault: a retryable reason, which both
          # clients' op queues retry on backoff.
          _ in [Engram.Vaults.SeqGate.BusyError, Engram.Crypto.RotationInProgressError] ->
            {:error, %{reason: "busy"}}

          # Anything else still answers (also retryable), rather than leaving
          # the client to its 10s push timeout. The reason is never echoed.
          e ->
            delete_failed(e)
        end
      end)

    task.ref
  end

  # Retryable for both clients' op queues.
  defp delete_failed(cause) do
    Logger.error("crdt_delete failed: #{Engram.Telemetry.error_kind(cause)}", category: :sync)
    {:error, %{reason: "delete_failed"}}
  end

  # `state_vector` and `unsaved_edits` (`CrdtTransport.delete_retry_base/3`),
  # absent when the doc cannot be read: the client then keeps the note. Call it
  # before the row is read.
  defp delete_retry_fields(user, vault, note_id) do
    case CrdtTransport.delete_retry_base(user, vault, note_id) do
      {:ok, base} -> Map.update!(base, :state_vector, &Engram.Native.encode64/1)
      {:error, _} -> %{}
    end
  end

  # The optional `mtime` / `ctime` the plugin attaches to a frame (epoch
  # seconds), validated by `FileTime.from_frame/2`: `{mtime_at, ctime_at}`,
  # either nil. An old plugin sends none: `{nil, nil}`.
  defp frame_times(payload) do
    now = DateTime.utc_now()
    {FileTime.from_frame(payload["mtime"], now), FileTime.from_frame(payload["ctime"], now)}
  end

  # An edit frame's times go to the ROOM's memory, never the DB: the checkpoint
  # that already runs writes them (`CrdtCheckpoint`). Only forwarded when they
  # add something (a later mtime, a first ctime) per this channel process, so a
  # steady stream of edits costs no room call for an unchanged time.
  defp hand_room_times(socket, doc_id, payload) do
    _ =
      with {m, c} when not (is_nil(m) and is_nil(c)) <- frame_times(payload),
           %{room: room} <- Map.get(socket.assigns.rooms, doc_id),
           {m, c} when not (is_nil(m) and is_nil(c)) <- unseen_times(room, m, c) do
        CrdtTransport.put_file_times(room, m, c)
      end

    :ok
  end

  # Remembers (in this channel's process dictionary) the newest mtime and
  # whether a ctime went out per ROOM (a new room starts empty, so a time the
  # old one lost before its checkpoint can go again); returns only what is new.
  # Dropped by `forget_times/1` wherever the socket lets a room go.
  defp unseen_times(room, m, c) do
    key = {:crdt_times_sent, room}
    {sm, sc} = Process.get(key, {nil, nil})
    m = if m && (is_nil(sm) or DateTime.compare(m, sm) == :gt), do: m
    c = if c && is_nil(sc), do: c
    Process.put(key, {m || sm, c || sc})
    {m, c}
  end

  defp forget_times(room), do: Process.delete({:crdt_times_sent, room})

  # `crdt_create` (rare, once per note): one metadata statement beside the
  # genesis, only when times were sent (`Notes.put_frame_times/5`).
  defp put_frame_times(socket, note_id, payload) do
    _ =
      with true <- Map.has_key?(payload, "mtime") or Map.has_key?(payload, "ctime") do
        Notes.put_frame_times(
          socket.assigns.current_user,
          socket.assigns.vault,
          note_id,
          payload["mtime"],
          payload["ctime"]
        )
      end

    :ok
  rescue
    e ->
      Logger.warning(
        "crdt_frame_times_failed",
        Metadata.with_category(:warning, :sync, reason: inspect(Engram.Telemetry.error_kind(e)))
      )

      :ok
  end

  # An exact repeat (same `update_id`, checked against `b64`) of an update this
  # node already applied is answered from memory with the head that apply
  # returned: no decode, no room. Why that is safe: `Engram.Notes.DocUpdateDedup`.
  # A frame with no id, or a malformed one, takes the apply path unchanged.
  # The repeat's mtime/ctime are dropped with it: the same bytes carry no edit,
  # and the next real edit brings the file times along.
  defp deduped_doc_update(socket, note_id, b64, payload) do
    vault_id = socket.assigns.vault.id
    update_id = DocUpdateDedup.update_id(payload, b64)

    # Parsed before the dedup lookup, so a malformed `gen` is refused even
    # for a repeat. A compaction forgets the note's dedup entries, so a
    # remembered head is always of the current lineage.
    with {:ok, gen} <- CrdtGeneration.from_payload(payload),
         do: deduped_doc_update(socket, {vault_id, note_id, update_id}, b64, payload, gen)
  end

  defp deduped_doc_update(socket, {vault_id, note_id, update_id}, b64, payload, gen) do
    case DocUpdateDedup.lookup(vault_id, note_id, update_id) do
      {:ok, head} ->
        :telemetry.execute([:engram, :crdt, :doc_update_dedup], %{count: 1}, %{})
        {:ok, %{head: head}}

      :miss ->
        # Before the apply: a forget that lands during it must win.
        epoch = DocUpdateDedup.epoch(note_id, update_id)

        with {:ok, frame} <- decode_frame(b64),
             :ok <- guard_frame(frame),
             {:ok, update} <- take_sync_update(frame),
             {:ok, %{head: head}} = ok <-
               apply_room_free(
                 socket,
                 &CrdtTransport.apply_update(
                   &1,
                   &2,
                   note_id,
                   update,
                   :room_free_update,
                   frame_times(payload),
                   gen
                 )
               ) do
          :ok = DocUpdateDedup.remember(vault_id, note_id, update_id, epoch, head)
          ok
        end
    end
  end

  # Run the apply on a task so the ROOM'S OBSERVER is that task, not this
  # channel — the whole mechanism behind `crdt_doc_update`. `async_nolink` for
  # isolation: an apply that raises must cost one note, never the socket's other
  # rooms. The supervisor also propagates `$callers`, which is what lets the
  # task reach the Repo (and, in tests, the sandbox connection this channel is
  # allowed on).
  # `apply` is `(user, vault -> result)`, run on the task.
  defp apply_room_free(socket, apply) do
    user = socket.assigns.current_user
    vault = socket.assigns.vault

    task =
      Task.Supervisor.async_nolink(Engram.TaskSupervisor, fn ->
        RotationGate.run(fn -> apply.(user, vault) end)
      end)

    case Task.yield(task, @room_free_apply_ms) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, {:applier_crashed, Engram.Telemetry.error_kind(reason)}}

      nil ->
        # Deliberately NOT `Task.shutdown`. Killing the applier between
        # `ensure_started` and `observe` would leave a room with no observer at
        # all, which is strictly worse than the residency this frame removes —
        # it would then depend on the idle drain alone to reap. Let it finish
        # and disown it; the write is idempotent, so the client's fallback
        # handshake converges on the same state either way.
        #
        # Take `ignore`'s RESULT rather than discarding it. `Task.yield`'s
        # timeout branch does not demonitor, so the alias is still live when it
        # returns nil, and `Task.ignore` does a `receive` FIRST — it hands back
        # `{:ok, result}` whenever the reply landed in that gap. Discarding it
        # answers `doc_update_failed` for a write that demonstrably SUCCEEDED,
        # and the gap is a scheduler slice plus a mailbox scan wide, not a
        # narrow race.
        case Task.ignore(task) do
          {:ok, result} -> result
          _ -> {:error, :apply_timeout}
        end
    end
  end

  # Engram-obsidian#658. A heal is STEP1 -> our STEP2 + our own trailing STEP1
  # (y_ex sync.rs), and 1.38/1.39 plugins `crdt_release` after the STEP2. Their
  # answer to the trailing STEP1 is a STEP2 for a doc this socket just released,
  # and `ensure_room` started a second room per heal for it
  # (room_start{source="handshake"} doubled). So that STEP2 never re-attaches
  # the socket: on the room-free applier task it is dropped when the persisted
  # doc already covers it, and otherwise applied through the same room-free
  # write `crdt_doc_update` uses, so an update the server lacks is never lost.
  #
  # Scoped to docs this socket RELEASED (`drained`), not to any unroomed doc: a
  # STEP2 after a room CRASH may come from a live editor that needs the socket
  # observing again, so it keeps the room path. STEP1 and sync_update frames
  # always keep it. `drained` clears on overflow, which only costs a room.
  defp deliver(socket, doc_id, <<0, 1, _::binary>> = frame, class, gen) do
    if released_here?(socket, doc_id),
      do: deliver_released_step2(socket, doc_id, frame, gen),
      else: deliver_via_room(socket, doc_id, frame, class, gen)
  end

  defp deliver(socket, doc_id, frame, class, gen),
    do: deliver_via_room(socket, doc_id, frame, class, gen)

  # The generation check is against the room's own generation, cached with
  # its pid (it never changes: a compaction kills the room). A STEP1 from a
  # stale client is refused too, so no old-lineage doc is ever answered with
  # new-lineage bytes.
  #
  # A refused client must not stay an observer: it would be pushed every
  # update of the other lineage. So the room is released at once (the
  # channel's own drain path), and the released socket rides the error.
  defp deliver_via_room(socket, doc_id, frame, class, gen) do
    with {:ok, socket, %{room: room} = entry} <- ensure_room(socket, doc_id, class),
         {:ok, socket} <- fence_room(socket, doc_id, entry, gen),
         :ok <- guard_size(room, frame),
         :ok <- relay_frame(room, frame),
         :ok <- confirm_appended(room, frame),
         do: {:ok, socket}
  end

  defp released_here?(%{assigns: assigns}, doc_id),
    do: not is_map_key(assigns.rooms, doc_id) and MapSet.member?(assigns.drained, doc_id)

  # A room that will not release yet (`:retry`) stays cached, marked
  # `fenced`: `handle_info({:yjs, ...})` pushes it nothing until a frame of
  # the room's generation clears the mark.
  defp fence_room(socket, doc_id, %{room: room, gen: room_gen} = entry, gen) do
    case fence_generation(gen, room_gen) do
      :ok ->
        {:ok, put_room_entry(socket, doc_id, Map.delete(entry, :fenced))}

      {:error, refusal} ->
        reason = if refusal == :room_unavailable, do: {:lineage_ahead, room_gen}, else: refusal
        {:noreply, socket} = handle_note_room_drain(room, socket)

        socket =
          case Map.fetch(socket.assigns.rooms, doc_id) do
            {:ok, kept} -> put_room_entry(socket, doc_id, Map.put(kept, :fenced, true))
            :error -> socket
          end

        {:error, {:fenced, reason, socket}}
    end
  end

  defp put_room_entry(socket, doc_id, entry),
    do: assign(socket, :rooms, Map.put(socket.assigns.rooms, doc_id, entry))

  defp fence_generation(gen, room_gen) do
    with {:error, kind} = err <- CrdtGeneration.check(gen, room_gen) do
      :telemetry.execute([:engram, :crdt, :generation_fence], %{count: 1}, %{
        at: :channel,
        kind: if(match?({:lineage_stale, _}, kind), do: :stale, else: :ahead)
      })

      err
    end
  end

  defp deliver_released_step2(socket, doc_id, frame, gen) do
    with {:ok, note_id} <- cast_doc_id(doc_id),
         {:ok, update} <- decode_step2(frame) do
      result =
        apply_room_free(
          socket,
          &CrdtTransport.apply_unless_covered(&1, &2, note_id, update, :trailing_step2, gen)
        )

      emit_unroomed_step2(result)
      with :ok <- step2_result(result), do: {:ok, socket}
    end
  end

  # A STEP2 that will not decode will not decode on a resend either.
  defp decode_step2(frame) do
    take_sync(frame, :sync_step2, :doc_update_failed)
  rescue
    # Same discipline as `crdt_doc_update`: the decode NIF runs on THIS process,
    # and a raise here would cost the socket every room it holds.
    _ -> {:error, :doc_update_failed}
  end

  @doc false
  # Public so the timeout / crashed-applier arms, which push/3 cannot drive
  # deterministically, are testable. Every failure replies (doc_id is a proven
  # UUID, so echoing it is safe). Not-found and too-large keep their own
  # replies. A malformed or dependency-missing update will not land on a resend:
  # doc_update_failed. Anything else (timeout, crashed applier, dead room) may
  # still land, and a resend is idempotent: room_unavailable.
  @spec step2_result({:ok, term()} | {:error, term()}) ::
          :ok
          | {:error,
             :doc_update_failed
             | :not_found
             | :note_too_large
             | :room_unavailable
             | {:lineage_stale, non_neg_integer()}}
  def step2_result({:ok, _}), do: :ok

  def step2_result({:error, {:lineage_stale, _}} = stale), do: stale

  def step2_result({:error, reason}) when reason in [:not_found, :note_too_large],
    do: {:error, reason}

  def step2_result({:error, reason}) when reason in [:invalid_update, :missing_dependencies],
    do: {:error, :doc_update_failed}

  def step2_result({:error, _reason}), do: {:error, :room_unavailable}

  defp emit_unroomed_step2(result) do
    outcome =
      case result do
        {:ok, :covered} -> :covered
        {:ok, _} -> :applied
        {:error, _} -> :failed
      end

    :telemetry.execute([:engram, :crdt, :unroomed_step2], %{count: 1}, %{outcome: outcome})
  end

  defp log_doc_update_failed(note_id, reason) do
    Logger.warning(
      "crdt room-free doc_update failed",
      Metadata.with_category(:warning, :sync, doc_id: note_id, error_kind: safe_kind(reason))
    )

    :telemetry.execute([:engram, :crdt, :doc_update_failed], %{count: 1}, %{
      reason: safe_kind(reason)
    })
  end

  # The reason term is never echoed or logged raw — the crypto/KMS class can
  # embed a wrapped DEK, same rule `log_create_failed` follows.
  defp safe_kind({:applier_crashed, kind}), do: kind
  defp safe_kind(reason) when is_atom(reason), do: reason
  defp safe_kind(reason), do: Engram.Telemetry.error_kind(reason)

  defp note_id_or_nil(doc_id) when is_binary(doc_id) do
    case Ecto.UUID.cast(doc_id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp note_id_or_nil(_), do: nil

  # Genesis-time content seed WITHOUT a room (#1409). A brand-new note has no
  # collaborators — no awareness peers, no fan-out subscribers, nobody to
  # serialize against — so paying for a SharedDoc actor (plus its :global name,
  # checkpoint timer, observer monitor and LRU slot) to perform what is really an
  # insert is what made a 1,700-file import allocate ~2,000 processes and 324 MB.
  # A throwaway Yex.Doc runs the SAME apply-and-checkpoint code the room's
  # persistence layer runs, then goes out of scope.
  #
  # Returns whether the body is DURABLY READABLE afterwards, not whether we tried.
  # `CrdtCheckpoint.checkpoint/5` deliberately never raises and returns `:ok` even
  # when it skips (DEK rotation in progress, deleted user — see #1341), which is
  # correct for its room-terminate caller and actively wrong here: a `true` reply
  # makes the plugin stamp its local body as the synced baseline and stop, so a
  # skipped checkpoint would silently lose the file with no later bind to replay
  # from. Every `false` path falls back to the client's existing crdt_msg seed.
  # What the seed path did tells us about US; the ROW tells us what the client
  # actually faces. Where they disagree the row wins.
  #
  # Inferring "the row is empty" from "we did not write" is what made `:absent`
  # lie (#476, second wave): `genesis_crdt_note/4` answers `{:ok, note}` for an
  # idempotent same-path retry, an E2 rename-as-move, and a tombstone resurrect
  # — all of which can carry a full body — so a bodyless or undecodable create
  # against any of them reported "push, the row is empty" and the client minted
  # a rival lineage. Verified by repro: `reply=%{genesis: "absent"}` with
  # `row_content="base body"`.
  #
  # The inverse lied too: `fold_row_and_tail/4` collapses "note not found",
  # "snapshot undecryptable" and "DEK unavailable" into one `:error`, which
  # became `:occupied` = "never push" for a row that is provably EMPTY. A
  # transient KMS blip therefore told the client its body was unnecessary,
  # permanently.
  #
  # `:room_busy` is deliberately NOT reconciled: `require_room_free/1` only
  # proves a process is registered, and that room's in-memory doc can hold
  # content the row has not seen, so the row is not authoritative for it. It
  # reports `occupied`, which under the client's adopt-then-diff contract means
  # "acquire the lineage, then send a diff" — correct whether or not the room
  # actually holds anything.
  # `seeded` is retained for older plugins, but it is a LOSSY view of `genesis`
  # and must never again be the only thing on the wire (#476).
  #
  # Every SUCCESSFUL create reply goes through here (error replies do not), so
  # the reply OUTCOME is counted here
  # (Engram.PromEx.Crdt, `genesis_reply_total`). An `occupied` answer to a
  # duplicate create is where the plugin can drop an edit
  # (engram-app/Engram-obsidian#645). Tags are two closed atom sets; never ids.
  # The full set of pairs is `Engram.PromEx.Crdt.genesis_reply_tags/0` (seeded
  # at 0 on boot); a new outcome or client here must be added there, which the
  # "genesis_reply telemetry" channel tests enforce.
  defp reply_created(note, genesis, socket) do
    :telemetry.execute([:engram, :crdt, :genesis_reply], %{count: 1}, %{
      outcome: genesis,
      client: activity_surface(socket.assigns[:client_type])
    })

    reply = %{doc_id: note.id, seeded: genesis == :stored, genesis: wire_genesis(genesis)}

    {:reply,
     {:ok,
      Map.merge(reply, Wire.create_reply(socket.assigns.current_user, socket.assigns.vault, note))},
     socket}
  end

  # A rival lineage is `occupied` on the wire (released plugins adopt on it) and
  # its own value on the metric, so the doublings avoided show on the dashboard.
  defp wire_genesis(:rival_lineage), do: "occupied"
  defp wire_genesis(genesis), do: Atom.to_string(genesis)

  defp reconcile_with_row(:stored, _note), do: :stored
  defp reconcile_with_row(:rival_lineage, _note), do: :rival_lineage

  # Authoritative: both read something fresher than the caller's note snapshot.
  defp reconcile_with_row(:room_busy, _note), do: :occupied
  defp reconcile_with_row(:declined, _note), do: :occupied

  # Non-authoritative: we never read the row (`:absent`) or could not
  # (`:unreadable`), so the snapshot is the best evidence there is.
  defp reconcile_with_row(outcome, note) when outcome in [:absent, :unreadable] do
    if row_has_body?(note), do: :occupied, else: :absent
  end

  # `genesis_crdt_note/4` returns a DECRYPTED note (`decrypt_or_raise!`), so
  # `content` is plaintext here. A nil content means we could not establish
  # emptiness — answer `:occupied`, which costs one adopt round trip and cannot
  # double, where `:absent` would push blind.
  defp row_has_body?(%{content: content}) when is_binary(content), do: content != ""
  defp row_has_body?(_note), do: true

  # The genesis frame, decoded and applied to a fresh doc: `{:ok, doc}`, or
  # `{:error, reason}` naming why the client must seed through a room
  # instead. Pure; the row is not read here.
  defp genesis_body(nil, _path), do: {:error, :no_b64}

  defp genesis_body(b64, path) when is_binary(b64) do
    with {:ok, frame} <- decode_genesis_frame(b64),
         :ok <- guard_genesis_frame(frame),
         # CRDT projects to `notes.content` for MARKDOWN only — `checkpoint/5`
         # routes a non-`.md` doc to `do_structural_checkpoint`, which never
         # touches content. A `.canvas` genesis frame therefore projects
         # `text_of/1 == ""` against a fresh (also `""`) row, hits
         # seed_against/6's idempotent clause, and reports `seeded: true`
         # having written nothing — the client then stamps its body as synced
         # and stops. Unreachable today only because the plugin gates `.md`
         # client-side; the server's contract must not depend on that (#1409).
         # Same `.md` test CrdtDeliver and CrdtCheckpoint already use.
         :ok <- require_markdown(path),
         {:ok, update} <- take_sync_update(frame) do
      apply_genesis_update(update)
    end
  end

  defp genesis_body(_b64, _path), do: {:error, :b64_not_binary}

  defp body_doc({:ok, doc}), do: doc
  defp body_doc({:error, _}), do: nil

  # A fresh row inserted with the genesis body (Notes.genesis_insert_bare/7):
  # nothing left to write. Inside the row transaction, after the insert: the
  # interleave seam parks here so a test can race a room or a writer against
  # the commit. The two post-commit steps a seeded checkpoint
  # takes still apply: evict a room that raced the create, and fan the state
  # out to the vault's idle devices (see seed_detached/4 for both).
  defp seeded_by_insert(user, vault, note) do
    interleave_hook(:genesis_seed_before_write)
    Repo.after_commit(fn -> evict_racing_room(note.id) end)
    Repo.after_commit(fn -> CrdtDeliver.fanout_idle(user, vault.id, note) end)
    seed_outcome(:stored)
    :stored
  end

  defp maybe_seed_detached(user, vault, %{id: note_id}, {:ok, doc}) do
    # Two writers, one document: a room holds the doc in memory and would
    # later checkpoint over anything written behind its back. CheckpointNote
    # snoozes on this exact condition (checkpoint_note.ex:50); a channel
    # cannot snooze, so we decline and let the client's crdt_msg path — which
    # goes THROUGH the room — do it.
    #
    # This check is a CHEAP, NON-authoritative fast path only — it just
    # avoids the write below when a room OBVIOUSLY already exists. A room can
    # `ensure_started` (and `CrdtPersistence.bind/3` can hydrate) right after
    # this `lookup` returns nil but before our write commits.
    # `checkpoint/5`'s `captured_version:` CAS does NOT close that window on
    # its own — a room merely starting never bumps `notes.version`, only a
    # COMMITTED checkpoint does. That window is closed AFTER the write
    # instead, by `evict_racing_room/1` below (#1409).
    case require_room_free(note_id) do
      :ok ->
        outcome = seed_detached(user, vault, note_id, doc)

        # Report the OUTCOME, not a two-way collapse of it. `:write_declined`
        # covered a benign concurrent-write decline, an unreadable row, AND a
        # raised write — the first is routine at import scale, the other two
        # are data-loss events, and on the dashboard they were one bar.
        seed_outcome(outcome)
        outcome

      {:error, reason} ->
        not_seeded(reason)
    end
  end

  defp maybe_seed_detached(_user, _vault, _note, {:error, reason}), do: not_seeded(reason)

  # Every reason here means "the client falls back to its crdt_msg seed", and
  # THAT is what allocates a room per imported note (#1409). Each step returns
  # a DISTINCT reason atom rather than a bare `{:error, _}`, so a malformed
  # frame, a crafted state vector and a NIF apply failure (a client bug, an
  # attack and a server fault) stay apart on the dashboard.
  defp not_seeded(reason) do
    seed_outcome(reason)
    # A room owning the doc is NOT an empty server: its in-memory doc can hold
    # content the row does not show yet, so pushing a full body against it is
    # the same doubling hazard as a decline (#476). Every other reason — no or
    # non-binary b64, a non-markdown path, a frame we could not decode, guard
    # or apply — means the row is untouched and the client's push is the only
    # thing that will ever fill it.
    if reason == :room_already_exists, do: :room_busy, else: :absent
  end

  # `with` steps for maybe_seed_detached/4. Each maps its underlying call onto a
  # reason atom unique to THAT step — the whole point of the split. Thin on
  # purpose: the reasoning for each check stays at the call site above.
  defp decode_genesis_frame(b64) do
    case decode_frame(b64) do
      {:ok, frame} -> {:ok, frame}
      _ -> {:error, :frame_decode_failed}
    end
  end

  defp guard_genesis_frame(frame) do
    case guard_frame(frame) do
      :ok -> :ok
      _ -> {:error, :frame_unsafe}
    end
  end

  defp require_markdown(path) do
    if CrdtBridge.markdown_path?(path), do: :ok, else: {:error, :not_markdown}
  end

  defp take_sync_update(frame), do: take_sync(frame, :sync_update, :not_sync_update)

  defp take_sync(frame, kind, error) do
    case Yex.Sync.message_decode(frame) do
      {:ok, {:sync, {^kind, update}}} -> {:ok, update}
      _ -> {:error, error}
    end
  end

  defp require_room_free(note_id) do
    if CrdtRegistry.lookup(note_id) == nil, do: :ok, else: {:error, :room_already_exists}
  end

  defp apply_genesis_update(update) do
    case apply_detached(update) do
      {:ok, doc} -> {:ok, doc}
      _ -> {:error, :apply_failed}
    end
  end

  # Why a genesis body did or did not get seeded roomlessly.
  #
  # `reason` is a small CLOSED SET OF ATOMS and nothing else rides along. An
  # earlier revision passed the raw error term as a `detail` key with a comment
  # saying it must never become a tag — but nothing enforced that, and any
  # handler doing `inspect(meta)` would have leaked it. These terms are exactly
  # the class line 418 of this module warns about ("error_kind/1, never
  # inspect(reason)"): they can embed a wrapped DEK or a provider response body.
  # The per-step tags above carry the diagnostic value the term used to.
  defp seed_outcome(reason) when is_atom(reason) do
    :telemetry.execute([:engram, :crdt, :genesis_seed], %{count: 1}, %{reason: reason})
  end

  # Test-only seam (#1409): fires just before the write transaction below, so a
  # test can register a room in exactly the window `evict_racing_room/1` exists
  # to clean up after. Reuses CheckpointInterleave's
  # `:checkpoint_interleave_hook` env key / park-release protocol
  # (test/support/checkpoint_interleave.ex) — same convention as
  # CrdtCheckpoint.interleave_hook/1 and Notes.interleave_hook/1. `nil` in
  # every environment that doesn't arm it.
  #
  # SHORT transaction, then the write OUTSIDE it (#1409 H3). The earlier shape
  # wrapped `checkpoint/5` in this function's own `Repo.with_tenant`, which made
  # checkpoint's inner one re-entrant: ONE pooled connection was then held across
  # two decrypting reads, a version read, a row read, an AES encrypt of the full
  # state, an `update_all` and two Oban inserts — the measured 7.5-101ms, per
  # note, on the channel process. At import scale that is the 2026-07-09
  # pool-exhaustion shape this whole change cites as its motivation.
  #
  # `Workers.CheckpointNote` already solved this exact problem the same way:
  # `rebuild_detached/3` reads the row + folds the tail in ONE short tenant
  # transaction and returns a token; `finalize/1` then calls `checkpoint/5`,
  # which opens its OWN transaction. Two short holds instead of one long one, and
  # checkpoint's post-commit work (the EmbedNote/ExtractNoteLinks enqueues and
  # `CrdtDeliver.announce_ready`, which sit AFTER its `with_tenant` block) goes
  # back to being genuinely post-commit instead of firing inside our outer txn.
  #
  # Splitting the row read out of the write's transaction costs no safety: at
  # READ COMMITTED a concurrent commit is visible to the NEXT statement even
  # inside one transaction, so the enclosing txn never fenced the clause
  # selector. `checkpoint_write/6` is what actually fences — unconditionally on
  # `snapshot_fence/2` (the row's `seq` + `crdt_state_nonce` pre-image, #1360)
  # and, layered on top, the `captured_version` CAS (#902). A REST/MCP write
  # landing in the gap fails one of those, the write aborts, `row_state_after_write/4`
  # reports `:occupied` (a concurrent write filled the row), and the client
  # adopts that lineage instead of pushing a rival one.
  #
  # The interleave hook fires before the fold so a test can register a room in
  # the window `evict_racing_room/1` cleans up after. Reuses
  # CheckpointInterleave's `:checkpoint_interleave_hook` env key / park-release
  # protocol — same convention as CrdtCheckpoint.interleave_hook/1 and
  # Notes.interleave_hook/1. `nil` in every environment that doesn't arm it.
  defp seed_detached(user, vault, note_id, doc) do
    _ = note_id
    interleave_hook(:genesis_seed_before_write)

    # The frame's OWN projection — what the CLIENT holds — captured before the
    # fold mutates `doc`. Distinct from the union below, and the distinction is
    # load-bearing (#1409).
    genesis_text = CrdtBridge.text_of(doc)

    {row_state, wrote?, row} = classify_genesis(user, vault, note_id, doc, genesis_text, 1)

    # A CONFIRMED write, not merely an attempted one (#1409 M2). `wrote?` alone
    # is "we took the write clause" — `checkpoint/5` can still silently no-op
    # inside it (a DEK rotation skip, `{:skip, :no_crdt_state}`,
    # a lost snapshot fence, `{:abort, _}`), and evicting on the attempt
    # kills a room that is still perfectly consistent with the row. That is not
    # free: `handle_info({:DOWN, ...})` only clears server-side assigns, so no
    # frame reaches the socket and an open-but-idle editor stays bound to a dead
    # room until its next outbound message. `row_state == :stored` alone is not
    # the gate
    # either — it is `true` for the idempotent no-write clause, whose racing room
    # is equally innocent. Both together mean "we changed the row", which is
    # exactly when a racing room can be stale and the fan-out has something true
    # to say.
    if wrote? and row_state == :stored do
      # Both act on the row other processes read, and the seed can now run
      # inside the genesis row transaction (Notes.genesis_crdt_note/5 `:seed`),
      # so they wait for its commit.
      Repo.after_commit(fn -> evict_racing_room(note_id) end)

      # The other half of removing the room (#1409, found by the first paired
      # e2e run: device B created the file at 0 bytes and never filled it).
      # `note_yjs_update` — the per-vault live fan-out that makes a SECOND
      # device materialize the body — is emitted from
      # `CrdtPersistence.update_v1/4`, which runs INSIDE the room GenServer. No
      # room means it never fired, and `announce_ready` (from checkpoint/5)
      # says a note EXISTS but carries no content. That is exactly the
      # first-delivery gap `CrdtDeliver.fanout_idle/3` already closes for
      # REST/MCP writes, so reuse it rather than grow a second emitter: same
      # full-state payload, same topic, and the same `FanoutPacer` pacing, so a
      # 1,700-note import enqueues COLD and drains at a bounded rate instead of
      # emitting 1,700 unpaced broadcasts. Best-effort and post-commit — it
      # skips silently if the row carries no state (the checkpoint no-op'd).
      #
      # Fed the row the read-back just loaded: re-reading it (and the user)
      # inside fanout_idle/3 cost a tenant transaction per create (#1877).
      Repo.after_commit(fn -> CrdtDeliver.fanout_idle(user, vault.id, row) end)
    end

    # #476: the caller needs to know WHICH kind of "not stored" this was, because
    # they demand opposite things of the client.
    #
    # This used to be derived from `{seeded?, wrote?}`, where `wrote?` alone
    # decided between `:absent` and `:declined` — i.e. the CODE PATH decided what
    # the row contained. That is the same inference this module already learned
    # not to make: a write that aborts under `snapshot_fence/2` or the
    # `captured_version` CAS aborts precisely BECAUSE the row was filled by a
    # concurrent write, and it reported `:absent` ("the row is empty, push").
    #
    # Now every arm comes from something that actually READ the row.
    case row_state do
      # The row projects our bytes. The client adopts; nothing to send.
      :stored ->
        :stored

      # The post-write read-back found the row genuinely EMPTY: the checkpoint
      # silently skipped (DEK rotation, `{:skip, :no_crdt_state}`). Nothing but
      # the client's push will ever fill it, so it must push — reconciled against
      # the caller's note snapshot, which is the more conservative of the two
      # reads and the only one that knows about resurrects and renames.
      :empty ->
        :absent

      # Either `seed_against/7`'s catch-all (it read a DIFFERENT body at fold
      # time) or the post-write read-back finding one. Both reads are FRESHER
      # than the note snapshot the caller holds, so this is authoritative and
      # must not be reconciled away.
      :occupied ->
        :declined

      # The row projects the frame's text under ANOTHER lineage. Its own
      # outcome (not `:declined`) so the dashboard counts the doublings this
      # avoids; the reply still says `occupied`, which released plugins read.
      :rival ->
        :rival_lineage

      # We never managed to read the row at all.
      :unreadable ->
        :unreadable
    end
  rescue
    e ->
      # A raised query (connection loss, etc.) must cost this note its seed,
      # never the channel — same discipline as apply_detached/1.
      # `CrdtCheckpoint.checkpoint/5` itself still never raises.
      # Carries `doc_id`, unlike the version this replaces. Without it an
      # operator could see that a seed failed but not WHICH note lost its body,
      # while every sibling log in this module (log_create_failed/3,
      # log_dropped/3, evict_racing_room/1) already carried it.
      Logger.warning(
        "crdt genesis detached seed write failed",
        Metadata.with_category(:warning, :sync,
          doc_id: note_id,
          error_kind: Engram.Telemetry.error_kind(e)
        )
      )

      # Row state unknown after a raise — reconcile against the row rather than
      # guessing. Guessing `:occupied` here meant a transient fault told the
      # client its body was unnecessary, permanently.
      :unreadable
  end

  # Fold the row and tail into the frame's doc and decide what the create is.
  # Returns `{row_state, wrote?, row}` for seed_detached/4.
  #
  # The row already projecting exactly the frame's text is the case that needs
  # care, because the client acts on `:stored` by applying THIS frame to its
  # own doc as the server's state. The answer depends on LINEAGE, not text:
  #
  #   * The fold applied nothing (no snapshot, no tail: a note untouched since
  #     the 2026-07 crdt_state wipe). The row has no lineage yet, so the frame
  #     may BECOME it. First writer wins: the write is conditional on the row
  #     still having no state, so of two concurrent creates exactly one lands
  #     and the other re-folds onto the winner's state below.
  #   * The union still projects the frame's text, exactly: the frame's lineage
  #     is the row's own (an identical frame re-sent). `:stored`, nothing to do.
  #   * Otherwise the frame is a RIVAL, built in a fresh doc (a lost-ack retry
  #     that rebuilt it, or a create racing a REST write of the same text):
  #     under YATA the union projects the body twice, and a client told
  #     `:stored` would hold that union after the server's next update reached
  #     it (e2e test_84). Nothing is written; the reply is `occupied`, which
  #     released plugins (checked: 1.36.0, the floor, and 1.40.0) answer by
  #     adopting the row's lineage over `crdt_doc_state`.
  #
  # `retries` bounds the re-fold after a lost first-writer race to one.
  defp classify_genesis(user, vault, note_id, doc, genesis_text, retries) do
    case fold_row_and_tail(user, vault, note_id, doc) do
      # An empty frame on an empty lineage-less row has nothing to double, and
      # the checkpoint would skip a "" projection over a stateless row anyway
      # (`ensure_projection_safe`): it stays the dry `stored` below.
      {:ok, ^genesis_text, prune_ids, false} when genesis_text != "" ->
        case seed_write(user, vault, note_id, doc, genesis_text, prune_ids, expect_no_state: true) do
          {:stale, _, _} when retries > 0 ->
            # Another create claimed the lineage first. Nothing of ours landed
            # and the fold applied nothing, so `doc` is still the bare frame:
            # re-fold it onto the winner's state and judge it like any other.
            classify_genesis(user, vault, note_id, doc, genesis_text, retries - 1)

          {:stale, _, _} ->
            {:rival, false, nil}

          written ->
            written
        end

      {:ok, ^genesis_text, _prune_ids, _lineage?} ->
        if CrdtBridge.text_of(doc) == genesis_text,
          do: {:stored, false, nil},
          else: {:rival, false, nil}

      {:ok, row_content, prune_ids, _lineage?} ->
        # The union is read AFTER the fold: with the stored snapshot and any
        # tail rows folded in, THIS is what `checkpoint/5` commits and what
        # `row_state_after_write/4` must compare the row against.
        seed_against(
          user,
          vault,
          note_id,
          doc,
          CrdtBridge.text_of(doc),
          row_content,
          prune_ids
        )

      # Could not READ the row (note gone, snapshot undecryptable, DEK/KMS
      # down). Not a decline — we learned nothing about what the row holds.
      :error ->
        {:unreadable, false, nil}
    end
  end

  # ONE short tenant transaction: read the clause selector and fold the durable
  # tail-log into `doc`. Returns `{:ok, row_content, prune_ids}`, where
  # `prune_ids` is the EXACT set of tail rows folded — `checkpoint/5` then prunes
  # only those. Verbatim `CheckpointNote.rebuild_detached/3`'s recipe, for
  # verbatim the same reason.
  #
  # Folding the tail is not optional (#1409 H2, data loss). In the seed window a
  # device can open the note, have `bind/3` hydrate the still-bare row into an
  # EMPTY doc, type, and land a tail row via `update_v1/4` — while
  # `notes.content` is STILL `""`, because the room's checkpoint is debounced by
  # seconds. Without this fold our txn sees `""`, takes the write clause, and
  # `union_with_row_state/3` folds the row's (absent) snapshot with the genesis
  # doc ALONE. We would then write content + a fresh `seq` and
  # `evict_racing_room/1` would brutal-kill the room whose debounced checkpoint
  # was the only thing that would ever have materialized that edit. Nothing
  # downstream recovers it: `fanout_idle/3` reads `crdt_state_ciphertext` only,
  # and `crdt_catchup_since` ships `notes.content`, so an offline device pages
  # our seq, writes our content, advances its cursor, and the edit is gone.
  #
  # Empty on the happy path (a genesis note has no tail), so this costs one
  # indexed, usually-zero-row query.
  #
  # ORDER IS LOAD-BEARING: stored snapshot FIRST, then the tail — the order
  # `rebuild_detached/3` and `bind/3` both use. A tail delta's causal parents can
  # live in `crdt_state`, and yrs BUFFERS a delta whose parents are missing: it
  # would be excluded from `encode_state_as_update` yet STILL land in
  # `prune_ids`, because `apply_tail_rows/4` records the row id on decrypt
  # success and discards the apply result (crdt_persistence.ex:349-350). Folded,
  # pruned, never applied — the #285 prune-set failure reached from a new caller.
  #
  # Do NOT weaken this to "clause 2 needs content == "", and a bare genesis row
  # has no crdt_state". That precondition does not hold: a note EMPTIED through
  # CRDT has `content == ""` AND a full deletion lineage in `crdt_state`, and
  # `crdt_create` is idempotent, so a retry carrying a body frame lands here on
  # exactly such a row.
  #
  # An UNREADABLE snapshot declines the whole seed rather than folding tail-only
  # (same call as `bind/3`'s fail-loud and `rebuild_detached/3`'s `:unreadable`
  # skip): unreadable is not absent, and replaying deltas onto a base-less doc
  # yields a fragment we would then materialize over the body and prune the tail
  # that proved it wrong. #1341.
  defp fold_row_and_tail(user, vault, note_id, doc) do
    {:ok, result} =
      Repo.with_tenant(user.id, fn ->
        with {:ok, note} <- Notes.get_note_row_by_id(user, vault, note_id),
             {:ok, snapshot} <- Engram.Crypto.decrypt_crdt_state(note, user) do
          if is_binary(snapshot), do: :ok = Yex.apply_update(doc, snapshot)

          # replay_tail/3 must run inside this with_tenant — it queries
          # CrdtUpdateLog, which is RLS-scoped.
          prune_ids = CrdtPersistence.replay_tail(doc, user, note_id, vault.id)
          # Whether the fold applied ANY lineage (a snapshot or a tail row).
          # False means the row has none for the frame to be judged against.
          {:ok, note.content, prune_ids, is_binary(snapshot) or prune_ids != []}
        else
          _ -> :error
        end
      end)

    result
  rescue
    DekUnavailableError -> :error
  end

  # Post-commit cleanup of the create-race (#1409). The early `lookup` in
  # maybe_seed_detached/4 is a fast path, not a fence: a room can register — and
  # `CrdtPersistence.bind/3` hydrate from the still-empty row — between it and
  # our commit, leaving that room silently divergent from the row.
  #
  # Round 3 closed this with a `pg_advisory_xact_lock` both sides took. It
  # worked and it was too expensive: the seed held it for a measured 7.5-101ms,
  # and `bind/3` runs INLINE in the ONE DynamicSupervisor process per node
  # (start_child is a synchronous call whose handle_call runs the child's init),
  # so every seed stalled every OTHER room start on the node, each waiter
  # pinning a pooled connection. That is the pool-exhaustion shape this whole
  # change exists to prevent.
  #
  # So: write first, then evict the racer. A room that appeared inside that
  # window is milliseconds old, bound to a note that did not exist moments ago,
  # and holds an empty doc. Terminating it loses nothing and costs one
  # re-handshake, which this protocol already treats as routine — see the
  # `room_unavailable` reply arm in handle_in("crdt_msg", ...), which exists
  # precisely so clients retry into a fresh room. That fresh room's bind/3 reads
  # our committed row.
  #
  # Safe even if that room ALREADY took a client edit: terminate_room/1
  # unregisters the :global name and then brutal-:kills, deliberately skipping
  # terminate/2 -> unbind -> checkpoint, so no second lineage is ever unioned
  # with ours (#846). No edit is lost either, and the reason is the PRUNE SET —
  # read this before changing it, because this branch has already gotten the
  # prune set wrong once. Every tail row is in exactly one of two states when we
  # kill the room:
  #
  #   * folded by `fold_row_and_tail/4` — it is IN the snapshot we just
  #     committed, and it is in `prune_ids`, so pruning it destroys nothing;
  #   * appended AFTER our fold — it is NOT in `prune_ids`, so `checkpoint/5`
  #     leaves it in the log and the next bind replays it onto our state.
  #
  # An exact-id prune is what makes that dichotomy total: checkpoint/5's
  # alternative watermark path would delete rows in the second class too (#285).
  # Idempotent on an already-dead pid, so racing the room's own idle-exit drain
  # is a no-op, not a raise.
  defp evict_racing_room(note_id) do
    case CrdtRegistry.lookup(note_id) do
      nil ->
        :ok

      _pid ->
        Logger.info(
          "crdt genesis seed evicting room that raced the detached write",
          Metadata.with_category(:info, :sync, doc_id: note_id)
        )

        CrdtRegistry.terminate_room(note_id)
    end
  end

  # #846. The create-time checkpoint used to seed a fresh server lineage, so
  # re-applying the client's original lineage on a retry APPENDED instead of
  # merging as a no-op, and the body doubled. Genesis now keeps the client's
  # lineage, but `crdt_create` is idempotent and clients do retry it, so the
  # guard stays — taken against the row, which is the durable
  # equivalent of the room's in-memory doc. `row_content` and `prune_ids` both
  # come from `fold_row_and_tail/4`, read as late as possible: a value read
  # earlier could be stale by the time this dispatches. The write itself is
  # fenced independently (`snapshot_fence/2` always, `captured_version` CAS on
  # top), so a REST/MCP write landing in the remaining gap aborts our write
  # rather than doubling the body via `union_with_row_state` (#846).
  #
  # Returns `{row_state, wrote?, row}`. `row_state` is the honest read-back the
  # reply carries — `:stored | :empty | :occupied` — and `wrote?` says only that
  # the write CLAUSE ran. seed_detached/4 needs both to tell a confirmed row
  # change from a no-op — see its eviction gate. `row` is the read-back itself
  # (nil when nothing was read), which seed_detached/4 fans out.
  #
  # `row_state` was a BOOLEAN and that was the #476 hole (third wave). A write
  # can abort under `snapshot_fence/2` or the `captured_version` CAS, which
  # happens for exactly one reason: a concurrent write landed and filled the row.
  # `false` + `wrote? == true` then reported `:absent` — "the row is empty, you
  # must push" — about a row that had just been filled by someone else. The
  # client pushed a body into a history-less doc, minting the rival lineage this
  # whole path exists to prevent.
  #
  # The evidence to answer correctly was already being read and thrown away:
  # `seed_landed?/4` re-reads the row post-write. It now reports WHAT it found
  # instead of only whether it matched, and that read is the freshest thing
  # anyone here has.
  #
  # The "row already projects exactly this body" case does NOT live here: it is
  # judged by classify_genesis/6 against the frame's own pre-fold projection
  # (`genesis_text`) AND the post-fold union (lineage). Both clauses below
  # therefore take `union_text` — the post-fold projection — and use it only as
  # the value a write is checked against, never as an identity test.
  #
  # Clause ORDER is still load-bearing: the `""` clause must precede the
  # catch-all, because an empty row is the ONE row state the catch-all's
  # "declined" `false` may not be returned for — it is exactly what a genesis
  # seed is for.
  defp seed_against(user, vault, note_id, doc, union_text, "", prune_ids),
    do: seed_write(user, vault, note_id, doc, union_text, prune_ids, [])

  # The row already carries a DIFFERENT body — a concurrent write landed between
  # genesis and here. Merging two lineages is exactly what a room is for; decline
  # and let the client's crdt_msg seed go through one.
  defp seed_against(_user, _vault, _note_id, _doc, _union_text, _row_content, _prune_ids),
    do: {:occupied, false, nil}

  # The one genesis write: checkpoint `doc` as the row's state, then read the
  # row back. `{row_state, true, row}`, or `{:stale, false, nil}` when the
  # checkpoint lost its fence and wrote nothing (only `expect_no_state:`
  # callers branch on that; for the rest the read-back already reflects it).
  defp seed_write(user, vault, note_id, doc, union_text, prune_ids, opts) do
    captured_version = CrdtCheckpoint.current_version(user.id, note_id)

    result =
      CrdtCheckpoint.checkpoint_pruning(
        user.id,
        vault.id,
        note_id,
        doc,
        [
          captured_version: captured_version,
          # We are a DETACHED caller, exactly like CheckpointNote.finalize/1:
          # prune EXACTLY the tail rows `fold_row_and_tail/4` folded into `doc`,
          # never a range. Omitting this takes checkpoint/5's LIVE-ROOM watermark
          # fallback, which deletes every tail row up to now — including one a
          # room appended after our fold, which our snapshot does not contain
          # (#285's exact failure mode, reached from a new caller). #1409.
          prune_ids: prune_ids
        ] ++ opts
      )

    expect_no_state? = Keyword.get(opts, :expect_no_state, false)

    cond do
      expect_no_state? and result == :stale ->
        {:stale, false, nil}

      # Skipped (a legacy row awaiting rebind, a DEK rotation): the row still
      # has no lineage, so `stored` would be the very lie this write exists to
      # end. `occupied` costs the client one adopt round trip.
      expect_no_state? and result == :skipped ->
        {:occupied, false, nil}

      true ->
        {row_state, row} = row_state_after_write(user, vault, note_id, union_text)
        {row_state, true, row}
    end
  end

  # Same convention as CrdtCheckpoint.interleave_hook/1 and
  # Notes.interleave_hook/1 (SAME `:checkpoint_interleave_hook` app env key —
  # each module dispatches only the points it defines; a point it doesn't
  # recognize falls through to `_other -> :ok`, so arming one module's point
  # never fires another's). `nil` in every environment that doesn't arm it.
  defp interleave_hook(point), do: Engram.InterleaveHook.run(point)

  # A crafted update can abort inside the y_ex NIF — either by raising (caught
  # below) or by exiting the calling process (caught here too, same discipline). Contain it: a bad frame
  # costs this note its seed (the client re-sends over crdt_msg), never the
  # channel.
  defp apply_detached(update) do
    doc = CrdtBridge.new_doc()

    case Yex.apply_update(doc, update) do
      :ok -> {:ok, doc}
      _ -> :error
    end
  rescue
    e ->
      Logger.warning(
        "crdt genesis detached seed apply failed",
        Metadata.with_category(:warning, :sync, error_kind: Engram.Telemetry.error_kind(e))
      )

      :error
  catch
    :exit, reason ->
      # Never log the raw exit reason: a NIF abort can carry the offending Yjs
      # frame bytes in its payload. safe_exit_reason/1 is the bounded
      # projection for this exact failure class.
      Logger.warning(
        "crdt genesis detached seed apply exited",
        Metadata.with_category(:warning, :sync, reason: Metadata.safe_exit_reason(reason))
      )

      :error
  end

  # Read-back, not a rotation pre-check: `checkpoint/5` can skip for reasons
  # beyond rotation and reports none of them, so the only honest signal is what
  # the row projects NOW. One indexed primary-key read is noise next to the
  # SharedDoc process this replaces. A re-seed of an already-correct row reports
  # `:stored` (idempotent), which is what the #846 retry case needs.
  #
  # Three answers, not two. The `:occupied` one is the point: a write that
  # aborted under `snapshot_fence/2` or the `captured_version` CAS aborted
  # BECAUSE a concurrent write filled the row, and collapsing that into the same
  # `false` as "the checkpoint silently skipped" told the client the row was
  # empty and it must push. It then minted a rival lineage into a row that
  # already had a body — #476, third wave.
  #
  # An unreadable row reports `:occupied` rather than `:empty`: we could not
  # establish emptiness, and the cost of being wrong is one adopt round trip
  # versus a permanently doubled note.
  defp row_state_after_write(user, vault, note_id, expected) do
    case Notes.get_note_row_by_id(user, vault, note_id) do
      {:ok, %{content: ^expected} = row} -> {:stored, row}
      {:ok, %{content: ""} = row} -> {:empty, row}
      {:ok, row} -> {:occupied, row}
      _ -> {:occupied, nil}
    end
  end

  # A cursor is a non-negative seq. A malformed one (string, float, negative)
  # replies bad_cursor rather than raising into a FunctionClauseError that would
  # crash the whole channel — same defensive contract as cast_doc_id.
  defp cast_cursor(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp cast_cursor(_), do: {:error, :bad_cursor}

  # Untrusted composite-cursor id from the client. Only a valid UUID pairs with
  # the seq for the keyset; anything else (absent, garbage) degrades to seq-only
  # (nil) rather than rejecting — the id is a pagination refinement, not auth.
  defp cast_cursor_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp cast_cursor_id(_), do: nil

  # The state vector an offline delete was based on (#745). Absent from older
  # plugins, whose deletes stay unconditional. A real vector is a few bytes
  # per client that ever edited the note; the cap only bounds the decode.
  @max_base_sv_b64 65_536
  defp cast_base_sv(nil), do: {:ok, nil}

  defp cast_base_sv(b64) when is_binary(b64) and byte_size(b64) <= @max_base_sv_b64 do
    case Base.decode64(b64) do
      {:ok, sv} ->
        if CrdtTransport.plausible_state_vector?(sv), do: {:ok, sv}, else: {:error, :bad_base}

      :error ->
        {:error, :bad_base}
    end
  end

  defp cast_base_sv(_), do: {:error, :bad_base}

  defp cast_doc_id(doc_id) do
    case Ecto.UUID.cast(doc_id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :bad_doc_id}
    end
  end

  # nil / non-binary / blank-after-trim path is rejected before it ever
  # reaches genesis_crdt_note/4 — path may be cleartext, so the reply never
  # echoes the raw value back.
  # The one note-path rule (`PathSanitizer.validate/1`), checked before any
  # claim or row write: an outside-vault path (`file:/Users/a/n.md`) used to
  # be cleaned into `file/Users/a/n.md` and synced back into every vault.
  defp validate_create_path(path) do
    with {:ok, _clean} <- PathSanitizer.validate(path), do: :ok
  end

  @impl true
  def terminate(reason, socket) do
    Logger.info(
      "crdt leave",
      Metadata.with_category(:info, :websocket,
        conn_id: socket.assigns[:conn_id],
        device_id: socket.assigns[:device_id],
        topic: Metadata.redact_topic(socket.topic),
        reason: Metadata.safe_reason(reason)
      )
    )

    :ok
  end

  @impl true
  def handle_info({:yjs, frame, room}, socket) do
    cond do
      # Index frames come back on their own event (no doc_id) — checked FIRST so
      # an index room can never be mistaken for a note room whose pid was reused.
      room == socket.assigns[:index_room] ->
        push(socket, "crdt_index_msg", %{"b64" => Engram.Native.encode64(frame)})
        {:noreply, socket}

      doc_id = Map.get(socket.assigns.room_doc, room) ->
        # `gen`: the lineage the bytes are. A client of another generation
        # drops them (`CrdtGeneration`). Old clients never reach here for a
        # compacted note: their STEP1 was refused, so they hold no room.
        case Map.get(socket.assigns.rooms, doc_id) do
          %{fenced: true} ->
            :ok

          entry ->
            push(socket, "crdt_msg", %{
              "doc_id" => doc_id,
              "b64" => Engram.Native.encode64(frame),
              "gen" => (entry && entry.gen) || 0
            })
        end

        {:noreply, socket}

      true ->
        {:noreply, socket}
    end
  end

  # The room has gone idle and is asking its observers to let go (#1152). The
  # last unobserve trips the room's auto_exit, which checkpoints on terminate.
  #
  # What makes this safe is that the release and the eviction happen in the SAME
  # handle_info. A `sync_update` frame is a GenServer.cast
  # (deps/y_ex/lib/server/doc_server_worker.ex:26), so casting at a dead room
  # returns :ok and silently drops the edit — but this callback is atomic with
  # respect to the channel's mailbox, so no frame can be processed between the
  # two. A frame BEHIND this message re-resolves through ensure_room onto a
  # fresh room; one AHEAD of it already reached the room while it was live.
  # (Their relative order inside this function is therefore free, which is why
  # the release can now run first and report whether it actually succeeded.)
  #
  # ONLY forget the room if it is really gone. A room that failed to release is
  # still holding this channel in its observer_process map, so auto_exit can
  # never fire for it; dropping the pid here would also make every backed-off
  # re-ask a no-op ("not ours"), pinning the room for the life of the socket —
  # the unbounded residency this whole feature exists to prevent.
  @impl true
  # The per-vault index room is tracked in its OWN assign, not in room_doc, so
  # it has to be matched first — exactly like the {:yjs, frame, room} handler
  # above. Consulting only room_doc sent every index drain to the "not ours"
  # branch of handle_note_room_drain/2, where it was dropped: the timer's
  # backed-off re-ask kept asking a channel that structurally could not answer,
  # and the room stayed resident for the life of the socket (#1152).
  def handle_info({:crdt_room_drain, room}, socket) do
    if room == socket.assigns[:index_room] do
      case release_room(room) do
        :retry ->
          {:noreply, socket}

        :gone ->
          # Forget it, or the next index frame casts at a corpse and gets :ok
          # back — the silent-drop class the room monitor exists to prevent.
          {:noreply, assign(socket, :index_room, nil)}
      end
    else
      doc_id = Map.get(socket.assigns.room_doc, room)
      {:noreply, socket} = handle_note_room_drain(room, socket)
      {:noreply, push_room_closed(socket, doc_id)}
    end
  end

  # The in-flight crdt_delete task returned its reply. Reply and free the slot
  # in this one step, so the client never hears back while the slot is still
  # held. The flush drops the task's :DOWN, so it cannot answer a second time.
  @impl true
  def handle_info({ref, reply}, %{assigns: %{delete_in_flight: ref}} = socket) do
    Process.demonitor(ref, [:flush])
    reply(socket.assigns.delete_reply_to, reply)
    {:noreply, assign(socket, delete_in_flight: nil, delete_reply_to: nil)}
  end

  # The in-flight crdt_delete task died without returning (an exit or throw
  # its rescue does not catch, or a kill), so answer here, or the client hears
  # nothing until its 10s push timeout (#2552). A task that returned never
  # reaches this clause: its result clause above flushed this :DOWN.
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{assigns: %{delete_in_flight: ref}} = socket
      ) do
    Logger.error(
      "crdt_delete task died before replying",
      Metadata.with_category(:error, :sync, error_kind: Engram.Telemetry.error_kind(reason))
    )

    reply(socket.assigns.delete_reply_to, {:error, %{reason: "delete_failed"}})
    {:noreply, assign(socket, delete_in_flight: nil, delete_reply_to: nil)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, socket) do
    # The index room dying must clear its cache too, or the next frame casts at
    # a dead pid and returns :ok — the same silent-drop class the note-room
    # monitor exists to prevent.
    socket =
      if socket.assigns[:index_room] == pid,
        do: assign(socket, :index_room, nil),
        else: socket

    case Map.get(socket.assigns.room_doc, pid) do
      nil ->
        {:noreply, socket}

      doc_id ->
        forget_times(pid)

        socket =
          socket
          |> assign(:rooms, Map.delete(socket.assigns.rooms, doc_id))
          |> assign(:room_doc, Map.delete(socket.assigns.room_doc, pid))

        {:noreply, push_room_closed(socket, doc_id)}
    end
  end

  # Queued by `EngramWeb.LargeFrame.collect_after/1` after a frame over 256 KB
  # (a decoded b64 here, or a large reply or push encoded here). Runs after
  # that frame's work, so its bytes are dead: collect them now rather than at
  # the 15 s idle hibernate a busy channel never reaches. The transport holds
  # a large reply after writing it, so it collects too; this message reaches
  # it after the reply did (one sender, ordered).
  def handle_info(:collect_large_frame, socket) do
    :erlang.garbage_collect()
    send(socket.transport_pid, :garbage_collect)
    {:noreply, socket}
  end

  # Trailing catch-all. Phoenix injects no fallback `handle_info/2`
  # (`__before_compile__` defines only `__intercepts__`, and `Channel.Server`
  # calls the module's callback directly), so ONE unmatched message raises
  # `FunctionClauseError` and kills the channel — losing every room this socket
  # owns and forcing a rejoin plus a full re-handshake. That is the blast radius
  # `async_nolink` was chosen to prevent, arriving by a different door, and a
  # named clause per known shape only defends the shapes someone thought of.
  #
  # NOT the applier task: its ref is a process ALIAS (`async_nolink` monitors
  # with `alias: :demonitor`), and `Task.ignore/1` demonitors, which deactivates
  # the alias — the VM then drops the late reply. It never reaches here.
  #
  # What DOES reach here is any `SharedDoc.update_doc` caller that replies to a
  # raw pid with a plain `make_ref()` and reads it back with `receive ... after
  # 0`, because a timed-out call leaves the room to run the fun and send the
  # reply afterwards. Both live senders run inline ON this channel process:
  # `Identity.via_room/2` (reached from `handle_in("crdt_create")` via
  # `genesis_crdt_note` -> `claim_crdt_relocate` -> `Identity.claim`), and
  # `CrdtDeliver`, whose own comment already names "this (possibly long-lived
  # channel) process's mailbox".
  #
  # Counted, not silent. `CrdtDeliver`'s message is a room-quarantine trigger
  # and `via_room`'s late reply is the only trace of the divergence
  # `Identity` documents as a known gap, so a drop here is a real signal being
  # discarded — the counter is what makes that visible and this clause
  # falsifiable.
  @impl true
  def handle_info(msg, socket) do
    :telemetry.execute([:engram, :crdt, :channel_msg_dropped], %{count: 1}, %{
      kind: dropped_kind(msg)
    })

    Logger.debug(
      "crdt channel dropped an unmatched message",
      Metadata.with_category(:debug, :sync, kind: dropped_kind(msg))
    )

    {:noreply, socket}
  end

  # Shape only — never the payload. A late `update_doc` reply carries doc state,
  # and the crypto/KMS class can embed a wrapped DEK.
  defp dropped_kind({ref, _}) when is_reference(ref), do: :room_call_reply
  defp dropped_kind(msg) when is_tuple(msg) and tuple_size(msg) > 0, do: safe_kind(elem(msg, 0))
  defp dropped_kind(msg), do: safe_kind(msg)

  @doc """
  Let go of `room` in response to a drain (#1152).

  Returns `:gone` when the caller may forget the room (released, or already
  dead), and `:retry` when it must NOT — the room is alive and still counts
  this channel as an observer, so forgetting it would strand the room with an
  observer it can never shed. The caller keeps the cached pid and the timer's
  backed-off re-ask tries again.

  `SharedDoc.unobserve/1` is a `GenServer.call` with y_ex's default 5 s timeout
  and no timeout knob, so a room that is dead — or alive but wedged — would
  either EXIT this channel or stall it for 5 s. Three guards, cheapest first:

    1. already dead → nothing to release;
    2. not answering within `#{@room_probe_ms}` ms → skip. Nothing is lost by
       skipping: `auto_exit` is driven by the room's own observer bookkeeping,
       so a room too wedged to answer was never going to exit on this unobserve
       anyway. The timer's backed-off re-ask picks it up when it recovers;
    3. otherwise unobserve — a room that answered the probe answers this too.

  The probe is `update_doc/3` with a no-op fun: PUBLIC API that takes a timeout,
  where `unobserve/1` does not. Reaching for `GenServer.call(room, {:unobserve,
  self()}, …)` instead would hard-code y_ex's private message shape, which fails
  silently on a dep bump; this costs one extra round-trip on a path that only
  runs at idle-drain frequency.

  `catch :exit` still backstops the gap between each check and the call.

  Public (`@doc false`-ish) because the dead/wedged paths are unreachable
  through the channel API — same reason `CrdtRegistry.observe_with_retry/3` is.
  """
  @spec release_room(pid()) :: :gone | :retry
  def release_room(room) do
    cond do
      locally_dead?(room) ->
        emit_drain(:skipped_dead)
        :gone

      not room_responsive?(room) ->
        # NOT routine, and not the same event as a dead room: this channel is
        # still in the room's observer_process map, so the room cannot auto_exit
        # until we succeed on a later re-ask. Loud, because a wedged room is an
        # incident and the counter alone cannot say how long it stayed wedged.
        Logger.warning(
          "crdt room #{inspect(room)} did not answer the drain probe; will re-ask",
          Engram.Logger.Metadata.with_category(:warning, :sync)
        )

        emit_drain(:skipped_unresponsive)
        :retry

      true ->
        SharedDoc.unobserve(room)
        emit_drain(:released)
        :gone
    end
  catch
    # The room died between a check and the call. Count it — otherwise this
    # drain is neither released nor skipped, and requests silently exceed
    # outcomes on the dashboard, which reads exactly like the leak this counter
    # exists to detect.
    #
    # A `{:timeout, _}` exit is the one case where the room is still ALIVE and
    # still holding us as an observer, so it must be retried, not forgotten.
    :exit, {:timeout, _} ->
      emit_drain(:skipped_unresponsive)
      :retry

    :exit, _ ->
      emit_drain(:skipped_dead)
      :gone
  end

  # Paired with the timer's :requested/:reasked counts, this is the signal that
  # answers "is the drain actually working in prod": requests far exceeding
  # releases means rooms are being asked to drain and not going away, which is
  # the unbounded-residency failure the whole feature exists to prevent. Without
  # it, #1152's "resident room count bounded under a soak" is unverifiable.
  # Cardinality contract: bounded phase atoms only — NEVER note/vault/user ids.
  defp emit_drain(phase) do
    :telemetry.execute(@drain_event, %{count: 1}, %{phase: phase})
    :ok
  end

  @doc """
  True only for a pid on THIS node that is already dead.

  `Process.alive?/1` is LOCAL-ONLY: it raises `ArgumentError` on a remote pid,
  and `ArgumentError` is `:error` class, so `release_room/1`'s `catch :exit`
  would NOT contain it. Rooms are `:global`-registered, so a channel on this
  node routinely observes a room on another one (clustering live since
  2026-06-23) — unguarded, this crashed the channel on every drain of a remote
  room.

  Remote rooms simply skip the fast path: `room_responsive?/1` is a
  GenServer.call, which exits catchably against a dead remote pid and is
  timeout-bounded regardless, so correctness never depended on this check.

  `self_node` is injectable so the remote branch is testable on a single node —
  the `:cluster`-tagged test that uses a real peer does not run in CI.
  """
  @spec locally_dead?(pid(), node()) :: boolean()
  def locally_dead?(room, self_node \\ node()),
    do: node(room) == self_node and not Process.alive?(room)

  # Tell the client it no longer observes `doc_id`'s room, so it answers the
  # next `crdt_doc_ready` with a STEP1 (#3190). Without it a page that keeps the
  # note open believes it is still subscribed and ignores that announce, which
  # is the re-attach signal the drain relies on (see `backstopped?/1`).
  #
  # Only for a room the SERVER took away (idle drain, room death). A client that
  # asked (`crdt_release`) or was refused (`fence_room`) already knows. Silent
  # while the room is still cached, i.e. it would not release yet. Clients that
  # predate the event ignore it.
  defp push_room_closed(socket, nil), do: socket

  defp push_room_closed(socket, doc_id) do
    if not is_map_key(socket.assigns.rooms, doc_id),
      do: push(socket, "crdt_room_closed", %{"doc_id" => doc_id})

    socket
  end

  defp handle_note_room_drain(room, socket) do
    case Map.get(socket.assigns.room_doc, room) do
      nil ->
        # Not ours (a room we already released, or another channel's).
        {:noreply, socket}

      doc_id ->
        case release_room(room) do
          :retry ->
            {:noreply, socket}

          :gone ->
            forget_times(room)

            case Map.get(socket.assigns.rooms, doc_id) do
              %{ref: ref} -> Process.demonitor(ref, [:flush])
              _ -> :ok
            end

            socket =
              socket
              |> assign(:rooms, Map.delete(socket.assigns.rooms, doc_id))
              |> assign(:room_doc, Map.delete(socket.assigns.room_doc, room))
              # Remember we let this one go, so the re-spin stays quiet (see the
              # announce in start_and_observe_room).
              |> assign(:drained, remember_drained(socket.assigns.drained, doc_id))

            {:noreply, socket}
        end
    end
  end

  defp room_responsive?(room) do
    CrdtRoom.update_doc(room, fn _doc -> :ok end, timeout: room_probe_ms()) == :ok
  catch
    :exit, _ -> false
  end

  # `|| @room_probe_ms`, NOT `get_env/3` with a default: the three-arg form only
  # falls back when the key is ABSENT, so any writer that leaves the key set to
  # nil (e.g. a test restoring a previously-unset override) would feed `nil` to
  # GenServer.call/3 and crash the channel. Same reason as EngramWeb.SyncRateLimit's limits.
  defp room_probe_ms, do: Application.get_env(:engram, :crdt_room_probe_ms) || @room_probe_ms

  # A crdt_create refused because another live note holds the path: a name
  # conflict, not a server failure. `why` (a constraint or check name, never a
  # path) is logged on every refusal, so stale name keys show in Loki.
  defp reply_name_taken(socket, note_id, why) do
    log_create_failed(socket, note_id, "name taken: #{why}")

    if name_taken_terminal?(socket) do
      sync_error(socket, :id_conflict)
      {:reply, {:error, %{reason: "id_conflict", doc_id: note_id}}, socket}
    else
      {:reply, {:error, %{reason: "create_failed"}}, socket}
    end
  end

  # compat(plugin): name_taken - remove when plugin floor includes Engram-obsidian#727 (#2722)
  # Plugins 1.36.0 to 1.40.0 drop a create refused with `id_conflict` with only
  # a log line, a silent loss, and a web bundle older than this change
  # name-bumps only on `create_failed`; open tabs keep old bundles for hours,
  # and the SPA ships on its own promote, not with the backend. So only a
  # client that says it handles a taken name (`caps=name_taken` at connect,
  # `EngramWeb.UserSocket`), plugin or web, gets `id_conflict` for one.
  defp name_taken_terminal?(socket), do: socket.assigns[:name_taken_terminal] == true

  # Ecto files a unique-constraint error under the constraint's FIRST field
  # (`user_id`), so match the constraint by NAME, against the one list of
  # "target taken" indexes.
  @doc false
  def path_taken?(%Ecto.Changeset{} = cs), do: taken_by(cs) != nil

  defp taken_by(%Ecto.Changeset{errors: errors}) do
    names = PathUniques.names()

    Enum.find_value(errors, fn {_field, {_msg, opts}} ->
      name = to_string(opts[:constraint_name])
      if opts[:constraint] == :unique and name in names, do: name
    end)
  end

  defp live_at?(user, vault, path) do
    match?({:ok, _}, Notes.get_note_metadata(user, vault, PathSanitizer.sanitize(path)))
  end

  # A note_id is a non-sensitive UUID and is REQUIRED to diagnose which note
  # lost a dropped edit (redacting it under :path blocked the 2026-07-06
  # incident triage), so log a well-formed doc_id under the un-redacted
  # :note_id key. A doc_id that is NOT a UUID came from a stale path-keyed
  # client and may be a real cleartext path — keep those under the redacted
  # :path key so nothing sensitive ever leaks. The message body never carries
  # the id either way.
  # A create that fails for an unmodelled reason (crypto/KMS, changeset) still
  # replies the generic "create_failed" the wire contract defines — but the
  # REASON must reach the server log, or the client's retry loop is the only
  # evidence anything went wrong and the cause is undiagnosable from prod.
  defp log_create_failed(socket, note_id, reason) do
    Logger.warning(
      "crdt_create failed: #{reason}",
      Metadata.with_category(:warning, :websocket,
        note_id: note_id,
        user_id: HMAC.hash_user_id(to_string(socket.assigns.current_user.id)),
        vault_id: socket.assigns.vault.id
      )
    )
  end

  # y_ex answers `{:error, :unknown_message}` for a frame its decoder rejects
  # (deps/y_ex/lib/server/doc_server_worker.ex:30-37). Discarding that and
  # replying `{:ok, %{}}` anyway tells the client its edit was delivered when
  # y_ex threw it away — the same silent-drop class as casting into a dead room,
  # one step further down the pipe. guard_frame/1 does NOT cover all of this: it
  # bounds the decode, but a frame that walks cleanly can still fail to apply.
  @doc false
  # Public for the same reason as release_room/3 below: the dead-room path is
  # a RACE and cannot be driven deterministically through push/3 — the existing
  # channel-level room-death test has to sleep past this exact window.
  #
  # y_ex dispatches a sync frame as a `GenServer.call`
  # (deps/y_ex/lib/server/doc_server_worker.ex:16-31), which EXITS the caller
  # when the room is gone. Uncaught, that exit kills the CHANNEL — and with it
  # every note syncing over that socket, not just this frame.
  #
  # Rooms are `:global` singletons, so the room is routinely on ANOTHER node.
  # When that node drains, the monitor `:DOWN` that evicts our cached pid
  # arrives over distribution while the client keeps sending. Observed in prod
  # 2026-08-18: a full-vault download to mobile died mid-transfer because its
  # channel called into a room on a task that had just been replaced.
  #
  # `:room_unavailable` is deliberately the EXISTING reason, not a new one: it
  # already routes to a reply that tells the client to retry, and that clause
  # already reasons that the drain makes teardown the steady state and a retry
  # re-resolves through ensure_room onto a fresh room. This is the same event
  # arriving one step later, so it deserves the same heal rather than a second
  # vocabulary for it.
  #
  # No explicit eviction here: the room is monitored, and a monitor fires on
  # node loss too (`:noconnection`), so the cached pid is gone well before the
  # client's retry completes a round trip.
  @spec relay_frame(pid(), binary()) :: :ok | {:error, term()}
  def relay_frame(room, frame) do
    case SharedDoc.send_yjs_message(room, frame) do
      :ok -> :ok
      {:error, reason} -> {:error, {:rejected_by_ydoc, reason}}
    end
  catch
    :exit, _ -> {:error, :room_unavailable}
  end

  # Sync step2 (<<0, 1>>) and update (<<0, 2>>) frames change the doc, so the
  # room appends them; nothing else does.
  defp confirm_appended(room, <<0, kind, _::binary>>) when kind in [1, 2],
    do: CrdtTransport.confirm_appended(room)

  defp confirm_appended(_room, _frame), do: :ok

  # NOT log_dropped/3: that keys the id as `note_id`, and an index frame has no
  # note. Handing it the vault id filed a VAULT under `note_id:`, silently
  # poisoning the one Loki query this metadata exists for — tracing a lost edit
  # back to its note. The vault is already carried in the attribution.
  defp log_index_dropped(socket, reason) do
    Logger.warning(
      "crdt_channel: dropped crdt_index_msg → #{Metadata.safe_reason(reason)}",
      Metadata.with_category(:warning, :sync,
        user_id: HMAC.hash_user_id(to_string(socket.assigns.current_user.id)),
        vault_id: socket.assigns.vault.id
      )
    )
  end

  defp log_dropped(socket, doc_id, reason) do
    id_meta =
      case Ecto.UUID.cast(doc_id) do
        {:ok, note_id} -> [note_id: note_id]
        :error -> [path: doc_id]
      end

    # Attribute the drop to a user + vault so a lost edit can be traced to who
    # hit it (the 2026-07-06 drops carried neither, so they were unattributable).
    attribution = [
      user_id: HMAC.hash_user_id(to_string(socket.assigns.current_user.id)),
      vault_id: socket.assigns.vault.id
    ]

    Logger.warning(
      "crdt_channel: dropped crdt_msg → #{Metadata.safe_reason(reason)}",
      Metadata.with_category(:warning, :sync, attribution ++ id_meta)
    )
  end

  # Rate-limit per DEVICE (not per account) so a single user's multiple devices
  # (desktop + laptop + web app, or two e2e Obsidian instances sharing one
  # session user) each get the full budget instead of self-DoSing against one
  # shared bucket; the account ceiling lives in EngramWeb.SyncRateLimit.
  # Classify WITHOUT decoding the payload: the first 4 base64 chars decode to
  # the frame's first 3 bytes. Yjs v1 wire layout (Yex.Sync doctests):
  # <<0, 0, ..>> STEP1, <<0, 1, ..>> STEP2, <<0, 2, ..>> update — all subtype
  # values < 128, so single-byte varints and the prefix match is exact.
  #
  # STEP1 is non-mutating (server just replies with a diff) and rides the
  # handshake lane unconditionally. STEP2 MUTATES the doc exactly like an
  # update (y_ex routes both into apply_update), so only SMALL STEP2 frames —
  # the near-empty echo replies connect enrollment produces in bulk — get the
  # handshake lane; a large STEP2 is a state-bearing mutation and pays the
  # edit budget. Without the size gate a client could relabel every edit as
  # STEP2 and mutate at 10x the intended cap.
  @hs_step2_max_b64 4096

  # Product analytics: the user pushed a real edit or created a note, not merely
  # connected. Join and handshake frames are deliberately excluded (an idle
  # plugin reconnects and handshakes every note without the user doing anything).
  #
  # `plugin_version` and `client_type` are already length-bounded at the socket /
  # join boundary (user_socket.ex bounded_version/1, client_type/1 above), so
  # they are safe to forward. They give plugin-version adoption for free.
  # The web editor creates one note per click, so it gets `note_created` like a
  # REST create. Obsidian creates arrive as a bulk import, so they get ONE
  # `note_created` per person per vault per hour whose `calls` counts every
  # create since the last one (a fold: no DB read, exact volume). The welcome
  # seed never comes through here, so it cannot count.
  @analytics_window_ms :timer.hours(1)

  defp note_created_activity(%{assigns: %{client_type: "web"}} = socket) do
    note_sync_activity(socket)

    Engram.Analytics.track(socket.assigns.current_user, "note_created", %{
      vault_id: socket.assigns.vault.id,
      surface: "web"
    })
  end

  defp note_created_activity(socket) do
    note_sync_activity(socket)
    vault_id = socket.assigns.vault.id

    Engram.Analytics.track_folded(
      socket.assigns.current_user,
      "note_created",
      "obsidian:#{vault_id}",
      @analytics_window_ms,
      %{vault_id: vault_id, surface: "obsidian_sync"},
      %{calls: 1}
    )
  end

  defp note_sync_activity(socket) do
    props =
      %{
        plugin_version: socket.assigns[:plugin_version],
        client_type: socket.assigns[:client_type],
        platform: socket.assigns[:platform]
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    client_type = socket.assigns[:client_type]

    # The web editor shares surface "web" with browsing; its own window keeps
    # an edit from being throttled away by a page load a minute earlier.
    opts = if client_type == "web", do: [dedupe: "web_editor"], else: []

    Engram.Analytics.track_activity(
      socket.assigns.current_user,
      activity_surface(client_type),
      props,
      opts
    )

    # surface_active{web} cannot tell the editor from browsing; this can.
    if client_type == "web" do
      vault_id = socket.assigns.vault.id

      Engram.Analytics.track_throttled(
        socket.assigns.current_user,
        "note_edited",
        "web:#{vault_id}",
        @analytics_window_ms,
        %{vault_id: vault_id, surface: "web"}
      )
    end
  end

  defp sync_error(socket, kind) do
    Engram.Analytics.track_sync_error(socket.assigns.current_user, kind, %{
      surface: Atom.to_string(activity_surface(socket.assigns[:client_type]))
    })
  end

  # The SPA's editor joins this channel too (client_type "web"). An untagged
  # client is an older plugin, so only an explicit "web" leaves obsidian_sync.
  defp activity_surface("web"), do: :web
  defp activity_surface(_client_type), do: :obsidian_sync

  defp frame_class_b64(<<prefix::binary-size(4), _::binary>> = b64) do
    case Base.decode64(prefix) do
      {:ok, <<0, 0, _>>} -> :handshake
      {:ok, <<0, 1, _>>} when byte_size(b64) <= @hs_step2_max_b64 -> :handshake
      _ -> :edit
    end
  end

  # Shorter than 4 b64 chars cannot carry a valid handshake prefix; the edit
  # lane is the conservative default.
  defp frame_class_b64(_), do: :edit

  # The frame_class_b64/1 size gate for STATE-BEARING frames that replace a
  # handshake — `crdt_create`'s genesis seed (#1409) and `crdt_doc_update`
  # (#1493). Neither is a cheap echo like a small STEP2: both do a full decode,
  # a NIF apply and a write — strictly more expensive per frame than the
  # handshake lane's other occupants. But both stand in for a handshake the
  # client would otherwise send, so billing them on the edit lane would let a
  # bulk vault sync starve the user's real typing (the 2026-07-07
  # cross-file-overwrite incident shape).
  #
  # 32 KB of base64 is ~24 KB of note text (base64 expands ~4/3), covering the
  # overwhelming majority of real markdown notes, so a real vault import still
  # rides the handshake lane at its intended 2400/10s shape. An oversized note
  # still syncs — neither caller's behaviour changes — it just pays the edit
  # budget like any other state-bearing frame.
  @hs_genesis_max_b64 32_768

  defp state_frame_class(nil), do: :handshake

  defp state_frame_class(b64) when is_binary(b64) and byte_size(b64) <= @hs_genesis_max_b64,
    do: :handshake

  # Non-binary (malformed client payload) and oversized both pay the edit
  # budget — the callers independently reject a non-binary b64, so this is only
  # about which rate lane an ill-formed payload bills, never about accepting it.
  defp state_frame_class(_b64), do: :edit

  # The vault's create budget (`SyncRateLimit.admit_vault_create/1`). Peeked,
  # not spent: the frame is a create only if the write makes a row. When the
  # budget is spent, an id that already has a live row is a rename or move,
  # not a create, and is let through; the PK read runs only then.
  defp admit_create(socket, note_id) do
    vault = socket.assigns.vault

    case SyncRateLimit.admit_vault_create(vault.id) do
      {:ok, lane} ->
        {:ok, lane}

      {:error, {:rate_limited, _ms}} = refused ->
        if Notes.live_id?(socket.assigns.current_user, vault, note_id),
          do: {:ok, :live},
          else: refused
    end
  end

  # Budgets live in EngramWeb.SyncRateLimit, shared with the REST batch delete.
  defp check_rate(socket, class) do
    device = socket.assigns[:device_id] || socket.assigns[:conn_id]

    case SyncRateLimit.check(socket.assigns.current_user.id, device, class) do
      :ok -> :ok
      {:error, {:rate_limited, _retry_after_ms}} -> {:error, :rate_limited}
    end
  end

  # Every inbound b64 frame is decoded here, so this is where a large one
  # queues its collection (`EngramWeb.LargeFrame`), oversized ones included.
  defp decode_frame(b64) do
    LargeFrame.collect_after(byte_size(b64))
    do_decode_frame(b64)
  end

  defp do_decode_frame(b64) when byte_size(b64) > @max_b64_bytes, do: {:error, :frame_too_large}

  defp do_decode_frame(b64) do
    case Engram.Native.decode64(b64) do
      {:ok, frame} when byte_size(frame) > @max_frame_bytes -> {:error, :frame_too_large}
      {:ok, frame} -> {:ok, frame}
      :error -> {:error, :bad_base64}
    end
  end

  # A syncStep1 frame carries a client state vector that reaches the y_ex NIF
  # (SharedDoc.send_yjs_message -> encode_state_as_update). A crafted vector
  # OOM-aborts the ENTIRE BEAM node, uncatchable — reuse the REST transport's
  # plausibility guard to reject it before it is applied (P0 #989). Step2 and
  # update frames get the same treatment for their update (counts backed by
  # bytes, Any nesting capped): see CrdtTransport.safe_wire_frame?/1.
  # The note-size cap (CrdtBridge.fits?/2) for frames that carry content: a
  # sync step 2 or an update. A step 1 (a state vector) or awareness frame
  # adds no text. Asked of the room's doc before the relay, because the
  # relay is a cast and the room applies what it receives.
  defp guard_size(room, <<0, type, _::binary>> = frame) when type in [1, 2] do
    with {:ok, {:sync, {_step2_or_update, update}}} <- Yex.Sync.message_decode(frame),
         false <- CrdtBridge.fits?(SharedDoc.get_doc(room), update) do
      {:error, :note_too_large}
    else
      # Fits, or not a frame we can read: relay_frame reports it as before.
      _ -> :ok
    end
  catch
    # A dead room: let relay_frame report it the way it always has.
    :exit, _ -> :ok
  end

  defp guard_size(_room, _frame), do: :ok

  defp guard_frame(frame) do
    if CrdtTransport.safe_wire_frame?(frame), do: :ok, else: {:error, :implausible_state_vector}
  end

  # Lazily start + observe the room for `doc_id`, caching it in assigns. On the
  # first reference, validates doc_id (the note_id) belongs to the vault, then
  # calls CrdtRegistry.ensure_started and SharedDoc.observe so {:yjs, frame, room}
  # broadcasts arrive as handle_info messages in this channel process.
  # `source` names the call path for the room_start telemetry tag. It is only
  # read when a room is actually CREATED — a cache hit or an existing-room
  # lookup never emits.
  defp ensure_room(socket, doc_id, source) do
    case Map.fetch(socket.assigns.rooms, doc_id) do
      {:ok, entry} ->
        {:ok, socket, entry}

      :error ->
        # Abuse backstop: refuse a new room once this socket already holds the max,
        # so one connection can't pin unbounded Y.Docs + pool connections. Reply-
        # carrying (see handle_in) so the client backs off. High ceiling for now.
        if map_size(socket.assigns.rooms) >= max_rooms() do
          {:error, :room_limit}
        else
          start_and_observe_room(socket, doc_id, source)
        end
    end
  end

  # Lazily start + observe this vault's index room, caching the pid. Mirrors
  # ensure_room/2 but needs no doc_id resolution: the vault IS the address.
  defp ensure_index_room(%{assigns: %{index_room: room}} = socket) when is_pid(room) do
    {:ok, socket, room}
  end

  defp ensure_index_room(socket) do
    %{vault: vault, current_user: user} = socket.assigns

    with {:ok, room} <- CrdtIndexRegistry.ensure_observed(user.id, vault.id) do
      # Same monitor rationale as note rooms: without it, a dead index room stays
      # cached and every later frame casts into a corpse, returning :ok.
      _ref = Process.monitor(room)
      {:ok, assign(socket, :index_room, room), room}
    end
  end

  defp start_and_observe_room(socket, doc_id, source) do
    %{vault: vault} = socket.assigns
    user = socket.assigns.current_user

    with {:ok, note_id, path} <- resolve_note_id(user, vault, doc_id),
         {:ok, room} <- CrdtRegistry.ensure_observed(user.id, vault.id, note_id, source),
         # The lineage generation the room bound, asked once and cached with
         # the pid: a room's generation never changes (`CrdtGeneration`).
         {:ok, room_gen} <- CrdtGeneration.room_generation(room) do
      # Watch the room: if it dies (crash, node loss), evict it from the cache so
      # the next crdt_msg re-creates it. Without this, send_yjs_message casts to a
      # dead pid return :ok and every subsequent edit is silently dropped.
      # NOTE: no per-room drain subscribe. The connection subscribes ONCE to its
      # vault's drain topic in join/3 — see the comment there for why per-room
      # was self-defeating.
      #
      # Keep the ref: the drain releases rooms that do NOT die (another observer
      # still holds it, or this socket re-spins fast enough to cancel auto_exit),
      # and each such cycle would otherwise leave a monitor behind on both this
      # channel and the room — unbounded within a long-lived socket.
      entry = %{room: room, note_id: note_id, ref: Process.monitor(room), gen: room_gen}

      socket =
        socket
        |> assign(:rooms, Map.put(socket.assigns.rooms, doc_id, entry))
        |> assign(:room_doc, Map.put(socket.assigns.room_doc, room, doc_id))

      # Announce to all OTHER clients on this vault's crdt: channel that a
      # room is now active for doc_id. Recipients send a sync-step-1 (state
      # vector) which the server answers with step-2 (the diff they're
      # missing), so any device that doesn't yet have this note gets it.
      # Carry the note's path (best-effort) so a receiver can materialize an
      # empty note live rather than waiting for the pull — matches the
      # CrdtDeliver announce contract; the plugin treats "path" as optional, so
      # a failed lookup just omits it (never crash the room-open).
      #
      # SKIPPED when this socket previously released the room to an idle drain
      # (#1152). The announce is a DISCOVERY signal, and a re-spin discovers
      # nothing: every peer already learned about this note when it was first
      # announced. Re-announcing would make every drain->edit cycle fan a
      # syncStep1 out of every other device on the vault, against budgets that
      # are already tight (the handshake budget in EngramWeb.SyncRateLimit, the plugin's 240/10s crdt_msg limit
      # in Engram-obsidian#159) — and handshake starvation is the documented
      # trigger for the wrong-mint cross-file overwrite class. The drain makes
      # re-spin routine rather than crash-only, so what used to be rare noise
      # would become a per-edit storm.
      #
      # Scoped to the drain path on purpose: a crash/node-loss re-spin still
      # announces exactly as before, since that peer state is genuinely unknown.
      {announce?, socket} = consume_drained(socket, doc_id)

      if announce? or not backstopped?(path) do
        payload =
          if path, do: %{"doc_id" => doc_id, "path" => path}, else: %{"doc_id" => doc_id}

        broadcast_from!(socket, "crdt_doc_ready", payload)
      end

      {:ok, socket, entry}
    end
  end

  # Suppressing the re-announce is only safe where SOMETHING ELSE re-signals.
  # That is `CrdtCheckpoint`, which calls `CrdtDeliver.announce_ready/4` on the
  # next content-changing checkpoint (eager flush, ~250 ms).
  #
  # That call is path-gated (`CrdtBridge.projectable?/1`: markdown, and canvas
  # since F4 projects a canvas in the checkpoint). For any other extension the
  # suppressed announce would be the ONLY re-attach signal a detached peer
  # gets: two devices, room drains, both detach, and the one only WATCHING is
  # attached to nothing and told nothing.
  #
  # So suppress exactly what the backstop covers, and no more: the same gate.
  defp backstopped?(path), do: CrdtBridge.projectable?(path)

  # `{announce?, socket}` — false exactly once per drain, so a LATER drain of the
  # same doc_id is independently suppressed rather than the note going
  # permanently silent.
  defp consume_drained(socket, doc_id) do
    if MapSet.member?(socket.assigns.drained, doc_id) do
      {false, assign(socket, :drained, MapSet.delete(socket.assigns.drained, doc_id))}
    else
      {true, socket}
    end
  end

  @doc """
  Record `doc_id` as drained, bounded at `cap`.

  Entries are consumed by the matching re-spin, but a note that is drained and
  never re-opened leaves one behind for the life of the socket — and
  `@default_max_rooms` bounds CONCURRENT rooms, not cumulative ones, while
  drain-churn is the intended steady state. So the set is capped.

  Overflow CLEARS rather than evicting one entry: it costs no ordering
  bookkeeping, and the degradation is safe in the only direction that matters —
  a forgotten doc_id just means its re-spin announces, which is exactly the
  pre-drain behaviour. Never incorrectness, only lost suppression.
  """
  @spec remember_drained(MapSet.t(), String.t(), pos_integer()) :: MapSet.t()
  def remember_drained(drained, doc_id, cap \\ @max_drained) do
    drained = MapSet.put(drained, doc_id)
    if MapSet.size(drained) > cap, do: MapSet.new(), else: drained
  end

  # doc_id IS the note_id (client-minted UUIDv7). Validate the note exists in
  # this vault before starting/observing its room, and read the path the
  # announce carries in the same statement. No path_hmac indirection.
  defp resolve_note_id(user, vault, doc_id) do
    case Ecto.UUID.cast(doc_id) do
      {:ok, note_id} ->
        with {:ok, path} <- Notes.live_note_path(user, vault, note_id),
             do: {:ok, note_id, path}

      :error ->
        {:error, :bad_doc_id}
    end
  end

  # Per-socket room ceiling. Read from config at call time (not compiled in) so
  # ops can lower it live via Application.put_env under abuse, no redeploy.
  defp max_rooms, do: Application.get_env(:engram, :max_rooms_per_socket, @default_max_rooms)

  # An older plugin takes a reason it does not know as a failing server and
  # holds back every new note, those for folders it already has too. Its notes
  # still pass; its folder creates and files are refused like anyone's. Goes
  # when the plugin floor reaches this version.
  @folder_refusal_since "1.48.0"
  defp folder_refusal_known?(plugin_version),
    do: not Engram.PluginVersion.below?(plugin_version, @folder_refusal_since)
end
