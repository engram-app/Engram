import { LocalStoreError } from "@/crdt/local-store";

import { wipeMark } from "@/crdt/wipe-mark";
import { ApiError, api } from "../client";
import type { VaultTree } from "../queries";
import { withVault } from "../request-vault";
import { IdbTreeStore } from "./idb";
import { memoryCopy } from "./memory";
import { folderIds, type TreeRow, toVaultTree } from "./rows";
import {
	pageRows,
	restartTree,
	type SyncState,
	syncTree,
	type TreeApi,
	type TreePage,
	type TreeStore,
} from "./sync";

/** Folders one `/vault/tree/children` call may name. */
const MAX_IDS = 50;

interface Reads extends TreeApi {
	/** What is directly in these folders. */
	children(ids: string[], cursor: string | null): Promise<TreePage>;
}

/** The first loads under way in this page, by vault. */
const loading = new Map<string, FirstLoad>();

/** `check` runs after each reply, before anything of it is stored. */
function treeApi(vaultId: string, signal: AbortSignal, check: () => void): Reads {
	const get = async (path: string, params: Record<string, string | null>) => {
		const query = new URLSearchParams();
		for (const [key, value] of Object.entries(params)) {
			if (value !== null) {
				query.set(key, value);
			}
		}
		const search = query.toString();
		const reply = await withVault(vaultId, () =>
			api.get<TreePage>(`/vault/tree/${path}${search && `?${search}`}`, { signal }),
		);
		check();
		return reply;
	};
	const children = (ids: string[], cursor: string | null) =>
		get("children", { ids: ids.join(","), cursor });
	return {
		page: (cursor) => get("page", { cursor }),
		changes: (since, cursor) => get("changes", { since: String(since), cursor }),
		top: () => children(["root"], null),
		children,
	};
}

/** What somebody opened before the vault's first load ended. Outlives one try: a
 *  new note cancels the read, and a failed one is tried again. */
interface Opened {
	mark: ReturnType<typeof wipeMark>;
	paths: Set<string>;
	rows: Map<string, TreeRow>;
}
const openedIn = new Map<string, Opened>();

/** Nothing opened before a sign-out counts after it. */
function openedOf(vaultId: string): Opened {
	const mark = wipeMark();
	const known = openedIn.get(vaultId);
	if (known?.mark === mark) {
		return known;
	}
	const fresh: Opened = { mark, paths: new Set(), rows: new Map() };
	openedIn.set(vaultId, fresh);
	return fresh;
}

/** What a first load shows: the rows stored so far, plus what is in the folders
 *  somebody opened. Those are not stored, the walk brings them again. */
class FirstLoad {
	private readonly asked = new Set<string>();
	private over = false;

	constructor(
		private readonly store: TreeStore,
		private readonly from: Reads,
		private readonly progress: TreeProgress,
		private readonly check: () => void,
		private readonly opened: Opened,
	) {}

	async show(): Promise<void> {
		const rows = await this.rows();
		if (!this.over) {
			this.check();
			this.progress.part(toVaultTree(rows, { part: true }));
		}
	}

	/** Read what is in the opened folders. Each is asked for once a try; after a
	 *  failure the walk still brings it. One call at a time: the server refuses a
	 *  burst, and a click must not cost a rebuild per page. */
	async open(): Promise<void> {
		if ([...this.opened.paths].every((path) => this.asked.has(path))) {
			return;
		}
		const known = folderIds(await this.rows());
		const ids: string[] = [];
		for (const path of this.opened.paths) {
			const id = known.get(path);
			if (id !== undefined && !this.asked.has(path)) {
				this.asked.add(path);
				ids.push(id);
			}
		}
		let pages = 0;
		let shown = 0;
		for (let i = 0; i < ids.length; i += MAX_IDS) {
			const group = ids.slice(i, i + MAX_IDS);
			let cursor: string | null = null;
			do {
				if (this.over) {
					return;
				}
				const page: TreePage = await this.from.children(group, cursor);
				for (const row of pageRows(page).put) {
					this.opened.rows.set(row.id, row);
				}
				cursor = page.next;
				pages++;
				if (pages >= shown * 2 || (cursor === null && i + MAX_IDS >= ids.length)) {
					shown = pages;
					await this.show();
				}
			} while (cursor !== null);
		}
	}

	end(): void {
		this.over = true;
	}

	private async rows(): Promise<Iterable<TreeRow>> {
		const all = new Map(this.opened.rows);
		for (const row of await this.store.rows()) {
			all.set(row.id, row);
		}
		return all.values();
	}
}

/** One tab at a time per vault: two walks would do the same work twice. */
function alone<T>(vaultId: string, signal: AbortSignal, run: () => Promise<T>): Promise<T> {
	const locks = globalThis.navigator?.locks;
	return locks ? locks.request(`engram-tree/${vaultId}`, { signal }, run) : run();
}

async function isWhole(store: TreeStore): Promise<boolean> {
	return ((await store.state())?.walkedAt ?? null) !== null;
}

/** A tree built from the copy, and how far the copy was BEFORE it was read. */
interface Built {
	tree: VaultTree;
	state: SyncState;
}

const sameRows = (a: SyncState, b: SyncState | null): boolean =>
	a.gen === b?.gen && a.since === b.since && a.changes === b.changes && a.walkedAt === b.walkedAt;

/** `check` throws when the rows read may no longer be shown. */
async function showCopy(
	store: TreeStore,
	progress: TreeProgress,
	check: () => void,
): Promise<Built | null> {
	const state = await store.state();
	if (!(progress.wanted() && state) || state.walkedAt === null) {
		return null;
	}
	const tree = toVaultTree(await store.rows());
	check();
	progress.whole(tree);
	return { tree, state };
}

async function syncAndRead(
	vaultId: string,
	store: TreeStore,
	from: Reads,
	progress: TreeProgress,
	check: () => void,
	shownBefore: Built | null,
): Promise<VaultTree> {
	const first = (await isWhole(store))
		? null
		: new FirstLoad(store, from, progress, check, openedOf(vaultId));
	// Another tab may have finished one meanwhile.
	const built = shownBefore ?? (await showCopy(store, progress, check));
	// After pages 1, 2, 4, 8...: building the tree costs all rows so far.
	let pages = 0;
	let shown = 0;
	const onPage = async (state: SyncState) => {
		pages++;
		if (first && state.walk && pages >= shown * 2) {
			shown = pages;
			await first.show();
			// Opened in an earlier try, or its id was not here yet.
			first.open().catch(() => undefined);
		}
	};
	if (first) {
		loading.set(vaultId, first);
	}
	try {
		await syncTree(store, from, { onPage });
	} catch (error) {
		// A bookmark this server cannot read (another release wrote it).
		if (!(error instanceof ApiError && error.status === 400)) {
			throw error;
		}
		await restartTree(store);
		await syncTree(store, from);
	} finally {
		first?.end();
		if (first && loading.get(vaultId) === first) {
			loading.delete(vaultId);
		}
	}
	openedIn.delete(vaultId);
	// Most visits find nothing new: reading and building it all again is the
	// slowest part of them.
	return built && sameRows(built.state, await store.state())
		? built.tree
		: toVaultTree(await store.rows());
}

/** Shows the tree while it is brought up to date. */
export interface TreeProgress {
	/** Whether `whole` would be shown: building it costs every row. */
	wanted(): boolean;
	/** The copy of last time: whole, maybe out of date. */
	whole(tree: VaultTree): void;
	/** A first walk so far: what is missing may still come. */
	part(tree: VaultTree): void;
}

/** Read what is in these folders now, while a first load runs: the walk reaches
 *  them in its own order. Between two tries it is kept for the next one. */
export async function openWhileLoading(vaultId: string, paths: string[]): Promise<void> {
	for (const path of paths) {
		openedOf(vaultId).paths.add(path);
	}
	await loading.get(vaultId)?.open();
}

/** The vault's tree from this browser's copy, brought up to date first. */
export async function readTreeCopy(
	vaultId: string,
	signal: AbortSignal,
	progress: TreeProgress,
): Promise<VaultTree> {
	const mark = wipeMark();
	const stopIfWiped = () => {
		if (wipeMark() !== mark) {
			throw new Error("vault tree: signed out while it loaded");
		}
	};
	const from = treeApi(vaultId, signal, stopIfWiped);
	const read = async (store: TreeStore) => {
		// Before the lock is ours: another tab may hold it for a whole walk.
		const built = await showCopy(store, progress, stopIfWiped);
		return alone(vaultId, signal, () =>
			syncAndRead(vaultId, store, from, progress, stopIfWiped, built),
		);
	};
	const kept = await IdbTreeStore.open(vaultId);
	if (kept) {
		try {
			return await read(kept);
		} catch (error) {
			if (!(error instanceof LocalStoreError)) {
				throw error;
			}
			// The wipe closes the store under a running sync: no second copy then.
			stopIfWiped();
		} finally {
			kept.close();
		}
	}
	return read(memoryCopy(vaultId));
}
