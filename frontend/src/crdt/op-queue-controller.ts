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
import { within } from "../lib/within";
import { rlog } from "../observability/remote-log";
import { opPath } from "./held-ops";
import { STORE_WAIT_MS } from "./local-store";
import {
	type CrdtOpChannel,
	type CrdtSendHooks,
	makeCrdtOpSend,
	type ServerRow,
	STALE_OP,
	UNSURE_OP,
} from "./op-dispatch";
import {
	type CrdtOp,
	CrdtOpQueue,
	type CrdtOpQueueOptions,
	type DropReason,
	isUnsent,
	MAX_ATTEMPTS,
	madeHere,
} from "./op-queue";
import type { Persister } from "./op-queue-persist";

/** The one join refusal that cannot end. */
const ACCOUNT_GONE = "account_deleted";

interface Deferred<T> {
	resolve: (v: T) => void;
	reject: (e: unknown) => void;
}

function opEvent(op: Pick<CrdtOp, "kind">): string {
	return op.kind === "create" ? "crdt_create" : "crdt_delete";
}

/** How often (ms) to drive queued retries while joined. Matches the plugin. */
export const TICK_MS = 5000;

/** A create is one of: a new note, or a rename / move of the note at `from`. */
export interface CreateKind {
	genesis?: true;
	from?: string;
}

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
	onDropSurfaced: (op: CrdtOp, reason: DropReason | "terminal" | "stale" | "unsure") => void;
	/** A dropped op that no caller waits for (restored after a reload). */
	onUnclaimedDrop?: (op: CrdtOp) => void;
	/** `user:vault`. Every op is stamped with it and sent nowhere else. */
	scope?: string;
	/** An op that waited was already handled by another tab: not sent. */
	onHandledElsewhere?: (op: CrdtOp) => void;
	/** An op reached the server. */
	onDelivered?: (op: CrdtOp, claimed: boolean) => void;
	/** Another note took a new note's path: the next one to try. Without this the
	 *  caller gets the other note's id. */
	nextPath?: (path: string, docId: string) => string;
	/** A new note or a delete keeps failing and keeps being retried. */
	onStuck?: (op: CrdtOp) => void;
	/** The server will not take a new note or its text. It stays queued. */
	onRefused?: (op: CrdtOp, reason: string) => void;
	serverRow?: (docId: string) => Promise<ServerRow | null>;
	isBlank?: (docId: string) => Promise<boolean>;
	/** Not a promise if the note is open, so later edits cannot get in. With
	 *  `openOnly`, undefined for a note that is not. */
	stateVector?: (
		docId: string,
		openOnly?: boolean,
	) => string | null | undefined | Promise<string | null>;
	/** A pass over the queue ended. */
	onFlushed?: () => void;
	/** The pending ops may be others than before. */
	onChange?: () => void;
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
	private readonly scope: string | undefined;
	private readonly stateVector: CrdtOpQueueControllerDeps["stateVector"];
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
		this.scope = deps.scope;
		this.stateVector = deps.stateVector;
		this.mintId = deps.mintId;
		this.now = deps.now ?? (() => Date.now());
		this.tickMs = deps.tickMs ?? TICK_MS;

		const hooks: CrdtSendHooks = {
			// Asked right before every send.
			channel: () => (deps.persister.ended() ? null : deps.channel()),
			serverRow: deps.serverRow,
			isBlank: deps.isBlank,
			stateVector: async (docId) => (await deps.stateVector?.(docId)) ?? null,
			onNameTaken: (op) => this.retryAtNextPath(op),
			onRefused: deps.onRefused,
			onCreated: (localId, serverId) => {
				if (serverId !== localId) {
					deps.remapId(localId, serverId);
				}
				this.delivered(serverId);
			},
			onDeleted: (docId) => this.delivered({ doc_id: docId }),
			onTextSent: (docId) => this.delivered(docId),
			onTerminal: (op, reason) => {
				if (!this.isCurrent(op)) {
					return; // a newer op took over, and its caller is the one waiting
				}
				op.again = undefined; // refused for good, whatever was typed since
				const claimed = this.settleReject(op.docId, new CrdtOpError(reason, opEvent(op)));
				const kept = { [STALE_OP]: "stale", [UNSURE_OP]: "unsure" } as const;
				const why = reason === STALE_OP || reason === UNSURE_OP ? kept[reason] : "terminal";
				deps.onDropSurfaced(op, why);
				if (!claimed && why === "terminal") {
					deps.onUnclaimedDrop?.(op);
				}
				this.queueText(op);
			},
			onLimit: (op, reason) => deps.onLimitSurfaced(op, reason),
		};

		const send = makeCrdtOpSend(hooks);
		this.queue = new CrdtOpQueue({
			send: async (op) => {
				// The tab that sent it first may have renamed or deleted the note since.
				if (this.endIfWiped()) {
					return "held";
				}
				// An edit is sent in any case: it may have grown here since another tab
				// sent it, and the server takes the same text twice as once.
				const where = op.held && !op.edit ? await this.persister.find(op.id) : "saved";
				if (where === "missing") {
					await this.saveAgain();
				}
				if (where === "done") {
					// It may have left the next step, e.g. the note's text, and be gone.
					const next = await this.persister.adopt(op.docId);
					if (this.isCurrent(op)) {
						this.settleResolve(op.docId, op.kind === "delete" ? { doc_id: op.docId } : op.docId);
						deps.onHandledElsewhere?.(op);
						if (next) {
							const fresh = { enqueuedAt: this.now(), attempts: 0, held: true };
							this.queue.follow({ ...next, ...fresh, scope: this.scope });
							this.kickAfterFlush();
						}
					}
					return "ok"; // remove from the queue
				}
				this.sending = op;
				return send(op);
			},
			now: this.now,
			options: deps.queueOptions,
			onStuck: deps.onStuck,
			onFlushed: deps.onFlushed,
			onChange: deps.onChange,
			onRest: (op) => this.settleSaved(op),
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
		// Before the load, so ops are also retried while the store does not answer.
		this.tickTimer = setInterval(() => this.kickTick(), this.tickMs);
		const saved = await this.persister.load();
		this.queue.load(saved.map((op) => ({ ...op, scope: this.scope })));
		// Also writes the ops made while the load was running.
		this.queue.setPersist((ops) => this.persister.save(ops));
		// A refusal that landed while the load was in flight cleared an empty
		// queue; apply it to what the load just restored, now that persist is wired.
		if (this.refusedReason !== null) {
			this.refuse(this.refusedReason);
		}
		this.kickTick(); // the join may have come first
	}

	/** The browser lost the saved ops while this tab still has them. */
	private saveAgain(): Promise<void> {
		return within(
			this.persister.save(this.queue.all()),
			STORE_WAIT_MS,
			() => new Error("slow"),
		).catch(
			() => undefined, // it is sent all the same
		);
	}

	/** After a sign-out or account change in any tab, what was queued before is
	 *  neither sent nor saved. */
	private endIfWiped(): boolean {
		if (!this.persister.ended()) {
			return false;
		}
		this.queue.forget();
		for (const [docId, d] of this.deferreds) {
			d.reject(new CrdtOpError("signed_out", `crdt_op:${docId}`));
		}
		this.deferreds.clear();
		return true;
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
	 * Kept, as the refusal can end (new terms accepted, account no longer
	 * suspended): text, which nothing rolls back, and whatever is about a note only
	 * this browser has (#3227). Its callers are told it is saved, so they undo
	 * nothing. Not if the account is gone.
	 */
	refuse(reason: string): void {
		this.refusedReason = reason;
		this.queue.dropAll("refused", (op) => (reason === ACCOUNT_GONE ? null : this.keptOf(op)));
		for (const op of this.queue.all()) {
			this.settleSaved(op);
		}
	}

	/** What stays of `op` when the account is refused. */
	private keptOf(op: CrdtOp): CrdtOp | null {
		return isUnsent(op) ? op : this.textOwedBy(op);
	}

	/** It stays queued with nothing more to wait for now: free the caller. */
	private settleSaved(op: CrdtOp): void {
		this.settleReject(op.docId, new CrdtOpError(OP_SAVED, opEvent(op)));
	}

	/** What is left of `op` without the change its caller rolled back. */
	private textOwedBy(op: CrdtOp): CrdtOp | null {
		if (op.kind === "text") {
			return op;
		}
		if (!(op.owesText || op.textFirst)) {
			return null;
		}
		const path = op.from?.[0] ?? opPath(op) ?? "";
		return this.textOp(op.docId, path, op);
	}

	private textOp(
		docId: string,
		path: string,
		{ edit, base }: Pick<CrdtOp, "edit" | "base">,
	): CrdtOp {
		return {
			id: this.mintId(),
			kind: "text",
			edit,
			base,
			docId,
			payload: { path },
			scope: this.scope,
			enqueuedAt: this.now(),
			attempts: 0,
		};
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
		this.queue.stop();
		for (const [docId, d] of this.deferreds) {
			d.reject(new CrdtOpError(OP_SAVED, `crdt_op:${docId}`));
		}
		this.deferreds.clear();
	}

	/** Enqueue a create, or a rename / move of a note that exists; resolves with
	 *  the authoritative server id. */
	enqueueCreate(docId: string, path: string, what: CreateKind = {}): Promise<string> {
		const spec = {
			genesis: what.genesis,
			from: what.from === undefined ? undefined : [what.from],
		};
		return this.enqueue({ kind: "create", docId, payload: { path }, ...spec }, (v) => {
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
		const spec = { kind: "delete" as const, docId, payload, seen: row?.updated_at };
		return this.enqueue({ ...spec, ...this.whatUserHas(docId) }, (v) => {
			if (typeof v !== "object" || v === null || !("doc_id" in v) || typeof v.doc_id !== "string") {
				throw new CrdtOpError("bad_ack", `crdt_op:${docId}`);
			}
			return { doc_id: v.doc_id };
		});
	}

	/** The state vector for a delete being made now. A note that is not open is
	 *  read from disk, and the op gets it a moment later. While connected that is
	 *  left out, as the op needs it only if it ends up waiting, and reads it then.
	 *  Not for a note made here that the server has not confirmed: the date of
	 *  that one is ours, so its text is all there is to go by later. */
	private whatUserHas(docId: string): Pick<CrdtOp, "baseSv"> {
		const unanswered = this.queue.all().some((o) => o.docId === docId && madeHere(o));
		const sv = this.stateVector?.(docId, this.queue.isJoined() && !unanswered);
		if (!(sv instanceof Promise)) {
			return { baseSv: sv };
		}
		sv.then(
			(baseSv) => {
				const op = this.queue.all().find((o) => o.docId === docId && o.kind === "delete");
				if (op && op.baseSv === undefined) {
					op.baseSv = baseSv;
					this.queue.touch();
				}
			},
			() => {
				// unreadable now: it is read again when the op is sent
			},
		);
		return {};
	}

	/** Note down that the server may lack an edit to a note, so it is sent also if
	 *  the note is never opened again. Nothing waits for it. The op made for this,
	 *  or undefined if what is queued already covers it. `typedNow` is false if a
	 *  timer or an answer asks: after a sign-out in another tab only a key press
	 *  counts as going on here. */
	oweText(
		docId: string,
		what: () => { path: string; base: string },
		{ delayMs = 0, typedNow = true, unanswered = false } = {},
	): CrdtOp | undefined {
		if (this.refusedReason === ACCOUNT_GONE) {
			return undefined;
		}
		if (this.endIfWiped()) {
			if (!typedNow) {
				return undefined;
			}
			this.persister.renew();
		}
		const queued = this.queue.get(docId);
		if (queued?.kind === "text") {
			// Text is read when it is sent, so one op covers all typed until then. One
			// on its way may have been read already. It is not replaced: a new op would
			// know nothing of its failures, nor of the edits it was made for.
			if (!unanswered && this.queue.isFlushing() && this.sending === queued) {
				queued.again = true;
			}
			return undefined;
		}
		if (
			queued?.textFirst &&
			queued.owesText &&
			this.queue.isFlushing() &&
			this.sending === queued
		) {
			queued.again = true;
		}
		if (queued && (queued.kind === "delete" || queued.genesis || queued.owesText)) {
			return undefined;
		}
		const { path, base } = what();
		const op = this.textOp(docId, path, { edit: true, base });
		this.queue.owe(op, delayMs);
		if (delayMs === 0) {
			this.kickTick();
		}
		return op;
	}

	/** Try all of it now, once: the user is waiting for it. */
	sendNow(): void {
		this.queue.hurry();
		this.kickTick();
	}

	/** The server is answering, only slowly: leave it more time. */
	postpone(op: CrdtOp, delayMs: number): void {
		this.queue.postpone(op, delayMs);
	}

	/** The server has the edit after all. */
	withdraw(op: CrdtOp): void {
		this.queue.withdraw(op);
	}

	/** A pass over the queue is running. */
	isSending(): boolean {
		return this.queue.isFlushing();
	}

	// `parse` is what makes the deferred map monomorphic: it holds
	// Deferred<unknown>, and each caller says how to turn an ack into its own T.
	// A malformed ack rejects the op instead of resolving it with a wrong shape.
	private enqueue<T>(
		spec: Pick<CrdtOp, "kind" | "docId" | "payload" | "genesis" | "from" | "seen" | "baseSv">,
		parse: (v: unknown) => T,
	): Promise<T> {
		const wiped = this.endIfWiped();
		if (this.refusedReason !== null) {
			// A note only this browser has can still be renamed or deleted.
			const queued = this.queue.get(spec.docId);
			if (!(queued && isUnsent(queued))) {
				return Promise.reject(new CrdtOpError(this.refusedReason, opEvent(spec)));
			}
		}
		if (wiped) {
			this.persister.renew();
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
			scope: this.scope,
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
			if (this.refusedReason !== null) {
				this.settleSaved(op);
				return;
			}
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
			const claimed = this.settleResolve(op.docId, value);
			this.onDelivered?.(op, claimed);
			this.queueText(op);
		}
	}

	/** The note exists; the text typed before that is a delivery of its own, saved
	 *  like any other, so a page closed right now still sends it later. */
	private queueText({ docId, payload, genesis, owesText, edit, base }: CrdtOp): void {
		if (!(genesis || owesText)) {
			return;
		}
		this.queue.follow(this.textOp(docId, opPath({ payload }) ?? "", { edit, base }));
		this.kickAfterFlush();
	}

	/** Called from inside a flush, where a kick is ignored. */
	private kickAfterFlush(): void {
		setTimeout(() => this.kickTick(), 0);
	}

	/** Another note has a new note's path. Ours was not made and its text is under
	 *  our id, so queue it again at another path; its caller keeps waiting. */
	private retryAtNextPath(op: CrdtOp): boolean {
		const path = opPath(op);
		if (path === null || !this.nextPath || op.attempts >= MAX_ATTEMPTS) {
			return false;
		}
		if (this.isCurrent(op)) {
			rlog().info("crdt", `path taken note=${op.docId}: trying the next name`);
			this.queue.enqueue({
				...op,
				id: this.mintId(),
				payload: { path: this.nextPath(path, op.docId) },
				attempts: op.attempts + 1,
			});
			this.kickAfterFlush();
		}
		return true;
	}

	/** False when no caller waits for `docId`. */
	private settleResolve(docId: string, value: unknown): boolean {
		const d = this.deferreds.get(docId);
		this.deferreds.delete(docId);
		d?.resolve(value);
		return d !== undefined;
	}

	/** False when no caller waits for `docId`. */
	private settleReject(docId: string, err: unknown): boolean {
		const d = this.deferreds.get(docId);
		this.deferreds.delete(docId);
		d?.reject(err);
		return d !== undefined;
	}
}
