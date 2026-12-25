import { wipeCrdtIndexedDb, wipeDbsOpenedHere } from "../crdt/idb-wipe";
import { hash } from "../i18n/core/core";
import { clearRecent } from "../layout/recent-searches";
import { within } from "../lib/within";
import { clearHttpCache } from "./clear-http-cache";

/**
 * Whose data this browser's local stores hold. Kept in localStorage because a
 * page load starts with no memory of who was here: someone who closes the tab
 * and whose session then ends never signs out, and the next person to sign in
 * would get their notes on disk (#3352).
 */
const OWNER_KEY = "engram-local-owner";
const LOCK = "engram-local-owner";
/** On record from sign-out to the next sign-in, which deletes again: another
 *  tab may have stored something meanwhile, or the delete not have finished. */
const LEFT = "signed-out";
/** The app waits for the wipe, but not forever: some browsers never answer. */
const WIPE_WAIT_MS = 5000;

/** Not the id itself: self-host passes an email, and the next person can read this. */
const mark = (userId: string): string => hash(userId);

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
 *  has already stored through the first. For the same reason a wipe that has not
 *  started in time does not start later: the next page load does it. */
function locked(run: () => Promise<void>): Promise<void> {
	const locks = globalThis.navigator?.locks;
	return locks ? locks.request(LOCK, { signal: AbortSignal.timeout(WIPE_WAIT_MS) }, run) : run();
}

/** Synchronous first: the wipe is async, and must not keep the words if it throws. */
async function wipe(): Promise<void> {
	clearRecent();
	await wipeCrdtIndexedDb();
}

/** Another tab has taken over for the next user: delete what this page stored for
 *  the last one, and leave that tab's alone. */
function dropPageData(): void {
	clearRecent();
	wipeDbsOpenedHere().catch((e) => {
		console.warn("Local data wipe failed", e);
		writeOwner(LEFT); // the next page load deletes it all
	});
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
	if (previous !== undefined) {
		dropPageData();
	}
	writeOwner(mark(userId));
	return true;
}

/** Delete the last user's data and record `userId` as the owner. Settles within
 *  `WIPE_WAIT_MS`. A wipe that failed or ran over leaves `LEFT` on record, so the
 *  next page load tries again. */
export async function takeOverLocalData(userId: string): Promise<void> {
	const work = locked(async () => {
		if (readOwner() === mark(userId)) {
			return; // another tab did it
		}
		writeOwner(LEFT);
		clearHttpCache(); // holds the last user's file names; needs this user's token
		await wipe();
		writeOwner(mark(userId));
	});
	try {
		await within(work, WIPE_WAIT_MS, () => new Error("still running"));
	} catch (e) {
		console.warn("Local data wipe failed", e);
	}
}

/** `userId` signed out: delete the data, unless it is someone else's by now. */
export function dropLocalData(userId: string): void {
	if (readOwner() !== LEFT && holdsOthersData(userId)) {
		dropPageData();
		return;
	}
	clearRecent();
	writeOwner(LEFT);
	locked(async () => {
		const owner = readOwner();
		if (owner === LEFT || owner === null) {
			await wipe();
		}
	}).catch((e) => console.warn("Local data wipe failed", e));
}
