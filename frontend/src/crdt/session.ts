import { Awareness } from "y-protocols/awareness";
import * as Y from "yjs";
import { fromB64, toB64 } from "../lib/base64";
import { rlog } from "../observability/remote-log";
import { CrdtChannel, type CrdtSend, updateFrame } from "./channel";
import { CrdtEnrollment } from "./enrollment";
import { knownCrdtDbs } from "./idb-registry";
import { LocalStoreError, SlowOpenings, STORE_WAIT_MS } from "./local-store";
import { CRDT_IDB_PREFIX, CrdtManager } from "./manager";
import { crdtMark } from "./perf";

interface Session {
	vaultId: string;
	manager: CrdtManager;
	channel: CrdtChannel;
	enrollment: CrdtEnrollment;
	awareness: Map<string, Awareness>;
	/** note_ids currently open in the editor (via openDoc / closeDoc). Gates
	 *  enrollIfLive (a background note never materializes a Y.Doc) and the
	 *  epoch bump in stopCrdtSession. */
	openNoteIds: Set<string>;
}

let session: Session | null = null;

/** Lineage recovery transports (see `handleLineageStale`), set per session. */
let rebaseTransport: StartSessionOpts["rebase"] | null = null;
let conflictCopy: StartSessionOpts["keepConflictCopy"] | null = null;

/** Monotonically-increasing counter bumped on every stopCrdtSession call.
 *  openDoc captures it at entry and bails if it changes across any await,
 *  covering notes that are parked in waitForSessionStart when the stop fires. */
let sessionGeneration = 0;

/** Resolvers parked by openDoc calls that arrived before the session started. */
let sessionStartWaiters: Array<() => void> = [];

/** Per-note_id cancellation epochs. Bumped by closeDoc/stopCrdtSession; an
 *  in-flight openDoc captures the epoch at entry and bails (cleaning up any
 *  partial state) if it changed across an await. Module-level so a closeDoc
 *  issued while no session exists still cancels a waiting openDoc. */
const docEpochs = new Map<string, number>();

/** Pending per-note_id rehandshake timers (error/timeout reply recovery). */
const rehandshakeTimers = new Map<string, ReturnType<typeof setTimeout>>();

/** Per-note consecutive re-handshake attempts, for exponential backoff + a
 *  circuit-breaker. Cleared by `clearRehandshakeBackoff` on a successful
 *  crdt_msg ack (connectivity proven for that note) and on teardown. Without a
 *  bound, a persistently-failing handshake re-fired every ~1s forever and,
 *  combined with the reconnect-driven `resyncOpenDocs`, turned any socket
 *  hiccup into a CPU-melting storm. */
const rehandshakeAttempts = new Map<string, number>();
const REHANDSHAKE_MAX_ATTEMPTS = 6;
const REHANDSHAKE_MAX_DELAY_MS = 30_000;

/** Throttle for `resyncOpenDocs`: a reconnect storm fires `socket.onOpen` many
 *  times in seconds, and each call re-enrolls every open doc. One re-sync per
 *  window is enough to recover; the rest is amplification. NEGATIVE_INFINITY so
 *  the first call in a session always passes. */
const RESYNC_MIN_INTERVAL_MS = 3000;
let lastResyncAt = Number.NEGATIVE_INFINITY;
// What claimed the current window. A `refocus` must not swallow a `reconnect`
// that follows it: on a laptop wake the crdt triggers resync synchronously,
// then `installSocketHealthTriggers` coalesces at 500ms and forces a real
// reconnect whose `socket.onOpen` lands inside the same window. Throttling that
// away sends STEP1 only over the OLD socket and leaves open docs unhandshaked
// on the fresh one — deaf until a later trigger that never comes if the user
// stays in the tab.
let lastResyncTrigger: ResyncTrigger = "reconnect";

function bumpEpoch(noteId: string): void {
	docEpochs.set(noteId, (docEpochs.get(noteId) ?? 0) + 1);
}

function waitForSessionStart(): Promise<void> {
	if (session) {
		return Promise.resolve();
	}
	return new Promise((resolve) => sessionStartWaiters.push(resolve));
}

let syncStatus: CrdtSyncStatus = "connecting";
const syncStatusListeners = new Set<(s: CrdtSyncStatus) => void>();

function setCrdtSyncStatus(s: CrdtSyncStatus): void {
	if (syncStatus === s) {
		return;
	}
	syncStatus = s;
	for (const cb of syncStatusListeners) {
		cb(s);
	}
}

// ── Sync status ────────────────────────────────────────────────────────────
// ── Lineage generation recovery ────────────────────────────────────────────
// The server compacted a note to a new lineage generation (backend
// `CrdtCompaction`). This tab's doc, live or in IndexedDB, is the old lineage:
// it must never merge into the new one (that doubles the text, #958). So it
// sends its whole doc once (`crdt_rebase`; the server carries over exactly the
// edits it lacks), then drops the doc and its stored data and re-syncs an empty
// doc of the new generation. Single-flight per note.

const recovering = new Map<string, Promise<void>>();
const resetListeners = new Set<(noteId: string) => void>();
const REBASE_MAX_ATTEMPTS = 6;

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

/** Wait until nobody types in the note. False if that takes too long. */
async function quiet(s: Session, noteId: string): Promise<boolean> {
	for (let i = 0; i < 30; i++) {
		const before = Y.snapshot(await s.manager.getDoc(noteId));
		await sleep(1000);
		if (session !== s) {
			return false;
		}
		if (Y.equalSnapshots(before, Y.snapshot(await s.manager.getDoc(noteId)))) {
			return true;
		}
	}
	return false;
}

async function recoverLineage(noteId: string, serverGen: number): Promise<void> {
	const s = session;
	const rebase = rebaseTransport;
	if (!(s && rebase)) {
		return;
	}
	let doc = await s.manager.getDoc(noteId);
	const localGen = s.manager.getGen(noteId);
	// Equal: a late reply about the generation this doc already holds. An
	// OLDER one is a late frame or a restored server: the rebase asks the
	// row, and `lineage_current` below tells them apart.
	if (serverGen === localGen || session !== s) {
		return;
	}
	let sent = Y.snapshot(doc);
	let reply: RebaseReply = { ok: false, reason: "busy" };
	for (let attempt = 0; attempt < REBASE_MAX_ATTEMPTS; attempt++) {
		sent = Y.snapshot(doc);
		reply = await rebase(noteId, localGen, toB64(Y.encodeStateAsUpdate(doc)));
		if (session !== s) {
			return;
		}
		doc = await s.manager.getDoc(noteId); // closed, or closed and opened again, since
		if (reply.ok) {
			if (Y.equalSnapshots(sent, Y.snapshot(doc))) {
				break;
			}
			if (!(await quiet(s, noteId))) {
				return;
			}
			doc = await s.manager.getDoc(noteId);
			continue;
		}
		if (!["busy", "rate_limited", "timeout"].includes(reply.reason)) {
			break;
		}
		await sleep(Math.min(1000 * 2 ** attempt, 30_000));
	}
	if (session !== s) {
		return;
	}
	rlog().info(
		"crdt",
		`lineage recovery note=${noteId} gen ${localGen}->${serverGen} result=${reply.ok ? reply.outcome : reply.reason}`,
	);
	if (reply.ok) {
		if (!Y.equalSnapshots(sent, Y.snapshot(doc))) {
			return; // still typing: keep the doc, the next stale reply starts over
		}
		await adopt(s, noteId, reply.gen);
		return;
	}
	switch (reply.reason) {
		case "lineage_current":
			if (typeof reply.gen !== "number") {
				return;
			}
			if (reply.gen < localGen) {
				// The row is BEHIND this doc: a database restored from before a
				// compaction. This doc is not its lineage and never merges into
				// it: keep the text, then adopt the server's generation.
				rlog().warn(
					"crdt",
					`lineage: server is at gen ${reply.gen}, behind note=${noteId} gen ${localGen}; adopting`,
				);
				await keepTextThenAdopt(s, noteId, reply.gen);
				return;
			}
			// The doc already IS the current lineage (its generation record was
			// lost, or the hint was a late frame): record it and sync normally.
			// Nothing is dropped.
			await s.manager.setGen(noteId, reply.gen);
			s.enrollment.reset(noteId);
			s.enrollment.enroll(noteId);
			return;
		case "lineage_expired":
		case "frame_too_large":
			await keepTextThenAdopt(s, noteId, reply.gen ?? serverGen);
			return;
		default:
			// busy past the budget, not found, or an unknown reply: keep the doc.
			// The next stale reply retries.
			return;
	}
}

/** The local doc cannot carry over: keep its text as a conflict copy, then
 *  adopt the server's lineage of generation `gen`. */
async function keepTextThenAdopt(s: Session, noteId: string, gen: number): Promise<void> {
	if (!(await quiet(s, noteId))) {
		return;
	}
	const text = (await s.manager.getDoc(noteId)).getText("content").toString();
	if (text.trim() !== "" && conflictCopy) {
		await conflictCopy(noteId, text);
		const now = await s.manager.getDoc(noteId);
		if (session !== s || now.getText("content").toString() !== text) {
			return; // typed since: keep the doc, the next stale reply copies all of it
		}
	}
	await adopt(s, noteId, gen);
}

async function adopt(s: Session, noteId: string, gen: number): Promise<void> {
	const a = s.awareness.get(noteId);
	if (a) {
		a.destroy();
		s.awareness.delete(noteId);
	}
	s.enrollment.reset(noteId);
	await s.manager.resetDoc(noteId, gen);
	if (session !== s) {
		return;
	}
	for (const cb of resetListeners) {
		cb(noteId);
	}
	if (s.openNoteIds.has(noteId)) {
		s.enrollment.enroll(noteId);
	} else {
		// Recovery materialized it; a background note keeps no live doc.
		s.manager.closeDoc(noteId);
	}
}

interface NoteText {
	/** One sync frame, null if there is no text. */
	frame: { b64: string; gen: number } | null;
	/** Set if the note is open here but its store could not be read. Text another tab
	 *  left there may be missing from the frame. */
	unread?: LocalStoreError;
}
/** Docs of open notes whose text is wanted; the manager owns and closes them. */
const liveDocs = new SlowOpenings<Y.Doc>(() => undefined);

/** The server takes 5 MB in one frame (`@max_frame_bytes`), which is this in base64. */
const MAX_FRAME_B64 = 6_600_000;

/** All of the text, so nothing depends on what the server has. Only if that is too
 *  much for one frame: what was added since `base`. */
function textFrame(doc: Y.Doc, gen: number, base?: string): NoteText["frame"] {
	if (Y.encodeStateVector(doc).length <= 1) {
		return null;
	}
	const all = updateFrame(Y.encodeStateAsUpdate(doc));
	const b64 =
		base && all.length > MAX_FRAME_B64
			? updateFrame(Y.encodeStateAsUpdate(doc, fromB64(base)))
			: all;
	return { b64, gen };
}

/** The text this browser has of a note whose text the server may lack. An open note
 *  also starts its live sync. Rejects if the local store cannot be read or does not
 *  answer in time. */
export async function unsentText(noteId: string, base?: string): Promise<NoteText> {
	const s = session;
	if (!s) {
		throw new Error("no CRDT session");
	}
	const { manager } = s;
	const check = () => {
		if (session !== s) {
			throw new Error("CRDT session ended");
		}
	};
	if (!manager.hasDoc(noteId)) {
		// Not opened for this: loading a doc sends its bytes at once, also when the
		// store answers after the queue stopped waiting.
		const frame = await manager.readStored(noteId, (doc, gen) => textFrame(doc, gen, base));
		check();
		return { frame };
	}
	let unread: LocalStoreError | undefined;
	// Another tab may have had it open too, and be closed by now. Shorter than the
	// wait for the doc, so what was typed here still goes out.
	await manager.pullStored(noteId, STORE_WAIT_MS / 2).catch((err) => {
		if (!(err instanceof LocalStoreError)) {
			throw err;
		}
		unread = err;
	});
	return liveDocs.use(
		noteId,
		() => manager.getDoc(noteId),
		() => {
			check();
			const doc = manager.liveDoc(noteId);
			if (!doc) {
				throw new Error("doc closed");
			}
			if (s.openNoteIds.has(noteId)) {
				s.enrollment.reset(noteId);
				s.enrollment.enroll(noteId);
			}
			return { frame: textFrame(doc, manager.getGen(noteId), base), unread };
		},
	);
}

/** What woke the resync. Both paths do identical work, but they are very
 *  different incidents: `reconnect` means the socket actually dropped, while
 *  `refocus` is a tab regaining visibility with a healthy socket. This line is
 *  the only trace either leaves in `client_logs`, so one shared wording makes a
 *  benign tab switch read as a disconnect during prod triage. */
export type ResyncTrigger = "reconnect" | "refocus";

/** On socket reconnect: clear each open doc's handshake guard and re-enroll it
 *  so a fresh STEP1 is sent. Removes the dependency on the server re-firing
 *  crdt_doc_ready. Open docs are those with a live Awareness entry (created by
 *  openDoc, removed by closeDoc). */
export function resyncOpenDocs(trigger: ResyncTrigger = "reconnect"): void {
	if (!session) {
		return;
	}
	// Throttle: a reconnect storm fires this many times per second; one full
	// re-enroll per window recovers, the rest just amplifies the storm.
	const now = Date.now();
	// A reconnect always beats a window claimed by a refocus — the two are not
	// interchangeable, and only the reconnect knows the socket underneath it
	// changed. Reconnect-after-reconnect stays throttled: that is the storm this
	// exists to bound.
	const upgrades = trigger === "reconnect" && lastResyncTrigger === "refocus";
	if (!upgrades && now - lastResyncAt < RESYNC_MIN_INTERVAL_MS) {
		return;
	}
	lastResyncAt = now;
	lastResyncTrigger = trigger;
	// A reconnect (or a tab refocus) is a new connectivity epoch: attempts racked
	// up against the OLD socket say nothing about this one. Clear the whole map so
	// every open doc re-handshakes with a full budget — mirrors the plugin's
	// `clearStrandHealAttempts()` on `onCrdtTopicJoined`. The throttle above is
	// what keeps this from becoming its own storm.
	rehandshakeAttempts.clear();
	const ids = [...session.awareness.keys()];
	if (ids.length > 0) {
		// Fixed "resync (" prefix: the backend's client_logs allowlist
		// (Engram.Logs.PersistPolicy) matches on it.
		rlog().info("crdt", `resync (${trigger}): re-enrolling ${ids.length} open doc(s)`);
	}
	for (const id of ids) {
		session.enrollment.reset(id); // clears enrolled set + CrdtChannel.initiated guard
		session.enrollment.enroll(id); // re-sends STEP1 (idempotent; reset re-armed it)
	}
}

/**
 * Wire tab focus + visibility triggers to re-handshake open CRDT docs.
 *
 * A backgrounded/throttled tab can miss live `crdt_msg` pushes -- the browser
 * may idle-drop frames or keep the socket half-connected so the reconnect path
 * (`resyncOpenDocs` on socket `onOpen`) never fires, leaving the editor diverged
 * with no catch-up signal. On the tab becoming visible/focused we re-run STEP1
 * for every open doc; the server answers STEP2 with only the diff, so it is
 * cheap and idempotent (a no-op when already in sync). Returns a cleanup that
 * removes the listeners.
 */
export function installCrdtResyncTriggers(): () => void {
	const onVisible = () => {
		if (document.visibilityState === "visible") {
			resyncOpenDocs("refocus");
		}
	};
	// Named, and NOT `resyncOpenDocs` passed directly: a listener is called with
	// the Event, which would arrive as the trigger argument and log a FocusEvent.
	// It also has to be the same reference for removeEventListener to detach it —
	// an inline arrow here would leak the listener on every cleanup.
	const onFocus = () => resyncOpenDocs("refocus");
	// visibilitychange targets document, not window (does not bubble).
	document.addEventListener("visibilitychange", onVisible);
	window.addEventListener("focus", onFocus);
	return () => {
		document.removeEventListener("visibilitychange", onVisible);
		window.removeEventListener("focus", onFocus);
	};
}

/** Called by the transport layer when the CRDT Phoenix channel joins OK. */
export function notifyCrdtChannelJoined(): void {
	setCrdtSyncStatus("synced");
}

/** Called by the transport layer when the CRDT Phoenix channel join fails. */
export function notifyCrdtChannelError(): void {
	setCrdtSyncStatus("error");
}

/** Test seam: is `noteId` currently tracked as open in the session? */
export function __isNoteOpen(noteId: string): boolean {
	return session?.openNoteIds.has(noteId) ?? false;
}

export type CrdtSyncStatus = "connecting" | "synced" | "error";

export function getCrdtSyncStatus(): CrdtSyncStatus {
	return syncStatus;
}

export function subscribeToCrdtSyncStatus(cb: (s: CrdtSyncStatus) => void): () => void {
	syncStatusListeners.add(cb);
	return () => syncStatusListeners.delete(cb);
}

/** The `crdt_rebase` reply (backend `CrdtCompaction.rebase/6`). */
export type RebaseReply =
	| { ok: true; gen: number; outcome: "unchanged" | "rebased" }
	| { ok: false; reason: string; gen?: number };

export interface StartSessionOpts {
	vaultId: string;
	/** Transport out: push a base64 y-protocols frame for docId (a note_id) to
	 *  the server, with the lineage generation of the local doc. */
	push: CrdtSend;
	/** `crdt_rebase`: carry a stale doc's unsynced edits onto the note's
	 *  current generation. `b64` is the whole doc as a v1 update. */
	rebase?: (docId: string, gen: number, b64: string) => Promise<RebaseReply>;
	/** The server no longer holds the old lineage: keep the local text as a
	 *  separate note before the doc is dropped. */
	keepConflictCopy?: (noteId: string, text: string) => Promise<void>;
	onPersistError?: (noteId: string, err: unknown) => void;
}

export function startCrdtSession(opts: StartSessionOpts): void {
	stopCrdtSession();
	setCrdtSyncStatus("connecting");
	// Declare channel first so the onUpdate closure can reference it.
	// channel is assigned before any update tick fires.
	let channel: CrdtChannel;
	const manager = new CrdtManager({
		onUpdate: (docId, update, _origin, before) => channel.sendUpdateRaw(docId, update, before),
		onPersistError: opts.onPersistError,
	});
	channel = new CrdtChannel({
		manager,
		send: opts.push,
		onGenerationMismatch: (docId, gen) => handleLineageStale(docId, gen),
	});
	rebaseTransport = opts.rebase ?? null;
	conflictCopy = opts.keepConflictCopy ?? null;
	const openNoteIds = new Set<string>();
	const enrollment = new CrdtEnrollment({
		startSync: (id) => channel.startSync(id),
		resetSync: (id) => channel.resetSync(id),
	});
	session = {
		vaultId: opts.vaultId,
		manager,
		channel,
		enrollment,
		awareness: new Map(),
		openNoteIds,
	};
	const waiters = sessionStartWaiters;
	sessionStartWaiters = [];
	for (const w of waiters) {
		w();
	}
}

export function stopCrdtSession(): void {
	if (!session) {
		return;
	}
	sessionGeneration++;
	for (const id of session.openNoteIds) {
		bumpEpoch(id);
	}
	for (const id of session.awareness.keys()) {
		bumpEpoch(id);
	}
	for (const a of session.awareness.values()) {
		a.destroy();
	}
	for (const t of rehandshakeTimers.values()) {
		clearTimeout(t);
	}
	rehandshakeTimers.clear();
	rehandshakeAttempts.clear();
	lastResyncAt = Number.NEGATIVE_INFINITY;
	lastResyncTrigger = "reconnect";
	liveDocs.clear();
	session.manager.destroy().catch((e) => console.warn("CRDT session teardown error", e));
	session = null;
}

/** Open (or attach to) the Y.Doc for a note, keyed by its stable note_id.
 *  Markdown-only eligibility is the CALLER's responsibility (note-page.tsx
 *  checks the note's current path before invoking this) — note_id alone
 *  carries no extension information to gate on here. */
export async function openDoc(
	noteId: string,
): Promise<{ ytext: Y.Text; awareness: Awareness; doc: Y.Doc } | null> {
	crdtMark(noteId, "open:start");
	const epoch = docEpochs.get(noteId) ?? 0;
	const gen = sessionGeneration;
	await waitForSessionStart();
	crdtMark(noteId, "open:session-ready");
	const s = session;
	if (!s || sessionGeneration !== gen || (docEpochs.get(noteId) ?? 0) !== epoch) {
		return null; // closed or torn down while waiting
	}
	s.openNoteIds.add(noteId);
	let ytext: Y.Text;
	try {
		ytext = await s.manager.getSharedText(noteId);
	} catch (err) {
		if (!(err instanceof LocalStoreError)) {
			throw err;
		}
		rlog().warn("crdt", `note not opened note=${noteId}: ${err.message}`);
		if (session === s && (docEpochs.get(noteId) ?? 0) === epoch) {
			s.openNoteIds.delete(noteId);
		}
		return null;
	}
	if (session !== s || sessionGeneration !== gen || (docEpochs.get(noteId) ?? 0) !== epoch) {
		// closeDoc/stop ran during the await. Do NOT delete the open marker: an
		// epoch bump means closeDoc already removed it (or the session is dead),
		// and a same-note reopen (openDoc B) may have re-added its OWN marker in
		// between — deleting here would make enrollIfLive drop B's live note.
		return null;
	}
	let awareness = s.awareness.get(noteId);
	if (!awareness) {
		awareness = new Awareness(ytext.doc!);
		s.awareness.set(noteId, awareness);
	}
	crdtMark(noteId, "open:resolved");
	return { ytext, awareness, doc: ytext.doc! };
}

/** What this browser has seen of a note's text, or null if it never held it. An
 *  open note answers at once; another is read from disk, or with `openOnly` not
 *  at all (undefined). */
export function localStateVector(
	noteId: string,
	openOnly = false,
): string | null | undefined | Promise<string | null> {
	const live = session?.manager.liveDoc(noteId);
	if (live) {
		return toB64(Y.encodeStateVector(live));
	}
	if (openOnly) {
		return undefined;
	}
	if (!knownCrdtDbs().includes(CRDT_IDB_PREFIX + noteId)) {
		return null;
	}
	const manager = session?.manager;
	return manager
		? manager.readStored(noteId, (doc) => toB64(Y.encodeStateVector(doc)))
		: Promise.reject(new Error("no CRDT session"));
}

export function closeDoc(noteId: string): void {
	bumpEpoch(noteId);
	if (!session) {
		return;
	}
	session.openNoteIds.delete(noteId);
	session.enrollment.reset(noteId); // next open re-runs the STEP1 handshake
	// A reopen is a user-driven retry — give it a fresh attempt budget, or a note
	// that tripped the breaker would stay deaf for the rest of the session.
	rehandshakeAttempts.delete(noteId);
	const a = session.awareness.get(noteId);
	if (a) {
		a.destroy();
		session.awareness.delete(noteId);
	}
	session.manager.closeDoc(noteId);
}

export function enroll(noteId: string): void {
	session?.enrollment.enroll(noteId);
}

/** Enroll only when the doc is actually live on this client (open in an
 *  editor, or an entry already exists). `crdt_doc_ready` fan-in goes through
 *  here: background notes must NOT materialize Y.Docs — non-open notes are
 *  read via REST, and an open re-handshakes on its own. Keeps client memory
 *  independent of vault size. */
export function enrollIfLive(noteId: string): void {
	if (!session) {
		return;
	}
	if (!(session.openNoteIds.has(noteId) || session.manager.hasDoc(noteId))) {
		return;
	}
	session.enrollment.enroll(noteId);
}

/** `crdt_room_closed`: the server no longer sends this client the note's
 *  changes. The doc stays open and usable; see `CrdtEnrollment.roomClosed`. */
export function handleRoomClosed(noteId: string): void {
	if (!session?.manager.hasDoc(noteId)) {
		return; // closed since: a reopen handshakes on its own
	}
	session.enrollment.roomClosed(noteId);
}

/** Recover from a failed/unacknowledged crdt_msg push by re-running the STEP1
 *  handshake after a delay. The Yjs sync protocol makes this loss-proof: the
 *  server answers STEP2 with exactly the diff it is missing, so a dropped
 *  update is re-derived rather than re-sent (no duplication, no queue).
 *  Deduped per note_id — bursts of error replies collapse into one handshake.
 *  `docId` IS the note_id on the wire now (no vault-prefix stripping needed). */
export function scheduleRehandshake(docId: string, delayMs: number): void {
	if (rehandshakeTimers.has(docId)) {
		return;
	}
	const attempts = rehandshakeAttempts.get(docId) ?? 0;
	if (attempts >= REHANDSHAKE_MAX_ATTEMPTS) {
		// Circuit open: stop the automatic retry storm. Three things re-arm it, so
		// an open breaker is an escapable state rather than a stuck one: a
		// successful crdt_msg ack (clearRehandshakeBackoff), a reconnect/refocus
		// resync (resyncOpenDocs), or a user reopen (closeDoc). All three are
		// naturally rate-limited — a user action, or the 3s resync throttle — which
		// is what keeps re-arming from becoming its own storm. Inbound frames
		// deliberately do NOT re-arm; see handleFrame. Note this does not silence
		// the note: inbound frames still apply while the breaker is open. Loud so a
		// stuck note stays diagnosable.
		rlog().warn(
			"crdt",
			`re-handshake giving up note=${docId} after ${attempts} attempts — awaiting ack/reconnect/reopen`,
		);
		return;
	}
	// Exponential backoff on the caller's base delay, capped. The first failure
	// uses the base delay; each consecutive failure doubles it.
	const backoff = Math.min(delayMs * 2 ** attempts, REHANDSHAKE_MAX_DELAY_MS);
	rehandshakeAttempts.set(docId, attempts + 1);
	rlog().info(
		"crdt",
		`re-handshake scheduled note=${docId} delayMs=${backoff} attempt=${attempts + 1}`,
	);
	rehandshakeTimers.set(
		docId,
		setTimeout(() => {
			rehandshakeTimers.delete(docId);
			if (!session?.manager.hasDoc(docId)) {
				return; // closed since — reopen re-handshakes on its own
			}
			session.enrollment.reset(docId);
			session.enrollment.enroll(docId);
		}, backoff),
	);
}

/** Clear a note's re-handshake backoff + circuit-breaker. Called on a
 *  successful crdt_msg ack (the channel is proven healthy for this note) so the
 *  NEXT genuine failure starts from the base delay with a fresh attempt budget.
 *  Normal editing keeps the backoff clear; only a persistently-failing note
 *  accumulates attempts toward the cap. */
export function clearRehandshakeBackoff(docId: string): void {
	rehandshakeAttempts.delete(docId);
}

export async function handleFrame(noteId: string, b64: string, gen?: number): Promise<void> {
	if (!session) {
		return;
	}
	if (!session.manager.hasDoc(noteId)) {
		return; // not active — drop; STEP1 re-syncs on reopen
	}
	// NOTE: deliberately does NOT clear rehandshakeAttempts. An inbound frame
	// looks like proof the room is healthy, but the failure this breaker exists
	// for is push-side: scheduleRehandshake is fed by crdt_msg REJECTIONS, and
	// `rate_limited` is one of them (see channel.ts). Rate-limited pushes while
	// other devices keep editing means frames keep arriving — so clearing here
	// would reset the budget on every frame and re-handshake without bound,
	// restoring the exact storm this breaker bounds, under exactly the
	// rate-limit starvation that has bitten this codebase before.
	// A tripped breaker is NOT a deaf note: this path is independent of it, so
	// live edits keep applying. Only the re-handshake retry stops, and reconnect,
	// tab refocus (both -> resyncOpenDocs) and reopen (closeDoc) all re-arm it.
	await session.channel.handleFrame(noteId, b64, gen ?? 0);
}

/** Fires once a note's doc was replaced by an empty doc of a new generation:
 *  an editor bound to the old doc must re-open it. */
export function subscribeToDocReset(cb: (noteId: string) => void): () => void {
	resetListeners.add(cb);
	return () => resetListeners.delete(cb);
}

/** `lineage_stale` from the server, a `room_unavailable` naming a gen, or a
 *  pushed frame of another generation. */
export function handleLineageStale(noteId: string, gen: number): void {
	if (!session || recovering.has(noteId)) {
		return;
	}
	const run = recoverLineage(noteId, gen).finally(() => recovering.delete(noteId));
	recovering.set(noteId, run);
	run.catch((err) =>
		rlog().error("crdt", `lineage recovery failed note=${noteId}: ${String(err)}`),
	);
}

/** Test seam: the in-flight recovery for a note, if any. */
export function __lineageRecovery(noteId: string): Promise<void> | undefined {
	return recovering.get(noteId);
}
