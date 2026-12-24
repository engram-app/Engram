import { rememberCrdtDb } from "@/crdt/idb-registry";
import { LocalStoreError } from "@/crdt/local-store";
import type { TreeRow } from "./rows";
import type { SyncState, TreeStore, TreeWrite } from "./sync";

const ROWS = "rows";
const META = "meta";
const STATE = "state";
const BY_GEN = "gen";

interface Held {
	id: string;
	gen: number;
	row: TreeRow;
}

/** Every failure is a `LocalStoreError`, also the throw of a closed handle:
 *  the caller tells "this browser" from "the server" by it. */
function attempt<T>(
	run: (resolve: (value: T) => void, reject: (cause: unknown) => void) => void,
): Promise<T> {
	return new Promise((resolve, reject) => {
		const fail = (cause: unknown) => reject(new LocalStoreError(cause));
		try {
			run(resolve, fail);
		} catch (cause) {
			fail(cause);
		}
	});
}

function ask<T>(start: () => IDBRequest<T>): Promise<T> {
	return attempt((resolve, reject) => {
		const req = start();
		req.onsuccess = () => resolve(req.result);
		req.onerror = () => reject(req.error);
	});
}

/** Names here are file and folder names, so the sign-out wipe deletes every
 *  database under this prefix. */
export const TREE_IDB_PREFIX = "engram-tree/";

/** The copy in IndexedDB: one database per vault. */
export class IdbTreeStore implements TreeStore {
	private constructor(private readonly db: IDBDatabase) {
		// A sign-out wipe or a newer build in another tab must not wait for us.
		db.onversionchange = () => db.close();
	}

	/** Null when this browser has no usable IndexedDB. */
	static open(vaultId: string): Promise<IdbTreeStore | null> {
		const name = TREE_IDB_PREFIX + vaultId;
		rememberCrdtDb(name); // before it exists, or a wipe could miss it
		return new Promise((resolve) => {
			let req: IDBOpenDBRequest;
			try {
				req = indexedDB.open(name, 1);
			} catch {
				resolve(null);
				return;
			}
			req.onupgradeneeded = () => {
				req.result.createObjectStore(ROWS, { keyPath: "id" }).createIndex(BY_GEN, "gen");
				req.result.createObjectStore(META);
			};
			req.onsuccess = () => resolve(new IdbTreeStore(req.result));
			req.onerror = () => resolve(null);
			req.onblocked = () => resolve(null);
		});
	}

	close(): void {
		this.db.close();
	}

	async state(): Promise<SyncState | null> {
		const at = await ask<SyncState | undefined>(() =>
			this.db.transaction(META).objectStore(META).get(STATE),
		);
		return at ?? null;
	}

	async rows(): Promise<TreeRow[]> {
		const all = await ask<Held[]>(() => this.db.transaction(ROWS).objectStore(ROWS).getAll());
		return all.map((h) => h.row);
	}

	write({ put, gen, drop, dropOlder, state }: TreeWrite): Promise<void> {
		return attempt<void>((resolve, reject) => {
			const tx = this.db.transaction([ROWS, META], "readwrite");
			tx.oncomplete = () => resolve();
			tx.onabort = () => reject(tx.error);
			const rows = tx.objectStore(ROWS);
			for (const row of put) {
				rows.put({ id: row.id, gen, row } satisfies Held);
			}
			for (const id of drop) {
				rows.delete(id);
			}
			if (dropOlder) {
				const older = rows.index(BY_GEN).openKeyCursor(IDBKeyRange.upperBound(gen, true));
				older.onsuccess = () => {
					const cursor = older.result;
					if (cursor) {
						rows.delete(cursor.primaryKey);
						cursor.continue();
					}
				};
			}
			tx.objectStore(META).put(state, STATE);
		});
	}
}
