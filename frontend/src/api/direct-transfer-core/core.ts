// direct-transfer-core 32fae7b9
// The direct-to-storage attachment protocol's decision rules, shared by the web
// app and the Obsidian plugin: which answer falls back to the server route, which
// is a refusal, which is done, when to retry, and the batch bound (spec
// docs/superpowers/specs/2026-12-09-direct-s3-attachments.md, sections 5, 6, 8;
// format v3's plan, start bounds and reads: 2026-12-16-attachments-v3-compression.md,
// sections 5 and 8).
// Canonical copy: engram-app/Engram frontend/src/api/direct-transfer-core/. The
// plugin vendors it byte for byte; see README.md here before editing any copy.
// Constraints: pure functions over plain data. No imports, no I/O, no Node or DOM,
// no lookbehind. Each client keeps its own requests and error types.

// ── Private helpers ──────────────────────────────────────────────────

/** The wait before retrying an assembled complete without a `retry_after`. */
const ASSEMBLED_RETRY_MS = 5000;

/** A read-only refusal: the server route would refuse it the same way. */
const readOnly = (error: unknown): boolean =>
	error === CODES.readOnlyVault || error === CODES.readOnlyGrant;

const numbers = (v: unknown): number[] =>
	Array.isArray(v) ? v.filter((n): n is number => typeof n === "number") : [];

const whole = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v);

// ── Server contract ──────────────────────────────────────────────────

/** Error codes the server sends (EngramWeb.AttachmentRefusal) that a rule reads. */
export const CODES = {
	readOnlyVault: "read_only_vault",
	readOnlyGrant: "read_only_grant",
	directRefusedUnverified: "direct_refused_unverified",
	missingParts: "missing_parts",
	uploadSuperseded: "upload_superseded",
	formatUnsupported: "format_unsupported",
} as const;

/** Attachment content formats this core reads (download-targets `formats`).
 *  Readers are forever: a client lists every format it opens. */
export const READ_FORMATS = [2, 3] as const;

/** The format a direct upload seals, from the socket's `attachment_formats`:
 *  3 only when the server lists it (an older server, or the write flag off,
 *  lists [2] or nothing). */
export function writeFormat(advertised: unknown): 2 | 3 {
	return Array.isArray(advertised) && advertised.includes(3) ? 3 : 2;
}

/** Plaintext bytes one v3 start call may carry (pass 1 per call stays
 *  bounded); a larger file starts alone. */
export const V3_START_PLAIN_BYTES = 256 * 1024 * 1024;

/** Files one start call may carry. */
export const START_FILES = 50;

/** Files of these plaintext sizes, as the v3 start calls they go in (indexes
 *  into `sizes`, in order): at most `START_FILES` per call and
 *  `V3_START_PLAIN_BYTES` of plaintext, a file over that alone. */
export function startBatches(sizes: readonly number[]): number[][] {
	const out: number[][] = [];
	let batch: number[] = [];
	let bytes = 0;
	for (const [i, size] of sizes.entries()) {
		if (batch.length > 0 && (batch.length >= START_FILES || bytes + size > V3_START_PLAIN_BYTES)) {
			out.push(batch);
			batch = [];
			bytes = 0;
		}
		batch.push(i);
		bytes += size;
	}
	if (batch.length > 0) {
		out.push(batch);
	}
	return out;
}

/** Sealed part bytes one start or part-urls call may presign (the server's
 *  bound, spec section 5): also the most sealed bytes a client holds at once. */
export const DIRECT_BATCH_BYTES = 64 * 1024 * 1024;

/** Tries of a complete (either route) that failed in transport, or of a direct
 *  one whose session storage already assembled while a key rotation runs. */
export const COMPLETE_ATTEMPTS = 3;

/** The first transport retry's wait; the n-th waits n times this. */
export const COMPLETE_BACKOFF_MS = 1000;

/** The longest wait before retrying an assembled complete, whatever the
 *  server's `retry_after` says. */
export const COMPLETE_RETRY_MAX_MS = 30_000;

// ── Reply shapes ─────────────────────────────────────────────────────

/** One file's answer inside a batch reply (`uploads`, `targets`). */
export type Item = Record<string, unknown>;

export const isItem = (v: unknown): v is Item => typeof v === "object" && v !== null;

/** A reply field that should be text, or `fallback`. */
export const str = (v: unknown, fallback = ""): string => (typeof v === "string" ? v : fallback);

/** The first item of a batch reply's list field, or `{}`. */
export function firstItem(reply: unknown, field: "uploads" | "targets"): Item {
	const list = isItem(reply) ? reply[field] : undefined;
	const first: unknown = Array.isArray(list) ? list[0] : undefined;
	return isItem(first) ? first : {};
}

/** part-urls' (and start's) `urls` as part number to URL. */
export function urlsByPart(urls: unknown): Map<number, string> {
	const byN = new Map<number, string>();
	for (const u of Array.isArray(urls) ? urls : []) {
		if (isItem(u) && typeof u.n === "number" && typeof u.url === "string") {
			byN.set(u.n, u.url);
		}
	}
	return byN;
}

// ── Whole-response failures ──────────────────────────────────────────

/** A failed request as the rules see it: `status` undefined for transport,
 *  `error` the body's `error` code. A client maps its own error type to this
 *  after taking out an abort, a plan refusal and its own fallback error, none
 *  of which ever fall back. */
export interface Failure {
	status?: number;
	error?: unknown;
}

/** A direct route's whole-response failure the server route can still serve:
 *  transport, a 403 other than a read-only refusal (a credential the direct
 *  routes do not take), the rotation drain's 503, any other 5xx, or a backend
 *  without the route. Plan, quota, 409, 422 and 429 answers are the server
 *  route's answers too, so the client throws them as they are. */
export function fallbackWorthy(f: Failure): boolean {
	if (f.status === undefined) {
		return true;
	}
	if (f.status === 403) {
		return !readOnly(f.error);
	}
	return f.status === 404 || f.status === 405 || f.status >= 500;
}

/** A start that failed this way may have opened its session before the answer
 *  was lost (transport, 5xx): abort it before the fallback, or its declared
 *  bytes count against the quota twice. Any other refusal opened nothing. */
export function startMayHaveOpened(f: Failure): boolean {
	return f.status === undefined || f.status >= 500;
}

/** The server's proof that a complete committed and a later write has replaced
 *  or deleted its row since: done, never write the file over the newer one.
 *  Per file on the direct route, the whole answer on the server parts route.
 *  Any other 404 stored nothing (`not_found`: no session, e.g. one a terminal
 *  refusal dropped while its answer was lost; `upload_gone`). */
export function superseded(f: { status?: unknown; error?: unknown }): boolean {
	return f.status === 404 && f.error === CODES.uploadSuperseded;
}

/** The wait before retrying a complete lost in transport, or null once the
 *  tries are used up. The complete may have committed or still be running, and
 *  both routes' completes are idempotent (a replay answers with the committed
 *  row), so a retry costs one request where an abort would roll a running
 *  commit back and send the whole file again. */
export function completeTransportRetryMs(
	attempt: number,
	backoffMs = COMPLETE_BACKOFF_MS,
): number | null {
	return attempt < COMPLETE_ATTEMPTS ? backoffMs * attempt : null;
}

// ── Per-file answers ─────────────────────────────────────────────────

/** A per-file direct answer that sends this file through the server route, as
 *  the reason to log, or null. `via: "server"` is the server's instruction; a
 *  409 `direct_refused_unverified` is too (its terminal refusal dropped the
 *  session, so only the server route can still store the file). */
export function itemFallback(item: Item): string | null {
	if (item.via === "server") {
		return str(item.error, "via_server");
	}
	if (item.status === 403 && !readOnly(item.error)) {
		return "forbidden";
	}
	if (item.status === 503 && item.assembled !== true) {
		return str(item.reason, "unavailable");
	}
	if (item.status === 409 && item.error === CODES.directRefusedUnverified) {
		return "unverified";
	}
	return null;
}

/** A 402 body (EngramWeb.LimitResponse), each field type-checked. */
export interface Limit {
	reason: string;
	limit_key: string | null;
	limit: number | boolean | null;
	current: number | null;
	upgrade_url: string | null;
}

/** A per-file refusal, as the parts of the error the same refusal of a
 *  single-file call carries: `limit` set only for a 402 (the plan refusal). */
export interface Refusal {
	status: number;
	code: string;
	retryAfterS?: number;
	limit?: Limit;
}

export function itemRefusal(item: Item): Refusal {
	const status = typeof item.status === "number" ? item.status : 500;
	const code = str(item.code, str(item.error, `status ${status}`));
	const retryAfterS = typeof item.retry_after === "number" ? item.retry_after : undefined;
	if (status !== 402) {
		return retryAfterS === undefined ? { status, code } : { status, code, retryAfterS };
	}
	const { limit } = item;
	return {
		status,
		code,
		limit: {
			reason: str(item.reason, "unknown"),
			limit_key: typeof item.limit_key === "string" ? item.limit_key : null,
			limit: typeof limit === "number" || typeof limit === "boolean" ? limit : null,
			current: typeof item.current === "number" ? item.current : null,
			upgrade_url: typeof item.upgrade_url === "string" ? item.upgrade_url : null,
		},
	};
}

// ── Upload ───────────────────────────────────────────────────────────

/** What to do with a direct start's answer for the file: fall back, done
 *  already (a replay of a committed session), complete (storage assembled
 *  it), PUT the presigned parts (v3: the plan's parts), seal it again as
 *  format v2 (a v3 start the server no longer takes: flag off since the
 *  advert, budget or backpressure; no session opened), or throw its
 *  refusal. */
export type StartVerdict =
	| { kind: "fallback"; reason: string }
	| { kind: "completed" }
	| { kind: "assembled" }
	| { kind: "put" }
	| { kind: "v2" }
	| { kind: "refused" };

export function startVerdict(item: Item): StartVerdict {
	const reason = itemFallback(item);
	if (reason) {
		return { kind: "fallback", reason };
	}
	if (item.status === 409 && item.error === CODES.formatUnsupported) {
		return { kind: "v2" };
	}
	if (item.completed === true) {
		return { kind: "completed" };
	}
	if (item.assembled === true) {
		return { kind: "assembled" };
	}
	return item.status === 201 ? { kind: "put" } : { kind: "refused" };
}

/** One part of a v3 upload as the server planned it: sealed segments
 *  `first..last` (0-based, inclusive), `len` sealed bytes in all. */
export interface PlannedPart {
	n: number;
	first: number;
	last: number;
	len: number;
}

/** A v3 start's plan (`parts: [{n, first_seg, last_seg, len}]`) for a file of
 *  `count` segments, or null when it is not one the client can follow: parts
 *  numbered 1.. in order, covering every segment once, in order, each with a
 *  positive length. The client never makes a plan; it follows this one. */
export function planOf(item: Item, count: number): PlannedPart[] | null {
	const parts = Array.isArray(item.parts) ? item.parts : [];
	const out: PlannedPart[] = [];
	let next = 0;
	for (const p of parts) {
		if (!isItem(p)) {
			return null;
		}
		const { n, first_seg: first, last_seg: last, len } = p;
		if (!(whole(n) && whole(first) && whole(last) && whole(len))) {
			return null;
		}
		if (n !== out.length + 1 || first !== next || last < first || len <= 0) {
			return null;
		}
		out.push({ n, first, last, len });
		next = last + 1;
	}
	return out.length > 0 && next === count ? out : null;
}

/** Storage took the part (an expired or rotated URL refuses it). */
export const partPutOk = (status: number): boolean => status >= 200 && status < 300;

/** The part numbers one start or part-urls call may presign: `next(0)`,
 *  `next(1)`, .. until none is left or the next would pass `batchBytes`
 *  (always at least one). `sealedLen(n)` is part n's sealed size. */
export function nextBatch(
	next: (k: number) => number | undefined,
	sealedLen: (n: number) => number,
	batchBytes = DIRECT_BATCH_BYTES,
): number[] {
	const out: number[] = [];
	let bytes = 0;
	for (let n = next(0); n !== undefined; n = next(out.length)) {
		const len = sealedLen(n);
		if (out.length > 0 && bytes + len > batchBytes) {
			break;
		}
		out.push(n);
		bytes += len;
	}
	return out;
}

/** Parts `from..count` as `nextBatch`'s `next`. */
export const partsFrom =
	(from: number, count: number) =>
	(k: number): number | undefined =>
		from + k <= count ? from + k : undefined;

/** What to do with a direct complete's answer for the file, on try `attempt`
 *  (from 1), `resealed` once missing parts were sent again:
 *  - done: 200, its row committed;
 *  - superseded: committed, then replaced by a later write (done, no row);
 *  - fallback: any other 404 (nothing stored) or a server-route instruction;
 *  - retry: storage assembled it while a key rotation runs, so never fall back
 *    (its bytes are in storage), retry the commit after `waitMs`;
 *  - reseal: parts storage does not hold, re-seal (new nonces, so new
 *    checksums), presign, PUT batch by batch, complete again; once;
 *  - refused: throw its refusal. */
export type CompleteVerdict =
	| { kind: "done" }
	| { kind: "superseded" }
	| { kind: "fallback"; reason: string }
	| { kind: "retry"; waitMs: number }
	| { kind: "reseal"; missing: number[] }
	| { kind: "refused" };

export function completeVerdict(item: Item, attempt: number, resealed: boolean): CompleteVerdict {
	if (item.status === 200) {
		return { kind: "done" };
	}
	if (superseded(item)) {
		return { kind: "superseded" };
	}
	if (item.status === 404) {
		return { kind: "fallback", reason: str(item.error, "not_found") };
	}
	const reason = itemFallback(item);
	if (reason) {
		return { kind: "fallback", reason };
	}
	if (item.status === 503 && item.assembled === true && attempt < COMPLETE_ATTEMPTS) {
		const wait =
			typeof item.retry_after === "number" ? item.retry_after * 1000 : ASSEMBLED_RETRY_MS;
		return { kind: "retry", waitMs: Math.min(wait, COMPLETE_RETRY_MAX_MS) };
	}
	if (item.status === 409 && item.error === CODES.missingParts && !resealed) {
		return { kind: "reseal", missing: numbers(item.missing) };
	}
	return { kind: "refused" };
}

// ── Download ─────────────────────────────────────────────────────────

/** What to do with download-targets' answer for the file: open it, fall back
 *  (the server says so, storage failed: 502 is the server route's to retry,
 *  or a format this core does not read), ask again (past the response's
 *  segment index cap), or throw its refusal as `GET ?raw=1` would (410
 *  blob_missing, 503 verify_pending including `reason: read_busy`, 404). */
export type TargetVerdict =
	| { kind: "ok" }
	| { kind: "fallback"; reason: string }
	| { kind: "retry" }
	| { kind: "refused" };

/** A target's format: 2 when it names none (every target before v3), 3 when
 *  it says so, null for anything else. */
export function targetFormat(item: Item): 2 | 3 | null {
	if (item.format === undefined || item.format === 2) {
		return 2;
	}
	return item.format === 3 ? 3 : null;
}

/** The wait before asking download-targets again for an item past the
 *  response's segment index cap (`{retry: true}`), and how often. */
export const TARGET_RETRY_MS = 250;
export const TARGET_ATTEMPTS = 3;

export function targetVerdict(item: Item): TargetVerdict {
	if (item.via === "server") {
		return { kind: "fallback", reason: "via_server" };
	}
	if (item.retry === true) {
		return { kind: "retry" };
	}
	if (item.status === 502) {
		return { kind: "fallback", reason: "targets_storage" };
	}
	if (item.status !== 200) {
		return { kind: "refused" };
	}
	if (typeof item.url !== "string" || typeof item.file_key !== "string") {
		return { kind: "fallback", reason: "bad_target" };
	}
	const format = targetFormat(item);
	if (format === null) {
		return { kind: "fallback", reason: "unknown_format" };
	}
	if (format === 3 && typeof item.segment_index !== "string") {
		return { kind: "fallback", reason: "bad_target" };
	}
	return { kind: "ok" };
}

/** Sealed bytes one ranged GET of adjacent v3 segments may span. */
export const RUN_BYTES = 8 * 1024 * 1024;

/** One ranged GET: sealed segments `first..last`, bytes `start..end`
 *  (end exclusive). */
export interface SegmentRun {
	first: number;
	last: number;
	start: number;
	end: number;
}

/** Segments `from..to` (end exclusive) as ranged GETs: a run of adjacent
 *  segments grows while it stays within `cap` sealed bytes, and a single
 *  segment is always one GET. `offset(i)` and `sealedLen(i)` are the
 *  reader's (engram_core's) ranges; a cap of 0 is one GET per segment. */
export function segmentRuns(
	from: number,
	to: number,
	offset: (i: number) => number,
	sealedLen: (i: number) => number,
	cap: number,
): SegmentRun[] {
	const out: SegmentRun[] = [];
	let run: SegmentRun | undefined;
	for (let i = from; i < to; i++) {
		const start = offset(i);
		const end = start + sealedLen(i);
		if (run && run.end === start && end - run.start <= cap) {
			run.last = i;
			run.end = end;
		} else {
			run = { first: i, last: i, start, end };
			out.push(run);
		}
	}
	return out;
}

/** A re-asked target names another version than the pinned one: the file
 *  changed mid-download, so restart from segment 0 rather than splice. */
export const targetChanged = (pinned: Item, fresh: Item): boolean =>
	fresh.storage_version_id !== pinned.storage_version_id || fresh.upload_id !== pinned.upload_id;

/** A ranged segment GET that came back with its bytes. A 403 is an expired or
 *  refused link: re-ask the target once, then this decides. */
export const segmentGetOk = (status: number): boolean => status === 206 || status === 200;
