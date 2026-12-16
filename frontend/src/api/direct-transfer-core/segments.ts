// direct-transfer-core 64044438
// Attachment content formats v2 and v3 on a client: seal and open AES-256-GCM
// segments with WebCrypto, with every format rule (AAD, framing, layout,
// codec choice, ratio cap, segment index, reader rules) from engram_core's
// wasm build behind `SegmentCore`. This file never reads a codec byte and
// never computes a v3 length or offset: it asks the core. Specs:
// docs/superpowers/specs/2026-12-09-direct-s3-attachments.md section 4 (v2)
// and 2026-12-16-attachments-v3-compression.md sections 4 and 5 (v3).
// Canonical copy: engram-app/Engram frontend/src/api/direct-transfer-core/.
// The plugin vendors it byte for byte; see README.md here before editing any
// copy. Constraints: imports only from this directory, no I/O, no Node or DOM
// beyond WebCrypto, no lookbehind. Each client loads its own wasm module and
// implements `SegmentCore` over it.
import { type PlannedPart, RUN_BYTES, segmentRuns } from "./core";

const NONCE = 12;
const HASH_LEN = 32;

/** `nonce || AES-GCM(body, aad)`. */
async function seal(key: CryptoKey, nonce: Bytes, additionalData: Bytes, body: Bytes) {
	const ct = new Uint8Array(
		await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData }, key, body),
	);
	const out = new Uint8Array(NONCE + ct.length);
	out.set(nonce);
	out.set(ct, NONCE);
	return out;
}

const freshNonce = (): Bytes => crypto.getRandomValues(new Uint8Array(NONCE));

/** WebCrypto's decrypt of `nonce || ct || tag` under this AAD. */
async function decrypt(key: CryptoKey, sealed: Bytes, additionalData: Bytes): Promise<Bytes> {
	return new Uint8Array(
		await crypto.subtle.decrypt(
			{ name: "AES-GCM", iv: sealed.subarray(0, NONCE), additionalData },
			key,
			sealed.subarray(NONCE),
		),
	);
}

/** Bytes WebCrypto accepts (a view over a plain ArrayBuffer). */
export type Bytes = Uint8Array<ArrayBuffer>;

/** Where each segment of a file lies, plain and sealed, in format v2
 *  (engram_core `segment::Layout`); its plaintext stride is v3's too. */
export interface SegmentLayout {
	readonly size: number;
	readonly partSize: number;
	readonly count: number;
	readonly sealedSize: number;
	plainLen(index: number): number;
	sealedLen(index: number): number;
	sealedOffset(index: number): number;
}

/** An open stored file in engram_core's reader (either format). TS feeds it
 *  each decrypted segment; it applies the reader rules (each index once, in
 *  order, exact lengths, one final segment, v3 floors and codecs) and returns
 *  the plaintext. Any refusal is sticky. `free` it when done. */
export interface SegmentReader {
	readonly count: number;
	/** Segment `i`'s sealed offset and length in the object, and its
	 *  plaintext length. */
	offset(i: number): number;
	sealedLen(i: number): number;
	plainLen(i: number): number;
	/** Whether sealed segment `i` of `sealedLen` bytes may be decrypted next. */
	admit(i: number, sealedLen: number): boolean;
	/** The admitted segment's decrypted bytes as its plaintext, or null. */
	body(i: number, decrypted: Bytes): Bytes | null;
	/** True once every segment opened and nothing failed. */
	finish(): boolean;
	free(): void;
}

/** engram_core over a client's wasm module. Sizes are JS numbers; a size the
 *  format refuses throws a RangeError. */
export interface SegmentCore {
	/** Bytes a v2 sealed segment adds: nonce(12) + tag(16). */
	readonly overhead: number;
	/** Plaintext chunk of the plaintext digest; fixed, unrelated to the part size. */
	readonly hashChunk: number;
	/** Most segments one file may have (S3's part ceiling). */
	readonly maxParts: number;
	/** The part size a new upload of `size` bytes uses (v3: the segment size). */
	partSizeFor(size: number): number;
	/** `null` when the format refuses it (over `maxParts` segments, a zero
	 *  part size, or a number that is not a whole byte count). */
	layout(size: number, partSize: number): SegmentLayout | null;
	/** v2 segment `index` of `count`'s AAD for a 16-byte upload id. */
	aad(uploadId: Uint8Array, index: number, count: number): Bytes;
	/** The plaintext digest from concatenated 32-byte chunk SHA-256s. */
	digest(chunkHashes: Uint8Array): Bytes;
	/** Pass 1: the v3 sealed length of a segment of this plaintext. */
	v3SealedLen(plain: Uint8Array): number;
	/** Pass 2: the v3 body (`codec || payload`) WebCrypto encrypts. */
	v3Frame(plain: Uint8Array): Bytes;
	/** v3 segment `index` of `count`'s AAD; it binds `plainLen`. */
	v3Aad(uploadId: Uint8Array, index: number, count: number, plainLen: number): Bytes;
	/** The v3 segment index's AAD for a file of `count` segments. */
	v3IndexAad(uploadId: Uint8Array, count: number): Bytes;
	/** The exact sealed index length of a v3 file of `size` bytes. */
	v3IndexSealedLen(size: number): number;
	/** A reader for a stored v2 file, or null if its layout is refused. */
	reader2(size: number, partSize: number): SegmentReader | null;
	/** A reader for a stored v3 file from its decrypted segment index, or
	 *  null if the index breaks a rule (length, count, an entry's bounds). */
	reader3(size: number, indexPlain: Uint8Array): SegmentReader | null;
}

/** A segment failed to open or the object broke a reader rule (wrong
 *  length, index, upload or key). Never retried as is: the bytes are wrong. */
export class SegmentOpenError extends Error {
	constructor(message: string, options?: ErrorOptions) {
		super(message, options);
		this.name = "SegmentOpenError";
	}
}

/** A v3 segment sealed to another length than pass 1 measured (the file
 *  changed, or the core did): abort the session and restart the file. */
export class SealedLengthChanged extends Error {
	constructor(readonly index: number) {
		super(`segment ${index} sealed to another length than pass 1`);
		this.name = "SealedLengthChanged";
	}
}

/** A UUID's 16 raw bytes (the AAD binds the upload id in this form). */
export function uuidBytes(uuid: string): Bytes {
	const hex = uuid.replace(/-/g, "");
	if (!/^[0-9a-fA-F]{32}$/.test(hex)) {
		throw new RangeError("not a UUID");
	}
	const out = new Uint8Array(16);
	for (let i = 0; i < 16; i++) {
		out[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
	}
	return out;
}

export function importFileKey(raw: Bytes): Promise<CryptoKey> {
	if (raw.length !== 32) {
		throw new RangeError("file key must be 32 bytes");
	}
	return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

/** A fresh random 256-bit file key: the raw bytes (sent once, at start, over
 *  TLS) and the WebCrypto key that seals with them. */
export async function newFileKey(): Promise<{ raw: Bytes; key: CryptoKey }> {
	const raw = crypto.getRandomValues(new Uint8Array(32));
	return { raw, key: await importFileKey(raw) };
}

/** v2 segment `index` of `count`, sealed: `nonce(12) || ciphertext || tag(16)`.
 *  `nonce` is for the golden-vector tests only; real seals draw a fresh one. */
export function sealSegment(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	index: number,
	count: number,
	plain: Bytes,
	nonce: Bytes = freshNonce(),
): Promise<Bytes> {
	return seal(key, nonce, core.aad(uploadId, index, count), plain);
}

/** v3 segment `index` of `count`, sealed: `nonce(12) || GCM(codec ||
 *  payload) || tag(16)`, the body framed by engram_core (codec choice and
 *  ratio cap). `nonce` is for the golden-vector tests only. */
export function sealSegmentV3(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	index: number,
	count: number,
	plain: Bytes,
	nonce: Bytes = freshNonce(),
): Promise<Bytes> {
	const body = core.v3Frame(plain);
	return seal(key, nonce, core.v3Aad(uploadId, index, count, plain.length), body);
}

/** Hands the UI thread a turn. A message-channel task, not a timer: a
 *  background tab throttles timers to one a second, which would stall a
 *  long upload. */
export function yieldToUi(): Promise<void> {
	if (typeof MessageChannel !== "function") {
		return new Promise((resolve) => setTimeout(resolve, 0));
	}
	return new Promise((resolve) => {
		const ch = new MessageChannel();
		ch.port1.onmessage = () => {
			ch.port1.close();
			resolve();
		};
		ch.port2.postMessage(null);
	});
}

/** Segment `i`'s plaintext, as a client reads it from the file. */
export type PlainOf = (i: number) => Promise<Bytes>;

/** v3 pass 1: every segment's sealed length, keeping no bytes. Yields to the
 *  UI between segments, so it never blocks longer than one segment. */
export async function sealedLensV3(
	core: SegmentCore,
	count: number,
	plainOf: PlainOf,
	pause: () => Promise<void> = yieldToUi,
): Promise<number[]> {
	const lens: number[] = [];
	for (let i = 0; i < count; i++) {
		if (i > 0) {
			await pause();
		}
		lens.push(core.v3SealedLen(await plainOf(i)));
	}
	return lens;
}

/** v3 pass 2 for one planned part: segments `first..last` sealed and joined.
 *  Each segment's plaintext SHA-256 goes into `hashes` at its index (the
 *  plaintext digest is over exactly the bytes sealed; a v3 segment is one
 *  digest chunk). A segment sealing to another length than pass 1 measured,
 *  or a part to another length than the plan, throws SealedLengthChanged.
 *  Yields to the UI between segments. */
export async function sealPartV3(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	count: number,
	part: PlannedPart,
	sealedLens: readonly number[],
	plainOf: PlainOf,
	hashes: Bytes,
	pause: () => Promise<void> = yieldToUi,
): Promise<Bytes> {
	const out = new Uint8Array(part.len);
	let at = 0;
	for (let i = part.first; i <= part.last; i++) {
		if (i > part.first) {
			await pause();
		}
		const plain = await plainOf(i);
		hashes.set(new Uint8Array(await crypto.subtle.digest("SHA-256", plain)), HASH_LEN * i);
		const sealed = await sealSegmentV3(core, key, uploadId, i, count, plain);
		if (sealed.length !== sealedLens[i] || at + sealed.length > part.len) {
			throw new SealedLengthChanged(i);
		}
		out.set(sealed, at);
		at += sealed.length;
	}
	if (at !== part.len) {
		throw new SealedLengthChanged(part.last);
	}
	return out;
}

/** The plaintext digest from pass 2's segment hashes (`hashes` holds 32
 *  bytes per segment, at its index). A v3 segment is one digest chunk, except
 *  a 0-byte file's one empty segment: engram_core counts no chunk for it, so
 *  neither does this. */
export function digestV3(core: SegmentCore, size: number, hashes: Bytes): Bytes {
	return core.digest(hashes.subarray(0, HASH_LEN * Math.ceil(size / core.hashChunk)));
}

/** A stored file opened for reading: its format, its reader (engram_core's
 *  ranges and rules) and what its AAD binds. */
export interface StoredFile {
	readonly format: 2 | 3;
	readonly reader: SegmentReader;
	readonly key: CryptoKey;
	readonly uploadId: Bytes;
}

/** Opens a stored file's reader. v2 from its layout; v3 from its sealed
 *  segment index, whose length is checked (against the core's) before
 *  WebCrypto decrypts it under the file key. */
export async function openStored(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	size: number,
	partSize: number,
	sealedIndex?: Bytes,
): Promise<StoredFile> {
	if (sealedIndex === undefined) {
		const reader = core.reader2(size, partSize);
		if (!reader) {
			throw new SegmentOpenError("v2 layout refused");
		}
		return { format: 2, reader, key, uploadId };
	}
	const layout = core.layout(size, core.partSizeFor(size));
	if (!layout || sealedIndex.length !== core.v3IndexSealedLen(size)) {
		throw new SegmentOpenError("segment index has the wrong length");
	}
	let plain: Bytes;
	try {
		plain = await decrypt(key, sealedIndex, core.v3IndexAad(uploadId, layout.count));
	} catch (cause) {
		throw new SegmentOpenError("segment index failed to open", { cause });
	}
	const reader = core.reader3(size, plain);
	if (!reader) {
		throw new SegmentOpenError("segment index refused");
	}
	return { format: 3, reader, key, uploadId };
}

/** Opens sealed segment `i` of a stored file through its reader. */
export async function openSegment(
	core: SegmentCore,
	file: StoredFile,
	i: number,
	sealed: Bytes,
): Promise<Bytes> {
	const { reader } = file;
	if (!reader.admit(i, sealed.length)) {
		throw new SegmentOpenError(`segment ${i} refused`);
	}
	let decrypted: Bytes;
	try {
		const aad =
			file.format === 3
				? core.v3Aad(file.uploadId, i, reader.count, reader.plainLen(i))
				: core.aad(file.uploadId, i, reader.count);
		decrypted = await decrypt(file.key, sealed, aad);
	} catch (cause) {
		throw new SegmentOpenError(`segment ${i} of ${reader.count} failed to open`, { cause });
	}
	const plain = reader.body(i, decrypted);
	if (!plain) {
		throw new SegmentOpenError(`segment ${i} broke a reader rule`);
	}
	return plain;
}

/** The segments a read of the first `maxBytes` plaintext bytes needs (at
 *  least one), from the reader's plaintext lengths. */
export function segmentsFor(reader: SegmentReader, maxBytes?: number): number {
	if (maxBytes === undefined) {
		return reader.count;
	}
	let n = 0;
	for (let plain = 0; n < reader.count && (n === 0 || plain < maxBytes); n++) {
		plain += reader.plainLen(n);
	}
	return n;
}

/** Opens segments `0..upTo` in order, handing each one's plaintext to
 *  `onPlain` as it opens, so a caller never needs the file in one buffer.
 *  `get(start, end)` returns sealed bytes `start..end` (end exclusive; a
 *  ranged GET): one call per run of adjacent v3 segments up to `RUN_BYTES`,
 *  one per segment for v2. A whole-file read ends with the reader's finish
 *  check; a prefix read (a preview's head) is as authenticated as far as it
 *  goes. Resolves to the plaintext bytes opened. */
export async function readSegments(
	core: SegmentCore,
	file: StoredFile,
	get: (start: number, end: number) => Promise<Bytes>,
	onPlain: (plain: Bytes, plainSoFar: number) => void,
	upTo: number = file.reader.count,
): Promise<number> {
	const { reader } = file;
	const n = Math.min(Math.max(upTo, 1), reader.count);
	const cap = file.format === 3 ? RUN_BYTES : 0;
	const at = (i: number) => reader.offset(i);
	const len = (i: number) => reader.sealedLen(i);
	let soFar = 0;
	for (const run of segmentRuns(0, n, at, len, cap)) {
		const bytes = await get(run.start, run.end);
		if (bytes.length !== run.end - run.start) {
			throw new SegmentOpenError(`segments ${run.first}..${run.last} have the wrong length`);
		}
		for (let i = run.first; i <= run.last; i++) {
			const from = at(i) - run.start;
			const plain = await openSegment(core, file, i, bytes.subarray(from, from + len(i)));
			soFar += plain.length;
			onPlain(plain, soFar);
		}
	}
	if (n === reader.count && !reader.finish()) {
		throw new SegmentOpenError("object broke a reader rule");
	}
	return soFar;
}

/** `readSegments` of a whole sealed object already in memory, into one
 *  buffer (golden tests, small objects). */
export async function openObject(
	core: SegmentCore,
	file: StoredFile,
	object: Bytes,
): Promise<Bytes> {
	const last = file.reader.count - 1;
	if (object.length !== file.reader.offset(last) + file.reader.sealedLen(last)) {
		throw new SegmentOpenError("sealed object has the wrong length");
	}
	const parts: Bytes[] = [];
	const total = await readSegments(
		core,
		file,
		(start, end) => Promise.resolve(object.subarray(start, end)),
		(plain) => parts.push(plain),
	);
	const out = new Uint8Array(total);
	let at = 0;
	for (const p of parts) {
		out.set(p, at);
		at += p.length;
	}
	return out;
}

/** The plaintext digest of a file: SHA-256 of each `hashChunk` slice
 *  (WebCrypto), read one slice at a time so a large file is never whole in
 *  memory, framed by engram_core. A 0-byte file has no chunks. */
export async function plaintextDigest(core: SegmentCore, file: Blob): Promise<Bytes> {
	const count = Math.ceil(file.size / core.hashChunk);
	const hashes = new Uint8Array(HASH_LEN * count);
	for (let i = 0; i < count; i++) {
		const start = i * core.hashChunk;
		const chunk = await file.slice(start, start + core.hashChunk).arrayBuffer();
		hashes.set(new Uint8Array(await crypto.subtle.digest("SHA-256", chunk)), HASH_LEN * i);
	}
	return core.digest(hashes);
}
