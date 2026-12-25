import * as decoding from "lib0/decoding";
import * as encoding from "lib0/encoding";
import * as syncProtocol from "y-protocols/sync";
import { fromB64, toB64 } from "../lib/base64";
import { rlog } from "../observability/remote-log";
import { type CrdtManager, REMOTE_ORIGIN, type StateBefore } from "./manager";
import { crdtMark } from "./perf";

/** Outer y-protocols message-type tag — we only speak `messageSync`. */
const MESSAGE_SYNC = 0;

/** A doc update as the base64 frame the server applies. */
export function updateFrame(update: Uint8Array): string {
	const encoder = encoding.createEncoder();
	encoding.writeVarUint(encoder, MESSAGE_SYNC);
	syncProtocol.writeUpdate(encoder, update);
	return toB64(encoding.toUint8Array(encoder));
}

/** `before` is set if the frame is an edit made here: what the doc held before it. */
export type CrdtSend = (docId: string, frame: string, gen: number, before?: StateBefore) => void;

export interface CrdtChannelOptions {
	manager: CrdtManager;
	/** Transport: send a base64-encoded y-protocols frame for `docId`, with the
	 *  lineage generation of the local doc it came from. */
	send: CrdtSend;
	/** A pushed frame of ANOTHER generation than the local doc (dropped).
	 *  Newer: the note was compacted. Older: a late frame, or a server restored
	 *  from before a compaction. Recovery asks the server which. */
	onGenerationMismatch?: (docId: string, gen: number) => void;
}

export class CrdtChannel {
	private readonly mgr: CrdtManager;
	private readonly send: CrdtSend;
	private readonly onGenerationMismatch: (docId: string, gen: number) => void;
	private readonly initiated = new Set<string>();
	/** docIds whose STEP1 reply has already been timed. `handleFrame` runs for
	 *  EVERY inbound sync frame, so stamping `step1:reply` there unguarded
	 *  measured whatever frame arrived last — a collaborator's edit minutes
	 *  later — and reported it as the handshake round-trip. Only the first
	 *  frame after our STEP1 is the reply. */
	private readonly step1Timed = new Set<string>();

	constructor(opts: CrdtChannelOptions) {
		this.mgr = opts.manager;
		this.send = opts.send;
		this.onGenerationMismatch = opts.onGenerationMismatch ?? (() => undefined);
	}

	/** Every frame goes out tagged with the generation of the doc it came from. */
	private transport(docId: string, frame: string, before?: StateBefore): void {
		this.send(docId, frame, this.mgr.getGen(docId), before);
	}

	async startSync(path: string): Promise<void> {
		const id = this.mgr.docId(path);
		if (this.initiated.has(id)) {
			return;
		}
		this.initiated.add(id);
		const doc = await this.mgr.getDoc(path).catch((err: unknown) => {
			this.initiated.delete(id); // not opened: the next enroll tries again
			throw err;
		});
		if (!this.mgr.hasDoc(path)) {
			this.initiated.delete(id); // closed mid-await: re-arm for the next open
			return;
		}
		const encoder = encoding.createEncoder();
		encoding.writeVarUint(encoder, MESSAGE_SYNC);
		syncProtocol.writeSyncStep1(encoder, doc);
		// Re-arm ONLY once STEP1 is actually on the wire. Clearing before the
		// `await this.mgr.getDoc(path)` above left a window in which an inbound
		// frame — a collaborator's edit queued during the await — was stamped as
		// the handshake reply, timed from an origin that had not happened yet.
		this.step1Timed.delete(id);
		this.transport(id, toB64(encoding.toUint8Array(encoder)));
		crdtMark(path, "step1:sent");
	}

	resetSync(path: string): void {
		// Only `initiated` is cleared here. `step1Timed` is re-armed by
		// `startSync` at the moment STEP1 is sent — clearing it here would
		// re-open the same pre-STEP1 window, since resetSync is followed by an
		// async re-enroll rather than an immediate send.
		this.initiated.delete(this.mgr.docId(path));
	}

	sendUpdateRaw(docId: string, update: Uint8Array, before?: StateBefore): void {
		this.transport(docId, updateFrame(update), before);
	}

	/** `gen` is the generation the server tagged the frame with (absent from a
	 *  server that predates generations: 0). Bytes of one lineage are never
	 *  applied to a doc of another (backend `CrdtGeneration`, #958). */
	async handleFrame(path: string, b64: string, gen = 0): Promise<void> {
		let bytes: Uint8Array;
		try {
			bytes = fromB64(b64);
		} catch (err) {
			console.warn("CRDT handleFrame: malformed base64 frame (dropped)", err);
			rlog().warn("crdt", `handleFrame: malformed base64 frame dropped note=${path}`);
			return;
		}
		const doc = await this.mgr.getDoc(path);
		if (!this.mgr.hasDoc(path)) {
			return; // closed mid-load: never apply updates to a destroyed doc
		}
		const local = this.mgr.getGen(path);
		if (gen !== local) {
			rlog().warn(
				"crdt",
				`handleFrame: gen ${gen} frame dropped, doc is gen ${local} note=${path}`,
			);
			this.onGenerationMismatch(this.mgr.docId(path), gen);
			return;
		}
		try {
			const decoder = decoding.createDecoder(bytes);
			const messageType = decoding.readVarUint(decoder);
			if (messageType !== MESSAGE_SYNC) {
				return;
			}
			const replyEncoder = encoding.createEncoder();
			encoding.writeVarUint(replyEncoder, MESSAGE_SYNC);
			syncProtocol.readSyncMessage(decoder, replyEncoder, doc, REMOTE_ORIGIN);
			// FIRST frame after our STEP1 only — see `step1Timed`.
			const docId = this.mgr.docId(path);
			if (!this.step1Timed.has(docId)) {
				this.step1Timed.add(docId);
				crdtMark(path, "step1:reply");
			}
			if (encoding.length(replyEncoder) > 1) {
				this.transport(this.mgr.docId(path), toB64(encoding.toUint8Array(replyEncoder)));
			}
		} catch (err) {
			console.warn("CRDT handleFrame: bad frame content (dropped)", err);
			rlog().warn("crdt", `handleFrame: bad frame content dropped note=${path}`);
		}
	}
}
