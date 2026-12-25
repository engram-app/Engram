import "fake-indexeddb/auto";
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { queryClient } from "../api/query-client";
import { setHeldOps } from "../crdt/held-ops";
import type { CrdtOp } from "../crdt/op-queue";
import { createIndexedDbPersister, QUEUE_DB_NAME } from "../crdt/op-queue-persist";
import { UnsentCheckHost, useSignOut } from "./unsent-check";

const logout = vi.hoisted(() => vi.fn());
vi.mock("./use-auth-adapter", () => ({ useAuthAdapter: () => ({ logout }) }));

function SignOut() {
	const signOut = useSignOut();
	return (
		<button type="button" onClick={() => signOut()}>
			Sign out
		</button>
	);
}

/** The app: `menu` is what the button sits in, and can go away. */
function App({ menu = true }) {
	return (
		<>
			{menu ? <SignOut /> : null}
			<UnsentCheckHost />
		</>
	);
}
let app: ReturnType<typeof render>;

const op = (n: number, more: Partial<CrdtOp> = {}): CrdtOp => ({
	id: `op-${n}`,
	kind: "text",
	edit: true,
	docId: `note-${n}`,
	payload: { path: `Trips/Note ${n}.md` },
	enqueuedAt: 0,
	attempts: 0,
	...more,
});
const save = (vaultId: string, ops: CrdtOp[]) => createIndexedDbPersister("u", vaultId).save(ops);
const settle = (ms = 50) => act(() => new Promise<void>((r) => setTimeout(r, ms)));
const press = async (name: string) => {
	fireEvent.click(screen.getByRole("button", { name }));
	await settle();
};

beforeEach(async () => {
	queryClient.setQueryData(["me"], { user: { id: "u" } });
	app = render(<App />);
	await settle(); // the dialog is loaded ahead
});
afterEach(async () => {
	setHeldOps(null);
	logout.mockClear();
	await new Promise((r) => {
		indexedDB.deleteDatabase(QUEUE_DB_NAME).onsuccess = r;
	});
});

describe("signing out", () => {
	it("goes ahead at once when the server has everything", async () => {
		// What it leaves behind: an empty list, and the ids of finished ops.
		const persister = createIndexedDbPersister("u", "v");
		await persister.save([op(1)]);
		await persister.save([]);
		await press("Sign out");
		await waitFor(() => expect(logout).toHaveBeenCalledTimes(1));
		expect(screen.queryByRole("dialog")).toBeNull();
	});

	it("names what would be lost, in every vault, and stays if asked to", async () => {
		await save("v", [op(1), op(2, { edit: undefined, kind: "create", genesis: true })]);
		await save("other", [op(3, { edit: undefined, kind: "delete" })]);
		await press("Sign out");
		const dialog = await screen.findByRole("dialog");
		for (const words of ["Note 1", "Edited", "Note 2", "New note", "Note 3", "Deleted"]) {
			expect(dialog).toHaveTextContent(words);
		}
		await press("Stay signed in");
		expect(screen.queryByRole("dialog")).toBeNull();
		expect(logout).not.toHaveBeenCalled();
		await press("Sign out"); // and can be asked again
		await press("Sign out anyway");
		await waitFor(() => expect(logout).toHaveBeenCalledTimes(1));
	});

	it("counts the notes it does not name", async () => {
		await save(
			"v",
			Array.from({ length: 8 }, (_, i) => op(i)),
		);
		await press("Sign out");
		expect(await screen.findByRole("dialog")).toHaveTextContent("And 3 other notes");
	});

	it("sends first, and does not ask if that works", async () => {
		let pending = [op(1)];
		await save("v", pending);
		const persister = createIndexedDbPersister("u", "v");
		await persister.load();
		const sendNow = vi.fn(() =>
			setTimeout(async () => {
				await persister.save([]);
				pending = [];
			}, 300),
		);
		setHeldOps({ vaultId: "v", pending: () => pending, isLive: () => true, sendNow });
		await press("Sign out");
		await press("Sign out"); // a second tap changes nothing
		expect(logout).not.toHaveBeenCalled();
		await settle(700);
		expect(sendNow).toHaveBeenCalledTimes(1);
		await waitFor(() => expect(logout).toHaveBeenCalledTimes(1));
		expect(screen.queryByRole("dialog")).toBeNull();
	});

	it("asks at once without a connection", async () => {
		await save("v", [op(1)]);
		setHeldOps({ vaultId: "v", pending: () => [op(1)], isLive: () => false, sendNow: vi.fn() });
		await press("Sign out");
		expect(await screen.findByRole("dialog")).toHaveTextContent("Note 1");
	});

	it("still asks when the menu it was clicked in is gone", async () => {
		await save("v", [op(1)]);
		let live = true;
		setHeldOps({ vaultId: "v", pending: () => [op(1)], isLive: () => live, sendNow: vi.fn() });
		await press("Sign out");
		app.rerender(<App menu={false} />);
		live = false; // the connection goes, so waiting is over
		await settle(500);
		expect(await screen.findByRole("dialog")).toHaveTextContent("Note 1");
		await press("Sign out anyway");
		await waitFor(() => expect(logout).toHaveBeenCalledTimes(1));
	});

	it("does not put a key pressed by accident on signing out", async () => {
		await save("v", [op(1)]);
		await press("Sign out");
		const stay = await screen.findByRole("button", { name: "Stay signed in" });
		await waitFor(() => expect(stay).toHaveFocus());
	});

	it("says nothing of what another account left here", async () => {
		await createIndexedDbPersister("somebody", "v").save([op(1)]);
		await press("Sign out");
		expect(screen.queryByRole("dialog")).toBeNull();
		await waitFor(() => expect(logout).toHaveBeenCalledTimes(1));
	});

	it.each(["the list cannot be read", "it is not known who is signed in"])(
		"asks without names when %s",
		async (why) => {
			await save("v", [op(1)]);
			if (why === "the list cannot be read") {
				vi.spyOn(indexedDB, "open").mockImplementationOnce(() => {
					throw new Error("broken");
				});
			} else {
				queryClient.clear();
			}
			await press("Sign out");
			const dialog = await screen.findByRole("dialog");
			expect(dialog).toHaveTextContent("may hold changes");
			expect(dialog).not.toHaveTextContent("Note 1");
			await press("Stay signed in");
		},
	);
});
