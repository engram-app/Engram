import "fake-indexeddb/auto";
import { afterEach, expect, it } from "vitest";
import * as Y from "yjs";
import { fromB64, toB64 } from "../lib/base64";
import { openDoc, startCrdtSession, stopCrdtSession, unsentText } from "./session";

afterEach(() => stopCrdtSession());

it("too much text for one frame: only what was added since the first unsent edit goes", async () => {
	startCrdtSession({ vaultId: "v", push: () => undefined });
	const note = await openDoc("big");
	note?.ytext.insert(0, "x".repeat(5_000_000));
	const base = toB64(Y.encodeStateVector(note?.doc ?? new Y.Doc()));
	const onServer = new Y.Doc();
	Y.applyUpdate(onServer, Y.encodeStateAsUpdate(note?.doc ?? new Y.Doc()));
	note?.ytext.insert(0, "New. ");

	const { frame } = await unsentText("big", base);
	expect(frame?.b64.length).toBeLessThan(1000);
	// The frame is two tags, the length and the update.
	const { createDecoder, readVarUint, readVarUint8Array } = await import("lib0/decoding");
	const decoder = createDecoder(fromB64(frame?.b64 ?? ""));
	readVarUint(decoder);
	readVarUint(decoder);
	Y.applyUpdate(onServer, readVarUint8Array(decoder));
	expect(onServer.getText("content").toString().slice(0, 7)).toBe("New. xx");
	expect((await unsentText("big")).frame?.b64.length).toBeGreaterThan(6_600_000);
}, 30_000);
