import { idbAnswer, openIdb } from "@/crdt/idb";
import { rememberCrdtDb } from "@/crdt/idb-registry";
import { LocalStoreError, STORE_WAIT_MS } from "@/crdt/local-store";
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
const orStoreError = <T>(answer: Promise<T>): Promise<T> =>
	answer.catch((cause: unknown) => {
		throw new LocalStoreError(cause);
	});

const ask = <T>(start: () => IDBRequest<T>): Promise<T> => orStoreError(idbAnswer(start));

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
	static async open(vaultId: string): Promise<IdbTreeStore | null> {
		const name = TREE_IDB_PREFIX + vaultId;
		rememberCrdtDb(name); // before it exists, or a wipe could miss it
		const create = (made: IDBDatabase) => {
			made.createObjectStore(ROWS, { keyPath: "id" }).createIndex(BY_GEN, "gen");
			made.createObjectStore(META);
		};
		const db = await openIdb(name, 1, create, STORE_WAIT_MS);
		return db && new IdbTreeStore(db);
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
		const written = new Promise<void>((resolve, reject) => {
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
		return orStoreError(written);
	}
}
