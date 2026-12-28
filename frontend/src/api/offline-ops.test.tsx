import "fake-indexeddb/auto";
import { onlineManager, QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, renderHook } from "@testing-library/react";
import * as decoding from "lib0/decoding";
import * as encoding from "lib0/encoding";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { IndexeddbPersistence } from "y-indexeddb";
import * as syncProtocol from "y-protocols/sync";
import { applyUpdate, Doc, encodeStateAsUpdate, encodeStateVector } from "yjs";
import { englishT } from "@/i18n/translate";
import { applyParsedFrontmatter } from "../crdt/frontmatter-doc";
import { isSendingHeldOps, pendingOps, sendHeldOps } from "../crdt/held-ops";
import { rememberCrdtDb } from "../crdt/idb-registry";
import { type CrdtOp, CrdtOpQueue } from "../crdt/op-queue";
import { CrdtOpQueueController } from "../crdt/op-queue-controller";
import { createIndexedDbPersister } from "../crdt/op-queue-persist";
import { closeDoc, enroll, openDoc } from "../crdt/session";
import { uuid7 } from "../crdt/uuid7";
import { markWiped } from "../crdt/wipe-mark";
import { fromB64, toB64 } from "../lib/base64";
import { setActiveVaultId } from "./active-vault";
import { connectChannel, disconnectChannel } from "./channel";
import { ApiError, setUpgradeHandler } from "./client";
import type { VaultTree } from "./queries";
import {
	useBatchDeleteNotes,
	useBatchMoveNotes,
	useCreateNote,
	useDeleteFolder,
	useDeleteNote,
	useDuplicateNote,
	useNote,
	useRenameNote,
	useVaultNotes,
} from "./queries";
import { requestVaultId } from "./request-vault";

// #3223: what a user does without a connection must reach the server later. The
// hooks, connection wiring, op queue, saved queue and local document store are
// all real; only the server behind the socket is a fake that keeps notes.
interface Row {
	id: string;
	path: string;
	updated_at: string;
	doc: Doc;
	/** What the row was saved with. Typing gets there seconds later than into `doc`. */
	saved: string;
}
type Reply = (status: "ok" | "error" | "timeout", resp?: unknown) => void;

const h = vi.hoisted(() => ({
	server: new Map<string, unknown>(),
	joins: [] as (() => void)[],
	/** The same, for the answer that refuses the join. */
	joinErrors: [] as ((resp: unknown) => void)[],
	/** The connection of each page load, lost. */
	drops: [] as (() => void)[],
	/** Every push: where it went, and a way to answer one that is on hold. */
	pushes: [] as { topic: string; event: string; id: string; b64?: string; reply: Reply }[],
	/** Events the server does not answer, and events it refuses (with why). */
	hold: new Set<string>(),
	refuse: new Map<string, string>(),
	toast: vi.fn(),
	/** The whole-list read fails, as it does for a refused account. */
	listFails: false,
	/** Whole-list reads, REST deletes with their vault, and a held source read. */
	treeReads: 0,
	deletes: [] as string[],
	source: Promise.resolve(),
	/** Runs while the server answers a read of the live document. */
	onRefused: vi.fn(),
	/** The note was compacted: text of an earlier generation is refused until rebased. */
	stale: null as { gen: number; rebase: (b64: string) => void } | null,
	/** A server that does not say whether typing is still unsaved (0.123.0). */
	oldServer: false,
}));
const server = h.server as Map<string, Row>;

function serve(
	event: string,
	p: { doc_id: string; path?: string; new?: boolean; b64?: string; base_sv?: string; gen?: number },
	reply: Reply,
) {
	const row = server.get(p.doc_id);
	if (h.stale && event === "crdt_msg" && p.gen !== h.stale.gen) {
		reply("error", { reason: "lineage_stale", gen: h.stale.gen });
	} else if (h.stale && event === "crdt_rebase" && p.b64) {
		h.stale.rebase(p.b64);
		reply("ok", { gen: h.stale.gen, outcome: "rebased" });
	} else if (event === "crdt_create" && p.new && row) {
		reply("ok", { doc_id: row.id }); // made already: it stays where it is
	} else if (event === "crdt_create" && p.path) {
		const holder = [...server.values()].find((r) => r.path === p.path && r.id !== p.doc_id);
		if (holder) {
			// A new id adopts the note at the path; a known one is refused.
			reply(row ? "error" : "ok", row ? { reason: "id_conflict" } : { doc_id: holder.id });
			return;
		}
		put(p.doc_id, p.path, row?.updated_at, row?.doc);
		reply("ok", { doc_id: p.doc_id });
	} else if (event === "crdt_delete") {
		if (row && p.base_sv && decodesToEdits(encodeStateAsUpdate(row.doc, fromB64(p.base_sv)))) {
			// As the real server: the text is the live one, the date is the row's.
			const { path, updated_at } = row;
			const change = { path, updated_at, content: text(row.id) };
			const more = {
				state_vector: toB64(encodeStateVector(row.doc)),
				unsaved_edits: stateOf(row.doc) !== row.saved,
			};
			reply("error", { reason: "stale_base", change, ...(h.oldServer ? {} : more) });
			h.onRefused();
			return;
		}
		server.delete(p.doc_id);
		reply("ok", { doc_id: p.doc_id });
	} else if (event === "crdt_msg" && p.b64) {
		if (!row) {
			reply("error", { reason: "note_not_found" });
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
					onError: (cb: () => void) => crdt && h.drops.push(cb),
					leave() {},
					push: (event: string, payload: { doc_id: string; b64?: string }) => {
						const cbs = new Map<string, (r?: unknown) => void>();
						const reply: Reply = (s, r) => cbs.get(s)?.(r);
						h.pushes.push({ topic, event, id: payload.doc_id, b64: payload.b64, reply });
						const reason = h.refuse.get(event);
						if (reason) {
							setTimeout(() => reply("error", { reason }), 0);
						} else if (!h.hold.has(event)) {
							setTimeout(() => serve(event, payload, reply), 0);
						}
						return receiver((s, cb) => cbs.set(s, cb));
					},
					join: () =>
						receiver((s, cb) => {
							if (crdt && s === "ok") {
								h.joins.push(() => cb());
							} else if (crdt && s === "error") {
								h.joinErrors.push(cb);
							}
						}),
				};
			}
		},
	};
});
vi.mock("react-router", () => ({ useNavigate: () => vi.fn() }));
vi.mock("@/lib/notify", () => ({ notify: { error: h.toast, success: vi.fn() } }));
vi.mock("./client", async () => ({
	...(await vi.importActual<object>("./client")),
	api: {
		del: async (path: string) => {
			h.deletes.push(`${requestVaultId()} ${path}`);
		},
		get: async (path: string) => {
			const [, id] = path.split("/notes/by-id/");
			if (id === undefined && path.startsWith("/notes/")) {
				await h.source;
				return { id: "src", path: "src.md", content: "Its text" };
			}
			if (id === undefined) {
				h.treeReads += 1;
				if (h.listFails) {
					throw new ApiError(403, "refused");
				}
				return tree();
			}
			const row = server.get(id);
			if (!row) {
				throw new ApiError(404, "not found");
			}
			return { id, path: row.path, folder: "", content: text(id) };
		},
	},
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
function put(
	id: string,
	path: string,
	updated_at = "2027-01-01T00:00:00Z",
	doc = new Doc(),
	saved = stateOf(doc),
) {
	server.set(id, { id, path, updated_at, doc, saved });
}
/** All content of a note, a canvas's board included. */
const stateOf = (doc: Doc) =>
	JSON.stringify([
		doc.getText("content").toString(),
		doc.getMap("frontmatter").toJSON(),
		doc.getMap("nodes").toJSON(),
	]);
/** The first number of an update counts the clients with edits in it. */
const decodesToEdits = (update: Uint8Array) =>
	decoding.readVarUint(decoding.createDecoder(update)) > 0;
const settle = () => act(() => new Promise<void>((r) => setTimeout(r, 60)));
const text = (id: string) => server.get(id)?.doc.getText("content").toString();

let vaultId = "";
let runs = 0;
const NEW = () => `0190aaaa-0000-7000-8000-0000000001${String(runs).padStart(2, "0")}`;

/** The app as one page load sees it, not connected yet. */
async function openPage({ noteId = null as string | null, userId = "u" } = {}) {
	const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	qc.setQueryData(["vault-tree", vaultId], tree());
	h.joins.length = 0;
	h.joinErrors.length = 0;
	await connectChannel({
		userId,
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
			move: useBatchMoveNotes(),
			batchDelete: useBatchDeleteNotes(),
			duplicate: useDuplicateNote(),
			deleteFolder: useDeleteFolder(),
			notes: useVaultNotes(),
			note: useNote(noteId),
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
		qc,
		list: () => qc.getQueryData<VaultTree>(["vault-tree", vaultId])?.notes.map((n) => n.path),
		connect: async () => {
			onlineManager.setOnline(true);
			for (const join of h.joins) {
				join();
			}
			for (let i = 0; i < 5; i++) {
				await settle();
			}
		},
		/** The server refuses the join. Phoenix tries again, so it does so twice. */
		refuse: async (reason: string) => {
			h.listFails = true;
			for (const refuse of [...h.joinErrors, ...h.joinErrors]) {
				refuse({ reason });
			}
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
	h.pushes.length = 0;
	h.hold.clear();
	h.refuse.clear();
	h.deletes.length = 0;
	h.toast.mockClear();
	h.onRefused.mockReset();
	h.oldServer = false;
	h.stale = null;
	h.listFails = false;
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

it("opens an unsent note at its own address after a reload", async () => {
	let page = await openPage();
	await createAndType(page);
	page.close();
	page = await openPage({ noteId: NEW() }); // asks the server first, and gets a 404
	expect(page.result.current.note.error).toBeNull();
	expect(page.result.current.note.data).toMatchObject({ id: NEW(), path: "Untitled.md" });
	expect((await openDoc(NEW()))?.ytext.toString()).toBe("One. Two. Three.");
	await page.connect();
	expect(page.result.current.note.data).toMatchObject({ content: "One. Two. Three." });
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

const OTHER = "0190cccc-0000-7000-8000-000000000001";
const creates = () => h.pushes.filter((p) => p.event === "crdt_create");
const savedDocs = async (userId: string, vault: string) =>
	(await createIndexedDbPersister(userId, vault).load()).map((o) => o.docId);

describe("a switch while an op is being sent", () => {
	it.each([
		{ what: "vault", userId: "u", vault: "another-vault" },
		{ what: "user", userId: "someone-else", vault: "their-vault" },
	])("keeps the rest for its own $what", async ({ userId, vault }) => {
		const mine = vaultId;
		let page = await openPage();
		await createAndType(page);
		act(() => page.result.current.create.mutate({ folder: "", id: OTHER, name: "Next.md" }));
		await settle();
		h.hold.add("crdt_create");
		await page.connect();
		expect(creates().map((p) => p.id)).toEqual([NEW()]); // on the wire, unanswered
		page.close();
		vaultId = vault;
		setActiveVaultId(vault);
		const next = await openPage({ userId });
		h.hold.clear();
		await next.connect();
		act(() => creates()[0]?.reply("timeout"));
		await settle();
		expect(creates().filter((p) => p.topic !== `crdt:u:${mine}`)).toEqual([]);
		expect(server.size).toBe(0);
		expect((await savedDocs("u", mine)).sort()).toEqual([NEW(), OTHER].sort());

		next.close();
		vaultId = mine;
		setActiveVaultId(mine);
		page = await openPage();
		await page.connect();
		expect([...server.keys()].sort()).toEqual([NEW(), OTHER].sort());
		expect(text(NEW())).toBe("One. Two. Three.");
	});
});

describe("a rename that waited for weeks", () => {
	const renameOffline = async () => {
		put("old", "old.md");
		const page = await openPage();
		act(() =>
			page.result.current.rename.mutate({ id: "old", old_path: "old.md", new_path: "mine.md" }),
		);
		await settle();
		page.close();
		later(60 * 24 * 30);
	};
	const told = [["“old” was moved, renamed or deleted elsewhere, so your change was not made."]];

	it("is made if the note is still where the user saw it", async () => {
		await renameOffline();
		put("old", "old.md", "2027-02-02T00:00:00Z"); // edited since, not moved
		await (await openPage()).connect();
		expect(server.get("old")?.path).toBe("mine.md");
		expect(h.toast).not.toHaveBeenCalled();
	});

	it("does not undo a newer rename", async () => {
		await renameOffline();
		put("old", "newer.md");
		await (await openPage()).connect();
		expect(server.get("old")?.path).toBe("newer.md");
		expect(h.toast.mock.calls).toEqual(told);
	});

	it("does not bring back a deleted note", async () => {
		await renameOffline();
		server.clear();
		await (await openPage()).connect();
		expect(server.size).toBe(0);
		expect(h.toast.mock.calls).toEqual(told);
	});
});

describe("the user's own edits are not somebody else's change", () => {
	it("deletes after a busy reply", async () => {
		put("old", "old.md");
		const page = await openPage();
		await page.connect();
		put("old", "old.md", "2027-01-01T00:05:00Z"); // their typing was saved, the list not told
		h.refuse.set("crdt_delete", "busy");
		act(() => page.result.current.del.mutate({ id: "old", path: "old.md" }));
		await settle();
		h.refuse.clear();
		later(1);
		await act(() => new Promise<void>((r) => setTimeout(r, 5500)));
		expect(server.size).toBe(0);
		expect(h.toast).not.toHaveBeenCalled();
	}, 20_000);

	it("deletes offline what they had just typed, but not an edit they never saw", async () => {
		const page = await openPage();
		await createAndType(page);
		await page.connect();
		const row = server.get(NEW());
		for (const seen of [true, false]) {
			act(() => h.drops.at(-1)?.());
			act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
			await settle();
			if (!seen) {
				row?.doc.getText("content").insert(0, "Theirs. ");
			}
			put(NEW(), "Untitled.md", `2027-03-0${seen ? 1 : 2}T00:00:00Z`, row?.doc);
			await page.connect();
			expect(server.has(NEW())).toBe(!seen);
			put(NEW(), "Untitled.md", "2027-03-03T00:00:00Z", row?.doc);
			await page.connect();
		}
		expect(h.toast).toHaveBeenCalledTimes(1);
	});

	it("deletes a note whose create was made but never answered", async () => {
		const page = await openPage();
		await createAndType(page);
		h.hold.add("crdt_create");
		await page.connect();
		put(NEW(), "Untitled.md");
		act(() => h.drops.at(-1)?.());
		act(() => creates()[0]?.reply("timeout"));
		await settle();
		h.hold.clear();
		act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
		await settle();
		await page.connect();
		expect(server.size).toBe(0);
		expect(h.toast).not.toHaveBeenCalled();
	});
});

describe("the text counts as sent when the server has the TEXT", () => {
	it("survives a page closed right after the create was answered", async () => {
		let page = await openPage();
		await createAndType(page);
		page.close();
		h.hold.add("crdt_msg");
		page = await openPage();
		await page.connect();
		expect(server.has(NEW())).toBe(true);
		page.close();
		h.hold.clear();
		page = await openPage();
		await page.connect();
		expect(text(NEW())).toBe("One. Two. Three.");
		expect(await savedDocs("u", vaultId)).toEqual([]);
	});

	it("survives a connection lost right after it, with the note closed and renamed", async () => {
		const page = await openPage();
		await createAndType(page);
		closeDoc(NEW());
		h.hold.add("crdt_msg");
		await page.connect();
		act(() => h.drops.at(-1)?.());
		act(() => h.pushes.at(-1)?.reply("timeout"));
		await settle();
		act(() =>
			page.result.current.rename.mutate({
				id: NEW(),
				old_path: "Untitled.md",
				new_path: "Trip.md",
			}),
		);
		await settle();
		h.hold.clear();
		await page.connect();
		expect(server.get(NEW())?.path).toBe("Trip.md");
		expect(text(NEW())).toBe("One. Two. Three.");
	});
});

describe("a new note the server refuses", () => {
	it.each(["bad_doc_id", "id_conflict"])(
		"stays in the list with its text (%s), and goes out once renamed",
		async (reason) => {
			let page = await openPage();
			await createAndType(page);
			page.close();
			page = await openPage();
			h.refuse.set("crdt_create", reason);
			await page.connect();
			await settle();
			await settle();
			const tries = creates().length;
			expect(tries).toBeLessThan(12);
			expect(page.list()).toHaveLength(1);
			expect(h.toast).toHaveBeenCalledTimes(1);
			later(60);
			await settle();
			expect(creates()).toHaveLength(tries); // not retried on its own
			expect((await openDoc(NEW()))?.ytext.toString()).toBe("One. Two. Three.");
			h.refuse.clear();
			act(() =>
				page.result.current.rename.mutate({ id: NEW(), old_path: "", new_path: "Good.md" }),
			);
			await settle();
			await settle();
			expect(server.get(NEW())?.path).toBe("Good.md");
			expect(text(NEW())).toBe("One. Two. Three.");
		},
	);

	it("over the plan limit: one message, one try, and it goes out after a delete", async () => {
		put("old", "old.md");
		const page = await openPage();
		for (let i = 0; i < 50; i++) {
			act(() => page.result.current.create.mutate({ folder: "", id: `n${i}`, name: `n${i}.md` }));
		}
		await settle();
		h.refuse.set("crdt_create", "notes_cap_reached");
		await page.connect();
		await settle();
		expect(creates()).toHaveLength(1);
		expect(h.toast).toHaveBeenCalledTimes(1);
		// #2332: the message offers the upgrade, through the shared dialog.
		const [title, options] = h.toast.mock.calls[0] ?? [];
		expect(title).toBe("You've hit your note limit");
		const upgrade = vi.fn();
		setUpgradeHandler(upgrade);
		options?.action?.onClick();
		expect(upgrade).toHaveBeenCalledWith("notes_cap_exceeded");
		setUpgradeHandler(null);
		expect(page.list()).toHaveLength(51);
		h.refuse.clear();
		act(() => page.result.current.del.mutate({ id: "old", path: "old.md" }));
		await act(() => new Promise<void>((r) => setTimeout(r, 6000)));
		expect(server.size).toBe(50);
	}, 20_000);
});

describe("two tabs: what one deleted, the other does not recreate", () => {
	it.each([
		{ notes: 2, ownOp: false },
		{ notes: 1, ownOp: true },
	])("%o", async ({ notes, ownOp }) => {
		const id = (n: number) => `0190dddd-0000-7000-8000-00000000000${n}`;
		const op = (n: number, path: string): CrdtOp => ({
			id: `op-${n}`,
			kind: "create",
			docId: id(n),
			payload: { path },
			genesis: true,
			enqueuedAt: Date.now(),
			attempts: 0,
		});
		const other = createIndexedDbPersister("u", vaultId);
		await other.load();
		await other.save([op(1, "One.md"), op(2, "Two.md")].slice(0, notes));
		const page = await openPage();
		await other.save([]); // sent, then deleted, over there
		if (ownOp) {
			await createAndType(page);
		}
		await page.connect();
		expect([...server.keys()]).toEqual(ownOp ? [NEW()] : []);
	});
});

describe("saved queues", () => {
	it("from the previous version still deliver a new note whose name was taken", async () => {
		await createIndexedDbPersister("u", vaultId).save([
			{
				id: "x",
				kind: "create",
				docId: NEW(),
				payload: { path: "Untitled.md" },
				enqueuedAt: Date.now(),
				attempts: 0,
			},
		]);
		put("theirs", "Untitled.md");
		await (await openPage()).connect();
		expect(server.get(NEW())?.path).toBe("Untitled 1.md");
	});

	it("include an op made while the queue was loading", async () => {
		const queue = new CrdtOpQueueController({
			channel: () => null,
			remapId: () => undefined,
			onDropSurfaced: () => undefined,
			onLimitSurfaced: () => undefined,
			persister: createIndexedDbPersister("u", vaultId),
			mintId: () => "early-op",
		});
		const started = queue.start();
		queue.enqueueCreate("early", "E.md", { genesis: true }).catch(() => undefined);
		await started;
		await settle();
		queue.stop();
		expect(await savedDocs("u", vaultId)).toEqual(["early"]);
	});
});

it("200 failing notes make a handful of sends an hour, not thousands", async () => {
	let now = 0;
	let sends = 0;
	const queue = new CrdtOpQueue({
		now: () => now,
		send: async () => {
			sends += 1;
			return "error";
		},
	});
	await queue.onJoined();
	for (let i = 0; i < 200; i++) {
		queue.enqueue({
			id: `${i}`,
			kind: "create",
			docId: `${i}`,
			payload: { path: `${i}.md` },
			enqueuedAt: 0,
			attempts: 0,
			genesis: true,
		});
	}
	for (; now < 3_600_000; now += 5000) {
		await queue.tick();
	}
	expect(sends).toBeLessThan(40);
	expect(queue.size()).toBe(200);
});

it("sends nothing into a dropped connection, where it would go out unchecked later", async () => {
	put("old", "old.md");
	const page = await openPage();
	await page.connect();
	act(() => h.drops.at(-1)?.());
	h.pushes.length = 0;
	act(() => page.result.current.del.mutate({ id: "old", path: "old.md" }));
	await settle();
	expect(h.pushes.filter((p) => p.event === "crdt_delete")).toEqual([]);
	server.get("old")?.doc.getText("content").insert(0, "Theirs.");
	put("old", "old.md", "2027-02-02T00:00:00Z", server.get("old")?.doc);
	await page.connect();
	expect(server.has("old")).toBe(true);
});

/** The user switches vault. The page and its React Query client live on. */
async function switchVault(page: Page, vault: string) {
	disconnectChannel();
	vaultId = vault;
	h.joins.length = 0;
	act(() => setActiveVaultId(vault));
	await connectChannel({
		userId: "u",
		vaultId: vault,
		getToken: async () => "tok",
		queryClient: page.qc,
		t: englishT,
	});
}
const renameOld = (page: Page) =>
	page.result.current.rename.mutate({ id: "old", old_path: "old.md", new_path: "mine.md" });
const moveOld = (page: Page) =>
	page.result.current.move.mutate({ ids: ["old"], target_folder: "Dir", paths: { old: "old.md" } });

describe.each([
	{ what: "rename", run: renameOld, target: "mine.md" },
	{ what: "move", run: moveOld, target: "Dir/old.md" },
])("a $what made while the browser is offline", ({ run, target }) => {
	it("stays in its own vault, and is made there later", async () => {
		const mine = vaultId;
		put("old", "old.md");
		onlineManager.setOnline(false);
		const page = await openPage();
		act(() => run(page));
		await settle();
		await switchVault(page, "vault-B");
		await page.connect();
		expect(creates()).toEqual([]);
		await switchVault(page, mine);
		await page.connect();
		expect(server.get("old")?.path).toBe(target);
	});

	it("does not undo a newer rename", async () => {
		put("old", "old.md");
		const page = await openPage();
		await page.connect();
		act(() => h.drops.at(-1)?.());
		act(() => onlineManager.setOnline(false));
		act(() => run(page));
		await settle();
		later(60);
		put("old", "newer.md");
		await page.connect();
		expect(server.get("old")?.path).toBe("newer.md");
	});
});

it("rename then delete while the browser is offline: the note is deleted", async () => {
	put("old", "old.md");
	onlineManager.setOnline(false);
	const page = await openPage();
	act(() => renameOld(page));
	await settle();
	act(() => page.result.current.del.mutate({ id: "old", path: "mine.md" }));
	await settle();
	await page.connect();
	// A rename let go after the delete would be sent on the next tick.
	await act(() => new Promise<void>((r) => setTimeout(r, 5500)));
	expect(server.size).toBe(0);
}, 20_000);

it("a folder deleted while the browser is offline is deleted in its own vault only", async () => {
	const mine = vaultId;
	onlineManager.setOnline(false);
	const page = await openPage();
	act(() => page.result.current.deleteFolder.mutate({ path: "Archive" }));
	await settle();
	expect(h.deletes).toEqual([]);
	await switchVault(page, "vault-B");
	await page.connect();
	expect(h.deletes).toEqual([`${mine} /folders/Archive?recursive=true`]);
});

it("a copy does not land in the vault the user switched to meanwhile", async () => {
	put("src", "src.md");
	const page = await openPage();
	await page.connect();
	let read: () => void = () => undefined;
	h.source = new Promise<void>((r) => {
		read = r;
	});
	act(() => page.result.current.duplicate.mutate({ src_path: "src.md", new_path: "copy.md" }));
	await settle();
	await switchVault(page, "vault-B");
	await page.connect();
	read();
	await settle();
	expect(creates()).toEqual([]);
	expect(h.toast).toHaveBeenCalledTimes(1);
});

it("a late delete goes by what the user had seen, not by what synced in since", async () => {
	const page = await openPage();
	await createAndType(page);
	await page.connect();
	act(() => h.drops.at(-1)?.());
	act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
	await settle();
	const row = server.get(NEW());
	row?.doc.getText("content").insert(0, "Theirs. ");
	// The open note catches up first when the connection is back.
	applyUpdate((await openDoc(NEW()))?.doc as Doc, encodeStateAsUpdate(row?.doc as Doc), "test");
	put(NEW(), "Untitled.md", "2027-03-01T00:00:00Z", row?.doc);
	await page.connect();
	expect(text(NEW())).toBe("Theirs. One. Two. Three.");
	expect(h.toast).toHaveBeenCalledTimes(1);
});

it("an empty new note whose create was never answered can be deleted", async () => {
	const page = await openPage();
	act(() => page.result.current.create.mutate({ folder: "", id: NEW() }));
	await settle();
	await openDoc(NEW());
	h.hold.add("crdt_create");
	await page.connect();
	put(NEW(), "Untitled.md");
	act(() => h.drops.at(-1)?.());
	act(() => creates()[0]?.reply("timeout"));
	await settle();
	h.hold.clear();
	act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
	await settle();
	await page.connect();
	expect(server.size).toBe(0);
	expect(h.toast).not.toHaveBeenCalled();
});

it.each([false, true])(
	"a new blank note deleted while connected, its create unanswered, stays deleted. Opened: %s",
	async (opened) => {
		const page = await openPage();
		await page.connect();
		h.hold.add("crdt_create");
		act(() => page.result.current.create.mutate({ folder: "", id: NEW() }));
		await settle();
		if (opened) {
			await openDoc(NEW());
			closeDoc(NEW());
		}
		put(NEW(), "Untitled.md", "2027-01-01T00:00:09Z"); // made, with the server's own date
		act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
		await settle();
		act(() => h.drops.at(-1)?.());
		act(() => creates()[0]?.reply("timeout"));
		await settle();
		h.hold.clear();
		await page.connect();
		expect(server.size).toBe(0);
		expect(h.toast).not.toHaveBeenCalled();
	},
);

it("deleting 50 notes does not read the whole list 50 times", async () => {
	const ids = Array.from({ length: 50 }, (_, i) => `n${i}`);
	for (const id of ids) {
		put(id, `${id}.md`);
	}
	const page = await openPage();
	await page.connect();
	h.treeReads = 0;
	act(() => page.result.current.batchDelete.mutate({ ids }));
	await act(() => vi.waitFor(() => expect(server.size).toBe(0), 15_000));
	await settle();
	expect(h.treeReads).toBeLessThan(4);
}, 20_000);

it("two unsent notes get two names at once", async () => {
	const page = await openPage();
	act(() => page.result.current.create.mutate({ folder: "", id: NEW() }));
	await settle();
	act(() => page.result.current.create.mutate({ folder: "", id: OTHER }));
	await settle();
	expect(page.list()?.sort()).toEqual(["Untitled 1.md", "Untitled.md"]);
	await page.connect();
	expect(creates()).toHaveLength(2);
});

it("after an upgrade, an accepted new note wakes the ones that waited", async () => {
	const page = await openPage();
	h.refuse.set("crdt_create", "notes_cap_reached");
	act(() => page.result.current.create.mutate({ folder: "", id: NEW() }));
	await settle();
	await page.connect();
	h.refuse.clear();
	act(() => page.result.current.create.mutate({ folder: "", id: OTHER }));
	await act(() => vi.waitFor(() => expect(server.size).toBe(2), 8000));
}, 20_000);

describe("another tab", () => {
	it("typed into the same unsent note and closed: its text is sent too", async () => {
		const page = await openPage();
		await createAndType(page);
		const doc = new Doc();
		const theirs = new IndexeddbPersistence(`engram-crdt/${NEW()}`, doc);
		await theirs.whenSynced;
		doc.getText("content").insert(0, "Tab two. ");
		await settle();
		await theirs.destroy();
		await page.connect();
		expect(text(NEW())).toContain("Tab two. ");
		expect(text(NEW())).toContain("One. Two. Three.");
	});

	it("made the note and closed before its text was sent: this one sends it", async () => {
		const page = await openPage();
		await createAndType(page);
		closeDoc(NEW());
		const other = createIndexedDbPersister("u", vaultId);
		const [made] = await other.load();
		put(NEW(), "Untitled.md");
		await other.save([{ ...(made as CrdtOp), id: "text-op", kind: "text", genesis: undefined }]);
		await page.connect();
		expect(text(NEW())).toBe("One. Two. Three.");
	});

	it("of the previous version neither reads nor wipes what this one saved", async () => {
		const page = await openPage();
		await createAndType(page);
		expect(await store((s) => s.get(`u:${vaultId}`))).toBeUndefined();
		await store((s) => s.put([], `u:${vaultId}`)); // it saves its own, empty list
		await page.connect();
		expect(text(NEW())).toBe("One. Two. Three.");

		// What it had saved itself is taken over, once.
		page.close();
		const old = { id: "o", kind: "create", docId: OTHER, payload: { path: "Theirs.md" } };
		await store((s) => s.put([{ ...old, enqueuedAt: Date.now(), attempts: 0 }], `u:${vaultId}`));
		await (await openPage()).connect();
		expect(server.get(OTHER)?.path).toBe("Theirs.md");
		expect(await store((s) => s.get(`u:${vaultId}`))).toBeUndefined();
	});
});

const body = (words: string) => {
	const doc = new Doc();
	doc.getText("content").insert(0, words);
	return doc;
};
/** What this browser stored of a note when it was last open here. */
async function storeHere(id: string, doc: Doc) {
	rememberCrdtDb(`engram-crdt/${id}`);
	const copy = new Doc();
	applyUpdate(copy, encodeStateAsUpdate(doc));
	const stored = new IndexeddbPersistence(`engram-crdt/${id}`, copy);
	await stored.whenSynced;
	await settle();
	await stored.destroy();
}
const store = async (run: (s: IDBObjectStore) => IDBRequest) => {
	const db = await new Promise<IDBDatabase>((resolve) => {
		const req = indexedDB.open("engram-crdt-queue", 1);
		req.onupgradeneeded = () => req.result.createObjectStore("ops");
		req.onsuccess = () => resolve(req.result);
	});
	const req = run(db.transaction("ops", "readwrite").objectStore("ops"));
	await new Promise((resolve) => {
		req.onsuccess = resolve;
	});
	db.close();
	return req.result as unknown;
};

describe("a delete before the connection is up, of a note nobody changed since the list", () => {
	const id = () => `old-${runs}`;
	/** Loads the page, deletes the note, then connects. */
	async function deleteAtPageLoad(path = "old.md", before = async () => {}) {
		const page = await openPage();
		await before();
		act(() => page.result.current.del.mutate({ id: id(), path }));
		await settle();
		await page.connect();
	}

	it("goes through when this browser holds an older copy", async () => {
		const doc = body("First.");
		await storeHere(id(), doc);
		doc.getText("content").insert(6, " Edited in Obsidian.");
		put(id(), "old.md", undefined, doc);
		await deleteAtPageLoad();
		expect(server.size).toBe(0);
		expect(h.toast).not.toHaveBeenCalled();
	});

	it("goes through when it was opened here for the first time, still blank", async () => {
		put(id(), "old.md", undefined, body("Theirs."));
		await deleteAtPageLoad("old.md", async () => {
			await openDoc(id());
		});
		expect(server.size).toBe(0);
	});

	it("goes through when it was never opened here", async () => {
		put(id(), "old.md", undefined, body("Theirs."));
		await deleteAtPageLoad();
		expect(server.size).toBe(0);
	});

	it("goes through after the server compacted it", async () => {
		await storeHere(id(), body("The text."));
		put(id(), "old.md", undefined, body("The text."));
		await deleteAtPageLoad();
		// The old copy's bytes stay here: they belong to a history the server dropped.
		expect(h.pushes.map((p) => p.event)).not.toContain("crdt_msg");
		expect(server.size).toBe(0);
	});

	it("goes through with properties", async () => {
		const doc = body("Line one.\nLine two.");
		applyParsedFrontmatter(doc, {
			order: ["title", "nums"],
			values: { title: '"Hi"', nums: "[1,2]" },
		});
		put(id(), "old.md", undefined, doc);
		await deleteAtPageLoad();
		expect(server.size).toBe(0);
	});

	// The row, with its date, is written up to a minute after the typing.
	it("keeps a note somebody is typing in, though its date is still the same", async () => {
		const doc = body("Theirs.");
		put(id(), "old.md", undefined, doc);
		doc.getText("content").insert(7, " Typed just now.");
		await deleteAtPageLoad();
		expect(text(id())).toBe("Theirs. Typed just now.");
		expect(h.toast).toHaveBeenCalledTimes(1);
		expect(h.toast.mock.calls[0]?.[0]).toContain("may have changed");
	});

	it("keeps it when the server does not say whether typing is unsaved", async () => {
		h.oldServer = true;
		put(id(), "old.md", undefined, body("Theirs."));
		await deleteAtPageLoad();
		expect(text(id())).toBe("Theirs.");
		expect(h.toast.mock.calls[0]?.[0]).toContain("may have changed");
	});

	it("keeps a note changed between the server's answer and the second delete", async () => {
		const doc = body("Theirs.");
		put(id(), "old.md", undefined, doc);
		h.onRefused.mockImplementationOnce(() => doc.getText("content").insert(0, "Now. "));
		await deleteAtPageLoad();
		expect(text(id())).toBe("Now. Theirs.");
		expect(h.toast).toHaveBeenCalledTimes(1);
	});

	it.each([false, true])("a canvas, with a card being added: %s", async (editing) => {
		const doc = new Doc();
		doc.getMap("nodes").set("n1", "a card");
		put(id(), "board.canvas", undefined, doc);
		if (editing) {
			doc.getMap("nodes").set("n2", "another");
		}
		await deleteAtPageLoad("board.canvas");
		expect(server.size).toBe(editing ? 1 : 0);
		expect(h.toast).toHaveBeenCalledTimes(editing ? 1 : 0);
	});
});

it("a new note that was never opened, its create never answered, can be deleted", async () => {
	const page = await openPage();
	act(() => page.result.current.create.mutate({ folder: "", id: NEW() }));
	await settle();
	h.hold.add("crdt_create");
	await page.connect();
	put(NEW(), "Untitled.md");
	act(() => h.drops.at(-1)?.());
	act(() => creates()[0]?.reply("timeout"));
	await settle();
	h.hold.clear();
	act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
	await settle();
	await page.connect();
	expect(server.size).toBe(0);
	expect(h.toast).not.toHaveBeenCalled();
});

describe("the previous version's list beside ours", () => {
	const oldOp = (id: string, kind: "create" | "delete", path?: string) => ({
		id,
		kind,
		docId: "old",
		payload: path ? { path } : {},
		enqueuedAt: Date.now(),
		attempts: 0,
	});
	const renameHere = async () => {
		const page = await openPage();
		act(() =>
			page.result.current.rename.mutate({ id: "old", old_path: "old.md", new_path: "mine.md" }),
		);
		await settle();
		page.close();
	};

	it("a delete made there after our rename wins", async () => {
		put("old", "old.md");
		await renameHere();
		later(60);
		await store((s) => s.put([oldOp(uuid7(), "delete")], `u:${vaultId}`));
		await (await openPage()).connect();
		expect(server.size).toBe(0);
	});

	// A page load and every connection move an op's saved time forward.
	it("our later rename wins over theirs, whatever the saved times say", async () => {
		put("old", "old.md");
		const id = uuid7();
		later(5);
		await renameHere();
		later(60);
		await store((s) => s.put([oldOp(id, "create", "theirs.md")], `u:${vaultId}`));
		await (await openPage()).connect();
		expect(server.get("old")?.path).toBe("mine.md");
	});

	it("does not hide ours when it cannot be moved", async () => {
		const ours = { ...oldOp(uuid7(), "create", "ours.md"), docId: "d2" };
		await store((s) => s.put([ours], `v2:u:${vaultId}`));
		await store((s) => s.put([oldOp(uuid7(), "create", "theirs.md")], `u:${vaultId}`));
		const full = vi.spyOn(IDBObjectStore.prototype, "put").mockImplementation(function (
			this: IDBObjectStore,
		) {
			this.transaction.abort();
			throw new Error("quota");
		});
		const loaded = await createIndexedDbPersister("u", vaultId).load();
		full.mockRestore();
		expect(loaded.map((op) => op.docId)).toEqual(["d2"]);
		expect(await store((s) => s.get(`u:${vaultId}`))).toHaveLength(1);
	});
});

it("deleting while connected opens no stored copy", async () => {
	const ids = Array.from({ length: 20 }, (_, i) => `k${i}`);
	for (const id of ids) {
		put(id, `${id}.md`);
		rememberCrdtDb(`engram-crdt/${id}`);
	}
	const page = await openPage();
	await page.connect();
	const open = vi.spyOn(indexedDB, "open");
	act(() => page.result.current.batchDelete.mutate({ ids }));
	await act(() => vi.waitFor(() => expect(server.size).toBe(0), 10_000));
	const copies = open.mock.calls.filter(([name]) => name.startsWith("engram-crdt/"));
	open.mockRestore();
	expect(copies).toEqual([]);
}, 15_000);

describe("a note's local store that does not open", () => {
	const realOpen = indexedDB.open.bind(indexedDB);
	/** What the next open of the note's store does; afterwards it works. */
	let faults: ("fail" | "late")[] = [];
	let slowMs = 0;
	let always = false;
	let letIn: (() => void)[] = [];
	let failedOpens = 0;
	// y-indexeddb leaves the failed open unhandled inside, which would fail the run.
	const vitestListeners = process.listeners("unhandledRejection");
	const ignoreInjected = (err: unknown, promise: Promise<unknown>) => {
		if (!String(err).includes("disk broken")) {
			for (const listener of vitestListeners) {
				listener(err, promise);
			}
		}
	};

	beforeEach(() => {
		faults = [];
		slowMs = 0;
		always = false;
		letIn = [];
		failedOpens = 0;
		process.removeAllListeners("unhandledRejection");
		process.on("unhandledRejection", ignoreInjected);
		indexedDB.open = (name: string, version?: number) => {
			const fault =
				name === `engram-crdt/${NEW()}`
					? (faults.shift() ?? (always ? "fail" : slowMs && "slow"))
					: false;
			if (!fault) {
				return realOpen(name, version);
			}
			const request = {} as { -readonly [K in keyof IDBOpenDBRequest]: IDBOpenDBRequest[K] };
			if (fault === "fail") {
				failedOpens += 1;
				const error = new DOMException("disk broken", "UnknownError");
				setTimeout(() => request.onerror?.({ target: { error } } as never), 0);
			} else {
				const go = () => {
					const real = realOpen(name, version);
					real.onupgradeneeded = (e) => request.onupgradeneeded?.(e);
					real.onsuccess = (e) => request.onsuccess?.(e);
				};
				if (fault === "slow") {
					setTimeout(go, slowMs);
				} else {
					letIn.push(go);
				}
			}
			return request as IDBOpenDBRequest;
		};
	});
	afterEach(async () => {
		indexedDB.open = realOpen;
		await settle();
		process.removeListener("unhandledRejection", ignoreInjected);
		for (const listener of vitestListeners) {
			process.on("unhandledRejection", listener);
		}
	});

	/** A note typed offline whose text only the local store holds. */
	async function typedAndClosed() {
		put("a", "a.md");
		put("b", "b.md");
		const page = await openPage();
		await createAndType(page);
		closeDoc(NEW());
		await settle();
		h.pushes.length = 0; // what the editor tried to send while offline
		return page;
	}
	/** Frames with text in them; a handshake has none. */
	const textsSent = () => h.pushes.filter((p) => p.b64?.startsWith("AAI")).length;
	const arrived = () => text(NEW()) === "One. Two. Three.";
	const arrives = (ms: number) => act(() => vi.waitUntil(arrived, { timeout: ms, interval: 50 }));

	it("once: the text arrives exactly once", async () => {
		const page = await typedAndClosed();
		faults = ["fail"];
		await page.connect();
		await arrives(12_000);
		await settle();
		expect(failedOpens).toBe(1);
		expect(textsSent()).toBe(1);
		expect(h.toast).not.toHaveBeenCalled();
	}, 20_000);

	it("ever: other notes go on, and the text is still there to send after a reload", async () => {
		let page = await typedAndClosed();
		always = true;
		await page.connect();
		act(() => page.result.current.del.mutate({ id: "a", path: "a.md" }));
		act(() => page.result.current.create.mutate({ folder: "", id: OTHER }));
		// Two notes, so either may be first.
		await act(() => vi.waitUntil(() => server.has(OTHER) && !server.has("a"), 3000));
		expect(text(NEW())).toBe("");
		page.close();
		page = await openPage();
		await page.connect();
		expect(text(NEW())).toBe("");
		page.close();
		always = false;
		page = await openPage();
		await page.connect();
		expect(text(NEW())).toBe("One. Two. Three.");
	}, 20_000);

	it("late, after the wait is over: the text is sent once, and others did not wait for it", async () => {
		const page = await typedAndClosed();
		faults = ["late"];
		await page.connect();
		act(() => page.result.current.del.mutate({ id: "a", path: "a.md" }));
		await act(() => vi.waitFor(() => expect(server.has("a")).toBe(false), 14_000));
		expect(textsSent()).toBe(0);
		act(() => letIn[0]?.());
		await settle();
		expect(textsSent()).toBe(0); // the late answer is nobody's any more
		await arrives(12_000);
		await act(() => new Promise<void>((r) => setTimeout(r, 6000)));
		expect(textsSent()).toBe(1);
	}, 40_000);

	it.each(["rename", "delete"])(
		"a %s of the note does not overtake its text",
		async (what) => {
			const page = await typedAndClosed();
			always = true;
			await page.connect();
			h.pushes.length = 0;
			act(() => {
				if (what === "delete") {
					page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" });
				} else {
					const names = { old_path: "Untitled.md", new_path: "Named.md" };
					page.result.current.rename.mutate({ id: NEW(), ...names });
				}
			});
			await settle();
			await settle();
			expect(h.pushes).toEqual([]);
			always = false;
			const done = () =>
				what === "delete" ? !server.has(NEW()) : server.get(NEW())?.path === "Named.md";
			await act(() => vi.waitFor(() => expect(done()).toBe(true), 15_000));
			expect(h.pushes.map((p) => p.event)).toEqual([
				"crdt_msg",
				what === "delete" ? "crdt_delete" : "crdt_create",
			]);
			expect(h.toast).not.toHaveBeenCalled();
		},
		30_000,
	);

	it("slowly every time, slower than the wait: the text arrives exactly once", async () => {
		const page = await typedAndClosed();
		slowMs = 6000;
		await page.connect();
		await arrives(25_000);
		await act(() => new Promise<void>((r) => setTimeout(r, 6000)));
		expect(textsSent()).toBe(1);
		expect(h.toast).not.toHaveBeenCalled();
	}, 45_000);

	it("slowly every time: text another tab stored after the read is sent too", async () => {
		const page = await typedAndClosed();
		slowMs = 6000;
		await page.connect();
		await act(() => new Promise<void>((r) => setTimeout(r, 6500)));
		expect(textsSent()).toBe(0);
		slowMs = 0;
		const other = new Doc();
		const tab = new IndexeddbPersistence(`engram-crdt/${NEW()}`, other);
		await tab.whenSynced;
		other.getText("content").insert(other.getText("content").length, " Four.");
		await settle();
		await tab.destroy();
		await act(() => vi.waitUntil(() => text(NEW()) !== "", { timeout: 25_000, interval: 50 }));
		expect(text(NEW())).toBe("One. Two. Three. Four.");
	}, 45_000);

	it("slowly every time: a late delete of a stored note goes out", async () => {
		await storeHere(NEW(), body("Mine."));
		put(NEW(), "old.md", undefined, body("Mine."));
		const page = await openPage();
		slowMs = 6000;
		act(() => page.result.current.del.mutate({ id: NEW(), path: "old.md" }));
		await settle();
		await page.connect();
		await act(() => vi.waitUntil(() => server.size === 0, { timeout: 35_000, interval: 50 }));
	}, 45_000);

	it("slowly every time, with the note open: a rename goes out, and the text only once", async () => {
		const page = await openPage();
		await createAndType(page);
		h.pushes.length = 0;
		slowMs = 3000;
		act(() => {
			const names = { old_path: "Untitled.md", new_path: "Named.md" };
			page.result.current.rename.mutate({ id: NEW(), ...names });
		});
		await page.connect();
		await act(() =>
			vi.waitUntil(() => server.get(NEW())?.path === "Named.md", { timeout: 35_000, interval: 50 }),
		);
		await act(() => new Promise<void>((r) => setTimeout(r, 6000)));
		expect(text(NEW())).toBe("One. Two. Three.");
		expect(textsSent()).toBe(1);
	}, 50_000);

	it("ever, with the note open: what was typed still goes out", async () => {
		const page = await openPage();
		await createAndType(page);
		h.pushes.length = 0; // what the editor tried to send while offline
		always = true;
		await page.connect();
		await arrives(5000);
		const before = failedOpens;
		// It keeps trying to read what other tabs stored, without sending this again.
		await act(() =>
			vi.waitUntil(() => failedOpens > before + 1, { timeout: 12_000, interval: 50 }),
		);
		expect(textsSent()).toBe(1);
	}, 20_000);

	it("late delete of a stored note: it is tried again, and others go on", async () => {
		await storeHere(NEW(), body("Mine."));
		put(NEW(), "old.md", undefined, body("Mine."));
		put("a", "a.md");
		const page = await openPage();
		always = true;
		act(() => page.result.current.del.mutate({ id: NEW(), path: "old.md" }));
		act(() => page.result.current.del.mutate({ id: "a", path: "a.md" }));
		await settle();
		await page.connect();
		expect([...server.keys()]).toEqual([NEW()]);
		always = false;
		await act(() => vi.waitFor(() => expect(server.size).toBe(0), 15_000));
	}, 30_000);
});

// #3255: an edit of a note the server already has, typed while it cannot get there.
describe("an edit to an existing note without a connection", () => {
	/** Its own per test: this browser keeps what it stored of a note. */
	const OLD = () => `0190dddd-0000-7000-8000-0000000001${String(runs).padStart(2, "0")}`;
	const edits = () => h.pushes.filter((p) => p.event === "crdt_msg");
	const saved = () => createIndexedDbPersister("u", vaultId).load();
	/** A connected page with the note open and synced. */
	const openSynced = async () => {
		const doc = new Doc();
		doc.getText("content").insert(0, "Old. ");
		put(OLD(), "old.md", undefined, doc);
		const page = await openPage();
		await page.connect();
		const note = await openDoc(OLD());
		enroll(OLD());
		await settle();
		if (note?.ytext.toString() !== "Old. ") {
			throw new Error("not synced");
		}
		return { page, note };
	};
	/** The connection is gone: nothing sent from now on arrives. */
	const drop = () => {
		h.hold.add("crdt_msg");
		act(() => h.drops.at(-1)?.());
	};
	const type = async (note: Awaited<ReturnType<typeof openDoc>>, words: string) => {
		note?.ytext.insert(note.ytext.length, words);
		await settle();
	};

	it.each(["another note open", "the page reloaded"])("is sent with %s", async (how) => {
		const { page: first, note } = await openSynced();
		let page = first;
		drop();
		await type(note, "New.");
		closeDoc(OLD());
		await settle();
		if (how === "the page reloaded") {
			page.close();
			page = await openPage();
		}
		expect(text(OLD())).toBe("Old. ");
		h.hold.clear();
		await page.connect();
		expect(text(OLD())).toBe("Old. New.");
		expect(await saved()).toEqual([]);
		expect(h.toast).not.toHaveBeenCalled();
	});

	it("is saved as one op, however much is typed", async () => {
		const { note } = await openSynced();
		drop();
		await type(note, "a");
		const [op] = await saved();
		await type(note, "b");
		await type(note, "c");
		expect(op).toMatchObject({ kind: "text", docId: OLD(), payload: { path: "old.md" } });
		expect((await saved()).map((o) => o.id)).toEqual([op?.id]);
	});

	it("is not lost when it is typed while the earlier part is on its way", async () => {
		const { page, note } = await openSynced();
		drop();
		await type(note, "One. ");
		h.pushes.length = 0;
		await page.connect(); // its text is sent, and gets no answer
		const [sending] = edits();
		await type(note, "Two.");
		page.close();
		act(() => sending?.reply("ok", {}));
		h.hold.clear();
		await (await openPage()).connect();
		expect(text(OLD())).toBe("Old. One. Two.");
	});

	it("is sent later when the server refused it", async () => {
		const { page, note } = await openSynced();
		h.refuse.set("crdt_msg", "busy");
		await type(note, "New.");
		page.close();
		h.refuse.clear();
		await (await openPage()).connect();
		expect(text(OLD())).toBe("Old. New.");
	});

	it("is sent later when the page went away before the answer", async () => {
		const { page, note } = await openSynced();
		h.hold.add("crdt_msg");
		await type(note, "New.");
		expect(await saved()).toEqual([]); // it can still be answered
		page.close();
		h.hold.clear();
		await (await openPage()).connect();
		expect(text(OLD())).toBe("Old. New.");
	});

	it("that gets no answer for seconds is saved, and withdrawn once it has one", async () => {
		const { note } = await openSynced();
		h.hold.add("crdt_msg");
		h.pushes.length = 0;
		await type(note, "New.");
		await act(() => new Promise<void>((r) => setTimeout(r, 3200)));
		expect((await saved()).map((o) => o.docId)).toEqual([OLD()]);
		const [push] = edits();
		act(() => push?.reply("ok", {}));
		await settle();
		expect(await saved()).toEqual([]);
		expect(edits()).toHaveLength(1); // slow is not lost: not sent twice
	}, 10_000);

	it("leaves nothing to send when the server has it", async () => {
		const { page, note } = await openSynced();
		await type(note, "New.");
		closeDoc(OLD());
		expect(await saved()).toEqual([]);
		act(() => h.drops.at(-1)?.());
		h.pushes.length = 0;
		await page.connect();
		expect(edits()).toEqual([]);
	});

	it("goes out before a rename made after it", async () => {
		const { page, note } = await openSynced();
		drop();
		await type(note, "New.");
		act(() =>
			page.result.current.rename.mutate({ id: OLD(), old_path: "old.md", new_path: "mine.md" }),
		);
		await settle();
		page.close();
		h.hold.clear();
		await (await openPage()).connect();
		expect(server.get(OLD())?.path).toBe("mine.md");
		expect(text(OLD())).toBe("Old. New.");
	});

	it("goes out after a rename made before it, also when the name was taken", async () => {
		const { page, note } = await openSynced();
		put("theirs", "mine.md");
		drop();
		act(() =>
			page.result.current.rename.mutate({ id: OLD(), old_path: "old.md", new_path: "mine.md" }),
		);
		await settle();
		await type(note, "New.");
		page.close();
		h.hold.clear();
		await (await openPage()).connect();
		expect(server.get(OLD())?.path).toBe("old.md");
		expect(text(OLD())).toBe("Old. New.");
	});

	it("of a note deleted elsewhere: the user is told, and it is not listed again", async () => {
		const { page: first, note } = await openSynced();
		drop();
		await type(note, "New.");
		first.close();
		server.clear();
		h.hold.clear();
		const page = await openPage();
		expect(page.list()).toEqual([]);
		await page.connect();
		expect(server.size).toBe(0);
		expect(h.toast.mock.calls).toEqual([
			["“old” was moved, renamed or deleted elsewhere, so your change was not made."],
		]);
		expect(await saved()).toEqual([]);
	});

	it("of a note the server compacted meanwhile is carried over", async () => {
		const { page: first, note } = await openSynced();
		drop();
		await type(note, "New.");
		first.close();
		h.hold.clear();
		const page = await openPage();
		const compacted = new Doc();
		h.stale = {
			gen: 3,
			rebase: (b64) => {
				const theirs = new Doc();
				applyUpdate(theirs, fromB64(b64));
				compacted.getText("content").insert(0, theirs.getText("content").toString());
				put(OLD(), "old.md", undefined, compacted);
			},
		};
		await page.connect();
		later(1);
		await act(() => new Promise<void>((r) => setTimeout(r, 5500)));
		expect(text(OLD())).toBe("Old. New.");
		expect(await saved()).toEqual([]);
		expect(h.toast).not.toHaveBeenCalled();
	}, 20_000);

	it("is written down when the page goes into the background", async () => {
		const { note } = await openSynced();
		h.hold.add("crdt_msg");
		await type(note, "New.");
		const hidden = vi.spyOn(document, "visibilityState", "get").mockReturnValue("hidden");
		document.dispatchEvent(new Event("visibilitychange"));
		hidden.mockRestore();
		await settle();
		expect((await saved()).map((o) => o.docId)).toEqual([OLD()]);
	});

	it("is known to the sign-out check, which gets it sent", async () => {
		const { page, note } = await openSynced();
		drop();
		await type(note, "New.");
		closeDoc(OLD());
		expect(pendingOps().map((o) => o.docId)).toEqual([OLD()]);
		expect(isSendingHeldOps()).toBe(false);
		await page.connect(); // tried, and no answer
		act(() => edits().at(-1)?.reply("error", { reason: "busy" }));
		await settle();
		h.hold.clear();
		expect(isSendingHeldOps()).toBe(true);
		sendHeldOps(); // does not wait for the next retry
		await settle();
		await settle();
		expect(isSendingHeldOps()).toBe(false);
		expect(text(OLD())).toBe("Old. New.");
	});

	it("is still owed when it fails after a later edit was answered", async () => {
		const { page, note } = await openSynced();
		h.hold.add("crdt_msg");
		h.pushes.length = 0;
		await type(note, "One. ");
		act(() => edits()[0]?.reply("error", { reason: "room_unavailable" }));
		await settle();
		const [, op] = edits();
		await type(note, "Two.");
		const second = edits().at(-1);
		const hidden = vi.spyOn(document, "visibilityState", "get").mockReturnValue("hidden");
		document.dispatchEvent(new Event("visibilitychange"));
		hidden.mockRestore();
		act(() => op?.reply("error", { reason: "room_unavailable" }));
		await settle();
		act(() => second?.reply("ok", {}));
		await settle();
		closeDoc(OLD());
		page.close();
		h.hold.clear();
		await (await openPage()).connect();
		expect(text(OLD())).toBe("Old. One. Two.");
	});

	it("is still owed when it fails while a rename sends the text before it", async () => {
		const { page, note } = await openSynced();
		drop();
		await type(note, "One. ");
		act(() =>
			page.result.current.rename.mutate({ id: OLD(), old_path: "old.md", new_path: "mine.md" }),
		);
		await settle();
		h.pushes.length = 0;
		h.hold.add("crdt_msg");
		await page.connect();
		// The first is the handshake of the open note, then the text the rename waits for.
		const [, first] = edits();
		await type(note, "Two.");
		const second = edits().at(-1);
		act(() => second?.reply("error", { reason: "busy" }));
		await settle();
		closeDoc(OLD());
		act(() => first?.reply("ok", {}));
		await settle();
		await settle();
		expect((await saved()).map((o) => o.kind)).toEqual(["text"]);
	});

	it.each([
		{ why: "onboarding_required", kept: true },
		{ why: "account_suspended", kept: true },
		{ why: "account_deleted", kept: false },
	])("outlives a refused account ($why): $kept", async ({ why, kept }) => {
		const { page, note } = await openSynced();
		drop();
		await type(note, "New.");
		const [op] = await saved();
		page.close();
		const persister = createIndexedDbPersister("u", vaultId);
		const ctrl = new CrdtOpQueueController({
			channel: () => null,
			remapId: () => undefined,
			onDropSurfaced: () => undefined,
			onLimitSurfaced: () => undefined,
			persister,
			mintId: uuid7,
		});
		await ctrl.start();
		// What a rename rolled back by the refusal leaves: the text, at its old path.
		ctrl.enqueueCreate(OLD(), "mine.md", { from: "old.md" }).catch(() => undefined);
		ctrl.refuse(why);
		const during = ctrl.oweText("typed-meanwhile", () => ({ path: "b.md", base: "AA==" }));
		expect(during !== undefined).toBe(kept);
		await settle();
		ctrl.stop();
		await settle();
		const left = (await saved()).filter((o) => o.docId === OLD());
		expect(left).toHaveLength(kept ? 1 : 0);
		if (kept) {
			expect(left[0]).toMatchObject({
				kind: "text",
				edit: true,
				payload: { path: "old.md" },
				base: op?.base,
			});
		}
	});

	it("is not written down again by a timer after another tab signed out", async () => {
		const { note } = await openSynced();
		h.hold.add("crdt_msg");
		await type(note, "New.");
		markWiped(); // the other tab
		await act(() => new Promise<void>((r) => setTimeout(r, 3200)));
		expect(await saved()).toEqual([]);
	}, 10_000);

	it("reading a stored note is not an edit", async () => {
		const { page: first } = await openSynced();
		first.close();
		await openPage();
		await openDoc(OLD());
		await settle();
		expect(await saved()).toEqual([]);
	});
});

// #3227: the refusal can end (terms accepted, no longer suspended).
describe.each(["onboarding_required", "account_suspended"])("a join refused: %s", (reason) => {
	const creates = () => h.pushes.filter((p) => p.event === "crdt_create");
	const accepted = async (page: Page) => {
		h.listFails = false;
		await page.connect();
	};

	it.each([false, true])("keeps an unsent note and sends it once (reload: %s)", async (reload) => {
		let page = await openPage();
		await createAndType(page);
		await page.refuse(reason);
		if (reload) {
			page.close();
			page = await openPage();
			await page.refuse(reason);
		}
		expect(page.list()).toEqual(["Untitled.md"]);
		expect(page.qc.getQueryData<VaultTree>(["vault-tree", vaultId])?.notes[0]?.pending).toBe(true);
		expect(creates()).toEqual([]);
		await accepted(page);
		await page.connect();
		expect(creates()).toHaveLength(1);
		expect(text(NEW())).toBe("One. Two. Three.");
		expect(page.list()).toEqual(["Untitled.md"]);
	});

	it.each(["before", "after"])("a rename made %s it holds", async (when) => {
		const page = await openPage();
		await createAndType(page);
		if (when === "after") {
			await page.refuse(reason);
		}
		const names = { old_path: "Untitled.md", new_path: "Trip.md" };
		act(() => page.result.current.rename.mutate({ id: NEW(), ...names }));
		await settle();
		if (when === "before") {
			await page.refuse(reason);
		}
		expect(page.list()).toEqual(["Trip.md"]);
		await accepted(page);
		expect([...server.values()].map((r) => r.path)).toEqual(["Trip.md"]);
		expect(text(NEW())).toBe("One. Two. Three.");
	});

	it.each(["before", "after"])("a delete made %s it holds", async (when) => {
		const page = await openPage();
		await createAndType(page);
		if (when === "after") {
			await page.refuse(reason);
		}
		act(() => page.result.current.del.mutate({ id: NEW(), path: "Untitled.md" }));
		await settle();
		if (when === "before") {
			await page.refuse(reason);
		}
		expect(page.list()).toEqual([]);
		await accepted(page);
		expect(server.size).toBe(0);
		expect(page.list()).toEqual([]);
	});

	it.each(["before", "after"])(
		"a batch made %s it holds for the unsent note only",
		async (when) => {
			put("old", "old.md");
			put("gone", "gone.md");
			const page = await openPage();
			await createAndType(page);
			if (when === "after") {
				await page.refuse(reason);
			}
			const paths = { [NEW()]: "Untitled.md", old: "old.md" };
			act(() =>
				page.result.current.move.mutate({ ids: [NEW(), "old"], target_folder: "Trips", paths }),
			);
			await settle();
			if (when === "before") {
				await page.refuse(reason);
			}
			expect(page.list()?.sort()).toEqual(["Trips/Untitled.md", "gone.md", "old.md"]);
			act(() => page.result.current.batchDelete.mutate({ ids: [NEW(), "gone"] }));
			await settle();
			expect(page.list()?.sort()).toEqual(["gone.md", "old.md"]);
			await accepted(page);
			expect([...server.keys()].sort()).toEqual(["gone", "old"]);
			expect(server.get("old")?.path).toBe("old.md");
		},
	);

	it.each([
		{ what: "another user", userId: "someone-else", sameVault: true },
		{ what: "another vault", userId: "u", sameVault: false },
	])("$what gets none of it", async ({ userId, sameVault }) => {
		const page = await openPage();
		await createAndType(page);
		await page.refuse(reason);
		page.close();
		h.pushes.length = 0;
		h.listFails = false;
		if (!sameVault) {
			vaultId = `${vaultId}-other`;
			setActiveVaultId(vaultId);
		}
		const next = await openPage({ userId });
		await next.connect();
		expect(next.list()).toEqual([]);
		expect(h.pushes).toEqual([]);
		expect(server.size).toBe(0);
	});

	it("a sign-out ends it", async () => {
		const page = await openPage();
		await createAndType(page);
		await page.refuse(reason);
		markWiped();
		await accepted(page);
		expect(creates()).toEqual([]);
		expect(server.size).toBe(0);
	});
});

it("a deleted account drops an unsent note", async () => {
	const page = await openPage();
	await createAndType(page);
	await page.refuse("account_deleted");
	expect(page.list()).toEqual([]);
	expect(pendingOps()).toEqual([]);
});
