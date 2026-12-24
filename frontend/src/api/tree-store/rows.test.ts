import { describe, expect, it } from "vitest";
import { type TreeRow, toVaultTree } from "./rows";

const folder = (id: string, name: string, parent_id: string | null, implied = false): TreeRow => ({
	kind: "folder",
	id,
	name,
	parent_id,
	...(implied ? { implied } : {}),
});
const note = (id: string, name: string, parent_id: string | null): TreeRow => ({
	kind: "note",
	id,
	name,
	parent_id,
	created_at: "c",
	updated_at: "u",
});

describe("toVaultTree", () => {
	it("builds paths from parents that come in any order", () => {
		const tree = toVaultTree([
			note("n", "x.md", "c"),
			folder("c", "C", "b"),
			folder("a", "A", null),
			folder("b", "B", "a"),
			note("r", "root.md", null),
		]);
		expect(tree.notes.map((n) => n.path)).toEqual(["A/B/C/x.md", "root.md"]);
		expect(tree.folders).toEqual([
			{ id: "a", name: "A", count: 0, parent_id: null },
			{ id: "b", name: "A/B", count: 0, parent_id: "a" },
			{ id: "c", name: "A/B/C", count: 1, parent_id: "b" },
		]);
	});

	it("lists an implied folder only for its own notes, without an id", () => {
		const tree = toVaultTree([
			folder("a", "A", null, true),
			folder("b", "B", "a", true),
			note("n", "x.md", "b"),
		]);
		expect(tree.folders).toEqual([{ id: null, name: "A/B", count: 1, parent_id: null }]);
	});

	it("leaves out what sits under a folder that is not here", () => {
		const tree = toVaultTree([folder("b", "B", "gone"), note("n", "x.md", "b")]);
		expect(tree).toEqual({ folders: [], notes: [], attachments: [] });
	});

	it("ends on a parent loop", () => {
		const tree = toVaultTree([folder("a", "A", "b"), folder("b", "B", "a"), note("n", "x", "a")]);
		expect(tree.notes).toEqual([]);
	});

	it("takes a stored path as it is", () => {
		const old = { kind: "note", id: "n", path: "Old/x.md", parent_id: null } as TreeRow;
		expect(toVaultTree([old]).notes[0]?.path).toBe("Old/x.md");
	});

	it("handles a chain thousands of folders deep", () => {
		const rows: TreeRow[] = [folder("0", "d", null)];
		for (let i = 1; i < 5000; i++) {
			rows.unshift(folder(String(i), "d", String(i - 1)));
		}
		expect(toVaultTree(rows).folders).toHaveLength(5000);
	});
});
