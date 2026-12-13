/**
 * Attachment content format v2 in the web app, run through the real wasm core
 * (src/wasm/engram_core.wasm, built from native/engram_core) plus WebCrypto
 * AES-GCM, against engram_core's own golden vectors
 * (native/engram_core/fixtures/segment_v2.json, read in place: same repo, so
 * no copy can drift). The vectors come from the server's SegmentedCipher, so a
 * seal that matches here opens on the server, and the reverse.
 */
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { beforeAll, describe, expect, test } from "vitest";
import {
	importFileKey,
	openObject,
	openSegment,
	openSegments,
	plaintextDigest,
	sealSegment,
	uuidBytes,
} from "./attachment-segments";
import {
	type SegmentCore,
	SegmentCoreUnavailable,
	segmentCore,
	setSegmentCoreBytes,
} from "./engram-core";

interface Fixture {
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

const root = resolve(__dirname, "../../..");
const fixture: Fixture = JSON.parse(
	readFileSync(resolve(root, "native/engram_core/fixtures/segment_v2.json"), "utf8"),
);
export const wasmBytes = (): Uint8Array<ArrayBuffer> =>
	new Uint8Array(readFileSync(resolve(root, "frontend/src/wasm/engram_core.wasm")));

const hex = (s: string) => Uint8Array.from(s.match(/../g) ?? [], (b) => Number.parseInt(b, 16));
const toHex = (b: Uint8Array) => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
/** Plaintext byte i of the fixture's objects and digests. */
const pattern = (n: number) => Uint8Array.from({ length: n }, (_, i) => i % 251);

let core: SegmentCore;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	core = await segmentCore();
});

describe("constants come from engram_core", () => {
	test("match the fixture", () => {
		expect(core.overhead).toBe(fixture.overhead);
		expect(core.hashChunk).toBe(fixture.hash_chunk);
		expect(core.maxParts).toBe(fixture.max_parts);
		expect(core.partSizeFor(1)).toBe(fixture.part_size);
		expect(toHex(core.aad(new Uint8Array(16), 0, 1).subarray(0, 20))).toBe(fixture.aad_prefix);
	});
});

describe("segments (wasm AAD + WebCrypto AES-GCM)", () => {
	for (const s of fixture.segments) {
		test(s.name, async () => {
			const key = await importFileKey(hex(s.key));
			const up = uuidBytes(s.upload_id);
			expect(toHex(core.aad(up, s.index, s.count))).toBe(s.aad);
			const sealed = hex(s.sealed);
			// AES-GCM is deterministic given the nonce: the server's exact bytes.
			const ours = await sealSegment(core, key, up, s.index, s.count, hex(s.plain), sealed.slice(0, 12));
			expect(toHex(ours)).toBe(s.sealed);
			expect(toHex(await openSegment(core, key, up, s.index, s.count, sealed))).toBe(s.plain);
			// Bound to index, count and upload id.
			await expect(openSegment(core, key, up, s.index, s.count + 1, sealed)).rejects.toThrow();
			if (s.index > 0) {
				await expect(openSegment(core, key, up, s.index - 1, s.count, sealed)).rejects.toThrow();
			}
			const other = up.slice();
			other[15] = (other[15] ?? 0) ^ 1;
			await expect(openSegment(core, key, other, s.index, s.count, sealed)).rejects.toThrow();
		});
	}

	test("an index at or past the count has no AAD", () => {
		expect(() => core.aad(new Uint8Array(16), 1, 1)).toThrow();
		expect(() => core.aad(new Uint8Array(16), 0, 0)).toThrow();
	});
});

describe("objects follow the reader rules", () => {
	for (const o of fixture.objects) {
		test(`${o.name} ${o.ok ? "opens" : "is refused"}`, async () => {
			const layout = core.layout(o.size, o.part_size);
			expect(layout).not.toBeNull();
			const read = async () =>
				openObject(core, await importFileKey(hex(o.key)), uuidBytes(o.upload_id), layout!, hex(o.object));
			if (o.ok) {
				const plain = await read();
				expect(toHex(plain)).toBe(o.plain);
				expect(plain).toEqual(pattern(o.size));
			} else {
				await expect(read()).rejects.toThrow();
			}
		});
	}

	test("a prefix read opens only the first segments", async () => {
		const o = fixture.objects.find((x) => x.name === "short_final")!;
		const layout = core.layout(o.size, o.part_size)!;
		const object = hex(o.object);
		const asked: number[] = [];
		const head = await openSegments(
			core,
			await importFileKey(hex(o.key)),
			uuidBytes(o.upload_id),
			layout,
			async (i) => {
				asked.push(i);
				const at = layout.sealedOffset(i);
				return object.subarray(at, at + layout.sealedLen(i));
			},
			1,
		);
		expect(asked).toEqual([0]);
		expect(head).toEqual(pattern(o.part_size));
	});
});

describe("layouts match the upload rule", () => {
	for (const l of fixture.layouts) {
		test(`${l.size} bytes`, () => {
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
	}

	test("refuses a zero part size and inexact numbers", () => {
		expect(core.layout(1, 0)).toBeNull();
		expect(core.layout(-1, 16)).toBeNull();
		expect(core.layout(0.5, 16)).toBeNull();
		expect(core.layout(2 ** 53 + 2, 16)).toBeNull();
	});
});

describe("plaintext digest (WebCrypto chunk hashes, engram_core framing)", () => {
	for (const d of fixture.digests) {
		test(`${d.size} bytes, ${d.chunk_count} chunks`, async () => {
			const file = new Blob([pattern(d.size)]);
			expect(toHex(await plaintextDigest(core, file))).toBe(d.digest);
		});
	}
});

describe("without the wasm core", () => {
	test("format v2 refuses to run rather than guess", async () => {
		setSegmentCoreBytes(new Uint8Array([0, 1, 2, 3]));
		try {
			await expect(segmentCore()).rejects.toBeInstanceOf(SegmentCoreUnavailable);
		} finally {
			setSegmentCoreBytes(wasmBytes());
		}
	});
});
