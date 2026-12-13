// Attachment content format v2 in the browser: seal and open AES-256-GCM
// segments with WebCrypto, using the AAD, framing and layout of engram_core
// through the wasm core (engram-core.ts). Nothing here defines a format rule;
// spec: docs/superpowers/specs/2026-12-09-direct-s3-attachments.md section 4.
import type { SegmentCore, SegmentLayout } from "./engram-core";

const NONCE = 12;

/** Bytes WebCrypto accepts (a view over a plain ArrayBuffer). */
export type Bytes = Uint8Array<ArrayBuffer>;

/** A segment failed to open or the object broke a reader rule (wrong
 *  length, index, upload or key). Never retried as is: the bytes are wrong. */
export class SegmentOpenError extends Error {
	constructor(message: string, options?: ErrorOptions) {
		super(message, options);
		this.name = "SegmentOpenError";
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

/** Segment `index` of `count`, sealed: `nonce(12) || ciphertext || tag(16)`.
 *  `nonce` is for the golden-vector tests only; real seals draw a fresh one. */
export async function sealSegment(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	index: number,
	count: number,
	plain: Bytes,
	nonce: Bytes = crypto.getRandomValues(new Uint8Array(NONCE)),
): Promise<Bytes> {
	const additionalData = core.aad(uploadId, index, count);
	const ct = new Uint8Array(
		await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData }, key, plain),
	);
	const out = new Uint8Array(NONCE + ct.length);
	out.set(nonce);
	out.set(ct, NONCE);
	return out;
}

/** Opens one segment as segment `index` of `count` of this upload. */
export async function openSegment(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	index: number,
	count: number,
	sealed: Bytes,
): Promise<Bytes> {
	try {
		if (sealed.length < core.overhead) {
			throw new Error("short");
		}
		const additionalData = core.aad(uploadId, index, count);
		return new Uint8Array(
			await crypto.subtle.decrypt(
				{ name: "AES-GCM", iv: sealed.subarray(0, NONCE), additionalData },
				key,
				sealed.subarray(NONCE),
			),
		);
	} catch (cause) {
		throw new SegmentOpenError(`segment ${index} of ${count} failed to open`, { cause });
	}
}

/** Opens segments `0..upTo` in order, handing each one's plaintext to
 *  `onPlain` as it opens, so a caller never needs the file in one buffer.
 *  `segment(i)` yields segment i's sealed bytes (a ranged GET), so at most one
 *  sealed segment is held at a time. Reader rules by construction: every
 *  index once, in order, each exactly its layout length; a whole-file read
 *  (the default `upTo`) ends on the final segment. A prefix read (a text
 *  preview's head) opens the same segments, so it is as authenticated as far
 *  as it goes. Resolves to the plaintext bytes opened. */
export async function openEachSegment(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	layout: SegmentLayout,
	segment: (index: number) => Promise<Bytes>,
	onPlain: (plain: Bytes, plainSoFar: number) => void,
	upTo: number = layout.count,
): Promise<number> {
	const n = Math.min(Math.max(upTo, 1), layout.count);
	let at = 0;
	for (let i = 0; i < n; i++) {
		const sealed = await segment(i);
		if (sealed.length !== layout.sealedLen(i)) {
			throw new SegmentOpenError(`segment ${i} has the wrong length`);
		}
		const plain = await openSegment(core, key, uploadId, i, layout.count, sealed);
		if (plain.length !== layout.plainLen(i)) {
			throw new SegmentOpenError("plaintext size mismatch");
		}
		at += plain.length;
		onPlain(plain, at);
	}
	return at;
}

/** `openEachSegment` into one buffer of the segments' plaintext size: for a
 *  bounded read (tests, a whole object already in memory). A download builds
 *  its Blob from `openEachSegment` instead. */
export async function openSegments(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	layout: SegmentLayout,
	segment: (index: number) => Promise<Bytes>,
	upTo: number = layout.count,
	onSegment?: (plainSoFar: number) => void,
): Promise<Bytes> {
	const n = Math.min(Math.max(upTo, 1), layout.count);
	let total = 0;
	for (let i = 0; i < n; i++) {
		total += layout.plainLen(i);
	}
	const out = new Uint8Array(total);
	await openEachSegment(
		core,
		key,
		uploadId,
		layout,
		segment,
		(plain, soFar) => {
			out.set(plain, soFar - plain.length);
			onSegment?.(soFar);
		},
		upTo,
	);
	return out;
}

/** `openSegments` over a whole sealed object already in memory. */
export function openObject(
	core: SegmentCore,
	key: CryptoKey,
	uploadId: Bytes,
	layout: SegmentLayout,
	object: Bytes,
): Promise<Bytes> {
	if (object.length !== layout.sealedSize) {
		return Promise.reject(new SegmentOpenError("sealed object has the wrong length"));
	}
	return openSegments(core, key, uploadId, layout, (i) => {
		const at = layout.sealedOffset(i);
		return Promise.resolve(object.subarray(at, at + layout.sealedLen(i)));
	});
}

/** The v2 plaintext digest of a file: SHA-256 of each `hashChunk` slice
 *  (WebCrypto), read one slice at a time so a large file is never whole in
 *  memory, framed by engram_core. A 0-byte file has no chunks. */
export async function plaintextDigest(core: SegmentCore, file: Blob): Promise<Bytes> {
	const count = Math.ceil(file.size / core.hashChunk);
	const hashes = new Uint8Array(32 * count);
	for (let i = 0; i < count; i++) {
		const start = i * core.hashChunk;
		const chunk = await file.slice(start, start + core.hashChunk).arrayBuffer();
		hashes.set(new Uint8Array(await crypto.subtle.digest("SHA-256", chunk)), 32 * i);
	}
	return core.digest(hashes);
}
