import { SlowOpenings } from "../crdt/local-store";
import { NoServerRowError, type ServerRow } from "../crdt/op-dispatch";
import { LATE_AFTER_MS } from "../crdt/op-queue";
import { within } from "../lib/within";
import { sleep } from "./backoff";
import { api } from "./client";
import type { VaultTree } from "./queries";
import { withVault } from "./request-vault";

/** How long one tree answers for ops sent right after each other. */
const TREE_MS = 5000;

/** A list asked for longer ago is not used: an op that is judged by it must be older,
 *  or it could miss a note this browser made since. */
const LIST_MAX_AGE_MS = LATE_AFTER_MS - TREE_MS;

const noAnswer = () => new Error("no answer");

interface NoteList {
	askedAt: number;
	rows: Map<string, ServerRow>;
}

/** One request, and a second one beside it if the first says nothing: a connection can
 *  be dead without anybody noticing. The first is not cut off, as it may only be slow. */
async function readList(vaultId: string): Promise<NoteList> {
	const askedAt = Date.now();
	const stop = new AbortController();
	const ask = () =>
		withVault(vaultId, () => api.get<VaultTree>("/vault/tree", { signal: stop.signal }));
	const again = sleep(LIST_WAIT_MS, stop.signal).then(ask);
	try {
		const { notes } = await within(Promise.race([ask(), again]), LIST_MAX_AGE_MS, noAnswer);
		return { askedAt, rows: new Map(notes.map((n) => [n.id, n])) };
	} finally {
		stop.abort();
	}
}

/** `api.get` for the op queue, which waits for the answer. A request can hang for as
 *  long as the network likes; this one ends, and the op is tried again. */
const REQUEST_WAIT_MS = 60_000;
function getSoon<T>(path: string): Promise<T> {
	return within(api.get<T>(path), REQUEST_WAIT_MS, noAnswer);
}

/** The list is asked for again if it has not come after this long, and an op waits
 *  twice this long for it. */
export const LIST_WAIT_MS = 5000;

/** A note as the server has it now, from its current tree: one request for a
 *  whole batch of ops that waited. */
export function makeServerRow(vaultId: string): (noteId: string) => Promise<ServerRow | null> {
	let list: { at: number; rows: Map<string, ServerRow> } | null = null;
	const reads = new SlowOpenings<NoteList>(
		() => undefined,
		(why) => new NoServerRowError(why),
	);
	const read = () =>
		reads.use(
			"list",
			() => readList(vaultId),
			({ askedAt, rows }) => {
				if (Date.now() - askedAt > LIST_MAX_AGE_MS) {
					throw new NoServerRowError("came too late");
				}
				return rows;
			},
			2 * LIST_WAIT_MS,
		);
	return async (noteId) => {
		if (!list || Date.now() - list.at > TREE_MS) {
			const rows = await read();
			list = { at: Date.now(), rows };
		}
		return list.rows.get(noteId) ?? null;
	};
}

/** Whether the server has no text at all for the note, typing not yet saved included. */
export async function isBlankNote(vaultId: string, noteId: string): Promise<boolean> {
	const note = await withVault(vaultId, () =>
		getSoon<{ content?: string }>(`/notes/by-id/${encodeURIComponent(noteId)}`),
	);
	return note.content === "";
}
