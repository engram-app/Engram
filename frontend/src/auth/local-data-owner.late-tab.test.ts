import "fake-indexeddb/auto";
import { act, renderHook } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { rememberCrdtDb } from "../crdt/idb-registry";
import { wipeMark } from "../crdt/wipe-mark";
import { claimLocalData } from "./local-data-owner";
import { useWipeCrdtOnUserChange } from "./use-wipe-crdt-on-user-change";

// u2 signs in through tab B. Tab A still has u1 and notices late, when B's wipe
// has failed, never got the lock, or is still running.

vi.mock("./clear-http-cache", () => ({ clearHttpCache: () => {} }));
// The tabs here share one module. A real second tab's list is not emptied by the
// other's wipe.
vi.mock("../crdt/idb-registry", async (original) => ({
	...(await original<typeof import("../crdt/idb-registry")>()),
	forgetCrdtDbs: () => {},
}));

const LATE_LIMIT_MS = 20_000;
const OWNER = "engram-local-owner";

const store = (name: string) =>
	new Promise<void>((resolve) => {
		const req = indexedDB.open(name, 1);
		req.onsuccess = () => {
			req.result.close();
			resolve();
		};
	});
const stored = async () => (await indexedDB.databases()).map((d) => d.name);
const tab = (id: string | undefined) =>
	renderHook(({ id: user }: { id: string | undefined }) => useWipeCrdtOnUserChange(user), {
		initialProps: { id },
	});
const wait = (ms: number) => act(() => new Promise<void>((resolve) => setTimeout(resolve, ms)));

const deleteDatabase = indexedDB.deleteDatabase.bind(indexedDB);
type Handlers = Record<string, (() => void) | undefined>;
const mockDeletes = (answer: (name: string, req: Handlers) => void) =>
	vi.spyOn(indexedDB, "deleteDatabase").mockImplementation((name) => {
		const req: Handlers = {};
		answer(name, req);
		return req as unknown as IDBOpenDBRequest;
	});

let held: Promise<void> = Promise.resolve();

/** One holder at a time; a waiting request ends when its signal aborts. */
async function request(_: string, { signal }: LockOptions, run: () => Promise<void>) {
	const before = held;
	let free = () => {};
	held = new Promise((resolve) => {
		free = resolve;
	});
	try {
		await Promise.race([
			before,
			new Promise((_ok, no) => {
				signal?.addEventListener("abort", () => no(signal.reason));
			}),
		]);
	} catch (e) {
		before.then(free);
		throw e;
	}
	try {
		await run();
	} finally {
		free();
	}
}

beforeEach(async () => {
	window.localStorage.clear();
	held = Promise.resolve();
	for (const name of await stored()) {
		deleteDatabase(name ?? "");
	}
	vi.stubGlobal("navigator", { locks: { request } });
	vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => {
	vi.unstubAllGlobals();
	vi.restoreAllMocks();
});

it("keeps the new user's edits when the wipe had failed", async () => {
	const a = tab("u1");
	await store("engram-crdt/v1/u1-note");
	const deletes = mockDeletes((_name, req) => queueMicrotask(() => req.onerror?.()));
	const b = tab("u2");
	await wait(50);
	deletes.mockRestore();
	expect(b.result.current).toBe(true);

	await store("engram-crdt/v2/u2-unsent");
	const mark = wipeMark();
	a.rerender({ id: undefined });
	await wait(200);
	expect(wipeMark()).toBe(mark); // or tab B drops its queued ops
	expect(await stored()).toContain("engram-crdt/v2/u2-unsent");
});

it(
	"keeps the new user's edits when the wipe never got the lock",
	async () => {
		const a = tab("u1");
		let free = () => {};
		held = new Promise((resolve) => {
			free = resolve;
		});
		const b = tab("u2");
		await wait(5200);
		expect(b.result.current).toBe(true);

		free();
		await store("engram-crdt/v2/u2-unsent");
		const mark = wipeMark();
		a.rerender({ id: undefined });
		await wait(200);
		expect(wipeMark()).toBe(mark);
		expect(await stored()).toContain("engram-crdt/v2/u2-unsent");
	},
	LATE_LIMIT_MS,
);

it.each([[undefined], ["u2"]])(
	"deletes what the old tab stored during the wipe, going to %s",
	async (next) => {
		const a = tab("u1");
		await store("engram-crdt/v1/u1-note");
		let go = () => {};
		const gate = new Promise<void>((resolve) => {
			go = resolve;
		});
		const deletes = mockDeletes((name, req) => {
			gate.then(() => {
				deleteDatabase(name).onsuccess = () => req.onsuccess?.();
			});
		});
		const b = tab("u2");
		await wait(30);
		const late = `engram-crdt/v1/u1-late-${next}`;
		rememberCrdtDb(late);
		await store(late);
		a.rerender({ id: next });
		await wait(30);
		go();
		await wait(300);
		deletes.mockRestore();
		expect(b.result.current).toBe(true);
		expect(await stored()).toEqual([]);
	},
	LATE_LIMIT_MS,
);

const failDeletes = () => mockDeletes((_name, req) => queueMicrotask(() => req.onerror?.()));

/** Deletes that finish when the test says so. */
function slowDeletes() {
	let go = () => {};
	const gate = new Promise<void>((resolve) => {
		go = resolve;
	});
	const deletes = mockDeletes((name, req) => {
		gate.then(() => {
			deleteDatabase(name).onsuccess = () => req.onsuccess?.();
		});
	});
	return { finish: () => go(), restore: () => deletes.mockRestore() };
}

it.each([[["u2"]], [[undefined, "u2"]]])(
	"keeps the new user's edits after a failed wipe when the old tab goes to %j",
	async (steps) => {
		const a = tab("u1");
		await store("engram-crdt/v1/u1-note");
		const deletes = failDeletes();
		tab("u2");
		await wait(50);
		deletes.mockRestore();
		await store("engram-crdt/v2/u2-unsent");
		const mark = wipeMark();
		for (const id of steps) {
			a.rerender({ id });
			await wait(100);
		}
		expect(wipeMark()).toBe(mark);
		expect(await stored()).toContain("engram-crdt/v2/u2-unsent");
		expect(a.result.current).toBe(true);
	},
);

it(
	"does not name the wrong owner when a slow wipe ends after a change of user",
	async () => {
		tab("u1").unmount();
		await store("engram-crdt/v1/u1-note");
		const slow = slowDeletes();
		const page = tab("u2");
		await wait(5200);
		page.rerender({ id: undefined });
		await wait(20);
		page.rerender({ id: "u3" });
		await wait(5200);
		expect(page.result.current).toBe(true);
		await store("engram-crdt/v3/u3-note");
		slow.finish();
		await wait(200);
		slow.restore();
		page.unmount();

		const back = tab("u2");
		expect(back.result.current).toBe(false);
		await wait(200);
		expect(await stored()).not.toContain("engram-crdt/v3/u3-note");
	},
	LATE_LIMIT_MS,
);

// Signed out before and after the app stopped waiting for the wipe.
it.each([[50], [5200]])(
	"deletes a user's notes who signs out %i ms into a slow wipe",
	async (ms) => {
		tab("u1").unmount();
		await store("engram-crdt/v1/u1-note");
		const slow = slowDeletes();
		const page = tab("u2");
		await wait(ms);
		await store("engram-crdt/v2/u2-note");
		page.rerender({ id: undefined });
		await wait(5200 - ms + 50);
		slow.finish();
		await wait(300);
		slow.restore();
		expect(window.localStorage.getItem(OWNER)).toBe("signed-out");
		tab("u3");
		await wait(200);
		expect(await stored()).toEqual([]);
	},
	LATE_LIMIT_MS,
);

it(
	"deletes what the old tab stored when it gave up waiting for the other's wipe",
	async () => {
		const a = tab("u1");
		await store("engram-crdt/v1/u1-note");
		const slow = slowDeletes();
		tab("u2");
		await wait(30);
		rememberCrdtDb("engram-crdt/v1/u1-late");
		await store("engram-crdt/v1/u1-late");
		a.rerender({ id: "u2" });
		await wait(5300);
		slow.finish();
		await wait(300);
		slow.restore();
		expect(await stored()).toEqual([]);
	},
	LATE_LIMIT_MS,
);

it("keeps a wipe due when the old tab cannot delete its own data", async () => {
	const a = tab("u1");
	tab("u2");
	await wait(50);
	rememberCrdtDb("engram-crdt/v1/u1-late");
	const deletes = failDeletes();
	a.rerender({ id: undefined });
	await wait(50);
	deletes.mockRestore();
	expect(claimLocalData("u2", undefined)).toBe(false);
});
