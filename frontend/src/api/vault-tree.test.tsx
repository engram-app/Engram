import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, render, renderHook, screen, waitFor } from "@testing-library/react";
import type React from "react";
import { MemoryRouter } from "react-router";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { FolderTreeProvider } from "../layout/folder-tree-context";
import FolderTree from "../viewer/folder-tree";
import { syntheticFolderId } from "../viewer/tree/synthesize-folders";
import {
	__resetNoteChangeBatch,
	backfillStructural,
	handleFoldersBatch,
	handleNoteChanged,
} from "./channel";
import { ApiError, api } from "./client";
import {
	invalidateVaultTree,
	type NoteSummary,
	useAttachments,
	useBatchDeleteFolders,
	useCreateNote,
	useFolders,
	useIsNote,
	useTreeIsOld,
	useTreeSoFar,
	useVaultNotes,
	useVaults,
} from "./queries";
import { captureServerFeatures, resetServerFeatures } from "./server-features";
import { IdbTreeStore } from "./tree-store/idb";
import { dirOf } from "./vault-tree-patch";

// What the sidebar shows for one folder. The tree loader filters the vault's
// notes by folder path, so the tests do the same over the REAL `useVaultNotes`
// view — the per-folder query this used to go through no longer exists.
function useNotesIn(folderPath: string) {
	const q = useVaultNotes();
	return { ...q, data: q.data?.filter((n) => dirOf(n.path) === folderPath) };
}

vi.mock("sonner", () => ({
	toast: { error: vi.fn(), success: vi.fn(), info: vi.fn() },
}));

const { get } = vi.hoisted(() => ({ get: vi.fn() }));
vi.mock("./client", async () => {
	const actual = await vi.importActual<typeof import("./client")>("./client");
	return {
		...actual,
		api: { get, post: vi.fn(), patch: vi.fn(), del: vi.fn() },
		setTokenGetter: vi.fn(),
	};
});

const activeVault = { id: "42" as string | null };
vi.mock("./active-vault", async () => {
	const actual = await vi.importActual<typeof import("./active-vault")>("./active-vault");
	return { ...actual, useActiveVaultId: () => activeVault.id };
});

interface Tree {
	folders: Array<{ id: string | null; name: string; count: number; parent_id: string | null }>;
	notes: Array<{ id: string; path: string; created_at: string; updated_at: string }>;
	attachments: Array<{
		id: string;
		path: string;
		mime_type: string;
		size_bytes: number;
		mtime: number;
		updated_at: string;
	}>;
}

const BASE_TREE: Tree = {
	folders: [
		// The backend echoes a synthetic root row whenever root-level notes exist
		// (`folders_payload/2` groups over existing rows) — selectFolders drops it.
		{ id: null, name: "", count: 1, parent_id: null },
		{ id: "f1", name: "Projects", count: 1, parent_id: null },
		{ id: "f-empty", name: "Empty", count: 0, parent_id: null },
		// A DERIVED folder: no marker row, so the backend sends `id: null` and
		// selectFolders gives it the stable `syn:<path>` id the tree keys on.
		{ id: null, name: "Derived", count: 1, parent_id: null },
	],
	notes: [
		{ id: "n1", path: "Projects/spec.md", created_at: "s", updated_at: "s" },
		{ id: "n2", path: "root.md", created_at: "s", updated_at: "s" },
		{ id: "n3", path: "Derived/a.md", created_at: "s", updated_at: "s" },
	],
	attachments: [
		{
			id: "a1",
			path: "img.png",
			mime_type: "image/png",
			size_bytes: 10,
			mtime: 1_709_234_567,
			updated_at: "2024-06-01T00:00:00Z",
		},
	],
};

// What the server currently holds. Mutate it to simulate a change landing on
// another device, then invalidate the way api/channel.ts does.
let current: Tree = BASE_TREE;

// The pre-redesign per-key endpoints, FROZEN at the first tree. They exist so
// this suite fails loudly (rather than accidentally passing) against a design
// where the sidebar hooks still fetch their own keys: those hooks would happily
// refetch and re-render the pre-change snapshot forever.
function legacyFrozen(url: string): unknown {
	const t = BASE_TREE;
	const notesIn = (folder: string) =>
		t.notes
			.filter(
				(n) => (n.path.includes("/") ? n.path.slice(0, n.path.lastIndexOf("/")) : "") === folder,
			)
			.map((n) => ({ ...n, title: n.path, folder, tags: [], version: 1, mtime: n.updated_at }));
	if (url === "/folders") {
		return { folders: t.folders };
	}
	if (url === "/attachments") {
		return { attachments: t.attachments };
	}
	if (url.startsWith("/folders/by-id/")) {
		const id = url.split("/")[3] ?? "";
		return { notes: notesIn(t.folders.find((f) => f.id === id)?.name ?? "") };
	}
	if (url.startsWith("/folders/list?folder=")) {
		return { notes: notesIn(decodeURIComponent(url.slice("/folders/list?folder=".length))) };
	}
	throw new Error(`unexpected request: ${url}`);
}

function wrapperFor(qc: QueryClient) {
	return function Wrapper({ children }: { children: React.ReactNode }) {
		return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
	};
}

function newQc() {
	return new QueryClient({ defaultOptions: { queries: { retry: false } } });
}

const urls = () => get.mock.calls.map((c) => c[0] as string);

beforeEach(() => {
	get.mockReset();
	activeVault.id = "42";
	current = BASE_TREE;
	get.mockImplementation((url: string) =>
		url === "/vault/tree" ? Promise.resolve(current) : Promise.resolve(legacyFrozen(url)),
	);
});

describe("the vault tree is the single source for the sidebar views", () => {
	it("cold-loads folders, attachments and root notes from ONE /vault/tree request", async () => {
		const wrapper = wrapperFor(newQc());
		const { result } = renderHook(
			() => ({
				folders: useFolders(),
				attachments: useAttachments(),
				rootNotes: useNotesIn(""),
			}),
			{ wrapper },
		);

		await waitFor(() => {
			expect(result.current.folders.data).toBeDefined();
			expect(result.current.attachments.data).toBeDefined();
			expect(result.current.rootNotes.data).toBeDefined();
		});

		// One request, and specifically NOT /api/folders, /api/attachments or
		// /api/folders/list?folder= — the fan-out this endpoint exists to kill.
		expect(urls()).toEqual(["/vault/tree"]);
	});

	it("useFolders keeps the raw wire shape select expects: root row dropped, id + parent_id intact", async () => {
		const wrapper = wrapperFor(newQc());
		const { result } = renderHook(() => useFolders(), { wrapper });
		await waitFor(() => expect(result.current.data).toBeDefined());

		expect(result.current.data).toEqual([
			{ id: "f1", name: "Projects", count: 1, parent_id: null },
			{ id: "f-empty", name: "Empty", count: 0, parent_id: null },
			{ id: syntheticFolderId("Derived"), name: "Derived", count: 1, parent_id: null },
		]);
	});

	it("useAttachments carries mtime and updated_at through unchanged", async () => {
		const wrapper = wrapperFor(newQc());
		const { result } = renderHook(() => useAttachments(), { wrapper });
		await waitFor(() => expect(result.current.data).toBeDefined());

		// loader.ts sorts by mtime under a "modified-*" sort and
		// use-engram-tree.ts fingerprints updated_at to decide whether to rebuild
		// — a placeholder for either silently breaks ordering / live rebuilds.
		expect(result.current.data).toEqual([
			{
				id: "a1",
				path: "img.png",
				mime_type: "image/png",
				size_bytes: 10,
				mtime: 1_709_234_567,
				updated_at: "2024-06-01T00:00:00Z",
			},
		]);
	});

	it("buckets notes by folder: a marker folder, the root, and a folder with no marker", async () => {
		const wrapper = wrapperFor(newQc());
		const { result } = renderHook(
			() => ({
				projects: useNotesIn("Projects"),
				root: useNotesIn(""),
				derived: useNotesIn("Derived"),
			}),
			{ wrapper },
		);

		await waitFor(() => {
			expect(result.current.projects.data).toBeDefined();
			expect(result.current.root.data).toBeDefined();
			expect(result.current.derived.data).toBeDefined();
		});

		expect(result.current.projects.data?.map((n: NoteSummary) => n.id)).toEqual(["n1"]);
		expect(result.current.root.data?.map((n: NoteSummary) => n.id)).toEqual(["n2"]);
		expect(result.current.derived.data?.map((n: NoteSummary) => n.id)).toEqual(["n3"]);
		expect(urls()).toEqual(["/vault/tree"]);
	});

	it("an empty folder is answered from the same one request", async () => {
		const qc = newQc();
		const wrapper = wrapperFor(qc);
		const { result } = renderHook(() => useFolders(), { wrapper });
		await waitFor(() => expect(result.current.data).toBeDefined());
		expect(urls()).toEqual(["/vault/tree"]);

		// What the tree loader does on expand: read that folder's notes.
		const empty = renderHook(() => useNotesIn("Empty"), { wrapper });
		await waitFor(() => expect(empty.result.current.data).toBeDefined());

		// `[]` is an ANSWER derived from the already-fetched tree, not a miss that
		// falls through to a per-folder request.
		expect(empty.result.current.data).toEqual([]);
		expect(urls()).toEqual(["/vault/tree"]);
	});

	it("does not fetch at all without an active vault id", async () => {
		activeVault.id = null;
		const wrapper = wrapperFor(newQc());
		const { result } = renderHook(() => ({ folders: useFolders(), att: useAttachments() }), {
			wrapper,
		});
		await waitFor(() => expect(result.current.folders.fetchStatus).toBe("idle"));
		expect(get).not.toHaveBeenCalled();
	});

	// Finding 2. On the FIRST-EVER tree fetch `state.data === undefined`, so
	// query-core COALESCES a mid-flight invalidation onto the running request
	// rather than restarting it, and the success dispatch then clears
	// `isInvalidated` — so a snapshot that predates the event lands marked fresh
	// and nothing asks again. `change_seq` can't detect this (no sync-channel
	// event carries a seq to compare it against), so the invalidation itself is
	// what gets detected.
	it("does not lose a channel invalidation that lands while the FIRST tree fetch is in flight", async () => {
		const qc = newQc();
		let treeCalls = 0;
		let releaseFirst: (t: Tree) => void = () => {};
		const firstResponse = new Promise<Tree>((resolve) => {
			releaseFirst = resolve;
		});
		get.mockImplementation((url: string) => {
			if (url !== "/vault/tree") {
				return Promise.resolve(legacyFrozen(url));
			}
			treeCalls++;
			// Hold the cold-load request open so the invalidation lands mid-flight.
			return treeCalls === 1 ? firstResponse : Promise.resolve(current);
		});

		const { result } = renderHook(() => useNotesIn("Projects"), { wrapper: wrapperFor(qc) });
		await waitFor(() => expect(treeCalls).toBe(1));
		expect(result.current.data).toBeUndefined();

		// Another device moves n1 out of Projects to the vault root. The channel
		// tells us — but the in-flight request was issued BEFORE that write, so
		// its response cannot contain the move.
		current = {
			...BASE_TREE,
			folders: [
				{ id: null, name: "", count: 2, parent_id: null },
				{ id: "f1", name: "Projects", count: 0, parent_id: null },
				{ id: "f-empty", name: "Empty", count: 0, parent_id: null },
				{ id: null, name: "Derived", count: 1, parent_id: null },
			],
			notes: [
				{ id: "n1", path: "spec.md", created_at: "s", updated_at: "s2" },
				{ id: "n2", path: "root.md", created_at: "s", updated_at: "s" },
				{ id: "n3", path: "Derived/a.md", created_at: "s", updated_at: "s" },
			],
		};
		// A real channel entry point (socket reconnect), not a hand-rolled
		// invalidation — it routes through invalidateVaultTree like flushBatch does.
		backfillStructural(qc, "42");

		// ...and only NOW does the pre-event snapshot arrive.
		releaseFirst(BASE_TREE);

		// The note must not still be listed under the folder it left.
		await waitFor(() => expect(result.current.data?.map((n: NoteSummary) => n.id)).toEqual([]));
		// Exactly one extra fetch, not a refetch loop.
		expect(treeCalls).toBe(2);
	});

	// A cancelled tree fetch (an optimistic mutation's snapshot, a restart on
	// invalidation) used to run its whole-vault server-side decrypt to
	// completion for nobody, then maybe retry on top.
	it("aborts the in-flight tree request when the query is cancelled", async () => {
		const qc = newQc();
		let signal: AbortSignal | undefined;
		get.mockImplementation((url: string, opts?: { signal?: AbortSignal }) => {
			if (url !== "/vault/tree") {
				return Promise.resolve(legacyFrozen(url));
			}
			signal = opts?.signal;
			return new Promise<Tree>(() => {});
		});
		renderHook(() => useNotesIn("Projects"), { wrapper: wrapperFor(qc) });
		await waitFor(() => expect(signal).toBeDefined());

		await qc.cancelQueries({ queryKey: ["vault-tree", "42"] });

		expect(signal?.aborted).toBe(true);
	});

	// Prod 2026-12-23: a 64,000-folder vault took 10 s or more per read, and each
	// mutation restarted the read already out. The server finishes a read nobody
	// waits for, so one tab held several whole-vault builds at once.
	it("never has two tree reads out, and still reads after the last change", async () => {
		const qc = newQc();
		let out = 0;
		let mostOut = 0;
		let started = 0;
		let slow = false;
		get.mockImplementation(async (url: string) => {
			if (url !== "/vault/tree") {
				return legacyFrozen(url);
			}
			started++;
			out++;
			mostOut = Math.max(mostOut, out);
			const answer = current;
			if (slow) {
				await new Promise((r) => setTimeout(r, 60));
			}
			out--;
			return answer;
		});
		const { result } = renderHook(() => useNotesIn("Projects"), { wrapper: wrapperFor(qc) });
		await waitFor(() => expect(result.current.data).toHaveLength(1));

		slow = true;
		started = 0;
		for (let i = 0; i < 5; i++) {
			invalidateVaultTree(qc, "42");
			await new Promise((r) => setTimeout(r, 5));
		}
		current = { ...BASE_TREE, notes: BASE_TREE.notes.filter((n) => n.id !== "n1") };
		invalidateVaultTree(qc, "42");

		await waitFor(() => expect(result.current.data).toEqual([]));
		expect(mostOut).toBe(1);
		expect(started).toBe(2);
	});

	// The invariant CI caught: a cross-tab move must converge in the sidebar
	// with no reload. Invalidate exactly as api/channel.ts's flushBatch does.
	it("converges every derived list when the tree is invalidated the way channel.ts does", async () => {
		const qc = newQc();
		const wrapper = wrapperFor(qc);
		const { result } = renderHook(
			() => ({
				folders: useFolders(),
				projects: useNotesIn("Projects"),
				root: useNotesIn(""),
			}),
			{ wrapper },
		);
		await waitFor(() => expect(result.current.projects.data).toBeDefined());
		expect(result.current.projects.data?.map((n: NoteSummary) => n.id)).toEqual(["n1"]);

		// Another device moves n1 out of Projects to the vault root and adds a
		// folder. The legacy per-key endpoints stay frozen at the OLD state.
		current = {
			...BASE_TREE,
			folders: [
				{ id: null, name: "", count: 2, parent_id: null },
				{ id: "f1", name: "Projects", count: 0, parent_id: null },
				{ id: "f-empty", name: "Empty", count: 0, parent_id: null },
				{ id: null, name: "Derived", count: 1, parent_id: null },
				{ id: "f2", name: "Later", count: 0, parent_id: null },
			],
			notes: [
				{ id: "n1", path: "spec.md", created_at: "s", updated_at: "s2" },
				{ id: "n2", path: "root.md", created_at: "s", updated_at: "s" },
				{ id: "n3", path: "Derived/a.md", created_at: "s", updated_at: "s" },
			],
		};

		// One key. Every view above follows it.
		await qc.invalidateQueries({ queryKey: ["vault-tree", "42"] });

		await waitFor(() => {
			// Gone from its old folder...
			expect(result.current.projects.data?.map((n: NoteSummary) => n.id)).toEqual([]);
			// ...and present in the new one. Listed under BOTH is the CI failure
			// this redesign exists to prevent.
			expect(result.current.root.data?.map((n: NoteSummary) => n.id).sort()).toEqual(["n1", "n2"]);
			expect(result.current.folders.data?.map((f) => f.name)).toContain("Later");
		});
	});
});

// The wiring test that used to be missing: folder-tree.test.tsx stubs every
// query hook, so nothing ever proved FolderTree renders what the tree endpoint
// actually returns. Drive the REAL hooks off a real payload.
describe("FolderTree renders from a real /vault/tree payload", () => {
	it("renders folder, note and attachment rows, from one request", async () => {
		const qc = newQc();
		render(
			<QueryClientProvider client={qc}>
				<MemoryRouter>
					<FolderTreeProvider>
						<FolderTree />
					</FolderTreeProvider>
				</MemoryRouter>
			</QueryClientProvider>,
		);

		expect(await screen.findByRole("treeitem", { name: "Projects" })).toBeInTheDocument();
		expect(await screen.findByRole("treeitem", { name: "Empty" })).toBeInTheDocument();
		// A folder with no marker row still renders, via its syn:<path> id.
		expect(await screen.findByRole("treeitem", { name: "Derived" })).toBeInTheDocument();
		// Root-level note, keyed under the ROOT_FOLDER_ID sentinel.
		expect(await screen.findByRole("treeitem", { name: "root" })).toBeInTheDocument();
		// Attachment rows render the base name; the extension is a separate badge.
		expect(await screen.findByText("img")).toBeInTheDocument();

		// `/vaults` is the row href's slug lookup (api/vault-slug.ts), unrelated to
		// the sidebar's data. Everything the tree renders came from ONE request.
		expect(urls().filter((u) => u !== "/vaults")).toEqual(["/vault/tree"]);
	});
});

// A large first sync streams note events continuously. Each batch that landed
// while a tree fetch was in flight used to invalidate, which re-ran the fetch,
// during which the next batch landed: back-to-back whole-vault fetches for the
// whole sync (prod: 161 in 20 min, ~0.55 CPU-s each). Events seen mid-flight
// are now buffered and replayed onto the response instead.
describe("sync events during an in-flight tree fetch", () => {
	afterEach(() => {
		__resetNoteChangeBatch();
	});

	// Load the tree, then hold its NEXT fetch open until `release` is called.
	async function loadThenHoldRefetch() {
		const qc = newQc();
		let treeCalls = 0;
		let release: (t: Tree) => void = () => {};
		let fail: (e: Error) => void = () => {};
		get.mockImplementation((url: string) => {
			if (url !== "/vault/tree") {
				return Promise.resolve(legacyFrozen(url));
			}
			treeCalls++;
			if (treeCalls === 2) {
				return new Promise<Tree>((resolve, reject) => {
					release = resolve;
					fail = reject;
				});
			}
			return Promise.resolve(current);
		});
		const { result } = renderHook(() => useVaultNotes(), { wrapper: wrapperFor(qc) });
		await waitFor(() => expect(result.current.data).toBeDefined());
		backfillStructural(qc, "42");
		await waitFor(() => expect(treeCalls).toBe(2));
		return {
			qc,
			result,
			calls: () => treeCalls,
			bump: () => treeCalls++,
			release: (t: Tree) => release(t),
			fail: (e: Error) => fail(e),
		};
	}

	const upsert = (id: string, path: string, updated_at: string) => ({
		event_type: "upsert" as const,
		id,
		path,
		updated_at,
		vault_id: "42",
	});
	// Past the channel's 250 ms coalescing window.
	const flushBatch = () => new Promise((r) => setTimeout(r, 300));

	it("does not re-fetch, and applies the events once the fetch lands", async () => {
		const h = await loadThenHoldRefetch();
		handleNoteChanged(upsert("n9", "Projects/new.md", "u9"), h.qc, "42");
		await flushBatch();
		handleNoteChanged(upsert("n2", "root.md", "u2"), h.qc, "42");
		await flushBatch();

		// The held response was snapshotted before either write.
		h.release(BASE_TREE);

		await waitFor(() =>
			expect(h.result.current.data?.find((n) => n.id === "n9")?.path).toBe("Projects/new.md"),
		);
		expect(h.result.current.data?.find((n) => n.id === "n2")?.updated_at).toBe("u2");
		expect(h.calls()).toBe(2);
	});

	it("does not duplicate a buffered event the response already contains", async () => {
		const h = await loadThenHoldRefetch();
		handleNoteChanged(upsert("n9", "Projects/new.md", "u9"), h.qc, "42");
		await flushBatch();

		const n9 = { id: "n9", path: "Projects/new.md", created_at: "u9", updated_at: "u9" };
		h.release({ ...BASE_TREE, notes: [...BASE_TREE.notes, n9] });

		await waitFor(() => expect(h.result.current.data?.some((n) => n.id === "n9")).toBe(true));
		expect(h.result.current.data?.filter((n) => n.id === "n9")).toHaveLength(1);
		expect(h.calls()).toBe(2);
	});

	// The events live with the request that failed. Replaying them onto a LATER
	// response, issued after they happened, could resurrect a stale state.
	it("drops the buffer when the fetch fails", async () => {
		const h = await loadThenHoldRefetch();
		handleNoteChanged(upsert("n2", "root.md", "stale"), h.qc, "42");
		await flushBatch();
		h.fail(new Error("boom"));
		await waitFor(() => expect(h.qc.getQueryState(["vault-tree", "42"])?.status).toBe("error"));

		// Server truth since then: n2 is gone.
		current = { ...BASE_TREE, notes: BASE_TREE.notes.filter((n) => n.id !== "n2") };
		backfillStructural(h.qc, "42");

		await waitFor(() => expect(h.calls()).toBe(3));
		await waitFor(() => expect(h.result.current.data?.some((n) => n.id === "n2")).toBe(false));
	});

	it("re-fetches after a cancelled fetch drops buffered events", async () => {
		const h = await loadThenHoldRefetch();
		h.release(BASE_TREE);
		await waitFor(() => expect(h.qc.getQueryState(["vault-tree", "42"])?.fetchStatus).toBe("idle"));
		let held = true;
		// Like `api.get`: an abort rejects the request.
		get.mockImplementation((url: string, opts?: { signal?: AbortSignal }) => {
			if (url !== "/vault/tree") {
				return Promise.resolve(legacyFrozen(url));
			}
			h.bump();
			if (!held) {
				return Promise.resolve(current);
			}
			return new Promise<Tree>((_, reject) =>
				opts?.signal?.addEventListener("abort", () => reject(new Error("aborted"))),
			);
		});
		const refetching = h.qc.refetchQueries({ queryKey: ["vault-tree", "42"] });
		await waitFor(() =>
			expect(h.qc.getQueryState(["vault-tree", "42"])?.fetchStatus).toBe("fetching"),
		);
		const n9 = { id: "n9", path: "Projects/new.md", created_at: "u9", updated_at: "u9" };
		current = { ...BASE_TREE, notes: [...BASE_TREE.notes, n9] };
		handleNoteChanged(upsert("n9", "Projects/new.md", "u9"), h.qc, "42");
		await flushBatch();

		held = false;
		await h.qc.cancelQueries({ queryKey: ["vault-tree", "42"] });
		await refetching;

		await waitFor(() => expect(h.result.current.data?.some((n) => n.id === "n9")).toBe(true));
	});

	it("keeps another vault's events out of this vault's buffer", async () => {
		const h = await loadThenHoldRefetch();
		handleNoteChanged({ ...upsert("x1", "other.md", "u"), vault_id: "43" }, h.qc, "43");
		await flushBatch();
		h.release(BASE_TREE);

		await waitFor(() => expect(h.qc.getQueryState(["vault-tree", "42"])?.fetchStatus).toBe("idle"));
		expect(h.result.current.data?.some((n) => n.id === "x1")).toBe(false);
	});

	// A move between folders may be a folder rename; the events say nothing
	// about the marker, so a request issued after the move is still required.
	it("re-fetches once when a buffered event moves a note across folders", async () => {
		const h = await loadThenHoldRefetch();
		handleNoteChanged(upsert("n1", "spec.md", "u2"), h.qc, "42");
		await flushBatch();
		const moved = {
			...BASE_TREE,
			notes: BASE_TREE.notes.map((n) => (n.id === "n1" ? { ...n, path: "spec.md" } : n)),
		};
		current = moved;
		h.release(BASE_TREE);

		await waitFor(() =>
			expect(h.result.current.data?.find((n) => n.id === "n1")?.path).toBe("spec.md"),
		);
		expect(h.calls()).toBe(3);
	});
});

// The other two full-tree re-fetch triggers of a first sync: the plugin seeding
// empty folders (`folders.batch` create) and attachment uploads at new paths.
// Both now carry the ids the tree needs, so they patch like note events do.
// A broadcast-driven re-read waits out the 1 s coalescing window.
const REREAD = { timeout: 3000 };

describe("folder creates and new attachments patch the tree", () => {
	afterEach(() => {
		vi.useRealTimers();
		__resetNoteChangeBatch();
	});

	const treeCalls = () => urls().filter((u) => u === "/vault/tree").length;
	const flushBatch = () => new Promise((r) => setTimeout(r, 300));

	async function loaded() {
		const qc = newQc();
		const { result } = renderHook(
			() => ({ folders: useFolders(), attachments: useAttachments(), notes: useVaultNotes() }),
			{ wrapper: wrapperFor(qc) },
		);
		await waitFor(() => expect(result.current.folders.data).toBeDefined());
		return { qc, result };
	}

	const attachmentUpsert = (id: string | undefined, path: string) => ({
		event_type: "upsert" as const,
		kind: "attachment",
		path,
		vault_id: "42",
		mime_type: "image/png",
		size_bytes: 5,
		mtime: 1_709_234_999,
		...(id === undefined ? {} : { id, updated_at: "2024-07-01T00:00:00Z" }),
	});

	it("adds created folder markers without a re-fetch", async () => {
		const { qc, result } = await loaded();
		handleFoldersBatch(
			{
				op: "create",
				folders: ["Projects/Sub", "Inbox"],
				markers: [
					{ id: "m1", name: "Projects/Sub" },
					{ id: "m2", name: "Inbox" },
				],
			},
			qc,
			"42",
		);

		await waitFor(() =>
			expect(result.current.folders.data?.find((f) => f.name === "Inbox")?.id).toBe("m2"),
		);
		const sub = result.current.folders.data?.find((f) => f.name === "Projects/Sub");
		expect(sub?.id).toBe("m1");
		expect(sub?.parent_id).toBe("f1");
		expect(treeCalls()).toBe(1);
	});

	it("gives a derived folder its marker id and re-parents its children", async () => {
		const { qc, result } = await loaded();
		handleNoteChanged(
			{ event_type: "upsert", id: "n7", path: "Derived/Kid/x.md", updated_at: "u", vault_id: "42" },
			qc,
			"42",
		);
		await flushBatch();
		handleFoldersBatch({ op: "create", markers: [{ id: "m3", name: "Derived" }] }, qc, "42");

		await waitFor(() =>
			expect(result.current.folders.data?.find((f) => f.name === "Derived")?.id).toBe("m3"),
		);
		expect(result.current.folders.data?.find((f) => f.name === "Derived/Kid")?.parent_id).toBe(
			"m3",
		);
		expect(treeCalls()).toBe(1);
	});

	it("still re-fetches a create that names no marker ids (older server)", async () => {
		const { qc } = await loaded();
		handleFoldersBatch({ op: "create", folders: ["Inbox"] }, qc, "42");
		await waitFor(() => expect(treeCalls()).toBe(2), REREAD);
	});

	it("still re-fetches a folder delete", async () => {
		const { qc } = await loaded();
		handleFoldersBatch({ op: "delete", folder: "Projects" }, qc, "42");
		await waitFor(() => expect(treeCalls()).toBe(2), REREAD);
	});

	it("adds an attachment at a new path from the broadcast id, without a re-fetch", async () => {
		const { qc, result } = await loaded();
		handleNoteChanged(attachmentUpsert("a9", "Projects/new.png"), qc, "42");
		await flushBatch();

		await waitFor(() =>
			expect(result.current.attachments.data?.find((a) => a.path === "Projects/new.png")?.id).toBe(
				"a9",
			),
		);
		expect(treeCalls()).toBe(1);
	});

	it("still re-fetches a new-path attachment the broadcast gives no id", async () => {
		const { qc } = await loaded();
		handleNoteChanged(attachmentUpsert(undefined, "Projects/new.png"), qc, "42");
		await flushBatch();
		await waitFor(() => expect(treeCalls()).toBe(2), REREAD);
	});

	it("buffers a folder create that lands during an in-flight fetch", async () => {
		const { qc, result } = await loaded();
		let release: (t: Tree) => void = () => {};
		get.mockImplementation((url: string) =>
			url === "/vault/tree"
				? new Promise<Tree>((resolve) => {
						release = resolve;
					})
				: Promise.resolve(legacyFrozen(url)),
		);
		backfillStructural(qc, "42");
		await waitFor(() => expect(treeCalls()).toBe(2), REREAD);
		handleFoldersBatch({ op: "create", markers: [{ id: "m2", name: "Inbox" }] }, qc, "42");
		release(BASE_TREE);

		await waitFor(() =>
			expect(result.current.folders.data?.find((f) => f.name === "Inbox")?.id).toBe("m2"),
		);
		expect(treeCalls()).toBe(2);
	});

	// The before/after number for the PR: a 1,000-note first sync that also seeds
	// 40 empty folders and uploads 50 attachments, streamed in 25-event batches.
	// One reconnect backfill lands mid-sync, so one re-fetch is expected. Each
	// tree fetch takes 700 ms, so events keep arriving while one is in flight.
	it("a simulated 1,000-note first sync costs at most two tree fetches", async () => {
		const { qc, result } = await loaded();
		// The server holds every write the moment it is broadcast, so a re-fetch
		// returns the sync so far, as it would in prod.
		const server = (patch: (t: Tree) => Tree) => {
			current = patch(current);
		};
		// A whole-vault fetch is slow (seconds at 10k notes in prod): answer with
		// the server state as of the request, 700 ms later, so events keep landing
		// while it is in flight.
		get.mockImplementation((url: string) => {
			if (url !== "/vault/tree") {
				return Promise.resolve(legacyFrozen(url));
			}
			const snapshot = current;
			return new Promise((r) => setTimeout(() => r(snapshot), 700));
		});
		// Fake clock from here: the sync spans 40 batch windows of real time
		// otherwise. `loaded` above needs the real one (`waitFor`).
		vi.useFakeTimers();
		for (let b = 0; b < 40; b++) {
			for (let i = 0; i < 25; i++) {
				const n = b * 25 + i;
				const note = {
					id: `s${n}`,
					path: `F${n % 10}/note-${n}.md`,
					created_at: `u${n}`,
					updated_at: `u${n}`,
				};
				server((t) => ({ ...t, notes: [...t.notes, note] }));
				handleNoteChanged(
					{
						event_type: "upsert",
						id: note.id,
						path: note.path,
						updated_at: note.updated_at,
						vault_id: "42",
					},
					qc,
					"42",
				);
			}
			server((t) => ({
				...t,
				folders: [...t.folders, { id: `mk${b}`, name: `Empty/${b}`, count: 0, parent_id: null }],
			}));
			handleFoldersBatch(
				{ op: "create", markers: [{ id: `mk${b}`, name: `Empty/${b}` }] },
				qc,
				"42",
			);
			if (b % 4 === 0) {
				for (let a = 0; a < 5; a++) {
					const ev = attachmentUpsert(`at${b}-${a}`, `F${a}/img-${b}-${a}.png`);
					server((t) => ({
						...t,
						attachments: [
							...t.attachments,
							{
								id: `at${b}-${a}`,
								path: ev.path,
								mime_type: ev.mime_type,
								size_bytes: ev.size_bytes,
								mtime: ev.mtime,
								updated_at: "2024-07-01T00:00:00Z",
							},
						],
					}));
					handleNoteChanged(ev, qc, "42");
				}
			}
			if (b === 20) {
				backfillStructural(qc, "42");
			}
			// Past the channel's 250 ms coalescing window.
			await vi.advanceTimersByTimeAsync(300);
		}
		// Past every owed re-read and the fetch it issues, so none is left to
		// miss the count below.
		await vi.advanceTimersByTimeAsync(10_000);
		vi.useRealTimers();

		console.info(`[first-sync-bench] /vault/tree fetches: ${treeCalls()}`);
		await waitFor(() => expect(result.current.notes.data?.length).toBe(1003), { timeout: 5000 });
		expect(result.current.attachments.data?.length).toBe(51);
		expect(result.current.folders.data?.filter((f) => f.name.startsWith("Empty/"))).toHaveLength(
			40,
		);
		expect(treeCalls()).toBeLessThanOrEqual(2);
	}, 30_000);
});

describe("the paged tree", () => {
	beforeEach(() => captureServerFeatures({ features: { paged_vault_tree: true } }));
	afterEach(resetServerFeatures);

	const page = (over: object) => ({
		version: 1,
		head: 1,
		next: null,
		folders: [],
		notes: [],
		attachments: [],
		...over,
	});
	const readNotes = () => {
		const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		return renderHook(() => useVaultNotes(), {
			wrapper: ({ children }: { children: React.ReactNode }) => (
				<QueryClientProvider client={client}>{children}</QueryClientProvider>
			),
		}).result;
	};

	it("fills the one tree query from the pages", async () => {
		activeVault.id = "paged-1";
		get.mockImplementation(async (path: string) =>
			path.startsWith("/vault/tree/page")
				? page({
						folders: [{ id: "f", name: "Work", parent_id: null }],
						notes: [{ id: "n", name: "a.md", parent_id: "f", created_at: "s", updated_at: "s" }],
					})
				: page({}),
		);
		const notes = readNotes();
		await waitFor(() => expect(notes.current.data?.map((n) => n.path)).toEqual(["Work/a.md"]));
		expect(get.mock.calls.map(([path]) => path)).not.toContain("/vault/tree");
	});

	it("shows the rows so far to the sidebar alone", async () => {
		activeVault.id = "paged-3";
		let last: ((reply: object) => void) | undefined;
		get.mockImplementation((path: string) => {
			const top = page({
				notes: [{ id: "n", name: "a.md", parent_id: null, created_at: "s", updated_at: "s" }],
			});
			if (path.startsWith("/vault/tree/page")) {
				return new Promise((resolve) => {
					last = resolve;
				});
			}
			return Promise.resolve(path.startsWith("/vault/tree/children") ? top : page({}));
		});
		const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		const { result } = renderHook(() => ({ soFar: useTreeSoFar(), all: useVaultNotes().data }), {
			wrapper: ({ children }: { children: React.ReactNode }) => (
				<QueryClientProvider client={client}>{children}</QueryClientProvider>
			),
		});
		await waitFor(() => expect(result.current.soFar?.notes.map((n) => n.path)).toEqual(["a.md"]));
		expect(result.current.all).toBeUndefined();

		await waitFor(() => expect(last).toBeDefined());
		last?.(
			page({
				notes: [{ id: "m", name: "b.md", parent_id: null, created_at: "s", updated_at: "s" }],
			}),
		);
		await waitFor(() => expect(result.current.all?.map((n) => n.path)).toEqual(["a.md", "b.md"]));
		expect(result.current.soFar).toBeUndefined();
	});

	describe("with a copy of last time", () => {
		const png = (id: string, name: string) => ({
			id,
			name,
			parent_id: null,
			mime_type: "image/png",
			size_bytes: 1,
			mtime: 0,
			updated_at: "s",
		});
		const setup = async (vault: string) => {
			activeVault.id = vault;
			get.mockImplementation(async (path: string) =>
				path.startsWith("/vault/tree/page")
					? page({ attachments: [png("a", "shot.png")] })
					: page({}),
			);
			const first = readNotes();
			await waitFor(() => expect(first.current.data).toBeDefined());

			const changes = {
				resolve: (_page: object): void => undefined,
				reject: (_error: Error): void => undefined,
			};
			const answer = new Promise<object>((resolve, reject) => {
				Object.assign(changes, { resolve, reject });
			});
			get.mockImplementation(() => answer);
			const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
			const { result } = renderHook(
				() => ({
					old: useTreeIsOld(),
					files: useAttachments(),
					create: useCreateNote(),
					drop: useBatchDeleteFolders(),
				}),
				{
					wrapper: ({ children }: { children: React.ReactNode }) => (
						<QueryClientProvider client={client}>
							<MemoryRouter>{children}</MemoryRouter>
						</QueryClientProvider>
					),
				},
			);
			await waitFor(() => expect(result.current.files.data).toHaveLength(1));
			return { client, result, changes };
		};

		it("calls it old until the changes are read", async () => {
			const { client, result, changes } = await setup("paged-old-1");
			expect(result.current.old).toBe(true);
			// An optimistic patch of an old copy leaves it old.
			act(() => {
				client.setQueryData(["vault-tree", "paged-old-1"], (tree: object) => ({ ...tree }));
			});
			expect(result.current.old).toBe(true);

			const seen: [boolean, number | undefined][] = [];
			const stop = client.getQueryCache().subscribe(() => {
				seen.push([result.current.old, result.current.files.data?.length]);
			});
			changes.resolve(page({ head: 2, attachments: [png("b", "new.png")] }));
			await waitFor(() => expect(result.current.old).toBe(false));
			stop();
			expect(result.current.files.data).toHaveLength(2);
			// Never "up to date" with the old list.
			expect(seen).not.toContainEqual([false, 1]);
		});

		it("knows a note of last time as a note at once", async () => {
			const { client } = await setup("paged-old-3");
			client.setQueryData(["vault-tree", "paged-old-3"], (tree: { notes: object[] }) => ({
				...tree,
				notes: [{ id: "n-known" }],
			}));
			const isNote = (id: string) =>
				renderHook(() => useIsNote(id, { enabled: true }), {
					wrapper: ({ children }: { children: React.ReactNode }) => (
						<QueryClientProvider client={client}>{children}</QueryClientProvider>
					),
				}).result.current;
			expect(isNote("n-known")).toBe(true);
			expect(isNote("n-unknown")).toBe(false);
		});

		it("stays old when a change cancels the read after its last reply", async () => {
			const { result, changes } = await setup("paged-old-4");
			let release = (): void => undefined;
			const gate = new Promise<void>((resolve) => {
				release = resolve;
			});
			const real = IdbTreeStore.prototype.rows;
			const rows = vi.spyOn(IdbTreeStore.prototype, "rows").mockImplementation(async function (
				this: IdbTreeStore,
			) {
				await gate;
				return real.call(this);
			});
			changes.resolve(page({ head: 2, attachments: [png("b", "new.png")] }));
			await waitFor(() => expect(rows).toHaveBeenCalled());
			get.mockImplementation(() => new Promise(() => undefined)); // the next read hangs
			let confirm = (): void => undefined;
			vi.mocked(api.post).mockReturnValueOnce(
				new Promise((resolve) => {
					confirm = () => resolve({ deleted: 1 });
				}),
			);
			// Cancels the read, whose rows then arrive for nobody.
			act(() => result.current.drop.mutate({ ids: ["f"] }));
			await waitFor(() => expect(api.post).toHaveBeenCalled());
			release();
			await act(() => new Promise((r) => setTimeout(r, 50)));
			rows.mockRestore();
			await act(async () => confirm());
			expect(result.current.files.data).toHaveLength(1);
			expect(result.current.old).toBe(true);
		});

		it("stays old, and on show, when the changes cannot be read", async () => {
			const { result, changes } = await setup("paged-old-2");
			changes.reject(new Error("offline"));
			await waitFor(() => expect(result.current.files.isError).toBe(true));
			expect(result.current.old).toBe(true);
			expect(result.current.files.data).toHaveLength(1);
		});
	});

	it("reads again after a failed New note stopped the first load", async () => {
		activeVault.id = "paged-create";
		get.mockImplementation((path: string) =>
			path.startsWith("/vault/tree/page")
				? new Promise(() => undefined)
				: Promise.resolve(page({})),
		);
		const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		const { result } = renderHook(() => ({ notes: useVaultNotes(), create: useCreateNote() }), {
			wrapper: ({ children }: { children: React.ReactNode }) => (
				<QueryClientProvider client={client}>
					<MemoryRouter>{children}</MemoryRouter>
				</QueryClientProvider>
			),
		});
		const walks = () => get.mock.calls.filter(([path]) => path === "/vault/tree/page").length;
		await waitFor(() => expect(walks()).toBe(1));
		get.mockImplementation(async () => page({}));
		// No live channel here, so the create fails.
		await act(() => result.current.create.mutateAsync({ folder: "", id: "n1" }).catch(() => null));
		await waitFor(() => expect(result.current.notes.data).toEqual([]));
	});

	it("a new browser learns of the pages from the vault list, before the tree", async () => {
		resetServerFeatures();
		activeVault.id = "paged-new";
		get.mockImplementation(async (path: string) =>
			path === "/vaults" ? { vaults: [], paged_vault_tree: true } : page({}),
		);
		const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		const wrapper = ({ children }: { children: React.ReactNode }) => (
			<QueryClientProvider client={client}>{children}</QueryClientProvider>
		);
		const vaults = renderHook(() => useVaults(), { wrapper }).result;
		await waitFor(() => expect(vaults.current.data).toEqual([]));
		const notes = renderHook(() => useVaultNotes(), { wrapper }).result;
		await waitFor(() => expect(notes.current.data).toEqual([]));
		expect(get.mock.calls.map(([path]) => path)).not.toContain("/vault/tree");
	});

	it("reads the whole tree from a server without the pages", async () => {
		activeVault.id = "paged-2";
		get.mockImplementation(async (path: string) => {
			if (path === "/vault/tree") {
				return BASE_TREE;
			}
			throw new ApiError(404, "not found");
		});
		const notes = readNotes();
		await waitFor(() => expect(notes.current.data).toHaveLength(BASE_TREE.notes.length));
	});
});
