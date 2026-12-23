let current = new AbortController();

/** The account that started the work is no longer signed in. Named like any abort, so
 *  nothing retries it or falls back to another route. */
export class AccountEndedError extends Error {
	constructor() {
		super("the account changed");
		this.name = "AbortError";
	}
}

/** Aborted as soon as the account signed in right now signs out or changes. Take it when
 *  the user starts something, and give it to every request of that. */
export function accountSignal(): AbortSignal {
	return current.signal;
}

/** Stop what the signed-in account started: nothing of it may go out as the next one. */
export function endAccountWork(): void {
	current.abort(new AccountEndedError());
	current = new AbortController();
}

export function accountEnded(signal?: AbortSignal): boolean {
	return signal?.reason instanceof AccountEndedError;
}
