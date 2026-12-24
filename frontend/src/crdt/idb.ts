/**
 * The IndexedDB calls every store here makes: open a database, wait for a request.
 */

/** The database, or null when this browser has none to give: no IndexedDB (private
 *  mode), a refused or blocked open, or no answer within `waitMs` (absent: wait on).
 *  A handle that comes after null was given is closed, or it would block the
 *  sign-out wipe. */
export function openIdb(
	name: string,
	version: number,
	upgrade: (db: IDBDatabase) => void,
	waitMs?: number,
): Promise<IDBDatabase | null> {
	return new Promise((resolve) => {
		let answered = false;
		let timer: ReturnType<typeof setTimeout> | undefined;
		const answer = (db: IDBDatabase | null) => {
			if (answered) {
				db?.close();
				return;
			}
			answered = true;
			clearTimeout(timer);
			resolve(db);
		};
		try {
			const req = indexedDB.open(name, version);
			req.onupgradeneeded = () => upgrade(req.result);
			req.onsuccess = () => answer(req.result);
			req.onerror = () => answer(null);
			req.onblocked = () => answer(null);
		} catch {
			answer(null);
			return;
		}
		if (waitMs !== undefined) {
			timer = setTimeout(() => answer(null), waitMs);
		}
	});
}

/** What a request answers. Also rejects when starting it throws (a closed handle)
 *  or its transaction is aborted. */
export function idbAnswer<T>(start: () => IDBRequest<T>): Promise<T> {
	return new Promise((resolve, reject) => {
		const req = start();
		req.onsuccess = () => resolve(req.result);
		req.onerror = () => reject(req.error);
		const { transaction } = req;
		transaction?.addEventListener("abort", () => reject(transaction.error));
	});
}
