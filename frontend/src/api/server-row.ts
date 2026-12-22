import type { ServerRow } from "../crdt/op-dispatch";
import { getActiveVaultId } from "./active-vault";
import { api } from "./client";
import type { VaultTree } from "./queries";
import { withVault } from "./request-vault";

/** How long one tree answers for ops sent right after each other. */
const TREE_MS = 5000;

/** A note as the server has it now, from its current tree: one request for a
 *  whole batch of ops that waited. */
export function makeServerRow(vaultId: string): (noteId: string) => Promise<ServerRow | null> {
	let tree: { at: number; rows: Map<string, ServerRow> } | null = null;
	return async (noteId) => {
		if (!tree || Date.now() - tree.at > TREE_MS) {
			const { notes } = await api.get<VaultTree>("/vault/tree");
			// The request goes to the ACTIVE vault. After a switch its answer says
			// nothing about this note.
			if (getActiveVaultId() !== vaultId) {
				throw new Error("vault switched");
			}
			tree = { at: Date.now(), rows: new Map(notes.map((n) => [n.id, n])) };
		}
		return tree.rows.get(noteId) ?? null;
	};
}

/** Whether the server has no text at all for the note, typing not yet saved included. */
export async function isBlankNote(vaultId: string, noteId: string): Promise<boolean> {
	const note = await withVault(vaultId, () =>
		api.get<{ content?: string }>(`/notes/by-id/${encodeURIComponent(noteId)}`),
	);
	return note.content === "";
}
