import type { CrdtOp } from "./op-queue";

/**
 * The live connection's undelivered ops, for the note list to show. A separate
 * module so the list (`api/queries`) needs no import from the connection
 * (`api/channel`).
 */
let source: {
	vaultId: string;
	pending: () => CrdtOp[];
	/** Ops go out now, rather than wait for a connection. */
	isLive: () => boolean;
	/** Try everything unconfirmed at once. */
	sendNow: () => void;
} | null = null;

const listeners = new Set<() => void>();

export function setHeldOps(next: typeof source): void {
	source = next;
	heldOpsChanged();
}

export function heldOpsChanged(): void {
	for (const listener of listeners) {
		listener();
	}
}

export function subscribeToHeldOps(listener: () => void): () => void {
	listeners.add(listener);
	return () => listeners.delete(listener);
}

/** The live connection's undelivered ops, whatever their vault. */
export function pendingOps(): CrdtOp[] {
	return source?.pending() ?? [];
}

export function heldCount(): number {
	return pendingOps().length;
}

/** Try everything unconfirmed at once. */
export function sendHeldOps(): void {
	source?.sendNow();
}

/** Waiting may help: there is a connection, and something left to send over it. */
export function isSendingHeldOps(): boolean {
	return source?.isLive() === true && heldCount() > 0;
}

/** Ops of `vaultId` that have not reached the server yet. */
export function heldOps(vaultId: unknown): CrdtOp[] {
	return source && source.vaultId === vaultId ? source.pending() : [];
}

/** The server may not have the note itself yet, not only its latest text. */
export function makesNote(op: CrdtOp): boolean {
	return op.genesis === true || (op.kind === "text" && !op.edit);
}

/** The note path an op carries (the target of a create), or null. */
export function opPath({ payload }: Pick<CrdtOp, "payload">): string | null {
	return typeof payload === "object" &&
		payload !== null &&
		"path" in payload &&
		typeof payload.path === "string"
		? payload.path
		: null;
}
