import "fake-indexeddb/auto";
import { act, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { setHeldOps } from "../crdt/held-ops";
import type { CrdtOp } from "../crdt/op-queue";
import { createIndexedDbPersister, QUEUE_DB_NAME } from "../crdt/op-queue-persist";
import { useUnsentCheck } from "./unsent-check";

const logout = vi.fn();

function SignOut() {
	const { mayLeave, dialog } = useUnsentCheck();
	return (
		<>
			<button type="button" onClick={async () => (await mayLeave()) && logout()}>
				Sign out
			</button>
			{dialog}
		</>
	);
}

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

beforeEach(() => {
	render(<SignOut />);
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
		expect(logout).toHaveBeenCalledTimes(1);
		expect(screen.queryByRole("dialog")).toBeNull();
	});

	it("names what would be lost, in every vault, and stays if asked to", async () => {
		await save("v", [op(1), op(2, { edit: undefined, kind: "create", genesis: true })]);
		await save("other", [op(3, { edit: undefined, kind: "delete" })]);
		await press("Sign out");
		const dialog = screen.getByRole("dialog");
		for (const words of ["Note 1", "Edited", "Note 2", "New note", "Note 3", "Deleted"]) {
			expect(dialog).toHaveTextContent(words);
		}
		await press("Stay signed in");
		expect(screen.queryByRole("dialog")).toBeNull();
		expect(logout).not.toHaveBeenCalled();
		await press("Sign out"); // and can be asked again
		await press("Sign out anyway");
		expect(logout).toHaveBeenCalledTimes(1);
	});

	it("counts the notes it does not name", async () => {
		await save(
			"v",
			Array.from({ length: 8 }, (_, i) => op(i)),
		);
		await press("Sign out");
		expect(screen.getByRole("dialog")).toHaveTextContent("and 3 more");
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
		expect(logout).toHaveBeenCalledTimes(1);
		expect(screen.queryByRole("dialog")).toBeNull();
	});

	it("asks at once without a connection", async () => {
		await save("v", [op(1)]);
		setHeldOps({ vaultId: "v", pending: () => [op(1)], isLive: () => false, sendNow: vi.fn() });
		await press("Sign out");
		expect(screen.getByRole("dialog")).toHaveTextContent("Note 1");
	});
});
