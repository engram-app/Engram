/**
 * IndexedDB persistence for the durable CRDT op queue (#1030). The queue holds
 * only op DESCRIPTORS (create → { path }, delete → {}) — no note content — so
 * this stores a tiny per-(user, vault) `CrdtOp[]` blob that survives a page
 * reload. IndexedDB (not localStorage) because it is async, service-worker
 * reachable, and the substrate a future PWA offline-vault will extend.
 *
 * All tabs of one user and vault share the blob, so a tab only ever adds or
 * removes the ops it knows (#3223): overwriting the list would lose a note the
 * other tab made.
 *
 * Degrades to a no-op when IndexedDB is unavailable (private mode / SSR): the
 * queue simply loses durability-across-reloads, keeping its in-memory guarantee.
 */

import { within } from "../lib/within";
import { rlog } from "../observability/remote-log";
import { makesNote } from "./held-ops";
import { idbAnswer, openIdb } from "./idb";
import { STORE_WAIT_MS } from "./local-store";
import type { CrdtOp } from "./op-queue";
import { wipeMark } from "./wipe-mark";

const DB_NAME = "engram-crdt-queue";
const STORE = "ops";
const DB_VERSION = 1;

function openDb(): Promise<IDBDatabase | null> {
	return openIdb(DB_NAME, DB_VERSION, (db) => {
		if (!db.objectStoreNames.contains(STORE)) {
			db.createObjectStore(STORE);
		}
	});
}

function tx<T>(
	db: IDBDatabase,
	mode: IDBTransactionMode,
	run: (store: IDBObjectStore) => IDBRequest<T>,
): Promise<T> {
	return idbAnswer(() => run(db.transaction(STORE, mode).objectStore(STORE)));
}

/** `read`, or `fallback` if the store does not answer: sending waits for it. */
function answerOr<T>(read: Promise<T>, fallback: T): Promise<T> {
	return within(read, STORE_WAIT_MS, () => new Error("no answer")).catch(() => fallback);
}

/**
 * Open the DB, run `fn`, and ALWAYS close the connection afterwards — a lingering
 * open handle blocks `deleteDatabase` and later `versionchange` upgrades. Returns
 * `fallback` when the API is absent or anything throws (best-effort persistence).
 */
async function withDb<T>(fallback: T, fn: (db: IDBDatabase) => Promise<T>): Promise<T> {
	const db = await openDb();
	if (!db) {
		return fallback;
	}
	try {
		return await fn(db);
	} catch {
		return fallback;
	} finally {
		db.close();
	}
}

/** Where the ops of the list under `key` that are finished are noted. */
const doneKey = (key: string) => `done:${key}`;

function savedOps(raw: unknown): CrdtOp[] {
	return Array.isArray(raw) ? raw : [];
}

/** How many finished ops are remembered, newest first. */
const MAX_DONE = 1000;

function doneIds(raw: unknown): string[] {
	return Array.isArray(raw) ? raw : [];
}

/** Write `ops` over the ones we know, in ONE transaction, so two tabs saving at
 *  once cannot lose each other's. An op we knew that is not in `ops` is finished,
 *  and is noted as such; one that some tab noted does not go back in. Being gone
 *  from the list says nothing: the browser can lose the whole store. One in
 *  `adopted` was taken over after `ops` was put together, so it is not finished. */
function merge(
	db: IDBDatabase,
	key: string,
	known: Set<string>,
	ops: readonly CrdtOp[],
	adopted: ReadonlySet<string>,
): Promise<void> {
	const current = new Set(ops.map((op) => op.id));
	const finished = [...known].filter((id) => !(current.has(id) || adopted.has(id)));
	return new Promise((resolve, reject) => {
		const transaction = db.transaction(STORE, "readwrite");
		const store = transaction.objectStore(STORE);
		const req = store.get(key);
		req.onsuccess = () => {
			const saved = savedOps(req.result);
			const before = store.get(doneKey(key));
			before.onsuccess = () => {
				const done = new Set(doneIds(before.result));
				const ours = ops.filter((op) => !done.has(op.id));
				const ids = new Set([...known, ...ops.map((op) => op.id)]);
				const next = [...saved.filter((op) => !ids.has(op.id) || adopted.has(op.id)), ...ours];
				if (next.length > 0) {
					store.put(next, key);
				} else {
					store.delete(key);
				}
				if (finished.length > 0) {
					// Ids are UUIDv7, so sorted by when the ops were made.
					const all = [...new Set([...done, ...finished])].sort();
					store.put(all.slice(-MAX_DONE), doneKey(key));
				}
			};
		};
		transaction.oncomplete = () => {
			for (const id of finished) {
				known.delete(id);
			}
			resolve();
		};
		transaction.onerror = () => reject(transaction.error);
		transaction.onabort = () => reject(transaction.error);
	});
}

/** Both lists as one, older ops of the same note first: the queue lets a later op
 *  replace an earlier one. Ids (UUIDv7) are in the order the ops were made;
 *  `enqueuedAt` is not, as a page load and a connection move it forward. */
function inOrder(old: readonly CrdtOp[], ours: readonly CrdtOp[]): CrdtOp[] {
	const oursById = new Map(ours.map((op) => [op.docId, op.id]));
	const isNewer = (op: CrdtOp) => op.id > (oursById.get(op.docId) ?? op.id);
	return [...old.filter((op) => !isNewer(op)), ...ours, ...old.filter(isNewer)];
}

/** Move an earlier version's list into ours, in ONE transaction. */
function adoptOldList(db: IDBDatabase, oldKey: string, key: string): Promise<void> {
	return new Promise((resolve, reject) => {
		const transaction = db.transaction(STORE, "readwrite");
		const store = transaction.objectStore(STORE);
		const old = store.get(oldKey);
		old.onsuccess = () => {
			const ops = savedOps(old.result);
			if (ops.length === 0) {
				return;
			}
			const ours = store.get(key);
			ours.onsuccess = () => {
				const saved = savedOps(ours.result);
				const ids = new Set(saved.map((op) => op.id));
				store.put(
					inOrder(
						ops.filter((op) => !ids.has(op.id)),
						saved,
					),
					key,
				);
				store.delete(oldKey);
			};
		};
		transaction.oncomplete = () => resolve();
		transaction.onerror = () => reject(transaction.error);
		transaction.onabort = () => reject(transaction.error);
	});
}

/** Every op saved in this browser, of all vaults and tabs, by the list it is in.
 *  Null if that cannot be read, which is not the same as none. */
function allSavedOps(): Promise<{ key: string; op: CrdtOp }[] | null> {
	if (typeof indexedDB === "undefined") {
		return Promise.resolve([]); // nothing can be saved here
	}
	const read = withDb<{ key: string; op: CrdtOp }[] | null>(null, async (db) => {
		const store = db.transaction(STORE, "readonly").objectStore(STORE);
		const [keys, lists] = await Promise.all([
			idbAnswer(() => store.getAllKeys()),
			idbAnswer<unknown[]>(() => store.getAll()),
		]);
		// The lists of finished ops hold ids only.
		return lists.flatMap((list, i) =>
			savedOps(list)
				.filter((op) => typeof op === "object")
				.map((op) => ({ key: String(keys[i]), op })),
		);
	});
	return answerOr(read, null);
}

/** What `userId` has saved here, in any vault. Null if unknown: the list cannot be
 *  read, or it is not known who `userId` is while somebody has something saved. */
export async function savedOpsOf(userId: string | undefined): Promise<CrdtOp[] | null> {
	const all = await allSavedOps();
	if (all === null || (userId === undefined && all.length > 0)) {
		return null;
	}
	return all
		.filter(({ key }) => key.startsWith(`v2:${userId}:`) || key.startsWith(`${userId}:`))
		.map(({ op }) => op);
}

/** Whether some saved queue holds the create of this note: the server does not
 *  have it because it was never sent. */
export async function isUnsentNote(noteId: string): Promise<boolean> {
	const all = await allSavedOps();
	return all?.some(({ op }) => op.docId === noteId && makesNote(op)) ?? false;
}

/** A load/save target for the queue's persisted op list. */
export interface Persister {
	load(): Promise<CrdtOp[]>;
	/** Replace the ops this persister loaded or saved before with `ops`. */
	save(ops: CrdtOp[]): Promise<void>;
	/** `done`: a tab got the answer for this op, replaced or dropped it. `missing`:
	 *  neither that nor saved, so the store was lost or never took it. */
	find(opId: string): Promise<"done" | "saved" | "missing">;
	/** The app wiped the store since `renew` or the start (sign-out, other account,
	 *  in any tab). What was queued before must not be sent, and is not saved. */
	ended(): boolean;
	/** The user goes on working here after `ended`: ops from now on count. */
	renew(): void;
	/** What is saved for a note now, by any tab. From here on it is ours too. */
	adopt(docId: string): Promise<CrdtOp | undefined>;
	clear(): Promise<void>;
}

/**
 * Build a Persister scoped to one (userId, vaultId) — its own key in the shared
 * store, so switching vault / user reads a different queue and never bleeds ops
 * across contexts.
 */
export function createIndexedDbPersister(userId: string, vaultId: string): Persister {
	// Earlier versions kept the list under `user:vault`, wrote it whole and read
	// every op but a create as a delete. A tab of one can still be open, so this
	// format has its own key.
	const oldKey = `${userId}:${vaultId}`;
	const key = `v2:${oldKey}`;
	/** Every op this tab has loaded or saved. */
	const known = new Set<string>();
	let wiped = wipeMark();
	const ended = () => wipeMark() !== null && wipeMark() !== wiped;
	/** For each save not finished: the ops taken over since it was asked for. */
	const adoptedSince = new Set<Set<string>>();
	// One save at a time, so each sees what the one before it wrote.
	let saving: Promise<void> = Promise.resolve();
	const read = async (db: IDBDatabase) =>
		savedOps(await tx<unknown>(db, "readonly", (s) => s.get(key)));
	return {
		load(): Promise<CrdtOp[]> {
			return withDb<CrdtOp[]>([], async (db) => {
				try {
					await adoptOldList(db, oldKey, key);
				} catch (err) {
					// Both lists are as they were. Ours still counts, and the next load
					// tries again.
					rlog().warn("crdt", `earlier op list not taken over: ${String(err)}`);
				}
				const ops = await read(db);
				for (const op of ops) {
					known.add(op.id);
				}
				return ops;
			});
		},
		find(opId: string) {
			const look = async () => {
				await saving;
				return await withDb<"done" | "saved" | "missing">("saved", async (db) => {
					if ((await read(db)).some((op) => op.id === opId)) {
						return "saved";
					}
					// Read last: an op leaves the list and is noted here in one step.
					const done = doneIds(await tx<unknown>(db, "readonly", (s) => s.get(doneKey(key))));
					return done.includes(opId) ? "done" : "missing";
				});
			};
			return answerOr(look(), "saved"); // then it is sent, after the late check
		},
		ended,
		renew() {
			wiped = wipeMark();
			known.clear();
		},
		async adopt(docId: string): Promise<CrdtOp | undefined> {
			const ops = await answerOr(withDb<CrdtOp[]>([], read), []);
			const op = ops.find((o) => o.docId === docId);
			if (op) {
				known.add(op.id);
				for (const adopted of adoptedSince) {
					adopted.add(op.id);
				}
			}
			return op;
		},
		save(ops: CrdtOp[]): Promise<void> {
			const adopted = new Set<string>();
			adoptedSince.add(adopted);
			saving = saving
				.then(() =>
					withDb<void>(undefined, async (db) => {
						if (ended()) {
							return;
						}
						await merge(db, key, known, ops, adopted);
						for (const op of ops) {
							known.add(op.id);
						}
					}),
				)
				.finally(() => adoptedSince.delete(adopted));
			return saving;
		},
		clear(): Promise<void> {
			return withDb<void>(undefined, async (db) => {
				await tx(db, "readwrite", (s) => s.delete(key));
			});
		},
	};
}

/** Exported so the sign-out wipe can name it. It sits outside CRDT_IDB_PREFIX
 *  ("engram-crdt/") by one character, so the prefix sweep never matched it and
 *  queued ops — which carry note paths — survived sign-out. */
export const QUEUE_DB_NAME = DB_NAME;
