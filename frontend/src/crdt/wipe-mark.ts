/**
 * Tells every tab that the app wiped its local stores on purpose (sign-out, other
 * account). Without it a tab cannot tell that from a browser that lost the data,
 * where what the tab still holds has to be saved and sent again.
 *
 * localStorage: all tabs read it, at once. Where a browser blocks it, IndexedDB is
 * blocked too. Holds a random value, nothing about the account.
 */
const WIPE_KEY = "engram-crdt-wiped";

export function wipeMark(): string | null {
	try {
		return globalThis.localStorage?.getItem(WIPE_KEY) ?? null;
	} catch {
		return null;
	}
}

export function markWiped(): void {
	try {
		globalThis.localStorage?.setItem(WIPE_KEY, `${Date.now()}-${Math.random()}`);
	} catch {
		// see above
	}
}
