// Attachment bytes in and out of the web app. Direct to storage when the
// server advertises `direct_attachments` (spec
// docs/superpowers/specs/2026-12-09-direct-s3-attachments.md, sections 5, 6
// and 8): the browser seals content format v2, or v3 (compressed per segment,
// spec 2026-12-16-attachments-v3-compression.md) when the socket lists it in
// `attachment_formats`, itself (engram_core wasm + WebCrypto), PUTs the parts
// to presigned UploadPart URLs and downloads through version-pinned presigned
// GETs, so attachment bytes stop passing through Phoenix. Everything else
// takes the server routes, as before.
//
// Presigned URLs, file keys and plaintext digests are bearer secrets: nothing
// here logs them, and a failed storage request never carries its URL out.
import { fromB64, toB64 } from "@/lib/base64";
import { encodePathSegments } from "@/lib/path";
import { type SegmentCore, type SegmentLayout, segmentCore } from "../lib/engram-core";
import { rlog } from "../observability/remote-log";
import { accountEnded, accountSignal } from "./account-work";
import { sleep } from "./backoff";
import { uploadInParts } from "./chunked-upload";
import { ApiError, api, LimitExceededError, limitExceeded } from "./client";
import {
	completeTransportRetryMs,
	completeVerdict,
	DIRECT_BATCH_BYTES,
	type Failure,
	fallbackWorthy as fallbackWorthyFailure,
	firstItem,
	type Item,
	isItem,
	itemRefusal,
	nextBatch,
	type PlannedPart,
	partPutOk,
	planOf,
	READ_FORMATS,
	segmentGetOk,
	startMayHaveOpened,
	startVerdict,
	str,
	TARGET_ATTEMPTS,
	TARGET_RETRY_MS,
	targetChanged,
	targetFormat,
	targetVerdict,
	urlsByPart,
	writeFormat,
} from "./direct-transfer-core/core";
import {
	type Bytes,
	digestV3,
	importFileKey,
	newFileKey,
	openStored,
	plaintextDigest,
	readSegments,
	SealedLengthChanged,
	type StoredFile,
	sealSegment,
	segmentsFor,
	uuidBytes,
} from "./direct-transfer-core/segments";
import type { AttachmentSummary } from "./queries";
import { requestVaultId, withVault } from "./request-vault";
import { attachmentFormats, attachmentPartSize, directAttachmentsEnabled } from "./server-features";
import { plainReader, v3Layout } from "./v3-seal";
import { sealedLensOff, sealPartOff } from "./v3-seal-client";

const isAbort = (e: unknown) => e instanceof Error && e.name === "AbortError";

function isAttachment(v: unknown): v is AttachmentSummary {
	return isItem(v) && typeof v.id === "string" && typeof v.path === "string";
}

/** An answer's attachment row; a reply without one is not one we can trust. */
function attachmentOf(item: Item): AttachmentSummary {
	const att = item.attachment;
	if (isAttachment(att)) {
		return att;
	}
	throw new DirectFallback("bad_reply");
}

// ── Errors ───────────────────────────────────────────────────────────

/** A per-file refusal inside a batch reply, as the error the same refusal of
 *  a single-file call throws. */
function itemError(item: Item): Error {
	const r = itemRefusal(item);
	return r.limit ? limitExceeded(r.limit) : new ApiError(r.status, r.code, r.retryAfterS, r.code);
}

/** An upload answer that sends the file elsewhere; a 5xx one keeps its status
 *  as the cause (the server or its storage failed, not this session). */
function itemFallbackError(reason: string, item: Item): DirectFallback {
	const down = typeof item.status === "number" && item.status >= 500;
	return new DirectFallback(reason, down ? { cause: itemError(item) } : undefined);
}

/** A thrown error as the core's rules see it (`ApiError.message` is the
 *  body's `error`); anything without a status is transport. */
const failureOf = (e: unknown): Failure =>
	e instanceof ApiError ? { status: e.status, error: e.message } : {};

/** The core's whole-response rule (`fallbackWorthy`). An abort, a plan
 *  refusal and a fallback already decided are never fallback-worthy. */
function fallbackWorthy(e: unknown): boolean {
	if (isAbort(e) || e instanceof LimitExceededError || e instanceof DirectFallback) {
		return false;
	}
	return fallbackWorthyFailure(failureOf(e));
}

/** The wasm core and WebCrypto (secure contexts only: a self-host reached
 *  over plain http from a LAN address has none), or a fallback. */
async function directCore(): Promise<SegmentCore> {
	if (!globalThis.crypto?.subtle || typeof crypto.randomUUID !== "function") {
		throw new DirectFallback("no_webcrypto");
	}
	try {
		return await segmentCore();
	} catch (cause) {
		throw new DirectFallback("no_wasm_core", { cause });
	}
}

/** Where and how long a request of one transfer goes. */
interface RequestAt {
	signal?: AbortSignal;
	/** The vault the file was picked for. Without it, the active one. */
	vaultId?: string | null;
}

/** A direct route call; a fallback-worthy failure becomes DirectFallback
 *  (the caller aborts any session it holds). */
async function directPost(route: string, body: unknown, at: RequestAt = {}): Promise<unknown> {
	try {
		return await withVault(at.vaultId ?? null, () =>
			api.post<unknown>(route, body, { signal: at.signal }),
		);
	} catch (cause) {
		if (!fallbackWorthy(cause)) {
			throw cause;
		}
		const status = cause instanceof ApiError ? cause.status : "none";
		throw new DirectFallback(`status=${status}`, { cause });
	}
}

// ── Storage ──────────────────────────────────────────────────────────

/** One request to a presigned URL: no cookies, no referrer, no cache. Rejects
 *  only on transport (or abort), with an error that never names the URL. */
async function storage(
	method: "GET" | "PUT",
	url: string,
	headers: Record<string, string>,
	body: Bytes | undefined,
	signal?: AbortSignal,
): Promise<Response> {
	try {
		return await fetch(url, {
			method,
			headers,
			body,
			signal,
			credentials: "omit",
			referrerPolicy: "no-referrer",
			cache: "no-store",
		});
	} catch (cause) {
		if (isAbort(cause)) {
			throw cause;
		}
		throw new DirectFallback(`storage ${method} transport`, { cause });
	}
}

// Part PUTs carry their SHA-256 here; the bucket's CORS rule allows it.
const CHECKSUM_HEADER = "x-amz-checksum-sha256";
// The SHA-256 of no bytes, base64: a well-formed value for the probe below.
const EMPTY_SHA256 = "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=";

// ── Direct upload ────────────────────────────────────────────────────

/** Reasons without a cause that leave a session able to go on: a part storage
 *  refused or dropped twice, an answer without what it should carry. */
const RESUMABLE_REASONS = new Set(["part_put", "missing_part_url", "bad_reply"]);
/** Complete's 404s that stored nothing. */
const GONE_REASONS = new Set(["not_found", "upload_gone"]);

interface SealedPart {
	n: number;
	sealed: Bytes;
	sha256: string;
}

const partOf = async (n: number, sealed: Bytes): Promise<SealedPart> => ({
	n,
	sealed,
	sha256: toB64(new Uint8Array(await crypto.subtle.digest("SHA-256", sealed))),
});

/** The file's parts sealed on demand under one key and upload id, each read
 *  from the file as it is sealed, so memory holds at most one batch. A part is
 *  kept only until its PUT lands (a re-seal draws a new nonce, so it would not
 *  match the checksum already signed into its URL). Format v2: part n is
 *  segment n - 1. Format v3: part n is the plan's segments (`V3Sealer`). */
class Sealer {
	/** Part numbers storage took: a resumed upload sends only the others. */
	readonly stored = new Set<number>();

	constructor(
		protected readonly core: SegmentCore,
		protected readonly key: CryptoKey,
		protected readonly uploadId: Bytes,
		readonly layout: SegmentLayout,
		protected readonly file: Blob,
		private readonly batchBytes: number,
	) {}

	/** Parts in the upload. */
	get parts(): number {
		return this.layout.count;
	}

	/** Part n's sealed length. */
	sealedLen(n: number): number {
		return this.layout.sealedLen(n - 1);
	}

	/** Part n's plaintext bytes (progress). */
	plainLen(n: number): number {
		return this.layout.plainLen(n - 1);
	}

	async seal(n: number): Promise<SealedPart> {
		const i = n - 1;
		const plain = await plainReader(this.file, this.layout)(i);
		const sealed = await sealSegment(
			this.core,
			this.key,
			this.uploadId,
			i,
			this.layout.count,
			plain,
		);
		return partOf(n, sealed);
	}

	/** Part numbers not stored yet, in order. */
	pending(): number[] {
		return Array.from({ length: this.parts }, (_, i) => i + 1).filter((n) => !this.stored.has(n));
	}

	/** Parts `ns[at]..` until the next would pass the batch bound (at least one). */
	batchOf(ns: readonly number[], at: number): Promise<SealedPart[]> {
		return this.sealWhile((k) => ns[at + k]);
	}

	/** What one part-urls call may presign (the core's `nextBatch`), sealed
	 *  one part at a time. */
	private async sealWhile(next: (k: number) => number | undefined): Promise<SealedPart[]> {
		const out: SealedPart[] = [];
		for (const n of nextBatch(next, (m) => this.sealedLen(m), this.batchBytes)) {
			out.push(await this.seal(n));
		}
		return out;
	}
}

/** Format v3's pass 2, part by part as the server planned them. Each
 *  segment must seal to pass 1's length (SealedLengthChanged otherwise), and
 *  each segment's plaintext SHA-256 is kept for the digest, so the digest is
 *  over exactly the bytes sealed. */
class V3Sealer extends Sealer {
	private readonly hashes: Bytes;

	constructor(
		core: SegmentCore,
		key: CryptoKey,
		uploadId: Bytes,
		layout: SegmentLayout,
		file: Blob,
		batchBytes: number,
		private readonly plan: readonly PlannedPart[],
		private readonly sealedLens: readonly number[],
	) {
		super(core, key, uploadId, layout, file, batchBytes);
		this.hashes = new Uint8Array(32 * layout.count);
	}

	override get parts(): number {
		return this.plan.length;
	}

	private part(n: number): PlannedPart {
		const p = this.plan[n - 1];
		if (!p) {
			throw new DirectFallback("bad_plan");
		}
		return p;
	}

	override sealedLen(n: number): number {
		return this.part(n).len;
	}

	override plainLen(n: number): number {
		const p = this.part(n);
		let len = 0;
		for (let i = p.first; i <= p.last; i++) {
			len += this.layout.plainLen(i);
		}
		return len;
	}

	override async seal(n: number): Promise<SealedPart> {
		// Off the UI thread (v3-seal-client.ts); the part's segment hashes
		// come back with it.
		const part = this.part(n);
		const { sealed, hashes } = await sealPartOff(this.core, {
			file: this.file,
			key: this.key,
			uploadId: this.uploadId,
			part,
			sealedLens: this.sealedLens,
		});
		this.hashes.set(hashes, 32 * part.first);
		return partOf(n, sealed);
	}

	/** The plaintext digest, once every part was sealed. */
	digest(): string {
		return toB64(digestV3(this.core, this.layout.size, this.hashes));
	}
}

async function partUrls(uploadId: string, parts: SealedPart[], at: RequestAt): Promise<unknown> {
	const resp = await directPost(
		`/attachment-uploads/${uploadId}/part-urls`,
		{ parts: parts.map((p) => ({ n: p.n, sha256: p.sha256 })) },
		at,
	);
	return isItem(resp) ? resp.urls : undefined;
}

async function putPart(url: string, part: SealedPart, signal?: AbortSignal): Promise<boolean> {
	// The URL signs this exact length and checksum. A Uint8Array body sends
	// no Content-Type, so the CORS preflight asks for the checksum header only.
	let res: Response;
	try {
		res = await storage("PUT", url, { [CHECKSUM_HEADER]: part.sha256 }, part.sealed, signal);
	} catch (e) {
		// A dropped connection is retried like a refusal: the part is the same
		// bytes under the same checksum, and giving up here would re-send the
		// whole file through the server route.
		if (!(e instanceof DirectFallback)) {
			throw e;
		}
		rlog().warn("attachments", `Direct part PUT lost in transport | part=${part.n}`);
		return false;
	}
	const ok = partPutOk(res.status);
	if (!ok) {
		rlog().warn("attachments", `Direct part PUT refused | status=${res.status} part=${part.n}`);
	}
	return ok;
}

/** PUTs each part to its URL. A refused or dropped PUT (an expired or
 *  rotated URL, a lost connection) re-asks part-urls for that part once; a
 *  second failure gives up. */
async function putParts(
	uploadId: string,
	parts: SealedPart[],
	urls: unknown,
	stored: Set<number>,
	at: RequestAt,
): Promise<void> {
	const byN = urlsByPart(urls);
	for (const part of parts) {
		const url = byN.get(part.n);
		if (!url) {
			throw new DirectFallback("missing_part_url");
		}
		let ok = await putPart(url, part, at.signal);
		if (!ok) {
			const again = urlsByPart(await partUrls(uploadId, [part], at)).get(part.n);
			ok = again !== undefined && (await putPart(again, part, at.signal));
		}
		if (!ok) {
			throw new DirectFallback("part_put");
		}
		stored.add(part.n);
		// Release the sealed bytes as soon as storage holds them.
		part.sealed = new Uint8Array(0);
	}
}

/** Batch by batch, as the first pass: one part-urls call for every missing
 *  part would pass the server's 64 MiB sealed bound (413), and sealing them
 *  all at once would hold the whole file sealed. */
async function resealMissing(
	uploadId: string,
	missing: number[],
	sealer: Sealer,
	at: RequestAt,
): Promise<void> {
	for (let from = 0; from < missing.length; ) {
		const parts = await sealer.batchOf(missing, from);
		await putParts(uploadId, parts, await partUrls(uploadId, parts, at), sealer.stored, at);
		from += parts.length;
	}
}

async function complete(
	uploadId: string,
	digest: string,
	sealer: Sealer,
	opts: UploadOpts,
): Promise<UploadResult> {
	const { signal, retryMs = 1000 } = opts;
	let resealed = false;
	for (let attempt = 1; ; attempt++) {
		let resp: unknown;
		try {
			resp = await withVault(opts.vaultId ?? null, () =>
				api.post<unknown>(
					"/attachment-uploads/complete",
					{ uploads: [{ upload_id: uploadId, plaintext_digest: digest }] },
					{ signal },
				),
			);
		} catch (e) {
			// Transport: the complete may have committed, so retry it (it is
			// idempotent) before giving the file to the server route.
			const answered = e instanceof ApiError || e instanceof LimitExceededError || isAbort(e);
			const wait = answered ? null : completeTransportRetryMs(attempt, retryMs);
			if (wait !== null) {
				await sleep(wait, signal);
				continue;
			}
			throw e;
		}
		const item = firstItem(resp, "uploads");
		const verdict = completeVerdict(item, attempt, resealed);
		switch (verdict.kind) {
			case "done":
				return { attachment: attachmentOf(item) };
			case "superseded":
				return { attachment: null };
			case "fallback":
				throw itemFallbackError(verdict.reason, item);
			case "retry":
				opts.onRetry?.(itemError(item));
				await sleep(verdict.waitMs, signal);
				continue;
			case "reseal":
				resealed = true;
				await resealMissing(uploadId, verdict.missing, sealer, opts);
				continue;
			default:
				throw itemError(item);
		}
	}
}

/** Abort before fallback (spec section 5): frees the session's declared
 *  bytes before the server route's start counts them. Best effort: the 24 h
 *  sweep reclaims a session this cannot reach. */
async function abortSession(
	uploadId: string,
	{ vaultId = null, signal }: RequestAt,
): Promise<void> {
	if (accountEnded(signal)) {
		return; // not ours to name any more
	}
	try {
		await withVault(vaultId, () => api.del(`/attachment-uploads/${uploadId}`));
	} catch (e) {
		const status = e instanceof ApiError ? e.status : "none";
		rlog().info("attachments", `Upload abort failed, left to the sweep | status=${status}`);
	}
}

/** Raw bytes, not base64 JSON. Parts when the server offers them and the file
 *  is bigger than one part (so a file over the single-request ceiling always
 *  has a route); otherwise one request up to its size limit. */
function serverUpload(file: File, path: string, opts: UploadOpts): Promise<UploadResult> {
	const { signal, onProgress, onRetry, vaultId = null } = opts;
	const partSize = attachmentPartSize();
	if (partSize !== null && file.size > partSize) {
		return uploadInParts(file, path, { signal, onProgress, onRetry, vaultId });
	}
	return withVault(vaultId, () =>
		api.postRaw<{ attachment: AttachmentSummary }>(
			"/attachments",
			file,
			{
				path,
				mtime: Math.floor(file.lastModified / 1000),
				mime_type: file.type || undefined,
			},
			{ signal },
		),
	);
}

// ── Direct download ──────────────────────────────────────────────────

async function directOrServer(file: File, path: string, opts: UploadOpts): Promise<UploadResult> {
	if (directAttachmentsEnabled()) {
		try {
			return await directUpload(file, path, opts);
		} catch (e) {
			if (!(e instanceof DirectFallback)) {
				throw e;
			}
			rlog().info("attachments", `Direct upload fell back to the server | reason=${e.reason}`);
		}
	}
	return serverUpload(file, path, opts);
}

/** download-targets for one path: the servable target, or the per-item
 *  refusal thrown as the error `?raw=1` gives. */
async function downloadTarget(path: string, signal?: AbortSignal): Promise<Item> {
	for (let attempt = 1; ; attempt++) {
		const resp = await directPost(
			"/attachments/download-targets",
			{ paths: [path], formats: READ_FORMATS },
			{ signal },
		);
		const item = firstItem(resp, "targets");
		const verdict = targetVerdict(item);
		if (verdict.kind === "fallback") {
			throw new DirectFallback(verdict.reason);
		}
		if (verdict.kind === "refused") {
			throw itemError(item);
		}
		if (verdict.kind === "ok") {
			return item;
		}
		// Past the response's segment index cap: ask again, a few times.
		if (attempt >= TARGET_ATTEMPTS) {
			throw new DirectFallback("targets_retry");
		}
		await sleep(TARGET_RETRY_MS, signal);
	}
}

/** The pinned target's stored file, opened for reading (v3: its sealed
 *  segment index checked and decrypted), or a fallback. */
async function storedOf(core: SegmentCore, pinned: Item): Promise<StoredFile> {
	const format = targetFormat(pinned);
	const key = await importFileKey(fromB64(str(pinned.file_key)));
	let stored: StoredFile;
	try {
		stored = await openStored(
			core,
			key,
			uuidBytes(str(pinned.upload_id)),
			Number(pinned.size_bytes),
			Number(pinned.segment_size),
			format === 3 ? fromB64(str(pinned.segment_index)) : undefined,
		);
	} catch (cause) {
		throw new DirectFallback(format === 3 ? "bad_index" : "bad_layout", { cause });
	}
	if (stored.reader.count !== pinned.segment_count) {
		stored.reader.free();
		throw new DirectFallback("bad_layout");
	}
	return stored;
}

/** The file changed while it downloaded: restart from this target. */
class TargetChanged extends Error {
	constructor(readonly target: Item) {
		super("attachment changed during download");
		this.name = "TargetChanged";
	}
}

/** One pass over a pinned target: ranged GETs of whole sealed segments (v3:
 *  runs of adjacent segments), each opened through engram_core's reader as
 *  it lands. An expired or refused link (403) is re-asked: the same version
 *  continues, a changed one throws TargetChanged. */
async function downloadPinned(
	core: SegmentCore,
	path: string,
	pinned: Item,
	opts: DownloadOpts,
): Promise<Blob> {
	const stored = await storedOf(core, pinned);
	try {
		return await readPinned(core, path, pinned, stored, opts);
	} finally {
		stored.reader.free();
	}
}

async function readPinned(
	core: SegmentCore,
	path: string,
	pinned: Item,
	stored: StoredFile,
	opts: DownloadOpts,
): Promise<Blob> {
	const { signal, onProgress, maxBytes } = opts;
	let url = str(pinned.url);
	const fetchRange = async (start: number, end: number): Promise<Bytes> => {
		const range = { Range: `bytes=${start}-${end - 1}` };
		let res = await storage("GET", url, range, undefined, signal);
		if (res.status === 403) {
			const fresh = await downloadTarget(path, signal);
			if (targetChanged(pinned, fresh)) {
				throw new TargetChanged(fresh);
			}
			url = str(fresh.url);
			res = await storage("GET", url, range, undefined, signal);
		}
		if (!segmentGetOk(res.status)) {
			throw new DirectFallback(`storage GET status=${res.status}`);
		}
		return new Uint8Array(await res.arrayBuffer());
	};
	const size = Number(pinned.size_bytes);
	const upTo = segmentsFor(stored.reader, maxBytes);
	const want = maxBytes === undefined ? size : Math.min(maxBytes, size);
	const type = str(pinned.mime_type);
	// Grown a segment at a time: the browser holds (and may page out) the
	// Blob, so a large file is never one contiguous copy in the JS heap.
	let blob = new Blob([], { type });
	await readSegments(
		core,
		stored,
		fetchRange,
		(plain, soFar) => {
			const keep = plain.length - Math.max(0, soFar - want);
			blob = new Blob([blob, keep < plain.length ? plain.subarray(0, keep) : plain], { type });
			onProgress?.(soFar);
		},
		upTo,
	);
	return blob;
}

// ── Upload by format ─────────────────────────────────────────────────

/** Times a v3 file restarts as a new session after pass 2 sealed a segment to
 *  another length than pass 1 (the file changed under us); then it falls
 *  back to the server route. */
const V3_SEAL_ATTEMPTS = 2;

/** The connection, the server or the storage failed, so an open session can go
 *  on later. Everything else is an answer about this file or session. */
function resumable(e: unknown): boolean {
	const root = rootCause(e);
	if (root instanceof ApiError) {
		return startMayHaveOpened(failureOf(root)) || root.status === 429;
	}
	return root instanceof DirectFallback
		? RESUMABLE_REASONS.has(root.reason)
		: // What fetch rejects with when there is no answer.
			root instanceof TypeError;
}

/** 409 codes that say a session cannot take or save this file any more. */
const DEAD_SESSION = new Set(["upload_too_old", "upload_id_conflict", "upload_not_open"]);

/** The resumed session is gone (or the file no longer matches it): only a new
 *  one can store the file. */
function sessionGone(e: unknown): boolean {
	const root = rootCause(e);
	if (root instanceof ApiError) {
		return root.status === 404 || (root.status === 409 && DEAD_SESSION.has(root.message));
	}
	return (
		root instanceof SealedLengthChanged ||
		(root instanceof DirectFallback && GONE_REASONS.has(root.reason))
	);
}

/** Opens one session, or asks again about one whose first answer was lost: the
 *  id and key stay the same, which the server answers from the session it has.
 *  `again` repeats the whole step. */
interface Opening {
	uploadId: string;
	again: (opts: UploadOpts) => Promise<UploadResult | null>;
	/** `onSession` was told. */
	told?: boolean;
}

/** A start answer's item, or the error that ends the file. A start lost in
 *  transport or failed with a 5xx may have opened the session first (the id
 *  is ours, so it can be named): it is kept to ask again when the caller
 *  resumes, else aborted before the fallback, or its declared bytes would
 *  count against the quota twice. */
async function startSession(opening: Opening, body: Item, opts: UploadOpts): Promise<Item> {
	const opened = () => {
		if (!opening.told) {
			opening.told = true;
			opts.onSession?.();
		}
	};
	try {
		const item = firstItem(
			await directPost("/attachment-uploads/direct", { uploads: [body] }, opts),
			"uploads",
		);
		if (item.status === 201) {
			opened();
		}
		return item;
	} catch (e) {
		if (e instanceof DirectFallback && startMayHaveOpened(failureOf(e.cause))) {
			opened();
			if (opts.resume) {
				opts.resume.again = opening.again;
				opts.resume.uploadId = opening.uploadId;
			} else {
				await abortSession(opening.uploadId, opts);
			}
		}
		throw e;
	}
}

/** The start fields every format sends. */
const startFields = (file: File, path: string, uploadId: string, raw: Bytes): Item => ({
	client_upload_id: uploadId,
	path,
	size_bytes: file.size,
	mime_type: file.type || undefined,
	mtime: Math.floor(file.lastModified / 1000),
	file_key: toB64(raw),
});

/** PUTs every part of an opened session storage lacks (`first`, already
 *  presigned by start, when given; none when storage already `assembled` it),
 *  then completes it. A lost connection keeps the session for a caller that
 *  resumes. Every other answer that ends the upload aborts it: an open
 *  session's declared bytes count against the quota for 24 h, so the fallback
 *  (or a new upload of the same file) would see them twice. A no-op on a
 *  session that did complete. */
async function transfer(
	uploadId: string,
	sealer: Sealer,
	first: { parts: SealedPart[]; urls: unknown } | null | "assembled",
	digest: () => string,
	opts: UploadOpts,
): Promise<UploadResult> {
	const { onProgress, resume } = opts;
	try {
		// part-urls presigns one batch at a time, so at most one batch is held
		// sealed.
		let done = 0;
		const count = (ns: Iterable<number>) => {
			for (const n of ns) {
				done += sealer.plainLen(n);
			}
			onProgress?.(done, sealer.layout.size);
		};
		const put = async (parts: SealedPart[], urls: unknown) => {
			await putParts(uploadId, parts, urls, sealer.stored, opts);
			count(parts.map((p) => p.n));
		};
		const pending = first === "assembled" ? [] : sealer.pending();
		if (sealer.stored.size > 0) {
			count(sealer.stored);
		}
		let at = 0;
		if (first && first !== "assembled") {
			await put(first.parts, first.urls);
			at = first.parts.length;
		}
		while (at < pending.length) {
			const batch = await sealer.batchOf(pending, at);
			await put(batch, await partUrls(uploadId, batch, opts));
			at += batch.length;
		}
		return await complete(uploadId, digest(), sealer, opts);
	} catch (e) {
		if (resume && resumable(e)) {
			resume.again = (next) => transfer(uploadId, sealer, null, digest, next);
			resume.uploadId = uploadId;
		} else {
			if (resume) {
				resume.again = undefined;
			}
			await abortSession(uploadId, opts);
		}
		if (e instanceof DirectFallback || e instanceof SealedLengthChanged || !fallbackWorthy(e)) {
			throw e;
		}
		throw new DirectFallback("transfer", { cause: e });
	}
}

/** Format v2: the first batch's checksums ride on start, which presigns it. */
async function uploadV2(
	core: SegmentCore,
	file: File,
	path: string,
	opts: UploadOpts,
): Promise<UploadResult> {
	const batchBytes = opts.batchBytes ?? DIRECT_BATCH_BYTES;
	const layout = core.layout(file.size, opts.partSize ?? core.partSizeFor(file.size));
	// Past the format's ceiling: the server route gives the plan refusal.
	if (!layout) {
		throw new DirectFallback("too_large");
	}
	const uploadId = crypto.randomUUID();
	const { raw, key } = await newFileKey();
	const sealer = new Sealer(core, key, uuidBytes(uploadId), layout, file, batchBytes);
	// One SHA-256 pass over the file, a chunk at a time.
	const digest = toB64(await plaintextDigest(core, file));
	const open = async (o: UploadOpts): Promise<UploadResult> => {
		const first = await sealer.batchOf(sealer.pending(), 0);
		const item = await startSession(
			opening,
			{ ...startFields(file, path, uploadId, raw), part_sha256: first.map((p) => p.sha256) },
			o,
		);
		const verdict = startVerdict(item);
		switch (verdict.kind) {
			case "fallback":
				throw itemFallbackError(verdict.reason, item);
			case "completed":
				return { attachment: attachmentOf(item) };
			case "put":
				return transfer(uploadId, sealer, { parts: first, urls: item.urls }, () => digest, o);
			case "assembled":
				return transfer(uploadId, sealer, "assembled", () => digest, o);
			default:
				throw itemError(item);
		}
	};
	const opening: Opening = { uploadId, again: open };
	return open(opts);
}

/** Format v3, one session: pass 1 measures every segment's sealed length,
 *  start sends them and answers the server's part plan, pass 2 seals part by
 *  part as planned. Null when the server answers `format_unsupported` (no
 *  session opened): the file goes v2. A segment sealing to another length
 *  than pass 1 throws SealedLengthChanged after the session is aborted. */
async function uploadV3Once(
	core: SegmentCore,
	layout: SegmentLayout,
	file: File,
	path: string,
	opts: UploadOpts,
): Promise<UploadResult | null> {
	const sealedLens = await sealedLensOff(core, file);
	const uploadId = crypto.randomUUID();
	const { raw, key } = await newFileKey();
	const body = { ...startFields(file, path, uploadId, raw), format: 3, sealed_lens: sealedLens };
	const open = async (o: UploadOpts): Promise<UploadResult | null> =>
		openedV3(core, layout, file, { uploadId, key, sealedLens }, await start(o), o);
	const opening: Opening = { uploadId, again: open };
	const start = (o: UploadOpts) => startSession(opening, body, o);
	return open(opts);
}

/** What follows a v3 start's answer. */
async function openedV3(
	core: SegmentCore,
	layout: SegmentLayout,
	file: File,
	sealed: { uploadId: string; key: CryptoKey; sealedLens: number[] },
	item: Item,
	opts: UploadOpts,
): Promise<UploadResult | null> {
	const { uploadId, key, sealedLens } = sealed;
	const verdict = startVerdict(item);
	switch (verdict.kind) {
		case "fallback":
			throw itemFallbackError(verdict.reason, item);
		case "completed":
			return { attachment: attachmentOf(item) };
		case "v2":
			return null;
		case "put":
		case "assembled":
			break;
		default:
			throw itemError(item);
	}
	const plan = planOf(item, layout.count);
	if (verdict.kind === "put" && !plan) {
		await abortSession(uploadId, opts);
		throw new DirectFallback("bad_plan");
	}
	const sealer = new V3Sealer(
		core,
		key,
		uuidBytes(uploadId),
		layout,
		file,
		opts.batchBytes ?? DIRECT_BATCH_BYTES,
		plan ?? [],
		sealedLens,
	);
	if (verdict.kind === "assembled") {
		// Storage holds every part already: only the digest is missing.
		const digest = toB64(await plaintextDigest(core, file));
		return transfer(uploadId, sealer, "assembled", () => digest, opts);
	}
	return transfer(uploadId, sealer, null, () => sealer.digest(), opts);
}

/** Format v3 with its restarts, or null for v2 (`format_unsupported`, or a
 *  core whose digest chunk is not its segment size). */
async function uploadV3(
	core: SegmentCore,
	file: File,
	path: string,
	opts: UploadOpts,
): Promise<UploadResult | null> {
	const layout = v3Layout(core, file.size);
	if (!layout) {
		throw new DirectFallback("too_large");
	}
	if (layout.partSize !== core.hashChunk) {
		return null;
	}
	for (let attempt = 1; ; attempt++) {
		try {
			return await uploadV3Once(core, layout, file, path, opts);
		} catch (e) {
			if (!(e instanceof SealedLengthChanged)) {
				throw e;
			}
			rlog().info("attachments", `Direct v3 upload restarts | attempt=${attempt}`);
			if (attempt >= V3_SEAL_ATTEMPTS) {
				throw new DirectFallback("sealed_length_changed", { cause: e });
			}
		}
	}
}

/** The file is still the one its stored parts came from: a browser refuses to
 *  read a File that changed on disk. Old and new parts must never mix. */
async function sameFile(file: File, resume: UploadResume): Promise<boolean> {
	const { size, lastModified } = resume.of ?? file;
	if (size !== file.size || lastModified !== file.lastModified) {
		return false;
	}
	try {
		await file.slice(0, 1).arrayBuffer();
		return true;
	} catch {
		return false;
	}
}

/** Goes on with the upload a lost connection left, or null when there is none
 *  to go on with (the server dropped its session, or it goes v2). */
async function resumed(file: File, opts: UploadOpts): Promise<UploadResult | null> {
	const { resume } = opts;
	if (!resume?.again) {
		return null;
	}
	if (!(await sameFile(file, resume))) {
		resume.again = undefined;
		if (resume.uploadId) {
			await abortSession(resume.uploadId, opts);
		}
		return null;
	}
	try {
		return await resume.again(opts);
	} catch (e) {
		if (!sessionGone(e)) {
			throw e;
		}
		resume.again = undefined;
		return null;
	}
}

/** One file as a new session, v3 first when the server lists it. */
async function newUpload(file: File, path: string, opts: UploadOpts): Promise<UploadResult> {
	const core = await directCore();
	if (writeFormat(attachmentFormats()) === 3) {
		const v3 = await uploadV3(core, file, path, opts);
		if (v3) {
			return v3;
		}
		rlog().info("attachments", "Direct upload sealed as v2 | reason=format_unsupported");
	}
	return uploadV2(core, file, path, opts);
}

// ── Public API ───────────────────────────────────────────────────────

/** A fresh upload answers 503 until the server's read-back verifies it.
 *  Seven attempts let the server's 5 s retry-after fill the 30 s budget. */
const VERIFY_ATTEMPTS = 7;
const VERIFY_MIN_WAIT_MS = 1000;
const VERIFY_MAX_WAIT_MS = 10_000;
const VERIFY_TOTAL_WAIT_MS = 30_000;

function isVerifyPending(e: unknown): e is ApiError {
	return e instanceof ApiError && e.status === 503 && e.code === "verify_pending";
}

async function fetchAttachmentBlobOnce(path: string, opts?: DownloadOpts): Promise<Blob> {
	if (directAttachmentsEnabled()) {
		try {
			return await directDownload(path, opts);
		} catch (e) {
			if (!(e instanceof DirectFallback)) {
				throw e;
			}
			rlog().info("attachments", `Direct download fell back to the server | reason=${e.reason}`);
		}
	}
	const raw = `/attachments/${encodePathSegments(path)}?raw=1`;
	return opts ? api.getBlob(raw, opts) : api.getBlob(raw);
}

/** Direct transfer cannot serve this file now; the caller takes the server
 *  route. Raised only for the spec's fallback triggers (section 8 step 4). */
export class DirectFallback extends Error {
	constructor(
		readonly reason: string,
		options?: ErrorOptions,
	) {
		super(`direct transfer unavailable: ${reason}`, options);
		this.name = "DirectFallback";
	}
}

/** The failure under any DirectFallback that wraps it. */
export function rootCause(e: unknown): unknown {
	return e instanceof DirectFallback && e.cause !== undefined ? rootCause(e.cause) : e;
}

export interface UploadOpts extends RequestAt {
	onProgress?: (done: number, total: number) => void;
	onRetry?: (err: unknown) => void;
	/** Keeps an upload whose connection was lost: pass the same object (and the
	 *  same file and path) again to go on with it. Without one, a lost upload's
	 *  session is aborted, for the server route. */
	resume?: UploadResume;
	/** A session was opened, or may have been (its answer was lost): once per
	 *  session, which is what an upload link counts. */
	onSession?: () => void;
	/** Test seam: sealed bytes per start or part-urls call. */
	batchBytes?: number;
	/** Test seam: the first complete retry's wait. */
	retryMs?: number;
	/** Test seam: a part size other than the part-size rule's (8 MiB), so a
	 *  multi-part upload fits a unit test's memory. */
	partSize?: number;
}

/** An upload kept across tries: its session, key and stored parts. */
export interface UploadResume {
	/** Set while there is something to go on with. */
	again?: (opts: UploadOpts) => Promise<UploadResult | null>;
	/** The session `again` goes on with. */
	uploadId?: string;
	/** The file as it was then. */
	of?: { size: number; lastModified: number };
}

export interface DownloadOpts {
	signal?: AbortSignal;
	/** Plaintext bytes received so far. */
	onProgress?: (received: number) => void;
	/** Stop once this many bytes are in (a text preview's head). */
	maxBytes?: number;
}

/** `attachment` is null only when a retried direct complete found the upload
 *  committed and its row since replaced: done, the tree refetch shows the
 *  newer write. */
export interface UploadResult {
	attachment: AttachmentSummary | null;
}

/** Seal, PUT and complete one file straight to storage: format v3 when the
 *  socket lists it, else (or when the server refuses v3 for this file) v2.
 *  Throws DirectFallback for the spec's fallback triggers, after aborting any
 *  session it opened; any other error is the upload's own (and its session
 *  is aborted too). `opts.resume` keeps a lost one instead. */
export async function directUpload(
	file: File,
	path: string,
	opts: UploadOpts = {},
): Promise<UploadResult> {
	const { resume } = opts;
	try {
		const result = (await resumed(file, opts)) ?? (await newUpload(file, path, opts));
		if (resume) {
			resume.again = undefined;
		}
		return result;
	} catch (e) {
		if (resume) {
			resume.of = { size: file.size, lastModified: file.lastModified };
			if (!resumable(e)) {
				resume.again = undefined;
			}
		}
		throw e;
	}
}

/** Download one attachment straight from storage and open it here. Throws
 *  DirectFallback when the server route should serve it (an older row, the
 *  flag off, any direct failure); a 404, 410 blob_missing or 503
 *  verify_pending is thrown as the ApiError `GET ?raw=1` gives. Bytes are
 *  only returned once every segment asked for opened. */
export async function directDownload(path: string, opts: DownloadOpts = {}): Promise<Blob> {
	const core = await directCore();
	const first = await downloadTarget(path, opts.signal);
	try {
		try {
			return await downloadPinned(core, path, first, opts);
		} catch (e) {
			// A changed file restarts from segment 0, once, rather than
			// splicing segments of two versions.
			if (e instanceof TargetChanged) {
				return await downloadPinned(core, path, e.target, opts);
			}
			throw e;
		}
	} catch (failure) {
		if (failure instanceof DirectFallback || !fallbackWorthy(failure)) {
			throw failure;
		}
		throw new DirectFallback("open_failed", { cause: failure });
	}
}

/** Upload one file: direct to storage when the server offers it, else (or
 *  when direct cannot serve it) the server routes. */
export async function uploadAttachment(
	file: File,
	path: string,
	options: UploadOpts = {},
): Promise<UploadResult> {
	// One vault and one account for every request of this upload, whatever the user
	// opens next.
	const signal = options.signal ?? accountSignal();
	const opts = { ...options, signal, vaultId: options.vaultId ?? requestVaultId() };
	try {
		return await directOrServer(file, path, opts);
	} catch (e) {
		throw accountEnded(signal) ? signal.reason : e;
	}
}

/** One attachment's bytes: direct from storage when the server offers it,
 *  else (or when direct cannot serve it) `GET ?raw=1`. A 404, 410 or 503 is
 *  thrown as the same ApiError either way, except a 503 `verify_pending`
 *  (a just-uploaded file whose read-back is running): retried a bounded
 *  number of times, honouring the server's retry-after. */
export async function fetchAttachmentBlob(path: string, opts?: DownloadOpts): Promise<Blob> {
	let waited = 0;
	for (let attempt = 1; ; attempt++) {
		try {
			return await fetchAttachmentBlobOnce(path, opts);
		} catch (e) {
			if (!isVerifyPending(e) || attempt >= VERIFY_ATTEMPTS) {
				throw e;
			}
			const wanted = (e.retryAfterS ?? 0) * 1000;
			const wait = Math.min(Math.max(wanted, VERIFY_MIN_WAIT_MS), VERIFY_MAX_WAIT_MS);
			if (waited + wait > VERIFY_TOTAL_WAIT_MS) {
				throw e;
			}
			waited += wait;
			await sleep(wait, opts?.signal);
		}
	}
}

/** How long the storage probe may take before the caller falls back. A
 *  preflight plus one refused PUT is two round trips; a stalled connection
 *  would otherwise hold the caller until the browser gives up (minutes). */
export const STORAGE_PROBE_TIMEOUT_MS = 3000;

/** Whether this page can send part PUTs to the store. `probeUrl` is the
 *  presigned bucket root (`https://host/bucket/`): presigned URLs are path
 *  style, and the store applies the bucket's CORS rules only to requests
 *  under the bucket's path, so a probe of the bare endpoint origin always
 *  fails its preflight. The probe has a part PUT's shape (method, checksum
 *  header, no credentials), so the browser runs the same CORS preflight and
 *  CSP `connect-src` check. It is unsigned and aimed at the bucket itself
 *  (a CreateBucket, which an anonymous caller can never perform), so the
 *  store refuses it (403) and writes nothing; any answer at all means the
 *  transport works. No answer within STORAGE_PROBE_TIMEOUT_MS counts as a
 *  failure. For a caller that must not spend what it cannot get back (the
 *  MCP Apps widget's single-use link). `""`, a store without presigned
 *  URLs: nothing to check. */
export async function canReachStorage(probeUrl: string): Promise<boolean> {
	if (!probeUrl) {
		return true;
	}
	const ctl = new AbortController();
	const timer = setTimeout(() => ctl.abort(), STORAGE_PROBE_TIMEOUT_MS);
	try {
		await storage("PUT", probeUrl, { [CHECKSUM_HEADER]: EMPTY_SHA256 }, undefined, ctl.signal);
		return true;
	} catch {
		return false;
	} finally {
		clearTimeout(timer);
	}
}
