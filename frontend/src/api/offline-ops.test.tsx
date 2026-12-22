import "fake-indexeddb/auto";
import { onlineManager, QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, renderHook } from "@testing-library/react";
import * as decoding from "lib0/decoding";
import * as encoding from "lib0/encoding";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import * as syncProtocol from "y-protocols/sync";
import { Doc } from "yjs";
import { englishT } from "@/i18n/translate";
import type { CrdtOp } from "../crdt/op-queue";
import { createIndexedDbPersister } from "../crdt/op-queue-persist";
import { closeDoc, openDoc } from "../crdt/session";
import { fromB64, toB64 } from "../lib/base64";
import { setActiveVaultId } from "./active-vault";
import { connectChannel, disconnectChannel } from "./channel";
import type { VaultTree } from "./queries";
import { useCreateNote, useDeleteNote, useRenameNote, useVaultNotes } from "./queries";

// #3223: what a user does without a connection must reach the server later. The
// hooks, connection wiring, op queue, saved queue and local document store are
// all real; only the server behind the socket is a fake that keeps notes.
interface Row {
	id: string;
	path: string;
	updated_at: string;
	doc: Doc;
}
type Reply = (status: "ok" | "error", resp: unknown) => void;

const h = vi.hoisted(() => ({
	server: new Map<string, unknown>(),
	joins: [] as (() => void)[],
	toast: vi.fn(),
}));
const server = h.server as Map<string, Row>;

function serve(event: string, p: { doc_id: string; path?: string; b64?: string }, reply: Reply) {
	const row = server.get(p.doc_id);
	if (event === "crdt_create" && p.path) {
		const holder = [...server.values()].find((r) => r.path === p.path && r.id !== p.doc_id);
		if (holder) {
			// A new id adopts the note at the path; a known one is refused.
			reply(row ? "error" : "ok", row ? { reason: "id_conflict" } : { doc_id: holder.id });
			return;
		}
		put(p.doc_id, p.path, row?.updated_at, row?.doc);
		reply("ok", { doc_id: p.doc_id });
	} else if (event === "crdt_delete") {
		server.delete(p.doc_id);
		reply("ok", { doc_id: p.doc_id });
	} else if (event === "crdt_msg" && p.b64) {
		if (!row) {
			reply("error", { reason: "not_found" });
			return;
		}
		const decoder = decoding.createDecoder(fromB64(p.b64));
		decoding.readVarUint(decoder);
		const step2 = encoding.createEncoder();
		encoding.writeVarUint(step2, 0);
		syncProtocol.readSyncMessage(decoder, step2, row.doc, "client");
		reply("ok", {});
		const step1 = encoding.createEncoder();
		encoding.writeVarUint(step1, 0);
		syncProtocol.writeSyncStep1(step1, row.doc);
		if (encoding.length(step2) > 1) {
			emit("crdt_msg", { doc_id: p.doc_id, b64: toB64(encoding.toUint8Array(step2)), gen: 0 });
			emit("crdt_msg", { doc_id: p.doc_id, b64: toB64(encoding.toUint8Array(step1)), gen: 0 });
		}
	}
}

let emit: (event: string, payload: unknown) => void = () => undefined;

vi.mock("phoenix", () => {
	const receiver = (on: (status: string, cb: (r?: unknown) => void) => void) => {
		const ref = {
			receive: (status: string, cb: (r?: unknown) => void) => {
				on(status, cb);
				return ref;
			},
		};
		return ref;
	};
	return {
		Channel: class {},
		Socket: class {
			connect() {}
			disconnect() {}
			onOpen() {}
			onError() {}
			channel(topic: string) {
				const handlers = new Map<string, (p: unknown) => void>();
				const crdt = topic.startsWith("crdt:");
				if (crdt) {
					emit = (event, payload) => handlers.get(event)?.(payload);
				}
				return {
					topic,
					on: (event: string, cb: (p: unknown) => void) => handlers.set(event, cb),
					leave() {},
					push: (event: string, payload: { doc_id: string }) => {
						const cbs = new Map<string, (r?: unknown) => void>();
						setTimeout(() => serve(event, payload, (s, r) => cbs.get(s)?.(r)), 0);
						return receiver((s, cb) => cbs.set(s, cb));
					},
					join: () => receiver((s, cb) => crdt && s === "ok" && h.joins.push(() => cb())),
				};
			}
		},
	};
});
vi.mock("react-router", () => ({ useNavigate: () => vi.fn() }));
vi.mock("@/lib/notify", () => ({ notify: { error: h.toast, success: vi.fn() } }));
vi.mock("./client", async () => ({
	...(await vi.importActual<object>("./client")),
	api: { get: async () => tree() },
}));

const tree = (): VaultTree => ({
	folders: [],
	attachments: [],
	notes: [...server.values()].map(({ id, path, updated_at }) => ({
		id,
		path,
		updated_at,
		created_at: "2027-01-01T00:00:00Z",
	})),
});
function put(id: string, path: string, updated_at = "2027-01-01T00:00:00Z", doc = new Doc()) {
	server.set(id, { id, path, updated_at, doc });
}
const settle = () => act(() => new Promise<void>((r) => setTimeout(r, 60)));
const text = (id: string) => server.get(id)?.doc.getText("content").toString();

let vaultId = "";
let runs = 0;
const NEW = () => `0190aaaa-0000-7000-8000-0000000001${String(runs).padStart(2, "0")}`;

/** The app as one page load sees it, not connected yet. */
async function openPage() {
	const qc = new QueryClient();
	qc.setQueryData(["vault-tree", vaultId], tree());
	h.joins.length = 0;
	await connectChannel({
		userId: "u",
		vaultId,
		getToken: async () => "tok",
		queryClient: qc,
		t: englishT,
	});
	const { result, unmount } = renderHook(
		() => ({
			create: useCreateNote(),
			del: useDeleteNote(),
			rename: useRenameNote(),
			notes: useVaultNotes(),
		}),
		{
			wrapper: ({ children }: { children: ReactNode }) => (
				<QueryClientProvider client={qc}>{children}</QueryClientProvider>
			),
		},
	);
	await settle();
	return {
		result,
		list: () => qc.getQueryData<VaultTree>(["vault-tree", vaultId])?.notes.map((n) => n.path),
		connect: async () => {
			onlineManager.setOnline(true);
			for (const join of h.joins) {
				join();
			}
			await settle();
			await settle();
		},
		close: () => {
			unmount();
			disconnectChannel();
			h.toast.mockClear();
		},
	};
}
type Page = Awaited<ReturnType<typeof openPage>>;

async function createAndType(page: Page) {
	act(() => page.result.current.create.mutate({ folder: "", id: NEW() }));
	await settle();
	(await openDoc(NEW()))?.ytext.insert(0, "One. Two. Three.");
	await settle();
}
const later = (minutes: number) => vi.setSystemTime(Date.now() + minutes * 60_000);

beforeEach(() => {
	vi.useFakeTimers({ toFake: ["Date"] });
	runs += 1;
	vaultId = `vault-${runs}`;
	setActiveVaultId(vaultId);
	server.clear();
	h.toast.mockClear();
});
afterEach(() => {
	disconnectChannel();
	onlineManager.setOnline(true);
	vi.useRealTimers();
});

describe.each([
	{ browserOffline: false, reload: false },
	{ browserOffline: false, reload: true },
	{ browserOffline: true, reload: false },
	{ browserOffline: true, reload: true },
])("6 minutes without a connection: %o", ({ browserOffline, reload }) => {
	const wait = async (page: Page) => {
		later(6);
		if (!reload) {
			return page;
		}
		page.close();
		return await openPage();
	};

	it("keeps a new note in the list and delivers it with its text", async () => {
		onlineManager.setOnline(!browserOffline);
		let page = await openPage();
		await createAndType(page);
		page = await wait(page);
		expect(page.list()).toEqual(["Untitled.md"]);
		await page.connect();
		expect(page.list()).toEqual(["Untitled.md"]);
		expect(text(NEW())).toBe("One. Two. Three.");
		expect(h.toast).not.toHaveBeenCalled();
	});

	it("delivers a delete", async () => {
		put("old", "old.md");
		onlineManager.setOnline(!browserOffline);
		let page = await openPage();
		act(() => page.result.current.del.mutate({ id: "old", path: "old.md" }));
		await settle();
		page = await wait(page);
		expect(page.list()).toEqual([]);
		await page.connect();
		expect(server.size).toBe(0);
		expect(page.list()).toEqual([]);
		expect(h.toast).not.toHaveBeenCalled();
	});

	it("does not delete a note someone changed meanwhile, and says so", async () => {
		put("old", "old.md");
		let page = await openPage();
		act(() => page.result.current.del.mutate({ id: "old", path: "old.md" }));
		await settle();
		put("old", "old.md", "2027-02-02T00:00:00Z");
		page = await wait(page);
		await page.connect();
		expect(server.has("old")).toBe(true);
		expect(page.list()).toEqual(["old.md"]);
		expect(h.toast.mock.calls).toEqual([
			["“old” was changed after you deleted it, so it was kept."],
		]);
	});

	it("puts a new note beside one that took its name, text and all", async () => {
		let page = await openPage();
		await createAndType(page);
		put("theirs", "Untitled.md");
		page = await wait(page);
		await page.connect();
		expect(server.get(NEW())?.path).toBe("Untitled 1.md");
		expect(text(NEW())).toBe("One. Two. Three.");
		expect(text("theirs")).toBe("");
		expect(page.list()?.sort()).toEqual(["Untitled 1.md", "Untitled.md"]);
	});
});

it("sends the text of a new note that is no longer open", async () => {
	const page = await openPage();
	await createAndType(page);
	closeDoc(NEW());
	later(6);
	await page.connect();
	expect(text(NEW())).toBe("One. Two. Three.");
});

it("creates a note that was renamed before it was sent, under its new name", async () => {
	const page = await openPage();
	await createAndType(page);
	act(() =>
		page.result.current.rename.mutate({
			id: NEW(),
			old_path: "Untitled.md",
			new_path: "Trip.md",
		}),
	);
	later(6);
	await settle();
	expect(page.list()).toEqual(["Trip.md"]);
	await page.connect();
	expect(server.get(NEW())?.path).toBe("Trip.md");
	expect(text(NEW())).toBe("One. Two. Three.");
	expect(h.toast).not.toHaveBeenCalled();
});

it("creates nothing for a note that was deleted before it was sent", async () => {
	const page = await openPage();
	await createAndType(page);
	act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
	await settle();
	later(6);
	await page.connect();
	expect(server.size).toBe(0);
	expect(page.list()).toEqual([]);
	expect(h.toast).not.toHaveBeenCalled();
});

// Two tabs share one saved queue. The second tab is played by its own persister.
describe("two tabs without a connection", () => {
	const newId = (n: number) => `0190bbbb-0000-7000-8000-00000000000${n}`;
	const openSaved = () => createIndexedDbPersister("u", vaultId);
	const create = (n: number, path: string): CrdtOp => ({
		id: `op-${n}`,
		kind: "create",
		docId: newId(n),
		payload: { path },
		genesis: true,
		enqueuedAt: Date.now(),
		attempts: 0,
	});

	it("keeps the notes of both when one reloads", async () => {
		const other = openSaved();
		await other.load();
		let page = await openPage();
		await createAndType(page);
		await other.save([create(1, "Other.md")]); // the second tab saves after us
		page.close();
		page = await openPage();
		expect(page.list()?.sort()).toEqual(["Other.md", "Untitled.md"]);
		await page.connect();
		expect([...server.values()].map((r) => r.path).sort()).toEqual(["Other.md", "Untitled.md"]);
		expect(text(NEW())).toBe("One. Two. Three.");
		expect(await openSaved().load()).toEqual([]);
	});

	it("does not bring back a note the other tab has since deleted", async () => {
		const other = openSaved();
		await other.load();
		await other.save([create(1, "Other.md")]);
		const page = await openPage(); // restores the other tab's create
		expect(page.list()).toEqual(["Other.md"]);
		await other.save([]); // sent, then deleted, over there
		await page.connect();
		expect(server.size).toBe(0);
		expect(page.list()).toEqual([]);
		expect(h.toast).not.toHaveBeenCalled();
	});
});
