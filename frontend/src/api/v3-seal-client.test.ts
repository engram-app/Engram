/**
 * v3 sealing off the UI thread: the page's client (v3-seal-client.ts) against
 * the real worker side (`serveSeal`) behind a Worker shim that clones every
 * message and honours transfer lists, both sides on the real wasm core.
 */
import { afterEach, beforeAll, describe, expect, test, vi } from "vitest";
import { type SegmentCore, segmentCore, setSegmentCoreBytes } from "../lib/engram-core";
import { wasmBytes } from "../lib/engram-core-wasm.test-support";
import type { PlannedPart } from "./direct-transfer-core/core";
import { SealedLengthChanged } from "./direct-transfer-core/segments";
import { runSeal } from "./v3-seal";
import {
	STALL_BASE_MS,
	STALL_MIN_BYTES_PER_MS,
	sealedLensOff,
	sealPartOff,
	setSealWorkerFactory,
} from "./v3-seal-client";
import { FakeSealWorker } from "./v3-seal-worker.test-support";

const { warns } = vi.hoisted(() => ({ warns: [] as string[] }));
vi.mock("../observability/remote-log", () => ({
	rlog: () => ({
		info: () => {},
		warn: (_c: string, m: string) => warns.push(m),
		error: () => {},
	}),
}));

const MiB = 1024 * 1024;
let core: SegmentCore;

beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	core = await segmentCore();
});

afterEach(() => {
	warns.length = 0;
	setSealWorkerFactory();
	vi.restoreAllMocks();
	vi.useRealTimers();
});

/** Prose-like text: compresses, so v3 frames it with zstd. */
function text(n: number): Uint8Array<ArrayBuffer> {
	const out = new Uint8Array(n);
	const enc = new TextEncoder();
	let seed = 7;
	for (let at = 0; at < n; ) {
		seed = (seed * 48_271) % 2_147_483_647;
		const w = enc.encode(`w${(seed % 700).toString(36)} `);
		out.set(w.subarray(0, Math.min(w.length, n - at)), at);
		at += w.length;
	}
	return out;
}

/** A worker core that counts the segments it framed, apart from the page's. */
function workerCore() {
	const counted = { frames: 0 };
	const { v3SealedLen, v3Frame } = core;
	const c: SegmentCore = {
		...core,
		v3SealedLen: (p) => {
			counted.frames++;
			return v3SealedLen(p);
		},
		v3Frame: (p) => {
			counted.frames++;
			return v3Frame(p);
		},
	};
	return { counted, load: () => Promise.resolve(c) };
}

/** Installs a shim worker; returns it (once made) and how often one was made. */
function installWorker(load: () => Promise<SegmentCore>) {
	const made: FakeSealWorker[] = [];
	setSealWorkerFactory(() => {
		const w = new FakeSealWorker(load);
		made.push(w);
		return w;
	});
	return made;
}

const key = () =>
	crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);

const sha = async (b: Uint8Array<ArrayBuffer>) =>
	new Uint8Array(await crypto.subtle.digest("SHA-256", b));

describe("v3 sealing in a module worker", () => {
	test("both passes run in the worker, and the sealed bytes come back transferred", async () => {
		const plain = text(8 * MiB + 3000);
		const file = new Blob([plain]);
		const { counted, load } = workerCore();
		const made = installWorker(load);
		const onPage = vi.spyOn(core, "v3Frame");
		const onPageLen = vi.spyOn(core, "v3SealedLen");

		const lens = await sealedLensOff(core, file);
		expect(lens).toEqual(await runSeal(core, { op: "lens", file }, async () => {}));
		onPageLen.mockClear();

		const part: PlannedPart = { n: 1, first: 0, last: 1, len: lens[0]! + lens[1]! };
		const out = await sealPartOff(core, {
			file,
			key: await key(),
			uploadId: new Uint8Array(16),
			part,
			sealedLens: lens,
		});
		expect(out.sealed.length).toBe(part.len);
		// The part's two segment hashes, in order.
		expect(out.hashes).toEqual(
			new Uint8Array([
				...(await sha(plain.slice(0, 8 * MiB))),
				...(await sha(plain.slice(8 * MiB))),
			]),
		);
		expect(made).toHaveLength(1);
		expect(counted.frames).toBe(4);
		expect(onPage).not.toHaveBeenCalled();
		expect(onPageLen).not.toHaveBeenCalled();
		// The worker moved the sealed part and its hashes, never copied them.
		expect(made[0]!.transferred.at(-1)).toHaveLength(2);
	}, 60_000);

	test("the worker's sealed part opens to the page's exact frames", async () => {
		// Nonces are random, so ciphertexts differ by design: compare what the
		// AES-GCM layer opens to (the codec frame) under each segment's AAD.
		installWorker(workerCore().load);
		const file = new Blob([text(8 * MiB + 5000)]);
		const k = await key();
		const uploadId = crypto.getRandomValues(new Uint8Array(16));
		const lens = await sealedLensOff(core, file);
		const part: PlannedPart = { n: 1, first: 0, last: 1, len: lens[0]! + lens[1]! };
		const req = { file, key: k, uploadId, part, sealedLens: lens };
		const off = await sealPartOff(core, req);
		const onPage = (await runSeal(core, { op: "part", ...req }, async () => {})) as {
			sealed: Uint8Array<ArrayBuffer>;
			hashes: Uint8Array<ArrayBuffer>;
		};
		const layout = core.layout(file.size, core.partSizeFor(file.size))!;
		const frames = async (sealed: Uint8Array<ArrayBuffer>) => {
			const out: Uint8Array<ArrayBuffer>[] = [];
			for (let i = 0, at = 0; i < 2; at += lens[i]!, i++) {
				const seg = sealed.subarray(at, at + lens[i]!);
				const aad = core.v3Aad(uploadId, i, layout.count, layout.plainLen(i));
				const body = await crypto.subtle.decrypt(
					{ name: "AES-GCM", iv: seg.slice(0, 12), additionalData: aad },
					k,
					seg.slice(12),
				);
				out.push(await sha(new Uint8Array(body)));
			}
			return out;
		};
		expect(off.sealed.length).toBe(onPage.sealed.length);
		expect(await frames(off.sealed as Uint8Array<ArrayBuffer>)).toEqual(
			await frames(onPage.sealed),
		);
		expect(off.hashes).toEqual(onPage.hashes);
	}, 60_000);

	test("a segment sealing to another length reaches the page as SealedLengthChanged", async () => {
		installWorker(workerCore().load);
		const file = new Blob([text(4096)]);
		const [len] = await sealedLensOff(core, file);
		const err = await sealPartOff(core, {
			file,
			key: await key(),
			uploadId: new Uint8Array(16),
			part: { n: 1, first: 0, last: 0, len: len! + 1 },
			sealedLens: [len! + 1],
		}).catch((e: unknown) => e);
		expect(err).toBeInstanceOf(SealedLengthChanged);
		expect((err as SealedLengthChanged).index).toBe(0);
	});

	test("one worker serves every request, and stops after 30 s idle", async () => {
		const made = installWorker(workerCore().load);
		const file = new Blob([text(1000)]);
		await sealedLensOff(core, file);
		await sealedLensOff(core, file);
		expect(made).toHaveLength(1);
		vi.useFakeTimers();
		await sealedLensOff(core, file);
		vi.advanceTimersByTime(29_999);
		expect(made[0]!.terminated).toBe(false);
		vi.advanceTimersByTime(1);
		expect(made[0]!.terminated).toBe(true);
	});
});

describe("on the page when a worker cannot run", () => {
	test("no Worker: the page seals, yielding between segments", async () => {
		setSealWorkerFactory(() => null);
		const onPage = vi.spyOn(core, "v3SealedLen");
		const lens = await sealedLensOff(core, new Blob([text(1000)]));
		expect(lens).toHaveLength(1);
		expect(onPage).toHaveBeenCalledTimes(1);
	});

	// The upload widget: its sandbox cannot load a worker, so nothing is broken.
	test("page sealing by choice (null) is not logged as a broken worker", async () => {
		setSealWorkerFactory(null);
		expect(await sealedLensOff(core, new Blob([text(1000)]))).toHaveLength(1);
		expect(warns).toEqual([]);
	});

	test("a worker without its wasm core: the page seals, and no worker is tried again", async () => {
		const made = installWorker(() => Promise.reject(new Error("CSP")));
		const onPage = vi.spyOn(core, "v3SealedLen");
		const file = new Blob([text(1000)]);
		expect(await sealedLensOff(core, file)).toHaveLength(1);
		expect(await sealedLensOff(core, file)).toHaveLength(1);
		expect(made).toHaveLength(1);
		expect(made[0]!.terminated).toBe(true);
		expect(onPage).toHaveBeenCalledTimes(2);
	});

	test("a worker that fails to start: the request it held seals on the page", async () => {
		let w: FakeSealWorker | undefined;
		setSealWorkerFactory(() => {
			w = new FakeSealWorker(() => new Promise(() => {}));
			return w;
		});
		const pending = sealedLensOff(core, new Blob([text(1000)]));
		w!.onerror?.(new ErrorEvent("error"));
		expect(await pending).toHaveLength(1);
		expect(w!.terminated).toBe(true);
	});

	test("every fallback to the page is logged, once", async () => {
		installWorker(() => Promise.reject(new Error("CSP")));
		const file = new Blob([text(1000)]);
		await sealedLensOff(core, file);
		await sealedLensOff(core, file);
		expect(warns).toHaveLength(1);
		expect(warns[0]).toMatch(/v3 seal worker unavailable.*core_unavailable/);
	});

	test("a worker that errors is logged with its reason", async () => {
		let w: FakeSealWorker | undefined;
		setSealWorkerFactory(() => {
			w = new FakeSealWorker(() => new Promise(() => {}));
			return w;
		});
		const pending = sealedLensOff(core, new Blob([text(1000)]));
		w!.onerror?.(new ErrorEvent("error", { message: "boom" }));
		await pending;
		expect(warns).toEqual([expect.stringMatching(/reason=error.*boom/)]);
	});

	test("a worker that cannot take the request: the page seals it, nothing leaks", async () => {
		let w: FakeSealWorker | undefined;
		setSealWorkerFactory(() => {
			w = new FakeSealWorker(workerCore().load);
			w.postMessage = () => {
				throw new DOMException("no clone", "DataCloneError");
			};
			return w;
		});
		expect(await sealedLensOff(core, new Blob([text(1000)]))).toHaveLength(1);
		expect(w!.terminated).toBe(true);
		expect(warns).toEqual([expect.stringMatching(/reason=post.*DataCloneError/)]);
	});

	test("a worker that dies without a word: the page seals once its budget runs out", async () => {
		// A browser can kill a worker (out of memory) without an error event.
		const made = installWorker(() => new Promise(() => {}));
		vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
		const file = new Blob([text(1000)]);
		let done: number[] | undefined;
		const pending = sealedLensOff(core, file).then((v) => {
			done = v;
		});
		await vi.advanceTimersByTimeAsync(STALL_BASE_MS - 1);
		expect(done).toBeUndefined();
		expect(made[0]!.terminated).toBe(false);
		await vi.advanceTimersByTimeAsync(1 + Math.ceil(file.size / STALL_MIN_BYTES_PER_MS));
		await pending;
		expect(done).toHaveLength(1);
		expect(made[0]!.terminated).toBe(true);
		expect(warns).toEqual([expect.stringMatching(/reason=stalled/)]);
		// Later requests skip the dead worker.
		expect(await sealedLensOff(core, file)).toHaveLength(1);
		expect(made).toHaveLength(1);
	});

	test("a big request gets a budget that grows with its bytes", async () => {
		const made = installWorker(() => new Promise(() => {}));
		vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
		const file = new Blob([new Uint8Array(64 * MiB)]);
		sealedLensOff(core, file).catch(() => {});
		await vi.advanceTimersByTimeAsync(STALL_BASE_MS + (64 * MiB) / STALL_MIN_BYTES_PER_MS - 1);
		expect(made[0]!.terminated).toBe(false);
	});

	test("a reply that cannot be read back: the held request seals on the page", async () => {
		let w: FakeSealWorker | undefined;
		setSealWorkerFactory(() => {
			w = new FakeSealWorker(() => new Promise(() => {}));
			return w;
		});
		const pending = sealedLensOff(core, new Blob([text(1000)]));
		w!.onmessageerror?.(new MessageEvent("messageerror"));
		expect(await pending).toHaveLength(1);
		expect(w!.terminated).toBe(true);
		expect(warns).toEqual([expect.stringMatching(/reason=messageerror/)]);
	});
});
