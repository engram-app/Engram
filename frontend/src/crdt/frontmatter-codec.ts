// Mirrors the backend Elixir Engram.Notes.Frontmatter. Keep byte-compatible:
// a divergence corrupts notes across web/plugin/backend. The block is written
// by the Rust serializer itself, through engram_core.wasm
// (`frontmatterEmitter`, lib/engram-core.ts); shared vectors in
// frontmatter-codec.vectors.ts pin the parse side. splitFrontmatter is a TS copy
// of the Rust fence rule (native/engram_core/src/frontmatter.rs); the fixture
// table native/engram_core/fixtures/frontmatter_fence.json pins both. (The
// plugin's copy still opens only on LF: a follow-up there.)
import { type Document, isMap, isNode, isScalar, parseDocument, visit } from "yaml";
import type { FrontmatterEmit } from "../lib/engram-core";

const FENCE = "---";
const CLOSE_MID = /\n---[ \t]*\r?\n/;
const CLOSE_EOF = /\n---[ \t]*\r?$/;

function sortDeep(v: unknown): unknown {
	if (Array.isArray(v)) {
		return v.map(sortDeep);
	}
	if (v !== null && typeof v === "object") {
		const entries = Object.entries(v).sort(([a], [b]) => (a < b ? -1 : 1));
		return Object.fromEntries(entries.map(([k, x]) => [k, sortDeep(x)]));
	}
	return v;
}

/** A float's JSON, still a float to the emitter: `1.0` never becomes `1`. */
function floatJson(n: number): string {
	if (!Number.isFinite(n)) {
		return "null";
	}
	const text = Object.is(n, -0) ? "-0" : String(n);
	return /[.e]/.test(text) ? text : `${text}.0`;
}

/** A number the emitter would write with other characters (`01234`, `1.10`,
 *  `+5`) becomes text, its source: for a postcode or a version those are the
 *  value (#3392). Same rule as the backend's `Frontmatter.parse/1`. A key is
 *  always its source, or `1.0` would be named `1`. */
function keepNumbersAsTyped(doc: Document.Parsed, emit: FrontmatterEmit): void {
	const written = (n: bigint | number) =>
		typeof n === "bigint" ? `${n}` : emit(["v"], { v: floatJson(n) }).slice("v: ".length, -1);
	visit(doc, {
		Scalar(at, node) {
			const { value, source } = node;
			if (source === undefined || (typeof value !== "bigint" && typeof value !== "number")) {
				return;
			}
			if (at === "key" || written(value) !== source) {
				node.value = source;
			}
		},
	});
}

/** Whether a map, at any depth, has two keys with one name (`01` and `"01"`):
 *  one of their values would be lost. */
function namesTwice(doc: Document.Parsed): boolean {
	let twice = false;
	visit(doc, {
		Map(_at, { items }) {
			const names = items.map(({ key }) => (isScalar(key) ? String(key.value ?? "") : key));
			twice ||= new Set(names).size !== names.length;
		},
	});
	return twice;
}

/** JSON for a value `parseDocument` read with `intAsBigInt`: an integer is a
 *  bigint (every digit kept), so any `number` here is a float. */
function toJson(v: unknown): string {
	if (typeof v === "bigint") {
		return v.toString();
	}
	if (typeof v === "number") {
		return floatJson(v);
	}
	if (Array.isArray(v)) {
		return `[${v.map(toJson).join(",")}]`;
	}
	if (v !== null && typeof v === "object") {
		return `{${Object.entries(v)
			.map(([k, x]) => `${JSON.stringify(k)}:${toJson(x)}`)
			.join(",")}}`;
	}
	return JSON.stringify(v ?? null);
}

// Length of an opening fence (`---` then LF or CRLF) at the start of `s`, else 0.
function openFence(s: string): number {
	if (s.startsWith(`${FENCE}\r\n`)) {
		return FENCE.length + 2;
	}
	return s.startsWith(`${FENCE}\n`) ? FENCE.length + 1 : 0;
}

/** A top-level key as text. A number, date or boolean key keeps its source
 *  spelling (`1.0` is not renamed to `1`); null for a key that is no scalar. */
export function keyText(key: unknown): string | null {
	if (!isScalar(key)) {
		return null;
	}
	return typeof key.value === "string" ? key.value : (key.source ?? null);
}

/** The order with each key once, at its first position (as the emitter does). */
export function uniqueKeys(order: readonly string[]): string[] {
	return [...new Set(order)];
}

export function splitFrontmatter(raw: string): { fmBlock: string | null; body: string } {
	const start = openFence(raw);
	if (start === 0) {
		return { fmBlock: null, body: raw };
	}
	const rest = raw.slice(start);
	const empty = openFence(rest);
	if (empty > 0) {
		return { fmBlock: "", body: rest.slice(empty) };
	}
	const mid = rest.match(CLOSE_MID);
	if (mid && mid.index !== undefined) {
		const block = `${rest.slice(0, mid.index)}\n`;
		const body = rest.slice(mid.index + mid[0].length);
		return { fmBlock: block, body };
	}
	const eof = rest.match(CLOSE_EOF);
	if (eof && eof.index !== undefined) {
		return { fmBlock: `${rest.slice(0, eof.index)}\n`, body: "" };
	}
	return { fmBlock: null, body: raw };
}

export interface ParsedFrontmatter {
	order: string[];
	values: Record<string, string>;
}

/** The block's keys in source order, read off the YAML document itself, so a
 *  quoted key or one holding a colon keeps its place (a line regex skipped
 *  them, and a key missing from the order is never written). Null when the
 *  block is not a map with scalar keys, or two keys share a name. `emit` says how
 *  a number would be written. */
export function parseFrontmatter(fmBlock: string, emit: FrontmatterEmit): ParsedFrontmatter | null {
	if (fmBlock === "") {
		return { order: [], values: {} };
	}
	const doc = parseDocument(fmBlock, { intAsBigInt: true });
	if (doc.errors.length > 0 || !isMap(doc.contents)) {
		return null;
	}
	keepNumbersAsTyped(doc, emit);
	if (namesTwice(doc)) {
		return null;
	}
	const entries: [string, string][] = [];
	try {
		for (const { key, value } of doc.contents.items) {
			const name = keyText(key);
			if (name === null) {
				return null;
			}
			entries.push([name, toJson(sortDeep(isNode(value) ? value.toJS(doc) : value))]);
		}
	} catch {
		// An alias with no anchor, or one that expands without bound.
		return null;
	}
	const values = Object.fromEntries(entries);
	const order = entries.map(([name]) => name);
	// `1` and `"1"` are two YAML keys but one property name.
	return Object.keys(values).length === order.length ? { order, values } : null;
}

export function projectNote(
	order: string[],
	values: Record<string, string>,
	body: string,
	emit: FrontmatterEmit,
	raws: Record<string, string> = {},
): string {
	const block = emit(order, values, raws);
	return block === "" ? body : `${FENCE}\n${block}${FENCE}\n${body}`;
}
