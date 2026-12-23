import type { IndexeddbPersistence } from "y-indexeddb";
import { within } from "@/lib/within";

/** This browser could not read its own copy of a note. Says nothing about the server. */
export class LocalStoreError extends Error {
	constructor(cause: unknown) {
		super(`local note store: ${cause instanceof Error ? cause.message : String(cause)}`, { cause });
		this.name = "LocalStoreError";
	}
}

/** How long the op queue waits for a note's local store. A failed open is reported at
 *  once; this is for one that says nothing, e.g. while it is blocked. */
export const STORE_WAIT_MS = 5000;

export function withinStoreWait<T>(read: Promise<T>, ms = STORE_WAIT_MS): Promise<T> {
	return within(read, ms, () => new LocalStoreError("no answer"));
}

/** Resolves when the stored note is loaded. y-indexeddb's `whenSynced` never settles
 *  if the open fails; only its `_db` promise tells. */
export async function loaded(persistence: IndexeddbPersistence): Promise<void> {
	const failed = persistence._db.then(
		() => new Promise<never>(() => undefined),
		(err: unknown) => Promise.reject(new LocalStoreError(err)),
	);
	await Promise.race([persistence.whenSynced, failed]);
}

/** One read per key at a time. A retry of a read that is already overdue is refused
 *  at once, so a store that says nothing holds the op queue up one time only. */
export class StoreReads<T> {
	private readonly running = new Map<string, { result: Promise<T>; overdue: boolean }>();

	read(key: string, start: () => Promise<T>): Promise<T> {
		const waiting = this.running.get(key);
		if (waiting?.overdue) {
			return Promise.reject(new LocalStoreError("still no answer"));
		}
		const run = waiting ?? { result: start(), overdue: false };
		if (!waiting) {
			this.running.set(key, run);
			const done = () => {
				if (this.running.get(key) === run) {
					this.running.delete(key);
				}
			};
			run.result.then(done, done);
		}
		return withinStoreWait(run.result).catch((err: unknown) => {
			run.overdue = true; // only matters while it still runs
			throw err;
		});
	}

	clear(): void {
		this.running.clear();
	}
}
