import type { IndexeddbPersistence } from "y-indexeddb";
import { within } from "@/lib/within";

/** How long something that opened too late is kept for the next try: longer than the
 *  30 s at most between two tries. */
const KEEP_MS = 60_000;

interface Opening<T> {
	value: Promise<T>;
	landed: boolean;
	users: number;
	/** Somebody gave up waiting. */
	overdue: boolean;
	expiry?: ReturnType<typeof setTimeout>;
}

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

/** Resolves when the stored note is loaded. y-indexeddb's `whenSynced` never settles
 *  if the open fails; only its `_db` promise tells. */
export async function loaded(persistence: IndexeddbPersistence): Promise<void> {
	const failed = persistence._db.then(
		() => new Promise<never>(() => undefined),
		(err: unknown) => Promise.reject(new LocalStoreError(err)),
	);
	await Promise.race([persistence.whenSynced, failed]);
}

/** Waits at most `STORE_WAIT_MS` for something to open and be used. What opens too late
 *  is kept for the next try, so a store that is slow every time is still read. Until
 *  then a try is refused at once, so it holds the op queue up one time only. */
export class SlowOpenings<T> {
	private readonly byKey = new Map<string, Opening<T>>();
	private readonly close: (value: T) => void;
	private readonly refusal: (why: string) => Error;

	constructor(
		close: (value: T) => void,
		refusal: (why: string) => Error = (why) => new LocalStoreError(why),
	) {
		this.close = close;
		this.refusal = refusal;
	}

	/** `use` is not started once the wait is over. */
	use<R>(
		key: string,
		open: () => Promise<T>,
		use: (value: T) => R | Promise<R>,
		ms = STORE_WAIT_MS,
	): Promise<R> {
		const opening = this.byKey.get(key) ?? this.start(key, open());
		if (opening.overdue && !opening.landed) {
			return Promise.reject(this.refusal("still no answer"));
		}
		clearTimeout(opening.expiry);
		opening.users += 1;
		let late = false;
		const used = opening.value.then((value) => {
			if (late) {
				throw this.refusal("no answer");
			}
			return use(value);
		});
		return within(used, ms, () => {
			late = true;
			opening.overdue = true;
			return this.refusal("no answer");
		}).finally(() => {
			opening.users -= 1;
			if (late) {
				this.keep(key, opening);
			} else if (opening.users === 0) {
				this.drop(key, opening);
			}
		});
	}

	/** Forget what is kept or still opening: it is out of date. */
	drop(key: string, opening = this.byKey.get(key)): void {
		if (opening && this.byKey.get(key) === opening) {
			clearTimeout(opening.expiry);
			this.byKey.delete(key);
			opening.value.then(this.close, () => undefined);
		}
	}

	clear(): void {
		for (const key of [...this.byKey.keys()]) {
			this.drop(key);
		}
	}

	private start(key: string, value: Promise<T>): Opening<T> {
		const opening: Opening<T> = { value, landed: false, users: 0, overdue: false };
		this.byKey.set(key, opening);
		value.then(
			() => {
				opening.landed = true;
				this.keep(key, opening);
			},
			() => this.drop(key, opening), // the next try opens it again
		);
		return opening;
	}

	private keep(key: string, opening: Opening<T>): void {
		if (opening.landed && opening.users === 0 && this.byKey.get(key) === opening) {
			clearTimeout(opening.expiry);
			opening.expiry = setTimeout(() => this.drop(key, opening), KEEP_MS);
		}
	}
}
