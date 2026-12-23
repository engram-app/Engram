import "fake-indexeddb/auto";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { CrdtOpError } from "../api/crdt-ops";
import { wipeCrdtIndexedDb } from "./idb-wipe";
import { CrdtOpQueueController, type CrdtOpQueueControllerDeps } from "./op-queue-controller";
import { createIndexedDbPersister, QUEUE_DB_NAME } from "./op-queue-persist";
import { uuid7 } from "./uuid7";

// The queue and its saved list are real, one controller per tab; only the server is
// a fake. A list that is gone does not mean that the notes in it were sent.
const server = new Map<string, string>();
const deleted = new Set<string>();
/** Every create that reached the server, and the notes it made. */
const creates: string[] = [];
const made: string[] = [];

const wait = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
/** Longer than it takes the queue to write its list. */
const SAVED_MS = 600;

const cleared = () =>
	new Promise<void>((resolve) => {
		const req = indexedDB.deleteDatabase(QUEUE_DB_NAME);
		req.onsuccess = () => resolve();
	});
const savedNotes = async () =>
	(await createIndexedDbPersister("u", "v").load()).map((op) => op.docId);

function create(id: string, path: string, isNew = false): string {
	creates.push(id);
	if (isNew && deleted.has(id)) {
		throw new CrdtOpError("recently_deleted", "crdt_create");
	}
	if (!server.has(id)) {
		made.push(id);
	}
	if (!(isNew && server.has(id))) {
		server.set(id, path);
	}
	return id;
}

const pages: CrdtOpQueueController[] = [];
async function openTab(over: Partial<CrdtOpQueueControllerDeps> = {}, answer = async () => {}) {
	const page = new CrdtOpQueueController({
		scope: "u:v",
		channel: () => ({
			scope: "u:v",
			crdtCreate: async (id, path, isNew) => {
				const to = create(id, path, isNew);
				await answer();
				return to;
			},
			crdtDelete: async (id) => ({ doc_id: id }),
		}),
		serverRow: async (id) => {
			const path = server.get(id);
			return path === undefined ? null : { path, updated_at: "1" };
		},
		remapId: () => undefined,
		onDropSurfaced: () => undefined,
		onLimitSurfaced: () => undefined,
		persister: createIndexedDbPersister("u", "v"),
		mintId: uuid7,
		tickMs: 20,
		...over,
	});
	pages.push(page);
	await page.start();
	return page;
}
function newNote(page: CrdtOpQueueController): string {
	const id = uuid7();
	page.enqueueCreate(id, "Untitled.md", { genesis: true }).catch(() => undefined);
	return id;
}

beforeEach(async () => {
	for (const page of pages.splice(0)) {
		page.stop();
	}
	await wait(20);
	await cleared();
	localStorage.clear();
	server.clear();
	deleted.clear();
	creates.length = 0;
	made.length = 0;
});

describe("the browser lost the saved list, the tab is still open", () => {
	it("sends a new note once the connection is back, once", async () => {
		const page = await openTab();
		const id = newNote(page);
		await wait(SAVED_MS);
		expect(await savedNotes()).toEqual([id]);
		await cleared();
		await page.joined();
		await wait(SAVED_MS);
		expect(creates).toEqual([id]);
		expect(await savedNotes()).toEqual([]);
	});

	it("saves the note again before it sends it", async () => {
		const page = await openTab({}, () => new Promise(() => undefined));
		const id = newNote(page);
		await wait(SAVED_MS);
		await cleared();
		page.joined().catch(() => undefined);
		await vi.waitFor(() => expect(creates).toEqual([id]));
		expect(await savedNotes()).toEqual([id]);
	});

	it("sends what an earlier page left, lost between reading and sending it", async () => {
		const first = await openTab();
		const id = newNote(first);
		await wait(SAVED_MS);
		first.stop();
		const page = await openTab();
		await cleared();
		await page.joined();
		expect(creates).toEqual([id]);
	});

	it("does not send twice when it is lost between sending and the answer", async () => {
		let answer = () => {};
		const answered = new Promise<void>((r) => {
			answer = r;
		});
		const page = await openTab({}, () => answered);
		const id = newNote(page);
		await wait(SAVED_MS);
		page.joined().catch(() => undefined);
		await vi.waitFor(() => expect(creates).toEqual([id]));
		await cleared();
		answer();
		await wait(SAVED_MS);
		await page.joined();
		expect(creates).toEqual([id]);
		expect(await savedNotes()).toEqual([]);
	});

	it("makes one note when two tabs hold it", async () => {
		const a = await openTab();
		const id = newNote(a);
		await wait(SAVED_MS);
		const b = await openTab();
		await cleared();
		await Promise.all([a.joined(), b.joined()]);
		await wait(SAVED_MS);
		expect(made).toEqual([id]);
		expect(server.size).toBe(1);
		expect(a.size() + b.size()).toBe(0);
	});
});

describe("another tab finished it", () => {
	it("is not sent again, also when the note was deleted since", async () => {
		const a = await openTab();
		const id = newNote(a);
		await wait(SAVED_MS);
		const b = await openTab();
		await b.joined();
		await wait(SAVED_MS);
		expect(creates).toEqual([id]);
		server.delete(id);
		await a.joined();
		expect(creates).toEqual([id]);
		expect(a.size()).toBe(0);
	});

	it("does not bring back a note when nobody can tell any more", async () => {
		const a = await openTab();
		const id = newNote(a);
		await wait(SAVED_MS);
		const b = await openTab();
		await b.joined();
		await wait(SAVED_MS);
		await cleared();
		server.delete(id);
		deleted.add(id);
		await a.joined();
		expect(server.size).toBe(0);
		expect(a.size()).toBe(0);
	});
});

describe("the app wiped the stores in another tab: sign-out or another account", () => {
	it("sends nothing and writes nothing back", async () => {
		const page = await openTab();
		const id = uuid7();
		const result = page.enqueueCreate(id, "Untitled.md", { genesis: true });
		const refused = expect(result).rejects.toMatchObject({ reason: "signed_out" });
		await wait(SAVED_MS);
		await wipeCrdtIndexedDb();
		await page.joined();
		await refused;
		await wait(SAVED_MS);
		page.stop();
		await wait(50);
		expect(creates).toEqual([]);
		expect(await savedNotes()).toEqual([]);
	});

	it("stops a note that is already on its way out", async () => {
		let wiped = Promise.resolve();
		const page = await openTab({
			serverRow: async () => {
				wiped = wipeCrdtIndexedDb();
				await wiped;
				return null;
			},
		});
		newNote(page);
		await wait(SAVED_MS);
		// Held, so the server's row is read first.
		await page.joined();
		await wait(SAVED_MS);
		expect(creates).toEqual([]);
		expect(await savedNotes()).toEqual([]);
	});

	it("does not write a list that was waiting to be saved", async () => {
		const page = await openTab();
		newNote(page);
		await wipeCrdtIndexedDb();
		page.stop();
		await wait(SAVED_MS);
		expect(await savedNotes()).toEqual([]);
	});

	it("keeps and sends what is made after it", async () => {
		const page = await openTab();
		const old = newNote(page);
		await wait(SAVED_MS);
		await wipeCrdtIndexedDb();
		const id = newNote(page);
		await wait(SAVED_MS);
		expect(await savedNotes()).toEqual([id]);
		await page.joined();
		expect(creates).toEqual([id]);
		expect(creates).not.toContain(old);
	});
});

it("a rename before the answer came reaches a note that was made already", async () => {
	const page = await openTab({}, () => new Promise(() => undefined));
	const id = newNote(page);
	page.joined().catch(() => undefined);
	await vi.waitFor(() => expect(server.get(id)).toBe("Untitled.md"));
	page.stop();
	const next = await openTab();
	next.enqueueCreate(id, "Named.md", { from: "Untitled.md" }).catch(() => undefined);
	await next.joined();
	await vi.waitFor(() => expect(server.get(id)).toBe("Named.md"));
	expect(made).toEqual([id]);
});
