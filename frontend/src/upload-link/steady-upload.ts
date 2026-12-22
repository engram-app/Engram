import { sleep } from "@/api/backoff";
import { ApiError } from "@/api/client";
import { isLost } from "./link-failure";

const TRIES = 5;
const FIRST_WAIT_MS = 1000;
const MAX_WAIT_MS = 30_000;

const ready = () => navigator.onLine && document.visibilityState === "visible";

/** Resolves once the page is online and visible: a phone cuts connections in
 *  the background, so a try from there only uses one up. */
function whenReady(): Promise<void> {
	return new Promise((resolve) => {
		const check = () => {
			if (ready()) {
				window.removeEventListener("online", check);
				document.removeEventListener("visibilitychange", check);
				resolve();
			}
		};
		window.addEventListener("online", check);
		document.addEventListener("visibilitychange", check);
		check();
	});
}

interface SteadyOpts {
	/** How often `send` runs at most. */
	tries?: number;
	/** True when a wait starts, false when the next try does. */
	onWait?: (waiting: boolean) => void;
}

/** Runs `send`, and again (with backoff) while the connection is what fails.
 *  Any other error, and the last try's, is thrown. */
async function steadily<T>(send: () => Promise<T>, opts: SteadyOpts = {}): Promise<T> {
	const { tries = TRIES, onWait } = opts;
	for (let n = 1; ; n++) {
		try {
			return await send();
		} catch (e) {
			if (n >= tries || !isLost(e)) {
				throw e;
			}
			onWait?.(true);
			const asked = e instanceof ApiError ? (e.retryAfterS ?? 0) * 1000 : 0;
			await sleep(Math.min(Math.max(asked, FIRST_WAIT_MS * 2 ** (n - 1)), MAX_WAIT_MS));
			await whenReady();
			onWait?.(false);
		}
	}
}

export { steadily };
