import { afterEach, describe, expect, it, vi } from "vitest";
import * as Y from "yjs";
import { CrdtChannel } from "./channel";
import { CrdtManager } from "./manager";
import {
	__lineageRecovery,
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
		const onNewer = vi.fn();
		const ch = new CrdtChannel({ manager: mgr, send: () => {}, onNewerGeneration: onNewer });
		await mgr.getDoc(id);

		await ch.handleFrame(id, updateFrame("from-gen-1"), 1);
		expect((await mgr.getSharedText(id)).toString()).toBe("");
		expect(onNewer).toHaveBeenCalledWith(id, 1);

		await ch.handleFrame(id, updateFrame("same-gen"), 0);
		expect((await mgr.getSharedText(id)).toString()).toBe("same-gen");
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
