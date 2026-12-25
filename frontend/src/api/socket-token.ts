// A just-refused token can come back from Clerk's cache when the browser clock
// runs behind the server (prod 2026-10-17: one tab replayed an expired token
// 14x in 70 s), so a refused socket mints past the cache. At most once per
// FORCED_MINT_INTERVAL_MS: in a backend outage every retry errors, and a forced
// mint per retry would hit Clerk from every open tab every ~5 s.
const FORCED_MINT_INTERVAL_MS = 30_000;

export type GetToken = (opts?: { skipCache?: boolean }) => Promise<string | null>;

/** The login token of one socket, kept fresh across that socket's reconnects. */
export interface SocketToken {
	/** What the next connect attempt sends. */
	current: () => string;
	/**
	 * Mints a token with `getToken` and makes it current. False when a request
	 * started later already answered: its token is newer, so this one is dropped.
	 * Keeps the previous token when there is none to mint. Rejects if the mint does.
	 */
	renew: (getToken: GetToken, opts?: { skipCache?: boolean }) => Promise<boolean>;
	/** Renews after a refused attempt. One at a time; never rejects. */
	refreshAfterError: () => Promise<void>;
}

/**
 * Clerk session tokens live 60 s, so any reconnect later than that needs a new
 * one. Phoenix re-reads `current()` on every attempt but never mints, and the
 * wake triggers (focus/online/visibility) do not fire on an unattended tab, so
 * `createUserSocket` calls `refreshAfterError` on every failed attempt.
 */
export function createSocketToken(getToken: GetToken, initial: string): SocketToken {
	let token = initial;
	let lastRequest = 0;
	let lastApplied = 0;
	// Monotonic times: a browser clock set back must not stall refreshes.
	let refreshing: { startedAt: number } | null = null;
	let lastForcedMintAt = Number.NEGATIVE_INFINITY;

	const renew: SocketToken["renew"] = async (mint, opts) => {
		lastRequest += 1;
		const request = lastRequest;
		const minted = await mint(opts);
		if (request < lastApplied) {
			return false;
		}
		if (minted) {
			token = minted;
			lastApplied = request;
		}
		return true;
	};

	const refreshAfterError = async () => {
		const now = performance.now();
		// A request that never settles must not block refreshes for good. Given up
		// on after the forced-mint interval, so the next try always skips the
		// cache, which can hold the request that is stuck.
		if (refreshing && now - refreshing.startedAt < FORCED_MINT_INTERVAL_MS) {
			return;
		}
		const refresh = { startedAt: now };
		refreshing = refresh;
		const skipCache = now - lastForcedMintAt >= FORCED_MINT_INTERVAL_MS;
		if (skipCache) {
			lastForcedMintAt = now;
		}
		try {
			await renew(getToken, { skipCache });
		} catch {
			// Clerk can't mint right now (session refresh failing, network down).
			// The next failed attempt tries again.
		} finally {
			// One that was given up on must not clear its successor.
			if (refreshing === refresh) {
				refreshing = null;
			}
		}
	};

	return { current: () => token, renew, refreshAfterError };
}
