/**
 * Format v3's client CPU per 8 MiB segment in wasm (spec 2026-12-16 section 4,
 * "Client CPU"): pass 1 (`v3SealedLen`) and pass 2 (`v3Frame`) for text and
 * for random bytes (media). Skipped by default; run with
 * `ENGRAM_WASM_BENCH=1 bunx vitest run src/lib/engram-core.bench.test.ts`.
 */
import { beforeAll, describe, expect, test } from "vitest";
import { type SegmentCore, segmentCore, setSegmentCoreBytes } from "./engram-core";
import { wasmBytes } from "./engram-core-wasm.test-support";

const SEGMENT = 8 * 1024 * 1024;
const RUNS = 5;

/** Prose-like text: words drawn by a fixed Park-Miller generator, so it
 *  compresses a few times over (under the 32x ratio cap), like real notes. */
function text(): Uint8Array {
	const enc = new TextEncoder();
	const out = new Uint8Array(SEGMENT);
	let seed = 11;
	for (let at = 0; at < SEGMENT; ) {
		seed = (seed * 48_271) % 2_147_483_647;
		const w = enc.encode(`w${(seed % 4000).toString(36)} `);
		out.set(w.subarray(0, Math.min(w.length, SEGMENT - at)), at);
		at += w.length;
	}
	return out;
}

function noise(): Uint8Array {
	const out = new Uint8Array(SEGMENT);
	for (let at = 0; at < SEGMENT; at += 65_536) {
		crypto.getRandomValues(out.subarray(at, at + 65_536));
	}
	return out;
}

/** Median ms of `RUNS` calls. */
function median(f: () => unknown): number {
	const times: number[] = [];
	for (let i = 0; i < RUNS; i++) {
		const t = performance.now();
		f();
		times.push(performance.now() - t);
	}
	return times.sort((a, b) => a - b)[Math.floor(RUNS / 2)]!;
}

describe.skipIf(!process.env.ENGRAM_WASM_BENCH)("v3 wasm bench per 8 MiB segment", () => {
	let core: SegmentCore;
	beforeAll(async () => {
		setSegmentCoreBytes(wasmBytes());
		core = await segmentCore();
	});

	test.each([
		["text", text],
		["random bytes", noise],
	])(
		"%s",
		(name, make) => {
			const plain = make();
			const pass1 = median(() => core.v3SealedLen(plain));
			const pass2 = median(() => core.v3Frame(plain));
			const ratio = core.v3SealedLen(plain) / SEGMENT;
			process.stdout.write(
				`v3 ${name}: pass 1 ${pass1.toFixed(1)} ms, pass 2 ${pass2.toFixed(1)} ms, sealed/plain ${ratio.toFixed(3)}\n`,
			);
			expect(pass1).toBeGreaterThan(0);
		},
		120_000,
	);
});
