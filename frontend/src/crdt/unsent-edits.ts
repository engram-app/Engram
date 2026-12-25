import type { StateBefore } from "./manager";
import type { CrdtOp } from "./op-queue";

/** An edit without an answer for this long is written down. Most are answered in
 *  milliseconds, so ordinary typing writes nothing. */
const NOTE_DOWN_MS = 3000;

/** How much later a written-down edit is sent once more, if still unanswered. Longer
 *  than a push may take, so a slow server is not sent everything twice. */
const SEND_AGAIN_MS = 10_000;

interface Waiting {
	/** Edits on their way. */
	count: number;
	/** The text before the first of them. */
	before: StateBefore;
	timer: ReturnType<typeof setInterval>;
	/** Written down for them, and needless once they are answered. */
	op?: CrdtOp;
}

export interface UnsentEditsDeps {
	/** Edits reach the server now. */
	isLive: () => boolean;
	/** Queue the note's text to be sent. The op, or undefined if one covers it. */
	owe: (docId: string, before: StateBefore, delayMs: number) => CrdtOp | undefined;
	withdraw: (op: CrdtOp) => void;
}

/**
 * Follows every edit to its answer. One the server does not confirm is put in the
 * saved op queue, which delivers it without the note being open (#3255). Yjs alone
 * repairs that only for an open note.
 */
export class UnsentEdits {
	private readonly waiting = new Map<string, Waiting>();
	private readonly deps: UnsentEditsDeps;

	constructor(deps: UnsentEditsDeps) {
		this.deps = deps;
	}

	/** An edit is being sent. Call the result with whether the server took it. */
	sent(docId: string, before: StateBefore): (confirmed: boolean) => void {
		if (!this.deps.isLive()) {
			this.deps.owe(docId, before, 0);
			return () => undefined;
		}
		const w = this.waiting.get(docId) ?? this.start(docId, before);
		w.count += 1;
		return (confirmed) => {
			w.count -= 1;
			if (!confirmed) {
				w.op = undefined; // needed after all
				this.deps.owe(docId, w.before, 0);
			}
			if (w.count === 0 && this.waiting.get(docId) === w) {
				this.end(docId, w);
				if (w.op) {
					this.deps.withdraw(w.op);
				}
			}
		};
	}

	/** Write down all that is on its way: the page may be going away. */
	noteDown(): void {
		for (const [docId, w] of this.waiting) {
			this.write(docId, w);
		}
	}

	/** The connection is given up, and no answer will come. */
	stop(): void {
		this.noteDown();
		for (const [docId, w] of this.waiting) {
			this.end(docId, w);
		}
	}

	private start(docId: string, before: StateBefore): Waiting {
		const timer = setInterval(() => this.write(docId, w), NOTE_DOWN_MS);
		const w: Waiting = { count: 0, before, timer };
		this.waiting.set(docId, w);
		return w;
	}

	private write(docId: string, w: Waiting): void {
		w.op = this.deps.owe(docId, w.before, SEND_AGAIN_MS) ?? w.op;
	}

	private end(docId: string, w: Waiting): void {
		clearInterval(w.timer);
		this.waiting.delete(docId);
	}
}
