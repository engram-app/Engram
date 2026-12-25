import "fake-indexeddb/auto";
import { act, renderHook, waitFor } from "@testing-library/react";
import { useLayoutEffect } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { forgetCrdtDbs, rememberCrdtDb } from "../crdt/idb-registry";
import { pushRecent, readRecent } from "../layout/recent-searches";
import { claimLocalData, dropLocalData, takeOverLocalData } from "./local-data-owner";
import { useWipeCrdtOnUserChange } from "./use-wipe-crdt-on-user-change";

const clearHttpCache = vi.hoisted(() => vi.fn());
vi.mock("./clear-http-cache", () => ({ clearHttpCache }));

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
/** One tab: they share the browser's stores, not the hook's memory. */
const tab = (id: string | undefined) =>
	renderHook(({ id: user }: { id: string | undefined }) => useWipeCrdtOnUserChange(user), {
		initialProps: { id },
	});
const settle = () => act(() => new Promise<void>((resolve) => setTimeout(resolve, 60)));
/** Requests that answer when the test says so. */
function stubDeletes(answer?: "onerror" | "onblocked"): { onsuccess?: () => void }[] {
	const requests: Record<string, (() => void) | undefined>[] = [];
	vi.stubGlobal("indexedDB", {
		databases: async () => [{ name: "engram-crdt/v1/note" }],
		deleteDatabase: () => {
			const req: Record<string, (() => void) | undefined> = {};
			requests.push(req);
			if (answer) {
				queueMicrotask(() => req[answer]?.());
			}
			return req;
		},
	});
	return requests;
}

describe("local data with more than one tab, or a wipe that goes wrong", () => {
	beforeEach(async () => {
		window.localStorage.clear();
		forgetCrdtDbs();
		clearHttpCache.mockClear();
		for (const name of await stored()) {
			indexedDB.deleteDatabase(name ?? "");
		}
	});
	afterEach(() => {
		vi.useRealTimers();
		vi.unstubAllGlobals();
		vi.restoreAllMocks();
	});

	it("opens when another tab finishes the wipe between render and effect", async () => {
		claimLocalData("u2", undefined);
		const u2 = window.localStorage.getItem(OWNER) ?? "";
		window.localStorage.clear();
		tab("u1").unmount();
		const { result } = renderHook(() => {
			const ready = useWipeCrdtOnUserChange("u2");
			useLayoutEffect(() => window.localStorage.setItem(OWNER, u2), []);
			return ready;
		});
		await waitFor(() => expect(result.current).toBe(true));
	});

	it("leaves the next user's data and record alone on a late sign-out", async () => {
		const a = tab("u1");
		rememberCrdtDb("engram-crdt/v1/u1-note");
		await store("engram-crdt/v1/u1-note");
		const b = tab("u2");
		await settle();
		// Tab A does not know yet, and goes on storing.
		rememberCrdtDb("engram-crdt/v1/u1-late");
		await store("engram-crdt/v1/u1-late");
		await store("engram-crdt/v2/u2-unsent");

		a.rerender({ id: undefined });
		await settle();
		expect(await stored()).toEqual(["engram-crdt/v2/u2-unsent"]);

		b.unmount();
		tab("u3");
		await settle();
		expect(await stored()).toEqual([]);
	});

	it("deletes what this page stored on a switch another tab saw first", async () => {
		const a = tab("u1");
		tab("u2");
		await settle();
		pushRecent("severance lawyer");
		rememberCrdtDb("engram-crdt/v1/u1-late");
		await store("engram-crdt/v1/u1-late");
		await store("engram-crdt/v2/u2-unsent");

		a.rerender({ id: "u2" });
		await settle();
		expect(readRecent()).toEqual([]);
		expect(await stored()).toEqual(["engram-crdt/v2/u2-unsent"]);
	});

	it.each(["onerror", "onblocked"] as const)(
		"keeps the wipe due when a delete ends in %s",
		async (answer) => {
			vi.spyOn(console, "warn").mockImplementation(() => {});
			tab("u1").unmount();
			stubDeletes(answer);
			await takeOverLocalData("u2");
			expect(claimLocalData("u2", undefined)).toBe(false);
		},
	);

	it("does not start a wipe after the app has opened without it", async () => {
		vi.spyOn(console, "warn").mockImplementation(() => {});
		tab("u1").unmount();
		let free = () => {};
		const stuck = new Promise<void>((resolve) => {
			free = resolve;
		});
		vi.stubGlobal("navigator", {
			locks: {
				request: async (_: string, ...rest: unknown[]) => {
					const run = rest.at(-1) as () => unknown;
					const signal = rest.length > 1 ? (rest[0] as LockOptions).signal : undefined;
					await Promise.race([
						stuck,
						new Promise((_ok, no) => {
							signal?.addEventListener("abort", () => no(signal.reason));
						}),
					]);
					return run();
				},
			},
		});
		const limit = new AbortController();
		vi.spyOn(AbortSignal, "timeout").mockReturnValue(limit.signal);
		vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
		const taken = takeOverLocalData("u2");
		limit.abort();
		await vi.advanceTimersByTimeAsync(5000);
		await taken;
		vi.useRealTimers();

		await store("engram-crdt/v2/u2-unsent");
		free();
		await settle();
		expect(await stored()).toEqual(["engram-crdt/v2/u2-unsent"]);
	});

	it("waits when a second tab's sign-out wipe may still be running", async () => {
		claimLocalData("u1", undefined);
		const requests = stubDeletes();
		dropLocalData("u1");
		dropLocalData("u1");
		await settle();
		// The first tab's: the note and the queue.
		requests[0]?.onsuccess?.();
		requests[1]?.onsuccess?.();
		await settle();
		expect(claimLocalData("u2", undefined)).toBe(false);
	});

	it("waits again when the same user signs out and back in on one page", async () => {
		tab("u1").unmount();
		const page = tab("u2");
		await settle();
		expect(page.result.current).toBe(true);
		page.rerender({ id: undefined });
		page.rerender({ id: "u2" });
		expect(page.result.current).toBe(false);
		await waitFor(() => expect(page.result.current).toBe(true));
	});

	it("clears the HTTP cache, which holds file names, for the next user only", async () => {
		tab("u1").unmount();
		tab("u1").unmount();
		expect(clearHttpCache).not.toHaveBeenCalled();
		tab("u2");
		await settle();
		expect(clearHttpCache).toHaveBeenCalledTimes(1);
	});
});
