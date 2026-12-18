// Format v3 sealing, the work that stays off the UI thread: pass 1 (every
// segment's sealed length) and pass 2 (one planned part, compressed by the
// wasm core and encrypted by WebCrypto). Web-only. The canonical
// direct-transfer core keeps its main-thread form, which the plugin uses; this
// file runs that same code inside a module Worker (v3-seal.worker.ts, driven
// by v3-seal-client.ts), or on the main thread where workers are missing.
// Plaintext never crosses the thread boundary: the worker reads its segments
// from the File handle itself, and the sealed bytes come back transferred.
import type { SegmentCore, SegmentLayout } from "../lib/engram-core";
import type { PlannedPart } from "./direct-transfer-core/core";
import {
	type Bytes,
	SealedLengthChanged,
	sealedLensV3,
	sealPartV3,
} from "./direct-transfer-core/segments";

const HASH_LEN = 32;

function layoutOf(core: SegmentCore, file: Blob): SegmentLayout {
	const layout = v3Layout(core, file.size);
	if (!layout) {
		throw new RangeError("v3 layout refused");
	}
	return layout;
}

const noPause = () => Promise.resolve();

/** The v3 layout of a `size`-byte file (null past the format's ceiling).
 *  The one rule both the page (attachment-transfer.ts) and the worker use, so
 *  pass 1, pass 2 and the plan always agree on segment boundaries. */
export function v3Layout(core: SegmentCore, size: number): SegmentLayout | null {
	return core.layout(size, core.partSizeFor(size));
}

/** Segment `i`'s plaintext, read from the file at the layout's stride (v2's
 *  part size; v3's 8 MiB segments). */
export const plainReader =
	(file: Blob, layout: SegmentLayout) =>
	async (i: number): Promise<Bytes> => {
		const at = i * layout.partSize;
		return new Uint8Array(await file.slice(at, at + layout.plainLen(i)).arrayBuffer());
	};

/** Pass 1 of a file. */
export interface LensRequest {
	op: "lens";
	file: Blob;
}

/** Pass 2 of one planned part. */
export interface PartRequest {
	op: "part";
	file: Blob;
	key: CryptoKey;
	uploadId: Bytes;
	part: PlannedPart;
	sealedLens: readonly number[];
}

export type SealRequest = LensRequest | PartRequest;

/** A sealed part and its segments' plaintext SHA-256s (32 bytes each, for
 *  segments `part.first..part.last`). */
export interface SealedV3Part {
	sealed: Bytes;
	hashes: Bytes;
}

/** One request, run against this thread's core. `pause` yields between
 *  segments (the UI thread's turn; a worker passes a no-op). */
export async function runSeal(
	core: SegmentCore,
	req: SealRequest,
	pause?: () => Promise<void>,
): Promise<number[] | SealedV3Part> {
	const layout = layoutOf(core, req.file);
	const plainOf = plainReader(req.file, layout);
	if (req.op === "lens") {
		return sealedLensV3(core, layout.count, plainOf, pause);
	}
	const { part } = req;
	const hashes = new Uint8Array(HASH_LEN * layout.count);
	const sealed = await sealPartV3(
		core,
		req.key,
		req.uploadId,
		layout.count,
		part,
		req.sealedLens,
		plainOf,
		hashes,
		pause,
	);
	return { sealed, hashes: hashes.slice(HASH_LEN * part.first, HASH_LEN * (part.last + 1)) };
}

// ── The wire between the page and the worker ─────────────────────────

export interface WireRequest {
	id: number;
	req: SealRequest;
}

/** An error as it crosses the wire (an Error's class does not survive
 *  structured cloning). */
export interface WireError {
	name: string;
	message: string;
	index?: number;
}

export type WireResponse =
	| { id: number; ok: true; result: number[] | SealedV3Part }
	| { id: number; ok: false; error: WireError };

/** The worker could not load its wasm core: the page seals instead. */
export const CORE_UNAVAILABLE = "SegmentCoreUnavailable";

export function toWire(e: unknown): WireError {
	if (e instanceof SealedLengthChanged) {
		return { name: e.name, message: e.message, index: e.index };
	}
	if (e instanceof Error) {
		return { name: e.name, message: e.message };
	}
	return { name: "Error", message: String(e) };
}

export function fromWire(e: WireError): Error {
	if (e.name === "SealedLengthChanged" && e.index !== undefined) {
		return new SealedLengthChanged(e.index);
	}
	const err = new Error(e.message);
	err.name = e.name;
	return err;
}

/** What a worker scope offers (`self` in v3-seal.worker.ts; a shim in tests). */
export interface WorkerScope {
	onmessage: ((e: MessageEvent<WireRequest>) => void) | null;
	postMessage(message: WireResponse, options: StructuredSerializeOptions): void;
}

/** Answers every request on `scope`; the sealed part's buffers move to the
 *  page rather than being copied. */
export function serveSeal(scope: WorkerScope, core: () => Promise<SegmentCore>): void {
	scope.onmessage = async ({ data: { id, req } }) => {
		let c: SegmentCore;
		try {
			c = await core();
		} catch {
			scope.postMessage(
				{ id, ok: false, error: { name: CORE_UNAVAILABLE, message: "" } },
				{ transfer: [] },
			);
			return;
		}
		try {
			const result = await runSeal(c, req, noPause);
			const transfer = Array.isArray(result) ? [] : [result.sealed.buffer, result.hashes.buffer];
			scope.postMessage({ id, ok: true, result }, { transfer });
		} catch (e) {
			scope.postMessage({ id, ok: false, error: toWire(e) }, { transfer: [] });
		}
	};
}
