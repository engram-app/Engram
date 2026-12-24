import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { wipeCrdtIndexedDb } from "@/crdt/idb-wipe";
import { STORE_WAIT_MS } from "@/crdt/local-store";
import { ApiError } from "../client";
import type { VaultTree } from "../queries";
import { IdbTreeStore, TREE_IDB_PREFIX } from "./idb";
import { openWhileLoading, readTreeCopy } from "./read";

const { get } = vi.hoisted(() => ({ get: vi.fn() }));
vi.mock("../client", async () => ({
	...(await vi.importActual<typeof import("../client")>("../client")),
	api: { get },
}));

const VAULT = "v1";
const { signal } = new AbortController();
const note = (id: string) => ({
	id,
	name: `${id}.md`,
	parent_id: null,
	created_at: "s",
	updated_at: "s",
});
const reply = (over: object) => ({
	version: 1,
	head: 5,
	next: null,
	skipped: 0,
	folders: [],
	notes: [],
	attachments: [],
	...over,
});
const asked = () => get.mock.calls.map(([path]) => path);
const names = (tree: VaultTree) => tree.notes.map((n) => n.path).sort();
const progress = { wanted: vi.fn(), whole: vi.fn(), part: vi.fn() };
const paths = async () => names(await readTreeCopy(VAULT, signal, progress));

/** Two pages of one note each, then no changes. */
function serve(path: string) {
	if (path === "/vault/tree/children?ids=root") {
		return reply({ notes: [note("a")] });
	}
	if (path === "/vault/tree/page") {
		return reply({ notes: [note("a")], next: "p2" });
	}
	if (path === "/vault/tree/page?cursor=p2") {
		return reply({ notes: [note("b")] });
	}
	return reply({});
}

beforeEach(async () => {
	await wipeCrdtIndexedDb();
	get.mockReset();
	progress.whole.mockReset();
	progress.part.mockReset();
	// As the tree query: not wanted once something is shown.
	progress.wanted.mockReset();
	progress.wanted.mockImplementation(() => progress.whole.mock.calls.length === 0);
	get.mockImplementation(async (path: string) => serve(path));
});

afterEach(() => {
	vi.unstubAllGlobals();
	vi.useRealTimers();
});

it("reads the vault once, then only what changed", async () => {
	expect(await paths()).toEqual(["a.md", "b.md"]);
	expect(asked()).toEqual([
		"/vault/tree/children?ids=root",
		"/vault/tree/page",
		"/vault/tree/page?cursor=p2",
		"/vault/tree/changes?since=5",
	]);

	get.mockClear();
	get.mockResolvedValue(reply({ head: 7, notes: [{ id: "a", deleted: true }, note("c")] }));
	expect(await paths()).toEqual(["b.md", "c.md"]);
	expect(asked()).toEqual(["/vault/tree/changes?since=5"]);
});

it("walks again when the server cannot read a stored bookmark", async () => {
	get.mockResolvedValueOnce(reply({}));
	get.mockResolvedValueOnce(reply({ notes: [note("old")], next: "gone" }));
	get.mockRejectedValueOnce(new Error("offline"));
	await expect(paths()).rejects.toThrow("offline");

	get.mockRejectedValueOnce(new ApiError(400, "invalid_cursor"));
	expect(await paths()).toEqual(["a.md", "b.md"]);
});

it("keeps the copy in memory when IndexedDB does not work", async () => {
	vi.stubGlobal("indexedDB", undefined);
	expect(await paths()).toEqual(["a.md", "b.md"]);
	get.mockClear();
	expect(await paths()).toEqual(["a.md", "b.md"]);
	expect(asked()).toEqual(["/vault/tree/changes?since=5"]);
});

it("deletes the copy at sign-out", async () => {
	await paths();
	const name = TREE_IDB_PREFIX + VAULT;
	expect((await indexedDB.databases()).map((d) => d.name)).toContain(name);
	await wipeCrdtIndexedDb();
	expect((await indexedDB.databases()).map((d) => d.name)).not.toContain(name);
});

it("stores nothing that arrives after a sign-out", async () => {
	get.mockImplementationOnce(async () => {
		await wipeCrdtIndexedDb();
		return reply({ notes: [note("secret")] });
	});
	await expect(paths()).rejects.toThrow("signed out");
	expect(await paths()).toEqual(["a.md", "b.md"]);
});

it("shows a first load as it comes, and the last copy at once after that", async () => {
	await paths();
	expect(progress.part.mock.calls.map(([tree]) => names(tree))).toEqual([["a.md"], ["a.md"]]);
	expect(progress.whole).not.toHaveBeenCalled();

	progress.part.mockReset();
	get.mockRejectedValueOnce(new Error("offline"));
	await expect(paths()).rejects.toThrow("offline");
	expect(progress.whole.mock.calls.map(([tree]) => names(tree))).toEqual([["a.md", "b.md"]]);
	expect(progress.part).not.toHaveBeenCalled();
});

it("reads the copy once when nothing changed, again when something did", async () => {
	await paths();
	const rows = vi.spyOn(IdbTreeStore.prototype, "rows");
	const tree = await readTreeCopy(VAULT, signal, progress);
	expect(rows).toHaveBeenCalledTimes(1);
	expect(tree).toBe(progress.whole.mock.calls[0]?.[0]);

	progress.whole.mockReset();
	get.mockResolvedValue(reply({ head: 7, notes: [note("c")] }));
	expect(await paths()).toEqual(["a.md", "b.md", "c.md"]);
	expect(rows).toHaveBeenCalledTimes(3);
	rows.mockRestore();
});

it("shows the last copy while another tab holds the lock", async () => {
	await paths();
	vi.stubGlobal("navigator", { locks: { request: () => new Promise(() => undefined) } });
	get.mockClear();
	paths().catch(() => undefined);
	await vi.waitFor(() => expect(progress.whole).toHaveBeenCalled());
	expect(names(progress.whole.mock.calls[0]?.[0])).toEqual(["a.md", "b.md"]);
	expect(asked()).toEqual([]);
});

it("does not build the last copy when nobody waits for it", async () => {
	await paths();
	progress.wanted.mockReturnValue(false);
	expect(await paths()).toEqual(["a.md", "b.md"]);
	expect(progress.whole).not.toHaveBeenCalled();
});

it("uses the copy in memory when IndexedDB never answers", async () => {
	vi.useFakeTimers();
	const late = { onsuccess: () => undefined, result: { close: vi.fn() } };
	vi.stubGlobal("indexedDB", { open: () => late });
	const read = readTreeCopy("v-slow", signal, progress);
	await vi.advanceTimersByTimeAsync(STORE_WAIT_MS);
	expect(names(await read)).toEqual(["a.md", "b.md"]);

	late.onsuccess(); // too late to use, and open it would block the wipe
	expect(late.result.close).toHaveBeenCalled();
});

it("shows what is in a folder opened during the first load, ahead of the walk", async () => {
	const folder = (id: string, over = {}) => ({ id, name: id, parent_id: null, ...over });
	let finish: ((page: object) => void) | undefined;
	get.mockImplementation((path: string) => {
		if (path.endsWith("children?ids=root")) {
			return Promise.resolve(reply({ folders: [folder("f", { implied: true })] }));
		}
		if (path.endsWith("children?ids=f")) {
			return Promise.resolve(reply({ notes: [{ ...note("in"), parent_id: "f" }], next: "more" }));
		}
		if (path.endsWith("children?ids=f&cursor=more")) {
			return Promise.resolve(reply({ folders: [folder("sub", { parent_id: "f" })] }));
		}
		if (path.includes("/page")) {
			return new Promise((resolve) => {
				finish = resolve;
			});
		}
		return Promise.resolve(reply({}));
	});
	const whole = readTreeCopy(VAULT, signal, progress);
	await vi.waitFor(() => expect(finish).toBeDefined());
	// Listed though nothing in it came yet, or nobody could open it.
	expect(progress.part.mock.lastCall?.[0].folders).toMatchObject([{ name: "f" }]);

	await openWhileLoading(VAULT, ["f", "unknown"]);
	const part: VaultTree = progress.part.mock.lastCall?.[0];
	expect(names(part)).toEqual(["f/in.md"]);
	expect(part.folders.map((f) => f.name)).toEqual(["f", "f/sub"]);

	const calls = get.mock.calls.length;
	await openWhileLoading(VAULT, ["f"]);
	expect(get.mock.calls.length).toBe(calls);

	// The walk decides in the end: what was gone by then is not kept.
	finish?.(reply({ folders: [folder("f")] }));
	const tree = await whole;
	expect(tree.notes).toEqual([]);
	expect(tree.folders.map((f) => f.name)).toEqual(["f"]);
	await openWhileLoading(VAULT, ["f"]);
	expect(asked().filter((path) => path.includes("ids=f"))).toHaveLength(2);
});

describe("a folder opened during a first load of several tries", () => {
	const folder = (id: string) => ({ id, name: id, parent_id: null });
	/** The signals of the tries that got to page 2; the first hangs there, the next at page 3. */
	let tries: AbortSignal[];
	let vault = 0;
	const lastPart = () => names(progress.part.mock.lastCall?.[0]);

	beforeEach(() => {
		vault++;
		tries = [];
		get.mockImplementation((path: string, { signal: of }: { signal: AbortSignal }) => {
			if (path.endsWith("ids=root")) {
				return Promise.resolve(reply({ folders: [folder("f")] }));
			}
			if (path.endsWith("ids=f")) {
				return Promise.resolve(reply({ notes: [{ ...note("in"), parent_id: "f" }] }));
			}
			if (path === "/vault/tree/page") {
				return Promise.resolve(reply({ folders: [folder("f")], next: "p2" }));
			}
			if (path.endsWith("cursor=p2") && tries.push(of) === 2) {
				return Promise.resolve(reply({ next: "p3" }));
			}
			return new Promise((_, reject) => {
				of.addEventListener("abort", () => reject(of.reason));
			});
		});
	});

	const start = () => {
		const stop = new AbortController();
		const ended = readTreeCopy(`tries-${vault}`, stop.signal, progress).catch(() => undefined);
		return async () => {
			stop.abort();
			await ended;
		};
	};

	it("stays filled when the load starts again", async () => {
		const stop = start();
		await vi.waitFor(() => expect(tries).toHaveLength(1));
		await openWhileLoading(`tries-${vault}`, ["f"]);
		expect(lastPart()).toEqual(["f/in.md"]);
		await stop();
		progress.part.mockClear();
		const stopAgain = start();
		await vi.waitFor(() => expect(asked()).toContain("/vault/tree/page?cursor=p3"));
		expect(progress.part).toHaveBeenCalled();
		for (const [tree] of progress.part.mock.calls) {
			expect(names(tree)).toEqual(["f/in.md"]);
		}
		await stopAgain();
	});

	it("is read by the next try when none ran", async () => {
		const stop = start();
		await vi.waitFor(() => expect(tries).toHaveLength(1));
		await stop();
		await openWhileLoading(`tries-${vault}`, ["f"]);
		const stopAgain = start();
		await vi.waitFor(() => expect(lastPart()).toEqual(["f/in.md"]));
		await stopAgain();
	});
});

it("builds the tree a few times for a folder of many pages, not once a page", async () => {
	let finish: ((page: object) => void) | undefined;
	let page = 0;
	get.mockImplementation((path: string) => {
		if (path.endsWith("ids=root")) {
			return Promise.resolve(reply({ folders: [{ id: "f", name: "f", parent_id: null }] }));
		}
		if (path.includes("ids=f")) {
			page++;
			const next = page < 20 ? `c${page}` : null;
			return Promise.resolve(reply({ notes: [{ ...note(`n${page}`), parent_id: "f" }], next }));
		}
		if (path.includes("/page")) {
			return new Promise((resolve) => {
				finish = resolve;
			});
		}
		return Promise.resolve(reply({}));
	});
	const whole = readTreeCopy("many-pages", signal, progress);
	await vi.waitFor(() => expect(finish).toBeDefined());
	progress.part.mockClear();
	await openWhileLoading("many-pages", ["f"]);
	expect(names(progress.part.mock.lastCall?.[0])).toHaveLength(20);
	// After pages 1, 2, 4, 8, 16 and the last.
	expect(progress.part).toHaveBeenCalledTimes(6);
	finish?.(reply({}));
	await whole;
});
