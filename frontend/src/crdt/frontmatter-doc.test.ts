import { beforeAll, describe, expect, test } from "vitest";
import * as Y from "yjs";
import { type FrontmatterEmit, frontmatterEmitter, setSegmentCoreBytes } from "../lib/engram-core";
import { wasmBytes } from "../lib/engram-core-wasm.test-support";
import {
	addKey,
	applyParsedFrontmatter,
	emitFrontmatterText,
	FRONTMATTER_KEY,
	fieldKeyLabel,
	frontmatterMaps,
	isOkfMatch,
	keyOrder,
	OKF_FIELD_HELP,
	ORDER_KEY,
	okfAliasOf,
	rawMap,
	readRaws,
	readRows,
	removeKey,
	renameKey,
	setType,
	setValue,
	TYPES_KEY,
} from "./frontmatter-doc";

let emit: FrontmatterEmit;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	emit = await frontmatterEmitter();
});

function seed(doc: Y.Doc) {
	doc.transact(() => {
		const v = doc.getMap<string>(FRONTMATTER_KEY);
		v.set("title", JSON.stringify("Hi"));
		v.set("tags", JSON.stringify(["a", "b"]));
		doc.getArray<string>(ORDER_KEY).insert(0, ["title", "tags"]);
		doc.getMap<string>(TYPES_KEY).set("title", "text");
	});
}

describe("frontmatter-doc", () => {
	test("frontmatterMaps returns the three shared types by name", () => {
		const doc = new Y.Doc();
		const m = frontmatterMaps(doc);
		expect(m.values).toBe(doc.getMap(FRONTMATTER_KEY));
		expect(m.order).toBe(doc.getArray(ORDER_KEY));
		expect(m.types).toBe(doc.getMap(TYPES_KEY));
	});

	test("readRows decodes values in order with type overrides", () => {
		const doc = new Y.Doc();
		seed(doc);
		expect(readRows(doc)).toEqual([
			{ key: "title", value: "Hi", typeOverride: "text" },
			{ key: "tags", value: ["a", "b"], typeOverride: null },
		]);
	});

	test("readRows keeps the raw string when a value is not valid JSON", () => {
		const doc = new Y.Doc();
		doc.transact(() => {
			doc.getMap<string>(FRONTMATTER_KEY).set("broken", "not json{");
			doc.getArray<string>(ORDER_KEY).insert(0, ["broken"]);
		});
		expect(readRows(doc)).toEqual([{ key: "broken", value: "not json{", typeOverride: null }]);
	});

	test("empty doc yields no rows", () => {
		expect(readRows(new Y.Doc())).toEqual([]);
	});
});

describe("frontmatter-doc mutations", () => {
	test("setValue writes only when changed", () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		setValue(doc, "title", "Hello");
		expect(readRows(doc)).toEqual([{ key: "title", value: "Hello", typeOverride: "text" }]);
	});

	test("addKey rejects empty and duplicate", () => {
		const doc = new Y.Doc();
		expect(addKey(doc, "a", "text")).toBe(true);
		expect(addKey(doc, "a", "text")).toBe(false);
		expect(addKey(doc, "", "text")).toBe(false);
		expect(readRows(doc).map((r) => r.key)).toEqual(["a"]);
	});

	test("addKey seeds a typed empty default", () => {
		const doc = new Y.Doc();
		addKey(doc, "tags", "list");
		addKey(doc, "done", "checkbox");
		expect(readRows(doc)).toEqual([
			{ key: "tags", value: [], typeOverride: "list" },
			{ key: "done", value: false, typeOverride: "checkbox" },
		]);
	});

	test("removeKey drops from all three maps", () => {
		const doc = new Y.Doc();
		addKey(doc, "a", "text");
		addKey(doc, "b", "text");
		removeKey(doc, "a");
		expect(readRows(doc).map((r) => r.key)).toEqual(["b"]);
	});

	test("renameKey keeps the value, the type and the position", () => {
		const doc = new Y.Doc();
		addKey(doc, "a", "text");
		addKey(doc, "status", "list");
		addKey(doc, "z", "text");
		setValue(doc, "status", ["draft"]);

		expect(renameKey(doc, "status", "state", emit)).toBe(true);

		const rows = readRows(doc);
		// Renaming is not remove-then-add: it must not fall to the end.
		expect(rows.map((r) => r.key)).toEqual(["a", "state", "z"]);
		const renamed = rows.find((r) => r.key === "state");
		expect(renamed?.value).toEqual(["draft"]);
		expect(renamed?.typeOverride).toBe("list");
	});

	// A degraded key lives in `order` + the raw map and deliberately NOT in
	// `values`, so a collision check that only consults `values` waves it
	// through: `order` ends up with the name twice, the raw wins in
	// emitFrontmatter, and the renamed property's value is gone from the note.
	test("renameKey refuses a name held by a degraded key", () => {
		const doc = new Y.Doc();
		addKey(doc, "good", "text");
		setValue(doc, "good", "keepme");
		rawMap(doc).set("weird", "weird: !!binary |\n  Zm9v\n");
		frontmatterMaps(doc).order.push(["weird"]);

		expect(renameKey(doc, "good", "weird", emit)).toBe(false);
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["good", "weird"]);
		expect(readRows(doc).find((r) => r.key === "good")?.value).toBe("keepme");
	});

	test("addKey refuses a name held by a degraded key", () => {
		const doc = new Y.Doc();
		rawMap(doc).set("weird", "weird: !!binary |\n  Zm9v\n");
		frontmatterMaps(doc).order.push(["weird"]);

		expect(addKey(doc, "weird", "text")).toBe(false);
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["weird"]);
	});

	test("renameKey refuses an empty, unchanged or colliding name", () => {
		const doc = new Y.Doc();
		addKey(doc, "a", "text");
		addKey(doc, "b", "text");
		expect(renameKey(doc, "a", "   ", emit)).toBe(false);
		expect(renameKey(doc, "a", "b", emit)).toBe(false);
		expect(renameKey(doc, "a", "a", emit)).toBe(false);
		expect(readRows(doc).map((r) => r.key)).toEqual(["a", "b"]);
	});

	test("renameKey trims, so a stray space cannot mint a second property", () => {
		const doc = new Y.Doc();
		addKey(doc, "a", "text");
		expect(renameKey(doc, "a", "  b  ", emit)).toBe(true);
		expect(readRows(doc).map((r) => r.key)).toEqual(["b"]);
	});

	test("setType coerces the stored value", () => {
		const doc = new Y.Doc();
		addKey(doc, "x", "text");
		setValue(doc, "x", "hi");
		setType(doc, "x", "list");
		expect(readRows(doc)).toEqual([{ key: "x", value: ["hi"], typeOverride: "list" }]);
	});
});

// The widget used to hoist the six OKF keys (type, description, resource,
// timestamp, created, tags) above everything else. It was display-only and the
// sorted list was never written back, so the file kept the author's order --
// which is exactly why it read as a bug: the same note listed its properties in
// two different orders depending on which app you looked at. Document order is
// the one both clients can agree on, and it is the order the user typed.
describe("readRows follows document order", () => {
	test("returns keys in frontmatter_order, OKF names included", () => {
		const doc = new Y.Doc();
		for (const key of ["zeta", "tags", "alpha", "type", "created"]) {
			addKey(doc, key, "text");
			setValue(doc, key, "x");
		}
		expect(readRows(doc).map((r) => r.key)).toEqual(["zeta", "tags", "alpha", "type", "created"]);
	});
});

describe("frontmatter apply-diff", () => {
	test("upserts changed keys and preserves untouched keys (no clobber)", () => {
		const doc = new Y.Doc();
		seed(doc); // title="Hi", tags=["a","b"]
		const { values } = frontmatterMaps(doc);
		const touched: string[] = [];
		values.observe((e) => {
			for (const k of e.keys.keys()) {
				touched.push(k);
			}
		});
		applyParsedFrontmatter(doc, {
			order: ["title", "tags"],
			values: { title: JSON.stringify("Bye"), tags: JSON.stringify(["a", "b"]) },
		});
		expect(readRows(doc)).toEqual([
			{ key: "title", value: "Bye", typeOverride: "text" },
			{ key: "tags", value: ["a", "b"], typeOverride: null },
		]);
		// The real proof: tags never got re-written even though it was re-submitted
		// unchanged. A wholesale values.clear()+re-set would touch both keys and
		// fail this assertion.
		expect(touched).toContain("title");
		expect(touched).not.toContain("tags");
	});

	test("deletes keys removed from the text unless preserved as raw", () => {
		const doc = new Y.Doc();
		seed(doc);
		// "keepme" lives in BOTH the live values/order maps AND frontmatter_raw, so
		// the delete loop actually iterates it and must consult the `!raws.has(key)`
		// guard to skip deleting it. (A "keepme" that only ever existed in raws,
		// never in values, never exercises the guard at all.)
		const { values, order } = frontmatterMaps(doc);
		values.set("keepme", JSON.stringify("v"));
		order.push(["keepme"]);
		rawMap(doc).set("keepme", "keepme: v\n");
		applyParsedFrontmatter(doc, { order: ["title"], values: { title: JSON.stringify("Hi") } });
		const keys = readRows(doc).map((r) => r.key);
		expect(keys).toContain("title");
		expect(keys).not.toContain("tags"); // removed, no raw to preserve it
		// "keepme" drops out of `order` (order is wholesale-replaced to match
		// parsed.order), but the `!raws.has(key)` guard must stop it from being
		// deleted out of the live `values` map. Without the guard this is false.
		expect(values.has("keepme")).toBe(true);
		expect(readRaws(doc)).toHaveProperty("keepme");
	});

	test("does not double-encode: applied values are canonical JSON strings", () => {
		const doc = new Y.Doc();
		applyParsedFrontmatter(doc, { order: ["n"], values: { n: JSON.stringify(3) } });
		expect(readRows(doc)).toEqual([{ key: "n", value: 3, typeOverride: null }]);
	});

	test("emitFrontmatterText renders live values verbatim, and raw spans verbatim over the live value", () => {
		const doc = new Y.Doc();
		seed(doc);
		expect(emitFrontmatterText(doc, emit)).toContain("title:");
		expect(emitFrontmatterText(doc, emit)).toContain("tags:");

		// A key with BOTH a live value and a raw span renders the raw text
		// verbatim (preserving unparseable/exotic YAML), not the re-encoded value.
		const { values, order } = frontmatterMaps(doc);
		values.set("weird", JSON.stringify("!!binary abc"));
		order.push(["weird"]);
		rawMap(doc).set("weird", "weird: !!binary abc\n");
		expect(emitFrontmatterText(doc, emit)).toContain("weird: !!binary abc");
	});
});

// The highlight means "the backend would actually index this", so these cases
// mirror OkfFields.extract/1 and helpers.ex rather than the widget's display
// heuristic. Pure-function tests on purpose: the widget-level equivalents cost
// a full mount each, and a slow suite fails unrelated files by starving them.
// The properties help teaches the generated key names (locale/keys/*.json).
describe("fieldKeyLabel", () => {
	test("a field's key name in the UI locale", () => {
		expect(fieldKeyLabel("type", "ja")).toBe("種類");
		expect(fieldKeyLabel("description", "de")).toBe("Beschreibung");
	});
	test("none for English, or for a word two fields share in one locale", () => {
		expect(fieldKeyLabel("type", "en")).toBeUndefined();
		expect(fieldKeyLabel("due", "it")).toBeUndefined();
		expect(fieldKeyLabel("tags", "ja")).toBeUndefined();
	});
});

describe("isOkfMatch", () => {
	test.each([
		["type", "text", "meeting-note"],
		["description", "text", "a summary"],
		["resource", "text", "https://example.com"],
		["tags", "list", ["a", "b"]],
		// helpers.ex regexes the raw `tags:` line, so a bare scalar indexes too.
		["tags", "text", "work"],
		["created", "date", "2026-08-29"],
		["timestamp", "date", "2026-08-29"],
		// DateTime.from_iso8601 needs the offset.
		["created", "datetime", "2026-08-29T14:30:00Z"],
		// Aliases okf_fields.ex accepts.
		["updated", "date", "2026-08-29"],
		["modified", "date", "2026-08-29"],
		["date", "date", "2026-08-29"],
		// A named field's key folds NFKC + case, and takes its localized names.
		["Type", "text", "article"],
		["ｔｙｐｅ", "text", "article"],
		["Created", "date", "2026-08-29"],
		["種類", "text", "会議"],
	] as const)("%s as %s = %o is indexed", (key, type, value) => {
		expect(isOkfMatch(key, type, value)).toBe(true);
	});

	// Each of these was highlighted at some point while being silently dropped,
	// which is the worse direction: the missing highlight is the ONLY signal the
	// user gets that a field is not being indexed.
	test.each([
		["my-own-key", "text", "whatever"],
		["tags", "checkbox", true],
		["type", "checkbox", true],
		["type", "number", 42],
		["created", "text", "sometime last week"],
		["timestamp", "list", ["a"]],
		// string_field/1 refuses "", so a freshly-added key indexes nothing.
		["type", "text", ""],
		["description", "text", ""],
		["tags", "list", []],
		// The datetime-local picker's own output: no seconds, no offset, and
		// parse_datetime/1 accepts neither.
		["created", "datetime", "2026-08-29T14:30"],
		["timestamp", "datetime", "2026-08-29T14:30:00"],
		// Obsidian reads only `tags` as tags, so its key does not fold.
		["TAGS", "list", ["a"]],
	] as const)("%s as %s = %o is NOT indexed", (key, type, value) => {
		expect(isOkfMatch(key, type, value)).toBe(false);
	});
});

// Spec 3.3b: the flat v5 keys the backend indexes as filters, and the OKF
// aliases it reads for them (flat key wins).
describe("OKF_FIELD_HELP filterable keys", () => {
	const FILTERABLE = [
		"type",
		"tags",
		"status",
		"author",
		"reviewed_by",
		"source",
		"project",
		"created",
		"updated",
		"reviewed",
		"expires",
		"due",
		"priority",
	];
	const ALIASES: Record<string, string> = {
		"generated.by": "author",
		"verified[].by": "reviewed_by",
		resource: "source",
		"sources[]": "source",
		date: "created",
		modified: "updated",
		timestamp: "updated",
		"generated.at": "updated",
		"verified[].at": "reviewed",
		stale_after: "expires",
	};

	test("every flat key has an entry marked filterable", () => {
		for (const key of FILTERABLE) {
			expect(OKF_FIELD_HELP.find((f) => f.key === key)?.filterable, key).toBe(true);
		}
		expect(
			OKF_FIELD_HELP.filter((f) => f.filterable)
				.map((f) => f.key)
				.sort(),
		).toEqual([...FILTERABLE].sort());
	});

	test("every alias points at its flat key", () => {
		for (const [alias, key] of Object.entries(ALIASES)) {
			expect(okfAliasOf(alias), alias).toBe(key);
		}
		expect(okfAliasOf("status")).toBeUndefined();
	});

	test("title, aliases and description are not filterable", () => {
		for (const key of ["title", "aliases", "description"]) {
			expect(OKF_FIELD_HELP.find((f) => f.key === key)?.filterable ?? false, key).toBe(false);
		}
	});

	test.each([
		["status", "text", "draft"],
		["project", "text", "apollo"],
		["source", "list", ["https://a"]],
		["resource", "text", "https://a"],
		["due", "date", "2026-11-01"],
		["stale_after", "datetime", "2026-11-01T00:00:00Z"],
		["priority", "number", 2],
	] as const)("%s as %s = %o is highlighted", (key, type, value) => {
		expect(isOkfMatch(key, type, value)).toBe(true);
	});

	test.each([
		["priority", "text", "high"],
		["status", "text", ""],
		["due", "text", "soon"],
	] as const)("%s as %s = %o is NOT highlighted", (key, type, value) => {
		expect(isOkfMatch(key, type, value)).toBe(false);
	});
});

// Concurrent lifts of one fence each append a key to `frontmatter_order`, and
// the CRDT keeps both inserts. Every reader shows the key once, at its FIRST
// position (backend and plugin agree), and delete/rename remove every copy:
// leaving one behind would bring the key back on its next edit.
describe("frontmatter_order holding a key twice", () => {
	function dup(doc: Y.Doc) {
		seed(doc);
		doc.getArray<string>(ORDER_KEY).push(["title"]);
	}

	test("readRows lists the key once, at its first position", () => {
		const doc = new Y.Doc();
		dup(doc);
		expect(readRows(doc).map((r) => r.key)).toEqual(["title", "tags"]);
	});

	test("the emitted block holds the key once", () => {
		const doc = new Y.Doc();
		dup(doc);
		expect(emitFrontmatterText(doc, emit)).toBe("title: Hi\ntags:\n  - a\n  - b\n");
	});

	test("removeKey removes every copy", () => {
		const doc = new Y.Doc();
		dup(doc);
		removeKey(doc, "title");
		expect(doc.getArray<string>(ORDER_KEY).toArray()).toEqual(["tags"]);
	});

	test("renameKey renames at the first position and drops the other copies", () => {
		const doc = new Y.Doc();
		dup(doc);
		expect(renameKey(doc, "title", "name", emit)).toBe(true);
		expect(doc.getArray<string>(ORDER_KEY).toArray()).toEqual(["name", "tags"]);
	});

	test("a save of the same block writes nothing", () => {
		const doc = new Y.Doc();
		dup(doc);
		let updates = 0;
		doc.on("update", () => {
			updates++;
		});
		applyParsedFrontmatter(doc, {
			order: ["title", "tags"],
			values: { title: JSON.stringify("Hi"), tags: JSON.stringify(["a", "b"]) },
		});
		expect(updates).toBe(0);
	});
});

// Every reader (server, plugin, web) writes a key's raw span in place of its
// value, so an edit that leaves the span behind is shown here and then lost
// from the note (#1932).
describe("editing a key held in frontmatter_raw", () => {
	const SPAN = "date: {[a, b]: 1}";

	/** `status: draft` plus the degraded `date`, as the server stores them. */
	function degraded(value?: unknown): Y.Doc {
		const doc = new Y.Doc();
		const { values, order } = frontmatterMaps(doc);
		values.set("status", JSON.stringify("draft"));
		rawMap(doc).set("date", SPAN);
		order.push(["status", "date"]);
		if (value !== undefined) {
			// An older web client's edit: the value, with the span left in place.
			values.set("date", JSON.stringify(value));
		}
		return doc;
	}
	const text = (doc: Y.Doc) => emitFrontmatterText(doc, emit);

	/** Two replicas of one doc, edited apart and then merged both ways. */
	function merged(editA: (doc: Y.Doc) => void, editB: (doc: Y.Doc) => void): [Y.Doc, Y.Doc] {
		const a = degraded();
		const b = new Y.Doc();
		Y.applyUpdate(b, Y.encodeStateAsUpdate(a));
		editA(a);
		editB(b);
		const fromA = Y.encodeStateAsUpdate(a);
		Y.applyUpdate(a, Y.encodeStateAsUpdate(b));
		Y.applyUpdate(b, fromA);
		return [a, b];
	}

	test("setValue reaches the note's text, in one update", () => {
		const doc = degraded();
		expect(text(doc)).toBe(`status: draft\n${SPAN}\n`);
		let updates = 0;
		doc.on("update", () => {
			updates++;
		});
		setValue(doc, "date", "2026-10-10");
		expect(text(doc)).toBe("status: draft\ndate: 2026-10-10\n");
		expect(readRaws(doc)).toEqual({});
		// A peer must never see the new value beside the old span.
		expect(updates).toBe(1);
	});

	test("setValue clears the span when an older client already wrote the same value", () => {
		const doc = degraded("2026-10-10");
		setValue(doc, "date", "2026-10-10");
		expect(text(doc)).toBe("status: draft\ndate: 2026-10-10\n");
	});

	test("adding and removing a list item reach the note's text", () => {
		const doc = degraded();
		setType(doc, "date", "list");
		setValue(doc, "date", ["a"]);
		expect(text(doc)).toBe("status: draft\ndate:\n  - a\n");
		setValue(doc, "date", []);
		expect(text(doc)).toBe("status: draft\ndate: []\n");
	});

	test("setValue leaves another key's span alone", () => {
		const doc = degraded();
		setValue(doc, "status", "done");
		expect(text(doc)).toBe(`status: done\n${SPAN}\n`);
	});

	test("removeKey drops the span, so the name is free again", () => {
		const doc = degraded();
		removeKey(doc, "date");
		expect(readRaws(doc)).toEqual({});
		expect(addKey(doc, "date", "text")).toBe(true);
		setValue(doc, "date", "new");
		expect(text(doc)).toBe("status: draft\ndate: new\n");
	});

	test("setType on a shown value reaches the note's text", () => {
		const doc = degraded("x");
		setType(doc, "date", "list");
		expect(text(doc)).toBe("status: draft\ndate:\n  - x\n");
	});

	// The widget shows such a key as empty. Picking a type is not typing a
	// value: writing the type's empty one would wipe the user's YAML.
	test.each([
		["no value", undefined],
		["an empty value an older type change left", ""],
		["a cleared number field", null],
	])("setType keeps the span when there is %s", (_name, value) => {
		for (const type of ["text", "list", "number", "checkbox", "date", "datetime"] as const) {
			const doc = degraded(value);
			setType(doc, "date", type);
			expect(text(doc)).toBe(`status: draft\n${SPAN}\n`);
			expect(readRows(doc)[1]?.typeOverride).toBe(type);
		}
	});

	test("renameKey moves a shown value and drops the old name's span", () => {
		const doc = degraded("x");
		expect(renameKey(doc, "date", "when", emit)).toBe(true);
		expect(text(doc)).toBe("status: draft\nwhen: x\n");
		expect(readRaws(doc)).toEqual({});
	});

	// The span spells the old name itself, so the name in it changes too.
	test.each([
		["no value", undefined],
		["an empty value an older type change left", ""],
		["a cleared number field", null],
	])("renameKey carries the span over when there is %s", (_name, value) => {
		const doc = degraded(value);
		setType(doc, "date", "list");
		expect(renameKey(doc, "date", "when", emit)).toBe(true);
		expect(text(doc)).toBe("status: draft\nwhen: {[a, b]: 1}\n");
		expect(readRaws(doc)).toEqual({ when: "when: {[a, b]: 1}" });
		expect(readRows(doc)[1]).toMatchObject({ key: "when", typeOverride: "list" });
		expect(frontmatterMaps(doc).values.has("date")).toBe(false);
	});

	// Only the name changes: spacing, comments and a value that repeats the
	// name stay byte for byte.
	test.each([
		[
			"date:   !!binary |\n  Zm9v\n# date: note\n",
			"when",
			"when:   !!binary |\n  Zm9v\n# date: note\n",
		],
		['"date" : {[date]: 1} # why', "when", "when : {[date]: 1} # why"],
		["'date': {[a]: 1}", "種類", "種類: {[a]: 1}"],
		["date: {[a]: 1}", "a: b", "'a: b': {[a]: 1}"],
		["date: {[a]: 1}", "null", "'null': {[a]: 1}"],
		["date: {[a]: 1}", "2024", "'2024': {[a]: 1}"],
		["date: {[a]: 1}", "due date", "due date: {[a]: 1}"],
	])("renameKey rewrites only the name in %j to %s", (span, to, expected) => {
		const doc = degraded();
		rawMap(doc).set("date", span);
		expect(renameKey(doc, "date", to, emit)).toBe(true);
		expect(readRaws(doc)).toEqual({ [to]: expected });
		expect(keyOrder(doc)).toEqual(["status", to]);
	});

	// Plain text to Engram's parser, but `true`/`false` to a YAML 1.1 reader.
	test.each(["yes", "no", "on", "off", "y", "n"])("a rename quotes %s", (to) => {
		const doc = degraded();
		expect(renameKey(doc, "date", to, emit)).toBe(true);
		expect(rawMap(doc).get(to)).toMatch(/^["']/);
	});

	test.each(["when", "on", 'a "b": c'])(
		"without the shared writer a rename to %s is quoted",
		(to) => {
			const doc = degraded();
			expect(renameKey(doc, "date", to, null)).toBe(true);
			expect(readRaws(doc)).toEqual({ [to]: `${JSON.stringify(to)}: {[a, b]: 1}` });
		},
	);

	test.each([
		["is not readable YAML", "date: [a, b"],
		["spells another name", "other: {[a]: 1}"],
		["holds two properties", "date: {[a]: 1}\nmore: 2"],
	])("renameKey refuses, and loses nothing, when the span %s", (_name, span) => {
		const doc = degraded();
		rawMap(doc).set("date", span);
		expect(renameKey(doc, "date", "when", emit)).toBe(false);
		expect(text(doc)).toBe(`status: draft\n${span}\n`);
		expect(keyOrder(doc)).toEqual(["status", "date"]);
	});

	test("renameKey refuses a taken name for a key that holds only a span", () => {
		const doc = degraded();
		expect(renameKey(doc, "date", "status", emit)).toBe(false);
		expect(text(doc)).toBe(`status: draft\n${SPAN}\n`);
	});

	test("an edit in the raw editor clears the span with or without a base", () => {
		const doc = degraded();
		applyParsedFrontmatter(doc, {
			order: ["status", "date"],
			values: { status: JSON.stringify("draft"), date: JSON.stringify("2026-10-10") },
		});
		expect(text(doc)).toBe("status: draft\ndate: 2026-10-10\n");
	});

	test("a concurrent edit of another key keeps both", () => {
		const [a, b] = merged(
			(d) => setValue(d, "date", "2026-10-10"),
			(d) => setValue(d, "status", "done"),
		);
		expect(text(a)).toBe("status: done\ndate: 2026-10-10\n");
		expect(text(b)).toBe(text(a));
	});

	test("two devices set the same degraded key: one value wins, no span", () => {
		const [a, b] = merged(
			(d) => setValue(d, "date", "2026-10-10"),
			(d) => setValue(d, "date", "2026-11-11"),
		);
		expect(text(b)).toBe(text(a));
		expect(readRaws(a)).toEqual({});
	});

	test("an older client writing only the value cannot bring the span back", () => {
		const [a, b] = merged(
			(d) => setValue(d, "date", "2026-10-10"),
			(d) => frontmatterMaps(d).values.set("date", JSON.stringify("2026-11-11")),
		);
		expect(text(b)).toBe(text(a));
		expect(readRaws(a)).toEqual({});
	});

	// A new span written meanwhile is a new edit, and the readers prefer it.
	// The value stays in the doc, so the next edit of the key wins again.
	test("a new span written meanwhile wins, the same on both devices", () => {
		const [a, b] = merged(
			(d) => setValue(d, "date", "2026-10-10"),
			(d) => rawMap(d).set("date", "date: {[c]: 2}"),
		);
		expect(text(a)).toBe("status: draft\ndate: {[c]: 2}\n");
		expect(text(b)).toBe(text(a));
		setValue(a, "date", "2026-10-11");
		expect(text(a)).toBe("status: draft\ndate: 2026-10-11\n");
	});
});
