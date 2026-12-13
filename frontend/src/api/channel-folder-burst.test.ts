import { QueryClient, QueryObserver } from "@tanstack/react-query";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
	__resetNoteChangeBatch,
	handleFolderChanged,
	handleFoldersBatch,
	handleNoteChanged,
} from "./channel";

// Prod 2026-12-13: 634 folder creates, one broadcast trio each, 244 whole-vault
// tree reads in 45 minutes.

let qc: QueryClient;
let reads: number;
let unsubscribe: () => void;

/** A live tree query whose read takes `ms` of server time. */
async function observeTree(ms = 0) {
	const observer = new QueryObserver(qc, {
		queryKey: ["vault-tree", "7"],
		queryFn: () => {
			reads++;
			return new Promise((r) =>
				setTimeout(() => r({ folders: [], notes: [], attachments: [] }), ms),
			);
		},
		staleTime: Number.POSITIVE_INFINITY,
	});
	unsubscribe = observer.subscribe(() => {});
	await vi.advanceTimersByTimeAsync(ms);
	reads = 0;
}

/** What the server emits for one folder create (`Folders.create_markers/4`). */
function serverCreatesFolder(i: number) {
	const name = `F${i}`;
	handleFoldersBatch({ op: "create", folders: [name], markers: [{ id: `m${i}`, name }] }, qc, "7");
	handleFolderChanged({ folder_id: `m${i}`, parent_id: null, name, seq: i }, qc, "7");
	handleNoteChanged({ event_type: "upsert", path: `${name}/x`, vault_id: "7" }, qc, "7");
}

beforeEach(() => {
	vi.useFakeTimers();
	qc = new QueryClient();
	reads = 0;
});

afterEach(() => {
	unsubscribe?.();
	__resetNoteChangeBatch();
	qc.clear();
	vi.useRealTimers();
});

describe("folder broadcast bursts", () => {
	it("reads the tree once for a burst, after its last event", async () => {
		await observeTree();
		for (let i = 0; i < 100; i++) {
			serverCreatesFolder(i);
			await vi.advanceTimersByTimeAsync(20);
		}
		await vi.advanceTimersByTimeAsync(10_000);
		expect(reads).toBe(1);
	});

	it("keeps refreshing during a stream that never pauses", async () => {
		await observeTree();
		for (let i = 0; i < 100; i++) {
			serverCreatesFolder(i);
			await vi.advanceTimersByTimeAsync(200);
		}
		// 20 s of events: the max wait lands a read every few seconds.
		expect(reads).toBeGreaterThanOrEqual(3);
		expect(reads).toBeLessThanOrEqual(5);
	});

	it("does not cancel a slow read to start another, and still reads last", async () => {
		await observeTree(8000);
		for (let i = 0; i < 100; i++) {
			serverCreatesFolder(i);
			await vi.advanceTimersByTimeAsync(200);
		}
		await vi.advanceTimersByTimeAsync(30_000);
		expect(reads).toBeLessThanOrEqual(4);
		expect(qc.getQueryState(["vault-tree", "7"])?.fetchStatus).toBe("idle");
		expect(qc.getQueryState(["vault-tree", "7"])?.isInvalidated).toBe(false);
	});

	it("coalesces the other caches a folder change stales", async () => {
		const spy = vi.spyOn(qc, "invalidateQueries");
		for (let i = 0; i < 50; i++) {
			handleFolderChanged({ folder_id: "f", parent_id: null, name: "B", seq: i }, qc, "7");
		}
		await vi.advanceTimersByTimeAsync(10_000);
		const searches = spy.mock.calls.filter((c) => c[0]?.queryKey?.[0] === "search");
		expect(searches).toHaveLength(1);
	});
});
