import type { LateDeleteVerdict } from "../crdt/op-dispatch";
import type { CrdtOp } from "../crdt/op-queue";
import { getActiveVaultId } from "./active-vault";
import { api } from "./client";
import type { VaultTree } from "./queries";

/** How long one tree answers for deletes sent right after each other. */
const LATE_DELETE_TREE_MS = 5000;

/** Whether a note changed while its delete waited: the server's current tree
 *  (one request for a whole batch) against the `updated_at` the user's list had.
 *  Nothing to compare with counts as changed, so the note is kept. */
export function makeLateDeleteCheck(vaultId: string): (op: CrdtOp) => Promise<LateDeleteVerdict> {
	let tree: { at: number; rows: Map<string, string> } | null = null;
	return async (op) => {
		if (!tree || Date.now() - tree.at > LATE_DELETE_TREE_MS) {
			const { notes } = await api.get<VaultTree>("/vault/tree");
			// The request goes to the ACTIVE vault. After a switch its answer says
			// nothing about this note.
			if (getActiveVaultId() !== vaultId) {
				throw new Error("vault switched");
			}
			tree = { at: Date.now(), rows: new Map(notes.map((n) => [n.id, n.updated_at])) };
		}
		const current = tree.rows.get(op.docId);
		if (current === undefined) {
			return "gone";
		}
		return current === op.seen ? "unchanged" : "changed";
	};
}
