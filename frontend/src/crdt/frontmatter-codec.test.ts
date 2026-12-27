import { beforeAll, describe, expect, test } from "vitest";
import { type FrontmatterEmit, frontmatterEmitter, setSegmentCoreBytes } from "../lib/engram-core";
import { wasmBytes } from "../lib/engram-core-wasm.test-support";
import { parseFrontmatter as parseWith, projectNote, splitFrontmatter } from "./frontmatter-codec";
import { VECTORS } from "./frontmatter-codec.vectors";

let emit: FrontmatterEmit;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	emit = await frontmatterEmitter();
});

const project = (order: string[], values: Record<string, string>, body: string) =>
	projectNote(order, values, body, emit);

const parseFrontmatter = (block: string) => parseWith(block, emit);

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

	// The backend's list: test/engram/notes/frontmatter_test.exs.
	test.each([
		"01234",
		"0044123",
		"007",
		"-0",
		"+5",
		"1.10",
		"4.50",
		"1.00",
		"-2.50",
		"1e3",
		".5",
		"5.",
		"0x1F",
		"0o17",
		"1000.0",
		"3.14159265358979323846",
		"00000000000000000000123",
	])("a number typed as %s keeps every character", (typed) => {
		for (const [block, want] of [
			[`v: ${typed}\n`, typed],
			[`v: ${typed} # c\n`, typed],
			[`v: [${typed}, x]\n`, [typed, "x"]],
			[`v:\n  - ${typed}\n`, [typed]],
			[`v: {n: ${typed}}\n`, { n: typed }],
			[`v:\n  ${typed}: x\n`, { [typed]: "x" }],
		] as const) {
			const parsed = parseFrontmatter(block);
			expect(JSON.parse(parsed?.values.v ?? "null")).toEqual(want);
			// And on every later save.
			expect(parseFrontmatter(emit(["v"], parsed!.values, {}))).toEqual(parsed);
		}
	});

	test.each(["0", "7", "-12", "1.5", "-1.5", "1.0", "0.25", "1.0e3", "12345678901234567890"])(
		"%s, a number we write as typed, stays a number",
		(typed) => {
			const values = parseFrontmatter(`v: ${typed}\n`)?.values ?? {};
			expect(JSON.parse(values.v ?? "null")).toBe(Number(typed));
			expect(emit(["v"], values, {})).toBe(`v: ${typed}\n`);
		},
	);

	test("reads back every float the emitter writes as that float", () => {
		const floats = [
			0,
			-0,
			0.1,
			1e-7,
			123_456.789,
			1e15,
			2 ** 53,
			2 ** 53 - 1,
			1e21,
			5e-324,
			1.7e308,
		];
		for (let i = 1; i <= 500; i++) {
			// Spread over the magnitudes, the same on every run.
			floats.push((Math.sin(i) * 10 ** ((i % 60) - 30)) / 7);
			floats.push(Math.round(Math.sin(i) * 10 ** (i % 18)));
		}
		for (const n of floats) {
			// `e0` makes a whole number a float to the emitter.
			const json = /[.e]/.test(String(n)) ? String(n) : `${Object.is(n, -0) ? "-0" : n}e0`;
			const block = emit(["v"], { v: json }, {});
			const read = parseFrontmatter(block)?.values ?? {};
			expect(emit(["v"], read, {})).toBe(block);
			expect(JSON.parse(read.v ?? "null")).toBe(n);
		}
	});

	test.each(["1.0", "0.0", "1.0e3", "7"])("a nested key typed %s keeps its characters", (key) => {
		expect(parseFrontmatter(`v:\n  ${key}: x\n`)?.values.v).toBe(JSON.stringify({ [key]: "x" }));
	});

	test("nested keys 1.0 and 1 are two", () => {
		expect(parseFrontmatter("v:\n  1.0: first\n  1: other\n")?.values.v).toBe(
			'{"1":"other","1.0":"first"}',
		);
	});

	test.each([
		["a repeated key", "a: 1\na: 2\n"],
		["a key that is not a scalar", "[a, b]: 1\n"],
		["one name spelled as two keys", '1: x\n"1": y\n'],
		["an alias with no anchor", "a: *nope\n"],
		["a nested number key beside its quoted twin", 'v:\n  01: a\n  "01": b\n'],
		["the same in a list", "v:\n  - {1.10: a, '1.10': b}\n"],
	])("refuses %s rather than lose one", (_name, block) => {
		expect(parseFrontmatter(block)).toBeNull();
	});
});
