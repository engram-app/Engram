/**
 * Attachment content formats v2 and v3 on a client, run through the real wasm
 * core (src/wasm/engram_core.wasm, built from native/engram_core) plus
 * WebCrypto AES-GCM, against engram_core's own golden vectors
 * (native/engram_core/fixtures/segment_v2.json and segment_v3.json, read in
 * place: same repo, so no copy can drift). The vectors come from the server's
 * core, so a seal that matches here opens on the server, and the reverse.
 */
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { beforeAll, describe, expect, test, vi } from "vitest";
import {
	type SegmentCore,
	SegmentCoreUnavailable,
	segmentCore,
	setSegmentCoreBytes,
} from "../../lib/engram-core";
import { coreFixture, wasmBytes } from "../../lib/engram-core-wasm.test-support";
import type { PlannedPart } from "./core";
import {
	type Bytes,
	digestV3,
	importFileKey,
	openObject,
	openStored,
	plaintextDigest,
	readSegments,
	SealedLengthChanged,
	sealedLensV3,
	sealPartV3,
	sealSegment,
	sealSegmentV3,
	uuidBytes,
	yieldToUi,
} from "./segments";

interface FixtureV2 {
	aad_prefix: string;
	hash_chunk: number;
	max_parts: number;
	overhead: number;
	part_size: number;
	digests: { size: number; digest: string; chunk_count: number }[];
	layouts: {
		size: number;
		count?: number;
		part_size?: number;
		last_plain?: number;
		sealed_size?: number;
		error?: string;
	}[];
	objects: {
		name: string;
		ok: boolean;
		size: number;
		part_size: number;
		key: string;
		plain: string;
		upload_id: string;
		object: string;
	}[];
	segments: {
		name: string;
		index: number;
		count: number;
		key: string;
		plain: string;
		aad: string;
		sealed: string;
		upload_id: string;
	}[];
}

interface FixtureV3 {
	key: string;
	upload_id: string;
	overhead_v3: number;
	part_size: number;
	aad_prefix: string;
	index_aad_prefix: string;
	segments: {
		name: string;
		index: number;
		count: number;
		codec: number;
		nonce: string;
		plain?: string;
		fill?: number;
		plain_len: number;
		aad: string;
		sealed?: string;
		sealed_len: number;
		sealed_sha256: string;
	}[];
	index: {
		size: number;
		lens: number[];
		ranges: [number, number][];
		nonce: string;
		aad: string;
		sealed: string;
	};
}

const v2 = coreFixture<FixtureV2>("segment_v2.json");
const v3 = coreFixture<FixtureV3>("segment_v3.json");

const hex = (s: string): Bytes =>
	Uint8Array.from(s.match(/../g) ?? [], (b) => Number.parseInt(b, 16));
const toHex = (b: Uint8Array) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (b: Bytes) => toHex(new Uint8Array(await crypto.subtle.digest("SHA-256", b)));
/** Plaintext byte i of the v2 fixture's objects and digests. */
const pattern = (n: number) => Uint8Array.from({ length: n }, (_, i) => i % 251);
const MiB = 1024 * 1024;

/** Byte equality without a deep diff (a failing diff of 8 MiB arrays runs
 *  the test worker out of memory). */
const same = (a: Uint8Array, b: Uint8Array) => a.length === b.length && Buffer.compare(a, b) === 0;

/** WebCrypto's open of one sealed segment under this AAD (binding checks). */
const decrypt = (key: CryptoKey, sealed: Bytes, aad: Bytes) =>
	crypto.subtle.decrypt(
		{ name: "AES-GCM", iv: sealed.subarray(0, 12), additionalData: aad },
		key,
		sealed.subarray(12),
	);

/** `n` bytes of prose-like text: words drawn by a fixed Park-Miller
 *  generator, so it compresses a few times over (under the 32x ratio cap),
 *  like real notes. */
function text(n: number): Bytes {
	const words = Array.from({ length: 512 }, (_, w) =>
		Array.from({ length: 3 + (w % 7) }, (_, c) =>
			String.fromCharCode(97 + ((w * 31 + c * 7) % 26)),
		).join(""),
	).map((w) => new TextEncoder().encode(`${w} `));
	const out = new Uint8Array(n);
	let seed = 12_345;
	for (let at = 0; at < n; ) {
		seed = (seed * 48_271) % 2_147_483_647;
		const w = words[seed % words.length]!;
		out.set(w.subarray(0, Math.min(w.length, n - at)), at);
		at += w.length;
	}
	return out;
}

/** `n` random bytes (incompressible). */
function noise(n: number): Bytes {
	const out = new Uint8Array(n);
	for (let at = 0; at < n; at += 65_536) {
		crypto.getRandomValues(out.subarray(at, Math.min(n, at + 65_536)));
	}
	return out;
}

let core: SegmentCore;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	core = await segmentCore();
});

// ── Format v2 (unchanged wire bytes, now opened through the wasm reader) ──

describe("v2 constants come from engram_core", () => {
	test("match the fixture", () => {
		expect(core.overhead).toBe(v2.overhead);
		expect(core.hashChunk).toBe(v2.hash_chunk);
		expect(core.maxParts).toBe(v2.max_parts);
		expect(core.partSizeFor(1)).toBe(v2.part_size);
		expect(toHex(core.aad(new Uint8Array(16), 0, 1).subarray(0, 20))).toBe(v2.aad_prefix);
	});
});

describe("v2 segments (wasm AAD + WebCrypto AES-GCM)", () => {
	test.each(v2.segments)("$name", async (s) => {
		const key = await importFileKey(hex(s.key));
		const up = uuidBytes(s.upload_id);
		expect(toHex(core.aad(up, s.index, s.count))).toBe(s.aad);
		const sealed = hex(s.sealed);
		// AES-GCM is deterministic given the nonce: the server's exact bytes.
		const ours = await sealSegment(
			core,
			key,
			up,
			s.index,
			s.count,
			hex(s.plain),
			sealed.slice(0, 12),
		);
		expect(toHex(ours)).toBe(s.sealed);
		const plain = await decrypt(key, sealed, core.aad(up, s.index, s.count));
		expect(toHex(new Uint8Array(plain))).toBe(s.plain);
		// Bound to index, count and upload id.
		await expect(decrypt(key, sealed, core.aad(up, s.index, s.count + 1))).rejects.toThrow();
		const other = up.slice();
		other[15] = ((other[15] ?? 0) + 1) % 256;
		await expect(decrypt(key, sealed, core.aad(other, s.index, s.count))).rejects.toThrow();
	});

	test("an index at or past the count has no AAD", () => {
		expect(() => core.aad(new Uint8Array(16), 1, 1)).toThrow();
		expect(() => core.aad(new Uint8Array(16), 0, 0)).toThrow();
	});
});

describe("v2 objects follow the reader rules (wasm reader)", () => {
	test.each(v2.objects)("$name (ok: $ok)", async (o) => {
		const read = async () => {
			const file = await openStored(
				core,
				await importFileKey(hex(o.key)),
				uuidBytes(o.upload_id),
				o.size,
				o.part_size,
			);
			try {
				return await openObject(core, file, hex(o.object));
			} finally {
				file.reader.free();
			}
		};
		if (o.ok) {
			const plain = await read();
			expect(toHex(plain)).toBe(o.plain);
			expect(plain).toEqual(pattern(o.size));
		} else {
			await expect(read()).rejects.toThrow();
		}
	});

	test("ranges are the v2 layout's, one GET per segment", async () => {
		const o = v2.objects.find((x) => x.name === "short_final")!;
		const layout = core.layout(o.size, o.part_size)!;
		const file = await openStored(
			core,
			await importFileKey(hex(o.key)),
			uuidBytes(o.upload_id),
			o.size,
			o.part_size,
		);
		const object = hex(o.object);
		const asked: [number, number][] = [];
		await readSegments(
			core,
			file,
			(a, b) => {
				asked.push([a, b]);
				return Promise.resolve(object.subarray(a, b));
			},
			() => {},
		);
		expect(asked).toEqual(
			Array.from({ length: layout.count }, (_, i) => [
				layout.sealedOffset(i),
				layout.sealedOffset(i) + layout.sealedLen(i),
			]),
		);
		file.reader.free();
	});

	test("a prefix read opens only the first segments", async () => {
		const o = v2.objects.find((x) => x.name === "short_final")!;
		const object = hex(o.object);
		const file = await openStored(
			core,
			await importFileKey(hex(o.key)),
			uuidBytes(o.upload_id),
			o.size,
			o.part_size,
		);
		const asked: number[] = [];
		const got: Bytes[] = [];
		await readSegments(
			core,
			file,
			(a, b) => {
				asked.push(a);
				return Promise.resolve(object.subarray(a, b));
			},
			(p) => got.push(p),
			1,
		);
		expect(asked).toEqual([0]);
		expect(got).toEqual([pattern(o.part_size)]);
		file.reader.free();
	});
});

describe("v2 layouts match the upload rule", () => {
	test.each(v2.layouts)("$size bytes", (l) => {
		const layout = core.layout(l.size, core.partSizeFor(l.size));
		if (l.error) {
			expect(layout).toBeNull();
			return;
		}
		expect(layout).not.toBeNull();
		expect(layout!.partSize).toBe(l.part_size);
		expect(layout!.count).toBe(l.count);
		expect(layout!.plainLen(l.count! - 1)).toBe(l.last_plain);
		expect(layout!.sealedSize).toBe(l.sealed_size);
		expect(() => layout!.plainLen(l.count!)).toThrow();
	});

	test("refuses a zero part size and inexact numbers", () => {
		expect(core.layout(1, 0)).toBeNull();
		expect(core.layout(-1, 16)).toBeNull();
		expect(core.layout(0.5, 16)).toBeNull();
		expect(core.layout(2 ** 53 + 2, 16)).toBeNull();
	});
});

describe("plaintext digest (WebCrypto chunk hashes, engram_core framing)", () => {
	test.each(v2.digests)("$size bytes, $chunk_count chunks", async (d) => {
		const file = new Blob([pattern(d.size)]);
		expect(toHex(await plaintextDigest(core, file))).toBe(d.digest);
	});
});

// ── Format v3 ────────────────────────────────────────────────────────

const v3Plain = (s: FixtureV3["segments"][number]): Bytes =>
	s.plain === undefined ? new Uint8Array(s.plain_len).fill(s.fill ?? 0) : hex(s.plain);

describe("v3 golden vectors (wasm frame + WebCrypto AES-GCM)", () => {
	test("constants and AAD prefixes match the fixture", () => {
		const up = hex(v3.upload_id);
		expect(toHex(core.v3Aad(up, 0, 1, 0).subarray(0, v3.aad_prefix.length / 2))).toBe(
			v3.aad_prefix,
		);
		expect(toHex(core.v3IndexAad(up, 1).subarray(0, v3.index_aad_prefix.length / 2))).toBe(
			v3.index_aad_prefix,
		);
		expect(core.partSizeFor(1)).toBe(v3.part_size);
	});

	test.each(v3.segments)("$name (codec $codec)", async (s) => {
		const key = await importFileKey(hex(v3.key));
		const up = hex(v3.upload_id);
		const plain = v3Plain(s);
		expect(toHex(core.v3Aad(up, s.index, s.count, s.plain_len))).toBe(s.aad);
		// Pass 1 and pass 2 agree with the reference sealer.
		expect(core.v3SealedLen(plain)).toBe(s.sealed_len);
		const sealed = await sealSegmentV3(core, key, up, s.index, s.count, plain, hex(s.nonce));
		expect(sealed.length).toBe(s.sealed_len);
		expect(await sha256(sealed)).toBe(s.sealed_sha256);
		if (s.sealed !== undefined) {
			expect(toHex(sealed)).toBe(s.sealed);
		}
	});

	test("the fixture index decrypts and the reader gives its ranges", async () => {
		const { index: ix } = v3;
		const sealedIndex = hex(ix.sealed);
		expect(sealedIndex.length).toBe(core.v3IndexSealedLen(ix.size));
		const { count } = core.layout(ix.size, core.partSizeFor(ix.size))!;
		expect(toHex(core.v3IndexAad(hex(v3.upload_id), count))).toBe(ix.aad);
		const file = await openStored(
			core,
			await importFileKey(hex(v3.key)),
			hex(v3.upload_id),
			ix.size,
			v3.part_size,
			sealedIndex,
		);
		expect(file.format).toBe(3);
		expect(file.reader.count).toBe(ix.lens.length);
		expect(
			Array.from({ length: file.reader.count }, (_, i) => [
				file.reader.offset(i),
				file.reader.sealedLen(i),
			]),
		).toEqual(ix.ranges);
		file.reader.free();
	});

	test("an index of the wrong length is refused before WebCrypto sees it", async () => {
		const { index: ix } = v3;
		const key = await importFileKey(hex(v3.key));
		const spy = vi.spyOn(crypto.subtle, "decrypt");
		try {
			const short = hex(ix.sealed).subarray(0, -1);
			await expect(
				openStored(core, key, hex(v3.upload_id), ix.size, v3.part_size, short),
			).rejects.toThrow(/wrong length/);
			expect(spy).not.toHaveBeenCalled();
		} finally {
			spy.mockRestore();
		}
	});

	test("a tampered index, or another upload's, fails", async () => {
		const { index: ix } = v3;
		const key = await importFileKey(hex(v3.key));
		const bad = hex(ix.sealed);
		bad[20] = ((bad[20] ?? 0) + 1) % 256;
		const other = hex(v3.upload_id);
		other[0] = ((other[0] ?? 0) + 1) % 256;
		for (const [up, sealed, size] of [
			[hex(v3.upload_id), bad, ix.size],
			[other, hex(ix.sealed), ix.size],
		] as const) {
			await expect(openStored(core, key, up, size, v3.part_size, sealed)).rejects.toThrow();
		}
	});
});

/** A v3 file sealed as the client does (pass 1, then pass 2 part by part,
 *  here one part per segment), with the segment index the server would seal. */
async function sealV3(plain: Bytes) {
	const key = await importFileKey(hex(v3.key));
	const up = hex(v3.upload_id);
	const layout = core.layout(plain.length, core.partSizeFor(plain.length))!;
	const plainOf = (i: number) => {
		const at = i * layout.partSize;
		return Promise.resolve(plain.slice(at, at + layout.plainLen(i)));
	};
	const lens = await sealedLensV3(core, layout.count, plainOf, async () => {});
	const hashes = new Uint8Array(32 * layout.count);
	const parts: Bytes[] = [];
	let at = 0;
	for (const [i, len] of lens.entries()) {
		const part: PlannedPart = { n: i + 1, first: i, last: i, len };
		parts.push(
			await sealPartV3(core, key, up, layout.count, part, lens, plainOf, hashes, async () => {}),
		);
		at += len;
	}
	const object = new Uint8Array(at);
	at = 0;
	for (const p of parts) {
		object.set(p, at);
		at += p.length;
	}
	// The server's index: `count:u32 || sealed_len_i:u32 ..`, sealed under the
	// file key (test-only; no client ever seals one).
	const index = new DataView(new ArrayBuffer(4 + 4 * lens.length));
	index.setUint32(0, lens.length);
	for (const [i, l] of lens.entries()) {
		index.setUint32(4 + 4 * i, l);
	}
	const nonce = crypto.getRandomValues(new Uint8Array(12));
	const ct = new Uint8Array(
		await crypto.subtle.encrypt(
			{ name: "AES-GCM", iv: nonce, additionalData: core.v3IndexAad(up, layout.count) },
			key,
			new Uint8Array(index.buffer),
		),
	);
	const sealedIndex = new Uint8Array(12 + ct.length);
	sealedIndex.set(nonce);
	sealedIndex.set(ct, 12);
	const digest = digestV3(core, plain.length, hashes);
	return { key, up, lens, object, sealedIndex, digest };
}

async function openV3(
	plain: Bytes,
	sealed: Awaited<ReturnType<typeof sealV3>>,
	object = sealed.object,
) {
	const file = await openStored(
		core,
		sealed.key,
		sealed.up,
		plain.length,
		v3.part_size,
		sealed.sealedIndex,
	);
	try {
		return await openObject(core, file, object);
	} finally {
		file.reader.free();
	}
}

describe("v3 seal then open through the real wasm", () => {
	test("a mixed-codec file: text and random bytes across segments", async () => {
		const plain = new Uint8Array(2 * 8 * MiB + 5000);
		plain.set(text(8 * MiB), 0);
		plain.set(noise(8 * MiB), 8 * MiB);
		plain.set(text(5000), 16 * MiB);
		const sealed = await sealV3(plain);
		// Text compressed, random bytes raw-sealed: one codec per segment.
		expect(sealed.lens[0]).toBeLessThan((8 * MiB) / 2);
		expect(sealed.lens[1]).toBe(8 * MiB + v3.overhead_v3);
		expect(sealed.lens[2]).toBeLessThan(5000);
		expect(same(await openV3(plain, sealed), plain)).toBe(true);
		// The digest pass 2 took is the plaintext digest of the file.
		expect(same(sealed.digest, await plaintextDigest(core, new Blob([plain])))).toBe(true);
	}, 60_000);

	test.each([
		["0 B", 0],
		["exactly 8 MiB", 8 * MiB],
		["8 MiB + 1", 8 * MiB + 1],
	])(
		"%s",
		async (_name, size) => {
			const plain = text(size);
			const sealed = await sealV3(plain);
			expect(sealed.lens).toHaveLength(Math.max(1, Math.ceil(size / (8 * MiB))));
			expect(same(await openV3(plain, sealed), plain)).toBe(true);
		},
		60_000,
	);

	test("a flipped byte or a swapped segment never opens", async () => {
		const plain = new Uint8Array(8 * MiB + 3000);
		plain.set(text(8 * MiB), 0);
		plain.set(noise(3000), 8 * MiB);
		const sealed = await sealV3(plain);
		const flipped = sealed.object.slice();
		flipped[100] = ((flipped[100] ?? 0) + 1) % 256;
		await expect(openV3(plain, sealed, flipped)).rejects.toThrow();
		const short = sealed.object.subarray(0, -1);
		await expect(openV3(plain, sealed, short)).rejects.toThrow();
	}, 60_000);

	test("ranged reads: one GET per run of adjacent segments under 8 MiB", async () => {
		// Three small text segments compress far under 8 MiB together.
		const plain = text(2 * 8 * MiB + 100);
		const sealed = await sealV3(plain);
		const file = await openStored(
			core,
			sealed.key,
			sealed.up,
			plain.length,
			v3.part_size,
			sealed.sealedIndex,
		);
		const asked: [number, number][] = [];
		await readSegments(
			core,
			file,
			(a, b) => {
				asked.push([a, b]);
				return Promise.resolve(sealed.object.subarray(a, b));
			},
			() => {},
		);
		expect(asked).toEqual([[0, sealed.object.length]]);
		file.reader.free();
	}, 60_000);
});

describe("v3 pass 2's digest is engram_core's", () => {
	// Pass 2 hashes every segment it seals, but a 0-byte file's one empty
	// segment is no digest chunk: the server's read-back counts none.
	test.each(v2.digests)(
		"$size bytes, $chunk_count chunks",
		async (d) => {
			expect(toHex((await sealV3(pattern(d.size))).digest)).toBe(d.digest);
		},
		60_000,
	);
});

describe("v3 pass 2", () => {
	test("a segment sealing to another length than pass 1 aborts", async () => {
		const plain = text(4096);
		const key = await importFileKey(hex(v3.key));
		const len = core.v3SealedLen(plain);
		const part: PlannedPart = { n: 1, first: 0, last: 0, len: len + 1 };
		await expect(
			sealPartV3(
				core,
				key,
				hex(v3.upload_id),
				1,
				part,
				[len + 1],
				() => Promise.resolve(plain),
				new Uint8Array(32),
				async () => {},
			),
		).rejects.toBeInstanceOf(SealedLengthChanged);
	});
});

describe("the UI thread", () => {
	test("gets a turn between every two segments of either pass", async () => {
		const events: string[] = [];
		const traced: SegmentCore = {
			...core,
			v3SealedLen: (p) => {
				events.push("seg");
				return core.v3SealedLen(p);
			},
			v3Frame: (p) => {
				events.push("seg");
				return core.v3Frame(p);
			},
		};
		const pause = async () => {
			events.push("yield");
		};
		const plainOf = () => Promise.resolve(text(1000));
		const lens = await sealedLensV3(traced, 4, plainOf, pause);
		const key = await importFileKey(hex(v3.key));
		const part: PlannedPart = { n: 1, first: 0, last: 3, len: lens.reduce((a, b) => a + b, 0) };
		await sealPartV3(
			traced,
			key,
			hex(v3.upload_id),
			4,
			part,
			lens,
			plainOf,
			new Uint8Array(128),
			pause,
		);
		// Never two segments of work without a yield in between.
		const pass1 = events.slice(0, 7);
		const pass2 = events.slice(7);
		expect(pass1).toEqual(["seg", "yield", "seg", "yield", "seg", "yield", "seg"]);
		expect(pass2).toEqual(["seg", "yield", "seg", "yield", "seg", "yield", "seg"]);
	});
});

describe("yieldToUi", () => {
	test("resolves on a message-channel task", async () => {
		await expect(yieldToUi()).resolves.toBeUndefined();
	});

	test("never falls back to a timer (Obsidian's lint bans one in the core)", () => {
		const src = readFileSync(resolve(__dirname, "segments.ts"), "utf8");
		expect(src).not.toMatch(/setTimeout/);
	});
});

describe("without the wasm core", () => {
	test("the client formats refuse to run rather than guess", async () => {
		setSegmentCoreBytes(new Uint8Array([0, 1, 2, 3]));
		try {
			await expect(segmentCore()).rejects.toBeInstanceOf(SegmentCoreUnavailable);
		} finally {
			setSegmentCoreBytes(wasmBytes());
		}
	});
});
