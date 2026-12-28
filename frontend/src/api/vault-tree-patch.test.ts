import { describe, expect, it, vi } from "vitest";
import type { VaultTree } from "./queries";
import {
	applyAttachmentEvents,
	applyFolderMarkers,
	applyHeldOps,
	applyNoteEvents,
	isUnder,
	moveAttachments,
	moveFolders,
	moveNotes,
	movesAcrossFolders,
	removeAttachments,
	removeFolders,
	removeNotes,
	renameFolders,
	renameNotes,
	upsertNote,
} from "./vault-tree-patch";

const note = (id: string, path: string) => ({
	id,
	path,
	created_at: "2026-01-01T00:00:00Z",
	updated_at: "2026-01-01T00:00:00Z",
});

const att = (id: string, path: string) => ({
	id,
	path,
	mime_type: "image/png",
	size_bytes: 1,
	mtime: 0,
	updated_at: "2026-01-01T00:00:00Z",
});

// Two top-level folders, one nested, one marker-only empty folder, and a
// decoy (`Archive2024`) whose name shares a prefix with `Archive`.
const TREE: VaultTree = {
	folders: [
		{ id: "m-arch", name: "Archive", count: 0, parent_id: null },
		{ id: null, name: "Archive/2023", count: 0, parent_id: null },
		{ id: "m-arch24", name: "Archive2024", count: 0, parent_id: null },
		{ id: "m-empty", name: "Empty", count: 0, parent_id: null },
	],
	notes: [
		note("n-root", "top.md"),
		note("n1", "Archive/a.md"),
		note("n2", "Archive/b.md"),
		note("n3", "Archive/2023/old.md"),
		note("n4", "Archive2024/decoy.md"),
	],
	attachments: [att("a1", "Archive/pic.png"), att("a2", "Archive/2023/scan.png")],
};

const paths = (t: VaultTree) => t.notes.map((n) => n.path).sort();
const countOf = (t: VaultTree, name: string) => t.folders.find((f) => f.name === name)?.count;

describe("isUnder", () => {
	it("does not treat a shared name prefix as nesting", () => {
		expect(isUnder("Archive2024/decoy.md", "Archive")).toBe(false);
		expect(isUnder("Archive/2023", "Archive")).toBe(true);
		expect(isUnder("Archive", "Archive")).toBe(true);
	});
});

describe("counts", () => {
	// Nothing calls a decrement/increment helper: count is derived from `notes`
	// after every edit, which is what makes the source/destination bookkeeping
	// impossible to get wrong.
	it("derives folder counts from the notes present", () => {
		const t = upsertNote(TREE, note("n5", "Archive/c.md"));
		expect(countOf(t, "Archive")).toBe(3);
		expect(countOf(t, "Archive/2023")).toBe(1);
		expect(countOf(t, "Empty")).toBe(0);
	});

	it("moves the count with the note, both sides at once", () => {
		const t = moveNotes(TREE, ["n1"], "Empty");
		expect(countOf(t, "Archive")).toBe(1);
		expect(countOf(t, "Empty")).toBe(1);
	});
});

describe("notes", () => {
	it("replaces the row on an upsert of a known id", () => {
		const t = upsertNote(TREE, note("n1", "Archive/renamed.md"));
		expect(t.notes.filter((n) => n.id === "n1")).toHaveLength(1);
		expect(paths(t)).toContain("Archive/renamed.md");
	});

	it("skips a rename of an id the tree has never seen", () => {
		const t = renameNotes(TREE, [{ id: "ghost", newPath: "Archive/ghost.md" }]);
		expect(paths(t)).toEqual(paths(TREE));
	});

	it("keeps the filename when moving to another folder", () => {
		const t = moveNotes(TREE, ["n1", "n3"], "Empty");
		expect(paths(t)).toContain("Empty/a.md");
		expect(paths(t)).toContain("Empty/old.md");
	});

	it("moves to the vault root", () => {
		expect(paths(moveNotes(TREE, ["n1"], ""))).toContain("a.md");
	});

	it("removes by id", () => {
		expect(removeNotes(TREE, ["n1", "n2"]).notes.map((n) => n.id)).toEqual(["n-root", "n3", "n4"]);
	});
});

describe("folders", () => {
	it("carries notes, attachments and descendant folders through a rename", () => {
		const t = renameFolders(TREE, [{ oldPath: "Archive", newPath: "Vault/Old" }]);
		expect(paths(t)).toEqual(
			[
				"Vault/Old/a.md",
				"Vault/Old/b.md",
				"Vault/Old/2023/old.md",
				"Archive2024/decoy.md",
				"top.md",
			].sort(),
		);
		expect(t.folders.map((f) => f.name).sort()).toEqual(
			["Vault/Old", "Vault/Old/2023", "Archive2024", "Empty"].sort(),
		);
		expect(t.attachments.map((a) => a.path).sort()).toEqual(
			["Vault/Old/pic.png", "Vault/Old/2023/scan.png"].sort(),
		);
	});

	it("leaves a prefix-sharing sibling alone", () => {
		const t = renameFolders(TREE, [{ oldPath: "Archive", newPath: "Old" }]);
		expect(paths(t)).toContain("Archive2024/decoy.md");
		expect(t.folders.map((f) => f.name)).toContain("Archive2024");
	});

	it("applies only the outermost move when a batch nests", () => {
		const t = renameFolders(TREE, [
			{ oldPath: "Archive", newPath: "A" },
			{ oldPath: "Archive/2023", newPath: "B" },
		]);
		expect(paths(t)).toContain("A/2023/old.md");
		expect(paths(t)).not.toContain("B/old.md");
	});

	it("deletes the whole subtree", () => {
		const t = removeFolders(TREE, ["Archive"]);
		expect(paths(t)).toEqual(["Archive2024/decoy.md", "top.md"]);
		expect(t.folders.map((f) => f.name).sort()).toEqual(["Archive2024", "Empty"]);
		expect(t.attachments).toEqual([]);
	});

	it("moves a folder under a new parent, keeping its leaf name", () => {
		const t = moveFolders(TREE, ["Archive/2023"], "Empty");
		expect(paths(t)).toContain("Empty/2023/old.md");
		expect(countOf(t, "Empty/2023")).toBe(1);
	});
});

describe("derived folder rows", () => {
	it("adds a row for a folder that only exists because a note landed in it", () => {
		const t = upsertNote(TREE, note("n9", "Brand/New/x.md"));
		expect(t.folders.find((f) => f.name === "Brand/New")).toMatchObject({ id: null, count: 1 });
	});

	it("drops a DERIVED folder once its last note leaves, but keeps an empty MARKER", () => {
		const t = moveNotes(TREE, ["n3"], "Empty");
		// Archive/2023 has no marker: the server stops listing it at zero.
		expect(t.folders.map((f) => f.name)).not.toContain("Archive/2023");
		// Archive has a marker; it stays listed at zero like any marker folder.
		const emptied = removeNotes(TREE, ["n1", "n2"]);
		expect(emptied.folders.find((f) => f.name === "Archive")).toMatchObject({ count: 0 });
	});

	it("never gives the vault root a row", () => {
		expect(upsertNote(TREE, note("n9", "root-level.md")).folders.map((f) => f.name)).not.toContain(
			"",
		);
	});
});

describe("applyNoteEvents", () => {
	it("returns the SAME tree for an echo of what it already shows", () => {
		const echo = applyNoteEvents(TREE, [
			{ kind: "upsert", id: "n1", path: "Archive/a.md", updated_at: "2026-01-01T00:00:00Z" },
		]);
		expect(echo).toBe(TREE);
	});

	// A rename is delete(old path) + upsert(new path) with one id, in no
	// guaranteed order. Both orders must end with exactly one row, at the new path.
	it("converges a rename whichever leg arrives first", () => {
		const del = { kind: "delete", id: "n1", path: "Archive/a.md" } as const;
		const up = { kind: "upsert", id: "n1", path: "Empty/a.md", updated_at: "u2" } as const;
		for (const order of [
			[del, up],
			[up, del],
		]) {
			const rows = applyNoteEvents(TREE, order).notes.filter((n) => n.id === "n1");
			expect(rows.map((n) => n.path)).toEqual(["Empty/a.md"]);
		}
	});

	it("deletes only when the path still matches", () => {
		const t = applyNoteEvents(TREE, [{ kind: "delete", id: "n1", path: "Archive/a.md" }]);
		expect(t.notes.map((n) => n.id)).not.toContain("n1");
		const stale = applyNoteEvents(TREE, [{ kind: "delete", id: "n1", path: "Old/a.md" }]);
		expect(stale).toBe(TREE);
	});

	it("inserts a note it has never seen, with its folder", () => {
		const t = applyNoteEvents(TREE, [
			{ kind: "upsert", id: "n9", path: "Fresh/x.md", updated_at: "u9" },
		]);
		expect(t.notes.find((n) => n.id === "n9")).toMatchObject({
			path: "Fresh/x.md",
			created_at: "u9",
		});
		expect(t.folders.find((f) => f.name === "Fresh")).toMatchObject({ count: 1 });
	});

	it("settles an optimistic create when the server's echo arrives", () => {
		const pendingTree = upsertNote(TREE, { ...note("n9", "Archive/new.md"), pending: true });
		const t = applyNoteEvents(pendingTree, [
			{ kind: "upsert", id: "n9", path: "Archive/new.md", updated_at: "2026-01-01T00:00:00Z" },
		]);
		expect(t.notes.find((n) => n.id === "n9")?.pending).toBeUndefined();
	});
});

describe("movesAcrossFolders", () => {
	it("flags a note moving to another folder (maybe a folder rename in disguise)", () => {
		expect(movesAcrossFolders(TREE, [{ kind: "upsert", id: "n1", path: "Other/a.md" }])).toBe(true);
	});

	// The tree often doesn't know the note (CRDT-origin creates broadcast no
	// note_changed). The rename's delete leg still gives the move away.
	it("flags a folder rename of notes the tree has never seen", () => {
		expect(
			movesAcrossFolders(TREE, [
				{ kind: "upsert", id: "ghost", path: "Renamed/x.md" },
				{ kind: "delete", id: "ghost", path: "Inbox/x.md" },
			]),
		).toBe(true);
	});

	it("flags a delete leg that arrives after its upsert already inserted the row", () => {
		const after = applyNoteEvents(TREE, [{ kind: "upsert", id: "ghost", path: "Renamed/x.md" }]);
		expect(movesAcrossFolders(after, [{ kind: "delete", id: "ghost", path: "Inbox/x.md" }])).toBe(
			true,
		);
	});

	it("does not flag an edit, a same-folder rename, a create, or a delete", () => {
		expect(
			movesAcrossFolders(TREE, [
				{ kind: "upsert", id: "n1", path: "Archive/a.md", updated_at: "u2" },
				{ kind: "upsert", id: "n2", path: "Archive/renamed.md" },
				{ kind: "delete", id: "n2", path: "Archive/b.md" },
				{ kind: "upsert", id: "n9", path: "Anywhere/new.md" },
				{ kind: "delete", id: "n3", path: "Archive/2023/old.md" },
			]),
		).toBe(false);
	});
});

describe("applyAttachmentEvents", () => {
	const tree: VaultTree = { folders: [], notes: [], attachments: [att("a1", "docs/pic.png")] };
	const meta = { mime_type: "image/jpeg", size_bytes: 9, mtime: 5 };

	it("updates a known path in place, keeping its id", () => {
		const next = applyAttachmentEvents(tree, [{ kind: "upsert", path: "docs/pic.png", ...meta }]);
		expect(next?.attachments).toEqual([{ ...att("a1", "docs/pic.png"), ...meta }]);
	});

	it("removes a deleted path", () => {
		const next = applyAttachmentEvents(tree, [{ kind: "delete", path: "docs/pic.png" }]);
		expect(next?.attachments).toEqual([]);
	});

	// An echo of what the tree already shows must not redraw anything.
	it("returns the SAME tree for an echo or a delete of an unknown path", () => {
		const a = att("a1", "docs/pic.png");
		expect(
			applyAttachmentEvents(tree, [
				{ kind: "upsert", path: a.path, mime_type: a.mime_type, size_bytes: 1, mtime: 0 },
				{ kind: "delete", path: "gone.png" },
			]),
		).toBe(tree);
	});

	it("inserts an unknown path when the event carries an id", () => {
		const row = att("a2", "new.png");
		const next = applyAttachmentEvents(tree, [{ kind: "upsert", ...row }]);
		expect(next?.attachments).toContainEqual(row);
	});

	// The sidebar and the attachment page address rows by id, and a broadcast
	// carries none: building a row without one would be a broken link.
	it("returns null for an unknown path with no id", () => {
		expect(applyAttachmentEvents(tree, [{ kind: "upsert", path: "new.png", ...meta }])).toBeNull();
	});
});

describe("immutability", () => {
	// React Query compares by reference to decide whether to notify observers,
	// so an in-place edit applies and renders nothing.
	it("never mutates the input tree", () => {
		const before = JSON.stringify(TREE);
		removeNotes(TREE, ["n1"]);
		moveNotes(TREE, ["n1"], "Empty");
		renameFolders(TREE, [{ oldPath: "Archive", newPath: "X" }]);
		removeFolders(TREE, ["Archive"]);
		upsertNote(TREE, note("n9", "z.md"));
		expect(JSON.stringify(TREE)).toBe(before);
	});
});

describe("applyFolderMarkers", () => {
	it("adds an empty marker folder with its id and parent", () => {
		const t = applyFolderMarkers(TREE, [{ id: "m-new", name: "Archive/New" }]);
		expect(t.folders.find((f) => f.name === "Archive/New")).toEqual({
			id: "m-new",
			name: "Archive/New",
			count: 0,
			parent_id: "m-arch",
		});
	});

	it("takes over a derived row and re-parents its direct children only", () => {
		// A derived row exists only while a note is filed in it.
		const t = applyFolderMarkers(
			{
				...TREE,
				folders: [
					...TREE.folders,
					{ id: null, name: "Archive/2023/q1", count: 1, parent_id: null },
				],
				notes: [...TREE.notes, note("n5", "Archive/2023/q1/x.md")],
			},
			[{ id: "m-2023", name: "Archive/2023" }],
		);
		expect(t.folders.find((f) => f.name === "Archive/2023")?.id).toBe("m-2023");
		expect(t.folders.find((f) => f.name === "Archive/2023")?.count).toBe(1);
		expect(t.folders.find((f) => f.name === "Archive/2023/q1")?.parent_id).toBe("m-2023");
		expect(t.folders.find((f) => f.name === "Archive2024")?.parent_id).toBeNull();
	});

	it("returns the SAME tree for markers it already holds, an empty list, or the root", () => {
		expect(applyFolderMarkers(TREE, [{ id: "m-empty", name: "Empty" }])).toBe(TREE);
		expect(applyFolderMarkers(TREE, [])).toBe(TREE);
		expect(applyFolderMarkers(TREE, [{ id: "m-root", name: "" }])).toBe(TREE);
	});

	it("does not mutate its input", () => {
		const before = structuredClone(TREE);
		applyFolderMarkers(TREE, [{ id: "m-new", name: "New" }]);
		expect(TREE).toEqual(before);
	});
});

describe("attachment patches", () => {
	const tree: VaultTree = {
		folders: [],
		notes: [],
		attachments: [att("a1", "a.zip"), att("a2", "pics/b.png")],
	};

	it("moveAttachments re-paths by old path and keeps the id", () => {
		const next = moveAttachments(tree, [{ oldPath: "a.zip", newPath: "files/c.zip" }]);
		expect(next.attachments.map((a) => [a.id, a.path])).toEqual([
			["a1", "files/c.zip"],
			["a2", "pics/b.png"],
		]);
	});

	it("moveAttachments with no match returns the same tree", () => {
		expect(moveAttachments(tree, [{ oldPath: "nope", newPath: "x" }])).toBe(tree);
	});

	it("removeAttachments drops by path", () => {
		expect(removeAttachments(tree, ["pics/b.png"]).attachments.map((a) => a.id)).toEqual(["a1"]);
	});
});

describe("applyHeldOps", () => {
	it("does not search the list for edits to notes the server has", () => {
		const tree: VaultTree = { folders: [], attachments: [], notes: [note("a", "a.md")] };
		const find = vi.spyOn(tree.notes, "find");
		const op = {
			id: "1",
			kind: "text" as const,
			docId: "a",
			payload: { path: "a.md" },
			enqueuedAt: 0,
			attempts: 0,
			edit: true,
		};
		expect(applyHeldOps(tree, [op])).toBe(tree);
		expect(find).not.toHaveBeenCalled();
	});
});
