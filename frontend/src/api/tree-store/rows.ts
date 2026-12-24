import type { VaultTree } from "../queries";
import { joinPath } from "../vault-tree-patch";

/** A row as `/vault/tree/page` sends it: its own name and the folder it is in,
 *  so moving or renaming a folder is one row. A few old rows carry `path`. */
interface Placed {
	id: string;
	name?: string;
	path?: string;
	parent_id: string | null;
}
function byKey<T>(key: (row: T) => string) {
	return (a: T, b: T): number => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0);
}

/** Each folder's path, null when a folder above it is missing. Walks up with a
 *  list, not recursion, and a loop in bad data ends as null. */
function folderPaths(folders: ReadonlyMap<string, FolderRow>): Map<string, string | null> {
	const paths = new Map<string, string | null>();
	for (const start of folders.values()) {
		const open: FolderRow[] = [];
		let at: FolderRow | undefined = start;
		let base: string | null = "";
		while (at && !paths.has(at.id)) {
			paths.set(at.id, null);
			open.push(at);
			if (at.path !== undefined || at.parent_id === null) {
				break;
			}
			const up = folders.get(at.parent_id);
			if (!up || paths.has(up.id)) {
				base = up ? (paths.get(up.id) ?? null) : null;
				break;
			}
			at = up;
		}
		for (const f of open.reverse()) {
			base = f.path ?? (base === null ? null : joinPath(base, f.name ?? ""));
			paths.set(f.id, base);
		}
	}
	return paths;
}

export interface FolderRow extends Placed {
	kind: "folder";
	/** Not made by hand: it is there because something is in it. */
	implied?: boolean;
}
export interface NoteRow extends Placed {
	kind: "note";
	created_at: string;
	updated_at: string;
}
export interface FileRow extends Placed {
	kind: "file";
	mime_type: string;
	size_bytes: number;
	mtime: number;
	updated_at: string;
}
export type TreeRow = FolderRow | NoteRow | FileRow;

/** The id of each folder by its path. */
export function folderIds(rows: Iterable<TreeRow>): Map<string, string> {
	const folders = new Map<string, FolderRow>();
	for (const row of rows) {
		if (row.kind === "folder") {
			folders.set(row.id, row);
		}
	}
	const ids = new Map<string, string>();
	for (const [id, path] of folderPaths(folders)) {
		if (path) {
			ids.set(path, id);
		}
	}
	return ids;
}

/** The rows as the `VaultTree` every tree reader takes. A row whose folder is
 *  not here (still to come, or deleted) is left out, never shown at the root.
 *  `part`: more rows are to come, so an implied folder with nothing in it yet is
 *  listed too, or nobody could open it. */
export function toVaultTree(rows: Iterable<TreeRow>, { part = false } = {}): VaultTree {
	const folders = new Map<string, FolderRow>();
	const notes: NoteRow[] = [];
	const files: FileRow[] = [];
	for (const row of rows) {
		if (row.kind === "folder") {
			folders.set(row.id, row);
		} else if (row.kind === "note") {
			notes.push(row);
		} else {
			files.push(row);
		}
	}

	const paths = folderPaths(folders);
	const pathOf = (row: TreeRow): string | null => {
		if (row.path !== undefined) {
			return row.path;
		}
		const dir = row.parent_id === null ? "" : paths.get(row.parent_id);
		return dir === undefined || dir === null ? null : joinPath(dir, row.name ?? "");
	};

	const counts = new Map<string, number>();
	const tree: VaultTree = { folders: [], notes: [], attachments: [] };
	for (const n of notes) {
		const path = pathOf(n);
		if (path === null) {
			continue;
		}
		tree.notes.push({ id: n.id, path, created_at: n.created_at, updated_at: n.updated_at });
		if (n.parent_id !== null) {
			counts.set(n.parent_id, (counts.get(n.parent_id) ?? 0) + 1);
		}
	}
	for (const f of files) {
		const path = pathOf(f);
		if (path !== null) {
			const { mime_type, size_bytes, mtime, updated_at } = f;
			tree.attachments.push({ id: f.id, path, mime_type, size_bytes, mtime, updated_at });
		}
	}
	for (const f of folders.values()) {
		const name = paths.get(f.id);
		const count = counts.get(f.id) ?? 0;
		// `/vault/tree` lists an implied folder only for its own notes, with no
		// id: readers take a null id as "goes away when its last note does".
		if (name && (!f.implied || count > 0 || part)) {
			const parent = f.implied || f.parent_id === null ? undefined : folders.get(f.parent_id);
			const parent_id = parent && !parent.implied ? parent.id : null;
			tree.folders.push({ id: f.implied ? null : f.id, name, count, parent_id });
		}
	}
	tree.folders.sort(byKey((f) => f.name));
	tree.notes.sort(byKey((n) => n.path));
	tree.attachments.sort(byKey((a) => a.path));
	return tree;
}
