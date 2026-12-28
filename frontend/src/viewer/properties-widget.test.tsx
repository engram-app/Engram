import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { beforeEach, describe, expect, test, vi } from "vitest";
import * as Y from "yjs";
import {
	addKey,
	frontmatterMaps,
	OKF_FIELD_HELP,
	rawMap,
	readRows,
	setValue,
} from "../crdt/frontmatter-doc";
import { frontmatterEmitter, setSegmentCoreBytes } from "../lib/engram-core";
import { wasmBytes } from "../lib/engram-core-wasm.test-support";
import { PropertiesWidget } from "./properties-widget";
import type { PropertyType } from "./property-types";

const { toastError } = vi.hoisted(() => ({ toastError: vi.fn() }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: toastError } }));

/**
 * Property cells are buttons until tapped, so iOS's prev/next arrows have no
 * input to hop into from the editor. Tap one open and hand back the live input,
 * which carries the same accessible name the button did.
 */
async function tapToEdit(name: string): Promise<HTMLInputElement> {
	fireEvent.click(await screen.findByRole("button", { name: new RegExp(`^${name}`) }));
	return screen.getByLabelText(name) as HTMLInputElement;
}

describe("PropertiesWidget", () => {
	beforeEach(() => setSegmentCoreBytes(wasmBytes()));

	// iOS prev/next walks the page's text inputs, and these sit right above the
	// editor: "previous" from the note body landed in the last property value,
	// which then zoomed the page. At rest there must be nothing to land on.
	test("holds no text inputs until a cell is tapped", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		setValue(doc, "title", "Hi");
		addKey(doc, "tags", "list");
		setValue(doc, "tags", ["a"]);
		addKey(doc, "done", "checkbox");
		setValue(doc, "done", true);
		render(<PropertiesWidget doc={doc} />);
		const section = await screen.findByTestId("note-properties");
		await screen.findByRole("button", { name: "Rename title" });
		expect(section.querySelectorAll("input:not([type=checkbox]), textarea")).toHaveLength(0);
		expect(screen.getByRole("button", { name: /^title value/ })).toHaveTextContent("Hi");
	});

	test("a tapped cell is a real field that iOS will not AutoFill", async () => {
		const doc = new Y.Doc();
		addKey(doc, "email", "text");
		setValue(doc, "email", "a@b.c");
		render(<PropertiesWidget doc={doc} />);
		const value = await tapToEdit("email value");
		expect(value).toHaveFocus();
		expect(value).toHaveAttribute("autocomplete", "off");
		expect(value).toHaveAttribute("enterkeyhint", "done");
	});

	test("the new-property row labels Enter as next, then done", () => {
		const doc = new Y.Doc();
		render(<PropertiesWidget doc={doc} draft />);
		const name = screen.getByPlaceholderText("Property name");
		const value = screen.getByPlaceholderText("Value");
		expect(name).toHaveAttribute("enterkeyhint", "next");
		expect(name).toHaveAttribute("autocomplete", "off");
		expect(value).toHaveAttribute("enterkeyhint", "done");
		expect(value).toHaveAttribute("autocomplete", "off");
	});

	test("renders rows from the doc and writes value edits back", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		setValue(doc, "title", "Hi");
		render(<PropertiesWidget doc={doc} />);
		const input = await tapToEdit("title value");
		fireEvent.change(input, { target: { value: "Bye" } });
		fireEvent.blur(input);
		expect(readRows(doc).find((r) => r.key === "title")?.value).toBe("Bye");
	});

	// The server keeps YAML it cannot model as raw text, which every reader writes
	// in place of the value: left there, the edit shows here and never syncs (#1932).
	test("an edit of a property kept as raw text replaces that text", async () => {
		const doc = new Y.Doc();
		rawMap(doc).set("date", "date: {[a, b]: 1}");
		frontmatterMaps(doc).order.push(["date"]);
		render(<PropertiesWidget doc={doc} />);

		// Opening the field and leaving it is no edit: the text stays.
		fireEvent.blur(await tapToEdit("date value"));
		expect(rawMap(doc).get("date")).toBe("date: {[a, b]: 1}");

		const field = await tapToEdit("date value");
		fireEvent.change(field, { target: { value: "2026-10-10" } });
		fireEvent.blur(field);
		expect(readRows(doc)[0]?.value).toBe("2026-10-10");
		expect(rawMap(doc).has("date")).toBe(false);
	});

	test("reflects a remote add live", async () => {
		const doc = new Y.Doc();
		render(<PropertiesWidget doc={doc} />);
		addKey(doc, "author", "text"); // simulate remote mutation
		await waitFor(() =>
			expect(screen.getByRole("button", { name: "Rename author" })).toBeInTheDocument(),
		);
	});

	// The type menu hands focus back to the property's name so the next
	// keystroke renames it. With the name a button at rest, that has to open
	// the editor, or typing after a type change goes nowhere.
	test("picking a type leaves a caret in the property's name", async () => {
		const doc = new Y.Doc();
		addKey(doc, "status", "text");
		render(<PropertiesWidget doc={doc} />);
		const row = await screen.findByTestId("property-row-status");
		const trigger = within(row).getByRole("button", { name: /property type/i });
		fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
		fireEvent.click(trigger);
		fireEvent.click(await screen.findByRole("menuitem", { name: "number" }));
		await waitFor(() =>
			expect(screen.getByRole("textbox", { name: "Rename status" })).toHaveFocus(),
		);
	});

	describe("renaming a property", () => {
		const openRow = async (doc: Y.Doc) => {
			addKey(doc, "status", "text");
			setValue(doc, "status", "draft");
			render(<PropertiesWidget doc={doc} />);
			return tapToEdit("Rename status");
		};

		test("commits the new name on Enter, keeping the value", async () => {
			const doc = new Y.Doc();
			const key = await openRow(doc);
			fireEvent.change(key, { target: { value: "state" } });
			fireEvent.keyDown(key, { key: "Enter" });

			await waitFor(() => expect(readRows(doc).map((r) => r.key)).toEqual(["state"]));
			expect(readRows(doc)[0]?.value).toBe("draft");
		});

		test("commits on blur too, since a title field you click away from should save", async () => {
			const doc = new Y.Doc();
			const key = await openRow(doc);
			fireEvent.change(key, { target: { value: "state" } });
			fireEvent.blur(key);

			await waitFor(() => expect(readRows(doc).map((r) => r.key)).toEqual(["state"]));
		});

		test("Escape puts the original name back", async () => {
			const doc = new Y.Doc();
			const key = await openRow(doc);
			fireEvent.change(key, { target: { value: "state" } });
			fireEvent.keyDown(key, { key: "Escape" });

			expect(screen.getByRole("button", { name: "Rename status" })).toHaveTextContent("status");
			expect(readRows(doc).map((r) => r.key)).toEqual(["status"]);
		});

		// A collision would silently destroy one of the two properties.
		test("refuses a name another property already has", async () => {
			const doc = new Y.Doc();
			const key = await openRow(doc);
			addKey(doc, "taken", "text");
			fireEvent.change(key, { target: { value: "taken" } });
			fireEvent.keyDown(key, { key: "Enter" });

			await waitFor(() =>
				expect(screen.getByRole("button", { name: "Rename status" })).toHaveTextContent("status"),
			);
			expect(
				readRows(doc)
					.map((r) => r.key)
					.sort(),
			).toEqual(["status", "taken"]);
			expect(toastError).toHaveBeenLastCalledWith('A property named "taken" already exists');
		});

		const noop = () => undefined;
		const renameRaw = async (doc: Y.Doc, span: string) => {
			toastError.mockClear();
			rawMap(doc).set("date", span);
			frontmatterMaps(doc).order.push(["date"]);
			render(<PropertiesWidget doc={doc} />);
			const key = await tapToEdit("Rename date");
			// Opening the name loads the shared YAML writer.
			await act(() => frontmatterEmitter().then(noop, noop));
			fireEvent.change(key, { target: { value: "when" } });
			fireEvent.keyDown(key, { key: "Enter" });
		};

		test("renames a property kept as raw YAML, with its text", async () => {
			const doc = new Y.Doc();
			await renameRaw(doc, "date: {[a, b]: 1}");
			expect(await screen.findByRole("button", { name: "Rename when" })).toBeInTheDocument();
			expect(rawMap(doc).toJSON()).toEqual({ when: "when: {[a, b]: 1}" });
			expect(toastError).not.toHaveBeenCalled();
		});

		test("renames it with a quoted name when the shared writer cannot load", async () => {
			setSegmentCoreBytes();
			const fetched = vi.spyOn(globalThis, "fetch").mockRejectedValue(new TypeError("offline"));
			const doc = new Y.Doc();
			await renameRaw(doc, "date: {[a, b]: 1}");
			fetched.mockRestore();
			expect(await screen.findByRole("button", { name: "Rename when" })).toBeInTheDocument();
			expect(rawMap(doc).toJSON()).toEqual({ when: '"when": {[a, b]: 1}' });
		});

		test("says why when the raw YAML cannot be renamed, and keeps it", async () => {
			const doc = new Y.Doc();
			await renameRaw(doc, "date: [a, b");
			expect(toastError).toHaveBeenCalledWith('Cannot rename "date": invalid YAML');
			expect(rawMap(doc).toJSON()).toEqual({ date: "date: [a, b" });
		});
	});

	// Obsidian shows no placeholder row — the list is exactly the properties you
	// have, and the button appends one to author.
	test("no row to author until Add property is clicked", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		render(<PropertiesWidget doc={doc} />);
		await screen.findByRole("button", { name: "Rename title" });
		expect(screen.queryByPlaceholderText("Property name")).not.toBeInTheDocument();

		fireEvent.click(screen.getByRole("button", { name: /add property/i }));

		expect(screen.getByPlaceholderText("Property name")).toBeInTheDocument();
		expect(screen.getByPlaceholderText("Value")).toBeInTheDocument();
	});

	test("Escape drops the row being authored without adding it", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		render(<PropertiesWidget doc={doc} />);
		await screen.findByRole("button", { name: "Rename title" });
		fireEvent.click(screen.getByRole("button", { name: /add property/i }));

		const name = screen.getByPlaceholderText("Property name");
		fireEvent.change(name, { target: { value: "status" } });
		fireEvent.keyDown(name, { key: "Escape" });

		expect(screen.queryByPlaceholderText("Property name")).not.toBeInTheDocument();
		expect(readRows(doc).map((r) => r.key)).not.toContain("status");
	});

	// The row being filled in is the ONLY row on a note with no properties, so
	// if it has nowhere to type a value there is nowhere to type one at all.
	test("the new-property row has a value field, not just a key", () => {
		render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={() => {}} />);
		expect(screen.getByPlaceholderText("Property name")).toBeInTheDocument();
		expect(screen.getByPlaceholderText("Value")).toBeInTheDocument();
	});

	test("commits key and value together, then closes the authoring row", async () => {
		const doc = new Y.Doc();
		render(<PropertiesWidget doc={doc} draft onAbandonDraft={() => {}} />);
		fireEvent.change(screen.getByPlaceholderText("Property name"), {
			target: { value: "status" },
		});
		fireEvent.change(screen.getByPlaceholderText("Value"), { target: { value: "draft" } });
		fireEvent.keyDown(screen.getByPlaceholderText("Value"), { key: "Enter" });

		await waitFor(() => expect(screen.getByTestId("property-row-status")).toBeInTheDocument());
		expect(readRows(doc).find((r) => r.key === "status")?.value).toBe("draft");
		expect(screen.queryByPlaceholderText("Property name")).not.toBeInTheDocument();
	});

	test("Enter in the key field moves to the value rather than committing early", () => {
		const doc = new Y.Doc();
		render(<PropertiesWidget doc={doc} draft onAbandonDraft={() => {}} />);
		const name = screen.getByPlaceholderText("Property name");
		fireEvent.change(name, { target: { value: "status" } });
		fireEvent.keyDown(name, { key: "Enter" });

		expect(screen.getByPlaceholderText("Value")).toHaveFocus();
		expect(readRows(doc)).toHaveLength(0);
	});

	// An empty frontmatter block is a bordered strip of nothing above every
	// note that never got a property. Obsidian hides it; so do we.
	describe("when the note has no frontmatter", () => {
		test("renders nothing at all", () => {
			const { container } = render(<PropertiesWidget doc={new Y.Doc()} />);
			expect(screen.queryByTestId("note-properties")).not.toBeInTheDocument();
			expect(container).toBeEmptyDOMElement();
		});

		// Hidden must mean "returns null while still observing", not
		// "unmounted" — otherwise nothing is listening to bring it back.
		test("appears as soon as a property arrives", async () => {
			const doc = new Y.Doc();
			render(<PropertiesWidget doc={doc} />);
			expect(screen.queryByTestId("note-properties")).not.toBeInTheDocument();
			addKey(doc, "status", "text");
			await waitFor(() => expect(screen.getByTestId("note-properties")).toBeInTheDocument());
		});

		// The `---` gesture opens the editor before any property exists. That
		// "open but empty" state is LOCAL — it must never reach the Y.Doc, or an
		// empty properties block would sync to the user's other devices.
		describe("draft mode", () => {
			test("shows the empty editor and puts the caret in the name field", async () => {
				render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={() => {}} />);
				expect(screen.getByTestId("note-properties")).toBeInTheDocument();
				await waitFor(() => expect(screen.getByPlaceholderText("Property name")).toHaveFocus());
			});

			// Clicking dead space is the ordinary way out, and it focuses nothing —
			// which is exactly the case a relatedTarget check would miss.
			test("abandons on a click outside when nothing was added", () => {
				const onAbandonDraft = vi.fn();
				render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={onAbandonDraft} />);
				fireEvent.pointerDown(document.body);
				expect(onAbandonDraft).toHaveBeenCalled();
			});

			// Clicking away from a property you just filled in should keep it. The
			// draft has committed nothing yet, so a naive "is the doc empty?" check
			// throws the typed key and value away.
			test("commits what was typed instead of discarding it", () => {
				const doc = new Y.Doc();
				const onAbandonDraft = vi.fn();
				render(<PropertiesWidget doc={doc} draft onAbandonDraft={onAbandonDraft} />);
				fireEvent.change(screen.getByPlaceholderText("Property name"), {
					target: { value: "status" },
				});
				fireEvent.change(screen.getByPlaceholderText("Value"), { target: { value: "draft" } });

				fireEvent.pointerDown(document.body);

				// Synchronous: the commit writes to the Y.Doc inside the handler.
				expect(readRows(doc).find((r) => r.key === "status")?.value).toBe("draft");
				// Committed still closes the row, so the parent must hear about it —
				// its `draft` flag is a request to open, and a flag left raised can
				// never be raised again.
				expect(onAbandonDraft).toHaveBeenCalled();
			});

			// A name that is taken is NOT "never mind" — the user typed something
			// real. Collapsing it into the empty case destroyed both fields.
			test("keeps a colliding row open instead of wiping what was typed", () => {
				const doc = new Y.Doc();
				addKey(doc, "status", "text");
				const onAbandonDraft = vi.fn();
				render(<PropertiesWidget doc={doc} draft onAbandonDraft={onAbandonDraft} />);
				fireEvent.change(screen.getByPlaceholderText("Property name"), {
					target: { value: "status" },
				});
				fireEvent.change(screen.getByPlaceholderText("Value"), {
					target: { value: "IMPORTANT" },
				});

				fireEvent.pointerDown(document.body);

				expect(screen.getByPlaceholderText("Property name")).toHaveValue("status");
				expect(screen.getByPlaceholderText("Value")).toHaveValue("IMPORTANT");
				expect(toastError).toHaveBeenCalled();
				expect(onAbandonDraft).not.toHaveBeenCalled();
			});

			test("abandons on tabbing away", () => {
				const onAbandonDraft = vi.fn();
				render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={onAbandonDraft} />);
				fireEvent.focusIn(document.body);
				expect(onAbandonDraft).toHaveBeenCalled();
			});

			// Once a real property exists the widget is no longer a draft — it stays
			// on screen off the doc's own contents, whatever the parent's flag says.
			test("stays once a property was added", () => {
				const onAbandonDraft = vi.fn();
				const doc = new Y.Doc();
				const { rerender } = render(
					<PropertiesWidget doc={doc} draft onAbandonDraft={onAbandonDraft} />,
				);
				fireEvent.change(screen.getByPlaceholderText("Property name"), {
					target: { value: "status" },
				});
				fireEvent.pointerDown(document.body);

				rerender(<PropertiesWidget doc={doc} draft={false} onAbandonDraft={onAbandonDraft} />);
				expect(screen.getByTestId("note-properties")).toBeInTheDocument();
				expect(screen.getByTestId("property-row-status")).toBeInTheDocument();
			});

			// Radix portals its menu to document.body, so a click on a type option
			// lands OUTSIDE the widget's root — the dismissal must not read that
			// as clicking away, or picking a type destroys the draft.
			test("picking a property type does not abandon the draft", async () => {
				const onAbandonDraft = vi.fn();
				render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={onAbandonDraft} />);
				const trigger = screen.getByRole("button", { name: /^Property type/ });
				fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
				fireEvent.click(trigger);
				const option = await screen.findByRole("menuitem", { name: "number" });
				fireEvent.pointerDown(option);
				fireEvent.click(option);
				expect(onAbandonDraft).not.toHaveBeenCalled();
			});

			test("does not abandon on interaction inside the editor", () => {
				const onAbandonDraft = vi.fn();
				render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={onAbandonDraft} />);
				fireEvent.pointerDown(screen.getByRole("button", { name: /add property/i }));
				expect(onAbandonDraft).not.toHaveBeenCalled();
			});
		});

		// The deleted row takes the menu's trigger with it, so Radix's focus
		// restore landed on <body> and a keyboard user lost their place.
		test.each([
			["the next property's name", "a", "Rename b"],
			["the previous one's when the last row goes", "b", "Rename a"],
		])("deleting a property moves focus to %s", async (_case, removed, focusLabel) => {
			const doc = new Y.Doc();
			addKey(doc, "a", "text");
			addKey(doc, "b", "text");
			render(<PropertiesWidget doc={doc} />);
			const row = await screen.findByTestId(`property-row-${removed}`);
			const trigger = within(row).getByRole("button", { name: /property type/i });
			fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
			fireEvent.click(trigger);
			fireEvent.click(await screen.findByRole("menuitem", { name: "Delete" }));
			await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText(focusLabel)));
		});

		test("goes away again when the last property is removed", async () => {
			const doc = new Y.Doc();
			addKey(doc, "status", "text");
			render(<PropertiesWidget doc={doc} />);
			expect(screen.queryByRole("button", { name: "Remove status" })).not.toBeInTheDocument();
			const trigger = await screen.findByRole("button", { name: /property type/i });
			fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
			fireEvent.click(trigger);
			fireEvent.click(await screen.findByRole("menuitem", { name: "Delete" }));
			await waitFor(() => expect(screen.queryByTestId("note-properties")).not.toBeInTheDocument());
		});
	});

	test("does not clobber a field being actively edited by a remote update", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		setValue(doc, "title", "Hi");
		render(<PropertiesWidget doc={doc} />);
		const input = await tapToEdit("title value");
		fireEvent.change(input, { target: { value: "Draft" } });
		setValue(doc, "title", "RemoteWins"); // remote update while focused
		await waitFor(() =>
			expect(readRows(doc).find((r) => r.key === "title")?.value).toBe("RemoteWins"),
		);
		expect(input.value).toBe("Draft"); // local draft preserved while focused
	});
});

// The widget used to hoist six "OKF" keys (type, description, resource,
// timestamp, created, tags) above everything else. It was display-only and
// never written back, so the same note listed its properties in one order in
// Obsidian and another here -- which is exactly how it was reported.
describe("property order", () => {
	test("renders in document order, including the formerly-hoisted key names", async () => {
		const doc = new Y.Doc();
		for (const key of ["zeta", "tags", "alpha", "created"]) {
			addKey(doc, key, "text");
			setValue(doc, key, `${key}-value`);
		}
		render(<PropertiesWidget doc={doc} />);
		await screen.findByRole("button", { name: /^zeta value/ });

		const rendered = screen
			.getAllByTestId(/^property-row-/)
			.map((el) => el.getAttribute("data-testid")?.replace("property-row-", ""));
		expect(rendered).toEqual(["zeta", "tags", "alpha", "created"]);
		expect(rendered).toEqual(readRows(doc).map((r) => r.key));
	});
});

describe("the collapsible Properties heading", () => {
	test("labels the block and starts expanded", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		render(<PropertiesWidget doc={doc} />);
		await screen.findByRole("button", { name: "Rename title" });

		const summary = screen.getByTestId("note-properties-toggle");
		expect(summary).toHaveTextContent("Properties");
		expect(summary.closest("details")).toHaveAttribute("open");
	});

	// Collapsing must HIDE the rows, not unmount them: the widget's `rows` state
	// is driven by Yjs observers registered by the mounted subtree, so tearing it
	// down on collapse would stop the block tracking remote edits while closed.
	test("keeps the rows mounted while collapsed", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		setValue(doc, "title", "Hi");
		render(<PropertiesWidget doc={doc} />);
		const details = (await screen.findByTestId("note-properties-toggle")).closest(
			"details",
		) as HTMLDetailsElement;

		details.open = false;
		expect(screen.getByTestId("property-row-title")).toBeInTheDocument();

		// And a remote edit arriving while collapsed still lands.
		setValue(doc, "title", "Bye");
		await waitFor(() =>
			expect(screen.getByRole("button", { name: /^title value/, hidden: true })).toHaveTextContent(
				"Bye",
			),
		);
	});
});

// The new-property row used to be a hardcoded text input whatever type you
// picked, so `date`/`datetime` had no picker and no mm/dd/yyyy skeleton and
// `checkbox` had no box until the row was committed and re-rendered.
describe("the new-property row follows the chosen type", () => {
	// Scoped to the adder row: a note that already has properties renders a type
	// trigger per row, so an unscoped query is ambiguous.
	const pickType = async (type: string) => {
		const trigger = within(screen.getByTestId("new-property-row")).getByRole("button", {
			name: /property type/i,
		});
		fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
		fireEvent.click(trigger);
		fireEvent.click(await screen.findByRole("menuitem", { name: type }));
	};

	test.each([
		["date", "date"],
		["datetime", "datetime-local"],
		["number", "number"],
	])("renders a native %s control straight away", async (type, htmlType) => {
		render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={() => {}} />);
		await pickType(type);
		await waitFor(() =>
			expect(screen.getByLabelText("New property value")).toHaveAttribute("type", htmlType),
		);
	});

	test("renders a real checkbox for the checkbox type", async () => {
		render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={() => {}} />);
		await pickType("checkbox");
		await waitFor(() =>
			expect(screen.getByRole("checkbox", { name: "New property value" })).toBeInTheDocument(),
		);
	});

	// An unchecked checkbox is `false`, not "no value". commitNewKey skips an
	// empty value, so without seeding it the property committed with none.
	test("commits an untouched checkbox as false", async () => {
		const doc = new Y.Doc();
		render(<PropertiesWidget doc={doc} draft onAbandonDraft={() => {}} />);
		await pickType("checkbox");
		fireEvent.change(screen.getByPlaceholderText("Property name"), { target: { value: "done" } });
		// A checkbox is a button, so there is no value input to press Enter in.
		// Clicking away is the commit path for a row filled in this far.
		fireEvent.pointerDown(document.body);

		await waitFor(() => expect(readRows(doc).find((r) => r.key === "done")?.value).toBe(false));
	});

	// The picker is per-property, not a mode. Carrying the last choice forward
	// silently typed the next property as whatever the previous one was.
	test("a new row starts as text again after the previous one closes", async () => {
		const doc = new Y.Doc();
		// Needs an existing property: with none, the widget renders nothing at all
		// and there is no "Add property" button to click.
		addKey(doc, "title", "text");
		render(<PropertiesWidget doc={doc} />);
		await screen.findByRole("button", { name: "Rename title" });
		fireEvent.click(screen.getByRole("button", { name: /add property/i }));
		await pickType("date");
		await waitFor(() =>
			expect(screen.getByLabelText("New property value")).toHaveAttribute("type", "date"),
		);

		fireEvent.keyDown(screen.getByPlaceholderText("Property name"), { key: "Escape" });
		fireEvent.click(screen.getByRole("button", { name: /add property/i }));

		await waitFor(() =>
			expect(screen.getByLabelText("New property value")).toHaveAttribute("type", "text"),
		);
		expect(
			within(screen.getByTestId("new-property-row")).getByRole("button", {
				name: /property type/i,
			}),
		).toHaveAccessibleName("Property type: text");
	});
});

// Regressions found in review, each one a silent failure rather than a crash.
describe("collapsed-block and checkbox edge cases", () => {
	const pickType = async (type: string) => {
		const trigger = within(screen.getByTestId("new-property-row")).getByRole("button", {
			name: /property type/i,
		});
		fireEvent.pointerDown(trigger, { button: 0, ctrlKey: false });
		fireEvent.click(trigger);
		fireEvent.click(await screen.findByRole("menuitem", { name: type }));
	};

	// The note menu's "Add property" has no row-count guard, so it can open the
	// adder while the block is collapsed. The row is then inside a closed
	// `details`: not rendered, focus() a no-op, command apparently ignored --
	// and the dismiss listener armed, so the next outside click discards it.
	test("opening the adder expands a collapsed block", async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		const { rerender } = render(<PropertiesWidget doc={doc} onAbandonDraft={() => {}} />);
		const details = (await screen.findByTestId("note-properties-toggle")).closest(
			"details",
		) as HTMLDetailsElement;
		details.open = false;

		rerender(<PropertiesWidget doc={doc} draft onAbandonDraft={() => {}} />);

		await waitFor(() => expect(details.open).toBe(true));
		expect(screen.getByPlaceholderText("Property name")).toHaveFocus();
	});

	// Radix's Checkbox is a button with its own keydown handling; the branch
	// shipped without one, so Escape did nothing and tabbing away committed the
	// property the user was trying to abandon.
	test("Escape cancels the adder when the type is checkbox", async () => {
		const doc = new Y.Doc();
		render(<PropertiesWidget doc={doc} draft onAbandonDraft={() => {}} />);
		await pickType("checkbox");
		fireEvent.change(screen.getByPlaceholderText("Property name"), { target: { value: "done" } });

		const box = screen.getByRole("checkbox", { name: "New property value" });
		fireEvent.keyDown(box, { key: "Escape" });

		await waitFor(() => expect(screen.queryByTestId("new-property-row")).toBeNull());
		expect(readRows(doc).map((r) => r.key)).not.toContain("done");
	});

	// Choosing the type it already is is a no-op, not a reset. It used to clear
	// whatever had been typed into the value.
	test("re-picking the current type keeps the typed value", async () => {
		render(<PropertiesWidget doc={new Y.Doc()} draft onAbandonDraft={() => {}} />);
		fireEvent.change(screen.getByLabelText("New property value"), { target: { value: "hello" } });

		await pickType("text");

		await waitFor(() => expect(screen.getByLabelText("New property value")).toHaveValue("hello"));
	});
});

// The blue keys and the `?` panel are one feature: the colour says "this one
// counts", the panel says why. Both read the same table, so they cannot
// disagree about which keys count or what shape each wants.
describe("OKF keys are highlighted", () => {
	const keyInput = (name: string) => screen.getByRole("button", { name: `Rename ${name}` });

	const renderWith = async (key: string, type: PropertyType, value: unknown) => {
		const doc = new Y.Doc();
		addKey(doc, key, type);
		setValue(doc, key, value);
		render(<PropertiesWidget doc={doc} />);
		await screen.findByRole("button", { name: `Rename ${key}` });
	};

	// WIRING only. Which key/type/value combinations count is `isOkfMatch`'s
	// job and is covered exhaustively in crdt/frontmatter-doc.test.ts, where it
	// costs a function call instead of a full widget mount -- ~30 cases of
	// mounting this component is real wall-clock on a loaded machine, and slow
	// suites fail OTHER files by starving them.
	test("an indexed key renders in the accent colour", async () => {
		await renderWith("type", "text", "meeting-note");
		expect(keyInput("type")).toHaveClass("text-primary-ink");
	});

	test("a key the backend would drop stays muted", async () => {
		await renderWith("tags", "checkbox", true);
		expect(keyInput("tags")).toHaveClass("text-muted-foreground");
	});

	test("a custom key stays muted", async () => {
		await renderWith("my-own-key", "text", "whatever");
		expect(keyInput("my-own-key")).toHaveClass("text-muted-foreground");
	});

	// No per-key tooltip: the explanation lives in the `?` once, not on every row.
	test("carries no hover text of its own", async () => {
		await renderWith("type", "text", "note");
		expect(keyInput("type")).not.toHaveAttribute("title");
	});
});

describe("the Properties help panel", () => {
	const openHelp = async () => {
		const doc = new Y.Doc();
		addKey(doc, "title", "text");
		render(<PropertiesWidget doc={doc} />);
		await screen.findByRole("button", { name: "Rename title" });
		fireEvent.click(screen.getByRole("button", { name: "About properties" }));
		return screen.findByRole("dialog", { name: "About properties" });
	};

	test("explains what frontmatter is and links the standard", async () => {
		const panel = await openHelp();
		expect(panel).toHaveTextContent(/frontmatter/i);
		expect(within(panel).getByRole("link", { name: /Open Knowledge Format/i })).toHaveAttribute(
			"href",
			expect.stringContaining("okf"),
		);
	});

	// An un-highlighted key has no explanation anywhere else, so the panel has
	// to say both which keys count and what shape each one wants.
	test("lists every field with its aliases and the shape it wants", async () => {
		const panel = await openHelp();
		for (const { key, aliases, expectsLabel } of OKF_FIELD_HELP) {
			expect(panel).toHaveTextContent(key);
			expect(panel).toHaveTextContent(expectsLabel);
			for (const alias of aliases) {
				expect(panel).toHaveTextContent(alias);
			}
		}
		expect(panel).toHaveTextContent("updated");
	});

	// `filterable` is data only: no search or MCP filter exists for these
	// fields until Engram#2083, so the panel must not claim one.
	test("says who can write a nested alias and claims no filter yet", async () => {
		const panel = await openHelp();
		expect(within(panel).queryByText("filterable")).toBeNull();
		expect(panel).toHaveTextContent("only a raw edit, MCP or an AI");
	});

	// NOT asserted here: that clicking the `?` leaves the block expanded.
	// happy-dom toggles a <details> for a click on a <button> inside its
	// <summary>; no real browser does, because the button is the innermost
	// element with activation behaviour and the summary's never runs (verified
	// in Chromium; Firefox and Safari 17+ agree). An assertion here would be
	// pinning the test environment's bug, and the production code that satisfied
	// it latched a "restore the toggle" flag that then silently reverted the
	// user's NEXT collapse. Real-browser coverage lives in
	// e2e/note-properties.spec.ts instead.
	test("opening it leaves the rows in place", async () => {
		const panel = await openHelp();
		expect(panel).toBeInTheDocument();
		expect(screen.getByTestId("property-row-title")).toBeInTheDocument();
	});
});
