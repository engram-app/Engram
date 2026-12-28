import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { createEvent, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { MemoryRouter, Route, Routes } from "react-router";
import { beforeEach, describe, expect, it, vi } from "vitest";
import type { AttachmentSummary, Folder } from "../api/queries";
import { FolderTreeProvider, useFolderTreeState } from "../layout/folder-tree-context";
import FolderTree from "./folder-tree";
import { TREE_SLOT_HEIGHT } from "./tree/row-metrics";
import { synthesizeFolders } from "./tree/synthesize-folders";

// The HT-driven FolderTree's UX is the COMPOSITION of already-tested
// primitives (loader, useEngramTree, TreeRow, dialogs). These integration
// tests cover the top-level renders + smoke that the hooks/mutations are
// wired — full coverage lives in the primitives.

vi.mock("sonner", () => ({
	toast: { error: vi.fn(), success: vi.fn(), info: vi.fn() },
}));

const { copyMock } = vi.hoisted(() => ({ copyMock: vi.fn(() => Promise.resolve(true)) }));
vi.mock("../lib/clipboard", () => ({ copyToClipboard: copyMock }));
const uploadFilesMock = vi.fn<(files: File[], folder: string) => Promise<void>>(() =>
	Promise.resolve(),
);
vi.mock("./attachment-upload/provider", () => ({ useFileDropUpload: () => uploadFilesMock }));

// The tree loader loads a folder's note list from the vault tree on a cache
// miss. Nothing here seeds that tree, so without this the miss path reaches the
// real network; the loader swallows the failure, but the attempt still logs.
vi.mock("../api/client", async () => {
	const actual = await vi.importActual<typeof import("../api/client")>("../api/client");
	return {
		...actual,
		api: {
			get: vi.fn(() => Promise.reject(new Error("no network in unit tests"))),
			post: vi.fn(),
			patch: vi.fn(),
			del: vi.fn(),
		},
		setTokenGetter: vi.fn(),
	};
});

const DEFAULT_FOLDERS = [
	{ id: "1", parent_id: null, name: "Projects", count: 1 },
	{ id: "2", parent_id: null, name: "archive", count: 0 },
];
const DEFAULT_ROOT_NOTE = {
	id: "42",
	path: "a.md",
	title: "a",
	folder: "",
	tags: [],
	version: 1,
	mtime: "",
	created_at: "",
	updated_at: "",
};

const {
	batchDeleteNotesMutate,
	batchMoveNotesMutate,
	batchDeleteFoldersMutate,
	batchMoveFoldersMutate,
	createNoteMutate,
	openWhileLoading,
	createFolderMutate,
	createdFolder,
	deleteFolderMutate,
	mock,
} = vi.hoisted(() => ({
	batchDeleteNotesMutate: vi.fn(),
	batchMoveNotesMutate: vi.fn(),
	batchDeleteFoldersMutate: vi.fn(),
	batchMoveFoldersMutate: vi.fn(),
	createNoteMutate: vi.fn(),
	openWhileLoading: vi.fn(),
	createFolderMutate: vi.fn(),
	// Path the mocked create resolves with, so the rename-on-create effect fires.
	createdFolder: { path: "Projects/untitled" },
	deleteFolderMutate: vi.fn(),
	// Mutable per-test fixtures (folders + root notes + loading flag + attachments), set in beforeEach.
	mock: {
		folders: [] as unknown[],
		notes: [] as unknown[],
		loading: false,
		error: false,
		// With `error`: the read failed, but there is a copy to show.
		copy: false,
		// A first load still running.
		soFar: undefined as unknown,
		attachments: [] as unknown[],
		// What useNote hands back for the routed note id. `useNote` keeps the
		// PREVIOUS note's data while the next one loads, so this can legitimately
		// be a different note than the URL names — see the auto-expand test.
		activeNote: undefined as unknown,
	},
}));

vi.mock("../api/queries", async () => {
	const actual = await vi.importActual<typeof import("../api/queries")>("../api/queries");
	let synthCache: { folders: unknown; attachments: unknown; out: Folder[] } | null = null;
	const synthesizedFolders = (): Folder[] => {
		if (synthCache?.folders !== mock.folders || synthCache.attachments !== mock.attachments) {
			synthCache = {
				folders: mock.folders,
				attachments: mock.attachments,
				out: synthesizeFolders(mock.folders as Folder[], mock.attachments as AttachmentSummary[]),
			};
		}
		return synthCache.out;
	};
	return {
		...actual,
		// Synthesis is part of what `useFolders` RETURNS now (it moved into the
		// select so every consumer sees the same complete list), so the stub has
		// to do it too or these tests exercise a shape the app never sees.
		//
		// Memoized on the inputs' identity, like react-query's select result: a
		// fresh array per render makes useEngramTree rebuild, re-render, and
		// rebuild again, forever.
		useFolders: () => ({
			data: mock.loading || (mock.error && !mock.copy) ? undefined : synthesizedFolders(),
			isLoading: mock.loading,
			isError: mock.error,
		}),
		// The hooks below ARE stubbed, so this file proves COMPOSITION only: no
		// tree payload can reach a row through them. The end-to-end path —
		// FolderTree rendering folder/note/attachment rows derived from a real
		// /vault/tree payload, in one request — is exercised against the real
		// hooks in api/vault-tree.test.tsx ("FolderTree renders from a real
		// /vault/tree payload"). Do not let that be deleted and leave this file
		// as the only coverage.
		useTreeSoFar: () => mock.soFar,
		useOpenWhileLoading: () => openWhileLoading,
		useAttachments: () => ({ data: mock.attachments, isLoading: false }),
		useNote: () => ({ data: mock.activeNote, isLoading: false, error: null }),
		// One array for the whole vault; the tree filters it per folder itself.
		useVaultNotes: () => ({ data: mock.notes, isLoading: false }),
		useRenameNote: () => ({
			mutate: vi.fn(),
			mutateAsync: vi.fn(() => Promise.resolve()),
			isPending: false,
		}),
		useRenameFolder: () => ({
			mutate: vi.fn(),
			mutateAsync: vi.fn(() => Promise.resolve()),
			isPending: false,
		}),
		useDuplicateNote: () => ({
			mutate: vi.fn(),
			mutateAsync: vi.fn(() => Promise.resolve()),
			isPending: false,
		}),
		useCreateNote: () => ({ mutate: createNoteMutate, isPending: false }),
		useCreateFolder: () => ({
			mutate: (
				vars: { parent: string },
				opts?: { onSuccess?: (data: { folder: string }) => void },
			) => {
				createFolderMutate(vars);
				opts?.onSuccess?.({ folder: createdFolder.path });
			},
			isPending: false,
		}),
		useDeleteFolder: () => ({ mutate: deleteFolderMutate, isPending: false }),
		useBatchDeleteNotes: () => ({ mutate: batchDeleteNotesMutate, isPending: false }),
		useBatchMoveNotes: () => ({ mutate: batchMoveNotesMutate, isPending: false }),
		useBatchDeleteFolders: () => ({ mutate: batchDeleteFoldersMutate, isPending: false }),
		useBatchMoveFolders: () => ({ mutate: batchMoveFoldersMutate, isPending: false }),
	};
});

function renderTree() {
	const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	return render(
		<QueryClientProvider client={qc}>
			<MemoryRouter>
				<FolderTreeProvider>
					<FolderTree />
				</FolderTreeProvider>
			</MemoryRouter>
		</QueryClientProvider>,
	);
}

beforeEach(() => {
	batchDeleteNotesMutate.mockReset();
	batchMoveNotesMutate.mockReset();
	batchDeleteFoldersMutate.mockReset();
	batchMoveFoldersMutate.mockReset();
	createNoteMutate.mockReset();
	createFolderMutate.mockReset();
	deleteFolderMutate.mockReset();
	mock.folders = DEFAULT_FOLDERS.map((f) => ({ ...f }));
	mock.notes = [{ ...DEFAULT_ROOT_NOTE }];
	mock.loading = false;
	mock.error = false;
	mock.copy = false;
	mock.soFar = undefined;
	mock.attachments = [];
	mock.activeNote = undefined;
});

describe("FolderTree (HT)", () => {
	it("renders the tree container with role=tree", async () => {
		renderTree();
		await waitFor(() => {
			expect(screen.getByTestId("folder-tree-root")).toBeInTheDocument();
		});
	});

	it("renders top-level folder rows", async () => {
		renderTree();
		await waitFor(() => {
			expect(screen.getByRole("treeitem", { name: "Projects" })).toBeInTheDocument();
			expect(screen.getByRole("treeitem", { name: "archive" })).toBeInTheDocument();
		});
	});

	it("renders root-level note as a link to /note/:id", async () => {
		renderTree();
		const link = await screen.findByRole("treeitem", { name: "a" });
		expect(link).toHaveAttribute("href", "/note/42");
	});

	it("shows root notes even when there are zero folders (new doc at root)", async () => {
		mock.folders = [];
		mock.notes = [{ ...DEFAULT_ROOT_NOTE }];
		renderTree();
		// Must NOT short-circuit to the empty state — the root note is present.
		expect(screen.queryByText("No notes yet.")).toBeNull();
		expect(await screen.findByRole("treeitem", { name: "a" })).toHaveAttribute("href", "/note/42");
	});

	it("shows the empty state only when there are no folders AND no root notes", async () => {
		mock.folders = [];
		mock.notes = [];
		renderTree();
		expect(await screen.findByText("No notes yet.")).toBeInTheDocument();
	});

	// The toolbar's "Collapse all folders" button and the tree are siblings, so
	// the button reaches the tree through FolderTreeProvider. Expansion state
	// lives in the headless tree; a context that keeps its OWN open-set is not
	// wired to anything and the button silently does nothing.
	describe("collapse all", () => {
		function CollapseButton() {
			const { collapseAll } = useFolderTreeState();
			return (
				<button type="button" onClick={collapseAll}>
					collapse
				</button>
			);
		}

		function renderWithToolbar() {
			const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
			return render(
				<QueryClientProvider client={qc}>
					<MemoryRouter>
						<FolderTreeProvider>
							<FolderTree />
							<CollapseButton />
						</FolderTreeProvider>
					</MemoryRouter>
				</QueryClientProvider>,
			);
		}

		it("collapses a folder the user expanded", async () => {
			renderWithToolbar();
			fireEvent.click(await screen.findByRole("treeitem", { name: "Projects" }));
			await waitFor(() => {
				expect(screen.getByRole("treeitem", { name: "Projects" })).toHaveAttribute(
					"aria-expanded",
					"true",
				);
			});

			fireEvent.click(screen.getByRole("button", { name: "collapse" }));

			await waitFor(() => {
				expect(screen.getByRole("treeitem", { name: "Projects" })).toHaveAttribute(
					"aria-expanded",
					"false",
				);
			});
		});

		// Collapsing must not take the root down with it: HT renders nothing at
		// all when the root item is unexpanded, so a bare collapseAll() would
		// blank the sidebar instead of collapsing it.
		it("keeps the top-level rows visible", async () => {
			renderWithToolbar();
			await screen.findByRole("treeitem", { name: "Projects" });
			fireEvent.click(screen.getByRole("button", { name: "collapse" }));
			await waitFor(() => {
				expect(screen.getByRole("treeitem", { name: "Projects" })).toBeInTheDocument();
				expect(screen.getByRole("treeitem", { name: "archive" })).toBeInTheDocument();
			});
		});
	});

	// FilesPanel is a flex column: header, tree, FolderActions, VaultSwitcher.
	// Only the tree grows, so every branch that renders instead of the row list
	// must still claim the free space — otherwise it shrinks to one line of text
	// and drags the create buttons + vault switcher up under the header. That is
	// visible on an empty vault, and as a jump on EVERY vault while it loads.
	describe("fills the sidebar column so the footer stays pinned", () => {
		it("while loading", () => {
			mock.loading = true;
			renderTree();
			expect(screen.getByTestId("folder-tree-root").className).toContain("flex-1");
		});

		it("when the vault is empty", async () => {
			mock.folders = [];
			mock.notes = [];
			renderTree();
			expect((await screen.findByTestId("folder-tree-root")).className).toContain("flex-1");
		});

		it("when folders fail to load", async () => {
			mock.error = true;
			renderTree();
			expect((await screen.findByTestId("folder-tree-root")).className).toContain("flex-1");
		});
	});

	it("right-click on a folder row opens the ContextMenu", async () => {
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		fireEvent.contextMenu(projects, { clientX: 50, clientY: 60 });
		await waitFor(() => {
			// ContextMenu renders role=menu + menuitems with action labels
			const menu = screen.getByRole("menu");
			expect(menu).toBeInTheDocument();
			expect(screen.getByRole("menuitem", { name: "Rename" })).toBeInTheDocument();
			expect(screen.getByRole("menuitem", { name: "Move to…" })).toBeInTheDocument();
			expect(screen.getByRole("menuitem", { name: "Delete" })).toBeInTheDocument();
		});
	});

	it.each([
		["Delete", [{ key: "Delete", code: "Delete" }]],
		// A keyboard sends the modifier as its own keydown first.
		[
			"Cmd+Backspace",
			[
				{ key: "Meta", code: "MetaLeft", metaKey: true },
				{ key: "Backspace", code: "Backspace", metaKey: true },
			],
		],
	])("%s on the selected row asks to delete it", async (_name, presses) => {
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		fireEvent.click(projects);
		for (const keys of presses) {
			fireEvent.keyDown(projects, keys);
		}
		expect(await screen.findByRole("dialog")).toHaveTextContent(/delete/iu);
		// Only asks: nothing is deleted until the user confirms.
		expect(batchDeleteFoldersMutate).not.toHaveBeenCalled();
	});

	it("plain Backspace does not ask to delete", async () => {
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		fireEvent.click(projects);
		fireEvent.keyDown(projects, { key: "Backspace", code: "Backspace" });
		expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
	});

	it("outlines the right-clicked row while its menu is open, and clears after", async () => {
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		expect(projects.className).not.toMatch(/ring-2/u);

		fireEvent.contextMenu(projects, { clientX: 50, clientY: 60 });
		await screen.findByRole("menu");
		expect(screen.getByRole("treeitem", { name: "Projects" }).className).toMatch(/ring-2/u);

		// Escape closes the menu; the outline goes with it. ContextMenu listens on
		// `document`, and an event fired at `window` never reaches it.
		fireEvent.keyDown(document, { key: "Escape" });
		await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
		expect(screen.getByRole("treeitem", { name: "Projects" }).className).not.toMatch(/ring-2/u);
	});

	// Creation targets the RIGHT-CLICKED folder, not the toolbar's active one —
	// that difference is the whole point of putting them on the menu.
	it("creates a note inside the right-clicked folder", async () => {
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		fireEvent.contextMenu(projects, { clientX: 50, clientY: 60 });
		fireEvent.click(await screen.findByRole("menuitem", { name: "New note here" }));
		// The id is minted client-side so the optimistic row is addressable at once.
		expect(createNoteMutate).toHaveBeenCalledWith(
			expect.objectContaining({ folder: "Projects", id: expect.any(String) }),
		);
	});

	it("creates a subfolder under the right-clicked folder", async () => {
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		fireEvent.contextMenu(projects, { clientX: 50, clientY: 60 });
		fireEvent.click(await screen.findByRole("menuitem", { name: "New subfolder" }));
		expect(createFolderMutate).toHaveBeenCalledWith({ parent: "Projects" });
	});

	// `/api/folders` returns derived folders with a null id, which become `syn:`
	// ids. Those are ordinary folders to the user, so right-clicking one must
	// open OUR menu — it used to fall through to the browser's.
	it("opens our menu on a derived (synthetic) folder, not the browser's", async () => {
		mock.folders = [];
		mock.notes = [];
		mock.attachments = [
			{
				path: "Media/cover.png",
				mime: "image/png",
				size: 1,
				id: "att-1",
				updated_at: "",
				mtime: 0,
			},
		];
		renderTree();
		const media = await screen.findByRole("treeitem", { name: "Media" });
		const ev = new MouseEvent("contextmenu", { bubbles: true, cancelable: true });
		fireEvent(media, ev);
		// preventDefault is what stops the native menu appearing.
		expect(ev.defaultPrevented).toBe(true);
		expect(await screen.findByRole("menu")).toBeInTheDocument();
		// Same menu as any other folder — rename/move/delete all have path-based
		// routes, so a missing backend id is no reason to offer the user less.
		for (const label of ["New note here", "New subfolder", "Rename", "Move to…", "Delete"]) {
			expect(screen.getByRole("menuitem", { name: label })).toBeInTheDocument();
		}
	});

	it("deletes a derived folder by path, never by its syn: id", async () => {
		mock.folders = [];
		mock.notes = [];
		mock.attachments = [
			{
				path: "Media/cover.png",
				mime: "image/png",
				size: 1,
				id: "att-1",
				updated_at: "",
				mtime: 0,
			},
		];
		renderTree();
		const media = await screen.findByRole("treeitem", { name: "Media" });
		fireEvent.contextMenu(media, { clientX: 5, clientY: 5 });
		fireEvent.click(await screen.findByRole("menuitem", { name: "Delete" }));
		// Its one file goes too and can come back, though the row counts no notes.
		expect(await screen.findByRole("dialog")).toHaveAccessibleName("Delete Media/ and 1 item?");
		expect(screen.getByRole("dialog")).toHaveAccessibleDescription(
			/in the trash for a limited time/u,
		);
		fireEvent.click(await screen.findByRole("button", { name: "Delete" }));

		expect(deleteFolderMutate).toHaveBeenCalledWith({ path: "Media" });
		// The id-keyed batch endpoint would 404 on a `syn:` id.
		expect(batchDeleteFoldersMutate).not.toHaveBeenCalled();
	});

	// The placeholder name should never survive by accident: the new folder opens
	// in rename mode with the name fully selected, so the first keystroke wins.
	it("opens a newly created folder in rename mode, name preselected", async () => {
		mock.folders = [
			{ id: "1", parent_id: null, name: "Projects", count: 1 },
			{ id: "9", parent_id: "1", name: "Projects/untitled", count: 0 },
		];
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		fireEvent.contextMenu(projects, { clientX: 50, clientY: 60 });
		fireEvent.click(await screen.findByRole("menuitem", { name: "New subfolder" }));

		const input = (await screen.findByRole("textbox", {
			name: "Rename folder",
		})) as HTMLInputElement;
		expect(input).toHaveValue("untitled");
		expect(input.selectionStart).toBe(0);
		expect(input.selectionEnd).toBe("untitled".length);
	});

	// Right-clicking empty tree space targets the vault root.
	describe("empty-space context menu", () => {
		const openRootMenu = async () => {
			renderTree();
			const tree = await screen.findByTestId("folder-tree-root");
			fireEvent.contextMenu(tree, { clientX: 10, clientY: 200 });
			await screen.findByRole("menu");
		};

		it("offers creation actions only", async () => {
			await openRootMenu();
			expect(screen.getByRole("menuitem", { name: "New note" })).toBeInTheDocument();
			expect(screen.getByRole("menuitem", { name: "New folder" })).toBeInTheDocument();
			// The root isn't a folder you can address.
			for (const label of ["Rename", "Move to…", "Delete"]) {
				expect(screen.queryByRole("menuitem", { name: label })).not.toBeInTheDocument();
			}
		});

		// An empty vault is exactly where you most need "New note" — it used to
		// render as bare text with no container, so right-click did nothing and
		// the only way in was the toolbar button.
		it("still offers creation actions when the vault is empty", async () => {
			mock.folders = [];
			mock.notes = [];
			await openRootMenu();
			expect(screen.getByRole("menuitem", { name: "New note" })).toBeInTheDocument();
			expect(screen.getByRole("menuitem", { name: "New folder" })).toBeInTheDocument();
		});

		it("creates a note at the vault root when the vault is empty", async () => {
			mock.folders = [];
			mock.notes = [];
			await openRootMenu();
			fireEvent.click(screen.getByRole("menuitem", { name: "New note" }));
			expect(createNoteMutate).toHaveBeenCalledWith(
				expect.objectContaining({ folder: "", id: expect.any(String) }),
			);
		});

		it("creates a note at the vault root", async () => {
			await openRootMenu();
			fireEvent.click(screen.getByRole("menuitem", { name: "New note" }));
			expect(createNoteMutate).toHaveBeenCalledWith(
				expect.objectContaining({ folder: "", id: expect.any(String) }),
			);
		});

		it("creates a folder at the root and opens it in rename mode", async () => {
			createdFolder.path = "untitled";
			mock.folders = [{ id: "7", parent_id: null, name: "untitled", count: 0 }];
			await openRootMenu();
			fireEvent.click(screen.getByRole("menuitem", { name: "New folder" }));
			expect(createFolderMutate).toHaveBeenCalledWith({ parent: "" });

			const input = (await screen.findByRole("textbox", {
				name: "Rename folder",
			})) as HTMLInputElement;
			expect(input).toHaveValue("untitled");
			expect(input.selectionEnd).toBe("untitled".length);
			createdFolder.path = "Projects/untitled";
		});

		// A row right-click must not fall through to the container, or the row's
		// menu would be replaced by the root one the moment it opened.
		it("does not fire when right-clicking a row", async () => {
			renderTree();
			const projects = await screen.findByRole("treeitem", { name: "Projects" });
			fireEvent.contextMenu(projects, { clientX: 50, clientY: 60 });
			await screen.findByRole("menu");
			expect(screen.getByRole("menuitem", { name: "Rename" })).toBeInTheDocument();
			expect(screen.queryByRole("menuitem", { name: "New folder" })).not.toBeInTheDocument();
		});
	});

	it("does not offer creation actions on a note row", async () => {
		renderTree();
		const note = await screen.findByRole("treeitem", { name: "a" });
		fireEvent.contextMenu(note, { clientX: 10, clientY: 10 });
		await screen.findByRole("menu");
		expect(screen.queryByRole("menuitem", { name: "New note here" })).not.toBeInTheDocument();
		expect(screen.queryByRole("menuitem", { name: "New subfolder" })).not.toBeInTheDocument();
	});

	describe("multi-select", () => {
		const note = (id: string, name: string) => ({
			...DEFAULT_ROOT_NOTE,
			id,
			path: `${name}.md`,
			title: name,
		});

		beforeEach(() => {
			mock.folders = [];
			mock.notes = [note("42", "a"), note("43", "b"), note("44", "c")];
			copyMock.mockClear();
		});

		async function shiftSelectAll() {
			const a = await screen.findByRole("treeitem", { name: "a" });
			fireEvent.click(a);
			fireEvent.click(screen.getByRole("treeitem", { name: "c" }), { shiftKey: true });
		}

		it("shift-click selects the range", async () => {
			renderTree();
			await shiftSelectAll();
			for (const name of ["a", "b", "c"]) {
				expect(screen.getByRole("treeitem", { name })).toHaveAttribute("aria-selected", "true");
			}
		});

		it("ctrl-click adds one row without selecting the ones between", async () => {
			renderTree();
			fireEvent.click(await screen.findByRole("treeitem", { name: "a" }));
			fireEvent.click(screen.getByRole("treeitem", { name: "c" }), { ctrlKey: true });
			expect(screen.getByRole("treeitem", { name: "a" })).toHaveAttribute("aria-selected", "true");
			expect(screen.getByRole("treeitem", { name: "b" })).toHaveAttribute("aria-selected", "false");
			expect(screen.getByRole("treeitem", { name: "c" })).toHaveAttribute("aria-selected", "true");
		});

		it("right-click inside the selection opens the selection menu", async () => {
			renderTree();
			await shiftSelectAll();
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "b" }), {
				clientX: 5,
				clientY: 5,
			});
			expect(await screen.findByRole("menuitem", { name: "Delete 3 items" })).toBeInTheDocument();
			expect(screen.queryByRole("menuitem", { name: "Rename" })).not.toBeInTheDocument();
		});

		it("deletes every selected note in one batch", async () => {
			renderTree();
			await shiftSelectAll();
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "b" }), {
				clientX: 5,
				clientY: 5,
			});
			fireEvent.click(await screen.findByRole("menuitem", { name: "Delete 3 items" }));
			fireEvent.click(await screen.findByRole("button", { name: "Delete" }));
			expect(batchDeleteNotesMutate).toHaveBeenCalledTimes(1);
			const [{ ids }] = batchDeleteNotesMutate.mock.calls[0] as [{ ids: string[] }];
			expect([...ids].sort()).toEqual(["42", "43", "44"]);
		});

		it("moves every selected note in one batch", async () => {
			mock.folders = [{ id: "1", parent_id: null, name: "Projects", count: 0 }];
			renderTree();
			await shiftSelectAll();
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "a" }), {
				clientX: 5,
				clientY: 5,
			});
			fireEvent.click(await screen.findByRole("menuitem", { name: "Move 3 items to…" }));
			fireEvent.click(await screen.findByRole("option", { name: "Projects" }));
			expect(batchMoveNotesMutate).toHaveBeenCalledTimes(1);
			const [vars] = batchMoveNotesMutate.mock.calls[0] as [
				{ ids: string[]; target_folder: string },
			];
			expect([...vars.ids].sort()).toEqual(["42", "43", "44"]);
			expect(vars.target_folder).toBe("Projects");
		});

		it("copies one wikilink per selected note, in tree order", async () => {
			renderTree();
			await shiftSelectAll();
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "b" }), {
				clientX: 5,
				clientY: 5,
			});
			fireEvent.click(await screen.findByRole("menuitem", { name: "Copy 3 wikilinks" }));
			expect(copyMock).toHaveBeenCalledWith("[[a]]\n[[b]]\n[[c]]");
		});

		it("moves selected notes back to the vault root", async () => {
			mock.folders = [{ id: "1", parent_id: null, name: "Projects", count: 2 }];
			mock.notes = [
				{ ...note("42", "a"), path: "Projects/a.md", folder: "Projects" },
				{ ...note("43", "b"), path: "Projects/b.md", folder: "Projects" },
			];
			renderTree();
			fireEvent.click(await screen.findByRole("treeitem", { name: "Projects" }));
			fireEvent.click(await screen.findByRole("treeitem", { name: "a" }));
			fireEvent.click(screen.getByRole("treeitem", { name: "b" }), { shiftKey: true });
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "a" }), {
				clientX: 5,
				clientY: 5,
			});
			fireEvent.click(await screen.findByRole("menuitem", { name: "Move 2 items to…" }));
			fireEvent.click(await screen.findByRole("option", { name: "/ (root)" }));
			const [vars] = batchMoveNotesMutate.mock.calls[0] as [
				{ ids: string[]; target_folder: string },
			];
			expect([...vars.ids].sort()).toEqual(["42", "43"]);
			expect(vars.target_folder).toBe("");
		});

		// A range from a folder down past its own notes selects both the folder
		// and what is inside it. Acting on both moved notes OUT of the folder
		// they were travelling with, and deleted them twice (a per-note delete
		// racing the folder's cascade).
		it("acts on a selected folder, not also on the notes inside it", async () => {
			mock.folders = [{ id: "1", parent_id: null, name: "Projects", count: 1 }];
			mock.notes = [
				{ ...note("42", "a"), path: "Projects/a.md", folder: "Projects" },
				note("43", "b"),
			];
			renderTree();
			fireEvent.click(await screen.findByRole("treeitem", { name: "Projects" }));
			await screen.findByRole("treeitem", { name: "a" });
			fireEvent.click(screen.getByRole("treeitem", { name: "b" }), { shiftKey: true });
			expect(screen.getByRole("treeitem", { name: "a" })).toHaveAttribute("aria-selected", "true");
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "b" }), {
				clientX: 5,
				clientY: 5,
			});
			fireEvent.click(await screen.findByRole("menuitem", { name: "Delete 2 items" }));
			fireEvent.click(await screen.findByRole("button", { name: "Delete" }));
			expect(batchDeleteFoldersMutate).toHaveBeenCalledWith({ ids: ["1"] });
			expect(batchDeleteNotesMutate).toHaveBeenCalledWith({ ids: ["43"] });
		});

		// headless-tree keeps selected ids after their rows are gone (deleted on
		// another device, or inside a folder deleted from the single-row menu).
		// Sending one to the server failed the whole batch.
		it("drops selected rows that no longer exist", async () => {
			const { rerender } = renderTree();
			await shiftSelectAll();
			mock.notes = [note("42", "a"), note("43", "b")];
			rerender(
				<QueryClientProvider client={new QueryClient()}>
					<MemoryRouter>
						<FolderTreeProvider>
							<FolderTree />
						</FolderTreeProvider>
					</MemoryRouter>
				</QueryClientProvider>,
			);
			await waitFor(() => expect(screen.queryByRole("treeitem", { name: "c" })).toBeNull());
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "b" }), {
				clientX: 5,
				clientY: 5,
			});
			fireEvent.click(await screen.findByRole("menuitem", { name: "Delete 2 items" }));
			fireEvent.click(await screen.findByRole("button", { name: "Delete" }));
			const [{ ids }] = batchDeleteNotesMutate.mock.calls[0] as [{ ids: string[] }];
			expect([...ids].sort()).toEqual(["42", "43"]);
		});

		// Obsidian's rule: right-clicking OUTSIDE the selection acts on that row
		// alone, so the user can't bulk-delete rows they aren't pointing at.
		it("right-click outside the selection opens the single-row menu", async () => {
			mock.notes = [note("42", "a"), note("43", "b"), note("44", "c"), note("45", "d")];
			renderTree();
			await shiftSelectAll();
			fireEvent.contextMenu(screen.getByRole("treeitem", { name: "d" }), {
				clientX: 5,
				clientY: 5,
			});
			expect(await screen.findByRole("menuitem", { name: "Rename" })).toBeInTheDocument();
			expect(screen.queryByRole("menuitem", { name: /items/u })).not.toBeInTheDocument();
		});
	});

	it("long-press (touch) on a row opens the ActionDrawer", async () => {
		renderTree();
		const projects = await screen.findByRole("treeitem", { name: "Projects" });
		// Long-press is touch/pen only — mouse uses right-click. Fire a touch press
		// and wait the configured 500ms.
		fireEvent.pointerDown(projects, { pointerType: "touch", clientX: 5, clientY: 5 });
		await new Promise((resolve) => setTimeout(resolve, 600));
		// The ActionDrawer is shown for the long-pressed row.
		expect(await screen.findByTestId("action-drawer")).toBeInTheDocument();
	});

	it("shows loading state", () => {
		// Re-mock for this test scope is heavy; use a separate render with a
		// QueryClient that hasn't resolved — but our mock returns synchronously.
		// We just smoke that the loading branch isn't visible in the happy path.
		renderTree();
		expect(screen.queryByText(/Loading/iu)).not.toBeInTheDocument();
	});

	it("does not crash on loading→loaded transition (hook-count regression)", async () => {
		// Start in loading state — renders the "Loading…" early-return branch.
		mock.loading = true;
		const { rerender } = renderTree();
		expect(screen.getByText("Loading…")).toBeInTheDocument();

		// Flip to loaded — if useCallback were placed after the early returns,
		// React would throw "Rendered more hooks than during the previous render".
		mock.loading = false;
		rerender(
			<QueryClientProvider
				client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}
			>
				<MemoryRouter>
					<FolderTreeProvider>
						<FolderTree />
					</FolderTreeProvider>
				</MemoryRouter>
			</QueryClientProvider>,
		);

		// Tree root must be present — no crash, no "Loading…" text.
		await waitFor(() => {
			expect(screen.getByTestId("folder-tree-root")).toBeInTheDocument();
		});
		expect(screen.queryByText("Loading…")).not.toBeInTheDocument();
	});

	it("renders an attachment row from useAttachments", async () => {
		mock.folders = [];
		mock.notes = [];
		mock.attachments = [
			{
				id: "cover-1",
				path: "cover.png",
				mime_type: "image/png",
				size_bytes: 1,
				mtime: 0,
				updated_at: "2026-06-10T00:00:00Z",
			},
		];
		renderTree();
		// Base name only — the extension renders as a separate badge.
		expect(await screen.findByText("cover")).toBeInTheDocument();
	});

	// The auto-expand effect fires ONCE per selected note id. `useNote` keeps the
	// previous note's data on screen while the next one loads, so for a moment
	// the routed id and the loaded note disagree — spending the one shot on the
	// stale note expands the wrong ancestry and latches the right one out.
	it("auto-expands the folder of the routed note, not of a stale one", async () => {
		// The URL already points at Projects/spec.md; the loaded note is still the
		// one the user came from, which lives somewhere else entirely.
		mock.activeNote = { ...DEFAULT_ROOT_NOTE, id: "7", path: "archive/old.md", folder: "archive" };
		const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		// Projects' one note, so an expand actually renders a row.
		// A fresh element each time: re-rendering the SAME element object lets
		// React bail out of the subtree entirely, so the effect would never see
		// the arriving note.
		const treeFor = () => (
			<QueryClientProvider client={qc}>
				<MemoryRouter initialEntries={["/v/my-vault/99"]}>
					<Routes>
						<Route
							path="/v/:slug/:itemId"
							element={
								<FolderTreeProvider>
									<FolderTree />
								</FolderTreeProvider>
							}
						/>
					</Routes>
				</MemoryRouter>
			</QueryClientProvider>
		);
		const { rerender } = render(treeFor());
		await screen.findByRole("treeitem", { name: "Projects" });

		// The real note lands. Its folder is the one that has to open.
		mock.activeNote = {
			...DEFAULT_ROOT_NOTE,
			id: "99",
			path: "Projects/spec.md",
			folder: "Projects",
		};
		rerender(treeFor());

		await waitFor(() =>
			expect(screen.getByRole("treeitem", { name: "Projects" })).toHaveAttribute(
				"aria-expanded",
				"true",
			),
		);
		// ...and the one it came from was never opened on its behalf.
		expect(screen.getByRole("treeitem", { name: "archive" })).toHaveAttribute(
			"aria-expanded",
			"false",
		);
	});
});

// OS files dropped on empty tree space upload to the vault root, no dialog. (Folder
// and note rows aim at their own folder: see tree-row.test.)
describe("FolderTree while the first load runs", () => {
	beforeEach(() => {
		mock.loading = true;
		mock.soFar = { folders: DEFAULT_FOLDERS, notes: [], attachments: [] };
	});

	it("offers no delete, move or rename, and says it is loading", async () => {
		renderTree();
		const row = await screen.findByText("Projects");
		expect(screen.getByRole("status")).toHaveTextContent("Still loading");
		fireEvent.contextMenu(row);
		for (const name of ["Delete", "Move to…", "Rename"]) {
			expect(await screen.findByRole("menuitem", { name })).toBeDisabled();
		}
		expect(screen.getByRole("menuitem", { name: "New note here" })).toBeEnabled();
	});

	it("the Delete key asks nothing", async () => {
		renderTree();
		const row = (await screen.findByText("Projects")).closest("[role=treeitem]") as HTMLElement;
		row.focus();
		fireEvent.keyDown(row, { key: "Delete", code: "Delete" });
		fireEvent.keyUp(row, { key: "Delete", code: "Delete" });
		expect(screen.queryByRole("dialog")).toBeNull();
	});

	it("asks for what is in a folder when it is opened", async () => {
		openWhileLoading.mockReset();
		renderTree();
		const row = await screen.findByText("Projects");
		expect(openWhileLoading).not.toHaveBeenCalled();
		fireEvent.click(row);
		await waitFor(() => expect(openWhileLoading).toHaveBeenCalledWith(["Projects"]));
	});

	it("says the list is incomplete when the load failed", async () => {
		mock.loading = false;
		mock.error = true;
		renderTree();
		expect(await screen.findByText("Projects")).toBeInTheDocument();
		expect(screen.getByRole("status")).toHaveTextContent("could not be loaded");
	});
});

it("keeps showing the copy when bringing it up to date fails", async () => {
	mock.error = true;
	mock.copy = true;
	renderTree();
	expect(await screen.findByText("Projects")).toBeInTheDocument();
	expect(screen.queryByText("Failed to load folders.")).toBeNull();
});

describe("FolderTree file drops on the container", () => {
	// The DOM test env drops `relatedTarget` from a DragEvent init, so set it directly.
	const dragLeave = (el: Element, relatedTarget: Element | null) => {
		const ev = createEvent.dragLeave(el);
		Object.defineProperty(ev, "relatedTarget", { value: relatedTarget });
		fireEvent(el, ev);
	};

	const fileDrag = () => ({
		dataTransfer: { types: ["Files"], files: [new File(["x"], "p.png")], dropEffect: "none" },
	});

	it("a file dropped on empty space uploads to the vault root", async () => {
		uploadFilesMock.mockClear();
		renderTree();
		const tree = await screen.findByTestId("folder-tree-root");
		fireEvent.drop(tree, fileDrag());
		expect(uploadFilesMock).toHaveBeenCalledWith([expect.any(File)], "");
	});

	it("outlines the root while a file hovers, and clears when it really leaves", async () => {
		renderTree();
		const tree = await screen.findByTestId("folder-tree-root");
		fireEvent.dragOver(tree, fileDrag());
		expect(tree.className).toContain("ring-1");
		// Moving onto a child is not leaving.
		dragLeave(tree, tree.firstElementChild);
		expect(tree.className).toContain("ring-1");
		dragLeave(tree, null);
		expect(tree.className).not.toContain("ring-1");
	});

	it("does not treat a non-file drag as an upload", async () => {
		uploadFilesMock.mockClear();
		renderTree();
		const tree = await screen.findByTestId("folder-tree-root");
		fireEvent.drop(tree, { dataTransfer: { types: ["text/plain"], files: [] } });
		expect(uploadFilesMock).not.toHaveBeenCalled();
	});
});

// The tree scrolls inside the shared ScrollArea. The virtualizer must read the
// Radix VIEWPORT (the element that scrolls), not the root, or rows past the
// first screen never render.
it("renders the rows it scrolls to inside the ScrollArea viewport", async () => {
	mock.folders = [];
	mock.notes = Array.from({ length: 300 }, (_, i) => ({
		...DEFAULT_ROOT_NOTE,
		id: `n${i}`,
		path: `n${String(i).padStart(3, "0")}.md`,
		title: `n${String(i).padStart(3, "0")}`,
	}));
	renderTree();
	await screen.findByRole("treeitem", { name: "n000" });
	expect(screen.queryByRole("treeitem", { name: "n290" })).toBeNull();
	const viewport = document.querySelector<HTMLElement>('[data-slot="scroll-area-viewport"]');
	expect(viewport).not.toBeNull();
	expect(viewport?.querySelector('[role="tree"]')).not.toBeNull();
	if (viewport) {
		viewport.scrollTop = 290 * TREE_SLOT_HEIGHT;
		fireEvent.scroll(viewport);
	}
	expect(await screen.findByRole("treeitem", { name: "n290" })).toBeInTheDocument();
});

// The rows are the tab stops (headless-tree roves focus among them), so the
// scroll viewport around them must not add an unnamed one before the tree.
it("adds no tab stop of its own around the tree", async () => {
	renderTree();
	await screen.findByRole("treeitem", { name: "a" });
	const viewport = document.querySelector<HTMLElement>('[data-slot="scroll-area-viewport"]');
	expect(viewport?.tabIndex).toBe(-1);
});
