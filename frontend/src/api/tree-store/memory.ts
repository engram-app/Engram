import type { TreeRow } from "./rows";
import type { SyncState, TreeStore, TreeWrite } from "./sync";

const copies = new Map<string, MemoryTreeStore>();

/** The copy for a browser with no IndexedDB: same rules, gone with the page. */
export class MemoryTreeStore implements TreeStore {
	private readonly held = new Map<string, { row: TreeRow; gen: number }>();
	private at: SyncState | null = null;

	state(): Promise<SyncState | null> {
		return Promise.resolve(this.at);
	}

	rows(): Promise<TreeRow[]> {
		return Promise.resolve([...this.held.values()].map((h) => h.row));
	}

	write({ put, gen, drop, dropOlder, state }: TreeWrite): Promise<void> {
		for (const row of put) {
			this.held.set(row.id, { row, gen });
		}
		for (const id of drop) {
			this.held.delete(id);
		}
		if (dropOlder) {
			for (const [id, h] of this.held) {
				if (h.gen !== gen) {
					this.held.delete(id);
				}
			}
		}
		this.at = state;
		return Promise.resolve();
	}
}

/** The vault's copy in memory, made on first use. */
export function memoryCopy(vaultId: string): MemoryTreeStore {
	const store = copies.get(vaultId) ?? new MemoryTreeStore();
	copies.set(vaultId, store);
	return store;
}

/** For the sign-out wipe. */
export function forgetMemoryCopies(): void {
	copies.clear();
}
