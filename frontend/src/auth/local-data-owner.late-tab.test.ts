import "fake-indexeddb/auto";
import { act, renderHook } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { rememberCrdtDb } from "../crdt/idb-registry";
import { wipeMark } from "../crdt/wipe-mark";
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

const LATE_LIMIT_MS = 15_000;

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
