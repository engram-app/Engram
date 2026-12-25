import type { QueryClient } from "@tanstack/react-query";
import type { Channel, Socket } from "phoenix";
import { encodeStateVector } from "yjs";
import type { Translate } from "@/i18n/translate";
import { noteName } from "@/lib/note-name";
import { notify } from "@/lib/notify";
import { buildGenesisFrame } from "../crdt/genesis";
import { heldOps, heldOpsChanged, opPath, setHeldOps } from "../crdt/held-ops";
import { limitMessage } from "../crdt/op-dispatch";
import { CrdtOpQueueController, type CreateKind } from "../crdt/op-queue-controller";
import { createIndexedDbPersister } from "../crdt/op-queue-persist";
import {
	clearRehandshakeBackoff as clearCrdtRehandshakeBackoff,
	enrollIfLive as crdtEnrollIfLive,
	handleFrame as crdtHandleFrame,
	handleLineageStale as crdtHandleLineageStale,
	handleRoomClosed as crdtHandleRoomClosed,
	getCrdtSyncStatus,
	localStateVector,
	notifyCrdtChannelError,
	notifyCrdtChannelJoined,
	type RebaseReply,
	resyncOpenDocs,
	scheduleRehandshake as scheduleCrdtRehandshake,
	startCrdtSession,
	stopCrdtSession,
	unsentText,
} from "../crdt/session";
import { UnsentEdits } from "../crdt/unsent-edits";
import { uuid7 } from "../crdt/uuid7";
import { toB64 } from "../lib/base64";
import { createCoalescer } from "../lib/coalesce";
import { rlog } from "../observability/remote-log";
import {
	CrdtOpError,
	isPermanentJoinRefusal,
	type PushChannel,
	pushRequest,
	reasonOf,
	sendCrdtCreate,
	sendCrdtCreateWithContent,
	sendCrdtDelete,
	toastJoinRefused,
} from "./crdt-ops";
import { applyVaultTreeEvents, invalidateVaultTree, type VaultTree } from "./queries";
import { requestVaultId } from "./request-vault";
import { captureServerFeatures } from "./server-features";
import { isBlankNote, makeServerRow } from "./server-row";
import { createUserSocket } from "./user-socket";
import {
	type AttachmentEvent,
	applyHeldOps,
	type FolderMarkerEvent,
	type NoteEvent,
	nextFreePath,
} from "./vault-tree-patch";

// phoenix.js's own default reconnect steps — kept for the 2nd+ attempt. Only
// the FIRST reconnect is full-jittered, to de-sync a drained fleet so the
// freshly-booted node isn't stampeded.
const PHX_RECONNECT_STEPS = [10, 50, 100, 150, 200, 250, 500, 1000, 2000];

// Wake-from-idle window: a single laptop-wake/tab-foreground emits focus,
// visibilitychange, and (if the network re-established) online in quick
// succession. Coalesce that burst (trailing edge) into one action so the
// strongest signal in the window wins (installSocketHealthTriggers).
const WAKE_COALESCE_MS = 500;

// A tab hidden longer than this is treated as possibly half-open on return, so
// wake forces a (cheap, session-preserving) reconnect rather than trusting
// isConnected(). ponytail: sits below phoenix's 30s heartbeat interval so we
// recover before the heartbeat would; raise it if quick tab-flips churn too much.
const STALE_HIDDEN_MS = 15_000;

let serverJitterMs: number | null = null;

let socket: Socket | null = null;
let channel: Channel | null = null;
let crdtChannel: Channel | null = null;
let userChannel: Channel | null = null;

/** `connection_created` from the server (a user's first connection of a client). */
interface ConnectionCreatedPayload {
	client_name: string | null;
	kind: string;
}

// Subscribers to `connection_created`, served from `user:{id}` on THIS socket so
// the notice shares its fresh-token params, onError refresh and jittered backoff.
const connectionCreatedListeners = new Set<(p: ConnectionCreatedPayload) => void>();

// Durable, acked, bounded outbound queue for terminal CRDT ops (create/delete)
// — issue #1030. Instantiated per connection; ops issued while the topic isn't
// joined are held and delivered on reconnect instead of being dropped.
let opQueue: CrdtOpQueueController | null = null;
let unsentEdits: UnsentEdits | null = null;
/** The vault `crdtChannel` and `opQueue` belong to. */
let crdtVaultId: string | null = null;

// Bumped by disconnectChannel (which connectChannel calls at entry, and which
// also runs on effect teardown / vault switch). connectChannel captures it
// after that bump and bails if it changed across `await getToken()` — so a
// connect superseded by a later connect or a teardown mid-token-fetch never
// binds the singletons to a stale socket/vault. Mirrors crdt/session's
// sessionGeneration guard.
let connectGeneration = 0;

// The socket's params are a FUNCTION, so phoenix re-reads the token on every
// (re)connect (a static object would freeze the token phoenix replays forever —
// after a long idle that token is expired and every reconnect fails auth, which
// is why the socket never self-heals until a page reload). reconnectWithFreshToken
// updates this before reconnecting; phoenix's own heartbeat/visibility reconnects
// then pick up whatever's current.
let latestToken: string | null = null;

// Clerk session tokens live 60s, so ANY phoenix-initiated reconnect >60s after
// the last explicit connect replays an expired token — and the wake triggers
// (focus/online/visibility) demonstrably don't fire on an unattended tab (prod
// 2026-07-15: one tab replayed a single frozen token for 8h at ~7s cadence).
// socket.onError fires on every failed attempt, so the token refreshes THERE:
// the next retry (phoenix backoff caps at 5s) reads authToken() and self-heals.
let latestGetToken: ConnectOptions["getToken"] | null = null;
let tokenRefresh: { startedAt: number } | null = null;

// A just-refused token can come back from Clerk's cache when the browser clock
// runs behind the server (prod 2026-10-17: one tab replayed an expired token
// 14x in 70 s), so the retry path mints past the cache. At most once per
// FORCED_MINT_INTERVAL_MS: in a backend outage every retry errors, and a forced
// mint per retry would hit Clerk from every open tab every ~5 s.
const FORCED_MINT_INTERVAL_MS = 30_000;
let lastForcedMintAt = Number.NEGATIVE_INFINITY;

// The crdt room is reliably usable only once its join succeeded (sync status
// "synced"). A non-null-but-connecting/errored channel would accept a push that
// silently times out ~10s later; gating on status returns null instead, which
// the durable op queue (#1030) treats as "hold and retry" — so a send issued
// before the room is joined is buffered, not lost.
/** Refuse an op made for another vault than the connected one: during a switch
 *  the two differ for a moment. */
function assertVault(event: string): void {
	const wanted = requestVaultId();
	if (wanted !== null && crdtVaultId !== null && wanted !== crdtVaultId) {
		throw new CrdtOpError("vault_switched", event);
	}
}

function joinedCrdtChannel(): PushChannel | null {
	return getCrdtSyncStatus() === "synced" ? crdtChannel : null;
}

/** The page is going into the background, and may be closed there without a word. */
function noteDownWhenHidden(): void {
	if (document.visibilityState === "hidden") {
		unsentEdits?.noteDown();
	}
}

async function refreshTokenForRetry(): Promise<void> {
	if (!latestGetToken) {
		return;
	}
	// A getToken() that never settles must not block refreshes for good (prod
	// 2026-12-20: one tab sent the same expired token for 22 h). Given up on
	// after the forced-mint interval, so the next try always skips the cache,
	// which can hold the request that is stuck.
	if (tokenRefresh && Date.now() - tokenRefresh.startedAt < FORCED_MINT_INTERVAL_MS) {
		return;
	}
	const refresh = { startedAt: Date.now() };
	tokenRefresh = refresh;
	const gen = connectGeneration;
	try {
		const skipCache = Date.now() - lastForcedMintAt >= FORCED_MINT_INTERVAL_MS;
		if (skipCache) {
			lastForcedMintAt = Date.now();
		}
		const token = await latestGetToken({ skipCache });
		// A teardown/vault switch landed mid-fetch, or Clerk returned nothing —
		// keep the previous token; the next onError attempts another refresh.
		if (gen === connectGeneration && token) {
			latestToken = token;
		}
	} catch {
		// Clerk can't mint right now (session refresh failing, network down).
		// Nothing to write; the retry loop keeps probing via onError.
	} finally {
		// One that was given up on must not clear its successor.
		if (tokenRefresh === refresh) {
			tokenRefresh = null;
		}
	}
}

interface ConnectOptions {
	userId: string;
	vaultId: string;
	// `skipCache` only on the error path: a just-refused token must not be
	// handed back from cache (browser clock behind the server, prod 2026-10-17).
	getToken: (opts?: { skipCache?: boolean }) => Promise<string | null>;
	queryClient: QueryClient;
	// The caller's `t` (useT) for the plan-limit toast.
	t: Translate;
}

type NoteChangedListener = (payload: NoteChangedPayload) => void;
const listeners = new Set<NoteChangedListener>();

// ── Coalesced list invalidation ───────────────────────────────────────────
// A plugin sync burst delivers one note_changed per note (hundreds in a
// row). Invalidating every folder/search list per event refetched
// O(events × active queries) against a backend that decrypts rows
// server-side — the per-note keys stay synchronous (cheap, exact), but
// list-level keys batch into one targeted flush per window.

const BATCH_WINDOW_MS = 250;

interface PendingBatch {
	queryClient: QueryClient;
	vaultId: string;
	folders: Set<string>;
	// Note and attachment events the tree can absorb as a patch, applied
	// together at flush.
	events: NoteEvent[];
	attachmentEvents: AttachmentEvent[];
	// Set by any event the tree can't absorb (a malformed attachment event, a
	// folder-marker delete with no id): the flush falls back to a full re-fetch.
	needsRefetch: boolean;
	timer: ReturnType<typeof setTimeout>;
}

let pending: PendingBatch | null = null;

// ── Coalesced re-reads ────────────────────────────────────────────────────
// One folder create arrives as `folders.batch` + `folder_changed` + a
// note_changed nudge, so a client creating hundreds of folders made the app
// re-read the whole vault per broadcast (prod 2026-12-13). Every re-read a
// broadcast asks for is collected here and issued once per burst. Mutations
// call `invalidateVaultTree` themselves, so the user's own actions don't wait.

const REFETCH_WAIT_MS = 1000;
const REFETCH_MAX_WAIT_MS = 5000;

let owedClient: QueryClient | null = null;
const owedTrees = new Set<string>();
const owedKeys = new Map<string, readonly string[]>();

const refetches = createCoalescer(flushRefetches, {
	waitMs: REFETCH_WAIT_MS,
	maxWaitMs: REFETCH_MAX_WAIT_MS,
});

function oweRefetch(
	queryClient: QueryClient,
	vaultId: string,
	...keys: (readonly string[])[]
): void {
	owedClient = queryClient;
	owedTrees.add(vaultId);
	for (const key of keys) {
		owedKeys.set(JSON.stringify(key), key);
	}
	refetches.schedule();
}

function flushRefetches(): void {
	const queryClient = owedClient;
	if (!queryClient) {
		return;
	}
	// Notes, search and backlinks do not depend on the tree read: never hold
	// them back behind it.
	for (const queryKey of owedKeys.values()) {
		queryClient.invalidateQueries({ queryKey });
	}
	owedKeys.clear();
	// Invalidating the tree now would cancel a read already out (the server
	// still pays for it), and reads slower than the max wait would then never
	// land. Keep the tree owed until that read is back.
	const busy = [...owedTrees].some(
		(id) => queryClient.getQueryState(["vault-tree", id])?.fetchStatus === "fetching",
	);
	if (busy) {
		refetches.schedule();
		return;
	}
	for (const vaultId of owedTrees) {
		invalidateVaultTree(queryClient, vaultId);
	}
	dropOwedRefetches();
}

function dropOwedRefetches(): void {
	refetches.cancel();
	owedClient = null;
	owedTrees.clear();
	owedKeys.clear();
}

/** `crdt_rebase` (backend `CrdtCompaction.rebase/6`). Never rejects: a missing
 *  channel or a timeout answers `timeout`, which the caller retries. */
function sendCrdtRebase(
	ch: PushChannel | null,
	docId: string,
	gen: number,
	b64: string,
): Promise<RebaseReply> {
	return new Promise((resolve) => {
		if (!ch) {
			resolve({ ok: false, reason: "timeout" });
			return;
		}
		ch.push<{ gen: number; outcome: "unchanged" | "rebased" }>("crdt_rebase", {
			doc_id: docId,
			gen,
			b64,
		})
			.receive("ok", (r) => resolve({ ok: true, gen: r.gen, outcome: r.outcome }))
			.receive("error", (r) => {
				const current =
					r && typeof r === "object" && "gen" in r && typeof r.gen === "number" ? r.gen : undefined;
				resolve({ ok: false, reason: reasonOf(r), gen: current });
			})
			.receive("timeout", () => resolve({ ok: false, reason: "timeout" }));
	});
}

/** Starts the recovery if the server refused text because the doc here is of another
 *  lineage. False if that is not why.
 *
 *  `lineage_stale`: the note was compacted, and the text was NOT applied.
 *  `room_unavailable` with a generation: this doc is AHEAD of the room, which was
 *  bound just before a compaction (a retry heals it) or comes from a database restored
 *  from before one (it never will). Recovery asks the row which. */
function startLineageRecovery(noteId: string, reply: unknown): boolean {
	if (!(typeof reply === "object" && reply && "gen" in reply && typeof reply.gen === "number")) {
		return false;
	}
	if (!["lineage_stale", "room_unavailable"].includes(reasonOf(reply))) {
		return false;
	}
	crdtHandleLineageStale(noteId, reply.gen);
	return true;
}

/** What to report for text the server refused with `err`. If that is being recovered
 *  from, the text counts as not sent yet: the next try has the new lineage. */
function retryIfRecovering(noteId: string, err: unknown): unknown {
	return err instanceof CrdtOpError && startLineageRecovery(noteId, err.reply)
		? new CrdtOpError("room_unavailable", err.event)
		: err;
}

/** The local text of a note whose old lineage the server no longer holds, kept
 *  as a sibling note before the doc is dropped (nothing is lost silently). */
async function keepLineageConflictCopy(
	queryClient: QueryClient,
	vaultId: string,
	noteId: string,
	text: string,
): Promise<void> {
	const tree = queryClient.getQueryData<VaultTree>(["vault-tree", vaultId]);
	const path = tree?.notes.find((n) => n.id === noteId)?.path ?? `${noteId}.md`;
	const stamp = new Date().toISOString().slice(0, 19).replace(/[:T]/g, "-");
	const copyPath = `${path.replace(/\.md$/, "")} (conflict ${stamp}).md`;
	try {
		await crdtCreateNoteWithContent(uuid7(), copyPath, text);
	} catch (err) {
		rlog().error("crdt", `lineage conflict copy failed note=${noteId}: ${String(err)}`);
		throw err;
	}
}

function folderFromPath(path: string): string {
	const idx = path.lastIndexOf("/");
	return idx === -1 ? "" : path.slice(0, idx);
}

// What an attachment event (`kind: "attachment"`, addressed by path) means to
// the vault tree, or null when its shape can't be trusted.
function toAttachmentEvent(p: NoteChangedPayload): AttachmentEvent | null {
	if (p.event_type === "delete") {
		return { kind: "delete", path: p.path };
	}
	const { mime_type, size_bytes, mtime, id, updated_at } = p;
	if (
		p.event_type === "upsert" &&
		typeof mime_type === "string" &&
		typeof size_bytes === "number" &&
		typeof mtime === "number"
	) {
		// `id` lets a row at a path the tree has never seen be built here instead
		// of re-fetching the whole tree (one re-fetch per upload in a first sync).
		return {
			kind: "upsert",
			path: p.path,
			mime_type,
			size_bytes,
			mtime,
			...(typeof id === "string" ? { id } : {}),
			...(typeof updated_at === "string" ? { updated_at } : {}),
		};
	}
	return null;
}

// The markers a create event names, or null when it names none we can trust.
function toFolderMarkers(p: FoldersBatchPayload): FolderMarkerEvent[] | null {
	if (p.op !== "create" || !Array.isArray(p.markers) || p.markers.length === 0) {
		return null;
	}
	const out: FolderMarkerEvent[] = [];
	for (const m of p.markers) {
		if (typeof m?.id !== "string" || typeof m?.name !== "string") {
			return null;
		}
		out.push({ id: m.id, name: m.name });
	}
	return out;
}

// What a note event means to the vault tree, or null when the tree can't
// absorb it as a patch. A note event with no id is a folder-marker delete,
// which falls back to a re-fetch.
function toNoteEvent(p: NoteChangedPayload): NoteEvent | null {
	if (p.id === undefined) {
		return null;
	}
	if (p.event_type === "delete") {
		return { kind: "delete", id: p.id, path: p.path };
	}
	if (p.event_type === "upsert") {
		return { kind: "upsert", id: p.id, path: p.path, updated_at: p.updated_at };
	}
	return null;
}

function flushBatch(batch: PendingBatch): void {
	const { queryClient, vaultId, folders } = batch;
	// The sidebar's folders, attachments and note lists are all `select` views
	// of the ONE vault-tree query. Patch it with what the events say when that
	// is trustworthy; re-download the vault only when it isn't.
	if (
		batch.needsRefetch ||
		!applyVaultTreeEvents(queryClient, vaultId, batch.events, batch.attachmentEvents)
	) {
		oweRefetch(queryClient, vaultId);
	}
	queryClient.invalidateQueries({ queryKey: ["search", vaultId] });
	// Path-keyed, and NOT derived from the tree: `/folders/list` is its own
	// endpoint feeding the dashboard folder-browse view, which renders tags the
	// tree payload doesn't carry.
	for (const folder of folders) {
		queryClient.invalidateQueries({ queryKey: ["folderNotes", vaultId, folder] });
	}
}

export const RECONNECT_JITTER_DEFAULT_MS = 5000;
export const RECONNECT_JITTER_MAX_MS = 60_000;

/**
 * Reconcile the structural views a backgrounded/offline tab could have missed.
 * The socket drops events while disconnected (no replay) and the web keeps no
 * local mirror, so "backfill" = invalidate the folder/note-list/attachment
 * caches and let react-query refetch current state. Called on every socket
 * (re)connect and on wake (focus/visible/online). Replaces the deleted
 * /sync/changes cursor feed (backend #1036).
 */
export function backfillStructural(queryClient: QueryClient, vaultId: string): void {
	// One key covers the sidebar entirely — see flushBatch.
	invalidateVaultTree(queryClient, vaultId);
	queryClient.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
}

export function clampReconnectJitter(raw: unknown): number | null {
	if (typeof raw !== "number" || !Number.isFinite(raw) || raw <= 0) {
		return null;
	}
	return Math.min(raw, RECONNECT_JITTER_MAX_MS);
}

export function computeReconnectMs(
	tries: number,
	jitterMaxMs: number | null,
	rng: () => number = Math.random,
): number {
	if (tries <= 1) {
		return rng() * (jitterMaxMs ?? RECONNECT_JITTER_DEFAULT_MS);
	}
	return PHX_RECONNECT_STEPS[tries - 1] ?? 5000;
}

/** Cache the server-advertised jitter window from the sync join reply.
 *  Clamped + validated so a malformed/hostile payload can't make the client
 *  hang or hammer. Non-positive windows (including 0) are rejected, forcing
 *  the client to fall back to the default floor rather than disabling jitter. */
export function captureServerJitter(resp: unknown): void {
	const raw =
		typeof resp === "object" && resp !== null && "reconnect_jitter_max_ms" in resp
			? resp.reconnect_jitter_max_ms
			: undefined;
	const clamped = clampReconnectJitter(raw);
	if (clamped !== null) {
		serverJitterMs = clamped;
	}
}

/** Test seams. */
export function __getServerJitterMs(): number | null {
	return serverJitterMs;
}
export function __resetServerJitterMs(): void {
	serverJitterMs = null;
}

export interface NoteChangedPayload {
	event_type: string;
	path: string;
	vault_id: string;
	// "attachment" on the attachment variant of this event; absent for notes.
	kind?: string;
	// Present since backend change_json adds note id. Always invalidate by id
	// when available — useNote keys by id since the URL-by-id refactor.
	id?: string;
	content?: string;
	title?: string;
	folder?: string;
	tags?: string[];
	mtime?: number;
	// Attachment variant only.
	mime_type?: string;
	size_bytes?: number;
	updated_at?: string;
	version?: number;
}

/** Teardown and test hook: drop any pending batch and owed re-reads without
 *  flushing. A (re)connect backfills what they would have read. */
export function __resetNoteChangeBatch(): void {
	dropOwedRefetches();
	if (pending) {
		clearTimeout(pending.timer);
		pending = null;
	}
}

export function handleNoteChanged(
	payload: NoteChangedPayload,
	queryClient: QueryClient,
	activeVaultId: string,
): void {
	// Server broadcasts on the vault topic; this guard protects against
	// an unrelated vault's payload reaching the wrong queryClient (e.g.
	// mid-vault-switch race).
	if (payload.vault_id !== activeVaultId) {
		return;
	}

	if (payload.id !== undefined) {
		queryClient.invalidateQueries({ queryKey: ["note", activeVaultId, payload.id] });
	}
	// Legacy path-keyed key still in use by some hooks; keep invalidating it.
	queryClient.invalidateQueries({ queryKey: ["note", activeVaultId, payload.path] });
	// A note's edges (forward links and anyone's backlinks TO it) can change on
	// any content edit -- invalidate the whole ["backlinks"] family rather than
	// trying to compute which other notes' panels are affected.
	queryClient.invalidateQueries({ queryKey: ["backlinks"] });

	if (!pending) {
		const batch: PendingBatch = {
			queryClient,
			vaultId: activeVaultId,
			folders: new Set(),
			events: [],
			attachmentEvents: [],
			needsRefetch: false,
			timer: setTimeout(() => {
				pending = null;
				flushBatch(batch);
			}, BATCH_WINDOW_MS),
		};
		pending = batch;
	}

	pending.folders.add(payload.folder ?? folderFromPath(payload.path));
	if (payload.kind === "attachment") {
		const event = toAttachmentEvent(payload);
		if (event) {
			pending.attachmentEvents.push(event);
		} else {
			pending.needsRefetch = true;
		}
	} else {
		const event = toNoteEvent(payload);
		if (event) {
			pending.events.push(event);
		} else {
			pending.needsRefetch = true;
		}
	}

	for (const listener of listeners) {
		listener(payload);
	}
}

// Bulk pushes (POST /api/notes/batch) broadcast ONE notes.batch digest
// (op "upsert", metadata-only entries) instead of N note_changed events.
// Re-feed each entry through handleNoteChanged so per-note keys invalidate
// synchronously and list keys ride the same coalescing window.
export interface NotesBatchPayload {
	op: string;
	vault_id?: string;
	notes?: Array<{
		id: string;
		path: string;
		folder?: string;
		title?: string;
		tags?: string[];
		mtime?: number;
		version?: number;
		updated_at?: string;
		content_hash?: string;
	}>;
}

export function handleNotesBatch(
	payload: NotesBatchPayload,
	queryClient: QueryClient,
	activeVaultId: string,
): void {
	if (payload.op !== "upsert") {
		return;
	}
	if (payload.vault_id !== activeVaultId) {
		return;
	}

	for (const note of payload.notes ?? []) {
		handleNoteChanged(
			{ event_type: "upsert", vault_id: activeVaultId, ...note },
			queryClient,
			activeVaultId,
		);
	}
}

export interface FoldersBatchPayload {
	op?: string;
	folder?: string;
	folders?: string[];
	// Creates only: the stored name and id of each marker this write created.
	markers?: Array<{ id?: unknown; name?: unknown }>;
}

/** A folder marker was created/deleted/moved on the server (from the web app or
 *  the plugin). A create names its markers' ids, so it patches the tree like a
 *  note event does: the plugin seeds every empty folder of a first sync this
 *  way, and re-fetching the whole tree per batch was a per-folder full fetch.
 *  Deletes and moves change rows the event does not describe, so those (and a
 *  create from a server that sends no ids) invalidate. The event is already
 *  vault-scoped by the sync topic, so the payload carries no vault_id to check. */
export function handleFoldersBatch(
	payload: FoldersBatchPayload,
	queryClient: QueryClient,
	vaultId: string,
): void {
	const markers = toFolderMarkers(payload);
	if (!(markers && applyVaultTreeEvents(queryClient, vaultId, [], [], markers))) {
		oweRefetch(queryClient, vaultId);
	}
}

/** `folder_changed` (Engram#2523): one folder row moved, renamed or died. */
export interface FolderChangedPayload {
	folder_id: string;
	parent_id: string | null;
	name: string;
	seq: number;
	deleted?: boolean;
	device_id?: string | null;
}

// From S5 a folder rename or move is ONE `folder_changed`, not one
// note_changed per note under it, and every one of those notes changed path.
// So the tree (the sidebar) and the notes' own caches (an open note's path)
// are re-read; the payload names only the folder.
export function handleFolderChanged(
	_payload: FolderChangedPayload,
	queryClient: QueryClient,
	vaultId: string,
): void {
	// Search hits and backlinks carry each note's path, which the move changed.
	// Here, not in backfillStructural: that runs on every tab focus, and a
	// search refetch costs a query embedding.
	oweRefetch(
		queryClient,
		vaultId,
		["note", vaultId],
		["folderNotes", vaultId],
		["search", vaultId],
		["backlinks", vaultId],
	);
}

export async function connectChannel({
	userId,
	vaultId,
	getToken,
	queryClient,
	t,
}: ConnectOptions) {
	disconnectChannel();
	const gen = connectGeneration;

	const token = await getToken();

	// Superseded during the token fetch (a later connectChannel or a teardown
	// ran disconnectChannel, bumping the generation). Abort before touching the
	// singletons so we don't bind them to this now-stale connect.
	if (gen !== connectGeneration) {
		return;
	}

	latestToken = token ?? "";
	latestGetToken = getToken;
	lastForcedMintAt = Number.NEGATIVE_INFINITY;
	socket = createUserSocket(() => latestToken ?? "", {
		// `caps=name_taken`: this bundle reads `id_conflict` as a taken name
		// (`isNameTaken`), so the backend may send it. An older bundle sends no
		// caps and keeps `create_failed`, the reply its name bump keys on.
		params: () => ({ caps: "name_taken" }),
		reconnectAfterMs: (tries: number) => computeReconnectMs(tries, serverJitterMs),
	});

	// Fires on every failed (re)connect attempt — incl. an auth 403 on an
	// expired token. Refresh before the next backoff step retries; clerk-js
	// caches tokens ~60s so per-attempt refresh is cheap.
	socket.onError(() => {
		// Never rejects (catches internally) — safe as a floating call.
		refreshTokenForRetry();
	});

	socket.connect();

	// Fires on initial connect AND every reconnect. The socket drops events while
	// disconnected (no replay), so a reconnect re-arms CRDT handshakes (open docs
	// re-sync) and reconciles the structural views a gap could have staled —
	// snapshot-diff, like the plugin.
	socket.onOpen(() => {
		resyncOpenDocs("reconnect");
		backfillStructural(queryClient, vaultId);
	});

	const topic = `sync:${userId}:${vaultId}`;
	channel = socket.channel(topic);

	userChannel = socket.channel(`user:${userId}`);
	userChannel.on("connection_created", (payload: ConnectionCreatedPayload) => {
		for (const listener of connectionCreatedListeners) {
			listener(payload);
		}
	});
	userChannel.join().receive("error", (resp: unknown) => {
		console.error("user channel join failed", resp);
	});

	channel.on("note_changed", (payload: NoteChangedPayload) => {
		handleNoteChanged(payload, queryClient, vaultId);
	});

	channel.on("notes.batch", (payload: NotesBatchPayload) => {
		handleNotesBatch(payload, queryClient, vaultId);
	});

	channel.on("folders.batch", (payload: FoldersBatchPayload) => {
		handleFoldersBatch(payload, queryClient, vaultId);
	});

	channel.on("folder_changed", (payload: FolderChangedPayload) => {
		handleFolderChanged(payload, queryClient, vaultId);
	});

	channel
		.join()
		.receive("ok", (resp) => {
			captureServerJitter(resp);
			captureServerFeatures(resp);
		})
		.receive("error", (resp) => {
			rlog().error("sync", `sync channel join FAILED: ${JSON.stringify(resp).slice(0, 200)}`);
			console.error("Channel join failed", resp);
		});

	// CRDT note-sync channel — rides the same Clerk-authed socket. The session
	// singleton owns the Y.Doc registry; this channel is just its transport.
	startCrdtSession({
		vaultId,
		rebase: (docId, lineageGen, b64) => sendCrdtRebase(joinedCrdtChannel(), docId, lineageGen, b64),
		keepConflictCopy: (noteId, text) => keepLineageConflictCopy(queryClient, vaultId, noteId, text),
		push: (docId, b64, lineageGen, before) => {
			const answered = before && unsentEdits?.sent(docId, before);
			crdtChannel
				?.push("crdt_msg", { doc_id: docId, b64, gen: lineageGen })
				.receive("ok", () => {
					answered?.(true);
					// Successful ack: the channel is healthy for this note. Clear its
					// re-handshake backoff so the breaker re-arms and the next genuine
					// failure starts from the base delay (not a stale escalated one).
					clearCrdtRehandshakeBackoff(docId);
				})
				.receive("error", (resp: { reason?: string; gen?: number }) => {
					answered?.(false);
					rlog().warn(
						"crdt",
						`crdt_msg push rejected note=${docId} reason=${resp?.reason ?? "unknown"}`,
					);
					if (startLineageRecovery(docId, resp) && resp?.reason === "lineage_stale") {
						return; // re-sending this frame never helps
					}
					if (resp?.reason === "frame_too_large") {
						// Retrying would re-send the same oversized diff and loop.
						console.error(`CRDT frame rejected (frame_too_large) for ${docId} — edit not synced`);
						return;
					}
					// rate_limited or unknown error: a STEP1 re-handshake after a
					// backoff re-derives whatever the server missed.
					scheduleCrdtRehandshake(docId, resp?.reason === "rate_limited" ? 2000 : 1000);
				})
				.receive("timeout", () => {
					answered?.(false);
					// The server acks every routed crdt_msg (backend 2026-07-14), so a
					// timeout is REAL non-delivery now, not the old always-fires noise
					// that re-handshook every open note every ~3.5s forever.
					rlog().warn("crdt", `crdt_msg push timeout note=${docId} — scheduling re-handshake`);
					scheduleCrdtRehandshake(docId, 1000);
				});
		},
	});
	crdtVaultId = vaultId;
	const crdtTopic = `crdt:${userId}:${vaultId}`;
	// client_type gates server-side rename link-rewrites (engram#648 Phase 2):
	// "web" means the server rewrites [[wikilinks]] on our renames; Obsidian
	// tags "obsidian" and rewrites its own.
	crdtChannel = socket.channel(crdtTopic, { crdt_proto: 2, client_type: "web" });

	// Durable outbound queue (#1030): create/delete ops route through here so a
	// send issued while the topic isn't joined is HELD and delivered on join,
	// acked + retried with backoff, bounded + TTL'd. The caller (mutation) owns
	// its own cache reconciliation via the settled promise, so remapId is a
	// no-op; drops just get logged, and a plan-cap block surfaces the upgrade toast.
	// True while the topic is joined. The sync status does not tell: it stays
	// "synced" when a joined socket drops.
	let opsLive = false;
	// Text the server confirmed while another tab's part could not be read yet, so
	// the same text is not sent again with every try.
	const partSent = new Map<string, string>();
	let serverRow = makeServerRow(vaultId);
	const readTree = () => queryClient.getQueryData<VaultTree>(["vault-tree", vaultId]);
	// On a timer: the op leaves the queue only after its hook returns, and one
	// refresh is enough for a batch.
	const refreshTree = createCoalescer(() => invalidateVaultTree(queryClient, vaultId), {
		waitMs: 0,
		maxWaitMs: 0,
	});
	// Once per pass, however many ops it has: the list is the whole vault.
	let listStale = false;
	const refreshList = () => {
		if (opQueue?.isSending()) {
			listStale = true;
		} else {
			refreshTree.schedule();
		}
	};
	const persister = createIndexedDbPersister(userId, vaultId);
	opQueue = new CrdtOpQueueController({
		scope: `${userId}:${vaultId}`,
		channel: () => {
			// The one instance every call below uses, named by its own topic: a vault
			// or account switch replaces `crdtChannel` under a flush that is running.
			const ch = opsLive ? crdtChannel : null;
			return ch
				? {
						scope: ch.topic.replace(/^crdt:/u, ""),
						crdtCreate: (id, p, isNew) => sendCrdtCreate(ch, id, p, isNew),
						crdtDelete: (id, baseSv) => sendCrdtDelete(ch, id, baseSv),
						sendText: async (id, base) => {
							const { frame, unread } = await unsentText(id, base);
							if (persister.ended()) {
								throw new CrdtOpError("signed_out", "crdt_msg");
							}
							const key = frame && `${frame.gen}:${frame.b64}`;
							if (frame && key !== partSent.get(id)) {
								await pushRequest(ch, "crdt_msg", { doc_id: id, ...frame }).catch((err) => {
									throw retryIfRecovering(id, err);
								});
							}
							if (unread) {
								if (key) {
									partSent.set(id, key);
								}
								throw unread; // not all of it may have gone: try again
							}
							partSent.delete(id);
						},
					}
				: null;
		},
		serverRow: (id) => serverRow(id),
		isBlank: (id) => isBlankNote(vaultId, id),
		stateVector: localStateVector,
		nextPath: (path, id) => nextFreePath(readTree(), path, id),
		remapId: () => {
			// no-op: the calling mutation swaps the optimistic id for the settled
			// server id (adopt included) via the promise this returns.
		},
		onDropSurfaced: (op, reason) => {
			rlog().warn("crdt", `crdt_${op.kind} dropped (${reason}) undelivered: ${op.docId}`);
			const name = noteName(op.from?.[0] ?? opPath(op) ?? "");
			if (reason === "unsure" && name) {
				notify.error(
					t(
						"“{name}” may have changed after you deleted it, so it was kept. Delete it again if you still want to.",
						{ name },
					),
				);
			} else if (reason === "stale" && name) {
				notify.error(
					op.kind === "delete"
						? t("“{name}” was changed after you deleted it, so it was kept.", { name })
						: t("“{name}” was moved, renamed or deleted elsewhere, so your change was not made.", {
								name,
							}),
				);
			}
			refreshList();
		},
		// After a reload no mutation waits for the op, so its message comes from here.
		onUnclaimedDrop: (op) => {
			if (op.kind !== "text") {
				notify.error(op.kind === "delete" ? t("Delete failed.") : t("Rename failed."));
			}
		},
		// The note stays in the list, and opens with its text.
		onRefused: (op) => {
			const name = noteName(opPath(op) ?? "");
			notify.error(
				t("The server did not accept “{name}”. It is still in this browser: rename or copy it.", {
					name,
				}),
				{ id: `op-refused-${op.docId}` },
			);
			refreshList();
		},
		onHandledElsewhere: () => refreshList(),
		onDelivered: (op, claimed) => {
			if (op.kind === "text") {
				// Its body may have been read before the text was there.
				queryClient.invalidateQueries({ queryKey: ["note", vaultId, op.docId] });
			} else if (!claimed) {
				refreshList(); // a waiting mutation refreshes the list itself
			}
		},
		onFlushed: () => {
			if (listStale) {
				listStale = false;
				refreshTree.schedule();
			}
		},
		onChange: heldOpsChanged,
		onStuck: (op) => {
			const name = noteName(opPath(op) ?? "");
			if (op.kind !== "delete") {
				notify.error(t("“{name}” isn't saved on the server yet. Still trying.", { name }));
			} else if (name) {
				notify.error(t("“{name}” isn't deleted on the server yet. Still trying.", { name }));
			}
		},
		onLimitSurfaced: (_op, reason) => notify.error(t(limitMessage(reason))),
		persister,
		mintId: () => uuid7(),
	});
	const queue = opQueue;
	const edits = new UnsentEdits({
		isLive: () => opsLive,
		owe: (id, before, when) =>
			queue.oweText(
				id,
				() => ({
					path: readTree()?.notes.find((n) => n.id === id)?.path ?? "",
					base: toB64(encodeStateVector(before)),
				}),
				when,
			),
		postpone: (op, delayMs) => queue.postpone(op, delayMs),
		withdraw: (op) => queue.withdraw(op),
	});
	unsentEdits = edits;
	document.addEventListener("visibilitychange", noteDownWhenHidden); // once, however often
	setHeldOps({
		vaultId,
		pending: () => queue.pending(),
		isLive: () => opsLive,
		sendNow: () => {
			edits.noteDown();
			queue.sendNow();
		},
	});
	opQueue
		.start()
		.then(() => {
			// The tree may have loaded before the saved ops did.
			queryClient.setQueryData<VaultTree>(["vault-tree", vaultId], (tree) =>
				tree ? applyHeldOps(tree, heldOps(vaultId)) : tree,
			);
		})
		.catch(() => {
			// start() only reads persisted ops; a failure just means no restore
		});
	// Hold ops from the moment the topic is gone. Phoenix would buffer a push made
	// now and send it on the rejoin, however late and unchecked.
	const holdOps = () => {
		opsLive = false;
		queue.left();
	};
	crdtChannel.onError(holdOps);
	// doc_id IS the note_id on the wire (id-keyed CRDT doc_id) — no path
	// splitting needed.
	crdtChannel.on("crdt_msg", (p: { doc_id: string; b64: string; gen?: number }) => {
		crdtHandleFrame(p.doc_id, p.b64, p.gen).catch((err) =>
			console.warn("CRDT frame handling error (dropped)", err),
		);
	});
	crdtChannel.on("crdt_doc_ready", (p: { doc_id: string }) => {
		crdtEnrollIfLive(p.doc_id);
	});
	crdtChannel.on("crdt_room_closed", (p: { doc_id: string }) => {
		crdtHandleRoomClosed(p.doc_id);
	});
	// Phoenix rejoins on every join error, so a permanent refusal repeats every
	// few seconds; toast it once per refused stretch, not per rejoin.
	let refusalToasted = false;
	crdtChannel
		.join()
		.receive("ok", () => {
			refusalToasted = false;
			queue.clearRefusal();
			rlog().info("crdt", "crdt channel joined — live note sync active");
			notifyCrdtChannelJoined();
			opsLive = true;
			serverRow = makeServerRow(vaultId); // what it read before the gap is old
			queue.joined().catch(() => {
				// a flush error is transient; the 5s ticker re-drives due ops
			});
		})
		.receive("error", (resp) => {
			rlog().error("crdt", `crdt channel join FAILED: ${JSON.stringify(resp).slice(0, 200)}`);
			notifyCrdtChannelError();
			holdOps();
			console.error("CRDT channel join failed", resp);
			if (isPermanentJoinRefusal(resp)) {
				queue.refuse(resp.reason);
				if (!refusalToasted) {
					refusalToasted = true;
					toastJoinRefused(t);
				}
			}
		});
}

/**
 * CRDT note create/delete over the live `crdt:` channel — the socket-native
 * replacement for REST `POST /notes` / `/notes/batch-delete` / `DELETE
 * /notes/by-id` (web REST-purge, issue #1101).
 *
 * Routed through the durable op queue (#1030): the returned promise settles on
 * the op's FINAL outcome — resolving with the authoritative doc_id (ADOPT-safe)
 * once the server acks, or rejecting on a terminal reason / ttl / overflow /
 * max-attempts drop. An op issued while the topic isn't joined is HELD and
 * delivered on reconnect, not dropped. Falls back to a direct (reject-fast) send
 * only when no connection/queue exists.
 */
export async function crdtCreateNote(
	docId: string,
	path: string,
	what: CreateKind = {},
): Promise<string> {
	assertVault("crdt_create");
	return await (opQueue
		? opQueue.enqueueCreate(docId, path, what)
		: sendCrdtCreate(joinedCrdtChannel(), docId, path));
}

export async function crdtDeleteNote(
	docId: string,
	row?: { path: string; updated_at: string },
): Promise<{ doc_id: string }> {
	assertVault("crdt_delete");
	return await (opQueue
		? opQueue.enqueueDelete(docId, row)
		: sendCrdtDelete(joinedCrdtChannel(), docId));
}

/**
 * Create a note WITH content in one round trip: build a genesis frame from the
 * markdown and send it with the `crdt_create` frame. Returns the server's
 * authoritative doc_id, or rejects with a CrdtOpError. The socket-native
 * replacement for `POST /notes {path, content}` (the copy-note / seed paths —
 * issue #1101).
 */
export async function crdtCreateNoteWithContent(
	docId: string,
	path: string,
	markdown: string,
): Promise<string> {
	// Refuse BEFORE the create, not after. `buildGenesisFrame` encodes markdown
	// into the `content` Y.Text, and the server's roomless seed declines any
	// non-`.md` path for that exact reason — a canvas keeps its board in Y.Maps,
	// so a markdown projection over it writes an empty body. Sending anyway gets
	// `genesis: "absent"`: the ROW is created and the body is not, leaving an
	// orphan empty note behind a failed mutation. Nothing downstream deletes it.
	if (!path.endsWith(".md")) {
		throw new CrdtOpError("not_markdown", "crdt_create");
	}
	assertVault("crdt_create");
	const b64 = buildGenesisFrame(markdown);
	const res = await sendCrdtCreateWithContent(joinedCrdtChannel(), docId, path, b64);
	// ADOPT guard: unlike a bare crdt_create (adopt-safe — no content to lose),
	// a create-WITH-content that adopts a DIFFERENT note at an occupied path
	// silently drops our genesis frame (backend skips seeding a non-empty doc,
	// or worse seeds our content into an unrelated empty occupant). A mismatched
	// doc_id means the path was taken — surface it as the same conflict the old
	// POST /notes 409 produced so the caller can toast, not vanish the copy.
	if (res.doc_id !== docId) {
		throw new CrdtOpError("create_failed", "crdt_create");
	}
	// Only `stored` means the body actually landed. The retired batch frame
	// reported `status: "ok"` whether or not its seed took, so a copy whose
	// genesis was declined looked like a success and produced a silently EMPTY
	// duplicate. `crdt_create` reports the real outcome — surface it, so the
	// caller's existing toast fires instead of the user finding a blank note.
	//
	// With the `.md` guard above, the one PREDICTABLE decline is gone, and
	// everything left here is a server-side surprise: a frame we built that the
	// server could not decode, guard or apply. Those collapse to `absent` on the
	// wire (`maybe_seed_detached`'s reason atoms are telemetry-only), so this
	// cannot say which — hence one reason rather than a fake taxonomy.
	//
	// NOTE the asymmetry with the guard above: by here the row EXISTS and is
	// empty. Rejecting rolls the caller's optimistic placeholder back while the
	// server keeps the row, so the empty note reappears on the next refetch.
	// That is the lesser evil — the alternative is reporting success for a
	// duplicate that lost its content — but it is why the predictable case is
	// caught before the create rather than here.
	//
	// NOT remapped to `create_failed` on `occupied`. The id-mismatch check above
	// already owns the adopt case, so reaching here with `occupied` means the id
	// MATCHED — the row is ours and `reconcile_with_row` saw `:declined`, a
	// concurrent write that beat our CAS on our own fresh row. Calling that a
	// name collision toasts "a note with that name already exists" for a path
	// that was free.
	if (res.genesis !== "stored") {
		// Clean up the row we just created but could not fill. The server commits
		// genesis BEFORE seeding, so throwing alone leaves a blank note behind: the
		// caller's onError rolls back its optimistic placeholder, then onSettled
		// refetches and the server's empty copy appears anyway — an error toast AND
		// the blank note, which is worse than the silent blank note this replaced.
		//
		// ONLY on `absent`, which is the one outcome that means the row is provably
		// empty (`reconcile_with_row` downgrades to `occupied` whenever the note
		// snapshot shows a body). Deleting on `occupied` would destroy the
		// concurrent write that filled it. Best-effort: the throw is the contract,
		// so a failed cleanup must not replace the real reason with a delete error.
		if (res.genesis === "absent") {
			try {
				await crdtDeleteNote(res.doc_id);
			} catch {
				// Left an empty note behind. Recoverable by hand, and reporting the
				// delete's failure instead of the seed's would hide why we are here.
			}
		}
		throw new CrdtOpError("not_seeded", "crdt_create");
	}
	return res.doc_id;
}

/** True when the live-sync socket exists and Phoenix reports it OPEN. Note: a
 *  truly half-open socket (TCP dead, Phoenix hasn't seen the close) still reads
 *  OPEN here — the wake trigger's online/long-hidden signals cover that case,
 *  since isConnected() alone can't distinguish half-open from live. */
export function isSocketConnected(): boolean {
	return socket?.isConnected() ?? false;
}

/**
 * Reconnect the live socket with a freshly-minted token, WITHOUT tearing down
 * the CRDT session. `socket.disconnect()` + `socket.connect()` re-establishes
 * the transport in place: phoenix re-reads the (now-refreshed) params token and
 * re-joins both channels (they enter `errored` on close and rejoin on reopen),
 * and the existing `socket.onOpen` re-runs `resyncOpenDocs` (STEP1 delivers any
 * edits made while disconnected) + the cursor backfill. Because the Y.Docs and
 * the CRDT session are never destroyed, an open editor stays bound to its live
 * doc — no rebind, no lost keystrokes.
 *
 * No-op when there is no live socket (the mount effect owns the initial connect).
 */
export async function reconnectWithFreshToken(
	getToken: () => Promise<string | null>,
): Promise<void> {
	if (!socket) {
		return;
	}
	const gen = connectGeneration;
	const token = await getToken();
	// A vault switch / teardown (disconnectChannel bumps the generation and nulls
	// the socket) ran during the token fetch — don't reconnect a dead/replaced socket.
	if (gen !== connectGeneration || !socket) {
		return;
	}
	latestToken = token ?? "";
	// Reconnect only AFTER teardown completes: phoenix's disconnect() tears the
	// conn down asynchronously (sets `disconnecting`), and a synchronous connect()
	// would start a second conn mid-teardown. The callback runs once the old conn
	// is fully closed; connect() then re-reads params (fresh token) and the errored
	// channels rejoin. Re-check the generation + identity inside the callback: a
	// vault switch / teardown can land during phoenix's (~1.5s) async close, and
	// reviving `s` then would leak an orphaned socket with a stale-vault onOpen.
	const s = socket;
	s.disconnect(() => {
		if (gen === connectGeneration && socket === s) {
			s.connect();
		}
	});
}

/**
 * Install the socket-health triggers: on tab focus / visibilitychange→visible /
 * online, either reconnect (fresh-token, session-preserving) or just backfill.
 *
 * The CRDT-resync triggers assume the socket
 * is alive; after a long idle or laptop sleep it can be half-open with no
 * `onclose`, so nothing re-establishes it and live updates stop until a reload.
 * `reconnect` fires when the socket is dead, or when the wake signal implies it's
 * stale despite reading OPEN: an `online` transition (network changed) or a long
 * hidden gap. A live socket on a short wake just runs `backfill`. Both are
 * injected; `isConnected` is injectable for tests. Returns a listener cleanup.
 */
export function installSocketHealthTriggers(
	reconnect: () => void,
	backfill: () => void,
	isConnected: () => boolean = isSocketConnected,
): () => void {
	let timer: ReturnType<typeof setTimeout> | null = null;
	let pendingForce = false;
	let hiddenAt: number | null = null;
	// Trailing-edge coalesce: OR every event's force flag across the burst, then
	// act ONCE when it settles. Leading-edge would let an early `focus` (which
	// reads a half-open socket as "connected" → backfill) swallow the later
	// `online`/stale-visible event whose whole job is to force the reconnect
	// through that lie — the exact case this fix targets.
	const schedule = (forceReconnect: boolean) => {
		pendingForce ||= forceReconnect;
		if (timer !== null) {
			return;
		}
		timer = setTimeout(() => {
			timer = null;
			const force = pendingForce;
			pendingForce = false;
			if (force || !isConnected()) {
				reconnect();
			} else {
				backfill();
			}
		}, WAKE_COALESCE_MS);
	};
	const onVisible = () => {
		if (document.visibilityState === "hidden") {
			hiddenAt = Date.now();
			return;
		}
		// Back to visible: a socket hidden longer than the staleness window may be
		// half-open (isConnected() can't tell), so force a reconnect.
		const stale = hiddenAt !== null && Date.now() - hiddenAt > STALE_HIDDEN_MS;
		hiddenAt = null;
		schedule(stale);
	};
	// A network transition almost always means the old socket is stale — and it's
	// the one signal where isConnected() most reliably lies (half-open). Force it.
	const onOnline = () => schedule(true);
	const onFocus = () => schedule(false);
	// visibilitychange targets document, not window (does not bubble).
	document.addEventListener("visibilitychange", onVisible);
	window.addEventListener("online", onOnline);
	window.addEventListener("focus", onFocus);
	return () => {
		if (timer !== null) {
			clearTimeout(timer);
		}
		document.removeEventListener("visibilitychange", onVisible);
		window.removeEventListener("online", onOnline);
		window.removeEventListener("focus", onFocus);
	};
}

export function disconnectChannel() {
	connectGeneration++;
	latestGetToken = null;
	// A getToken() hung across this teardown must not block refreshes for the
	// NEXT connection forever (review 2026-07-15) — the generation guard
	// already discards its eventual result.
	tokenRefresh = null;
	__resetNoteChangeBatch();
	unsentEdits?.stop(); // before the queue, which saves what this adds
	unsentEdits = null;
	if (opQueue) {
		opQueue.stop();
		opQueue = null;
		setHeldOps(null);
	}
	if (crdtChannel) {
		crdtChannel.leave();
		crdtChannel = null;
	}
	stopCrdtSession();
	if (userChannel) {
		userChannel.leave();
		userChannel = null;
	}
	if (channel) {
		channel.leave();
		channel = null;
	}
	if (socket) {
		socket.disconnect();
		socket = null;
	}
}

/** Subscribes to `connection_created`; returns the unsubscribe. */
export function onConnectionCreated(listener: (p: ConnectionCreatedPayload) => void): () => void {
	connectionCreatedListeners.add(listener);
	return () => {
		connectionCreatedListeners.delete(listener);
	};
}
