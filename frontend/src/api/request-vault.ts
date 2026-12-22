import { getActiveVaultId } from "./active-vault";

let pinned: string | null = null;

/** Run `fn` with its requests addressed to `vaultId`, whatever vault is active
 *  (null: no change).
 *  Covers only the synchronous part of `fn`: after an `await`, pin again. */
export function withVault<T>(vaultId: string | null, fn: () => T): T {
	const before = pinned;
	pinned = vaultId ?? before;
	try {
		return fn();
	} finally {
		pinned = before;
	}
}

/** The vault a request made right now is for. Read it before the first await. */
export function requestVaultId(): string | null {
	return pinned ?? getActiveVaultId();
}
