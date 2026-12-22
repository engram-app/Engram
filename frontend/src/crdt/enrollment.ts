import { rlog } from "../observability/remote-log";

/** How long before a "room closed" an ignored announce still counts as racing
 *  it. An idle room closes after a long quiet period, so this rarely matches.
 *  A node over its room cap can also close a room that was just edited; the
 *  match then costs one handshake and re-subscribes the page at once. */
const CLOSE_RACE_MS = 2000;

export class CrdtEnrollment {
	private readonly enrolled = new Set<string>();
	/** When an enroll was last ignored because the note was already enrolled. */
	private readonly ignoredAt = new Map<string, number>();
	private readonly startSync: (noteId: string) => Promise<void>;
	private readonly resetSync: (noteId: string) => void;

	constructor(opts: {
		startSync: (noteId: string) => Promise<void>;
		resetSync: (noteId: string) => void;
	}) {
		this.startSync = opts.startSync;
		this.resetSync = opts.resetSync;
	}

	// CRDT manages MARKDOWN only — mirrors the server-side `.md` gate. Enforced
	// by the caller now: a note_id carries no extension to check here, so
	// session.ts's openDoc (client-initiated) and the server's crdt_doc_ready
	// emission (server-echo, already .md-gated in crdt_deliver.ex) are the two
	// gates that keep enroll() from ever seeing a non-markdown note.
	enroll(noteId: string): void {
		if (this.enrolled.has(noteId)) {
			this.ignoredAt.set(noteId, Date.now());
			return;
		}
		this.enrolled.add(noteId);
		// A rejection would otherwise be unhandled. Note id only, no content.
		this.startSync(noteId).catch((err: unknown) => {
			rlog().warn(
				"crdt",
				`enroll startSync failed note=${noteId} error=${err instanceof Error ? err.name : "unknown"}`,
			);
		});
	}

	/** The server dropped this client from the note's room (idle, or the room
	 *  died). Re-arm, so the next announce sends a STEP1; do not send one now,
	 *  or an idle room could never stay closed.
	 *
	 *  Except when an announce was ignored moments ago: announces skip the
	 *  server's channel process and can overtake this message, and that one may
	 *  be for a change this client was no longer subscribed to. */
	roomClosed(noteId: string): void {
		const ignoredAt = this.ignoredAt.get(noteId);
		this.reset(noteId);
		if (ignoredAt !== undefined && Date.now() - ignoredAt < CLOSE_RACE_MS) {
			this.enroll(noteId);
		}
	}

	reset(noteId: string): void {
		this.enrolled.delete(noteId);
		this.ignoredAt.delete(noteId);
		this.resetSync(noteId);
	}

	resetAll(): void {
		for (const noteId of this.enrolled) {
			this.resetSync(noteId);
		}
		this.enrolled.clear();
		this.ignoredAt.clear();
	}
}
