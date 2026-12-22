import { beforeAll, describe, expect, test } from "vitest";
import { type FrontmatterEmit, frontmatterEmitter, setSegmentCoreBytes } from "../lib/engram-core";
import { wasmBytes } from "../lib/engram-core-wasm.test-support";
import { parseFrontmatter, projectNote, splitFrontmatter } from "./frontmatter-codec";
import { VECTORS } from "./frontmatter-codec.vectors";

let emit: FrontmatterEmit;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	emit = await frontmatterEmitter();
});

const project = (order: string[], values: Record<string, string>, body: string) =>
	projectNote(order, values, body, emit);

describe("frontmatter-codec vectors", () => {
	for (const v of VECTORS) {
		test(`split+parse: ${v.name}`, () => {
			const { fmBlock, body } = splitFrontmatter(v.markdown);
			expect(body).toBe(v.body);
			const parsed = fmBlock === null ? { order: [], values: {} } : parseFrontmatter(fmBlock);
			expect(parsed).not.toBeNull();
			expect(parsed?.order).toEqual(v.order);
			expect(parsed?.values).toEqual(v.values);
		});

		test(`round-trip re-projects stable order: ${v.name}`, () => {
			const { fmBlock, body } = splitFrontmatter(v.markdown);
			const parsed = fmBlock === null ? { order: [], values: {} } : parseFrontmatter(fmBlock);
			expect(parsed).not.toBeNull();
			const projected = project(parsed!.order, parsed!.values, body);
			// Re-splitting the projection yields the same structured form (idempotent).
			const again = splitFrontmatter(projected);
			const reparsed =
				again.fmBlock === null ? { order: [], values: {} } : parseFrontmatter(again.fmBlock);
			expect(reparsed?.order).toEqual(v.order);
			expect(reparsed?.values).toEqual(v.values);
			expect(again.body).toBe(v.body);
		});
	}

	test("the emitter re-renders a degraded key verbatim from raws", () => {
		const out = emit(["good", "bad"], { good: JSON.stringify("x") }, { bad: "bad: [unclosed\n" });
		expect(out).toContain("bad: [unclosed\n");
		expect(out).toContain("good:");
	});

	test("parseFrontmatter returns null on invalid YAML", () => {
		expect(parseFrontmatter("a: [unclosed\n")).toBeNull();
	});

	test.each([
		["a quoted key", '"yes": 1\na: 2\n', ["yes", "a"], { yes: "1", a: "2" }],
		["a key with a colon", 'a:b: 1\n"c: d": 2\n', ["a:b", "c: d"], { "a:b": "1", "c: d": "2" }],
		["a space before the colon", "my key : 3\n", ["my key"], { "my key": "3" }],
		["a quoted key on CRLF", '"b": 2\r\na: 1\r\n', ["b", "a"], { b: "2", a: "1" }],
		["a block with a BOM", "\uFEFFa: 1\n", ["a"], { a: "1" }],
		["number keys, spelling kept", "2: x\n1.0: y\n", ["2", "1.0"], { "2": '"x"', "1.0": '"y"' }],
		["a key: line inside a string", "a: |\n  b: 1\nb: 2\n", ["a", "b"], { a: '"b: 1\\n"', b: "2" }],
		["a whole float", "a: 1.0\nb: -0.0\n", ["a", "b"], { a: "1.0", b: "-0.0" }],
		["a long integer", "a: 12345678901234567890\n", ["a"], { a: "12345678901234567890" }],
		["nested numbers", "a: {z: [1, 2.0], b: 3}\n", ["a"], { a: '{"b":3,"z":[1,2.0]}' }],
	])("reads %s", (_name, block, order, values) => {
		expect(parseFrontmatter(block)).toEqual({ order, values });
	});

	test.each([
		["a repeated key", "a: 1\na: 2\n"],
		["a key that is not a scalar", "[a, b]: 1\n"],
		["one name spelled as two keys", '1: x\n"1": y\n'],
		["an alias with no anchor", "a: *nope\n"],
	])("refuses %s rather than lose one", (_name, block) => {
		expect(parseFrontmatter(block)).toBeNull();
	});
});
