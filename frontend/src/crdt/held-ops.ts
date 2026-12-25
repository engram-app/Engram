import type { CrdtOp } from "./op-queue";

/**
 * The live connection's undelivered ops, for the note list to show. A separate
 * module so the list (`api/queries`) needs no import from the connection
 * (`api/channel`).
 */
let source: { vaultId: string; pending: () => CrdtOp[] } | null = null;

export function setHeldOps(next: typeof source): void {
	source = next;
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
