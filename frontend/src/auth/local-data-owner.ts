import { wipeCrdtIndexedDb } from "../crdt/idb-wipe";
import { clearRecent } from "../layout/recent-searches";
import { within } from "../lib/within";

/**
 * Whose data this browser's local stores hold. Kept in localStorage because a
 * page load starts with no memory of who was here: someone who closes the tab
 * and whose session then ends never signs out, and the next person to sign in
 * would get their notes on disk (#3352).
 */
const OWNER_KEY = "engram-local-owner";
const LOCK = "engram-local-owner";
/** On record from sign-out until the data is gone: nobody may use it as it is. */
const LEFT = "signed-out";
/** The app waits for the wipe, but not forever: some browsers never answer. */
const WIPE_WAIT_MS = 5000;

/** Not the id itself: self-host passes an email, and the next person can read this. */
function mark(userId: string): string {
	const PRIME = 4_294_967_291;
	let hash = 7;
	for (const char of userId) {
		hash = (hash * 131 + (char.codePointAt(0) ?? 0)) % PRIME;
	}
	return hash.toString(36);
}

function readOwner(): string | null {
	try {
		return globalThis.localStorage?.getItem(OWNER_KEY) ?? null;
	} catch {
		return null;
	}
}

function writeOwner(owner: string | null): void {
	try {
		if (owner === null) {
			globalThis.localStorage?.removeItem(OWNER_KEY);
		} else {
			globalThis.localStorage?.setItem(OWNER_KEY, owner);
		}
	} catch {
		// Blocked storage: only a change of user inside this page is seen then.
	}
}

/** One tab at a time: a second tab's late wipe would delete what the new user
 *  has already stored through the first. */
function locked(run: () => Promise<void>): Promise<void> {
	const locks = globalThis.navigator?.locks;
	return locks ? locks.request(LOCK, run) : run();
}

/** Synchronous first: the wipe is async, and must not keep the words if it throws. */
async function wipe(): Promise<void> {
	clearRecent();
	await wipeCrdtIndexedDb();
}

/** Whether the record names someone other than `userId`. */
export function holdsOthersData(userId: string): boolean {
	const owner = readOwner();
	return owner !== null && owner !== mark(userId);
}

/** Record `userId` as the owner, unless the stores hold someone else's data: then
 *  false, and `takeOverLocalData` has to come first. Data from before
 *  this record existed has no owner and is taken over: it is nearly always the
 *  same user's, and may hold edits they have not sent. */
export function claimLocalData(userId: string, previous: string | undefined): boolean {
	// `previous` covers a browser that blocks localStorage, where no record is kept.
	if (holdsOthersData(userId) || (readOwner() === null && previous !== undefined)) {
		return false;
	}
	writeOwner(mark(userId));
	return true;
}

/** Delete the last user's data and record `userId` as the owner. Settles within
 *  `WIPE_WAIT_MS`. A wipe that failed or ran over leaves the old owner on
 *  record, so the next page load tries again. */
export async function takeOverLocalData(userId: string): Promise<void> {
	const work = locked(async () => {
		if (readOwner() === mark(userId)) {
			return; // another tab did it
		}
		await wipe();
		writeOwner(mark(userId));
	});
	try {
		await within(work, WIPE_WAIT_MS, () => new Error("still running"));
	} catch (e) {
		console.warn("Local data wipe failed", e);
	}
}

/** Sign-out: delete the data. A page closed before the end leaves `LEFT` on
 *  record, so the next sign-in deletes the rest. */
export function dropLocalData(): void {
	clearRecent();
	writeOwner(LEFT);
	locked(async () => {
		if (readOwner() !== LEFT && readOwner() !== null) {
			return; // the next user is in, and wiped first
		}
		await wipe();
		if (readOwner() === LEFT) {
			writeOwner(null);
		}
	}).catch((e) => console.warn("Local data wipe failed", e));
}
