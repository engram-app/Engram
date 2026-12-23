import type { ServerRow } from "../crdt/op-dispatch";
import { within } from "../lib/within";
import { getActiveVaultId } from "./active-vault";
import { api } from "./client";
import type { VaultTree } from "./queries";
import { withVault } from "./request-vault";

/** How long one tree answers for ops sent right after each other. */
const TREE_MS = 5000;

/** `api.get` for the op queue, which waits for the answer. A request can hang for as
 *  long as the network likes; this one ends, and the op is tried again. */
const REQUEST_WAIT_MS = 60_000;
function getSoon<T>(path: string): Promise<T> {
	return within(api.get<T>(path), REQUEST_WAIT_MS, () => new Error("no answer"));
}

/** A note as the server has it now, from its current tree: one request for a
 *  whole batch of ops that waited. */
export function makeServerRow(vaultId: string): (noteId: string) => Promise<ServerRow | null> {
	let tree: { at: number; rows: Map<string, ServerRow> } | null = null;
	return async (noteId) => {
		if (!tree || Date.now() - tree.at > TREE_MS) {
			const { notes } = await getSoon<VaultTree>("/vault/tree");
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
		getSoon<{ content?: string }>(`/notes/by-id/${encodeURIComponent(noteId)}`),
	);
	return note.content === "";
}
