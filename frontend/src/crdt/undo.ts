import * as Y from "yjs";
import {
	CONTENT_KEY,
	FRONTMATTER_KEY,
	frontmatterMaps,
	ORDER_KEY,
	RAW_FRONTMATTER_KEY,
	rawMap,
	TYPES_KEY,
} from "./frontmatter-doc";

const managers = new WeakMap<Y.Doc, Y.UndoManager>();

// Inputs that keep their own native undo for the text being typed.
const NON_TEXT_INPUTS = new Set([
	"checkbox",
	"radio",
	"button",
	"submit",
	"reset",
	"date",
	"datetime-local",
	"color",
	"range",
	"file",
]);

function isTextEntry(el: EventTarget | null): boolean {
	if (!(el instanceof HTMLElement)) {
		return false;
	}
	if (el instanceof HTMLTextAreaElement || el.isContentEditable) {
		return true;
	}
	return el instanceof HTMLInputElement && !NON_TEXT_INPUTS.has(el.type);
}

/** Origin of `dropStaleSpans`' write. Not `null`, which would make it an undo step
 *  of its own, and not REMOTE_ORIGIN, which would keep it from being sent. */
const SPAN_CLEANUP = "undo-span-cleanup";

/** The keys an undo or redo changed in one frontmatter map. */
function keysChangedIn(changed: Y.Transaction["changedParentTypes"], map: Y.Map<string>) {
	const events = [...changed].find(([type]) => Object.is(type, map))?.[1] ?? [];
	return new Set(events.flatMap((e) => (e instanceof Y.YMapEvent ? [...e.keysChanged] : [])));
}

/**
 * A property edit clears the key's raw span, so undoing it brings the span
 * back, and every reader writes a span in place of the value. Drop it again
 * when it would cover a value this undo did not touch (another device wrote it
 * since), or when the key has left the order: a hidden span only blocks the name.
 */
function dropStaleSpans(doc: Y.Doc, changed: Y.Transaction["changedParentTypes"]): void {
	const { values, order } = frontmatterMaps(doc);
	const raws = rawMap(doc);
	const own = keysChangedIn(changed, values);
	const shown = new Set(order.toArray());
	const stale = [...keysChangedIn(changed, raws)].filter(
		(key) => raws.has(key) && (!shown.has(key) || (values.has(key) && !own.has(key))),
	);
	if (stale.length > 0) {
		doc.transact(() => {
			for (const key of stale) {
				raws.delete(key);
			}
		}, SPAN_CLEANUP);
	}
}

/**
 * The note's one undo history: body text AND every frontmatter type, so Ctrl+Z
 * walks back a property edit the same as a typed word, in the order they were
 * made. The editor hands this to yCollab (so its Ctrl+Z keymap and the mobile
 * keyboard bar drive it), and the note page's document keydown listener
 * (undoKeyHandler) drives it everywhere else, so both reach the SAME stack.
 * Keyed on the doc; dies with it.
 *
 * Tracks the default `null` origin, which is what local `doc.transact` and the
 * editor's sync origin (added by yCollab) produce. Remote updates arrive with
 * a provider origin and are never captured.
 */
export function undoManagerFor(doc: Y.Doc): Y.UndoManager {
	let um = managers.get(doc);
	if (!um) {
		um = new Y.UndoManager([
			doc.getText(CONTENT_KEY),
			doc.getMap(FRONTMATTER_KEY),
			doc.getArray(ORDER_KEY),
			doc.getMap(TYPES_KEY),
			doc.getMap(RAW_FRONTMATTER_KEY),
		]);
		um.on("stack-item-popped", ({ changedParentTypes }) => dropStaleSpans(doc, changedParentTypes));
		managers.set(doc, um);
	}
	return um;
}

/**
 * Document keydown listener for Ctrl/Cmd+Z, Ctrl/Cmd+Shift+Z and Ctrl/Cmd+Y
 * when focus is NOT in a text field: after removing a tag chip, ticking a
 * checkbox, or with nothing focused. The editor handles its own keys (and
 * marks them handled), and a property text field keeps native undo for the
 * characters being typed.
 */
// The chords mirror y-codemirror.next's yUndoManagerKeymap (Mod-z, Mod-y,
// Mod-Shift-z), which the editor binds; keep the two in step.
export function undoKeyHandler(doc: Y.Doc): (e: KeyboardEvent) => void {
	return (e) => {
		if (e.defaultPrevented || !(e.ctrlKey || e.metaKey) || e.altKey || isTextEntry(e.target)) {
			return;
		}
		const key = e.key.toLowerCase();
		const redo = key === "y" || (key === "z" && e.shiftKey);
		if (key !== "z" && key !== "y") {
			return;
		}
		e.preventDefault();
		const um = undoManagerFor(doc);
		if (redo) {
			um.redo();
		} else {
			um.undo();
		}
	};
}
