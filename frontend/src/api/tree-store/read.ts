import { LocalStoreError } from "@/crdt/local-store";

import { wipeMark } from "@/crdt/wipe-mark";
import { ApiError, api } from "../client";
import type { VaultTree } from "../queries";
import { withVault } from "../request-vault";
import { IdbTreeStore } from "./idb";
import { memoryCopy } from "./memory";
import { toVaultTree } from "./rows";
import {
	restartTree,
	type SyncState,
	syncTree,
	type TreeApi,
	type TreePage,
	type TreeStore,
} from "./sync";

/** `check` runs after each reply, before anything of it is stored. */
function treeApi(vaultId: string, signal: AbortSignal, check: () => void): TreeApi {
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
	return {
		page: (cursor) => get("page", { cursor }),
		changes: (since, cursor) => get("changes", { since: String(since), cursor }),
		top: () => get("children", { ids: "root" }),
	};
}

/** One tab at a time per vault: two walks would do the same work twice. */
function alone<T>(vaultId: string, signal: AbortSignal, run: () => Promise<T>): Promise<T> {
	const locks = globalThis.navigator?.locks;
	return locks ? locks.request(`engram-tree/${vaultId}`, { signal }, run) : run();
}

async function isWhole(store: TreeStore): Promise<boolean> {
	return ((await store.state())?.walkedAt ?? null) !== null;
}

/** `check` throws when the rows read may no longer be shown. */
async function showCopy(
	store: TreeStore,
	progress: TreeProgress,
	check: () => void,
): Promise<void> {
	if (progress.wanted() && (await isWhole(store))) {
		const rows = await store.rows();
		check();
		progress.whole(toVaultTree(rows));
	}
}

async function syncAndRead(
	store: TreeStore,
	from: TreeApi,
	progress: TreeProgress,
	check: () => void,
): Promise<VaultTree> {
	const first = !(await isWhole(store));
	await showCopy(store, progress, check); // another tab may have finished one meanwhile
	// After pages 1, 2, 4, 8...: building the tree costs all rows so far.
	let pages = 0;
	let shown = 0;
	const onPage = async (state: SyncState) => {
		pages++;
		if (first && state.walk && pages >= shown * 2) {
			shown = pages;
			progress.part(toVaultTree(await store.rows()));
		}
	};
	try {
		await syncTree(store, from, { onPage });
	} catch (error) {
		// A bookmark this server cannot read (another release wrote it).
		if (!(error instanceof ApiError && error.status === 400)) {
			throw error;
		}
		await restartTree(store);
		await syncTree(store, from);
	}
	return toVaultTree(await store.rows());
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
		await showCopy(store, progress, stopIfWiped);
		return alone(vaultId, signal, () => syncAndRead(store, from, progress, stopIfWiped));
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
