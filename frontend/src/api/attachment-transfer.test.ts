/**
 * Direct-to-storage attachment transfer in the web app, against a fake API and
 * a fake S3 that checks what real S3 checks (the signed checksum per part) and
 * answers ranged GETs of the assembled object. Format v2 runs through the real
 * wasm core and WebCrypto, so a round trip here is a real seal and open.
 */
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, test, vi } from "vitest";
import { setSegmentCoreBytes } from "../lib/engram-core";
import {
	DirectFallback,
	directDownload,
	directUpload,
	fetchAttachmentBlob,
	uploadAttachment,
} from "./attachment-transfer";
import { ApiError } from "./client";
import { captureServerFeatures, resetServerFeatures } from "./server-features";

const { post, del, getBlob, postRaw, logs } = vi.hoisted(() => ({
	post: vi.fn(),
	del: vi.fn(),
	getBlob: vi.fn(),
	postRaw: vi.fn(),
	logs: [] as string[],
}));

vi.mock("./client", async (orig) => {
	const real = await orig<typeof import("./client")>();
	return { ...real, api: { ...real.api, post, del, getBlob, postRaw } };
});
vi.mock("../observability/remote-log", () => ({
	rlog: () => ({
		info: (_c: string, m: string) => logs.push(m),
		warn: (_c: string, m: string) => logs.push(m),
		error: (_c: string, m: string) => logs.push(m),
	}),
}));

/** A small part size (test seam) so multi-part files stay tiny. */
const PART = 16;
const OVERHEAD = 28;

beforeAll(() => {
	setSegmentCoreBytes(new Uint8Array(readFileSync(resolve(__dirname, "../wasm/engram_core.wasm"))));
});

const sha256b64 = async (b: Uint8Array<ArrayBuffer>) =>
	btoa(String.fromCharCode(...new Uint8Array(await crypto.subtle.digest("SHA-256", b))));

function file(size: number, name = "big.bin"): File {
	const bytes = new Uint8Array(size);
	for (let i = 0; i < size; i++) {
		bytes[i] = (i * 7 + 3) % 251;
	}
	return new File([bytes], name, {
		type: "application/octet-stream",
		lastModified: 1_700_000_000_000,
	});
}

interface Session {
	id: string;
	path: string;
	size: number;
	fileKey: string;
	count: number;
	sums: Map<number, string>;
	parts: Map<number, Uint8Array>;
	object?: Uint8Array;
}

/** A fake Engram API plus S3. Override `on*` per test. */
class Fake {
	sessions = new Map<string, Session>();
	partUrlCalls: number[][] = [];
	completeCalls = 0;
	storageCalls: { method: string; url: string; headers: Headers }[] = [];
	version = "v1";
	onStart: ((body: { uploads: Record<string, unknown>[] }) => unknown) | null = null;
	onComplete: ((s: Session, attempt: number) => unknown) | null = null;
	onTarget: ((s: Session | undefined) => unknown) | null = null;
	onGet: ((url: string, n: number) => Response | null) | null = null;
	getCount = 0;

	url(id: string, n: number) {
		return `https://s3.test/bucket/u/v/objects/${id}?partNumber=${n}&X-Amz-Signature=sig${n}`;
	}

	api = async (route: string, body: Record<string, unknown>) => {
		if (route === "/attachment-uploads/direct") {
			if (this.onStart) {
				return this.onStart(body as { uploads: Record<string, unknown>[] });
			}
			const u = (body.uploads as Record<string, unknown>[])[0]!;
			const size = u.size_bytes as number;
			const s: Session = {
				id: u.client_upload_id as string,
				path: u.path as string,
				size,
				fileKey: u.file_key as string,
				count: Math.max(1, Math.ceil(size / PART)),
				sums: new Map(),
				parts: new Map(),
			};
			this.sessions.set(s.id, s);
			const sums = u.part_sha256 as string[];
			for (const [i, sum] of sums.entries()) {
				s.sums.set(i + 1, sum);
			}
			return {
				uploads: [
					{
						status: 201,
						upload_id: s.id,
						part_size: PART,
						part_count: s.count,
						urls: sums.map((_, i) => ({ n: i + 1, url: this.url(s.id, i + 1) })),
					},
				],
			};
		}
		const id = /^\/attachment-uploads\/(?<id>[^/]+)\/part-urls$/.exec(route)?.groups?.id;
		if (id) {
			const s = this.sessions.get(id)!;
			const parts = body.parts as { n: number; sha256: string }[];
			this.partUrlCalls.push(parts.map((p) => p.n));
			for (const p of parts) {
				s.sums.set(p.n, p.sha256);
			}
			return { urls: parts.map((p) => ({ n: p.n, url: this.url(s.id, p.n) })) };
		}
		if (route === "/attachment-uploads/complete") {
			this.completeCalls++;
			const { upload_id } = (body.uploads as Record<string, string>[])[0]!;
			const s = this.sessions.get(upload_id!)!;
			if (this.onComplete) {
				const r = this.onComplete(s, this.completeCalls);
				if (r) {
					return r;
				}
			}
			const missing: number[] = [];
			for (let n = 1; n <= s.count; n++) {
				if (!s.parts.has(n)) {
					missing.push(n);
				}
			}
			if (missing.length > 0) {
				return { uploads: [{ status: 409, error: "missing_parts", missing }] };
			}
			const chunks = Array.from({ length: s.count }, (_, i) => s.parts.get(i + 1)!);
			const object = new Uint8Array(chunks.reduce((a, c) => a + c.length, 0));
			let at = 0;
			for (const c of chunks) {
				object.set(c, at);
				at += c.length;
			}
			s.object = object;
			return { uploads: [{ status: 200, attachment: { id: "a1", path: s.path } }] };
		}
		if (route === "/attachments/download-targets") {
			const [path] = body.paths as string[];
			const s = [...this.sessions.values()].find((x) => x.path === path);
			if (this.onTarget) {
				const r = this.onTarget(s);
				if (r) {
					return r;
				}
			}
			return {
				targets: [
					{
						status: 200,
						url: `https://s3.test/bucket/u/v/objects/${s!.id}?versionId=${this.version}&X-Amz-Signature=get`,
						file_key: s!.fileKey,
						upload_id: s!.id,
						segment_size: PART,
						segment_count: s!.count,
						size_bytes: s!.size,
						storage_version_id: this.version,
						mime_type: "application/octet-stream",
					},
				],
			};
		}
		throw new Error(`unexpected route ${route}`);
	};

	fetch = async (url: string, init: RequestInit) => {
		const headers = new Headers(init.headers);
		this.storageCalls.push({ method: init.method ?? "GET", url, headers });
		const id = /objects\/(?<id>[^?]+)/.exec(url)!.groups!.id!;
		const s = this.sessions.get(id)!;
		if (init.method === "PUT") {
			const n = Number(new URL(url).searchParams.get("partNumber"));
			const body = init.body as Uint8Array<ArrayBuffer>;
			const sum = await sha256b64(body);
			// S3 refuses a body whose checksum differs from the signed one.
			if (headers.get("x-amz-checksum-sha256") !== sum || s.sums.get(n) !== sum) {
				return new Response("BadDigest", { status: 400 });
			}
			s.parts.set(n, body.slice());
			return new Response(null, { status: 200 });
		}
		const { a, b } = /bytes=(?<a>\d+)-(?<b>\d+)/.exec(headers.get("Range") ?? "")!.groups!;
		const n = this.getCount++;
		const override = this.onGet?.(url, n);
		if (override) {
			return override;
		}
		return new Response(s.object!.slice(Number(a), Number(b) + 1), { status: 206 });
	};
}

let fake: Fake;
beforeEach(() => {
	fake = new Fake();
	logs.length = 0;
	post.mockReset().mockImplementation((route, body) => fake.api(route, body));
	del.mockReset().mockResolvedValue(undefined);
	getBlob.mockReset().mockResolvedValue(new Blob(["server"]));
	postRaw.mockReset().mockResolvedValue({ attachment: { id: "srv", path: "x" } });
	vi.stubGlobal(
		"fetch",
		vi.fn((url: string, init: RequestInit) => fake.fetch(url, init)),
	);
	captureServerFeatures({ features: { direct_attachments: true } });
});
afterEach(() => {
	vi.unstubAllGlobals();
	resetServerFeatures();
});

describe("direct upload", () => {
	test("seals, PUTs every part straight to storage and round-trips", async () => {
		const f = file(2 * PART + 5);
		const onProgress = vi.fn();
		const out = await uploadAttachment(f, "big.bin", { partSize: PART, batchBytes: 1, onProgress });
		expect(out.attachment).toMatchObject({ id: "a1" });
		// No byte went through a server route.
		expect(postRaw).not.toHaveBeenCalled();
		expect(fake.storageCalls.filter((c) => c.method === "PUT")).toHaveLength(3);
		// The first batch rides on start; the rest come one batch per part-urls.
		expect(fake.partUrlCalls).toEqual([[2], [3]]);
		// Each part is its exact sealed length.
		const s = [...fake.sessions.values()][0]!;
		expect(s.parts.get(1)!.length).toBe(PART + OVERHEAD);
		expect(s.parts.get(3)!.length).toBe(5 + OVERHEAD);
		expect(onProgress).toHaveBeenLastCalledWith(f.size, f.size);
		// And it opens again, byte for byte.
		const back = new Uint8Array(await (await fetchAttachmentBlob("big.bin")).arrayBuffer());
		expect(back).toEqual(new Uint8Array(await f.arrayBuffer()));
		expect(getBlob).not.toHaveBeenCalled();
	});

	test("a 0-byte file is one 28-byte part", async () => {
		await directUpload(file(0, "e.txt"), "e.txt", { partSize: PART });
		const s = [...fake.sessions.values()][0]!;
		expect(s.count).toBe(1);
		expect(s.parts.get(1)!.length).toBe(OVERHEAD);
		expect(new Uint8Array(await (await directDownload("e.txt")).arrayBuffer())).toHaveLength(0);
	});

	test("missing parts are re-sealed and presigned in batches under the bound", async () => {
		let dropped = false;
		fake.onComplete = (s) => {
			if (!dropped) {
				dropped = true;
				s.parts.clear();
				return { uploads: [{ status: 409, error: "missing_parts", missing: [1, 2, 3] }] };
			}
			return null;
		};
		await directUpload(file(2 * PART + 5), "big.bin", {
			partSize: PART,
			batchBytes: PART + OVERHEAD,
		});
		// Re-seal pass: never all three in one call (the server's 64 MiB bound).
		expect(fake.partUrlCalls.slice(-3)).toEqual([[1], [2], [3]]);
		expect(fake.completeCalls).toBe(2);
	});

	test("every refusal at complete aborts the session", async () => {
		fake.onComplete = () => ({ uploads: [{ status: 422, error: "bad_part_size" }] });
		const err = await directUpload(file(10), "a.bin", { partSize: PART }).catch((e) => e);
		expect(err).toBeInstanceOf(ApiError);
		expect(err.status).toBe(422);
		const [id] = fake.sessions.keys();
		expect(del).toHaveBeenCalledWith(`/attachment-uploads/${id}`);
	});

	test("a quota refusal at complete aborts and is the plan error", async () => {
		fake.onComplete = () => ({ uploads: [{ status: 402, reason: "storage_cap_reached" }] });
		const err = await uploadAttachment(file(10), "a.bin", { partSize: PART }).catch((e) => e);
		expect(err.name).toBe("LimitExceededError");
		expect(del).toHaveBeenCalledTimes(1);
		expect(postRaw).not.toHaveBeenCalled();
	});

	test("a complete lost in transport is retried, then aborted and sent the server way", async () => {
		fake.onComplete = () => {
			throw new TypeError("Failed to fetch");
		};
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART, retryMs: 0 });
		expect(fake.completeCalls).toBe(3);
		expect(del).toHaveBeenCalledTimes(1);
		expect(postRaw).toHaveBeenCalledTimes(1);
		expect(out.attachment).toMatchObject({ id: "srv" });
	});

	test("a 404 on a retried complete means done, never a second write", async () => {
		fake.onComplete = (_s, attempt) => {
			if (attempt === 1) {
				throw new TypeError("Failed to fetch");
			}
			return { uploads: [{ status: 404, error: "upload_superseded" }] };
		};
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART, retryMs: 0 });
		expect(out.attachment).toBeNull();
		expect(postRaw).not.toHaveBeenCalled();
	});

	test("a lost answer then not_found is a dropped session, not done", async () => {
		// The lost attempt hit a terminal refusal (quota, unverified) that
		// dropped the session: nothing stored, so the file falls back.
		fake.onComplete = (_s, attempt) => {
			if (attempt === 1) {
				throw new TypeError("Failed to fetch");
			}
			return { uploads: [{ status: 404, error: "not_found" }] };
		};
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART, retryMs: 0 });
		expect(out.attachment).toMatchObject({ id: "srv" });
		expect(postRaw).toHaveBeenCalledTimes(1);
	});

	test("an assembled session during a rotation retries complete, never falls back", async () => {
		fake.onComplete = (_s, attempt) =>
			attempt === 1
				? {
						uploads: [
							{ status: 503, error: "rotation_in_progress", assembled: true, retry_after: 0 },
						],
					}
				: null;
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART });
		expect(out.attachment).toMatchObject({ id: "a1" });
		expect(postRaw).not.toHaveBeenCalled();
	});

	test("a PUT refused once re-asks part-urls for that part", async () => {
		let refused = false;
		const realFetch = fake.fetch;
		fake.fetch = async (url, init) => {
			if (init.method === "PUT" && !refused) {
				refused = true;
				return new Response("expired", { status: 403 });
			}
			return realFetch(url, init);
		};
		await directUpload(file(10), "a.bin", { partSize: PART });
		expect(fake.partUrlCalls).toEqual([[1]]);
	});

	test("a 404 after a missing-parts retry is a gone session, not done", async () => {
		// No answer was lost: the session was dropped (sweep), so nothing was
		// stored and the file must still reach the server.
		fake.onComplete = (s, attempt) => {
			if (attempt === 1) {
				s.parts.clear();
				return { uploads: [{ status: 409, error: "missing_parts", missing: [1] }] };
			}
			return { uploads: [{ status: 404, error: "not_found" }] };
		};
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART, retryMs: 0 });
		expect(out.attachment).toMatchObject({ id: "srv" });
		expect(postRaw).toHaveBeenCalledTimes(1);
	});

	test("a lost answer then missing-parts then 404 is a gone session, not done", async () => {
		// The missing-parts answer proves the lost attempt never committed, so
		// the later 404 is a dropped session: nothing stored, fall back.
		fake.onComplete = (s, attempt) => {
			if (attempt === 1) {
				throw new TypeError("Failed to fetch");
			}
			if (attempt === 2) {
				s.parts.clear();
				return { uploads: [{ status: 409, error: "missing_parts", missing: [1] }] };
			}
			return { uploads: [{ status: 404, error: "not_found" }] };
		};
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART, retryMs: 0 });
		expect(out.attachment).toMatchObject({ id: "srv" });
		expect(postRaw).toHaveBeenCalledTimes(1);
	});

	test("a PUT lost in transport is retried, not the whole file re-sent", async () => {
		let failed = false;
		const realFetch = fake.fetch;
		fake.fetch = async (url, init) => {
			if (init.method === "PUT" && !failed) {
				failed = true;
				throw new TypeError("Failed to fetch");
			}
			return realFetch(url, init);
		};
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART });
		expect(out.attachment).toMatchObject({ id: "a1" });
		expect(postRaw).not.toHaveBeenCalled();
		// The dropped part was re-presigned and stored on the second try.
		expect(fake.partUrlCalls).toEqual([[1]]);
		expect([...fake.sessions.values()][0]!.parts.size).toBe(1);
	});

	test("the PUT carries only the checksum header and no credentials", async () => {
		await directUpload(file(10), "a.bin", { partSize: PART });
		const put = vi.mocked(fetch).mock.calls[0]!;
		const init = put[1] as RequestInit;
		expect([...new Headers(init.headers).keys()]).toEqual(["x-amz-checksum-sha256"]);
		expect(init).toMatchObject({ credentials: "omit", referrerPolicy: "no-referrer" });
	});
});

describe("fallback to the server routes", () => {
	test("flag off: server route, no direct call", async () => {
		resetServerFeatures();
		await uploadAttachment(file(10), "a.bin", { partSize: PART });
		expect(postRaw).toHaveBeenCalledTimes(1);
		expect(post).not.toHaveBeenCalled();
		await fetchAttachmentBlob("a.bin");
		expect(getBlob).toHaveBeenCalledWith("/attachments/a.bin?raw=1");
	});

	test.each([
		["via server", () => ({ uploads: [{ via: "server" }] })],
		["403 forbidden", () => Promise.reject(new ApiError(403, "forbidden"))],
		[
			"503 drain",
			() => ({ uploads: [{ status: 503, error: "rotation_in_progress", reason: "drain" }] }),
		],
		["unverified path", () => ({ uploads: [{ status: 409, error: "direct_refused_unverified" }] })],
		["transport", () => Promise.reject(new TypeError("Failed to fetch"))],
	])("start %s: server route", async (_name, answer) => {
		fake.onStart = answer as () => unknown;
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART });
		expect(out.attachment).toMatchObject({ id: "srv" });
		expect(postRaw).toHaveBeenCalledTimes(1);
	});

	test.each([
		["transport", () => Promise.reject(new TypeError("Failed to fetch"))],
		["500", () => Promise.reject(new ApiError(500, "internal error"))],
	])(
		"a start lost after the session opened (%s) is aborted before the fallback",
		async (_n, fail) => {
			// The server may have opened the session before the answer was lost:
			// its declared bytes would count against the quota twice.
			fake.onStart = async (body) => {
				fake.onStart = null;
				await fake.api("/attachment-uploads/direct", body);
				return fail();
			};
			await uploadAttachment(file(10), "a.bin", { partSize: PART });
			const [id] = fake.sessions.keys();
			expect(del).toHaveBeenCalledWith(`/attachment-uploads/${id}`);
			expect(del.mock.invocationCallOrder[0]!).toBeLessThan(postRaw.mock.invocationCallOrder[0]!);
		},
	);

	test.each([
		["403", () => Promise.reject(new ApiError(403, "forbidden"))],
		["404", () => Promise.reject(new ApiError(404, "not_found"))],
	])("a start refused with %s opened nothing: no abort, then falls back", async (_n, fail) => {
		fake.onStart = fail;
		const out = await uploadAttachment(file(10), "a.bin", { partSize: PART });
		expect(out.attachment).toMatchObject({ id: "srv" });
		expect(del).not.toHaveBeenCalled();
	});

	test("403 read_only_vault is terminal, not a fallback", async () => {
		fake.onStart = () => Promise.reject(new ApiError(403, "read_only_vault"));
		await expect(uploadAttachment(file(10), "a.bin", { partSize: PART })).rejects.toMatchObject({
			status: 403,
		});
		expect(postRaw).not.toHaveBeenCalled();
	});

	test("a failed part PUT aborts the session before the fallback", async () => {
		fake.fetch = async () => new Response("no", { status: 403 });
		await uploadAttachment(file(10), "a.bin", { partSize: PART });
		expect(del).toHaveBeenCalledTimes(1);
		expect(del.mock.invocationCallOrder[0]!).toBeLessThan(postRaw.mock.invocationCallOrder[0]!);
	});

	test("no WebCrypto (plain http): server route", async () => {
		vi.stubGlobal("crypto", {});
		await expect(directUpload(file(10), "a.bin", { partSize: PART })).rejects.toBeInstanceOf(
			DirectFallback,
		);
	});
});

describe("direct download", () => {
	beforeEach(async () => {
		await directUpload(file(PART + 9), "d.bin", { partSize: PART });
		fake.storageCalls.length = 0;
	});

	test("an older row (via server) uses ?raw=1", async () => {
		fake.onTarget = () => ({ targets: [{ via: "server" }] });
		expect(await (await fetchAttachmentBlob("d.bin")).text()).toBe("server");
	});

	test.each([
		[410, { status: 410, error: "attachment content missing", code: "blob_missing" }],
		[404, { status: 404, error: "not_found" }],
	])("%i is thrown as the server read's error", async (status, item) => {
		fake.onTarget = () => ({ targets: [item] });
		const err = await fetchAttachmentBlob("d.bin").catch((e) => e);
		expect(err).toBeInstanceOf(ApiError);
		expect(err.status).toBe(status);
		expect(getBlob).not.toHaveBeenCalled();
	});

	test("an expired link is re-asked and the same version continues", async () => {
		fake.onGet = (_url, n) => (n === 1 ? new Response("expired", { status: 403 }) : null);
		const bytes = new Uint8Array(await (await directDownload("d.bin")).arrayBuffer());
		expect(bytes.length).toBe(PART + 9);
		expect(post.mock.calls.filter((c) => c[0] === "/attachments/download-targets")).toHaveLength(2);
	});

	test("a tampered segment never reaches the caller: server route", async () => {
		fake.onGet = (_url, n) =>
			n === 0 ? new Response(new Uint8Array(PART + OVERHEAD), { status: 206 }) : null;
		expect(await (await fetchAttachmentBlob("d.bin")).text()).toBe("server");
	});

	test("a preview head reads only the segments it needs", async () => {
		const head = await fetchAttachmentBlob("d.bin", { maxBytes: 10 });
		expect(head.size).toBe(10);
		expect(fake.storageCalls.filter((c) => c.method === "GET")).toHaveLength(1);
	});

	test("a download never holds the file in one buffer", async () => {
		// The Blob is built a segment at a time, so a large file is never one
		// contiguous copy in the JS heap next to the Blob's own copy.
		const sizes: number[] = [];
		const RealBlob = Blob;
		vi.stubGlobal(
			"Blob",
			class extends RealBlob {
				constructor(parts?: BlobPart[], opts?: BlobPropertyBag) {
					for (const p of parts ?? []) {
						if (ArrayBuffer.isView(p)) {
							sizes.push(p.byteLength);
						}
					}
					super(parts, opts);
				}
			},
		);
		const bytes = new Uint8Array(await (await directDownload("d.bin")).arrayBuffer());
		expect(bytes.length).toBe(PART + 9);
		expect(Math.max(...sizes)).toBeLessThanOrEqual(PART);
	});

	test("ranged GETs ask whole sealed segments", async () => {
		await directDownload("d.bin");
		const ranges = fake.storageCalls.map((c) => c.headers.get("Range"));
		expect(ranges).toEqual([
			`bytes=0-${PART + OVERHEAD - 1}`,
			`bytes=${PART + OVERHEAD}-${PART + OVERHEAD + 9 + OVERHEAD - 1}`,
		]);
	});
});

test("no file key, digest or presigned URL is ever logged", async () => {
	fake.onComplete = (_s, attempt) =>
		attempt === 1 ? { uploads: [{ status: 409, error: "missing_parts", missing: [1] }] } : null;
	const realFetch = fake.fetch;
	let first = true;
	fake.fetch = async (url, init) => {
		if (first) {
			first = false;
			return new Response("no", { status: 403 });
		}
		return realFetch(url, init);
	};
	await uploadAttachment(file(10), "a.bin", { partSize: PART });
	const s = [...fake.sessions.values()][0]!;
	const digest = (
		post.mock.calls.find((c) => c[0] === "/attachment-uploads/complete")![1] as {
			uploads: { plaintext_digest: string }[];
		}
	).uploads[0]!.plaintext_digest;
	const text = logs.join("\n");
	expect(logs.length).toBeGreaterThan(0);
	for (const secret of [s.fileKey, digest, "X-Amz-Signature", "s3.test"]) {
		expect(text).not.toContain(secret);
	}
});

describe("verify_pending retry", () => {
	const pending = (retryAfterS?: number) =>
		new ApiError(503, "attachment is being verified", retryAfterS, "verify_pending");

	beforeEach(() => {
		resetServerFeatures();
		vi.useFakeTimers();
	});
	afterEach(() => {
		vi.useRealTimers();
	});

	test("a 503 then a 200 resolves with the bytes", async () => {
		getBlob.mockRejectedValueOnce(pending(2));
		const p = fetchAttachmentBlob("a.bin");
		await vi.advanceTimersByTimeAsync(2000);
		expect(await (await p).text()).toBe("server");
		expect(getBlob).toHaveBeenCalledTimes(2);
	});

	test("waits the server's retryAfterS before asking again", async () => {
		getBlob.mockRejectedValueOnce(pending(5));
		const p = fetchAttachmentBlob("a.bin");
		await vi.advanceTimersByTimeAsync(4900);
		expect(getBlob).toHaveBeenCalledTimes(1);
		await vi.advanceTimersByTimeAsync(200);
		await p;
		expect(getBlob).toHaveBeenCalledTimes(2);
	});

	test("gives up after the attempt cap and throws the 503", async () => {
		getBlob.mockRejectedValue(pending(1));
		const p = fetchAttachmentBlob("a.bin").catch((e) => e);
		await vi.advanceTimersByTimeAsync(60_000);
		const err = await p;
		expect(err).toBeInstanceOf(ApiError);
		expect(err.status).toBe(503);
		expect(getBlob).toHaveBeenCalledTimes(7);
	});

	test("the server's 5 s retry-after still gets the full 30 s budget", async () => {
		// 12 files of 100 MiB on 4 verify slots: the last verdict lands ~19 s in.
		for (let i = 0; i < 5; i++) {
			getBlob.mockRejectedValueOnce(pending(5));
		}
		const p = fetchAttachmentBlob("a.bin");
		await vi.advanceTimersByTimeAsync(25_000);
		expect(await (await p).text()).toBe("server");
		expect(getBlob).toHaveBeenCalledTimes(6);
	});

	test("a huge retryAfterS is clamped, total wait stays bounded", async () => {
		getBlob.mockRejectedValue(pending(30));
		const p = fetchAttachmentBlob("a.bin").catch((e) => e);
		await vi.advanceTimersByTimeAsync(31_000);
		expect((await p).status).toBe(503);
	});

	test("an abort during the wait rejects at once", async () => {
		getBlob.mockRejectedValue(pending(10));
		const ctl = new AbortController();
		const p = fetchAttachmentBlob("a.bin", { signal: ctl.signal }).catch((e) => e);
		await vi.advanceTimersByTimeAsync(100);
		ctl.abort();
		const err = await p;
		expect(err.name).toBe("AbortError");
		expect(getBlob).toHaveBeenCalledTimes(1);
		expect(vi.getTimerCount()).toBe(0);
	});

	test("410 blob_missing is not retried", async () => {
		getBlob.mockRejectedValue(new ApiError(410, "attachment content missing"));
		const err = await fetchAttachmentBlob("a.bin").catch((e) => e);
		expect(err.status).toBe(410);
		expect(getBlob).toHaveBeenCalledTimes(1);
	});

	test("a reworded message with the verify_pending code still retries", async () => {
		getBlob.mockRejectedValueOnce(new ApiError(503, "still checking", 1, "verify_pending"));
		const p = fetchAttachmentBlob("a.bin");
		await vi.advanceTimersByTimeAsync(1000);
		expect(await (await p).text()).toBe("server");
		expect(getBlob).toHaveBeenCalledTimes(2);
	});

	test("another 503 is not retried", async () => {
		getBlob.mockRejectedValue(new ApiError(503, "verify_pending"));
		const err = await fetchAttachmentBlob("a.bin").catch((e) => e);
		expect(err.status).toBe(503);
		expect(getBlob).toHaveBeenCalledTimes(1);
	});

	test("the direct path gives up on a stuck verify_pending with the 503", async () => {
		captureServerFeatures({ features: { direct_attachments: true } });
		fake.onTarget = () => ({
			targets: [
				{
					status: 503,
					error: "attachment is being verified",
					code: "verify_pending",
					retry_after: 1,
				},
			],
		});
		const p = fetchAttachmentBlob("d.bin").catch((e) => e);
		await vi.advanceTimersByTimeAsync(60_000);
		const err = await p;
		expect(err).toBeInstanceOf(ApiError);
		expect(err.status).toBe(503);
		expect(getBlob).not.toHaveBeenCalled();
	});

	test("the direct path retries a verify_pending target too", async () => {
		captureServerFeatures({ features: { direct_attachments: true } });
		vi.useRealTimers();
		vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
		let n = 0;
		fake.onTarget = () =>
			++n === 1
				? {
						targets: [
							{
								status: 503,
								error: "attachment is being verified",
								code: "verify_pending",
								retry_after: 1,
							},
						],
					}
				: { targets: [{ via: "server" }] };
		const p = fetchAttachmentBlob("d.bin");
		await vi.advanceTimersByTimeAsync(1500);
		expect(await (await p).text()).toBe("server");
		expect(n).toBe(2);
	});
});
