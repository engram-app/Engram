import { describe, expect, it } from "vitest";
import {
	COMPLETE_ATTEMPTS,
	COMPLETE_RETRY_MAX_MS,
	type CompleteVerdict,
	completeTransportRetryMs,
	completeVerdict,
	DIRECT_BATCH_BYTES,
	type Failure,
	fallbackWorthy,
	firstItem,
	type Item,
	itemFallback,
	itemRefusal,
	nextBatch,
	partPutOk,
	partsFrom,
	planOf,
	START_FILES,
	type StartVerdict,
	segmentGetOk,
	segmentRuns,
	startBatches,
	startMayHaveOpened,
	startVerdict,
	superseded,
	type TargetVerdict,
	targetChanged,
	targetFormat,
	targetVerdict,
	urlsByPart,
	V3_START_PLAIN_BYTES,
	writeFormat,
} from "./core";

// Bodies as EngramWeb.AttachmentRefusal sends them, `status` included.
const drain = {
	status: 503,
	error: "rotation_in_progress",
	reason: "drain",
	assembled: false,
	via: "server",
};
const unverified = { status: 409, error: "direct_refused_unverified", via: "server" };

describe("fallbackWorthy (a whole-response failure)", () => {
	it.each<[string, Failure, boolean]>([
		["transport", {}, true],
		["403 other credential", { status: 403, error: "forbidden" }, true],
		["403 read_only_vault", { status: 403, error: "read_only_vault" }, false],
		["403 read_only_grant", { status: 403, error: "read_only_grant" }, false],
		["404 no route", { status: 404, error: "not_found" }, true],
		["405", { status: 405 }, true],
		["500", { status: 500 }, true],
		["502", { status: 502 }, true],
		["503 drain", { status: 503, error: "rotation_in_progress" }, true],
		["402 plan", { status: 402, error: "limit_exceeded" }, false],
		["409", { status: 409, error: "missing_parts" }, false],
		["413", { status: 413, error: "batch_too_large" }, false],
		["422", { status: 422, error: "invalid_path" }, false],
		["429", { status: 429, error: "too_many_uploads" }, false],
	])("%s -> %s", (_name, f, want) => {
		expect(fallbackWorthy(f)).toBe(want);
	});
});

describe("startMayHaveOpened", () => {
	it.each<[string, Failure, boolean]>([
		["transport", {}, true],
		["500", { status: 500 }, true],
		["503", { status: 503 }, true],
		["403", { status: 403, error: "forbidden" }, false],
		["404", { status: 404 }, false],
		["405", { status: 405 }, false],
	])("%s -> %s", (_name, f, want) => {
		expect(startMayHaveOpened(f)).toBe(want);
	});
});

describe("superseded", () => {
	it.each<[string, { status?: unknown; error?: unknown }, boolean]>([
		["404 upload_superseded", { status: 404, error: "upload_superseded" }, true],
		["404 not_found", { status: 404, error: "not_found" }, false],
		["404 upload_gone", { status: 404, error: "upload_gone" }, false],
		["404 without a code", { status: 404 }, false],
		["another status with the code", { status: 409, error: "upload_superseded" }, false],
		["transport", {}, false],
	])("%s -> %s", (_name, f, want) => {
		expect(superseded(f)).toBe(want);
	});
});

describe("itemFallback (a per-file answer)", () => {
	it.each<[string, Item, string | null]>([
		[
			"via server, named",
			{ status: 409, error: "direct_disabled", via: "server" },
			"direct_disabled",
		],
		["via server, unnamed", { via: "server" }, "via_server"],
		["the drain's 503", drain, "rotation_in_progress"],
		["503 not assembled", { status: 503, assembled: false, reason: "drain" }, "drain"],
		["503 not assembled, no reason", { status: 503 }, "unavailable"],
		["503 assembled: never", { status: 503, assembled: true }, null],
		["403 other credential", { status: 403, error: "forbidden" }, "forbidden"],
		["403 read_only_vault", { status: 403, error: "read_only_vault" }, null],
		["403 read_only_grant", { status: 403, error: "read_only_grant" }, null],
		["409 unverified, as the server sends it", unverified, "direct_refused_unverified"],
		[
			"409 unverified without via",
			{ status: 409, error: "direct_refused_unverified" },
			"unverified",
		],
		["409 missing_parts", { status: 409, error: "missing_parts", missing: [2] }, null],
		["402", { status: 402, error: "limit_exceeded" }, null],
		["201", { status: 201 }, null],
	])("%s -> %s", (_name, item, want) => {
		expect(itemFallback(item)).toBe(want);
	});
});

describe("itemRefusal", () => {
	it("a 402 parses its limit body, type-checked", () => {
		expect(
			itemRefusal({
				status: 402,
				error: "limit_exceeded",
				reason: "attachments_quota_exceeded",
				tier: "free",
				limit_key: "attachment_bytes_cap",
				limit: 100,
				current: 90,
				upgrade_url: "https://x/upgrade",
			}),
		).toEqual({
			status: 402,
			code: "limit_exceeded",
			limit: {
				reason: "attachments_quota_exceeded",
				limit_key: "attachment_bytes_cap",
				limit: 100,
				current: 90,
				upgrade_url: "https://x/upgrade",
			},
		});
	});

	it("a 402 with wrong types or no fields keeps nulls and an unknown reason", () => {
		expect(
			itemRefusal({ status: 402, limit_key: 3, limit: "x", current: "y", upgrade_url: 1 }).limit,
		).toEqual({
			reason: "unknown",
			limit_key: null,
			limit: null,
			current: null,
			upgrade_url: null,
		});
		expect(itemRefusal({ status: 402, limit: false }).limit?.limit).toBe(false);
	});

	it.each<[string, Item, ReturnType<typeof itemRefusal>]>([
		[
			"code wins over error",
			{ status: 410, error: "attachment content missing", code: "blob_missing" },
			{ status: 410, code: "blob_missing" },
		],
		["error", { status: 409, error: "upload_too_old" }, { status: 409, code: "upload_too_old" }],
		[
			"retry_after",
			{ status: 503, code: "verify_pending", retry_after: 7 },
			{ status: 503, code: "verify_pending", retryAfterS: 7 },
		],
		["no status", {}, { status: 500, code: "status 500" }],
	])("%s", (_name, item, want) => {
		expect(itemRefusal(item)).toEqual(want);
	});
});

describe("startVerdict", () => {
	it.each<[string, Item, StartVerdict]>([
		["201: PUT the parts", { status: 201, urls: [] }, { kind: "put" }],
		["completed replay", { status: 200, completed: true }, { kind: "completed" }],
		["assembled replay", { status: 200, assembled: true }, { kind: "assembled" }],
		["drain", drain, { kind: "fallback", reason: "rotation_in_progress" }],
		["unverified", unverified, { kind: "fallback", reason: "direct_refused_unverified" }],
		["402", { status: 402, reason: "file_too_large" }, { kind: "refused" }],
		["422", { status: 422, error: "invalid_path" }, { kind: "refused" }],
		["empty reply", {}, { kind: "refused" }],
		[
			"409 format_unsupported: seal it as v2",
			{ status: 409, error: "format_unsupported", formats: [2] },
			{ kind: "v2" },
		],
		["v3 plan: PUT the parts", { status: 201, format: 3, parts: [] }, { kind: "put" }],
	])("%s", (_name, item, want) => {
		expect(startVerdict(item)).toEqual(want);
	});
});

describe("completeVerdict", () => {
	it.each<[string, Item, number, boolean, CompleteVerdict]>([
		["200", { status: 200, attachment: {} }, 1, false, { kind: "done" }],
		[
			"404 upload_superseded",
			{ status: 404, error: "upload_superseded" },
			2,
			false,
			{ kind: "superseded" },
		],
		[
			"404 not_found falls back",
			{ status: 404, error: "not_found" },
			2,
			false,
			{ kind: "fallback", reason: "not_found" },
		],
		[
			"404 upload_gone falls back",
			{ status: 404, error: "upload_gone" },
			1,
			false,
			{ kind: "fallback", reason: "upload_gone" },
		],
		["404 bare falls back", { status: 404 }, 1, false, { kind: "fallback", reason: "not_found" }],
		[
			"503 not assembled falls back",
			{ status: 503, assembled: false },
			1,
			false,
			{ kind: "fallback", reason: "unavailable" },
		],
		[
			"unverified falls back",
			unverified,
			1,
			false,
			{ kind: "fallback", reason: "direct_refused_unverified" },
		],
		[
			"403 other credential falls back",
			{ status: 403, error: "forbidden" },
			1,
			false,
			{ kind: "fallback", reason: "forbidden" },
		],
		[
			"503 assembled retries after retry_after",
			{ status: 503, assembled: true, retry_after: 2 },
			1,
			false,
			{ kind: "retry", waitMs: 2000 },
		],
		[
			"503 assembled retries, default wait",
			{ status: 503, assembled: true },
			2,
			false,
			{ kind: "retry", waitMs: 5000 },
		],
		[
			"503 assembled wait is capped",
			{ status: 503, assembled: true, retry_after: 600 },
			1,
			false,
			{ kind: "retry", waitMs: COMPLETE_RETRY_MAX_MS },
		],
		[
			"503 assembled out of tries is refused",
			{ status: 503, assembled: true },
			COMPLETE_ATTEMPTS,
			false,
			{ kind: "refused" },
		],
		[
			"409 missing_parts reseals",
			{ status: 409, error: "missing_parts", missing: [2, "x", 5] },
			1,
			false,
			{ kind: "reseal", missing: [2, 5] },
		],
		[
			"409 missing_parts once only",
			{ status: 409, error: "missing_parts", missing: [2] },
			2,
			true,
			{ kind: "refused" },
		],
		[
			"409 missing_parts, no list",
			{ status: 409, error: "missing_parts" },
			1,
			false,
			{ kind: "reseal", missing: [] },
		],
		[
			"402 is refused",
			{ status: 402, reason: "attachments_quota_exceeded" },
			1,
			false,
			{ kind: "refused" },
		],
		[
			"403 read-only is refused",
			{ status: 403, error: "read_only_vault" },
			1,
			false,
			{ kind: "refused" },
		],
		["422 is refused", { status: 422, error: "bad_part_size" }, 1, false, { kind: "refused" }],
		[
			"409 missing_parts of a v3 plan reseals those parts",
			{ status: 409, error: "missing_parts", missing: [3, 7] },
			1,
			false,
			{ kind: "reseal", missing: [3, 7] },
		],
	])("%s", (_name, item, attempt, resealed, want) => {
		expect(completeVerdict(item, attempt, resealed)).toEqual(want);
	});
});

describe("completeTransportRetryMs", () => {
	it("waits 1 s, then 2 s, then gives up", () => {
		expect([1, 2, 3].map((a) => completeTransportRetryMs(a))).toEqual([1000, 2000, null]);
	});

	it("takes another first wait", () => {
		expect(completeTransportRetryMs(2, 5)).toBe(10);
	});
});

describe("targetVerdict", () => {
	const ok = { status: 200, url: "u", file_key: "k" };
	it.each<[string, Item, TargetVerdict]>([
		["servable", ok, { kind: "ok" }],
		["via server", { status: 200, via: "server" }, { kind: "fallback", reason: "via_server" }],
		["502 storage", { status: 502 }, { kind: "fallback", reason: "targets_storage" }],
		["410 blob_missing", { status: 410, code: "blob_missing" }, { kind: "refused" }],
		["503 verify_pending", { status: 503, code: "verify_pending" }, { kind: "refused" }],
		["404", { status: 404 }, { kind: "refused" }],
		["no url", { status: 200, file_key: "k" }, { kind: "fallback", reason: "bad_target" }],
		["no key", { status: 200, url: "u" }, { kind: "fallback", reason: "bad_target" }],
		["v3 with its index", { ...ok, format: 3, segment_index: "AAAA" }, { kind: "ok" }],
		["v3 without an index", { ...ok, format: 3 }, { kind: "fallback", reason: "bad_target" }],
		["an unknown format", { ...ok, format: 4 }, { kind: "fallback", reason: "unknown_format" }],
		["past the index cap: ask again", { retry: true }, { kind: "retry" }],
		[
			"503 verify_pending read_busy",
			{ status: 503, code: "verify_pending", reason: "read_busy" },
			{ kind: "refused" },
		],
	])("%s", (_name, item, want) => {
		expect(targetVerdict(item)).toEqual(want);
	});

	it("targetFormat: 2 without the field, 3 when named, null otherwise", () => {
		expect(targetFormat(ok)).toBe(2);
		expect(targetFormat({ ...ok, format: 2 })).toBe(2);
		expect(targetFormat({ ...ok, format: 3 })).toBe(3);
		expect(targetFormat({ ...ok, format: 4 })).toBeNull();
		expect(targetFormat({ ...ok, format: "3" })).toBeNull();
	});
});

describe("writeFormat (the socket's attachment_formats)", () => {
	it.each<[string, unknown, 2 | 3]>([
		["[2, 3]", [2, 3], 3],
		["[3, 2]", [3, 2], 3],
		["[2]", [2], 2],
		["absent (an older server)", undefined, 2],
		["not a list", "2,3", 2],
		["strings", ["3"], 2],
		["a future format only", [4], 2],
	])("%s -> %s", (_name, advert, want) => {
		expect(writeFormat(advert)).toBe(want);
	});
});

describe("planOf (the server's v3 part plan)", () => {
	const part = (n: number, first: number, last: number, len: number) => ({
		n,
		first_seg: first,
		last_seg: last,
		len,
	});

	it("takes a plan that covers every segment once, in order", () => {
		const item = { parts: [part(1, 0, 1, 900), part(2, 2, 2, 50)] };
		expect(planOf(item, 3)).toEqual([
			{ n: 1, first: 0, last: 1, len: 900 },
			{ n: 2, first: 2, last: 2, len: 50 },
		]);
	});

	it.each<[string, unknown[], number]>([
		["empty", [], 1],
		["a gap", [part(1, 0, 0, 10), part(2, 2, 2, 10)], 3],
		["an overlap", [part(1, 0, 1, 10), part(2, 1, 2, 10)], 3],
		["short of the count", [part(1, 0, 0, 10)], 2],
		["past the count", [part(1, 0, 2, 10)], 2],
		["parts out of order", [part(2, 0, 0, 10), part(1, 1, 1, 10)], 2],
		["first after last", [part(1, 1, 0, 10)], 2],
		["a zero length", [part(1, 0, 0, 0)], 1],
		["not a number", [{ n: 1, first_seg: 0, last_seg: "0", len: 10 }], 1],
		["a fraction", [part(1, 0, 0, 10.5)], 1],
	])("refuses %s", (_name, parts, count) => {
		expect(planOf({ parts }, count)).toBeNull();
	});

	it("refuses a reply without parts", () => {
		expect(planOf({}, 1)).toBeNull();
	});
});

describe("startBatches (v3 start bounds)", () => {
	const MiB = 1024 * 1024;

	it("caps a call at 256 MiB of plaintext; a larger file starts alone", () => {
		expect(V3_START_PLAIN_BYTES).toBe(256 * MiB);
		expect(startBatches([100 * MiB, 100 * MiB, 100 * MiB])).toEqual([[0, 1], [2]]);
		expect(startBatches([MiB, 300 * MiB, MiB])).toEqual([[0], [1], [2]]);
		expect(startBatches([256 * MiB, 0])).toEqual([[0, 1]]);
	});

	it("caps a call at 50 files", () => {
		expect(START_FILES).toBe(50);
		const batches = startBatches(Array.from({ length: 120 }, () => 1));
		expect(batches.map((b) => b.length)).toEqual([50, 50, 20]);
	});

	it("is empty for no files", () => {
		expect(startBatches([])).toEqual([]);
	});
});

describe("segmentRuns (ranged GETs by the segment index)", () => {
	const MiB = 1024 * 1024;
	/** Segments of these sealed lengths, back to back. */
	const ranges = (lens: number[]) => {
		const offsets = lens.map((_, i) => lens.slice(0, i).reduce((a, b) => a + b, 0));
		return { offset: (i: number) => offsets[i]!, sealedLen: (i: number) => lens[i]! };
	};

	it("joins adjacent segments while the run stays under the cap", () => {
		const r = ranges([3 * MiB, 3 * MiB, 3 * MiB, MiB]);
		expect(segmentRuns(0, 4, r.offset, r.sealedLen, 8 * MiB)).toEqual([
			{ first: 0, last: 1, start: 0, end: 6 * MiB },
			{ first: 2, last: 3, start: 6 * MiB, end: 10 * MiB },
		]);
	});

	it("a segment at or over the cap is always one GET of its own", () => {
		const r = ranges([MiB, 9 * MiB, MiB]);
		expect(segmentRuns(0, 3, r.offset, r.sealedLen, 8 * MiB)).toEqual([
			{ first: 0, last: 0, start: 0, end: MiB },
			{ first: 1, last: 1, start: MiB, end: 10 * MiB },
			{ first: 2, last: 2, start: 10 * MiB, end: 11 * MiB },
		]);
	});

	it("a cap of 0 is one GET per segment (format v2)", () => {
		const r = ranges([10, 10, 5]);
		expect(segmentRuns(0, 3, r.offset, r.sealedLen, 0).map((x) => [x.first, x.last])).toEqual([
			[0, 0],
			[1, 1],
			[2, 2],
		]);
	});

	it("covers only the segments asked for", () => {
		const r = ranges([10, 10, 10]);
		expect(segmentRuns(0, 1, r.offset, r.sealedLen, 100)).toEqual([
			{ first: 0, last: 0, start: 0, end: 10 },
		]);
	});
});

describe("download helpers", () => {
	it("targetChanged compares the version and the upload", () => {
		const pinned = { storage_version_id: "v1", upload_id: "u1" };
		expect(targetChanged(pinned, { storage_version_id: "v1", upload_id: "u1", url: "new" })).toBe(
			false,
		);
		expect(targetChanged(pinned, { storage_version_id: "v2", upload_id: "u1" })).toBe(true);
		expect(targetChanged(pinned, { storage_version_id: "v1", upload_id: "u2" })).toBe(true);
	});

	it.each([
		[200, true],
		[206, true],
		[403, false],
		[404, false],
		[500, false],
	])("segment GET %i -> %s", (status, want) => {
		expect(segmentGetOk(status)).toBe(want);
	});

	it.each([
		[200, true],
		[204, true],
		[0, false],
		[400, false],
		[403, false],
	])("part PUT %i -> %s", (status, want) => {
		expect(partPutOk(status)).toBe(want);
	});
});

describe("nextBatch (the 64 MiB bound)", () => {
	const MiB = 1024 * 1024;
	const len = (size: number) => () => size;

	it("is 64 MiB", () => {
		expect(DIRECT_BATCH_BYTES).toBe(64 * MiB);
	});

	it("stops before the part that would pass the bound", () => {
		// 8 MiB parts sealed: 8 fit exactly, the 9th waits for the next call.
		expect(nextBatch(partsFrom(1, 20), len(8 * MiB))).toEqual([1, 2, 3, 4, 5, 6, 7, 8]);
		expect(nextBatch(partsFrom(9, 20), len(8 * MiB))).toEqual([9, 10, 11, 12, 13, 14, 15, 16]);
		expect(nextBatch(partsFrom(17, 20), len(8 * MiB))).toEqual([17, 18, 19, 20]);
	});

	it("always takes one part, even one over the bound", () => {
		expect(nextBatch(partsFrom(1, 3), len(100), 10)).toEqual([1]);
	});

	it("walks a list of part numbers (missing parts)", () => {
		const missing = [2, 5, 9];
		expect(nextBatch((k) => missing[k], len(10), 25)).toEqual([2, 5]);
		expect(nextBatch((k) => missing[2 + k], len(10), 25)).toEqual([9]);
	});

	it("is empty when nothing is left", () => {
		expect(nextBatch(partsFrom(4, 3), len(1))).toEqual([]);
	});
});

describe("reply helpers", () => {
	it("firstItem takes the first object of a list field, else {}", () => {
		expect(firstItem({ uploads: [{ a: 1 }, { b: 2 }] }, "uploads")).toEqual({ a: 1 });
		expect(firstItem({ uploads: [] }, "uploads")).toEqual({});
		expect(firstItem({ uploads: ["x"] }, "uploads")).toEqual({});
		expect(firstItem(null, "targets")).toEqual({});
	});

	it("urlsByPart keeps well-formed entries only", () => {
		const byN = urlsByPart([
			{ n: 1, url: "a" },
			{ n: "2", url: "b" },
			{ n: 3 },
			null,
			{ n: 4, url: "d" },
		]);
		expect([...byN]).toEqual([
			[1, "a"],
			[4, "d"],
		]);
		expect(urlsByPart(undefined).size).toBe(0);
	});
});
