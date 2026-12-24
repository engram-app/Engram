import { idbAnswer, openIdb } from "@/crdt/idb";
import { rememberCrdtDb } from "@/crdt/idb-registry";
import { LocalStoreError, STORE_WAIT_MS } from "@/crdt/local-store";
import type { TreeRow } from "./rows";
import type { SyncState, TreeStore, TreeWrite } from "./sync";

const LOG = "log";
const META = "meta";
const STATE = "state";
const PACKED = "packed";
const BY_GEN = "gen";
/** Rows a record holds after packing, as many as a page of the server. */
const PACK = 500;

/** One reply of the server, kept whole: a record per row made the first load of
 *  64,000 folders spend 11 s of the main thread on storing them. */
interface Entry {
	gen: number;
	put: TreeRow[];
	drop: string[];
}

/** What the log says now: a later entry wins. */
function replay(log: Entry[]): TreeRow[] {
	const rows = new Map<string, TreeRow>();
	for (const { put, drop } of log) {
		for (const row of put) {
			rows.set(row.id, row);
		}
		for (const id of drop) {
			rows.delete(id);
		}
	}
	return [...rows.values()];
}

/** Rewrite the log as full records, all of one `gen`. Not when a walk's records
 *  are among them: without Web Locks another tab can be on one, and its last page
 *  would drop what was packed as old. */
function pack(log: IDBObjectStore, meta: IDBObjectStore, gen: number): void {
	const all: IDBRequest<Entry[]> = log.getAll();
	all.onsuccess = () => {
		if (all.result.some((entry) => entry.gen !== gen)) {
			return;
		}
		const rows = replay(all.result);
		log.clear();
		for (let i = 0; i < rows.length; i += PACK) {
			log.add({ gen, put: rows.slice(i, i + PACK), drop: [] } satisfies Entry);
		}
		meta.put(Math.ceil(rows.length / PACK), PACKED);
	};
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

/** Change records kept before the log is packed again. */
export const MAX_LOOSE = 200;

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
			for (const old of [...made.objectStoreNames]) {
				made.deleteObjectStore(old); // version 1 held a record per row
			}
			made.createObjectStore(LOG, { autoIncrement: true }).createIndex(BY_GEN, "gen");
			made.createObjectStore(META);
		};
		const db = await openIdb(name, 2, create, STORE_WAIT_MS);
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
		return replay(await ask<Entry[]>(() => this.db.transaction(LOG).objectStore(LOG).getAll()));
	}

	write({ put, gen, drop, dropOlder, state }: TreeWrite): Promise<void> {
		const written = new Promise<void>((resolve, reject) => {
			const tx = this.db.transaction([LOG, META], "readwrite");
			tx.oncomplete = () => resolve();
			tx.onabort = () => reject(tx.error);
			const log = tx.objectStore(LOG);
			const meta = tx.objectStore(META);
			meta.put(state, STATE);
			if (put.length > 0 || drop.length > 0) {
				log.add({ gen, put, drop } satisfies Entry);
			}
			if (dropOlder) {
				const older = log.index(BY_GEN).openKeyCursor(IDBKeyRange.upperBound(gen, true));
				older.onsuccess = () => {
					const cursor = older.result;
					if (cursor) {
						log.delete(cursor.primaryKey);
						cursor.continue();
						return;
					}
					const left = log.count();
					left.onsuccess = () => meta.put(left.result, PACKED);
				};
			} else if (!state.walk) {
				const packed: IDBRequest<number | undefined> = meta.get(PACKED);
				const count = log.count();
				count.onsuccess = () => {
					if (count.result > (packed.result ?? 0) + MAX_LOOSE) {
						pack(log, meta, gen);
					}
				};
			}
		});
		return orStoreError(written);
	}
}
