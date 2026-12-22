import { beforeAll, describe, expect, test } from "vitest";
import { type FrontmatterEmit, frontmatterEmitter, setSegmentCoreBytes } from "../lib/engram-core";
import { coreFixture, wasmBytes } from "../lib/engram-core-wasm.test-support";

// The canonical block's contract, generated from the Rust serializer
// (native/engram_core/src/frontmatter_emit.rs) and asserted by the Rust and
// backend tests too. The web app runs that serializer as wasm, so this pins
// the committed module and the JS side of its ABI.
interface Case {
	name: string;
	order: string[];
	values: Record<string, string>;
	raws?: Record<string, string>;
	block: string;
}
const CASES = coreFixture<Case[]>("frontmatter_canonical.json");

let emit: FrontmatterEmit;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	emit = await frontmatterEmitter();
});

describe("the wasm emitter follows the shared fixture", () => {
	test.each(CASES)("$name", ({ order, values, raws, block }) => {
		expect(emit(order, values, raws ?? {})).toBe(block);
	});

	test("a key with no value of its own is dropped, inherited names included", () => {
		expect(emit(["constructor", "a"], { a: "1" })).toBe("a: 1\n");
	});
});
