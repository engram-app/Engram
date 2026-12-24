import type { FileRow, FolderRow, NoteRow, TreeRow } from "./rows";

const PAYLOAD_VERSION = 1;

interface Tombstone {
	id: string;
	deleted: true;
}
type Wire<T extends TreeRow> = Omit<T, "kind"> | Tombstone;

function startWalk(state: SyncState | null): SyncState {
	const gen = (state?.gen ?? 0) + 1;
	return {
		version: PAYLOAD_VERSION,
		since: state?.since ?? 0,
		changes: null,
		walk: { cursor: null, head: null, gen },
		walkedAt: state?.walkedAt ?? null,
		gen,
	};
}

function checked(page: TreePage): TreePage {
	if (page.version !== PAYLOAD_VERSION) {
		throw new Error(`vault tree: payload version ${page.version}`);
	}
	return page;
}

export const REWALK_MS = 7 * 24 * 60 * 60 * 1000;

/** One reply of `/vault/tree/page` or `/vault/tree/changes`. */
export interface TreePage {
	version: number;
	head: number;
	/** Where to go on, for the server to read; null at the end. */
	next: string | null;
	reset?: boolean;
	folders: Wire<FolderRow>[];
	notes: Wire<NoteRow>[];
	attachments: Wire<FileRow>[];
}

/** How far the copy is. */
export interface SyncState {
	version: number;
	/** Every change up to this seq is in the rows. */
	since: number;
	/** Where a changes read of several pages stopped. */
	changes: string | null;
	/** The walk in progress; `gen` marks the rows it wrote. */
	walk: { cursor: string | null; head: number | null; gen: number } | null;
	/** When a walk last finished, null before the first. */
	walkedAt: number | null;
	gen: number;
}

export interface TreeWrite {
	put: TreeRow[];
	/** The walk `put` belongs to. */
	gen: number;
	drop: string[];
	/** Drop every row of an older walk. */
	dropOlder: boolean;
	state: SyncState;
}

/** Rows and state are written together or not at all: a state ahead of its
 *  rows would skip changes for good. */
export interface TreeStore {
	state(): Promise<SyncState | null>;
	rows(): Promise<TreeRow[]>;
	write(change: TreeWrite): Promise<void>;
}

export interface TreeApi {
	page(cursor: string | null): Promise<TreePage>;
	changes(since: number, cursor: string | null): Promise<TreePage>;
	/** What is at the top of the vault, for the first look at it. */
	top?(): Promise<TreePage>;
}

/** What one page does to the rows. A tombstone may name a row never held. */
export function pageRows(page: TreePage): { put: TreeRow[]; drop: string[] } {
	const put: TreeRow[] = [];
	const drop: string[] = [];
	const read = <T extends TreeRow>(rows: Wire<T>[], row: (r: Omit<T, "kind">) => TreeRow) => {
		for (const r of rows) {
			if ("deleted" in r) {
				drop.push(r.id);
			} else {
				put.push(row(r));
			}
		}
	};
	read<FolderRow>(page.folders, (r) => ({ ...r, kind: "folder" }));
	read<NoteRow>(page.notes, (r) => ({ ...r, kind: "note" }));
	read<FileRow>(page.attachments, (r) => ({ ...r, kind: "file" }));
	return { put, drop };
}

/** Bring `store` up to date: walk when there is no whole copy (from where the
 *  last walk stopped) or it is a week old, then read what changed since.
 *  A copy that is being walked again keeps answering until the walk ends.
 *  `onPage` runs after each page is stored. */
export async function syncTree(
	store: TreeStore,
	api: TreeApi,
	opts: { now?: () => number; onPage?: (state: SyncState) => Promise<void> } = {},
): Promise<void> {
	const now = opts.now ?? Date.now;
	let state = await store.state();
	if (state?.version !== PAYLOAD_VERSION) {
		state = startWalk(state);
	} else if (!state.walk && now() - (state.walkedAt ?? 0) >= REWALK_MS) {
		state = startWalk(state);
	}

	const save = async (page: TreePage, next: SyncState, dropOlder: boolean) => {
		await store.write({ ...pageRows(page), gen: next.gen, dropOlder, state: next });
		state = next;
		await opts.onPage?.(next);
	};

	if (api.top && state.walk && !state.walk.cursor && state.walkedAt === null) {
		const page = checked(await api.top());
		// The walk brings these rows again. The FIRST head stays, also when an earlier
		// try stopped right here: a row it stored may have been deleted since.
		const head = state.walk.head ?? page.head;
		await save(page, { ...state, walk: { ...state.walk, head } }, false);
	}

	let walks = 0;
	while (true) {
		while (state.walk) {
			const walk: NonNullable<SyncState["walk"]> = state.walk;
			const page = checked(await api.page(walk.cursor));
			// The head of the FIRST page: a row that changed after its page was
			// read is past it, so the changes read brings it again.
			const head = walk.head ?? page.head;
			const cursor = page.next;
			const done = cursor === null;
			await save(
				page,
				{
					version: PAYLOAD_VERSION,
					since: done ? head : state.since,
					changes: null,
					walk: done ? null : { cursor, head, gen: walk.gen },
					walkedAt: done ? now() : state.walkedAt,
					gen: walk.gen,
				},
				done,
			);
		}

		const page = checked(await api.changes(state.since, state.changes));
		if (page.reset) {
			// The server is behind this copy (a restored database).
			if (++walks > 1) {
				throw new Error("vault tree: reset again right after a walk");
			}
			state = startWalk(state);
			continue;
		}
		const more = page.next !== null;
		if (more && page.next === state.changes) {
			throw new Error("vault tree: changes did not move on");
		}
		// Only the last page brings the copy up to the head.
		const since = more ? state.since : page.head;
		await save(page, { ...state, since, changes: page.next }, false);
		if (!more) {
			return;
		}
	}
}

/** Forget how far the copy is, keep its rows until the new walk ends. */
export async function restartTree(store: TreeStore): Promise<void> {
	const state = startWalk(await store.state());
	await store.write({ put: [], drop: [], gen: state.gen, dropOlder: false, state });
}
