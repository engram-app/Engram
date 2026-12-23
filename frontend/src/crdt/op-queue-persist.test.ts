import "fake-indexeddb/auto";
import { beforeEach, describe, expect, it, vi } from "vitest";
import type { CrdtOp } from "./op-queue";
import { createIndexedDbPersister } from "./op-queue-persist";

function op(docId: string): CrdtOp {
	return {
		id: `op-${docId}`,
		kind: "create",
		docId,
		payload: { path: `${docId}.md` },
		enqueuedAt: 1,
		attempts: 0,
	};
}

// Fresh DB per test so state never bleeds.
beforeEach(async () => {
	await new Promise<void>((resolve) => {
		const req = indexedDB.deleteDatabase("engram-crdt-queue");
		req.onsuccess = () => resolve();
		req.onerror = () => resolve();
		req.onblocked = () => resolve();
	});
});

describe("createIndexedDbPersister", () => {
	it("round-trips a saved op list", async () => {
		const p = createIndexedDbPersister("u1", "v1");
		expect(await p.load()).toEqual([]); // empty to start
		await p.save([op("a"), op("b")]);
		expect(await p.load()).toEqual([op("a"), op("b")]);
	});

	it("scopes by (user, vault) — a different vault sees its own queue", async () => {
		const p1 = createIndexedDbPersister("u1", "v1");
		const p2 = createIndexedDbPersister("u1", "v2");
		await p1.save([op("a")]);
		await p2.save([op("z")]);
		expect(await p1.load()).toEqual([op("a")]);
		expect(await p2.load()).toEqual([op("z")]);
	});

	it("saving an empty list clears the key (no residue)", async () => {
		const p = createIndexedDbPersister("u1", "v1");
		await p.save([op("a")]);
		await p.save([]);
		expect(await p.load()).toEqual([]);
	});

	it("leaves another tab's ops alone, and sees when they are gone", async () => {
		const a = createIndexedDbPersister("u1", "v1");
		const b = createIndexedDbPersister("u1", "v1");
		await Promise.all([a.load(), b.load()]);
		await Promise.all([a.save([op("a")]), b.save([op("b")])]);
		expect((await a.load()).map((o) => o.docId).sort()).toEqual(["a", "b"]);
		expect(await a.find("op-b")).toBe("saved");
		await b.save([]);
		expect(await a.find("op-b")).toBe("done");
		expect(await a.find("op-a")).toBe("saved");
		await a.save([op("a"), op("b")]); // still held in memory over here
		expect((await b.load()).map((o) => o.docId)).toEqual(["a"]);
	});

	it("a save asked for before another tab's op was taken over does not remove that op", async () => {
		const ours = createIndexedDbPersister("u1", "v1");
		await ours.save([op("a")]);
		const other = createIndexedDbPersister("u1", "v1");
		await other.load();
		await other.save([{ ...op("a"), id: "text-op", kind: "text" }]);
		// Saves run one after the other, so the last one writes after `adopt` has read.
		const saves = [ours.save([op("a")]), ours.save([op("a")]), ours.save([op("a")])];
		expect((await ours.adopt("a"))?.id).toBe("text-op");
		await Promise.all(saves);
		expect(await ours.find("text-op")).toBe("saved");
		// It is ours now: a save asked for from here on may finish it.
		await ours.save([]);
		expect(await ours.load()).toEqual([]);
	});

	it("a store that never answers does not hold up sending", async () => {
		const p = createIndexedDbPersister("u1", "v1");
		await p.save([op("a")]);
		const open = vi.spyOn(indexedDB, "open").mockReturnValue({} as IDBOpenDBRequest);
		try {
			expect(await p.find("op-a")).toBe("saved");
			expect(await p.adopt("a")).toBeUndefined();
		} finally {
			open.mockRestore();
		}
	}, 15_000);

	it("does not take an op for done because the list is gone", async () => {
		const p = createIndexedDbPersister("u1", "v1");
		await p.save([op("a")]);
		await p.clear();
		expect(await p.find("op-a")).toBe("missing");
		await p.save([op("a")]);
		expect(await p.find("op-a")).toBe("saved");
	});

	it("clear() removes the persisted queue", async () => {
		const p = createIndexedDbPersister("u1", "v1");
		await p.save([op("a")]);
		await p.clear();
		expect(await p.load()).toEqual([]);
	});
});
