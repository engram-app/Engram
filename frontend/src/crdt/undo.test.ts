import { beforeAll, describe, expect, test } from "vitest";
import * as Y from "yjs";
import { type FrontmatterEmit, frontmatterEmitter, setSegmentCoreBytes } from "../lib/engram-core";
import { wasmBytes } from "../lib/engram-core-wasm.test-support";
import { addKey, frontmatterMaps, rawMap, removeKey, renameKey, setValue } from "./frontmatter-doc";
import { REMOTE_ORIGIN } from "./manager";
import { undoKeyHandler, undoManagerFor } from "./undo";

let emit: FrontmatterEmit;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	emit = await frontmatterEmitter();
});

// No capture window, so every transaction is its own undo step.
function fresh() {
	const doc = new Y.Doc();
	const um = undoManagerFor(doc);
	um.captureTimeout = 0;
	return { doc, um, text: doc.getText("content") };
}

describe("undoManagerFor", () => {
	test("one manager per doc", () => {
		const doc = new Y.Doc();
		expect(undoManagerFor(doc)).toBe(undoManagerFor(doc));
		expect(undoManagerFor(new Y.Doc())).not.toBe(undoManagerFor(doc));
	});

	test("undoes a property value change", () => {
		const { doc, um } = fresh();
		addKey(doc, "status", "text");
		setValue(doc, "status", "draft");
		setValue(doc, "status", "done");
		um.undo();
		expect(frontmatterMaps(doc).values.get("status")).toBe(JSON.stringify("draft"));
		um.redo();
		expect(frontmatterMaps(doc).values.get("status")).toBe(JSON.stringify("done"));
	});

	test("undoes a removed property, order included", () => {
		const { doc, um } = fresh();
		addKey(doc, "a", "text");
		addKey(doc, "b", "text");
		removeKey(doc, "a");
		um.undo();
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["a", "b"]);
	});

	test("body and frontmatter share one stack, in edit order", () => {
		const { doc, um, text } = fresh();
		text.insert(0, "hello");
		addKey(doc, "tags", "list");
		text.insert(5, " world");
		um.undo();
		expect(text.toString()).toBe("hello");
		expect(frontmatterMaps(doc).values.has("tags")).toBe(true);
		um.undo();
		expect(frontmatterMaps(doc).values.has("tags")).toBe(false);
		um.undo();
		expect(text.toString()).toBe("");
	});

	test("covers the raw (degraded) frontmatter map", () => {
		const { doc, um } = fresh();
		doc.transact(() => rawMap(doc).set("weird", "a: [b"));
		um.undo();
		expect(rawMap(doc).has("weird")).toBe(false);
	});

	test("undoing an edit of a degraded property brings its own YAML back", () => {
		const { doc, um } = fresh();
		doc.transact(() => {
			rawMap(doc).set("weird", "weird: {[a]: 1}");
			frontmatterMaps(doc).order.push(["weird"]);
		});
		setValue(doc, "weird", "x");
		expect(rawMap(doc).has("weird")).toBe(false);
		um.undo();
		expect(rawMap(doc).get("weird")).toBe("weird: {[a]: 1}");
		expect(frontmatterMaps(doc).values.has("weird")).toBe(false);
		um.redo();
		expect(rawMap(doc).has("weird")).toBe(false);
		expect(frontmatterMaps(doc).values.get("weird")).toBe('"x"');
		um.undo();
		expect(rawMap(doc).get("weird")).toBe("weird: {[a]: 1}");
	});

	test("undoing a rename of a degraded property brings its own YAML back", () => {
		const { doc, um } = fresh();
		doc.transact(() => {
			rawMap(doc).set("weird", "weird: {[a]: 1}");
			frontmatterMaps(doc).order.push(["weird"]);
		});
		expect(renameKey(doc, "weird", "odd", emit)).toBe(true);
		um.undo();
		expect(rawMap(doc).toJSON()).toEqual({ weird: "weird: {[a]: 1}" });
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["weird"]);
		um.redo();
		expect(rawMap(doc).toJSON()).toEqual({ odd: "odd: {[a]: 1}" });
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["odd"]);
	});

	test("never undoes a remote peer's edit", () => {
		const { doc, um } = fresh();
		const peer = new Y.Doc();
		addKey(peer, "remote", "text");
		Y.applyUpdate(doc, Y.encodeStateAsUpdate(peer), REMOTE_ORIGIN);
		expect(um.undoStack).toHaveLength(0);
		um.undo();
		expect(frontmatterMaps(doc).values.has("remote")).toBe(true);
	});
});

describe("undoKeyHandler", () => {
	function press(target: Element, init: KeyboardEventInit) {
		const e = new KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init });
		target.dispatchEvent(e);
		return e;
	}

	function setup(markup: string) {
		const { doc, um } = fresh();
		addKey(doc, "tags", "list");
		document.body.innerHTML = markup;
		const handler = undoKeyHandler(doc);
		document.addEventListener("keydown", handler);
		return { doc, um, cleanup: () => document.removeEventListener("keydown", handler) };
	}

	test("Ctrl+Z on a non-text control undoes, Ctrl+Shift+Z and Ctrl+Y redo", () => {
		const { doc, cleanup } = setup("<button>x</button>");
		const btn = document.querySelector("button") as Element;
		expect(press(btn, { key: "z", ctrlKey: true }).defaultPrevented).toBe(true);
		expect(frontmatterMaps(doc).values.has("tags")).toBe(false);
		press(btn, { key: "z", ctrlKey: true, shiftKey: true });
		expect(frontmatterMaps(doc).values.has("tags")).toBe(true);
		press(btn, { key: "z", metaKey: true });
		expect(frontmatterMaps(doc).values.has("tags")).toBe(false);
		press(btn, { key: "y", ctrlKey: true });
		expect(frontmatterMaps(doc).values.has("tags")).toBe(true);
		cleanup();
	});

	test("Ctrl+Z on the page body undoes", () => {
		const { doc, cleanup } = setup("");
		press(document.body, { key: "Z", ctrlKey: true });
		expect(frontmatterMaps(doc).values.has("tags")).toBe(false);
		cleanup();
	});

	test.each([
		["text input", '<input type="text" />'],
		["textarea", "<textarea></textarea>"],
		["contenteditable", '<div contenteditable="true"></div>'],
	])("leaves %s to its own undo", (_name, markup) => {
		const { doc, cleanup } = setup(markup);
		const el = document.body.firstElementChild as Element;
		expect(press(el, { key: "z", ctrlKey: true }).defaultPrevented).toBe(false);
		expect(frontmatterMaps(doc).values.has("tags")).toBe(true);
		cleanup();
	});

	test("ignores an event something already handled", () => {
		const { doc, cleanup } = setup("<button>x</button>");
		const btn = document.querySelector("button") as Element;
		btn.addEventListener("keydown", (e) => e.preventDefault());
		press(btn, { key: "z", ctrlKey: true });
		expect(frontmatterMaps(doc).values.has("tags")).toBe(true);
		cleanup();
	});

	test("plain z does nothing", () => {
		const { doc, cleanup } = setup("<button>x</button>");
		press(document.querySelector("button") as Element, { key: "z" });
		expect(frontmatterMaps(doc).values.has("tags")).toBe(true);
		cleanup();
	});
});

// Every reader writes a raw span in place of the value, so a span that an undo
// brings back must not cover what another device wrote since.
describe("undoing an edit of a degraded property that another device changed", () => {
	const SPAN = "date: {[a, b]: 1}";
	const pull = (to: Y.Doc, from: Y.Doc) =>
		Y.applyUpdate(to, Y.encodeStateAsUpdate(from), REMOTE_ORIGIN);

	/** This page (`doc`) and another device (`peer`), both holding the span. */
	function pair(value?: string) {
		const { doc, um } = fresh();
		const peer = new Y.Doc();
		rawMap(peer).set("date", SPAN);
		frontmatterMaps(peer).order.push(["date"]);
		if (value !== undefined) {
			frontmatterMaps(peer).values.set("date", value);
		}
		pull(doc, peer);
		return { doc, um, peer };
	}
	/** What the plugin's applyFrontmatterInto writes for an edit in Obsidian. */
	const editInObsidian = (peer: Y.Doc) =>
		peer.transact(() => {
			frontmatterMaps(peer).values.set("date", '"theirs"');
			rawMap(peer).delete("date");
		});

	test("keeps the other device's value, through undo and redo, on both", () => {
		const { doc, um, peer } = pair();
		setValue(doc, "date", "mine");
		pull(peer, doc);
		editInObsidian(peer);
		pull(doc, peer);
		// The page's own updates, as the provider sends them.
		doc.on("update", (update: Uint8Array, origin: unknown) => {
			if (origin !== REMOTE_ORIGIN) {
				Y.applyUpdate(peer, update);
			}
		});
		for (const step of [() => um.undo(), () => um.redo(), () => um.undo()]) {
			step();
			for (const d of [doc, peer]) {
				expect(frontmatterMaps(d).values.get("date")).toBe('"theirs"');
				expect(rawMap(d).has("date")).toBe(false);
			}
		}
	});

	test("keeps it when undone past, from a later body edit", () => {
		const { doc, um, peer } = pair();
		setValue(doc, "date", "mine");
		pull(peer, doc);
		editInObsidian(peer);
		pull(doc, peer);
		doc.getText("content").insert(0, "body");
		um.undo();
		um.undo();
		expect(doc.getText("content").toString()).toBe("");
		expect(frontmatterMaps(doc).values.get("date")).toBe('"theirs"');
		expect(rawMap(doc).has("date")).toBe(false);
	});

	test("leaves no hidden span when the other device removed the property", () => {
		const { doc, um, peer } = pair();
		setValue(doc, "date", "mine");
		pull(peer, doc);
		removeKey(peer, "date");
		pull(doc, peer);
		um.undo();
		expect(rawMap(doc).has("date")).toBe(false);
		expect(addKey(doc, "date", "text")).toBe(true);
	});

	test("brings the span back when only another property changed", () => {
		const { doc, um, peer } = pair();
		setValue(doc, "date", "mine");
		pull(peer, doc);
		addKey(peer, "status", "text");
		pull(doc, peer);
		um.undo();
		expect(rawMap(doc).get("date")).toBe(SPAN);
		expect(frontmatterMaps(doc).values.has("status")).toBe(true);
	});

	test("brings back a removed span, with its place in the order", () => {
		const { doc, um } = pair();
		removeKey(doc, "date");
		um.undo();
		expect(rawMap(doc).get("date")).toBe(SPAN);
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["date"]);
	});

	// An older client left the value beside the span; writing the same value
	// again only clears the span, which must still be undoable.
	test("brings the span back over a value that was already there", () => {
		const { doc, um } = pair('"mine"');
		setValue(doc, "date", "mine");
		expect(rawMap(doc).has("date")).toBe(false);
		um.undo();
		expect(rawMap(doc).get("date")).toBe(SPAN);
		um.redo();
		expect(rawMap(doc).has("date")).toBe(false);
		expect(frontmatterMaps(doc).values.get("date")).toBe('"mine"');
	});
});
