import { EditorView } from "@codemirror/view";
import { act, cleanup, render } from "@testing-library/react";
import { useEffect } from "react";
import { afterEach, beforeAll, describe, expect, test, vi } from "vitest";
import * as Y from "yjs";
import { parseFrontmatter } from "../../crdt/frontmatter-codec";
import {
	emitFrontmatterText,
	frontmatterMaps,
	rawMap,
	readEmitted,
	readRows,
} from "../../crdt/frontmatter-doc";
import {
	type FrontmatterEmit,
	frontmatterEmitter,
	setSegmentCoreBytes,
} from "../../lib/engram-core";
import { coreFixture, wasmBytes } from "../../lib/engram-core-wasm.test-support";
import { COMMIT_DEBOUNCE_MS, commitYaml, RawFrontmatterEditor } from "./raw-frontmatter-editor";

let emit: FrontmatterEmit;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	emit = await frontmatterEmitter();
});

/** Mounts and lets the (already loaded) emitter reach the editor. */
async function mount(doc: Y.Doc) {
	const view = render(<RawFrontmatterEditor doc={doc} />);
	await act(async () => {});
	return view;
}

afterEach(() => {
	vi.useRealTimers();
	cleanup();
});

/** Replaces the whole text, as typing would. */
function type(container: HTMLElement, insert: string) {
	const view = EditorView.findFromDOM(container.querySelector(".cm-editor") as HTMLElement)!;
	view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert } });
	return view;
}

const settle = () =>
	act(() => {
		vi.advanceTimersByTime(COMMIT_DEBOUNCE_MS);
	});

describe("commitYaml", () => {
	test("applies valid YAML as a canonical (non-double-encoded) string value", () => {
		const doc = new Y.Doc();
		expect(commitYaml(doc, "title: Hi\n", emit)).toBe("ok");
		expect(readRows(doc)).toEqual([{ key: "title", value: "Hi", typeOverride: null }]);
	});

	test("applies valid YAML with number typing end-to-end", () => {
		const doc = new Y.Doc();
		expect(commitYaml(doc, "count: 3\n", emit)).toBe("ok");
		expect(readRows(doc)).toEqual([{ key: "count", value: 3, typeOverride: null }]);
	});

	test("rejects invalid YAML without mutating the Y.Map", () => {
		const doc = new Y.Doc();
		doc.transact(() => {
			doc.getMap<string>("frontmatter").set("title", JSON.stringify("Keep"));
			doc.getArray<string>("frontmatter_order").insert(0, ["title"]);
		});
		const before = readRows(doc);
		expect(commitYaml(doc, "title: [broken\n", emit)).toBe("invalid");
		expect(readRows(doc)).toEqual(before);
		expect(readRows(doc)).toEqual([{ key: "title", value: "Keep", typeOverride: null }]);
	});

	test("tolerates a missing trailing newline", () => {
		const doc = new Y.Doc();
		expect(commitYaml(doc, "title: Hi", emit)).toBe("ok");
		expect(readRows(doc)).toEqual([{ key: "title", value: "Hi", typeOverride: null }]);
	});
});

/** A doc holding these properties, as the server stores them. */
function docOf(order: string[], values: Record<string, string>, raws: Record<string, string> = {}) {
	const doc = new Y.Doc();
	const maps = frontmatterMaps(doc);
	maps.order.insert(0, order);
	for (const [k, v] of Object.entries(values)) {
		maps.values.set(k, v);
	}
	for (const [k, v] of Object.entries(raws)) {
		rawMap(doc).set(k, v);
	}
	return doc;
}

describe("editing one property leaves the others alone", () => {
	interface Case {
		name: string;
		order: string[];
		values: Record<string, string>;
		raws?: Record<string, string>;
	}
	test.each([
		...coreFixture<Case[]>("frontmatter_canonical.json"),
		{
			name: "text a YAML reader takes for a number",
			order: ["a", "b", ".5"],
			values: { a: '".5"', b: '["5."]', ".5": "1" },
		},
	])("$name", ({ order, values, raws }) => {
		const doc = docOf(order, values, raws);
		const before = emitFrontmatterText(doc, emit);
		const stored = frontmatterMaps(doc).values.toJSON();
		// A degraded span can be no YAML at all: the edit is refused whole.
		const readable = parseFrontmatter(before, emit) !== null;
		expect(commitYaml(doc, `${before}zz_new: 1\n`, emit, readEmitted(doc, emit))).toBe(
			readable ? "ok" : "invalid",
		);
		if (!readable) {
			expect(emitFrontmatterText(doc, emit)).toBe(before);
			return;
		}
		expect(frontmatterMaps(doc).values.toJSON()).toEqual({ ...stored, zz_new: "1" });
		const after = emitFrontmatterText(doc, emit);
		expect(after.replace("zz_new: 1\n", "")).toBe(before);
	});

	test("text that did not change writes nothing", () => {
		const doc = docOf(["yes", "n", "yes"], { yes: "1", n: '{"b": 1.0E2}' });
		const text = emitFrontmatterText(doc, emit);
		let updates = 0;
		doc.on("update", () => {
			updates += 1;
		});
		expect(commitYaml(doc, text, emit, readEmitted(doc, emit))).toBe("ok");
		expect(updates).toBe(0);
	});

	test("a property another client changed, added or removed meanwhile stays so", () => {
		const doc = docOf(["a", "b", "c"], { a: "1", b: "1", c: "1" });
		const base = readEmitted(doc, emit);
		const { values, order } = frontmatterMaps(doc);
		values.set("b", "2");
		values.set("d", "4");
		order.push(["d"]);
		values.delete("c");
		order.delete(2, 1);
		expect(commitYaml(doc, "a: 9\nb: 1\nc: 1\ne: 5\n", emit, base)).toBe("ok");
		expect(emitFrontmatterText(doc, emit)).toBe("a: 9\nb: 2\ne: 5\nd: 4\n");
	});

	test("blank text removes every property", () => {
		const doc = docOf(["a", "b"], { a: "1", b: "2" });
		const base = readEmitted(doc, emit);
		expect(commitYaml(doc, "\n", emit, base)).toBe("ok");
		expect(emitFrontmatterText(doc, emit)).toBe("");
	});

	test("a removed degraded property leaves no span behind", () => {
		const doc = docOf(["a", "bad"], { a: "1" }, { bad: "bad: .nan" });
		const base = readEmitted(doc, emit);
		expect(commitYaml(doc, "a: 1\n", emit, base)).toBe("ok");
		expect(rawMap(doc).toJSON()).toEqual({});
	});

	test("a removed property goes, a rewritten degraded one takes the edit", () => {
		const doc = docOf(["a", "bad"], { a: "1" }, { bad: "bad: .nan" });
		const base = readEmitted(doc, emit);
		expect(commitYaml(doc, "bad: 3\n", emit, base)).toBe("ok");
		expect(emitFrontmatterText(doc, emit)).toBe("bad: 3\n");
	});
});

describe("RawFrontmatterEditor", () => {
	test("a remote change is shown and never written back", async () => {
		vi.useFakeTimers();
		const doc = docOf(["yes", "v"], { yes: "1", v: "1.0" });
		const { container } = await mount(doc);
		doc.transact(() => frontmatterMaps(doc).values.set("yes", "2"));
		expect(container.querySelector(".cm-content")?.textContent).toContain("'yes': 2");
		let updates = 0;
		doc.on("update", () => {
			updates += 1;
		});
		act(() => {
			vi.advanceTimersByTime(1000);
		});
		expect(updates).toBe(0);
	});

	// A property edit elsewhere can clear just the raw span: the value was already
	// there, written by an older client.
	test("a remote change of only a raw span is shown", async () => {
		const doc = docOf(["date"], { date: '"2026-10-10"' });
		rawMap(doc).set("date", "date: {[a, b]: 1}");
		const { container } = await mount(doc);
		expect(container.querySelector(".cm-content")?.textContent).toContain("{[a, b]: 1}");
		rawMap(doc).delete("date");
		expect(container.querySelector(".cm-content")?.textContent).toContain("date: 2026-10-10");
	});

	test("a remote change during a pending edit is merged, not reverted", async () => {
		vi.useFakeTimers();
		const doc = docOf(["a", "b"], { a: "1", b: "1" });
		const { container } = await mount(doc);
		const view = EditorView.findFromDOM(container.querySelector(".cm-editor") as HTMLElement);
		view!.dispatch({ changes: { from: 0, to: 4, insert: "a: 9" } });
		frontmatterMaps(doc).values.set("b", "2");
		act(() => {
			vi.advanceTimersByTime(400);
		});
		expect(emitFrontmatterText(doc, emit)).toBe("a: 9\nb: 2\n");
		expect(view!.state.doc.toString()).toBe("a: 9\nb: 2\n");
	});

	test("fixing a property that was not YAML keeps the fix and the other properties", async () => {
		vi.useFakeTimers();
		const doc = docOf(["n", "bad"], { n: "1.0E2" }, { bad: "bad: [unclosed\n" });
		const { container } = await mount(doc);
		const { values, order } = frontmatterMaps(doc);
		type(container, "n: 100.0\nbad: [x]\n");
		values.set("d", "4");
		order.push(["d"]);
		settle();
		expect(values.toJSON()).toEqual({ n: "1.0E2", bad: '["x"]', d: "4" });
		expect(rawMap(doc).toJSON()).toEqual({});
	});

	test("a remote change does not wipe text that is not valid YAML yet", async () => {
		vi.useFakeTimers();
		const doc = docOf(["a", "b"], { a: "1", b: "1" });
		const { container } = await mount(doc);
		const view = type(container, "a: [9\nb: 1\n");
		settle();
		frontmatterMaps(doc).values.set("b", "2");
		expect(view.state.doc.toString()).toBe("a: [9\nb: 1\n");
		type(container, "a: [9]\nb: 1\n");
		settle();
		expect(frontmatterMaps(doc).values.toJSON()).toEqual({ a: "[9]", b: "2" });
	});

	test("an edit still waiting is saved when the editor closes", async () => {
		vi.useFakeTimers();
		const doc = docOf(["a"], { a: "1" });
		const { container, unmount } = await mount(doc);
		type(container, "a: 2\n");
		unmount();
		expect(frontmatterMaps(doc).values.toJSON()).toEqual({ a: "2" });
	});

	test("an edit still waiting is sent when the page closes the doc on its way out", async () => {
		vi.useFakeTimers();
		const doc = docOf(["a"], { a: "1" });
		// As NotePage does: its cleanup destroys the doc, and a parent's runs first.
		function Page() {
			useEffect(() => () => doc.destroy(), []);
			return <RawFrontmatterEditor doc={doc} />;
		}
		const { container, unmount } = render(<Page />);
		await act(async () => {
			await frontmatterEmitter();
		});
		const sent = vi.fn();
		doc.on("update", sent);
		type(container, "a: 2\n");
		unmount();
		settle();
		expect(sent).toHaveBeenCalledTimes(1);
		expect(frontmatterMaps(doc).values.toJSON()).toEqual({ a: "2" });
	});

	test("seeds the CodeMirror editor from the Y.Map on mount", async () => {
		const doc = new Y.Doc();
		doc.transact(() => {
			doc.getMap<string>("frontmatter").set("title", JSON.stringify("Old"));
			doc.getArray<string>("frontmatter_order").insert(0, ["title"]);
		});
		const { container } = await mount(doc);
		const editor = container.querySelector(".cm-content");
		expect(editor?.textContent).toContain("title: Old");
	});

	test("a real keystroke, after the debounce, commits to the Y.Map (and the marker clears on a subsequent valid edit)", async () => {
		vi.useFakeTimers();
		const doc = new Y.Doc();
		doc.transact(() => {
			doc.getMap<string>("frontmatter").set("title", JSON.stringify("Old"));
			doc.getArray<string>("frontmatter_order").insert(0, ["title"]);
		});
		const { container } = await mount(doc);
		const editorDom = container.querySelector(".cm-editor") as HTMLElement;
		const view = EditorView.findFromDOM(editorDom);
		expect(view).not.toBeNull();

		// Drive a real editor transaction (not the Y.Map directly) replacing the
		// whole doc with new, valid YAML — proves the updateListener -> debounce
		// -> commitYaml wiring, not just commitYaml in isolation.
		view!.dispatch({
			changes: { from: 0, to: view!.state.doc.length, insert: "title: New\n" },
		});

		// Not yet committed: debounce hasn't elapsed.
		expect(readRows(doc)).toEqual([{ key: "title", value: "Old", typeOverride: null }]);

		act(() => {
			vi.advanceTimersByTime(400);
		});

		expect(readRows(doc)).toEqual([{ key: "title", value: "New", typeOverride: null }]);
		expect(container.querySelector('[class*="text-destructive"]')).toBeNull();

		// Now drive an invalid edit through the same real path and confirm the
		// marker appears and the Y.Map is left at its last-valid state.
		view!.dispatch({
			changes: { from: 0, to: view!.state.doc.length, insert: "title: [broken\n" },
		});
		act(() => {
			vi.advanceTimersByTime(400);
		});

		expect(readRows(doc)).toEqual([{ key: "title", value: "New", typeOverride: null }]);
		expect(container.querySelector('[class*="text-destructive"]')).not.toBeNull();
	});

	test("says it cannot open when the wasm core is refused", async () => {
		setSegmentCoreBytes(new Uint8Array([0]));
		const { container, findByText } = render(<RawFrontmatterEditor doc={new Y.Doc()} />);
		expect(await findByText("Something went wrong")).toBeTruthy();
		expect(container.querySelector(".cm-editor")).toBeNull();
		setSegmentCoreBytes(wasmBytes());
		await frontmatterEmitter();
	});

	test("a dropped wasm request is retried on the next open", async () => {
		setSegmentCoreBytes();
		const fetched = vi
			.spyOn(globalThis, "fetch")
			.mockRejectedValueOnce(new TypeError("Failed to fetch"))
			.mockImplementation(async () => new Response(wasmBytes()));
		await expect(frontmatterEmitter()).rejects.toThrow("unavailable");
		await expect(frontmatterEmitter()).resolves.toBeTypeOf("function");
		fetched.mockRestore();
		setSegmentCoreBytes(wasmBytes());
		await frontmatterEmitter();
	});
});

// A value with no `frontmatter_order` entry is often the last copy of a property
// the quoted-key bug dropped (Engram#3139). The editor never shows it, so a
// save must not read its absence from the text as a delete.
describe("values with no order entry", () => {
	const orphaned = () => docOf(["a", "b"], { a: "1", b: "2", lost: '"kept"' });

	test.each([
		["another property is edited", "a: 3\nb: 2\n", { a: "3", b: "2" }],
		["a property is added", "a: 1\nb: 2\nc: 4\n", { a: "1", b: "2", c: "4" }],
		["every line is cleared", "", {}],
	])("a save keeps it, unshown, when %s", async (_name, text, shown) => {
		vi.useFakeTimers();
		const doc = orphaned();
		const { container } = await mount(doc);
		const view = type(container, text);
		settle();
		expect(frontmatterMaps(doc).values.toJSON()).toEqual({ ...shown, lost: '"kept"' });
		expect(frontmatterMaps(doc).order.toArray()).toEqual(Object.keys(shown));
		expect(view.state.doc.toString()).not.toContain("lost");
	});

	test("a save keeps it when the starting text was not readable", async () => {
		vi.useFakeTimers();
		const doc = docOf(["a", "bad"], { a: "1", lost: '"kept"' }, { bad: "bad: [unclosed\n" });
		const { container } = await mount(doc);
		type(container, "a: 1\nbad: 2\n");
		settle();
		expect(frontmatterMaps(doc).values.toJSON()).toEqual({ a: "1", bad: "2", lost: '"kept"' });
	});

	test("a degraded span with no order entry is kept too", async () => {
		vi.useFakeTimers();
		const doc = docOf(["a"], { a: "1" }, { lost: "lost: !!binary abc\n" });
		const { container } = await mount(doc);
		type(container, "a: 3\n");
		settle();
		expect(rawMap(doc).toJSON()).toEqual({ lost: "lost: !!binary abc\n" });
	});

	test("removing a property that was in the order still deletes it", async () => {
		vi.useFakeTimers();
		const doc = orphaned();
		const { container } = await mount(doc);
		type(container, "a: 1\n");
		settle();
		expect(frontmatterMaps(doc).values.toJSON()).toEqual({ a: "1", lost: '"kept"' });
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["a"]);
	});

	test("a typed key of the same name wins, and is then an ordinary property", async () => {
		vi.useFakeTimers();
		const doc = orphaned();
		const { container } = await mount(doc);
		type(container, "a: 1\nb: 2\nlost: new\n");
		settle();
		expect(frontmatterMaps(doc).values.get("lost")).toBe('"new"');
		expect(frontmatterMaps(doc).order.toArray()).toEqual(["a", "b", "lost"]);
		type(container, "a: 1\nb: 2\n");
		settle();
		expect(frontmatterMaps(doc).values.has("lost")).toBe(false);
	});
});
