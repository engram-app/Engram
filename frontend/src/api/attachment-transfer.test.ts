/**
 * Direct-to-storage attachment transfer in the web app, against a fake API and
 * a fake S3 that checks what real S3 checks (the signed checksum per part) and
 * answers ranged GETs of the assembled object. Format v2 runs through the real
 * wasm core and WebCrypto, so a round trip here is a real seal and open.
 */
import { afterEach, beforeAll, beforeEach, describe, expect, test, vi } from "vitest";
import { fromB64, toB64 } from "@/lib/base64";
import { segmentCore, setSegmentCoreBytes } from "../lib/engram-core";
import { coreFixture, wasmBytes } from "../lib/engram-core-wasm.test-support";
import { AccountEndedError, endAccountWork } from "./account-work";
import { setActiveVaultId } from "./active-vault";
import {
	DirectFallback,
	directDownload,
	directUpload,
	fetchAttachmentBlob,
	type UploadResume,
	uploadAttachment,
} from "./attachment-transfer";
import { ApiError } from "./client";
import { requestVaultId } from "./request-vault";
import { captureServerFeatures, resetServerFeatures } from "./server-features";
import { setSealWorkerFactory } from "./v3-seal-client";
import { FakeSealWorker } from "./v3-seal-worker.test-support";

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
const MiB = 1024 * 1024;

beforeAll(() => {
	setSegmentCoreBytes(wasmBytes());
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
	/** Format 3: the plan and pass 1's lengths, and the index sealed at start. */
	v3?: { plan: { n: number; first_seg: number; last_seg: number; len: number }[]; lens: number[] };
	index?: Uint8Array;
}

/** The server's segment index for a v3 session (`count:u32 || len_i:u32 ..`
 *  sealed under the file key), built as engram_core's Index does. */
async function sealIndex(s: Session): Promise<Uint8Array> {
	const core = await segmentCore();
	const { lens } = s.v3!;
	const plain = new DataView(new ArrayBuffer(4 + 4 * lens.length));
	plain.setUint32(0, lens.length);
	for (const [i, l] of lens.entries()) {
		plain.setUint32(4 + 4 * i, l);
	}
	const key = await crypto.subtle.importKey("raw", fromB64(s.fileKey), "AES-GCM", false, [
		"encrypt",
	]);
	const up = Uint8Array.from(s.id.replace(/-/g, "").match(/../g)!, (h) => Number.parseInt(h, 16));
	const nonce = crypto.getRandomValues(new Uint8Array(12));
	const ct = new Uint8Array(
		await crypto.subtle.encrypt(
			{ name: "AES-GCM", iv: nonce, additionalData: core.v3IndexAad(up, lens.length) },
			key,
			new Uint8Array(plain.buffer),
		),
	);
	const out = new Uint8Array(12 + ct.length);
	out.set(nonce);
	out.set(ct, 12);
	return out;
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
	/** Segments per planned part (the server's packer, simplified). */
	segmentsPerPart = 1;
	starts: Record<string, unknown>[] = [];
	targetBodies: Record<string, unknown>[] = [];
	puts: number[] = [];

	url(id: string, n: number) {
		return `https://s3.test/bucket/u/v/objects/${id}?partNumber=${n}&X-Amz-Signature=sig${n}`;
	}

	api = async (route: string, body: Record<string, unknown>) => {
		if (route === "/attachment-uploads/direct") {
			if (this.onStart) {
				return this.onStart(body as { uploads: Record<string, unknown>[] });
			}
			const u = (body.uploads as Record<string, unknown>[])[0]!;
			this.starts.push(u);
			if (u.format === 3) {
				return this.startV3(u);
			}
			const size = u.size_bytes as number;
			// A retried id answers from its session, as the server's `replay`.
			const s: Session = this.sessions.get(u.client_upload_id as string) ?? {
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
			const { upload_id: v3Id } = (body.uploads as Record<string, string>[])[0]!;
			const v3s = this.sessions.get(v3Id!);
			if (v3s?.v3 && !v3s.index) {
				v3s.index = await sealIndex(v3s);
			}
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
			this.targetBodies.push(body);
			const [path] = body.paths as string[];
			// The committed session (a restarted v3 upload leaves an aborted one).
			const all = [...this.sessions.values()].filter((x) => x.path === path);
			const s = all.find((x) => x.object) ?? all[0];
			if (this.onTarget) {
				const r = this.onTarget(s);
				if (r) {
					return r;
				}
			}
			if (s?.v3) {
				const formats = body.formats as number[] | undefined;
				if (!formats?.includes(3)) {
					return { targets: [{ via: "server" }] };
				}
				return {
					targets: [
						{
							status: 200,
							url: `https://s3.test/bucket/u/v/objects/${s.id}?versionId=${this.version}&X-Amz-Signature=get`,
							file_key: s.fileKey,
							upload_id: s.id,
							segment_size: 8 * MiB,
							segment_count: s.v3.lens.length,
							size_bytes: s.size,
							storage_version_id: this.version,
							mime_type: "application/octet-stream",
							format: 3,
							segment_index: toB64(s.index!),
						},
					],
				};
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

	/** A v3 start: the plan over `sealed_lens`, no URLs. */
	startV3(u: Record<string, unknown>) {
		const lens = u.sealed_lens as number[];
		const plan: { n: number; first_seg: number; last_seg: number; len: number }[] = [];
		for (let first = 0; first < lens.length; first += this.segmentsPerPart) {
			const last = Math.min(lens.length, first + this.segmentsPerPart) - 1;
			const len = lens.slice(first, last + 1).reduce((a, b) => a + b, 0);
			plan.push({ n: plan.length + 1, first_seg: first, last_seg: last, len });
		}
		const s: Session = {
			id: u.client_upload_id as string,
			path: u.path as string,
			size: u.size_bytes as number,
			fileKey: u.file_key as string,
			count: plan.length,
			sums: new Map(),
			parts: new Map(),
			v3: { plan, lens },
		};
		this.sessions.set(s.id, s);
		return {
			uploads: [{ status: 201, upload_id: s.id, format: 3, part_count: plan.length, parts: plan }],
		};
	}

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
			// A v3 URL is signed for the planned length.
			if (s.v3 && body.length !== s.v3.plan[n - 1]!.len) {
				return new Response("BadLength", { status: 400 });
			}
			this.puts.push(n);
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

describe("an upload resumed after a lost connection", () => {
	const opts = { partSize: PART, batchBytes: 1, retryMs: 0 };
	const lost = () => {
		throw new TypeError("Failed to fetch");
	};
	/** Every PUT of part `n` is lost until the returned function runs. */
	const losePart = (n: number) => {
		let down = true;
		vi.stubGlobal("fetch", (url: string, init: RequestInit) =>
			down && url.includes(`partNumber=${n}&`) ? Promise.reject(lost) : fake.fetch(url, init),
		);
		return () => {
			down = false;
		};
	};
	const bytes = async (path: string) =>
		new Uint8Array(await (await directDownload(path)).arrayBuffer());

	test("the same session goes on, with only the parts storage lacks", async () => {
		const back = losePart(2);
		const resume: UploadResume = {};
		const onSession = vi.fn();
		const f = file(2 * PART + 5);
		await expect(directUpload(f, "big.bin", { ...opts, resume, onSession })).rejects.toThrow();
		expect(del).not.toHaveBeenCalled();
		expect(resume.again).toBeDefined();
		back();
		const onProgress = vi.fn();
		await directUpload(f, "big.bin", { ...opts, resume, onSession, onProgress });
		expect(fake.starts).toHaveLength(1);
		expect(fake.sessions.size).toBe(1);
		expect(onSession).toHaveBeenCalledTimes(1);
		expect(fake.puts).toEqual([1, 2, 3]);
		expect(onProgress).toHaveBeenNthCalledWith(1, PART, f.size);
		expect(resume.again).toBeUndefined();
		expect(await bytes("big.bin")).toEqual(new Uint8Array(await f.arrayBuffer()));
	});

	test("a start whose answer was lost is asked again under its own id", async () => {
		const resume: UploadResume = {};
		const onSession = vi.fn();
		post.mockImplementationOnce(async (route, body) => {
			await fake.api(route, body);
			lost();
		});
		const f = file(PART + 5);
		await expect(directUpload(f, "a.bin", { ...opts, resume, onSession })).rejects.toThrow();
		expect(del).not.toHaveBeenCalled();
		await directUpload(f, "a.bin", { ...opts, resume, onSession });
		expect(fake.starts).toHaveLength(2);
		expect(fake.sessions.size).toBe(1);
		expect(onSession).toHaveBeenCalledTimes(1);
		expect(await bytes("a.bin")).toEqual(new Uint8Array(await f.arrayBuffer()));
	});

	test("a save whose answer was lost is asked about, never sent again", async () => {
		const resume: UploadResume = {};
		fake.onComplete = lost;
		const f = file(10);
		await expect(directUpload(f, "a.bin", { ...opts, resume })).rejects.toThrow();
		fake.onComplete = (s) => ({
			uploads: [{ status: 200, attachment: { id: "a1", path: s.path } }],
		});
		const out = await directUpload(f, "a.bin", { ...opts, resume });
		expect(out.attachment).toMatchObject({ id: "a1" });
		expect(fake.starts).toHaveLength(1);
		expect(fake.puts).toEqual([1]);
	});

	test("a session the server no longer has starts over", async () => {
		const resume: UploadResume = {};
		fake.onComplete = lost;
		const f = file(10);
		await expect(directUpload(f, "a.bin", { ...opts, resume })).rejects.toThrow();
		const [first] = fake.sessions.keys();
		fake.onComplete = (s) =>
			s.id === first ? { uploads: [{ status: 404, error: "not_found" }] } : null;
		const out = await directUpload(f, "a.bin", { ...opts, resume });
		expect(out.attachment).toMatchObject({ id: "a1" });
		expect(fake.sessions.size).toBe(2);
	});

	test.each([
		["can no longer be read", true, {}],
		["has another time", false, { lastModified: { value: 5 } }],
	])("a file that %s starts over, never mixed with old parts", async (_name, broken, change) => {
		const back = losePart(2);
		const resume: UploadResume = {};
		const f = file(2 * PART + 5);
		await expect(directUpload(f, "big.bin", { ...opts, resume })).rejects.toThrow();
		const [first] = fake.sessions.keys();
		back();
		const slice = f.slice.bind(f);
		let reads = 0;
		Object.defineProperties(f, {
			...change,
			slice: {
				value: (from: number, to: number) => {
					reads++;
					if (broken && reads === 1) {
						throw new DOMException("changed", "NotReadableError");
					}
					return slice(from, to);
				},
			},
		});
		await directUpload(f, "big.bin", { ...opts, resume });
		expect(fake.sessions.size).toBe(2);
		expect(fake.puts).toEqual([1, 1, 2, 3]);
		expect(del.mock.calls).toEqual([[`/attachment-uploads/${first}`]]);
	});

	test("storage trouble at the save keeps the session", async () => {
		const resume: UploadResume = {};
		fake.onComplete = () => ({ uploads: [{ status: 503, error: "storage_unavailable" }] });
		const f = file(10);
		await expect(directUpload(f, "a.bin", { ...opts, resume })).rejects.toThrow();
		expect(del).not.toHaveBeenCalled();
		fake.onComplete = null;
		await directUpload(f, "a.bin", { ...opts, resume });
		expect(fake.sessions.size).toBe(1);
	});

	test("a final refusal ends the session, and nothing is kept", async () => {
		const resume: UploadResume = {};
		fake.onComplete = () => ({ uploads: [{ status: 402, reason: "storage_cap_reached" }] });
		await expect(directUpload(file(10), "a.bin", { ...opts, resume })).rejects.toThrow();
		expect(del).toHaveBeenCalledTimes(1);
		expect(resume.again).toBeUndefined();
	});

	test("format 3: the same plan goes on and the digest covers every part", async () => {
		captureServerFeatures({ features: { direct_attachments: true, attachment_formats: [2, 3] } });
		const back = losePart(2);
		const resume: UploadResume = {};
		const f = file(8 * MiB + 500, "m.bin");
		await expect(directUpload(f, "m.bin", { resume, retryMs: 0 })).rejects.toThrow();
		back();
		await directUpload(f, "m.bin", { resume, retryMs: 0 });
		expect(fake.starts).toHaveLength(1);
		expect(fake.puts).toEqual([1, 2]);
		const back8 = await bytes("m.bin");
		expect(Buffer.compare(back8, new Uint8Array(await f.arrayBuffer()))).toBe(0);
	}, 60_000);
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

// ── Format v3 (attachments v3 spec, sections 4, 5 and 8) ────────────

/** Prose-like text (compresses a few times, under the 32x cap), then random
 *  bytes (raw-sealed): a mixed-codec file over two segments. */
function mixedFile(textBytes: number, noiseBytes: number, name = "m.bin"): File {
	const bytes = new Uint8Array(textBytes + noiseBytes);
	let seed = 7;
	const enc = new TextEncoder();
	for (let at = 0; at < textBytes; ) {
		seed = (seed * 48_271) % 2_147_483_647;
		const w = enc.encode(`w${(seed % 700).toString(36)} `);
		bytes.set(w.subarray(0, Math.min(w.length, textBytes - at)), at);
		at += w.length;
	}
	for (let at = textBytes; at < bytes.length; at += 65_536) {
		crypto.getRandomValues(bytes.subarray(at, Math.min(bytes.length, at + 65_536)));
	}
	return new File([bytes], name, {
		type: "application/octet-stream",
		lastModified: 1_700_000_000_000,
	});
}

const bytesOf = async (b: Blob) => new Uint8Array(await b.arrayBuffer());

/** Byte equality of two blobs without a deep diff (a failing diff of
 *  megabytes runs the test worker out of memory). */
async function sameBlob(a: Blob, b: Blob): Promise<boolean> {
	const [x, y] = [await bytesOf(a), await bytesOf(b)];
	return x.length === y.length && Buffer.compare(x, y) === 0;
}

describe("format v3", () => {
	beforeEach(() => {
		captureServerFeatures({ features: { direct_attachments: true, attachment_formats: [2, 3] } });
	});

	test("two passes, the server's plan, ranged reads by the index: a round trip", async () => {
		const f = mixedFile(8 * MiB, 1000);
		const out = await uploadAttachment(f, "m.bin");
		expect(out.attachment).toMatchObject({ id: "a1" });
		expect(postRaw).not.toHaveBeenCalled();
		const start = fake.starts[0]!;
		expect(start.format).toBe(3);
		expect(start).not.toHaveProperty("part_sha256");
		const lens = start.sealed_lens as number[];
		expect(lens).toHaveLength(2);
		// The text segment compressed; the random tail is raw (1000 + 29).
		expect(lens[0]).toBeLessThan(8 * MiB);
		expect(lens[1]).toBe(1029);
		// Parts follow the plan: presigned by part-urls, signed for its length.
		expect(fake.partUrlCalls.flat()).toEqual([1, 2]);
		expect(fake.puts).toEqual([1, 2]);
		expect(await sameBlob(await fetchAttachmentBlob("m.bin"), f)).toBe(true);
		expect(fake.targetBodies.at(-1)).toMatchObject({ formats: [2, 3] });
		// Both segments together stay under 8 MiB sealed: one ranged GET.
		expect(fake.storageCalls.filter((c) => c.method === "GET")).toHaveLength(1);
	}, 60_000);

	test("both passes seal in a worker when the page has one, never on the page", async () => {
		const core = await segmentCore();
		const { v3Frame, v3SealedLen } = core;
		const workerCore = { ...core, v3Frame, v3SealedLen };
		const made: FakeSealWorker[] = [];
		setSealWorkerFactory(() => {
			const w = new FakeSealWorker(() => Promise.resolve(workerCore));
			made.push(w);
			return w;
		});
		const onPage = vi.spyOn(core, "v3Frame");
		const onPageLen = vi.spyOn(core, "v3SealedLen");
		try {
			const f = mixedFile(8 * MiB, 1000);
			await directUpload(f, "m.bin");
			expect(made).toHaveLength(1);
			expect(onPage).not.toHaveBeenCalled();
			expect(onPageLen).not.toHaveBeenCalled();
			expect(await sameBlob(await directDownload("m.bin"), f)).toBe(true);
		} finally {
			onPage.mockRestore();
			onPageLen.mockRestore();
			setSealWorkerFactory();
		}
	}, 60_000);

	test("parts span the segments the plan names", async () => {
		fake.segmentsPerPart = 2;
		const f = mixedFile(8 * MiB + 10, 0);
		await directUpload(f, "m.bin");
		const s = [...fake.sessions.values()][0]!;
		expect(s.v3!.plan).toHaveLength(1);
		expect(s.parts.get(1)!.length).toBe(s.v3!.lens[0]! + s.v3!.lens[1]!);
		expect(await sameBlob(await directDownload("m.bin"), f)).toBe(true);
	}, 60_000);

	test.each([
		["0 B", 0],
		["exactly 8 MiB of random bytes", 8 * MiB],
	])(
		"%s round-trips",
		async (_name, size) => {
			const f = mixedFile(0, size, "e.bin");
			await directUpload(f, "e.bin");
			expect(await sameBlob(await directDownload("e.bin"), f)).toBe(true);
		},
		60_000,
	);

	test("a 0-byte file claims engram_core's digest of no chunks", async () => {
		// The server reads the object back through engram_core, which hashes
		// no chunk for 0 bytes, though v3 seals one empty segment.
		const golden = coreFixture<{ digests: { size: number; digest: string }[] }>(
			"segment_v2.json",
		).digests.find((d) => d.size === 0)!.digest;
		await directUpload(mixedFile(0, 0, "e.bin"), "e.bin");
		const claimed = (
			post.mock.calls.find((c) => c[0] === "/attachment-uploads/complete")![1] as {
				uploads: { plaintext_digest: string }[];
			}
		).uploads[0]!.plaintext_digest;
		expect(Buffer.from(fromB64(claimed)).toString("hex")).toBe(golden);
	});

	test("the digest is the plaintext digest of the bytes sealed", async () => {
		const f = mixedFile(3000, 3000);
		await directUpload(f, "m.bin");
		const v2Digest = async () => {
			resetServerFeatures();
			captureServerFeatures({ features: { direct_attachments: true } });
			await directUpload(f, "m.bin", { partSize: PART });
		};
		await v2Digest();
		const digests = post.mock.calls
			.filter((c) => c[0] === "/attachment-uploads/complete")
			.map(
				(c) => (c[1] as { uploads: { plaintext_digest: string }[] }).uploads[0]!.plaintext_digest,
			);
		expect(digests).toHaveLength(2);
		expect(digests[0]).toBe(digests[1]);
	});

	test("format_unsupported: the file is sealed again as v2, no session to abort", async () => {
		fake.onStart = (body) => {
			const u = body.uploads[0]!;
			if (u.format === 3) {
				return { uploads: [{ status: 409, error: "format_unsupported", formats: [2] }] };
			}
			fake.onStart = null;
			return fake.api("/attachment-uploads/direct", body);
		};
		const f = mixedFile(1000, 0);
		// The fake's v2 sessions use the test part size; v3 never reads it.
		const out = await uploadAttachment(f, "m.bin", { partSize: PART });
		expect(out.attachment).toMatchObject({ id: "a1" });
		expect(postRaw).not.toHaveBeenCalled();
		expect(del).not.toHaveBeenCalled();
		const starts = post.mock.calls.filter((c) => c[0] === "/attachment-uploads/direct");
		expect(
			starts.map((c) => (c[1] as { uploads: Record<string, unknown>[] }).uploads[0]!.format),
		).toEqual([3, undefined]);
		const v2Start = fake.starts.at(-1)!;
		expect(v2Start).not.toHaveProperty("format");
		expect(v2Start.part_sha256).toHaveLength(Math.ceil(1000 / PART));
		expect(await sameBlob(await directDownload("m.bin"), f)).toBe(true);
	});

	test("resume re-seals and re-PUTs only the missing parts", async () => {
		fake.onComplete = (s, attempt) => {
			if (attempt === 1) {
				s.parts.delete(2);
				return { uploads: [{ status: 409, error: "missing_parts", missing: [2] }] };
			}
			return null;
		};
		const f = mixedFile(8 * MiB + 500, 0);
		await directUpload(f, "m.bin");
		expect(fake.puts).toEqual([1, 2, 2]);
		expect(fake.partUrlCalls).toEqual([[1, 2], [2]]);
		expect(await sameBlob(await directDownload("m.bin"), f)).toBe(true);
	}, 60_000);

	test("a pass-2 length that differs from pass 1 aborts and restarts as a new session", async () => {
		const core = await segmentCore();
		const real = core.v3SealedLen;
		let calls = 0;
		const spy = vi.spyOn(core, "v3SealedLen").mockImplementation((p) => {
			calls++;
			// The first pass 1 measures a length pass 2 will not reproduce.
			return calls === 1 ? real(p) + 1 : real(p);
		});
		try {
			const f = mixedFile(2000, 0);
			const out = await uploadAttachment(f, "m.bin");
			expect(out.attachment).toMatchObject({ id: "a1" });
			const ids = [...fake.sessions.keys()];
			expect(ids).toHaveLength(2);
			expect(del).toHaveBeenCalledWith(`/attachment-uploads/${ids[0]}`);
			expect(fake.sessions.get(ids[0]!)!.parts.size).toBe(0);
			expect(postRaw).not.toHaveBeenCalled();
		} finally {
			spy.mockRestore();
		}
	});

	test("a length that never reproduces falls back to the server route", async () => {
		const core = await segmentCore();
		const real = core.v3SealedLen;
		const spy = vi.spyOn(core, "v3SealedLen").mockImplementation((p) => real(p) + 1);
		try {
			const out = await uploadAttachment(mixedFile(2000, 0), "m.bin");
			expect(out.attachment).toMatchObject({ id: "srv" });
			expect(fake.sessions.size).toBe(2);
			expect(del).toHaveBeenCalledTimes(2);
		} finally {
			spy.mockRestore();
		}
	});

	test("a v3 target whose index has the wrong length is read by the server", async () => {
		await directUpload(mixedFile(1000, 0), "m.bin");
		const s = [...fake.sessions.values()][0]!;
		s.index = s.index!.subarray(0, -1);
		expect(await (await fetchAttachmentBlob("m.bin")).text()).toBe("server");
		expect(fake.storageCalls.filter((c) => c.method === "GET")).toHaveLength(0);
	});

	test("an item past the index cap is asked for again", async () => {
		await directUpload(mixedFile(1000, 0), "m.bin");
		let n = 0;
		fake.onTarget = () => (++n === 1 ? { targets: [{ retry: true }] } : null);
		expect((await directDownload("m.bin")).size).toBe(1000);
		expect(fake.targetBodies).toHaveLength(2);
	});

	test("503 verify_pending with reason read_busy is retried like verify_pending", async () => {
		await directUpload(mixedFile(1000, 0), "m.bin");
		let n = 0;
		fake.onTarget = () =>
			++n === 1
				? {
						targets: [{ status: 503, code: "verify_pending", reason: "read_busy", retry_after: 0 }],
					}
				: null;
		expect((await fetchAttachmentBlob("m.bin")).size).toBe(1000);
		expect(n).toBe(2);
	});
});

describe("format v2 regression (server lists only [2])", () => {
	beforeEach(() => {
		captureServerFeatures({ features: { direct_attachments: true, attachment_formats: [2] } });
	});

	test("start, parts and reads are v2's", async () => {
		const f = file(2 * PART + 5);
		await uploadAttachment(f, "big.bin", { partSize: PART, batchBytes: 1 });
		const start = fake.starts[0]!;
		expect(Object.keys(start).sort()).toEqual(
			[
				"client_upload_id",
				"file_key",
				"mime_type",
				"mtime",
				"part_sha256",
				"path",
				"size_bytes",
			].sort(),
		);
		const s = [...fake.sessions.values()][0]!;
		expect([...s.parts.values()].map((p) => p.length)).toEqual([
			PART + OVERHEAD,
			PART + OVERHEAD,
			5 + OVERHEAD,
		]);
		expect(await sameBlob(await fetchAttachmentBlob("big.bin"), f)).toBe(true);
		// One GET per segment, exactly its sealed range.
		expect(
			fake.storageCalls.filter((c) => c.method === "GET").map((c) => c.headers.get("Range")),
		).toEqual([
			`bytes=0-${PART + OVERHEAD - 1}`,
			`bytes=${PART + OVERHEAD}-${2 * (PART + OVERHEAD) - 1}`,
			`bytes=${2 * (PART + OVERHEAD)}-${2 * (PART + OVERHEAD) + 5 + OVERHEAD - 1}`,
		]);
	});

	test("no advert at all (an older server) is v2 too", async () => {
		captureServerFeatures({ features: { direct_attachments: true } });
		await directUpload(file(10), "a.bin", { partSize: PART });
		expect(fake.starts[0]).not.toHaveProperty("format");
		expect(fake.starts[0]).toHaveProperty("part_sha256");
	});
});

// The user opens another vault while a file uploads. Every request of the upload
// must still name the vault the file was picked for (#3232).
describe("a vault switch during an upload", () => {
	/** Records the vault of each API request and switches after the n-th. */
	function track(switchAfter: number) {
		const seen: string[] = [];
		for (const call of [post, del, postRaw]) {
			const answer = call.getMockImplementation() as (...a: unknown[]) => unknown;
			call.mockImplementation((...args: unknown[]) => {
				seen.push(`${requestVaultId()} ${args[0]}`);
				if (seen.length === switchAfter) {
					setActiveVaultId("vault-B");
				}
				return answer(...args);
			});
		}
		return seen;
	}
	const elsewhere = (seen: string[]) => seen.filter((r) => !r.startsWith("vault-A "));
	beforeEach(() => setActiveVaultId("vault-A"));
	afterEach(() => setActiveVaultId(null));
	const run = (opts = {}) => {
		const upload = uploadAttachment(file(2 * PART + 5), "big.bin", {
			partSize: PART,
			batchBytes: 1,
			retryMs: 1,
			...opts,
		});
		return upload;
	};

	test("before the first request", async () => {
		const seen = track(0);
		const upload = run();
		setActiveVaultId("vault-B");
		await upload;
		expect(seen.length).toBeGreaterThan(2);
		expect(elsewhere(seen)).toEqual([]);
	});

	test.each([1, 2, 3])("after request %i, through part URLs and complete", async (n) => {
		const seen = track(n);
		await run();
		expect(seen.some((r) => r.includes("part-urls"))).toBe(true);
		expect(seen.at(-1)).toContain("/complete");
		expect(elsewhere(seen)).toEqual([]);
	});

	test("while a lost complete is retried", async () => {
		fake.onComplete = (_s, attempt) => {
			setActiveVaultId("vault-B");
			return attempt === 1 ? Promise.reject(new TypeError("Failed to fetch")) : null;
		};
		const seen = track(0);
		await run().catch(() => undefined);
		expect(seen.filter((r) => r.includes("/complete")).length).toBeGreaterThan(1);
		expect(elsewhere(seen)).toEqual([]);
	});

	test("before the abort and the fallback to the server route", async () => {
		fake.onStart = () => Promise.reject(new TypeError("Failed to fetch"));
		const seen = track(1);
		await run();
		expect(seen.map((r) => r.split(" ")[0])).toEqual(["vault-A", "vault-A", "vault-A"]);
		expect(seen.at(-1)).toContain("/attachments");
	});

	test("a file picked for one vault and started in another", async () => {
		setActiveVaultId("vault-B");
		const seen = track(0);
		await run({ vaultId: "vault-A" });
		expect(elsewhere(seen)).toEqual([]);
	});

	// The mocks take the place of the client, which refuses an aborted request.
	test.each([1, 2, 3])("an account change after request %i sends nothing more", async (n) => {
		const seen = track(0);
		for (const call of [post, del, postRaw]) {
			const answer = call.getMockImplementation() as (...a: unknown[]) => unknown;
			call.mockImplementation(async (...args: unknown[]) => {
				const opts = args.at(-1) as { signal?: AbortSignal } | undefined;
				opts?.signal?.throwIfAborted?.();
				const reply = await answer(...args);
				if (seen.length === n) {
					endAccountWork();
				}
				return reply;
			});
		}
		await expect(run()).rejects.toBeInstanceOf(AccountEndedError);
		expect(seen).toHaveLength(n);
	});
});
