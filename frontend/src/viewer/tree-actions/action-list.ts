import {
	BookOpen,
	Copy,
	FilePlus,
	FolderInput,
	FolderPlus,
	Link2,
	ListPlus,
	type LucideIcon,
	Pencil,
	SquareCode,
	TextCursorInput,
	Trash2,
} from "lucide-react";
import { msg } from "@/i18n/msg";
import type { Tn } from "@/i18n/translate";
import type { MsgKey, UIText } from "@/i18n/ui-text";

// Keyed by id rather than carried on each Action — the three lists below repeat
// the same ids, so one map keeps a single icon per action instead of three.
const ACTION_ICONS: Record<ActionId, LucideIcon> = {
	"new-note": FilePlus,
	"new-folder": FolderPlus,
	// Pencil belongs to the Edit VIEW MODE, not to rename: the note kebab shows
	// both, and the header's reading/editing toggle already uses Pencil for the
	// mode. Rename gets the text-field glyph so one pencil means one thing.
	rename: TextCursorInput,
	move: FolderInput,
	duplicate: Copy,
	"copy-wikilink": Link2,
	delete: Trash2,
	"add-property": ListPlus,
	"view-rendered": Pencil,
	"view-raw": SquareCode,
	"view-reading": BookOpen,
};

const FILE_ACTIONS: readonly Action[] = [
	{ id: "rename", label: msg("Rename") },
	{ id: "move", label: msg("Move to…") },
	{ id: "duplicate", label: msg("Duplicate") },
	{ id: "copy-wikilink", label: msg("Copy wikilink") },
	{ id: "delete", label: msg("Delete"), destructive: true },
];

// Creation first — the common right-click intent on a folder is "put something
// in here". These target the right-clicked folder, not the toolbar's active
// one, so the labels say "here" rather than reading as global actions.
const FOLDER_ACTIONS: readonly Action[] = [
	{ id: "new-note", label: msg("New note here") },
	{ id: "new-folder", label: msg("New subfolder") },
	{ id: "rename", label: msg("Rename") },
	{ id: "move", label: msg("Move to…") },
	{ id: "delete", label: msg("Delete"), destructive: true },
];

// Attachments are binary blobs — no duplicate/copy-wikilink.
const ATTACHMENT_ACTIONS: readonly Action[] = [
	{ id: "rename", label: msg("Rename") },
	{ id: "move", label: msg("Move to…") },
	{ id: "delete", label: msg("Delete"), destructive: true },
];

// Right-clicking empty tree space acts on the vault root. No rename/move/delete
// — the root isn't a folder you can address — so it's creation only, and the
// labels drop the "here" since there's no folder being pointed at.
const ROOT_ACTIONS: readonly Action[] = [
	{ id: "new-note", label: msg("New note") },
	{ id: "new-folder", label: msg("New folder") },
];

/** What acts on everything in a folder, or on a row the lists must hold. */
const NEEDS_WHOLE_TREE: ReadonlySet<ActionId> = new Set(["rename", "move", "delete"]);

interface Translator {
	tn: Tn;
}

export type ActionId =
	| "new-note"
	| "new-folder"
	| "rename"
	| "move"
	| "duplicate"
	| "copy-wikilink"
	| "delete"
	| "add-property"
	| "view-rendered"
	| "view-raw"
	| "view-reading";

// A msg() key for the fixed menus, rendered through t(); selectionActions() builds
// counted labels already translated (UIText) and flags them, so menus never
// pass translated text back through t() as if it were a key.
export type Action = {
	id: ActionId;
	destructive?: boolean;
	/** Set by `noteMenuActions` for the current view mode. The tree omits it. */
	active?: boolean;
	/** Shown, not to be picked now. */
	disabled?: boolean;
} & ({ label: MsgKey; translated?: undefined } | { label: UIText; translated: true });

// Every folder gets the same menu, derived or not. A derived folder has no id
// to send to the id-keyed batch endpoints, but rename, move and delete all have
// path-based routes (`POST /folders/rename`, `DELETE /folders/*path`), so the
// call site picks the right one — the user shouldn't see a lesser menu for a
// distinction that's purely about how the backend stores the folder.
export function actionsFor({
	kind,
}: {
	kind: "file" | "folder" | "attachment" | "root";
}): readonly Action[] {
	if (kind === "root") {
		return ROOT_ACTIONS;
	}
	if (kind === "folder") {
		return FOLDER_ACTIONS;
	}
	if (kind === "attachment") {
		return ATTACHMENT_ACTIONS;
	}
	return FILE_ACTIONS;
}

// The menu for a multi-selection. Only actions that mean the same thing for
// every row: rename and duplicate are per-item, and creation needs ONE target
// folder. Labels carry the count so it's obvious the action hits them all.
//
// These labels carry a count, so they are built per call with the caller's
// translator (`useT()`).
export function selectionActions(
	kinds: readonly ("file" | "folder" | "attachment")[],
	{ tn }: Translator,
): readonly Action[] {
	const notes = kinds.filter((k) => k === "file").length;
	return [
		{
			id: "move",
			label: tn({ one: "Move {count} item to…", other: "Move {count} items to…" }, kinds.length),
			translated: true,
		},
		...(notes > 0
			? [
					{
						id: "copy-wikilink" as const,
						label: tn({ one: "Copy wikilink", other: "Copy {count} wikilinks" }, notes),
						translated: true as const,
					},
				]
			: []),
		{
			id: "delete",
			label: tn({ one: "Delete {count} item", other: "Delete {count} items" }, kinds.length),
			translated: true,
			destructive: true,
		},
	];
}

export type ViewMode = "rendered" | "raw" | "reading";

// The note page's kebab. Deliberately NOT part of `actionsFor` — that function
// answers "what can you do to a tree node", and the view modes are a property
// of the open editor, not of the file.
export function noteMenuActions(mode: ViewMode): readonly Action[] {
	return [
		// Label, not id: `view-rendered`/`"rendered"` stay put through the whole
		// state machine (note-page's ViewMode, NoteEditor's compartment). Only the
		// three strings a user reads are Edit / Raw / Reading.
		{ id: "view-rendered", label: msg("Edit"), active: mode === "rendered" },
		{ id: "view-raw", label: msg("Raw"), active: mode === "raw" },
		{ id: "view-reading", label: msg("Reading"), active: mode === "reading" },
		{ id: "rename", label: msg("Rename") },
		{ id: "move", label: msg("Move to…") },
		{ id: "duplicate", label: msg("Duplicate") },
		{ id: "copy-wikilink", label: msg("Copy wikilink") },
		{ id: "add-property", label: msg("Add property") },
		{ id: "delete", label: msg("Delete"), destructive: true },
	];
}

export { ACTION_ICONS };

/** Whether a divider goes above this row: one before the file actions, one
 *  before the destructive action. Shared by the
 *  desktop dropdown and the mobile drawer so both group the same way. */
export function startsGroup(action: Action, index: number): boolean {
	return index > 0 && (action.id === "rename" || Boolean(action.destructive));
}

/** `actions` while the tree is still loading: a folder's contents are not known. */
export function whileLoading(actions: readonly Action[]): readonly Action[] {
	return actions.map((a) => (NEEDS_WHOLE_TREE.has(a.id) ? { ...a, disabled: true } : a));
}
