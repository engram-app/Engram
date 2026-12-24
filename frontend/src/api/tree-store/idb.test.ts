import { expect, it } from "vitest";
import { IdbTreeStore, MAX_LOOSE, TREE_IDB_PREFIX } from "./idb";
import type { FolderRow } from "./rows";
import type { SyncState } from "./sync";

const row = (id: string, name = id): FolderRow => ({ kind: "folder", id, name, parent_id: null });
const state = (since: number, walking = false): SyncState => ({
	version: 1,
	since,
	changes: null,
	walk: walking ? { cursor: "p2", head: 1, gen: 1 } : null,
	walkedAt: walking ? null : 1,
	gen: 1,
});
const open = async (vault: string) => (await IdbTreeStore.open(vault)) as IdbTreeStore;

/** How many records the browser holds for the rows. */
function records(vault: string): Promise<number> {
	return new Promise((resolve, reject) => {
		const req = indexedDB.open(TREE_IDB_PREFIX + vault);
		req.onerror = () => reject(req.error);
		req.onsuccess = () => {
			const db = req.result;
			const count = db.transaction("log").objectStore("log").count();
			count.onsuccess = () => {
				db.close();
				resolve(count.result);
			};
		};
	});
}

it("stores a page as one record, and an empty reply as none", async () => {
	const store = await open("one");
	const put = Array.from({ length: 500 }, (_, i) => row(`f${i}`));
	await store.write({ put, gen: 1, drop: [], dropOlder: true, state: state(1) });
	await store.write({ put: [], gen: 1, drop: [], dropOlder: false, state: state(2) });
	expect(await records("one")).toBe(1);
	expect(await store.rows()).toHaveLength(500);
	expect((await store.state())?.since).toBe(2);
});

it("packs many small changes without changing what they say", async () => {
	const store = await open("many");
	const put = Array.from({ length: 700 }, (_, i) => row(`f${i}`));
	await store.write({ put, gen: 1, drop: [], dropOlder: true, state: state(0) });
	const expected = new Map(put.map((r) => [r.id, r]));
	for (let i = 1; i <= MAX_LOOSE + 1; i++) {
		const changed = row(`f${i}`, `new ${i}`);
		const gone = `f${i + 300}`;
		expected.set(changed.id, changed);
		expected.delete(gone);
		await store.write({
			put: [changed],
			gen: 1,
			drop: [gone],
			dropOlder: false,
			state: state(i),
		});
	}
	expect(await records("many")).toBe(1);
	const byId = (a: { id: string }, b: { id: string }) => a.id.localeCompare(b.id);
	expect((await store.rows()).sort(byId)).toEqual([...expected.values()].sort(byId));
	expect((await store.state())?.since).toBe(MAX_LOOSE + 1);
});

it("does not pack during a walk, whose records are told apart by it", async () => {
	const store = await open("walk");
	for (let i = 0; i <= MAX_LOOSE + 1; i++) {
		await store.write({
			put: [row(`f${i}`)],
			gen: 1,
			drop: [],
			dropOlder: false,
			state: state(0, true),
		});
	}
	expect(await records("walk")).toBe(MAX_LOOSE + 2);
});

it("starts over from a copy of the first version", async () => {
	await new Promise<void>((resolve) => {
		const req = indexedDB.open(`${TREE_IDB_PREFIX}old`, 1);
		req.onupgradeneeded = () => {
			req.result.createObjectStore("rows", { keyPath: "id" });
			req.result.createObjectStore("meta").put(state(9), "state");
		};
		req.onsuccess = () => {
			req.result.close();
			resolve();
		};
	});
	const store = await open("old");
	expect(await store.state()).toBeNull();
	expect(await store.rows()).toEqual([]);
});

it("packing by a tab without locks keeps the rows of another tab's walk", async () => {
	const a = await open("two-tabs");
	const b = await open("two-tabs");
	const walking: SyncState = {
		...state(1),
		gen: 2,
		walk: { cursor: "p2", head: 9, gen: 2 },
	};
	const one = { drop: [], gen: 1, dropOlder: false };
	await a.write({ ...one, put: [row("x"), row("y"), row("z")], dropOlder: true, state: state(1) });
	for (let i = 0; i < MAX_LOOSE; i++) {
		await a.write({ ...one, put: [row("x")], state: state(i) });
	}
	const two = { drop: [], gen: 2 };
	await b.write({ ...two, put: [row("x"), row("y")], dropOlder: false, state: walking });
	// Asked for before the walk began, stored after its first page.
	await a.write({ ...one, put: [row("x")], state: state(9) });
	await b.write({ ...two, put: [row("z")], dropOlder: true, state: { ...state(9), gen: 2 } });
	expect((await b.rows()).map((r) => r.id).sort()).toEqual(["x", "y", "z"]);
});
