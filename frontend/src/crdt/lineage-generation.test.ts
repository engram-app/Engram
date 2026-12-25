import { afterEach, describe, expect, it, vi } from "vitest";
import * as Y from "yjs";
import { CrdtChannel } from "./channel";
import { CrdtManager } from "./manager";
import {
	__lineageRecovery,
	closeDoc,
	handleLineageStale,
	openDoc,
	type RebaseReply,
	startCrdtSession,
	stopCrdtSession,
	subscribeToDocReset,
} from "./session";

// The lineage generation (backend `CrdtGeneration`): a compacted note is a new
// Yjs lineage, and bytes of one lineage must never meet a doc of another
// (#958 doubled the text that way). Each test uses its own note id: the
// IndexedDB store is shared (fake-indexeddb).
let n = 0;
const nextId = () => `gen-note-${Date.now()}-${n++}`;
const mkManager = () => new CrdtManager({ onUpdate: () => {} });

function updateFrame(text: string): string {
	const doc = new Y.Doc();
	doc.getText("content").insert(0, text);
	let frame = "";
	const ch = new CrdtChannel({
		manager: mkManager(),
		send: (_id, f) => {
			frame = f;
		},
	});
	ch.sendUpdateRaw("x", Y.encodeStateAsUpdate(doc));
	return frame;
}

describe("CrdtChannel generation tags", () => {
	it("tags every frame with the local doc's generation", async () => {
		const id = nextId();
		const mgr = mkManager();
		const send = vi.fn();
		const ch = new CrdtChannel({ manager: mgr, send });
		await ch.startSync(id);
		expect(send.mock.calls[0]![2]).toBe(0);

		await mgr.setGen(id, 2);
		ch.sendUpdateRaw(id, new Uint8Array([0, 0]));
		expect(send.mock.calls.at(-1)![2]).toBe(2);
	});

	it("drops a frame of another generation; a newer one starts recovery", async () => {
		const id = nextId();
		const mgr = mkManager();
		const onMismatchNewer = vi.fn();
		const ch = new CrdtChannel({
			manager: mgr,
			send: () => {},
			onGenerationMismatch: onMismatchNewer,
		});
		await mgr.getDoc(id);

		await ch.handleFrame(id, updateFrame("from-gen-1"), 1);
		expect((await mgr.getSharedText(id)).toString()).toBe("");
		expect(onMismatchNewer).toHaveBeenCalledWith(id, 1);

		await ch.handleFrame(id, updateFrame("same-gen"), 0);
		expect((await mgr.getSharedText(id)).toString()).toBe("same-gen");
	});
});

describe("CrdtChannel: an OLDER generation", () => {
	it("is dropped and still reported: a late frame or a restored server", async () => {
		const id = nextId();
		const mgr = mkManager();
		const onMismatch = vi.fn();
		const ch = new CrdtChannel({ manager: mgr, send: () => {}, onGenerationMismatch: onMismatch });
		await mgr.setGen(id, 2);

		await ch.handleFrame(id, updateFrame("restored-gen-0"), 0);
		expect((await mgr.getSharedText(id)).toString()).toBe("");
		expect(onMismatch).toHaveBeenCalledWith(id, 0);
	});
});

describe("CrdtManager generation storage", () => {
	it("persists the generation with the doc", async () => {
		const id = nextId();
		const a = mkManager();
		await a.setGen(id, 3);
		a.closeDoc(id);

		const b = mkManager();
		await b.getDoc(id);
		expect(b.getGen(id)).toBe(3);
	});

	it("resetDoc drops the old doc and its stored data, then records the generation", async () => {
		const id = nextId();
		const a = mkManager();
		(await a.getSharedText(id)).insert(0, "old lineage text");
		await a.resetDoc(id, 1);
		expect((await a.getSharedText(id)).toString()).toBe("");
		expect(a.getGen(id)).toBe(1);
		a.closeDoc(id);

		const b = mkManager();
		expect((await b.getSharedText(id)).toString()).toBe("");
		expect(b.getGen(id)).toBe(1);
	});
});

describe("lineage recovery", () => {
	afterEach(() => stopCrdtSession());

	async function staleSession(reply: RebaseReply, keepConflictCopy = vi.fn(async () => {})) {
		const id = nextId();
		const rebase = vi.fn(async () => reply);
		startCrdtSession({ vaultId: "v", push: () => {}, rebase, keepConflictCopy });
		const h = await openDoc(id);
		h!.ytext.insert(0, "offline edit");
		const resets: string[] = [];
		const unsub = subscribeToDocReset((r) => resets.push(r));
		handleLineageStale(id, 1);
		await __lineageRecovery(id);
		unsub();
		return { id, rebase, keepConflictCopy, resets };
	}

	it("rebases the whole doc once, then adopts an empty doc of the new generation", async () => {
		const { id, rebase, resets, keepConflictCopy } = await staleSession({
			ok: true,
			gen: 1,
			outcome: "rebased",
		});

		expect(rebase).toHaveBeenCalledTimes(1);
		const [docId, gen, b64] = rebase.mock.calls[0]! as unknown as [string, number, string];
		expect(docId).toBe(id);
		expect(gen).toBe(0);
		const sent = new Y.Doc();
		Y.applyUpdate(
			sent,
			Uint8Array.from(atob(b64), (c) => c.charCodeAt(0)),
		);
		expect(sent.getText("content").toString()).toBe("offline edit");

		expect(resets).toEqual([id]);
		expect(keepConflictCopy).not.toHaveBeenCalled();
		const h = await openDoc(id);
		// The server fills it on the next handshake; the old lineage is gone.
		expect(h!.ytext.toString()).toBe("");
	});

	it("text typed while the rebase is under way is carried over too", async () => {
		const id = nextId();
		const carried: string[] = [];
		const rebase = vi.fn(async (_id: string, _gen: number, b64: string) => {
			const got = new Y.Doc();
			Y.applyUpdate(
				got,
				Uint8Array.from(atob(b64), (c) => c.charCodeAt(0)),
			);
			carried.push(got.getText("content").toString());
			if (carried.length === 1) {
				(await openDoc(id))!.ytext.insert(5, "Two.");
			}
			return { ok: true, gen: 3, outcome: "rebased" } as const;
		});
		startCrdtSession({ vaultId: "v", push: () => {}, rebase });
		(await openDoc(id))!.ytext.insert(0, "One. ");
		handleLineageStale(id, 3);
		await __lineageRecovery(id);
		expect(carried).toEqual(["One. ", "One. Two."]);
		expect((await openDoc(id))!.ytext.toString()).toBe("");
	});

	it("typing that does not pause keeps the doc, for the next try", async () => {
		const id = nextId();
		const rebase = vi.fn(async () => {
			(await openDoc(id))!.ytext.insert(0, "x");
			return { ok: true, gen: 3, outcome: "rebased" } as const;
		});
		startCrdtSession({ vaultId: "v", push: () => {}, rebase });
		(await openDoc(id))!.ytext.insert(0, "One.");
		handleLineageStale(id, 3);
		await __lineageRecovery(id);
		expect((await openDoc(id))!.ytext.toString()).toMatch(/^x+One\.$/u);
	}, 15_000);

	it("ten seconds of typing make one conflict copy, with all of it", async () => {
		const id = nextId();
		const copies: string[] = [];
		const wait = (ms: number) => new Promise((r) => setTimeout(r, ms));
		startCrdtSession({
			vaultId: "v",
			// Every frame of the old generation is refused, as the server does.
			push: () => handleLineageStale(id, 3),
			rebase: async () => {
				await wait(300);
				return { ok: false, reason: "lineage_expired", gen: 3 };
			},
			keepConflictCopy: async (_id, text) => {
				await wait(300);
				copies.push(text);
			},
		});
		const { ytext } = (await openDoc(id))!;
		let typed = "";
		for (let i = 0; i < 65; i++) {
			const key = String.fromCharCode(97 + (i % 26));
			ytext.insert(typed.length, key);
			typed += key;
			await wait(150);
		}
		handleLineageStale(id, 3);
		await __lineageRecovery(id);
		expect(copies).toEqual([typed]);
	}, 25_000);

	it("text typed after the note was closed and opened again is carried too", async () => {
		const id = nextId();
		const carried: string[] = [];
		const rebase = vi.fn(async (_id: string, _gen: number, b64: string) => {
			const got = new Y.Doc();
			Y.applyUpdate(
				got,
				Uint8Array.from(atob(b64), (c) => c.charCodeAt(0)),
			);
			carried.push(got.getText("content").toString());
			if (carried.length === 1) {
				closeDoc(id);
				(await openDoc(id))!.ytext.insert(0, "New. ");
			}
			return { ok: true, gen: 3, outcome: "rebased" } as const;
		});
		startCrdtSession({ vaultId: "v", push: () => {}, rebase });
		(await openDoc(id))!.ytext.insert(0, "One.");
		handleLineageStale(id, 3);
		await __lineageRecovery(id);
		expect(carried).toEqual(["One.", "New. One."]);
	}, 10_000);

	it("a note closed meanwhile does not keep old text under the new generation", async () => {
		const id = nextId();
		const rebase = async () => {
			closeDoc(id);
			return { ok: true, gen: 3, outcome: "rebased" } as const;
		};
		startCrdtSession({ vaultId: "v", push: () => {}, rebase });
		(await openDoc(id))!.ytext.insert(0, "Old text.");
		handleLineageStale(id, 3);
		await __lineageRecovery(id);
		stopCrdtSession();
		const stored = mkManager();
		expect((await stored.getSharedText(id)).toString()).toBe("");
		expect(stored.getGen(id)).toBe(3);
	});

	it("text typed while the conflict copy is made is not dropped", async () => {
		const id = nextId();
		const keepConflictCopy = vi.fn(async () => {
			(await openDoc(id))!.ytext.insert(0, "x");
		});
		const rebase = async () => ({ ok: false, reason: "lineage_expired", gen: 3 }) as const;
		startCrdtSession({ vaultId: "v", push: () => {}, rebase, keepConflictCopy });
		(await openDoc(id))!.ytext.insert(0, "One.");
		handleLineageStale(id, 3);
		await __lineageRecovery(id);
		expect((await openDoc(id))!.ytext.toString()).toBe("xOne.");
	});

	it("lineage_expired keeps the local text as a conflict copy, then adopts", async () => {
		const { id, keepConflictCopy, resets } = await staleSession({
			ok: false,
			reason: "lineage_expired",
			gen: 1,
		});
		expect(keepConflictCopy).toHaveBeenCalledWith(id, "offline edit");
		expect(resets).toEqual([id]);
	});

	it("an unknown failure keeps the doc", async () => {
		const { id, resets } = await staleSession({ ok: false, reason: "note_not_found" });
		expect(resets).toEqual([]);
		const h = await openDoc(id);
		expect(h!.ytext.toString()).toBe("offline edit");
	});

	it("lineage_current records the generation and keeps the doc", async () => {
		const { id, resets } = await staleSession({ ok: false, reason: "lineage_current", gen: 1 });
		expect(resets).toEqual([]);
		const h = await openDoc(id);
		expect(h!.ytext.toString()).toBe("offline edit");
	});
});

// A database restored from a backup taken before a compaction: the server's
// row is at an OLDER generation than this tab's doc. Its doc is not this
// doc's lineage; nothing may merge across.
describe("server generation goes down (database restore)", () => {
	afterEach(() => stopCrdtSession());

	async function restoredSession(reply: RebaseReply) {
		const id = nextId();
		const seed = mkManager();
		await seed.setGen(id, 2);
		seed.closeDoc(id);
		const rebase = vi.fn(async () => reply);
		const keepConflictCopy = vi.fn(async () => {});
		startCrdtSession({ vaultId: "v", push: () => {}, rebase, keepConflictCopy });
		const h = await openDoc(id);
		h!.ytext.insert(0, "local text");
		const resets: string[] = [];
		const unsub = subscribeToDocReset((r) => resets.push(r));
		// A gen-0 frame, or a room_unavailable naming gen 0.
		handleLineageStale(id, 0);
		await __lineageRecovery(id);
		unsub();
		return { id, rebase, keepConflictCopy, resets };
	}

	it("the row is behind: copy the local text, adopt the server's generation", async () => {
		const { id, rebase, keepConflictCopy, resets } = await restoredSession({
			ok: false,
			reason: "lineage_current",
			gen: 0,
		});
		expect(rebase).toHaveBeenCalledTimes(1);
		expect(keepConflictCopy).toHaveBeenCalledWith(id, "local text");
		expect(resets).toEqual([id]);
		const h = await openDoc(id);
		expect(h!.ytext.toString()).toBe("");
		stopCrdtSession();
		const after = mkManager();
		await after.getDoc(id);
		expect(after.getGen(id)).toBe(0);
	});

	it("the row is at the doc's generation (a late frame): nothing dropped", async () => {
		const { id, keepConflictCopy, resets } = await restoredSession({
			ok: false,
			reason: "lineage_current",
			gen: 2,
		});
		expect(keepConflictCopy).not.toHaveBeenCalled();
		expect(resets).toEqual([]);
		const h = await openDoc(id);
		expect(h!.ytext.toString()).toBe("local text");
	});
});
