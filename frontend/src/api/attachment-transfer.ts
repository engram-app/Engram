// Attachment bytes in and out of the web app. Direct to storage when the
// server advertises `direct_attachments` (spec
// docs/superpowers/specs/2026-12-09-direct-s3-attachments.md, sections 5, 6
// and 8): the browser seals content format v2 itself (engram_core wasm +
// WebCrypto), PUTs the parts to presigned UploadPart URLs and downloads
// through version-pinned presigned GETs, so attachment bytes stop passing
// through Phoenix. Everything else takes the server routes, as before.
//
// Presigned URLs, file keys and plaintext digests are bearer secrets: nothing
// here logs them, and a failed storage request never carries its URL out.
import { fromB64, toB64 } from "@/lib/base64";
import { encodePathSegments } from "@/lib/path";
import {
	type Bytes,
	importFileKey,
	newFileKey,
	openEachSegment,
	plaintextDigest,
	sealSegment,
	uuidBytes,
} from "../lib/attachment-segments";
import { type SegmentCore, type SegmentLayout, segmentCore } from "../lib/engram-core";
import { rlog } from "../observability/remote-log";
import { sleep } from "./backoff";
import { uploadInParts } from "./chunked-upload";
import { ApiError, api, LimitExceededError, limitExceeded } from "./client";
import type { AttachmentSummary } from "./queries";
import { attachmentPartSize, directAttachmentsEnabled } from "./server-features";

/** Tries of a direct complete that failed in transport, or whose session
 *  storage already assembled while a key rotation runs. */
const COMPLETE_ATTEMPTS = 3;
const COMPLETE_RETRY_MAX_MS = 30_000;

type Item = Record<string, unknown>;

const isItem = (v: unknown): v is Item => typeof v === "object" && v !== null;
const str = (v: unknown, fallback = ""): string => (typeof v === "string" ? v : fallback);
const isAbort = (e: unknown) => e instanceof Error && e.name === "AbortError";
const readOnly = (error: unknown) => error === "read_only_vault" || error === "read_only_grant";

/** The first item of a batch reply's list field (`uploads`, `targets`). */
function firstItem(reply: unknown, field: string): Item {
	const list = isItem(reply) ? reply[field] : undefined;
	const first: unknown = Array.isArray(list) ? list[0] : undefined;
	return isItem(first) ? first : {};
}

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

const numbers = (v: unknown): number[] =>
	Array.isArray(v) ? v.filter((n): n is number => typeof n === "number") : [];

// ── Errors ───────────────────────────────────────────────────────────

/** A per-file refusal inside a batch reply, as the error the same refusal of
 *  a single-file call throws. */
function itemError(item: Item): Error {
	const status = typeof item.status === "number" ? item.status : 500;
	if (status === 402) {
		return limitExceeded({
			reason: str(item.reason, "unknown"),
			limit_key: typeof item.limit_key === "string" ? item.limit_key : null,
			limit: typeof item.limit === "number" || typeof item.limit === "boolean" ? item.limit : null,
			current: typeof item.current === "number" ? item.current : null,
			upgrade_url: typeof item.upgrade_url === "string" ? item.upgrade_url : null,
		});
	}
	const retry = typeof item.retry_after === "number" ? item.retry_after : undefined;
	return new ApiError(status, str(item.code, str(item.error, `status ${status}`)), retry);
}

/** A direct route's whole-response failure the server route can still serve:
 *  transport, a 403 other than a read-only refusal (a credential the direct
 *  routes do not take), the rotation drain's 503, any other 5xx, or a backend
 *  without the route. Plan, quota, 409, 422 and 429 answers are the server
 *  route's answers too, so they are thrown as they are, as is an abort. */
function fallbackWorthy(e: unknown): boolean {
	if (isAbort(e) || e instanceof LimitExceededError || e instanceof DirectFallback) {
		return false;
	}
	if (!(e instanceof ApiError)) {
		return true;
	}
	if (e.status === 403) {
		return !readOnly(e.message);
	}
	return e.status === 404 || e.status === 405 || e.status >= 500;
}

/** A per-file direct answer that sends this file through the server route. */
function itemFallback(item: Item): string | null {
	if (item.via === "server") {
		return str(item.error, "via_server");
	}
	if (item.status === 403 && !readOnly(item.error)) {
		return "forbidden";
	}
	if (item.status === 503 && item.assembled !== true) {
		return str(item.reason, "unavailable");
	}
	if (item.status === 409 && item.error === "direct_refused_unverified") {
		return "unverified";
	}
	return null;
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

/** A direct route call; a fallback-worthy failure becomes DirectFallback
 *  (the caller aborts any session it holds). */
async function directPost(route: string, body: unknown, signal?: AbortSignal): Promise<unknown> {
	try {
		return await api.post<unknown>(route, body, { signal });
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

// ── Direct upload ────────────────────────────────────────────────────

interface SealedPart {
	n: number;
	sealed: Bytes;
	sha256: string;
}

/** The file's parts sealed on demand under one key and upload id, each read
 *  from the file as it is sealed, so memory holds at most one batch. A part is
 *  kept only until its PUT lands (a re-seal draws a new nonce, so it would not
 *  match the checksum already signed into its URL). */
class Sealer {
	constructor(
		private readonly core: SegmentCore,
		private readonly key: CryptoKey,
		private readonly uploadId: Bytes,
		readonly layout: SegmentLayout,
		private readonly file: Blob,
		private readonly batchBytes: number,
	) {}

	async seal(n: number): Promise<SealedPart> {
		const i = n - 1;
		const at = i * this.layout.partSize;
		const plain = new Uint8Array(
			await this.file.slice(at, at + this.layout.plainLen(i)).arrayBuffer(),
		);
		const sealed = await sealSegment(
			this.core,
			this.key,
			this.uploadId,
			i,
			this.layout.count,
			plain,
		);
		const sha = new Uint8Array(await crypto.subtle.digest("SHA-256", sealed));
		return { n, sealed, sha256: toB64(sha) };
	}

	/** Parts `from..` until the next would pass the batch bound (at least one). */
	batch(from: number): Promise<SealedPart[]> {
		return this.sealWhile((k) => (from + k <= this.layout.count ? from + k : undefined));
	}

	/** `batch` over a list of part numbers, from `ns[at]`. */
	batchOf(ns: readonly number[], at: number): Promise<SealedPart[]> {
		return this.sealWhile((k) => ns[at + k]);
	}

	/** What one part-urls call may presign: parts `next(0)`, `next(1)`, ..
	 *  until none is left or the next would pass the batch bound. */
	private async sealWhile(next: (k: number) => number | undefined): Promise<SealedPart[]> {
		const out: SealedPart[] = [];
		let bytes = 0;
		for (let n = next(0); n !== undefined; n = next(out.length)) {
			const len = this.layout.sealedLen(n - 1);
			if (out.length > 0 && bytes + len > this.batchBytes) {
				break;
			}
			out.push(await this.seal(n));
			bytes += len;
		}
		return out;
	}
}

async function partUrls(
	uploadId: string,
	parts: SealedPart[],
	signal?: AbortSignal,
): Promise<unknown> {
	const resp = await directPost(
		`/attachment-uploads/${uploadId}/part-urls`,
		{ parts: parts.map((p) => ({ n: p.n, sha256: p.sha256 })) },
		signal,
	);
	return isItem(resp) ? resp.urls : undefined;
}

async function putPart(url: string, part: SealedPart, signal?: AbortSignal): Promise<boolean> {
	// The URL signs this exact length and checksum. A Uint8Array body sends
	// no Content-Type, so the CORS preflight asks for the checksum header only.
	let res: Response;
	try {
		res = await storage("PUT", url, { "x-amz-checksum-sha256": part.sha256 }, part.sealed, signal);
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
	if (!res.ok) {
		rlog().warn("attachments", `Direct part PUT refused | status=${res.status} part=${part.n}`);
	}
	return res.ok;
}

/** PUTs each part to its URL. A refused or dropped PUT (an expired or
 *  rotated URL, a lost connection) re-asks part-urls for that part once; a
 *  second failure gives up. */
async function putParts(
	uploadId: string,
	parts: SealedPart[],
	urls: unknown,
	signal?: AbortSignal,
): Promise<void> {
	const byN = new Map<number, string>();
	for (const u of Array.isArray(urls) ? urls : []) {
		if (isItem(u) && typeof u.n === "number" && typeof u.url === "string") {
			byN.set(u.n, u.url);
		}
	}
	for (const part of parts) {
		const url = byN.get(part.n);
		if (!url) {
			throw new DirectFallback("missing_part_url");
		}
		let ok = await putPart(url, part, signal);
		if (!ok) {
			const fresh = await partUrls(uploadId, [part], signal);
			const again: unknown = Array.isArray(fresh) && isItem(fresh[0]) ? fresh[0].url : undefined;
			ok = typeof again === "string" && (await putPart(again, part, signal));
		}
		if (!ok) {
			throw new DirectFallback("part_put");
		}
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
	signal?: AbortSignal,
): Promise<void> {
	for (let at = 0; at < missing.length; ) {
		const parts = await sealer.batchOf(missing, at);
		await putParts(uploadId, parts, await partUrls(uploadId, parts, signal), signal);
		at += parts.length;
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
	// An earlier attempt's answer was lost in transport, so that attempt may
	// have committed.
	let lost = false;
	for (let attempt = 1; ; attempt++) {
		let resp: unknown;
		try {
			resp = await api.post<unknown>(
				"/attachment-uploads/complete",
				{ uploads: [{ upload_id: uploadId, plaintext_digest: digest }] },
				{ signal },
			);
		} catch (e) {
			// Transport: the complete may have committed, so retry it (it is
			// idempotent) before giving the file to the server route.
			const answered = e instanceof ApiError || e instanceof LimitExceededError || isAbort(e);
			if (!answered && attempt < COMPLETE_ATTEMPTS) {
				lost = true;
				await sleep(retryMs * attempt, signal);
				continue;
			}
			throw e;
		}
		const item = firstItem(resp, "uploads");
		if (item.status === 200) {
			return { attachment: attachmentOf(item) };
		}
		// Only the attempt right after a lost answer may find it committed: any
		// other answer (missing parts, a rotation 503) proves the session was
		// still open, so the lost attempt did not commit.
		const mayHaveCommitted = lost;
		lost = false;
		// A retry after a lost answer: the session completed and its row was
		// replaced since. Done; never write the file over that newer write.
		// Without a lost answer (a missing-parts or rotation retry) nothing
		// committed: a 404 is a dropped session, and the file still needs a
		// home, so it falls back like `upload_gone`.
		if (item.status === 404 && mayHaveCommitted && item.error !== "upload_gone") {
			return { attachment: null };
		}
		const via = itemFallback(item);
		if (via) {
			throw new DirectFallback(via);
		}
		// Storage already assembled it while a key rotation runs: never fall
		// back (its bytes are in storage), retry the commit.
		if (item.status === 503 && item.assembled === true && attempt < COMPLETE_ATTEMPTS) {
			const wait = typeof item.retry_after === "number" ? item.retry_after * 1000 : 5000;
			opts.onRetry?.(itemError(item));
			await sleep(Math.min(wait, COMPLETE_RETRY_MAX_MS), signal);
			continue;
		}
		// Parts storage does not hold: re-seal them (new nonces, so new
		// checksums), presign, PUT, complete again. Once.
		if (item.status === 409 && item.error === "missing_parts" && !resealed) {
			resealed = true;
			await resealMissing(uploadId, numbers(item.missing), sealer, signal);
			continue;
		}
		throw itemError(item);
	}
}

/** Abort before fallback (spec section 5): frees the session's declared
 *  bytes before the server route's start counts them. Best effort: the 24 h
 *  sweep reclaims a session this cannot reach. */
async function abortSession(uploadId: string): Promise<void> {
	try {
		await api.del(`/attachment-uploads/${uploadId}`);
	} catch (e) {
		const status = e instanceof ApiError ? e.status : "none";
		rlog().info("attachments", `Upload abort failed, left to the sweep | status=${status}`);
	}
}

/** Raw bytes, not base64 JSON. Parts when the server offers them and the file
 *  is bigger than one part (so a file over the single-request ceiling always
 *  has a route); otherwise one request up to its size limit. */
function serverUpload(file: File, path: string, opts: UploadOpts): Promise<UploadResult> {
	const { signal, onProgress, onRetry } = opts;
	const partSize = attachmentPartSize();
	if (partSize !== null && file.size > partSize) {
		return uploadInParts(file, path, { signal, onProgress, onRetry });
	}
	return api.postRaw<{ attachment: AttachmentSummary }>(
		"/attachments",
		file,
		{
			path,
			mtime: Math.floor(file.lastModified / 1000),
			mime_type: file.type || undefined,
		},
		{ signal },
	);
}

// ── Direct download ──────────────────────────────────────────────────

/** download-targets for one path: the servable target, or the per-item
 *  refusal thrown as the error `?raw=1` gives. */
async function downloadTarget(path: string, signal?: AbortSignal): Promise<Item> {
	const resp = await directPost("/attachments/download-targets", { paths: [path] }, signal);
	const item = firstItem(resp, "targets");
	if (item.via === "server") {
		throw new DirectFallback("via_server");
	}
	if (item.status !== 200) {
		// 502 (storage) is the server route's to retry; the rest are its own
		// contract (410 blob_missing, 503 verify_pending, 404).
		if (item.status === 502) {
			throw new DirectFallback("targets_storage");
		}
		throw itemError(item);
	}
	if (typeof item.url !== "string" || typeof item.file_key !== "string") {
		throw new DirectFallback("bad_target");
	}
	return item;
}

/** The file changed while it downloaded: restart from this target. */
class TargetChanged extends Error {
	constructor(readonly target: Item) {
		super("attachment changed during download");
		this.name = "TargetChanged";
	}
}

/** One pass over a pinned target: ranged GETs of whole sealed segments, each
 *  opened as it lands. An expired or refused link (403) is re-asked: the same
 *  version continues, a changed one throws TargetChanged. */
async function downloadPinned(
	core: SegmentCore,
	path: string,
	pinned: Item,
	opts: DownloadOpts,
): Promise<Blob> {
	const { signal, onProgress, maxBytes } = opts;
	const layout = core.layout(Number(pinned.size_bytes), Number(pinned.segment_size));
	if (!layout || layout.count !== pinned.segment_count) {
		throw new DirectFallback("bad_layout");
	}
	let url = str(pinned.url);
	const fetchSegment = async (i: number): Promise<Bytes> => {
		const at = layout.sealedOffset(i);
		const range = { Range: `bytes=${at}-${at + layout.sealedLen(i) - 1}` };
		let res = await storage("GET", url, range, undefined, signal);
		if (res.status === 403) {
			const fresh = await downloadTarget(path, signal);
			if (
				fresh.storage_version_id !== pinned.storage_version_id ||
				fresh.upload_id !== pinned.upload_id
			) {
				throw new TargetChanged(fresh);
			}
			url = str(fresh.url);
			res = await storage("GET", url, range, undefined, signal);
		}
		if (res.status !== 206 && res.status !== 200) {
			throw new DirectFallback(`storage GET status=${res.status}`);
		}
		return new Uint8Array(await res.arrayBuffer());
	};
	const key = await importFileKey(fromB64(str(pinned.file_key)));
	const upTo = maxBytes === undefined ? layout.count : Math.ceil(maxBytes / layout.partSize) || 1;
	const want = maxBytes === undefined ? layout.size : Math.min(maxBytes, layout.size);
	const type = str(pinned.mime_type);
	// Grown a segment at a time: the browser holds (and may page out) the
	// Blob, so a large file is never one contiguous copy in the JS heap.
	let blob = new Blob([], { type });
	await openEachSegment(
		core,
		key,
		uuidBytes(str(pinned.upload_id)),
		layout,
		fetchSegment,
		(plain, soFar) => {
			const keep = plain.length - Math.max(0, soFar - want);
			blob = new Blob([blob, keep < plain.length ? plain.subarray(0, keep) : plain], { type });
			onProgress?.(soFar);
		},
		upTo,
	);
	return blob;
}

// ── Public API ───────────────────────────────────────────────────────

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

/** Sealed part bytes one start or part-urls call may presign (the server's
 *  bound, spec section 5): also the most sealed bytes held at once. */
export const DIRECT_BATCH_BYTES = 64 * 1024 * 1024;

export interface UploadOpts {
	signal?: AbortSignal;
	onProgress?: (done: number, total: number) => void;
	onRetry?: (err: unknown) => void;
	/** Test seam: sealed bytes per start or part-urls call. */
	batchBytes?: number;
	/** Test seam: the first complete retry's wait. */
	retryMs?: number;
	/** Test seam: a part size other than the part-size rule's (8 MiB), so a
	 *  multi-part upload fits a unit test's memory. */
	partSize?: number;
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

/** Seal, PUT and complete one file straight to storage. Throws DirectFallback
 *  for the spec's fallback triggers, after aborting any session it opened;
 *  any other error is the upload's own (and its session is aborted too). */
export async function directUpload(
	file: File,
	path: string,
	opts: UploadOpts = {},
): Promise<UploadResult> {
	const { signal, onProgress } = opts;
	const batchBytes = opts.batchBytes ?? DIRECT_BATCH_BYTES;
	const core = await directCore();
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
	const first = await sealer.batch(1);

	let start: unknown;
	try {
		start = await directPost(
			"/attachment-uploads/direct",
			{
				uploads: [
					{
						client_upload_id: uploadId,
						path,
						size_bytes: file.size,
						mime_type: file.type || undefined,
						mtime: Math.floor(file.lastModified / 1000),
						file_key: toB64(raw),
						part_sha256: first.map((p) => p.sha256),
					},
				],
			},
			signal,
		);
	} catch (e) {
		// A start lost in transport or failed with a 5xx may have opened the
		// session first (the id is ours, so it can be named): abort it before
		// the fallback, or its declared bytes count against the quota twice.
		if (e instanceof DirectFallback) {
			await abortSession(uploadId);
		}
		throw e;
	}
	const item = firstItem(start, "uploads");
	const via = itemFallback(item);
	if (via) {
		throw new DirectFallback(via);
	}
	if (item.completed === true) {
		return { attachment: attachmentOf(item) };
	}
	if (item.assembled !== true && item.status !== 201) {
		throw itemError(item);
	}
	try {
		if (item.assembled !== true) {
			// Start presigned the first batch; part-urls presigns the rest, one
			// batch at a time, so at most one batch is held sealed.
			let done = 0;
			const put = async (parts: SealedPart[], urls: unknown) => {
				await putParts(uploadId, parts, urls, signal);
				for (const p of parts) {
					done += layout.plainLen(p.n - 1);
				}
				onProgress?.(done, file.size);
			};
			await put(first, item.urls);
			for (let next = first.length + 1; next <= layout.count; ) {
				const batch = await sealer.batch(next);
				await put(batch, await partUrls(uploadId, batch, signal));
				next += batch.length;
			}
		}
		return await complete(uploadId, digest, sealer, opts);
	} catch (e) {
		// Every answer that ends this upload aborts its session: an open
		// session's declared bytes count against the quota for 24 h, so the
		// fallback (or a retry of the same file) would see them twice. A
		// no-op on a session that did complete.
		await abortSession(uploadId);
		if (e instanceof DirectFallback || !fallbackWorthy(e)) {
			throw e;
		}
		throw new DirectFallback("transfer", { cause: e });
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
	opts: UploadOpts = {},
): Promise<UploadResult> {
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

/** One attachment's bytes: direct from storage when the server offers it,
 *  else (or when direct cannot serve it) `GET ?raw=1`. A 404, 410 or 503 is
 *  thrown as the same ApiError either way. */
export async function fetchAttachmentBlob(path: string, opts?: DownloadOpts): Promise<Blob> {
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
