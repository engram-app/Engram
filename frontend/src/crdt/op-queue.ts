/**
 * CRDT outbound op queue: a durable, bounded, hold-and-retry buffer for the web
 * SPA's terminal CRDT socket ops (create / delete). A faithful mirror of the
 * plugin's `crdt-op-queue.ts` (Engram-obsidian #251) — hold the constants and
 * semantics identical so the two interfaces give the same reliability guarantee
 * (issue #1030).
 *
 * Ops enqueued while the CRDT topic is not joined are HELD; nothing is sent
 * until `onJoined()` fires. Sends are retried with exponential backoff on
 * failure, coalesced per docId (one pending op per docId, newest supersedes),
 * bounded in count, and dropped once they age past a TTL. Only time the topic
 * was joined counts as age, and two kinds are never dropped (`mustDeliver`):
 * nothing else would ever make that change again (#3223).
 *
 * Pure logic: every side-effecting dep (send, clock, drop/ack notify) is
 * injected and retries are driven off the injected clock via `tick()`, so the
 * whole thing is deterministic under test — no real timers, no real socket.
 *
 * Live-edit `crdt_msg` updates are deliberately NOT queued here (they self-heal
 * via the Yjs sync protocol on reconnect) — matching the plugin. Only genesis
 * create + delete ride this queue.
 */

import { opPath } from "./held-ops";
import { EMPTY_SV } from "./seen-version";

/** No limit may drop `op`. A new note and its text exist only in this browser; a
 *  dropped delete brings the note back. Late ones are safe: they are checked
 *  against the server's current state first (`makeCrdtOpSend`). */
function mustDeliver(op: CrdtOp): boolean {
	return op.kind !== "create" || op.genesis === true || op.owesText === true;
}

/** `next` replaces `prev` for the same note. What `prev` still owed carries over.
 *  Null: `prev` stays, because it leads to `next` anyway. */
function supersede(prev: CrdtOp, next: CrdtOp): CrdtOp | null {
	if (next.kind === "text") {
		if (prev.kind === "create") {
			// What is owed is an edit only if nothing of a new note was owed before.
			if (!(prev.genesis || prev.owesText)) {
				prev.edit = next.edit;
				prev.base = next.base;
			}
			prev.owesText = true;
		}
		if (prev.kind !== "text") {
			return null;
		}
		return next.edit ? null : next;
	}
	// The server does not have the text of an existing note yet: that goes first.
	const textFirst = prev.kind === "text" || prev.textFirst;
	if (next.kind === "delete" && madeHere(prev) && next.baseSv === null) {
		// The server may have made the note without us hearing of it. It is empty:
		// this browser never had text for it.
		return { ...next, baseSv: EMPTY_SV, unsent: isUnsent(prev) };
	}
	if (prev.kind === "delete") {
		return next.kind === "delete" ? { ...next, unsent: prev.unsent } : next;
	}
	if (next.kind === "delete") {
		return { ...next, textFirst, base: prev.base, unsent: isUnsent(prev) };
	}
	if (prev.kind === "text") {
		return { ...next, owesText: true, textFirst, edit: prev.edit, base: prev.base };
	}
	// A rename of a note not created yet IS its create, at the new path. `prev`
	// may have reached the server without an answer, so its path is one the
	// server can have.
	const path = opPath(prev);
	return {
		...next,
		genesis: next.genesis || prev.genesis,
		owesText: next.owesText || prev.owesText,
		textFirst,
		edit: prev.edit,
		base: prev.base,
		from: [
			...new Set([
				...(prev.from ?? []),
				...(path === null ? [] : [path]),
				// An earlier version's op names no `from`; then this is where it was.
				...(next.from ?? []),
			]),
		],
	};
}

/** The note was made in this browser, and the server has not confirmed all of it. */
export function madeHere(op: CrdtOp): boolean {
	return op.genesis === true || (!op.edit && (op.kind === "text" || op.owesText === true));
}

/** The op is about a note the server has not confirmed at all: its create, or the
 *  delete that took the place of its create. */
export function isUnsent(op: CrdtOp): boolean {
	return op.genesis === true || op.unsent === true;
}

/** One outbound CRDT op. `attempts` counts failed send attempts so far. */
export interface CrdtOp {
	id: string;
	/** `text`: the note is on the server, some of its text is not confirmed yet. */
	kind: "create" | "delete" | "text";
	docId: string;
	payload: unknown;
	enqueuedAt: number;
	attempts: number;
	/** `user:vault` the op was made for. It is never sent anywhere else. */
	scope?: string;
	/** A create that makes a NEW note, not a rename or move of one. */
	genesis?: boolean;
	/** A rename or move of a note whose text is still owed. */
	owesText?: boolean;
	/** The text owed is an edit to a note the server had already, not a new note's.
	 *  A field and not a kind: an earlier version takes an unknown kind for a create. */
	edit?: boolean;
	/** Edit only: the text before its first unsent change (a base64 state vector). */
	base?: string;
	/** Text only: more was typed while it was being sent, so it is sent once more. */
	again?: boolean;
	/** A rename, move or delete that must not overtake the text still owed. */
	textFirst?: boolean;
	/** Rename or move: the paths the note can have if nobody else moved it. */
	from?: string[];
	/** Delete only: the note's `updated_at` in the user's list. */
	seen?: string;
	/** Delete only: the note's text as this browser had it when the user deleted
	 *  it (a base64 state vector). Null: it never had the text. */
	baseSv?: string | null;
	/** Delete only: it replaced the create of a note the server never confirmed. */
	unsent?: boolean;
	/** The op waited: for a connection, for a reload, or for long. */
	held?: boolean;
}

/** Why an op was dropped without being acked. */
export type DropReason = "ttl" | "overflow" | "max-attempts" | "refused";

/** Result of an outbound send attempt. */
export type SendResult =
	| "ok"
	| "error"
	| "timeout"
	/** This browser could not read what it has to send. */
	| "unread"
	/** Not for this connection: keep it, untouched. */
	| "held"
	/** A plan limit: no new note can be made until something changes. */
	| "limit"
	/** The server will not take this op as it is. */
	| "refused";

/** Max distinct pending docId ops. Bounds memory across long offline spells;
 *  overflow drops the oldest op that may be dropped (not a `mustDeliver` one). */
export const MAX_QUEUE = 500;

/** A rename or move that could not be delivered in this much CONNECTED time is
 *  dropped: its caller rolls back, and the note keeps its old path. Time without
 *  a connection does not count (`onJoined`). */
export const OP_TTL_MS = 5 * 60 * 1000;

/** Give up (drop + notify) after this many failed send attempts. A
 *  `mustDeliver` op is reported once at this point and keeps retrying. */
export const MAX_ATTEMPTS = 8;

/** First retry delay; each subsequent retry doubles it up to MAX_BACKOFF_MS. */
export const BASE_BACKOFF_MS = 500;

/** Ceiling on retry backoff so a persistently-failing op still gets retried
 *  roughly twice a minute rather than backing off into hours. */
export const MAX_BACKOFF_MS = 30_000;

/** After `MAX_ATTEMPTS` failures in a row the whole queue pauses, then tries ONE
 *  op per pause, and the pause doubles up to this. A server that is down gets a
 *  handful of sends an hour from a client, however much it has queued. */
export const MAX_PAUSE_MS = 10 * 60 * 1000;

/** An op this old is checked like one that waited for a connection. */
export const LATE_AFTER_MS = 60_000;

/** Default persist debounce. Zero still makes one write out of a burst (all
 *  mutations of one task), and a page closed right after a click keeps the op. */
export const PERSIST_DELAY_MS = 0;

export interface CrdtOpQueueOptions {
	maxQueue: number;
	opTtlMs: number;
	maxAttempts: number;
	baseBackoffMs: number;
	maxBackoffMs: number;
}

export interface CrdtOpQueueDeps {
	send: (op: CrdtOp) => Promise<SendResult>;
	now: () => number;
	/** An op removed from the queue on a server `ok` (delivered). */
	onAck?: (op: CrdtOp) => void;
	/** An op dropped without delivery (ttl / overflow / max-attempts). */
	onDrop?: (op: CrdtOp, reason: DropReason) => void;
	/** A `mustDeliver` op used up `maxAttempts` and keeps retrying. */
	onStuck?: (op: CrdtOp) => void;
	/** A pass over the queue ended. */
	onFlushed?: () => void;
	/** The pending ops may be others than before. */
	onChange?: () => void;
	/** The op stays queued but is not retried before the next connection. */
	onRest?: (op: CrdtOp) => void;
	random?: () => number;
	options?: Partial<CrdtOpQueueOptions>;
	persistDelayMs?: number;
}

export const DEFAULT_OPTIONS: CrdtOpQueueOptions = {
	maxQueue: MAX_QUEUE,
	opTtlMs: OP_TTL_MS,
	maxAttempts: MAX_ATTEMPTS,
	baseBackoffMs: BASE_BACKOFF_MS,
	maxBackoffMs: MAX_BACKOFF_MS,
};

/** Internal record: the op plus the clock time at which it may next be sent. */
export interface Entry {
	op: CrdtOp;
	nextAttemptAt: number;
	/** Why it is not retried for now. */
	resting?: "limit" | "refused";
}

export class CrdtOpQueue {
	/** Keyed by docId → at most one pending op per doc (newest supersedes). */
	private readonly entries: Map<string, Entry> = new Map();
	private joined = false;
	/** Since when nothing can be delivered; null while joined. */
	private heldSince: number | null;
	/** Re-entrancy guard so overlapping flush/tick calls don't double-send. */
	private flushing = false;
	private stopped = false;
	/** Failed sends in a row, over all ops. */
	private failures = 0;
	private pausedUntil = 0;
	/** The user was told that ops are stuck; once until the queue is empty. */
	private stuckTold = false;

	private readonly send: (op: CrdtOp) => Promise<SendResult>;
	private readonly now: () => number;
	private readonly onAck?: (op: CrdtOp) => void;
	private readonly onDrop?: (op: CrdtOp, reason: DropReason) => void;
	private readonly onStuck?: (op: CrdtOp) => void;
	private readonly onRest?: (op: CrdtOp) => void;
	private readonly onFlushed?: () => void;
	private readonly onChange?: () => void;
	private readonly random: () => number;
	private readonly opts: CrdtOpQueueOptions;

	private persistFn: ((ops: CrdtOp[]) => Promise<void> | void) | null = null;
	private persistTimer: ReturnType<typeof setTimeout> | null = null;
	private readonly persistDelayMs: number;

	constructor(deps: CrdtOpQueueDeps) {
		this.send = deps.send;
		this.now = deps.now;
		this.onAck = deps.onAck;
		this.onDrop = deps.onDrop;
		this.onStuck = deps.onStuck;
		this.onRest = deps.onRest;
		this.onFlushed = deps.onFlushed;
		this.onChange = deps.onChange;
		this.random = deps.random ?? Math.random;
		this.heldSince = deps.now();
		this.opts = { ...DEFAULT_OPTIONS, ...deps.options };
		this.persistDelayMs = deps.persistDelayMs ?? PERSIST_DELAY_MS;
	}

	/** Number of distinct pending ops (docIds). */
	size(): number {
		return this.entries.size;
	}

	/** Flat snapshot of pending ops, for the persist blob. */
	all(): CrdtOp[] {
		return this.pending();
	}

	/** Register a callback to persist the flat pending op list. */
	setPersist(fn: (ops: CrdtOp[]) => Promise<void> | void): void {
		this.persistFn = fn;
		if (this.entries.size > 0) {
			this.schedulePersist();
		}
	}

	/**
	 * Restore persisted ops on startup, however old: the page was closed, so none
	 * of that time could have delivered them. Age, `attempts` and `nextAttemptAt`
	 * start over. At most `maxQueue` droppable ops come back (oldest dropped).
	 * An op the user made since the page opened is newer, and wins.
	 */
	load(ops: CrdtOp[]): void {
		const fresh = [...this.entries.values()];
		this.entries.clear();
		const now = this.now();
		for (const op of ops) {
			this.put({ ...op, enqueuedAt: now, attempts: 0, held: true, again: undefined });
		}
		for (const { op } of fresh) {
			this.put(op);
		}
		this.onChange?.();
	}

	/** Drop every pending op (onDrop with `reason`), or put in its place what
	 *  `keep` makes of it, and persist what is left. */
	dropAll(reason: DropReason, keep: (op: CrdtOp) => CrdtOp | null = () => null): void {
		const ops = this.pending();
		this.entries.clear();
		for (const op of ops) {
			const kept = keep(op);
			if (kept) {
				this.entries.set(kept.docId, { op: kept, nextAttemptAt: 0 });
			}
			if (kept !== op) {
				this.onDrop?.(op, reason);
			}
		}
		this.schedulePersist();
	}

	/** Forget every pending op: nobody is told, nothing is written. */
	forget(): void {
		this.entries.clear();
		this.onChange?.();
	}

	/** Send nothing more, also from a flush that is running, and write a pending
	 *  persist now. Call on teardown / vault switch. */
	stop(): void {
		this.stopped = true;
		this.onLeft();
		if (this.persistTimer !== null) {
			clearTimeout(this.persistTimer);
			this.persistNow();
		}
	}

	/**
	 * Add an op. Coalesced by docId: a newer op replaces any pending op for the
	 * same doc (delete supersedes create, latest wins). A brand-new docId beyond
	 * `maxQueue` evicts the oldest droppable op (onDrop "overflow"). Does not send
	 * until the channel is joined.
	 */
	enqueue(op: CrdtOp): void {
		this.put(op);
		this.pausedUntil = 0; // the user is here: try now, once
		this.schedulePersist();
	}

	/** Text not known to be on the server, to be sent in `delayMs`. Nobody pressed
	 *  anything for it, so it does not end a pause as `enqueue` does. */
	owe(op: CrdtOp, delayMs: number): void {
		this.put(op);
		const entry = this.entries.get(op.docId);
		if (entry?.op.id === op.id) {
			entry.nextAttemptAt = this.now() + delayMs;
		}
		this.schedulePersist();
	}

	/** Not before `delayMs` from now, if it is still the pending op. */
	postpone({ docId, id }: Pick<CrdtOp, "docId" | "id">, delayMs: number): void {
		const entry = this.entries.get(docId);
		if (entry?.op.id === id) {
			entry.nextAttemptAt = this.now() + delayMs;
		}
	}

	/** Everything is due now, also what was waiting after a failure. */
	hurry(): void {
		this.pausedUntil = 0;
		for (const entry of this.entries.values()) {
			entry.nextAttemptAt = 0;
		}
	}

	/** Take back an op that turned out not to be needed, if it is still the one. */
	withdraw({ docId, id }: Pick<CrdtOp, "docId" | "id">): void {
		if (this.entries.get(docId)?.op.id === id) {
			this.entries.delete(docId);
			this.schedulePersist();
		}
	}

	/** The pending op of a note. */
	get(docId: string): CrdtOp | undefined {
		return this.entries.get(docId)?.op;
	}

	/** `op` takes the place of the one just acked for its note. */
	follow(op: CrdtOp): void {
		this.entries.set(op.docId, { op, nextAttemptAt: 0 });
		this.schedulePersist();
	}

	private put(op: CrdtOp): void {
		const existing = this.entries.get(op.docId);
		if (existing) {
			// Supersede in place; Map keeps the original FIFO slot for this docId.
			const next = supersede(existing.op, op);
			if (next) {
				this.entries.set(op.docId, { op: next, nextAttemptAt: 0 });
			}
			return;
		}
		this.makeRoom();
		this.entries.set(op.docId, { op, nextAttemptAt: 0 });
	}

	/** Write the pending ops again: one was changed in place. */
	touch(): void {
		this.schedulePersist();
	}

	/** Ops go out now, rather than wait for a connection. */
	isJoined(): boolean {
		return this.joined;
	}

	/** A pass is running, so `onFlushed` is still to come. */
	isFlushing(): boolean {
		return this.flushing;
	}

	/** Channel joined: flush all held ops FIFO, retrying failures via backoff.
	 *  Time without a connection is credited back to each op's age. */
	async onJoined(): Promise<void> {
		if (this.stopped) {
			return;
		}
		this.joined = true;
		if (this.heldSince !== null) {
			const now = this.now();
			for (const entry of this.entries.values()) {
				entry.op.enqueuedAt += now - Math.max(this.heldSince, entry.op.enqueuedAt);
				entry.op.held = true;
				entry.nextAttemptAt = 0;
				entry.resting = undefined;
			}
			this.failures = 0;
			this.pausedUntil = 0;
			this.heldSince = null;
			this.schedulePersist();
		}
		await this.flush();
	}

	/** Channel dropped: hold further sends until the next join. */
	onLeft(): void {
		this.joined = false;
		this.heldSince ??= this.now();
	}

	/**
	 * Drive retries: send every op that is due (nextAttemptAt <= now) and not
	 * TTL-expired. Call after advancing the clock. No-op until joined.
	 */
	async tick(): Promise<void> {
		await this.flush();
	}

	/** At `maxQueue`: drop the oldest op that may be dropped, if there is one. */
	private makeRoom(): void {
		if (this.entries.size < this.opts.maxQueue) {
			return;
		}
		for (const [docId, { op }] of this.entries) {
			if (!mustDeliver(op)) {
				this.entries.delete(docId);
				this.onDrop?.(op, "overflow");
				this.schedulePersist();
				return;
			}
		}
	}

	/** Drop and notify if the op has aged past its TTL. Returns true if dropped. */
	private dropIfExpired(docId: string, entry: Entry): boolean {
		if (mustDeliver(entry.op) || this.now() - entry.op.enqueuedAt <= this.opts.opTtlMs) {
			return false;
		}
		this.entries.delete(docId);
		this.onDrop?.(entry.op, "ttl");
		this.schedulePersist();
		return true;
	}

	/** Flat snapshot of pending ops, for persistence. */
	private pending(): CrdtOp[] {
		return [...this.entries.values()].map((e) => e.op);
	}

	/** Debounced persist: coalesces rapid mutations into one write. */
	private schedulePersist(): void {
		this.onChange?.();
		if (!this.persistFn || this.persistTimer !== null) {
			return;
		}
		this.persistTimer = setTimeout(() => this.persistNow(), this.persistDelayMs);
	}

	private persistNow(): void {
		this.persistTimer = null;
		// Fire the (possibly async) persister; swallow its rejection: a failed
		// write just means the queue isn't durable across a reload this once.
		const written = this.persistFn?.(this.pending());
		if (written instanceof Promise) {
			written.catch(() => {
				// best-effort persistence; a failed write just skips durability once
			});
		}
	}

	private backoffFor(attempts: number): number {
		// attempts = number of failures so far (>=1): base, base*2, base*4, ...
		const delay = this.opts.baseBackoffMs * 2 ** (attempts - 1);
		return this.jittered(Math.min(delay, this.opts.maxBackoffMs));
	}

	/** Between half of `ms` and all of it, so clients that failed together do not
	 *  come back together. */
	private jittered(ms: number): number {
		return ms * (1 - this.random() / 2);
	}

	private async flush(): Promise<void> {
		if (!this.joined || this.flushing || this.now() < this.pausedUntil) {
			return;
		}
		this.flushing = true;
		try {
			// Snapshot keys so eviction/supersede during iteration is safe.
			for (const docId of this.sendOrder()) {
				if (!this.joined || this.now() < this.pausedUntil) {
					break; // dropped or paused mid-pass: the rest would only burn attempts
				}
				const entry = this.entries.get(docId);
				if (!entry) {
					continue;
				}
				if (this.dropIfExpired(docId, entry)) {
					continue;
				}
				if (entry.resting || entry.nextAttemptAt > this.now()) {
					continue;
				}
				await this.attempt(docId, entry);
			}
		} finally {
			this.flushing = false;
			this.onFlushed?.();
		}
	}

	/** FIFO. While the queue is pausing, the least tried op first, so one that can
	 *  never succeed does not keep the others from showing the server is back. */
	private sendOrder(): string[] {
		const entries = [...this.entries];
		if (this.failures >= this.opts.maxAttempts) {
			entries.sort(([, a], [, b]) => a.op.attempts - b.op.attempts);
		}
		return entries.map(([docId]) => docId);
	}

	private async attempt(docId: string, entry: Entry): Promise<void> {
		if (this.now() - entry.op.enqueuedAt > LATE_AFTER_MS) {
			entry.op.held = true;
		}
		const result = await this.send(entry.op);
		if (result === "ok") {
			this.failures = 0;
			if (entry.op.kind === "delete" || entry.op.genesis) {
				this.wake("limit"); // there is room, or the plan changed
			}
		}
		// The op may have been superseded/evicted while send was in flight; only
		// act on it if this exact entry is still the pending one.
		if (this.entries.get(docId) !== entry) {
			return;
		}
		if (result === "ok" && entry.op.again) {
			entry.op.again = undefined;
			entry.op.attempts = 0;
			entry.nextAttemptAt = 0;
		} else if (result === "ok") {
			this.entries.delete(docId);
			this.stuckTold &&= this.entries.size > 0;
			this.onAck?.(entry.op);
			this.schedulePersist();
		} else if (result === "limit" && mustDeliver(entry.op)) {
			this.rest(entry, "limit");
			for (const other of this.entries.values()) {
				if (other.op.genesis) {
					this.rest(other, "limit");
				}
			}
		} else if (result === "refused") {
			this.rest(entry, "refused");
		} else if (result !== "held" && !this.stopped) {
			this.failed(docId, entry, result === "unread");
		}
	}

	private rest(entry: Entry, why: "limit" | "refused"): void {
		if (!entry.resting) {
			entry.resting = why;
			this.onRest?.(entry.op);
		}
	}

	private wake(why: "limit" | "refused"): void {
		for (const entry of this.entries.values()) {
			if (entry.resting === why) {
				entry.resting = undefined;
			}
		}
	}

	private failed(docId: string, entry: Entry, unread: boolean): void {
		const { maxAttempts, maxBackoffMs } = this.opts;
		entry.op.attempts += 1;
		// One note's local store says nothing about the server, so the others go on.
		this.failures += unread ? 0 : 1;
		if (!unread && this.failures >= maxAttempts) {
			const pause = maxBackoffMs * 2 ** (this.failures - maxAttempts);
			this.pausedUntil = this.now() + this.jittered(Math.min(pause, MAX_PAUSE_MS));
		}
		if (mustDeliver(entry.op)) {
			if (!this.stuckTold && Math.max(entry.op.attempts, this.failures) >= maxAttempts) {
				this.stuckTold = true;
				this.onStuck?.(entry.op);
			}
		} else if (entry.op.attempts >= maxAttempts) {
			this.entries.delete(docId);
			this.onDrop?.(entry.op, "max-attempts");
			this.schedulePersist();
			return;
		}
		entry.nextAttemptAt = this.now() + this.backoffFor(entry.op.attempts);
	}
}
