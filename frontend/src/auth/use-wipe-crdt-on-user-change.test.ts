import { renderHook, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useWipeCrdtOnUserChange } from "./use-wipe-crdt-on-user-change";

const wipe = vi.fn(() => Promise.resolve());
vi.mock("../crdt/idb-wipe", () => ({
	wipeCrdtIndexedDb: () => wipe(),
	wipeDbsOpenedHere: () => Promise.resolve(),
}));
vi.mock("./clear-http-cache", () => ({ clearHttpCache: () => {} }));

describe("useWipeCrdtOnUserChange", () => {
	beforeEach(() => window.localStorage.clear());
	afterEach(() => wipe.mockReset().mockResolvedValue(undefined));

	const load = (id: string | undefined) =>
		renderHook(({ id: user }: { id: string | undefined }) => useWipeCrdtOnUserChange(user), {
			initialProps: { id },
		});

	it("wipes on a page load when the last user here was someone else (#3352)", async () => {
		load("u1").unmount(); // closed the tab, no sign-out
		window.localStorage.setItem("engram:recent-searches", JSON.stringify(["severance lawyer"]));
		let done = () => {};
		wipe.mockReturnValue(
			new Promise<void>((resolve) => {
				done = resolve;
			}),
		);

		const next = load("u2");
		expect(next.result.current).toBe(false); // the app must not open a store yet
		await waitFor(() => expect(wipe).toHaveBeenCalledTimes(1));
		expect(window.localStorage.getItem("engram:recent-searches")).toBeNull();
		done();
		await waitFor(() => expect(next.result.current).toBe(true));

		next.unmount();
		expect(load("u2").result.current).toBe(true);
		expect(wipe).toHaveBeenCalledTimes(1);
	});

	it("wipes when the next user signs in on the page that loaded signed out", async () => {
		load("u1").unmount();
		const page = load(undefined);
		expect(wipe).not.toHaveBeenCalled(); // u1 may come back for unsent edits
		page.rerender({ id: "u2" });
		await waitFor(() => expect(page.result.current).toBe(true));
		expect(wipe).toHaveBeenCalledTimes(1);
	});

	it("keeps the data of a user who comes back", () => {
		load("u1").unmount();
		expect(load("u1").result.current).toBe(true);
		expect(wipe).not.toHaveBeenCalled();
	});

	it("tries again on the next load after a wipe that failed", async () => {
		load("u1").unmount();
		wipe.mockRejectedValueOnce(new Error("no"));
		const first = load("u2");
		await waitFor(() => expect(first.result.current).toBe(true)); // never locked out
		first.unmount();
		load("u2");
		await waitFor(() => expect(wipe).toHaveBeenCalledTimes(2));
	});

	it("wipes again when the page closed during a sign-out wipe", async () => {
		wipe.mockReturnValue(new Promise<void>(() => {}));
		const page = load("u1");
		page.rerender({ id: undefined });
		page.unmount();
		wipe.mockResolvedValue(undefined);
		const next = load("u1");
		expect(next.result.current).toBe(false);
		await waitFor(() => expect(next.result.current).toBe(true));
	});

	it("stores no readable user id", () => {
		load("someone@example.com");
		expect(JSON.stringify({ ...window.localStorage })).not.toContain("someone");
	});

	it("does not wipe on first mount", () => {
		renderHook(({ id }) => useWipeCrdtOnUserChange(id), { initialProps: { id: "u1" } });
		expect(wipe).not.toHaveBeenCalled();
	});

	it("wipes when the user changes and when the user logs out", async () => {
		const { rerender } = renderHook(
			({ id }: { id: string | undefined }) => useWipeCrdtOnUserChange(id),
			{
				initialProps: { id: "u1" as string | undefined },
			},
		);
		rerender({ id: "u2" });
		await waitFor(() => expect(wipe).toHaveBeenCalledTimes(1));
		rerender({ id: undefined });
		await waitFor(() => expect(wipe).toHaveBeenCalledTimes(2));
	});

	it("does not wipe on a stable user across rerenders", () => {
		const { rerender } = renderHook(({ id }) => useWipeCrdtOnUserChange(id), {
			initialProps: { id: "u1" },
		});
		rerender({ id: "u1" });
		expect(wipe).not.toHaveBeenCalled();
	});
});

describe("search history is cleared with the same edge", () => {
	beforeEach(() => window.localStorage.clear());

	// Recent searches are the user's own words ("severance agreement lawyer"),
	// stored in localStorage under a key with no user in it and no expiry. On a
	// shared machine the next person to open the search panel read them.
	it("clears recent searches on sign-out", () => {
		window.localStorage.setItem("engram:recent-searches", JSON.stringify(["severance lawyer"]));

		const { rerender } = renderHook(
			({ id }: { id: string | undefined }) => useWipeCrdtOnUserChange(id),
			{ initialProps: { id: "u1" as string | undefined } },
		);
		rerender({ id: undefined });

		expect(window.localStorage.getItem("engram:recent-searches")).toBeNull();
	});

	// A token refresh does not change the user id, so history must survive it —
	// clearing on every render would look like the feature was broken.
	it("keeps them while the same user stays signed in", () => {
		window.localStorage.setItem("engram:recent-searches", JSON.stringify(["quarterly report"]));

		const { rerender } = renderHook(({ id }) => useWipeCrdtOnUserChange(id), {
			initialProps: { id: "u1" },
		});
		rerender({ id: "u1" });

		expect(window.localStorage.getItem("engram:recent-searches")).toContain("quarterly report");
	});
});
