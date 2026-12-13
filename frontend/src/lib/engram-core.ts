// Attachment content format v2 from the backend's own Rust core: native/
// engram_core, built to wasm32 by native/engram_wasm (path dependency, so the
// server and this app run the same source) and committed as
// src/wasm/engram_core.wasm. The app holds no copy of the format's rules:
// AES-GCM and SHA-256 run in WebCrypto, and only the bytes they need (AAD,
// segment offsets, the digest framing, the part-size rule) come from here.
// Optional by design: if WebAssembly is missing, a CSP blocks it, or the
// self-check fails, direct transfer is off and attachments take the server
// routes.
import wasmUrl from "../wasm/engram_core.wasm?url";

interface Exports {
	memory: WebAssembly.Memory;
	in_ptr(): number;
	out_ptr(): number;
	hashes_ptr(): number;
	seg_overhead(): number;
	seg_hash_chunk(): number;
	seg_max_parts(): number;
	seg_part_size_for(size: number): number;
	seg_count(size: number, partSize: number): number;
	seg_sealed_size(size: number, partSize: number): number;
	seg_plain_len(size: number, partSize: number, index: number): number;
	seg_sealed_len(size: number, partSize: number, index: number): number;
	seg_sealed_offset(size: number, partSize: number, index: number): number;
	seg_aad(index: number, count: number): number;
	seg_digest(n: number): number;
}

const HASH_LEN = 32;
const UPLOAD_ID = 16;

let loading: Promise<SegmentCore> | undefined;

const NAMES = [
	"in_ptr",
	"out_ptr",
	"hashes_ptr",
	"seg_overhead",
	"seg_hash_chunk",
	"seg_max_parts",
	"seg_part_size_for",
	"seg_count",
	"seg_sealed_size",
	"seg_plain_len",
	"seg_sealed_len",
	"seg_sealed_offset",
	"seg_aad",
	"seg_digest",
] as const;

/** The module exports every function this file calls, and its memory. */
function isCore(ex: WebAssembly.Exports): ex is WebAssembly.Exports & Exports {
	return ex.memory instanceof WebAssembly.Memory && NAMES.every((n) => typeof ex[n] === "function");
}

async function fetchModule(): Promise<ArrayBuffer> {
	const res = await fetch(wasmUrl);
	if (!res.ok) {
		throw new Error(`engram_core.wasm: ${res.status}`);
	}
	return res.arrayBuffer();
}

async function instantiate(bytes: BufferSource): Promise<SegmentCore> {
	// Async: Chromium refuses synchronous compiles over 4 KB on the main thread.
	const { instance } = await WebAssembly.instantiate(bytes);
	const ex = instance.exports;
	if (!isCore(ex)) {
		throw new Error("engram_core.wasm lacks an export");
	}
	// No export allocates, so memory never grows; the views are rebuilt if it
	// ever did (a grown memory detaches the old buffer).
	let buffer: ArrayBuffer | undefined;
	let input!: Uint8Array<ArrayBuffer>;
	let output!: Uint8Array<ArrayBuffer>;
	let hashes!: Uint8Array<ArrayBuffer>;
	const views = () => {
		if (buffer !== ex.memory.buffer) {
			({ buffer } = ex.memory);
			input = new Uint8Array(buffer, ex.in_ptr(), UPLOAD_ID);
			output = new Uint8Array(buffer, ex.out_ptr(), 64);
			hashes = new Uint8Array(buffer, ex.hashes_ptr(), HASH_LEN * ex.seg_max_parts());
		}
	};
	views();
	// -1 is every size export's refusal.
	const size = (n: number, what: string): number => {
		if (n < 0) {
			throw new RangeError(`attachment format refuses ${what}`);
		}
		return n;
	};

	const core: SegmentCore = {
		overhead: ex.seg_overhead(),
		hashChunk: ex.seg_hash_chunk(),
		maxParts: ex.seg_max_parts(),
		partSizeFor: (n) => size(ex.seg_part_size_for(n), "this size"),
		layout(n, partSize) {
			const count = ex.seg_count(n, partSize);
			if (count < 0) {
				return null;
			}
			return {
				size: n,
				partSize,
				count,
				sealedSize: size(ex.seg_sealed_size(n, partSize), "this size"),
				plainLen: (i) => size(ex.seg_plain_len(n, partSize, i), `segment ${i}`),
				sealedLen: (i) => size(ex.seg_sealed_len(n, partSize, i), `segment ${i}`),
				sealedOffset: (i) => size(ex.seg_sealed_offset(n, partSize, i), `segment ${i}`),
			};
		},
		aad(uploadId, index, count) {
			if (uploadId.length !== UPLOAD_ID) {
				throw new RangeError("upload id must be 16 bytes");
			}
			views();
			input.set(uploadId);
			const len = size(ex.seg_aad(index, count), `segment ${index} of ${count}`);
			return output.slice(0, len);
		},
		digest(chunkHashes) {
			if (chunkHashes.length % HASH_LEN !== 0) {
				throw new RangeError("not whole hashes");
			}
			views();
			if (chunkHashes.length > hashes.length) {
				throw new RangeError("file too large");
			}
			hashes.set(chunkHashes);
			const len = size(ex.seg_digest(chunkHashes.length / HASH_LEN), "these hashes");
			return output.slice(0, len);
		},
	};
	// Known answers: an empty file's v2 digest (SHA-256 of a zero u32) and a
	// one-segment AAD's final flag.
	const empty = core.digest(new Uint8Array(0));
	const aad = core.aad(new Uint8Array(UPLOAD_ID), 0, 1);
	if (empty[0] !== 0xdf || empty[31] !== 0x19 || aad.length !== 45 || aad[44] !== 1) {
		throw new Error("engram_core.wasm failed its self-check");
	}
	return core;
}

/** Where each segment of a stored or new attachment lies, plain and sealed
 *  (engram_core `segment::Layout`). */
export interface SegmentLayout {
	readonly size: number;
	readonly partSize: number;
	readonly count: number;
	readonly sealedSize: number;
	plainLen(index: number): number;
	sealedLen(index: number): number;
	sealedOffset(index: number): number;
}

export interface SegmentCore {
	/** Bytes a sealed segment adds: nonce(12) + tag(16). */
	readonly overhead: number;
	/** Plaintext chunk of the v2 digest; fixed, unrelated to the part size. */
	readonly hashChunk: number;
	/** Most segments one file may have (S3's part ceiling). */
	readonly maxParts: number;
	/** The part size a new upload of `size` bytes uses. */
	partSizeFor(size: number): number;
	/** `null` when the format refuses it (over `maxParts` segments, a zero
	 *  part size, or a number that is not a whole byte count). */
	layout(size: number, partSize: number): SegmentLayout | null;
	/** Segment `index` of `count`'s AAD for a 16-byte upload id; throws on an
	 *  index past the count. */
	aad(uploadId: Uint8Array, index: number, count: number): Uint8Array<ArrayBuffer>;
	/** The v2 plaintext digest from concatenated 32-byte chunk SHA-256s. */
	digest(chunkHashes: Uint8Array): Uint8Array<ArrayBuffer>;
}

/** The wasm core could not load (no WebAssembly, a CSP, a failed self-check):
 *  nothing in format v2 can run, so the caller takes the server route. */
export class SegmentCoreUnavailable extends Error {
	constructor() {
		super("attachment format core unavailable");
		this.name = "SegmentCoreUnavailable";
	}
}

/** The core, loaded once per page. Rejects with SegmentCoreUnavailable. */
export function segmentCore(): Promise<SegmentCore> {
	loading ??= fetchModule().then(instantiate);
	return loading.catch(() => {
		throw new SegmentCoreUnavailable();
	});
}

/** Test seam: load from these bytes (or forget the core with none). */
export function setSegmentCoreBytes(bytes?: Uint8Array<ArrayBuffer>): void {
	loading = bytes ? instantiate(bytes) : undefined;
}
