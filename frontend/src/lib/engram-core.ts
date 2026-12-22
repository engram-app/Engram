// The backend's own Rust core in the browser: attachment content formats v2
// and v3, and the canonical frontmatter block. native/engram_core, built to wasm32 by native/engram_wasm (path dependency,
// so the server and this app run the same source) and committed as
// src/wasm/engram_core.wasm. The app holds no copy of these rules:
// AES-GCM and SHA-256 run in WebCrypto, and everything else (AAD, layout,
// digest framing, v3 codec choice and framing, the segment index, the reader
// rules) comes from here, behind the shared `SegmentCore` interface
// (api/direct-transfer-core/segments.ts).
// Optional by design: if WebAssembly is missing, a CSP blocks it, or the
// self-check fails, direct transfer is off (attachments take the server
// routes) and the raw frontmatter editor says it cannot open.
import type {
	Bytes,
	SegmentCore,
	SegmentLayout,
	SegmentReader,
} from "../api/direct-transfer-core/segments";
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
	data_ptr(len: number): number;
	body_ptr(): number;
	v3_overhead(): number;
	v3_sealed_len(len: number): number;
	v3_frame(len: number): number;
	v3_aad(index: number, count: number, plainLen: number): number;
	v3_index_aad(count: number): number;
	v3_index_sealed_len(size: number): number;
	rd_open2(size: number, partSize: number): number;
	rd_open3(size: number, len: number): number;
	rd_count(h: number): number;
	rd_offset(h: number, i: number): number;
	rd_sealed_len(h: number, i: number): number;
	rd_plain_len(h: number, i: number): number;
	rd_admit(h: number, i: number, sealedLen: number): number;
	rd_body(h: number, i: number, len: number): number;
	rd_finish(h: number): number;
	rd_free(h: number): void;
	fm_emit(len: number): number;
}

const HASH_LEN = 32;
const UPLOAD_ID = 16;

// A record's kind in `fm_emit`'s input (engram_wasm's FM_* constants).
const FM_VALUE = 0;
const FM_RAW = 1;
const FM_ABSENT = 2;

function recordKind(raw: string | undefined, value: string | undefined): number {
	if (raw === undefined) {
		return value === undefined ? FM_ABSENT : FM_VALUE;
	}
	return FM_RAW;
}

/** `fm_emit`'s input: per key `len | key | kind | len | payload`. */
function frontmatterRecords(
	order: readonly string[],
	values: Record<string, string>,
	raws: Record<string, string>,
): Uint8Array {
	const utf8 = new TextEncoder();
	const parts: Uint8Array[] = [];
	const str = (s: string) => {
		const bytes = utf8.encode(s);
		const len = new Uint8Array(4);
		new DataView(len.buffer).setUint32(0, bytes.length);
		parts.push(len, bytes);
	};
	const own = (rec: Record<string, string>, key: string) =>
		Object.hasOwn(rec, key) ? rec[key] : undefined;
	for (const key of order) {
		const raw = own(raws, key);
		const value = own(values, key);
		str(key);
		parts.push(Uint8Array.of(recordKind(raw, value)));
		str(raw ?? value ?? "");
	}
	const input = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
	let at = 0;
	for (const p of parts) {
		input.set(p, at);
		at += p.length;
	}
	return input;
}

interface Core {
	segments: SegmentCore;
	emitFrontmatter: FrontmatterEmit;
}

let loading: Promise<Core> | undefined;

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
	"data_ptr",
	"body_ptr",
	"v3_overhead",
	"v3_sealed_len",
	"v3_frame",
	"v3_aad",
	"v3_index_aad",
	"v3_index_sealed_len",
	"rd_open2",
	"rd_open3",
	"rd_count",
	"rd_offset",
	"rd_sealed_len",
	"rd_plain_len",
	"rd_admit",
	"rd_body",
	"rd_finish",
	"rd_free",
	"fm_emit",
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

async function instantiate(bytes: BufferSource): Promise<Core> {
	// Async: Chromium refuses synchronous compiles over 4 KB on the main thread.
	const { instance } = await WebAssembly.instantiate(bytes);
	const ex = instance.exports;
	if (!isCore(ex)) {
		throw new Error("engram_core.wasm lacks an export");
	}
	// Format v3's exports allocate (DATA and BODY, up to 8 MiB each), so any
	// call may grow memory, which detaches the old buffer: the fixed windows
	// are rebuilt whenever the buffer changed, and DATA and BODY views are
	// made fresh right after the call that placed them.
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
	const setUploadId = (uploadId: Uint8Array) => {
		if (uploadId.length !== UPLOAD_ID) {
			throw new RangeError("upload id must be 16 bytes");
		}
		views();
		input.set(uploadId);
	};
	/** `len` bytes of OUT after a call that wrote them. */
	const out = (len: number): Bytes => {
		views();
		return output.slice(0, len);
	};
	/** Copies `bytes` into DATA (refused past 8 MiB); returns their length. */
	const data = (chunk: Uint8Array): number => {
		const ptr = ex.data_ptr(chunk.length);
		if (ptr === 0) {
			throw new RangeError("engram_core.wasm refuses an input this large");
		}
		new Uint8Array(ex.memory.buffer, ptr, chunk.length).set(chunk);
		return chunk.length;
	};
	/** A copy of BODY's first `len` bytes after `v3_frame`, `rd_body` or `fm_emit`. */
	const body = (len: number): Bytes => new Uint8Array(ex.memory.buffer, ex.body_ptr(), len).slice();
	const reader = (h: number): SegmentReader | null => {
		if (h < 0) {
			return null;
		}
		const count = size(ex.rd_count(h), "this reader");
		return {
			count,
			offset: (i) => size(ex.rd_offset(h, i), `segment ${i}`),
			sealedLen: (i) => size(ex.rd_sealed_len(h, i), `segment ${i}`),
			plainLen: (i) => size(ex.rd_plain_len(h, i), `segment ${i}`),
			admit: (i, sealedLen) => ex.rd_admit(h, i, sealedLen) === 0,
			body(i, decrypted) {
				const n = ex.rd_body(h, i, data(decrypted));
				return n < 0 ? null : body(n);
			},
			finish: () => ex.rd_finish(h) === 0,
			free: () => ex.rd_free(h),
		};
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
			setUploadId(uploadId);
			return out(size(ex.seg_aad(index, count), `segment ${index} of ${count}`));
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
			return out(size(ex.seg_digest(chunkHashes.length / HASH_LEN), "these hashes"));
		},
		v3SealedLen: (plain) => size(ex.v3_sealed_len(data(plain)), "this segment"),
		v3Frame: (plain) => body(size(ex.v3_frame(data(plain)), "this segment")),
		v3Aad(uploadId, index, count, plainLen) {
			setUploadId(uploadId);
			return out(size(ex.v3_aad(index, count, plainLen), `segment ${index} of ${count}`));
		},
		v3IndexAad(uploadId, count) {
			setUploadId(uploadId);
			return out(size(ex.v3_index_aad(count), "this index"));
		},
		v3IndexSealedLen: (n) => size(ex.v3_index_sealed_len(n), "this size"),
		reader2: (n, partSize) => reader(ex.rd_open2(n, partSize)),
		reader3: (n, indexPlain) => reader(ex.rd_open3(n, data(indexPlain))),
	};
	// Known answers: an empty file's digest (SHA-256 of a zero u32), a
	// one-segment AAD's final flag in each format, and v3's lengths.
	const empty = core.digest(new Uint8Array(0));
	const aad = core.aad(new Uint8Array(UPLOAD_ID), 0, 1);
	const aad3 = core.v3Aad(new Uint8Array(UPLOAD_ID), 0, 1, 0);
	if (
		empty[0] !== 0xdf ||
		empty[31] !== 0x19 ||
		aad.length !== 45 ||
		aad[44] !== 1 ||
		aad3.length !== 52 ||
		aad3[47] !== 1 ||
		ex.v3_overhead() !== 29
	) {
		throw new Error("engram_core.wasm failed its self-check");
	}
	const emitFrontmatter: FrontmatterEmit = (order, values, raws = {}) => {
		const len = size(ex.fm_emit(data(frontmatterRecords(order, values, raws))), "these properties");
		return new TextDecoder("utf-8", { ignoreBOM: true }).decode(body(len));
	};
	return { segments: core, emitFrontmatter };
}

/** The wasm core could not load (no WebAssembly, a CSP, a failed self-check,
 *  a module missing an export): no client-sealed format can run, so the caller takes the server route. */
class SegmentCoreUnavailable extends Error {
	constructor() {
		super("engram_core.wasm unavailable");
		this.name = "SegmentCoreUnavailable";
	}
}

/** The module, loaded once per page. Rejects with SegmentCoreUnavailable. */
function loadCore(): Promise<Core> {
	loading ??= fetchModule()
		.catch((e: unknown) => {
			// A dropped request is not a refusal: the next caller fetches again.
			loading = undefined;
			throw e;
		})
		.then(instantiate);
	return loading.catch(() => {
		throw new SegmentCoreUnavailable();
	});
}

/** The canonical frontmatter block for `order` (no fences), "" when nothing
 *  is left: each key once at its first position, a degraded key's raw span
 *  verbatim over its value. The rule is engram_core's `frontmatter_emit`. */
export type FrontmatterEmit = (
	order: readonly string[],
	values: Record<string, string>,
	raws?: Record<string, string>,
) => string;

export { SegmentCoreUnavailable };

/** The attachment formats' core. Rejects with SegmentCoreUnavailable. */
export const segmentCore = (): Promise<SegmentCore> => loadCore().then((c) => c.segments);

/** The canonical frontmatter writer. Rejects with SegmentCoreUnavailable. */
export const frontmatterEmitter = (): Promise<FrontmatterEmit> =>
	loadCore().then((c) => c.emitFrontmatter);

/** Test seam: load from these bytes (or forget the core with none). */
export function setSegmentCoreBytes(bytes?: Uint8Array<ArrayBuffer>): void {
	loading = bytes ? instantiate(bytes) : undefined;
}

export type { SegmentCore, SegmentLayout, SegmentReader };
