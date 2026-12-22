/**
 * Owns the durable CrdtOpQueue for one live connection and bridges it to the
 * callers (issue #1030). `enqueueCreate` / `enqueueDelete` return a promise that
 * settles on the op's FINAL outcome — resolve on server ack (the authoritative
 * id for create), reject on terminal drop (ttl / overflow / max-attempts /
 * terminal server reason). So the TanStack mutations keep their optimistic /
 * rollback shape: the promise just stays pending while offline (the op is HELD)
 * and completes on reconnect instead of rejecting. After a reload an op has no
 * caller; `onDelivered` and `onUnclaimedDrop` do what the caller would have.
 *
 * The queue + dispatch + persister are all deterministic/injected, so this
 * controller is unit-testable without a real socket or IndexedDB.
 */

import { CrdtOpError } from "../api/crdt-ops";
import { rlog } from "../observability/remote-log";
import { opPath } from "./held-ops";
import {
	type CrdtOpChannel,
	type CrdtSendHooks,
	type LateDeleteVerdict,
	makeCrdtOpSend,
	STALE_DELETE,
} from "./op-dispatch";
import { type CrdtOp, CrdtOpQueue, type CrdtOpQueueOptions, type DropReason } from "./op-queue";
import type { Persister } from "./op-queue-persist";

interface Deferred<T> {
	resolve: (v: T) => void;
	reject: (e: unknown) => void;
}

function opEvent(op: Pick<CrdtOp, "kind">): string {
	return op.kind === "create" ? "crdt_create" : "crdt_delete";
}

/** How often (ms) to drive queued retries while joined. Matches the plugin. */
export const TICK_MS = 5000;

/** The connection went away with the op still queued. It is saved, and is sent
 *  when this vault is next connected: not a failure to report or undo. */
export const OP_SAVED = "op_saved";

export interface CrdtOpQueueControllerDeps {
	/** The joined channel adapter, or null when no socket is up. */
	channel: () => CrdtOpChannel | null;
	/** Remap the cache id when a create ADOPTS a different live note (serverId
	 *  differs from the minted localId). */
	remapId: (localId: string, serverId: string) => void;
	/** An op dropped without delivery — surface it (log + reconcile cache). */
	onDropSurfaced: (op: CrdtOp, reason: DropReason | "terminal" | "stale") => void;
	/** A dropped op that no caller waits for (restored after a reload). */
	onUnclaimedDrop?: (op: CrdtOp) => void;
	/** A restored op was already handled by another tab, so it was not sent. */
	onHandledElsewhere?: (op: CrdtOp) => void;
	/** An op reached the server. */
	onDelivered?: (op: CrdtOp) => void;
	/** Another note took a new note's path: the next one to try. Without this the
	 *  caller gets the other note's id. */
	nextPath?: (path: string) => string;
	/** A new note or a delete keeps failing and keeps being retried. */
	onStuck?: (op: CrdtOp) => void;
	lateDelete?: (op: CrdtOp) => Promise<LateDeleteVerdict>;
	/** A transient plan-limit block — surface once (upgrade toast). */
	onLimitSurfaced: (op: CrdtOp, reason: string) => void;
	persister: Persister;
	mintId: () => string;
	now?: () => number;
	tickMs?: number;
	queueOptions?: Partial<CrdtOpQueueOptions>;
}

export class CrdtOpQueueController {
	private readonly queue: CrdtOpQueue;
	private readonly deferreds = new Map<string, Deferred<unknown>>();
	private readonly persister: Persister;
	private readonly onDelivered: CrdtOpQueueControllerDeps["onDelivered"];
	private readonly nextPath: CrdtOpQueueControllerDeps["nextPath"];
	/** Ids of ops that came from the saved queue. The tab that made one may still
	 *  be open, and may have sent, renamed or deleted that note since. */
	private readonly restored = new Set<string>();
	/** The op being sent, so its ack can be matched to it. */
	private sending: CrdtOp | null = null;
	private readonly mintId: () => string;
	private readonly now: () => number;
	private readonly tickMs: number;
	private tickTimer: ReturnType<typeof setInterval> | null = null;
	/** Set while the topic is permanently refused (#1430); cleared on a join. */
	private refusedReason: string | null = null;

	constructor(deps: CrdtOpQueueControllerDeps) {
		this.persister = deps.persister;
		this.onDelivered = deps.onDelivered;
		this.nextPath = deps.nextPath;
		this.mintId = deps.mintId;
		this.now = deps.now ?? (() => Date.now());
		this.tickMs = deps.tickMs ?? TICK_MS;

		const hooks: CrdtSendHooks = {
			channel: deps.channel,
			lateDelete: deps.lateDelete,
			onCreated: (localId, serverId) => {
				if (serverId !== localId && this.retryAtNextPath(serverId)) {
					return;
				}
				if (serverId !== localId) {
					deps.remapId(localId, serverId);
				}
				this.delivered(serverId);
			},
			onDeleted: (docId) => this.delivered({ doc_id: docId }),
			onTerminal: (op, reason) => {
				if (!this.isCurrent(op)) {
					return; // a newer op took over, and its caller is the one waiting
				}
				const claimed = this.settleReject(op.docId, new CrdtOpError(reason, opEvent(op)));
				deps.onDropSurfaced(op, reason === STALE_DELETE ? "stale" : "terminal");
				if (!claimed && reason !== STALE_DELETE) {
					deps.onUnclaimedDrop?.(op);
				}
			},
			onLimit: (op, reason) => deps.onLimitSurfaced(op, reason),
		};

		const send = makeCrdtOpSend(hooks);
		this.queue = new CrdtOpQueue({
			send: async (op) => {
				if (this.restored.has(op.id) && !(await this.persister.has(op.id))) {
					deps.onHandledElsewhere?.(op);
					return "ok"; // remove from the queue
				}
				this.sending = op;
				return send(op);
			},
			now: this.now,
			options: deps.queueOptions,
			onStuck: deps.onStuck,
			onDrop: (op, reason) => {
				// A refusal settles callers with the server's reason, not "refused".
				const settled = reason === "refused" ? (this.refusedReason ?? reason) : reason;
				const claimed = this.settleReject(op.docId, new CrdtOpError(settled, opEvent(op)));
				deps.onDropSurfaced(op, reason);
				if (!claimed) {
					deps.onUnclaimedDrop?.(op);
				}
			},
		});
	}

	/** Load persisted ops, wire persistence, and start the retry ticker. */
	async start(): Promise<void> {
		const saved = await this.persister.load();
		for (const op of saved) {
			this.restored.add(op.id);
		}
		this.queue.load(saved);
		this.queue.setPersist((ops) => this.persister.save(ops));
		// A refusal that landed while the load was in flight cleared an empty
		// queue; apply it to what the load just restored, now that persist is wired.
		if (this.refusedReason !== null) {
			this.refuse(this.refusedReason);
		}
		this.tickTimer = setInterval(() => this.kickTick(), this.tickMs);
	}

	/** Drive a flush, swallowing errors — retries resume on the next tick. */
	private kickTick(): void {
		this.queue.tick().catch(() => {
			// a flush error is transient; the next tick re-drives due ops
		});
	}

	/** CRDT topic (re)joined → flush held ops. */
	joined(): Promise<void> {
		this.clearRefusal();
		return this.queue.onJoined();
	}

	/** CRDT topic dropped → hold sends until the next join. */
	left(): void {
		this.queue.onLeft();
	}

	/**
	 * CRDT topic PERMANENTLY refused (onboarding_required / suspended /
	 * deleted, #1430): no join is coming, so holding ops would leave their
	 * callers pending forever behind an optimistic UI. Reject every held op with
	 * the refusal reason (the mutations roll back) and reject new ones at once
	 * until a join succeeds. The ops are discarded, not kept for later: their
	 * callers already rolled back, so a later delivery would be a ghost write.
	 */
	refuse(reason: string): void {
		this.refusedReason = reason;
		this.queue.dropAll("refused");
	}

	/** The join was accepted: hold ops again (the handshake may still be
	 *  running, so `joined()` can be a while off). */
	clearRefusal(): void {
		this.refusedReason = null;
	}

	/** The ops not delivered yet, oldest first. */
	pending(): CrdtOp[] {
		return this.queue.all();
	}

	/** Number of pending ops (for diagnostics / tests). */
	size(): number {
		return this.queue.size();
	}

	/**
	 * Stop the ticker and reject any still-pending caller promises — the
	 * connection is going away (teardown / vault switch); a held op belongs to the
	 * OLD context and its persisted copy will reload under the new controller.
	 */
	stop(): void {
		if (this.tickTimer !== null) {
			clearInterval(this.tickTimer);
			this.tickTimer = null;
		}
		this.queue.dispose();
		for (const [docId, d] of this.deferreds) {
			d.reject(new CrdtOpError(OP_SAVED, `crdt_op:${docId}`));
		}
		this.deferreds.clear();
	}

	/** Enqueue a create, or a rename / move of a note that exists; resolves with
	 *  the authoritative server id. `genesis`: this makes a new note. */
	enqueueCreate(docId: string, path: string, genesis = false): Promise<string> {
		return this.enqueue({ kind: "create", docId, payload: { path }, genesis }, (v) => {
			if (typeof v !== "string") {
				throw new CrdtOpError("bad_ack", `crdt_op:${docId}`);
			}
			return v;
		});
	}

	/** Enqueue a delete; resolves once the server acks. `row` is the note as the
	 *  user saw it: its path for messages, `updated_at` for the late check. */
	enqueueDelete(
		docId: string,
		row?: { path: string; updated_at: string },
	): Promise<{ doc_id: string }> {
		const payload = row ? { path: row.path } : {};
		return this.enqueue({ kind: "delete", docId, payload, seen: row?.updated_at }, (v) => {
			if (typeof v !== "object" || v === null || !("doc_id" in v) || typeof v.doc_id !== "string") {
				throw new CrdtOpError("bad_ack", `crdt_op:${docId}`);
			}
			return { doc_id: v.doc_id };
		});
	}

	// `parse` is what makes the deferred map monomorphic: it holds
	// Deferred<unknown>, and each caller says how to turn an ack into its own T.
	// A malformed ack rejects the op instead of resolving it with a wrong shape.
	private enqueue<T>(
		spec: Pick<CrdtOp, "kind" | "docId" | "payload" | "genesis" | "seen">,
		parse: (v: unknown) => T,
	): Promise<T> {
		if (this.refusedReason !== null) {
			return Promise.reject(new CrdtOpError(this.refusedReason, opEvent(spec)));
		}
		// A newer op for the same doc supersedes the queued one — settle the prior
		// caller so its promise doesn't hang (the note's fate is now the new op's).
		const prior = this.deferreds.get(spec.docId);
		if (prior) {
			this.deferreds.delete(spec.docId);
			prior.reject(new CrdtOpError("superseded", `crdt_op:${spec.docId}`));
		}
		const op: CrdtOp = {
			...spec,
			id: this.mintId(),
			enqueuedAt: this.now(),
			attempts: 0,
		};
		return new Promise<T>((resolve, reject) => {
			this.deferreds.set(spec.docId, {
				resolve: (v: unknown) => {
					try {
						resolve(parse(v));
					} catch (err) {
						reject(err);
					}
				},
				reject,
			});
			this.queue.enqueue(op);
			// Kick an immediate flush so an op issued while joined sends now rather
			// than waiting up to tickMs; a no-op when the topic isn't joined (held).
			this.kickTick();
		});
	}

	/** Whether `op` is still the one to deliver, not replaced while it was sent. */
	private isCurrent(op: CrdtOp): boolean {
		return this.queue.all().includes(op);
	}

	/** The op being sent was acked. If a newer op replaced it meanwhile, the
	 *  waiting caller is that one's, so leave it alone. */
	private delivered(value: unknown): void {
		const op = this.sending;
		if (op && this.isCurrent(op)) {
			this.settleResolve(op.docId, value);
			this.onDelivered?.(op);
		}
	}

	/** The server answered a new note's create with `serverId`, the note that
	 *  already has the path. Ours was not made and its text is under our id, so
	 *  queue it again at another path; its caller keeps waiting. */
	private retryAtNextPath(serverId: string): boolean {
		const op = this.sending;
		const path = op ? opPath(op) : null;
		if (!(op?.genesis && path !== null && this.nextPath)) {
			return false;
		}
		if (this.isCurrent(op)) {
			rlog().info("crdt", `path taken note=${op.docId} by=${serverId}: trying the next name`);
			this.queue.enqueue({
				...op,
				id: this.mintId(),
				payload: { path: this.nextPath(path) },
				attempts: 0,
			});
			// This runs inside a flush, where a kick is ignored.
			setTimeout(() => this.kickTick(), 0);
		}
		return true;
	}

	private settleResolve(docId: string, value: unknown): void {
		const d = this.deferreds.get(docId);
		if (d) {
			this.deferreds.delete(docId);
			d.resolve(value);
		}
	}

	/** False when no caller waits for `docId`. */
	private settleReject(docId: string, err: unknown): boolean {
		const d = this.deferreds.get(docId);
		this.deferreds.delete(docId);
		d?.reject(err);
		return d !== undefined;
	}
}
