/**
 * The `send` function for the durable CrdtOpQueue: dispatches a held CRDT op
 * (create / delete) over the current channel and maps the outcome to the
 * queue's tri-state result. Mirrors the plugin's `crdt-op-dispatch.ts` error
 * taxonomy exactly (issue #1030) so the two interfaces retry/drop identically.
 *
 * Pure aside from the injected `channel()` / hooks, so the taxonomy is
 * unit-testable without a real socket.
 *
 * Error taxonomy (backend reasons from crdt_channel.ex):
 *  - server ok                       → "ok"  (delivered; queue drops it)
 *  - RETRYABLE reject                → "error" / "timeout" (queue retries):
 *      rate_limited, busy (crdt_delete shed by the vault write gate),
 *      recently_deleted (delete-wins window), the synthetic
 *      `disconnected` (no socket), any unstructured failure; a timeout.
 *  - LIMIT reject                    → "error" (RETRYABLE) AND routed through
 *      onLimit so the user is TOLD once: notes_cap_reached is a transient plan
 *      cap that self-delivers once the user frees a note / upgrades.
 *  - TERMINAL reject                 → "ok" to REMOVE it (retrying cannot help)
 *      BUT routed through onTerminal so it is logged, never silently vanished:
 *      id_conflict, version_conflict, bad_doc_id, implausible_state_vector.
 *
 * A stuck rename or move is still bounded (MAX_ATTEMPTS, OP_TTL_MS). A new
 * note and a delete keep retrying, at most twice a minute (`mustDeliver`).
 */

import { CrdtOpError } from "../api/crdt-ops";
import { msg } from "../i18n/msg";
import type { MsgKey } from "../i18n/ui-text";
import { opPath } from "./held-ops";
import { LocalStoreError } from "./local-store";
import type { CrdtOp, SendResult } from "./op-queue";
import { EMPTY_SV, refusalOf } from "./seen-version";

/** Replies to a note's text that sending the same bytes again cannot change. */
const TEXT_REFUSALS: ReadonlySet<string> = new Set([
	"frame_too_large",
	"note_too_large",
	"lineage_stale",
	"implausible_state_vector",
]);

/** What to do with an op that waited, given the server's current row. One rule:
 *  it applies only if the server still has what the user acted on. */
async function judgeLate(
	op: CrdtOp,
	row: ServerRow | null,
	hooks: CrdtSendHooks,
): Promise<{ do: "send"; baseSv?: string } | { do: "done" } | { do: "stale"; reason?: string }> {
	if (op.kind === "delete") {
		if (!row) {
			return { do: "done" };
		}
		op.payload = { path: opPath(op) ?? row.path };
		// The server can tell best: it refuses if it holds an edit not in `baseSv`.
		// That is what the user had when deleting, not what has synced in since.
		const baseSv = op.baseSv === undefined ? await hooks.stateVector?.(op.docId) : op.baseSv;
		if (!baseSv && op.seen !== undefined && row.updated_at !== op.seen) {
			return { do: "stale" };
		}
		if (!baseSv && op.seen === undefined && !(await hooks.isBlank?.(op.docId))) {
			// Saved by an earlier version: nothing says what the user saw. The server
			// only checks the note's document, and there are notes whose text is in the
			// row alone.
			return { do: "stale", reason: UNSURE_OP };
		}
		// No text here to go by. Without a base the server deletes whatever it has;
		// with an empty one it refuses unless the note is empty, and its refusal
		// has what `deleteLate` needs to compare.
		return { do: "send", baseSv: baseSv ?? EMPTY_SV };
	}
	if (!row) {
		// Saved by a version that marked neither new notes nor old paths.
		op.genesis ||= op.from === undefined;
		return { do: op.genesis ? "send" : "stale" };
	}
	if (row.path === opPath(op) || (op.genesis && !op.from)) {
		return { do: "done" }; // it got there, and only the answer was lost
	}
	return { do: op.from?.includes(row.path) ? "send" : "stale" };
}

/** Server reasons where a retry cannot succeed. Remove the op (surfaced). */
export const TERMINAL_REASONS: ReadonlySet<string> = new Set([
	"id_conflict",
	"version_conflict",
	"bad_doc_id",
	"implausible_state_vector",
]);

/** What to tell the user when a new note is refused for `reason`, one of
 *  `LIMIT_REASONS`. */
export function limitMessage(reason: string): MsgKey {
	return reason === "folders_cap_reached"
		? msg("This vault is at its folder limit")
		: msg("You've hit your note limit — upgrade to add more.");
}

/** Server reasons that are TRANSIENT plan limits: the user can clear them (free
 *  a note, upgrade). A new note waits for that and is tried again on the next
 *  connection or after a delete; the user is told. */
export const LIMIT_REASONS: ReadonlySet<string> = new Set([
	"notes_cap_reached",
	"folders_cap_reached",
]);

/** The acked socket calls the queue dispatches over. `docId → serverId`
 *  for create (the authoritative id, DIFFERENT on adopt); delete just acks. */
export interface CrdtOpChannel {
	/** `user:vault` this connection belongs to. */
	scope?: string;
	/** `isNew`: only make the note. One that exists stays where it is, and one that
	 *  was deleted stays deleted (`recently_deleted`). */
	crdtCreate(docId: string, path: string, isNew?: boolean): Promise<string>;
	/** `baseSv`: refuse (`stale_base`) if the note holds edits outside it. */
	crdtDelete(docId: string, baseSv?: string): Promise<{ doc_id: string }>;
	/** Send what this browser has of the note's text; resolves once the server
	 *  has stored it. Too much for one message: what was added since `base`. */
	sendText?(docId: string, base?: string): Promise<void>;
}

/** The server's current row of a note. */
export interface ServerRow {
	path: string;
	updated_at: string;
}

/** The op waited and the server's state is no longer the one the user acted on,
 *  so nothing was sent. */
export const STALE_OP = "stale_base";

/** As `STALE_OP`, for a delete where the server's text could not be proven to be
 *  what the user saw. */
export const UNSURE_OP = "stale_unsure";

export interface CrdtSendHooks {
	/** The current channel, or null when no socket is up (→ hold + retry). */
	channel: () => CrdtOpChannel | null;
	/** The note as the server has it now, null if it does not. Asked before an op
	 *  that waited is sent. A throw holds the op for a retry. */
	serverRow?: (docId: string) => Promise<ServerRow | null>;
	/** The server has no text for the note, in its row or its document. */
	isBlank?: (docId: string) => Promise<boolean>;
	/** What this browser has seen of the note's text (a base64 state vector), or
	 *  null if it never had the text. */
	stateVector?: (docId: string) => string | null | Promise<string | null>;
	/** A create acked: serverId is AUTHORITATIVE (differs on ADOPT). Resolves the
	 *  caller's promise + remaps the cache id. A throw here is swallowed — the
	 *  row already exists, the create must not retry. */
	onCreated: (localId: string, serverId: string, path: string) => void | Promise<void>;
	/** Another note holds a new note's path. True if it was queued again under
	 *  another name. */
	onNameTaken?: (op: CrdtOp) => boolean;
	/** A delete acked. Resolves the caller's promise. */
	onDeleted?: (docId: string) => void;
	/** A note's text was stored by the server. */
	onTextSent?: (docId: string) => void;
	/** A terminally-failed op about to be dropped. Surface it (error log). */
	onTerminal: (op: CrdtOp, reason: string) => void;
	/** The server will not take a new note or its text. Told once per op; it stays
	 *  queued and in the list. */
	onRefused?: (op: CrdtOp, reason: string) => void;
	/** An op blocked by a plan limit (e.g. notes_cap_reached). Surface to the user;
	 *  it delivers once the cap clears. */
	onLimit?: (op: CrdtOp, reason: string) => void;
}

/** The server `reason` from a rejection, or null for an unstructured failure. */
export function crdtOpFailureReason(err: unknown): string | null {
	return err instanceof CrdtOpError ? err.reason : null;
}

/** Build the queue's `send`. */
export function makeCrdtOpSend(hooks: CrdtSendHooks): (op: CrdtOp) => Promise<SendResult> {
	// Tell the user about an op's limit or refusal ONCE, not per reconnect.
	const surfaced = new Set<string>();
	const once = (op: CrdtOp, tell: () => void) => {
		if (!surfaced.has(op.id)) {
			surfaced.add(op.id);
			tell();
		}
	};
	const refuse = (op: CrdtOp, reason: string): SendResult => {
		once(op, () => hooks.onRefused?.(op, reason));
		return "refused";
	};
	const stale = (op: CrdtOp, reason = STALE_OP): SendResult => {
		hooks.onTerminal(op, reason);
		return "ok"; // remove from the queue; the server's state stays
	};

	/** The current connection if `op` may use it. Asked again after every wait: the
	 *  user can switch vault or account at any moment. */
	const connection = (op: CrdtOp): CrdtOpChannel | "error" | "held" => {
		const ch = hooks.channel();
		if (!ch) {
			return "error"; // no socket yet — hold and retry on the next tick
		}
		return op.scope !== undefined && ch.scope !== op.scope ? "held" : ch;
	};

	/** A delete that waited. `baseSv` is what this browser had of the text, and that
	 *  can be older than the list the user looked at. So a refusal is no answer yet:
	 *  if the row has the date the user saw, and all of the live text is in that row,
	 *  the delete goes out once more, based on that text. Whatever is typed after the
	 *  server's answer is not in that base, so the server refuses again. */
	const deleteLate = async (op: CrdtOp, ch: CrdtOpChannel, baseSv: string): Promise<SendResult> => {
		try {
			await ch.crdtDelete(op.docId, baseSv);
		} catch (err) {
			if (!(err instanceof CrdtOpError && err.reason === STALE_OP)) {
				throw err;
			}
			const { updatedAt, savedSv } = refusalOf(err.reply);
			if (updatedAt !== undefined && op.seen !== undefined && updatedAt !== op.seen) {
				return stale(op);
			}
			if (updatedAt === undefined || op.seen === undefined || savedSv === undefined) {
				return stale(op, UNSURE_OP);
			}
			const now = connection(op);
			if (typeof now === "string") {
				return now;
			}
			await now.crdtDelete(op.docId, savedSv);
		}
		hooks.onDeleted?.(op.docId);
		return "ok";
	};

	/** The text a rename, move or delete waits for. A refusal is final, so it does not
	 *  hold them up; any other failure does. */
	const sendOwedText = async (op: CrdtOp, ch: CrdtOpChannel): Promise<void> => {
		try {
			await ch.sendText?.(op.docId, op.base);
			op.owesText = op.again === true;
		} catch (err) {
			const reason = crdtOpFailureReason(err);
			const final =
				reason === "note_not_found" ||
				(reason !== null && (TEXT_REFUSALS.has(reason) || TERMINAL_REASONS.has(reason)));
			if (!final) {
				throw err;
			}
		}
		op.textFirst = false;
		op.again = undefined;
	};

	const dispatch = async (op: CrdtOp): Promise<SendResult> => {
		const before = connection(op);
		if (typeof before === "string") {
			return before;
		}
		if (op.textFirst) {
			await sendOwedText(op, before);
		}
		let baseSv: string | undefined;
		if (op.held && op.kind !== "text" && hooks.serverRow) {
			const verdict = await judgeLate(op, await hooks.serverRow(op.docId), hooks);
			if (verdict.do === "stale") {
				return stale(op, verdict.reason);
			}
			if (verdict.do === "done") {
				if (op.kind === "delete") {
					hooks.onDeleted?.(op.docId);
				} else {
					await hooks.onCreated(op.docId, op.docId, opPath(op) ?? "");
				}
				return "ok";
			}
			({ baseSv } = verdict);
		}
		const ch = connection(op);
		if (typeof ch === "string") {
			return ch;
		}
		if (op.kind === "text") {
			await ch.sendText?.(op.docId, op.base);
			hooks.onTextSent?.(op.docId);
			return "ok";
		}
		if (op.kind === "delete") {
			if (baseSv) {
				return await deleteLate(op, ch, baseSv);
			}
			await ch.crdtDelete(op.docId);
			hooks.onDeleted?.(op.docId);
			return "ok";
		}
		const path = opPath(op) ?? "";
		const serverId = await ch.crdtCreate(op.docId, path, op.genesis === true);
		if (op.genesis && op.from && serverId === op.docId) {
			// Renamed before the answer came. If the note was there already, the line
			// above left it at its old path; if not, this one changes nothing.
			const now = connection(op);
			if (typeof now === "string") {
				return now;
			}
			await now.crdtCreate(op.docId, path);
		}
		if (serverId !== op.docId && op.genesis && hooks.onNameTaken) {
			return hooks.onNameTaken(op) ? "ok" : refuse(op, "id_conflict");
		}
		try {
			await hooks.onCreated(op.docId, serverId, path);
		} catch {
			// crdtCreate already ACKED: the row exists (possibly remapped). A
			// post-ack step throwing must NOT retry the create: that would
			// duplicate/misroute the row. The body self-heals on the next edit.
		}
		return "ok";
	};

	return async (op) => {
		try {
			return await dispatch(op);
		} catch (err) {
			if (err instanceof LocalStoreError) {
				return "unread";
			}
			const reason = crdtOpFailureReason(err);
			if (reason && LIMIT_REASONS.has(reason)) {
				once(op, () => hooks.onLimit?.(op, reason));
				return "limit";
			}
			if (op.kind === "delete" && (reason === STALE_OP || reason === "bad_base")) {
				return stale(op, reason === STALE_OP ? STALE_OP : UNSURE_OP);
			}
			if (op.kind === "text" && reason === "note_not_found") {
				return stale(op); // deleted since it was made
			}
			if (op.genesis && reason === "recently_deleted") {
				op.genesis = false; // it had arrived, and was deleted since: no text to send
				op.owesText = false;
				return stale(op);
			}
			if (op.kind === "text" && reason && TEXT_REFUSALS.has(reason)) {
				return refuse(op, reason);
			}
			if (reason && TERMINAL_REASONS.has(reason)) {
				if (op.kind === "create" && (op.genesis || (op.owesText && !op.edit))) {
					return reason === "id_conflict" && hooks.onNameTaken?.(op) ? "ok" : refuse(op, reason);
				}
				hooks.onTerminal(op, reason); // must not vanish; must not retry forever
				return "ok"; // remove from the queue
			}
			return reason === "timeout" ? "timeout" : "error";
		}
	};
}
