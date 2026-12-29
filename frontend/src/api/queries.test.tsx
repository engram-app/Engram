import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, renderHook, waitFor } from "@testing-library/react";
import type React from "react";
import { toast } from "sonner";
import { afterEach, beforeEach, describe, expect, expectTypeOf, it, vi } from "vitest";
import { noteName } from "../lib/note-name";
import { syntheticFolderId } from "../viewer/tree/synthesize-folders";
import { getActiveVaultId, setActiveVaultId } from "./active-vault";
import { ApiError, api, setUpgradeHandler } from "./client";
import { CrdtOpError } from "./crdt-ops";
import {
	type Connection,
	type Folder,
	fetchAllFolderNotes,
	type Note,
	useAcceptTerms,
	useAppBootstrap,
	useBacklinks,
	useBatchDeleteAttachments,
	useBatchDeleteFolders,
	useBatchDeleteNotes,
	useBatchMoveAttachments,
	useBatchMoveFolders,
	useBatchMoveNotes,
	useCancelSubscription,
	useConfirmPlanChange,
	useCreateFolder,
	useCreateNote,
	useCreateVault,
	useDeleteFolder,
	useDeleteNote,
	useDeleteVault,
	useDuplicateNote,
	useFolderNotes,
	useFolders,
	useMe,
	useNote,
	usePlanChangePreview,
	useRenameAttachment,
	useRenameFolder,
	useRenameNote,
	useReverseCancel,
	useSearch,
	useSetOnboardingProfile,
	useTags,
	useTypes,
	useUpdateConnectionAccess,
	useUpdateProfile,
	useUploadAttachment,
	useVaultNotes,
	useVaults,
	type VaultTree,
	vaultTreeQueryOptions,
} from "./queries";
import { captureServerFeatures, pagedTreeEnabled, resetServerFeatures } from "./server-features";
import { dirOf } from "./vault-tree-patch";

vi.mock("sonner", () => ({
	toast: {
		error: vi.fn(),
		success: vi.fn(),
		info: vi.fn(),
	},
}));

// queries.ts pulls useNavigate from react-router (useCreateNote). Stub it so
// the hooks render without a Router in these unit tests. A shared spy (not a
// bare no-op) so tests can assert what useCreateNote navigates to.
const navigateSpy = vi.hoisted(() => vi.fn());
vi.mock("react-router", () => ({ useNavigate: () => navigateSpy }));

// Pin the active vault id so cache keys are deterministic for the
// optimistic-update tests below. The hook reads from a module-scoped
// store + localStorage; setting localStorage before module import is
// brittle, so we mock the hook directly.
vi.mock("./active-vault", async () => {
	const actual = await vi.importActual<typeof import("./active-vault")>("./active-vault");
	return { ...actual, useActiveVaultId: () => "42" };
});

const { get, post, patch, del, postRaw, uploadInParts } = vi.hoisted(() => ({
	postRaw: vi.fn(),
	uploadInParts: vi.fn(),
	get: vi.fn(),
	post: vi.fn(),
	patch: vi.fn(),
	del: vi.fn(),
}));

// Note create/delete now ride the CRDT channel, not REST. Mock the channel ops
// (crdtCreateNote echoes its minted doc_id back on success — the ok reply's
// doc_id equals the id we sent).
const { crdtCreateNote, crdtDeleteNote, crdtCreateNoteWithContent } = vi.hoisted(() => ({
	crdtCreateNote: vi.fn((docId: string, _path: string) => Promise.resolve(docId)),
	crdtDeleteNote: vi.fn((docId: string) => Promise.resolve({ doc_id: docId })),
	crdtCreateNoteWithContent: vi.fn((docId: string, _path: string, _md: string) =>
		Promise.resolve(docId),
	),
}));
vi.mock("./chunked-upload", () => ({ uploadInParts }));
vi.mock("./channel", () => ({ crdtCreateNote, crdtDeleteNote, crdtCreateNoteWithContent }));
vi.mock("./client", async () => {
	const actual = await vi.importActual<typeof import("./client")>("./client");
	return {
		...actual,
		api: { get, post, patch, del, postRaw },
		setTokenGetter: vi.fn(),
	};
});

let qc: QueryClient;

beforeEach(() => {
	get.mockReset();
	post.mockReset();
	postRaw.mockReset();
	uploadInParts.mockReset();
	resetServerFeatures();
	patch.mockReset();
	del.mockReset();
	crdtCreateNote.mockReset().mockImplementation((docId: string) => Promise.resolve(docId));
	crdtDeleteNote
		.mockReset()
		.mockImplementation((docId: string) => Promise.resolve({ doc_id: docId }));
	crdtCreateNoteWithContent
		.mockReset()
		.mockImplementation((docId: string) => Promise.resolve(docId));
	navigateSpy.mockClear();
	qc = new QueryClient();
});

afterEach(() => {
	qc.clear();
});

function wrapper({ children }: { children: React.ReactNode }) {
	return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}

describe("useAcceptTerms", () => {
	it("awaits onboarding/status refetch before mutateAsync resolves", async () => {
		// Seed the cache so invalidate triggers a refetch instead of a no-op.
		qc.setQueryData(["onboarding", "status"], { next_step: "agreement", enabled: true });

		let invalidateResolved = false;
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries").mockImplementation(async () => {
			await new Promise((r) => setTimeout(r, 20));
			invalidateResolved = true;
		});

		post.mockResolvedValue({ version: "v2.0", accepted_at: "2026-06-01T00:00:00Z" });

		const { result } = renderHook(() => useAcceptTerms(), { wrapper });

		await act(async () => {
			await result.current.mutateAsync({
				tos_version: "v2.0",
				tos_hash: "th",
				privacy_version: "v1.0",
				privacy_hash: "ph",
			});
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["onboarding", "status"] });
		// If onSuccess fires-and-forgets, this would still be false when mutateAsync resolves
		// and the user would be navigated with a stale cache (bug: double-accept).
		expect(invalidateResolved).toBe(true);
	});
});

// Accepting terms or pre-answering the tools step can provision the
// connector vault server-side. A vault list cached from before would hide it
// from the consent screen the user returns to moments later.
describe("mutations that can provision a vault", () => {
	it("useAcceptTerms invalidates the vault list", async () => {
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");
		post.mockResolvedValue({ version: "v2.0", accepted_at: "2026-06-01T00:00:00Z" });
		const { result } = renderHook(() => useAcceptTerms(), { wrapper });

		await act(async () => {
			await result.current.mutateAsync({
				tos_version: "v2.0",
				tos_hash: "th",
				privacy_version: "v1.0",
				privacy_hash: "ph",
			});
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vaults"] });
	});

	it("useSetOnboardingProfile invalidates the vault list", async () => {
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");
		patch.mockResolvedValue({ tools: ["claude_code"] });
		const { result } = renderHook(() => useSetOnboardingProfile(), { wrapper });

		await act(async () => {
			await result.current.mutateAsync({ tools: ["claude_code"], tools_prefilled: true });
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vaults"] });
	});
});

describe("useCreateVault", () => {
	// The onboarding vault step navigates to a parked OAuth consent the moment
	// mutateAsync resolves. If the status refetch is fire-and-forget, consent
	// mounts on the cached `gate_ok: false`, bounces back to the wizard, and the
	// user lands on `/` instead of the Approve button.
	it("awaits onboarding/status refetch before mutateAsync resolves", async () => {
		qc.setQueryData(["onboarding", "status"], { next_step: "vault", gate_ok: false });

		let statusResolved = false;
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries").mockImplementation(async (filters) => {
			if (filters?.queryKey?.[0] === "onboarding") {
				await new Promise((r) => setTimeout(r, 20));
				statusResolved = true;
			}
		});

		post.mockResolvedValue({ id: "v1", name: "Notes" });

		const { result } = renderHook(() => useCreateVault(), { wrapper });

		await act(async () => {
			await result.current.mutateAsync({ name: "Notes", client_id: "c1" });
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["onboarding", "status"] });
		expect(statusResolved).toBe(true);
	});
});

describe("useUpdateProfile", () => {
	// The identify hook stops or resumes PostHog capture off ["me"], so an
	// opt-out must land there with its new analytics id, not wait for a refetch.
	it("writes the analytics opt-out and id back into ['me']", async () => {
		qc.setQueryData(["me"], {
			user: { email: "a@b.c", analytics_id: "id-1", analytics_opt_out: false, locale: "ja" },
		});
		patch.mockResolvedValue({
			user: { email: "a@b.c", analytics_id: null, analytics_opt_out: true, locale: "en" },
		});

		const { result } = renderHook(() => useUpdateProfile(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ analytics_opt_out: true });
		});

		expect(patch).toHaveBeenCalledWith("/me", { analytics_opt_out: true });
		expect(qc.getQueryData(["me"])).toEqual({
			user: { email: "a@b.c", analytics_id: null, analytics_opt_out: true, locale: "ja" },
		});
	});
});

describe("useUpdateProfile failure", () => {
	// A save can commit and still fail on the wire. The toggle and the identify
	// hook must show what the server stored, not what the tab assumed.
	it("refetches ['me'] when an analytics opt-out save fails", async () => {
		qc.setQueryData(["me"], { user: { analytics_opt_out: false } });
		const invalidate = vi.spyOn(qc, "invalidateQueries");
		patch.mockRejectedValue(new Error("502"));

		const { result } = renderHook(() => useUpdateProfile(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ analytics_opt_out: true }).catch(() => undefined);
		});

		expect(invalidate).toHaveBeenCalledWith({ queryKey: ["me"] });
	});
});

describe("inline billing mutations", () => {
	it("useCancelSubscription POSTs and invalidates billing caches", async () => {
		post.mockResolvedValue({ scheduled_change: { effective_at: "2026-07-01T00:00:00Z" } });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useCancelSubscription(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync();
		});

		expect(post).toHaveBeenCalledWith("/billing/cancel-subscription");
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["billing", "status"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["billing", "subscription"] });
	});

	it("useReverseCancel POSTs and invalidates billing caches", async () => {
		post.mockResolvedValue({ scheduled_change: null });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useReverseCancel(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync();
		});

		expect(post).toHaveBeenCalledWith("/billing/reverse-cancel");
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["billing", "status"] });
	});

	it("useConfirmPlanChange forwards target_price_id and invalidates caches", async () => {
		post.mockResolvedValue({ transaction_id: "txn_xyz" });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useConfirmPlanChange(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync("pri_new");
		});

		expect(post).toHaveBeenCalledWith("/billing/plan-change/confirm", {
			target_price_id: "pri_new",
		});
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["billing", "subscription"] });
	});

	it("usePlanChangePreview stays disabled until a target is selected", () => {
		const { result } = renderHook(() => usePlanChangePreview(null), { wrapper });
		// No fetch happens for null target — query is disabled.
		expect(post).not.toHaveBeenCalled();
		expect(result.current.fetchStatus).toBe("idle");
	});
});

describe("useNote by id", () => {
	it("fetches /notes/by-id/:id and caches by id", async () => {
		get.mockResolvedValue({
			id: "42",
			path: "a.md",
			title: "A",
			folder: "",
			tags: [],
			version: 1,
			content: "# A",
			mtime: "s",
			created_at: "s",
			updated_at: "s",
		} as Note);
		const { result } = renderHook(() => useNote("42"), { wrapper });
		await waitFor(() => expect(result.current.isSuccess).toBe(true));
		expect(get).toHaveBeenCalledWith("/notes/by-id/42");
	});

	it("is disabled when id is null", () => {
		const { result } = renderHook(() => useNote(null), { wrapper });
		expect(result.current.fetchStatus).toBe("idle");
		expect(get).not.toHaveBeenCalled();
	});

	// Switching notes changes the query KEY, which normally drops straight back
	// to no-data/isLoading — and NotePage renders a full-pane spinner on that,
	// unmounting the header and the editor for the length of one request. The
	// previous note's data has to stay on screen until the next one lands.
	it("keeps the previous note's data while the next id loads", async () => {
		const noteFor = (id: string): Note =>
			({
				id,
				path: `${id}.md`,
				title: id,
				folder: "",
				tags: [],
				version: 1,
				content: `# ${id}`,
				mtime: "s",
				created_at: "s",
				updated_at: "s",
			}) as Note;
		get.mockImplementation((url: string) =>
			Promise.resolve(noteFor(url.slice(url.lastIndexOf("/") + 1))),
		);
		const { result, rerender } = renderHook(({ id }) => useNote(id), {
			wrapper,
			initialProps: { id: "42" },
		});
		await waitFor(() => expect(result.current.data?.id).toBe("42"));

		// Second fetch never settles: the whole window NotePage used to blank out.
		get.mockImplementation(() => new Promise<Note>(() => {}));
		rerender({ id: "43" });

		expect(result.current.isLoading).toBe(false);
		expect(result.current.data?.id).toBe("42");
		expect(result.current.isPlaceholderData).toBe(true);
	});

	// The FIRST note opened in a session has no previous note to hold, so
	// keepPreviousData has nothing to give and NotePage fell through to a
	// full-pane spinner for the length of the fetch (measured: the whole main
	// area wiped to a loading circle, #1317). But the vault tree already knows
	// this note's id, path and title — enough to render the chrome instantly
	// and leave only the body pending.
	it("falls back to the vault tree for a first open with no previous note", async () => {
		const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		// "42" is the VAULT id here — useActiveVaultId is mocked to it above.
		qc.setQueryData(["vault-tree", "42"], {
			folders: [],
			notes: [{ id: "cold-1", path: "folder/A.md", created_at: "s", updated_at: "s" }],
			attachments: [],
			change_seq: 1,
		});
		const treeWrapper = ({ children }: { children: React.ReactNode }) => (
			<QueryClientProvider client={qc}>{children}</QueryClientProvider>
		);

		// Fetch never settles — the entire window that used to be a spinner.
		get.mockImplementation(() => new Promise<Note>(() => {}));
		const { result } = renderHook(() => useNote("cold-1"), { wrapper: treeWrapper });

		expect(result.current.isLoading).toBe(false);
		expect(result.current.isPlaceholderData).toBe(true);
		expect(result.current.data?.id).toBe("cold-1");
		expect(result.current.data?.path).toBe("folder/A.md");
		// Derived from the path, same as every other tree-fed cache.
		expect(result.current.data?.title).toBe("A");
		// Body is genuinely unknown until the fetch lands — the placeholder must
		// not pretend the note is empty in any way that could be written back.
		expect(result.current.data?.content).toBe("");
	});

	it("prefers the previous note over the tree when navigating", async () => {
		const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
		qc.setQueryData(["vault-tree", "42"], {
			folders: [],
			notes: [{ id: "43", path: "folder/B.md", created_at: "s", updated_at: "s" }],
			attachments: [],
			change_seq: 1,
		});
		const treeWrapper = ({ children }: { children: React.ReactNode }) => (
			<QueryClientProvider client={qc}>{children}</QueryClientProvider>
		);
		get.mockResolvedValue({
			id: "42",
			path: "folder/A.md",
			title: "A",
			folder: "folder",
			tags: [],
			version: 1,
			content: "# A",
			mtime: "s",
			created_at: "s",
			updated_at: "s",
		} as Note);
		const { result, rerender } = renderHook(({ id }) => useNote(id), {
			wrapper: treeWrapper,
			initialProps: { id: "42" },
		});
		await waitFor(() => expect(result.current.data?.id).toBe("42"));

		get.mockImplementation(() => new Promise<Note>(() => {}));
		rerender({ id: "43" });

		// Swapping to the tree stub here would drop the note the user is still
		// reading — and NotePage's invariant would then have note 43's chrome
		// over note 42's live document. Previous data wins.
		expect(result.current.data?.id).toBe("42");
		expect(result.current.data?.content).toBe("# A");
	});
});

describe("useBacklinks", () => {
	// The API returns one row per EDGE — a source note linking twice (e.g. once
	// plain, once aliased) shows up twice. The panel keys rows by
	// source_note_id, so undeduped data renders duplicate rows / React key
	// warnings. `select` collapses to one row per source note, keeping the
	// first edge.
	it("dedupes multiple edges from the same source note, keeping the first", async () => {
		get.mockResolvedValue({
			backlinks: [
				{
					source_note_id: "src-1",
					source_path: "a.md",
					source_title: "A",
					alias: null,
					anchor: null,
				},
				{
					source_note_id: "src-1",
					source_path: "a.md",
					source_title: "A",
					alias: "x",
					anchor: "h1",
				},
				{
					source_note_id: "src-2",
					source_path: "b.md",
					source_title: "B",
					alias: null,
					anchor: null,
				},
			],
		});

		const { result } = renderHook(() => useBacklinks("42"), { wrapper });
		await waitFor(() => expect(result.current.isSuccess).toBe(true));

		expect(result.current.data?.map((b) => b.source_note_id)).toEqual(["src-1", "src-2"]);
		expect(result.current.data?.[0]?.alias).toBeNull();
	});
});

describe("useRenameNote", () => {
	it("sends crdt_create with the note id at the new path (rename-as-move) + invalidates", async () => {
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useRenameNote(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ id: "n1", old_path: "a/x.md", new_path: "b/y.md" });
		});

		// Rename/move = crdt_create for a KNOWN id at a new free path (backend
		// relocates the row in place). No REST /notes/rename.
		expect(crdtCreateNote).toHaveBeenCalledWith("n1", "b/y.md", { from: "a/x.md" });
		expect(post).not.toHaveBeenCalledWith("/notes/rename", expect.anything());
		// onSettled scopes invalidation by vault — broader keys would
		// touch other vaults' caches needlessly.
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["note", "42"] });
	});

	it("surfaces create_failed (target path occupied) to the caller", async () => {
		crdtCreateNote.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));

		const { result } = renderHook(() => useRenameNote(), { wrapper });
		await expect(
			result.current.mutateAsync({ id: "n1", old_path: "a.md", new_path: "b.md" }),
		).rejects.toMatchObject({ reason: "create_failed" });
	});

	// The server now replies id_conflict for a taken name (create_failed on
	// older servers); both must say the name is taken, not "Rename failed."
	it.each(["id_conflict", "create_failed"])("a %s says the name is taken", async (reason) => {
		vi.mocked(toast.error).mockClear();
		crdtCreateNote.mockRejectedValue(new CrdtOpError(reason, "crdt_create"));
		const { result } = renderHook(() => useRenameNote(), { wrapper });
		await act(async () => {
			await result.current
				.mutateAsync({ id: "n1", old_path: "a.md", new_path: "b.md" })
				.catch(() => {});
		});
		expect(toast.error).toHaveBeenCalledWith("A note with that name already exists.");
	});
});

describe("useRenameFolder", () => {
	it("POSTs /folders/rename and invalidates folders + folder lists", async () => {
		post.mockResolvedValue({ renamed: true, old_path: "a", new_path: "b", count: 3 });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useRenameFolder(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ old_path: "a", new_path: "b" });
		});

		expect(post).toHaveBeenCalledWith("/folders/rename", {
			old_path: "a",
			new_path: "b",
		});
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
	});

	it("surfaces 409 as ApiError", async () => {
		post.mockRejectedValue(new ApiError(409, "conflict"));

		const { result } = renderHook(() => useRenameFolder(), { wrapper });
		await expect(
			result.current.mutateAsync({ old_path: "a", new_path: "b" }),
		).rejects.toMatchObject({ status: 409 });
	});

	it.each([
		[
			new ApiError(503, "folder_unavailable", 30),
			"This folder can't be moved right now. Try again shortly.",
		],
		[new ApiError(409, "conflict"), "A folder with that name already exists."],
	])("toasts what the server said (%s)", async (err, copy) => {
		vi.mocked(toast.error).mockClear();
		post.mockRejectedValue(err);
		const { result } = renderHook(() => useRenameFolder(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ old_path: "a", new_path: "b" }).catch(() => {});
		});
		expect(toast.error).toHaveBeenCalledWith(copy);
	});

	// A refused move may be about something inside the folder, so it must not
	// claim that a folder of this name is at the destination.
	it.each([
		["a/b", "c/b"],
		["a/b", "b"],
	])("does not blame the folder name for a refused move (%s to %s)", async (from, to) => {
		vi.mocked(toast.error).mockClear();
		post.mockRejectedValue(new ApiError(409, "conflict"));
		const { result } = renderHook(() => useRenameFolder(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ old_path: from, new_path: to }).catch(() => {});
		});
		expect(toast.error).toHaveBeenCalledWith(
			"Can't move this folder. A name is already taken at the destination.",
		);
	});
});

describe("useDeleteNote", () => {
	it("sends crdt_delete by id and invalidates folders + folder list + note", async () => {
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useDeleteNote(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ id: "42", path: "foo bar/x y.md" });
		});

		// Delete rides the CRDT channel by id (parity with the plugin) — the
		// server owns path/folder lookups, so the client just supplies the id.
		expect(crdtDeleteNote).toHaveBeenCalledWith("42", undefined);
		expect(del).not.toHaveBeenCalled();
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
		// onMutate invalidates (not removes) the note's cache, keyed by id, so a
		// mounted useNote(id) observer on the open note reconnects instead of
		// orphaning on a destroyed Query object.
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["note", "42", "42"] });
	});

	it("surfaces a rejected crdt_delete (e.g. disconnected) to the caller", async () => {
		crdtDeleteNote.mockRejectedValue(new CrdtOpError("disconnected", "crdt_delete"));

		const { result } = renderHook(() => useDeleteNote(), { wrapper });
		await expect(result.current.mutateAsync({ id: "7", path: "gone.md" })).rejects.toMatchObject({
			reason: "disconnected",
		});
	});
});

// #1430 review: a permanent join refusal rejects every held op. Each one must
// fold into the single shared refusal toast, not add its own generic error.
describe("permanent join refusal toasts", () => {
	const refusalToast = [
		"Changes can't be saved: your account can't sync right now.",
		{ id: "crdt-join-refused" },
	];

	it("a refused delete shows the shared refusal toast, not 'Delete failed.'", async () => {
		vi.mocked(toast.error).mockClear();
		crdtDeleteNote.mockRejectedValue(new CrdtOpError("account_suspended", "crdt_delete"));

		const { result } = renderHook(() => useDeleteNote(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ id: "7", path: "x.md" }).catch(() => {});
		});

		expect(toast.error).toHaveBeenCalledTimes(1);
		expect(toast.error).toHaveBeenCalledWith(...refusalToast);
	});

	it("a refused create shows the shared refusal toast", async () => {
		vi.mocked(toast.error).mockClear();
		crdtCreateNote.mockRejectedValue(new CrdtOpError("onboarding_required", "crdt_create"));

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		seedRawFolders({ folders: [] });
		await act(async () => {
			await result.current.mutateAsync({ folder: "", id: MINTED_ID }).catch(() => {});
		});

		expect(toast.error).toHaveBeenCalledTimes(1);
		expect(toast.error).toHaveBeenCalledWith(...refusalToast);
	});
});

describe("useDuplicateNote", () => {
	it("GETs source content then genesis-creates the copy at new_path (no POST /notes)", async () => {
		get.mockResolvedValue({ path: "a.md", content: "hello world" });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useDuplicateNote(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ src_path: "a.md", new_path: "a (copy).md" });
		});

		expect(get).toHaveBeenCalledWith("/notes/a.md");
		// Copy content genesis-created over the crdt channel at the new path.
		expect(crdtCreateNoteWithContent).toHaveBeenCalledWith(
			expect.any(String),
			"a (copy).md",
			"hello world",
		);
		expect(post).not.toHaveBeenCalledWith("/notes", expect.anything());
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
	});

	it("surfaces create_failed (target occupied) so callers can toast", async () => {
		get.mockResolvedValue({ content: "x" });
		crdtCreateNoteWithContent.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));

		const { result } = renderHook(() => useDuplicateNote(), { wrapper });
		await expect(
			result.current.mutateAsync({ src_path: "a.md", new_path: "a (copy).md" }),
		).rejects.toMatchObject({ reason: "create_failed" });
	});

	it("mirrors the optimistic placeholder into the tree by-id list", async () => {
		seedRawFolders({
			folders: [{ id: "f9", parent_id: null, name: "dst", count: 1 }],
		});
		seedFolderNotesById("f9", [{ id: "a", path: "dst/a.md" }]);
		qc.setQueryData(["folderNotes", "42", "dst"], { notes: [] });

		get.mockResolvedValue({ content: "x" });
		let resolveCreate: () => void = () => {};
		crdtCreateNoteWithContent.mockReturnValue(
			new Promise((r) => {
				resolveCreate = () => r("real-dup");
			}),
		);

		const { result } = renderHook(() => useDuplicateNote(), { wrapper });
		act(() => {
			result.current.mutate({ src_path: "dst/a.md", new_path: "dst/a copy.md" });
		});

		await waitFor(() => {
			const byId = notesById("f9");
			expect(byId?.some((n) => n.path === "dst/a copy.md")).toBe(true);
		});

		resolveCreate();

		// After success the placeholder id is swapped for the minted doc_id.
		await waitFor(() => {
			const byId = notesById("f9");
			expect(byId?.some((n) => n.id === "real-dup")).toBe(true);
		});
	});
});

describe("useDeleteFolder", () => {
	it("DELETEs encoded folder path and invalidates folders + folder lists", async () => {
		del.mockResolvedValue({ deleted: true });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useDeleteFolder(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ path: "my folder/sub" });
		});

		expect(del).toHaveBeenCalledWith("/folders/my%20folder/sub?recursive=true");
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
		// A folder holding only attachments is synthesized from the attachments
		// cache, not from /api/folders. Skip this and the recursive delete removes
		// the attachment server-side while the stale cache keeps re-deriving the
		// folder — the same revert this hook exists to stop.
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});

	it("surfaces backend errors as ApiError", async () => {
		del.mockRejectedValue(new ApiError(404, "not found"));

		const { result } = renderHook(() => useDeleteFolder(), { wrapper });
		await expect(result.current.mutateAsync({ path: "gone" })).rejects.toMatchObject({
			status: 404,
		});
	});
});

// ── Optimistic-update behaviour ──────────────────────────────
//
// These tests don't assert on network calls — that's the responsibility
// of the per-mutation specs above. They lock in the snappy-UI contract:
// caches mutate synchronously on `onMutate`, and `onError` restores the
// pre-mutation snapshot so a rejected request leaves no visible trace.

const EMPTY_TREE: VaultTree = { folders: [], notes: [], attachments: [] };

// Seed folder rows in wire shape (`{ folders: [...] }`), the way tests wrote
// them when `['folders']` was its own cache entry.
function seedRawFolders(payload: {
	folders: Array<{ id?: string | null; name: string; count: number; parent_id?: string | null }>;
}) {
	patchSeededTree((tree) => ({
		...tree,
		folders: [
			...tree.folders.filter((f) => !payload.folders.some((n) => n.name === f.name)),
			...payload.folders.map((f) => ({
				id: f.id ?? null,
				name: f.name,
				count: f.count,
				parent_id: f.parent_id ?? null,
			})),
		],
	}));
}

function readSeededTree(): VaultTree {
	return qc.getQueryData<VaultTree>(["vault-tree", "42"]) ?? EMPTY_TREE;
}

function patchSeededTree(fn: (tree: VaultTree) => VaultTree) {
	qc.setQueryData<VaultTree>(["vault-tree", "42"], fn(readSeededTree()));
}

// Folder rows live in the ONE vault-tree entry now. `id: null` is what the
// wire actually sends for a derived folder (one with no marker row), which is
// most of them — `selectFolders`/`folderPathForId` map it to `syn:<path>`.
function seedFolders(folders: Array<{ name: string; count: number; id?: string | null }>) {
	patchSeededTree((tree) => ({
		...tree,
		folders: [
			...tree.folders.filter((f) => !folders.some((n) => n.name === f.name)),
			...folders.map((f) => ({
				id: f.id ?? null,
				name: f.name,
				count: f.count,
				parent_id: null,
			})),
		],
	}));
}

describe("optimistic rename note", () => {
	// One cache to check: the tree the sidebar renders. Folder counts follow
	// from where the notes are, so a move out of `a` into `b` fixes both counts
	// without either being written by hand.
	const seedRename = () => {
		seedFolders([
			{ name: "a", count: 1 },
			{ name: "b", count: 0 },
		]);
		seedFolderNotesById("syn:a", [{ id: "n1", path: "a/x.md" }]);
	};

	it("re-paths the note and both folder counts before the network resolves", async () => {
		seedRename();

		// Hold crdt_create so we can inspect the optimistic state.
		let resolveRename: () => void = () => {};
		crdtCreateNote.mockReturnValue(
			new Promise((r) => {
				resolveRename = () => r("n1");
			}),
		);

		const { result } = renderHook(() => useRenameNote(), { wrapper });
		act(() => {
			result.current.mutate({ id: "n1", old_path: "a/x.md", new_path: "b/x.md" });
		});

		await waitFor(() => {
			expect(notesById("syn:a").map((n) => n.path)).toEqual([]);
		});
		expect(notesById("syn:b").map((n) => n.path)).toContain("b/x.md");

		const { folders } = readSeededTree();
		// `a` is DERIVED (no marker): with its only note gone the server stops
		// listing it, and so does the tree, rather than showing an empty ghost.
		expect(folders.find((f) => f.name === "a")).toBeUndefined();
		expect(folders.find((f) => f.name === "b")?.count).toBe(1);

		// Settle the promise so React Query unwinds cleanly.
		resolveRename();
	});

	it("restores the pre-mutation snapshot when the mutation rejects", async () => {
		seedRename();
		crdtCreateNote.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));

		const { result } = renderHook(() => useRenameNote(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ id: "n1", old_path: "a/x.md", new_path: "b/x.md" });
			} catch {
				// Expected — we want the rollback.
			}
		});

		expect(notesById("syn:a").map((n) => n.path)).toEqual(["a/x.md"]);
		expect(notesById("syn:b")).toEqual([]);
		expect(readSeededTree().folders.find((f) => f.name === "a")?.count).toBe(1);
	});
});

describe("optimistic delete note", () => {
	const seedDelete = () => {
		seedFolders([{ name: "", count: 2 }]);
		seedFolderNotesById("root", [
			{ id: "1", path: "gone.md" },
			{ id: "2", path: "stays.md" },
		]);
	};

	it("removes the note from the tree before the request resolves", async () => {
		seedDelete();
		let resolveDelete: () => void = () => {};
		crdtDeleteNote.mockReturnValue(
			new Promise((r) => {
				resolveDelete = () => r({ doc_id: "1" });
			}),
		);

		const { result } = renderHook(() => useDeleteNote(), { wrapper });
		act(() => {
			result.current.mutate({ id: "1", path: "gone.md" });
		});

		await waitFor(() => {
			expect(notesById("root").map((n) => n.path)).toEqual(["stays.md"]);
		});

		resolveDelete();
	});

	it("restores the tree when the delete fails", async () => {
		seedDelete();
		crdtDeleteNote.mockRejectedValue(new CrdtOpError("disconnected", "crdt_delete"));

		const { result } = renderHook(() => useDeleteNote(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ id: "1", path: "gone.md" });
			} catch {
				// expected
			}
		});

		expect(
			notesById("root")
				.map((n) => n.path)
				.sort(),
		).toEqual(["gone.md", "stays.md"]);
	});
});

// ── Id-stable optimistic updates (URL-by-id Task 9) ─────────
//
// Notes are cached by id (`['note', vaultId, id]`). On rename, the
// id never changes — only `path` / `folder` shift. The cache entry
// must update in place under the same key; the prior path-keyed
// shuffle (write to new key + remove old) is dead.

function seedNoteById(id: string, note: Partial<Note>) {
	qc.setQueryData(["note", "42", id], {
		id,
		path: "",
		title: "",
		folder: "",
		tags: [],
		version: 1,
		content: "",
		mtime: "s",
		created_at: "s",
		updated_at: "s",
		...note,
	} satisfies Note);
}

describe("rename note moves the open note's header optimistically", () => {
	// An open editor's header reads `useNote(id)`, so it has to flip the instant
	// the user commits — waiting for onSettled's refetch reads as lag. The rename
	// only patches the tree; `useNote` overlays the tree's path onto the body,
	// so these tests observe through the hook, never the raw body cache (which
	// is deliberately left alone and may hold a stale path).
	//
	// Safe because note-page.tsx keys its CRDT doc on `note.id` (stable across a
	// rename) and only reads `path` for display + the `.md` gate.
	const seed = () => {
		// Seeded data is the truth here; a mount-time refetch through the mocked
		// client would replace it with nothing.
		qc.setQueryDefaults(["vault-tree"], { staleTime: Number.POSITIVE_INFINITY });
		qc.setQueryDefaults(["note"], { staleTime: Number.POSITIVE_INFINITY });
		seedFolders([
			{ name: "a", count: 1 },
			{ name: "b", count: 0 },
		]);
		seedFolderNotesById("syn:a", [{ id: "42", path: "a/x.md" }]);
		seedNoteById("42", { id: "42", path: "a/x.md", folder: "a", title: "X", content: "# X" });
	};

	it("flips the open note's path while the rename is in flight", async () => {
		seed();
		let resolveCreate!: (v: string) => void;
		crdtCreateNote.mockReturnValue(
			new Promise((r) => {
				resolveCreate = r;
			}),
		);

		const { result } = renderHook(() => ({ note: useNote("42"), rename: useRenameNote() }), {
			wrapper,
		});
		act(() => {
			result.current.rename.mutate({ id: "42", old_path: "a/x.md", new_path: "b/y.md" });
		});

		await waitFor(() => {
			expect(result.current.note.data?.path).toBe("b/y.md");
		});
		expect(result.current.note.data?.folder).toBe("b");
		// Body is untouched — only the location moves.
		expect(result.current.note.data?.content).toBe("# X");

		resolveCreate("42");
	});

	// The sidebar row and the note-body header read different caches, so both
	// have to flip together or one lags a refetch behind the other.
	it("re-paths the sidebar row so the tree name flips too", async () => {
		seed();
		let resolveCreate!: (v: string) => void;
		crdtCreateNote.mockReturnValue(
			new Promise((r) => {
				resolveCreate = r;
			}),
		);

		const { result } = renderHook(() => useRenameNote(), { wrapper });
		act(() => {
			result.current.mutate({ id: "42", old_path: "a/x.md", new_path: "a/y.md" });
		});

		await waitFor(() => {
			expect(notesById("syn:a")[0]?.path).toBe("a/y.md");
		});

		resolveCreate("42");
	});

	it("restores the sidebar row when the rename is refused", async () => {
		seed();
		crdtCreateNote.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));

		const { result } = renderHook(() => useRenameNote(), { wrapper });
		act(() => {
			result.current.mutate({ id: "42", old_path: "a/x.md", new_path: "a/y.md" });
		});

		await waitFor(() => expect(result.current.isError).toBe(true));
		expect(notesById("syn:a")[0]?.path).toBe("a/x.md");
	});

	it("moves the open note's path back when the rename is refused", async () => {
		seed();
		crdtCreateNote.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));

		const { result } = renderHook(() => ({ note: useNote("42"), rename: useRenameNote() }), {
			wrapper,
		});
		act(() => {
			result.current.rename.mutate({ id: "42", old_path: "a/x.md", new_path: "b/y.md" });
		});

		await waitFor(() => expect(result.current.rename.isError).toBe(true));
		// One rollback (the tree) is the whole story: the header follows it.
		expect(result.current.note.data?.path).toBe("a/x.md");
		expect(result.current.note.data?.folder).toBe("a");
		expect(result.current.note.data?.content).toBe("# X");
	});
});

describe("rename folder does NOT re-path cached child notes optimistically", () => {
	it("leaves cached [note, vaultId, *] under the old prefix untouched while in flight", async () => {
		seedRawFolders({
			folders: [
				{ name: "src", count: 1 },
				{ name: "src/sub", count: 1 },
			],
		});
		seedTreeNotes([
			{ id: "10", path: "src/a.md" },
			{ id: "11", path: "src/sub/b.md" },
			{ id: "99", path: "other/c.md" },
		]);
		seedNoteById("10", { id: "10", path: "src/a.md", folder: "src" });
		seedNoteById("11", { id: "11", path: "src/sub/b.md", folder: "src/sub" });
		seedNoteById("99", { id: "99", path: "other/c.md", folder: "other" });

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useRenameFolder(), { wrapper });
		act(() => {
			result.current.mutate({ old_path: "src", new_path: "dst" });
		});

		// The folders cache renames optimistically…
		await waitFor(() => {
			const folders = readSeededTree();
			expect(folders?.folders.some((f) => f.name === "dst")).toBe(true);
		});
		// …but child note caches keep their old paths (no early CRDT re-enroll).
		expect(qc.getQueryData<Note>(["note", "42", "10"])?.path).toBe("src/a.md");
		expect(qc.getQueryData<Note>(["note", "42", "11"])?.path).toBe("src/sub/b.md");
		expect(qc.getQueryData<Note>(["note", "42", "99"])?.path).toBe("other/c.md");

		resolvePost({ renamed: true, old_path: "src", new_path: "dst", count: 2 });
	});
});

// ── useFolders surfaces id + parent_id (Headless Tree Task 17) ────
//
// Backend `GET /api/folders` returns `{folders: [{id, name, count,
// parent_id}, ...]}` (commit 935b7bbf). The headless-tree consumer
// keys nodes by id and discovers tree shape via parent_id, so the
// Folder type and the parsed query data must surface both fields
// verbatim. `name` continues to carry the FULL folder path — that
// shape is load-bearing for existing consumers and stays.

// What these hooks READ (all derive from one /vault/tree fetch, and the
// convergence + no-fan-out invariants) lives in api/vault-tree.test.tsx, which
// drives them against a real tree payload.

describe("Folder type", () => {
	it("exposes id (string), parent_id (string | null), name (string), count (number)", () => {
		expectTypeOf<Folder>().toMatchTypeOf<{
			id: string;
			parent_id: string | null;
			name: string;
			count: number;
		}>();
	});
});

// ── Batch mutation hooks (Task 19) ────────────────────────────
//
// Four hooks mirroring the single-target rename/delete pattern but
// targeting the backend's atomic /batch-{delete,move} endpoints. Each:
//   1. Sends a UUID `X-Idempotency-Key` header (backend dedupes via the
//      IdempotencyKey plug installed Tasks 7/8).
//   2. Patches every affected cache slice in `onMutate` so the UI moves
//      instantly — important for tree multi-select where the user just
//      ctrl-clicked five rows and hit delete.
//   3. Rolls those patches back on error.
//   4. Invalidates `['vault-tree']` on success
//      so the server is the eventual source of truth (and so any
//      server-side cascade we don't model client-side gets reconciled).

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu;

// Put notes in the folder the sidebar keys under `folderId`, creating the
// folder row if the test didn't seed one. Root keys under the ROOT_FOLDER_ID
// sentinel and has no row at all.
function seedFolderNotesById(
	folderId: string,
	notes: Array<{ id: string; path?: string; folder?: string }>,
) {
	const dir =
		folderId === "root"
			? ""
			: folderId.startsWith("syn:")
				? folderId.slice(4)
				: (readSeededTree().folders.find((f) => f.id === folderId)?.name ?? `f${folderId}`);
	if (dir !== "" && !readSeededTree().folders.some((f) => f.name === dir)) {
		seedFolders([{ name: dir, count: 0, id: folderId.startsWith("syn:") ? null : folderId }]);
	}
	patchSeededTree((tree) => ({
		...tree,
		notes: [
			...tree.notes.filter((existing) => !notes.some((n) => n.id === existing.id)),
			...notes.map((n) => ({
				id: n.id,
				path: n.path ?? (dir === "" ? `n${n.id}.md` : `${dir}/n${n.id}.md`),
				created_at: "",
				updated_at: "",
			})),
		],
	}));
}

// Notes at the given paths. A DERIVED folder (null id) is listed by the server
// only because notes are filed in it, so a test that seeds one with a count
// must seed the notes too — the tree re-derives folder rows from them.
function seedTreeNotes(notes: Array<{ id: string; path: string }>) {
	patchSeededTree((tree) => ({
		...tree,
		notes: [...tree.notes, ...notes.map((n) => ({ ...n, created_at: "", updated_at: "" }))],
	}));
}

// The notes filed directly in the folder the sidebar keys under `folderId`:
// the vault root's sentinel, a derived folder's `syn:<path>`, or a marker id.
// `title` and `folder` are derived from the path, as the tree does.
function notesById(folderId: string) {
	const tree = readSeededTree();
	const dir =
		folderId === "root"
			? ""
			: folderId.startsWith("syn:")
				? folderId.slice(4)
				: tree.folders.find((f) => f.id === folderId)?.name;
	return tree.notes
		.filter((n) => dir !== undefined && dirOf(n.path) === dir)
		.map((n) => ({ ...n, title: noteName(n.path), folder: dirOf(n.path) }));
}

describe("useBatchDeleteNotes", () => {
	it("sends one crdt_delete per id (no batch REST call)", async () => {
		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ ids: ["1", "2"] });
		});

		expect(crdtDeleteNote).toHaveBeenCalledWith("1", undefined);
		expect(crdtDeleteNote).toHaveBeenCalledWith("2", undefined);
		expect(crdtDeleteNote).toHaveBeenCalledTimes(2);
		expect(post).not.toHaveBeenCalled();
	});

	it("optimistically removes ids from the tree the sidebar reads", async () => {
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }, { id: "3" }]);
		seedFolderNotesById("6", [{ id: "4" }]);

		let resolveDeletes: () => void = () => {};
		crdtDeleteNote.mockReturnValue(
			new Promise((r) => {
				resolveDeletes = () => r({ doc_id: "x" });
			}),
		);

		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1", "2", "4"] });
		});

		await waitFor(() => {
			const list5 = notesById("5");
			expect(list5?.map((n) => n.id)).toEqual(["3"]);
		});

		const list6 = notesById("6");
		expect(list6?.map((n) => n.id)).toEqual([]);

		resolveDeletes();
	});

	it("rolls back every patched list when a delete rejects", async () => {
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }, { id: "3" }]);
		crdtDeleteNote.mockRejectedValue(new CrdtOpError("disconnected", "crdt_delete"));

		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ ids: ["1", "2"] });
			} catch {
				// expected
			}
		});

		const list = notesById("5");
		expect(list?.map((n) => n.id).sort()).toEqual(["1", "2", "3"]);
	});

	it("invalidates the vault tree on success", async () => {
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ ids: ["1", "2"] });
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});

	it("reconciles server truth even on a (partial) failure — Promise.all is not atomic", async () => {
		// A mid-batch reject leaves some ids already deleted server-side while
		// onError restores EVERY optimistically-removed row (including the gone
		// ones). Reconciliation must run on the failure path too, else the tree
		// shows phantom notes (404 on click) until an unrelated refetch.
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }]);
		crdtDeleteNote.mockRejectedValue(new CrdtOpError("rate_limited", "crdt_delete"));
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ ids: ["1", "2"] });
			} catch {
				// expected
			}
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});

	it("optimistically strips deleted root notes from the by-id root list", async () => {
		// Root notes share the one id-keyed cache under the 'root' sentinel.
		seedFolderNotesById("root", [
			{ id: "1", path: "a.md", folder: "" },
			{ id: "2", path: "b.md", folder: "" },
		]);

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1"] });
		});

		await waitFor(() => {
			const root = notesById("root");
			expect(root?.map((n) => n.id)).toEqual(["2"]);
		});

		resolvePost({ deleted: 1 });
	});

	it("rolls back the by-id root list when a delete rejects", async () => {
		seedFolderNotesById("root", [{ id: "1", path: "a.md", folder: "" }]);
		crdtDeleteNote.mockRejectedValue(new CrdtOpError("disconnected", "crdt_delete"));

		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ ids: ["1"] });
			} catch {
				// expected
			}
		});

		const root = notesById("root");
		expect(root?.map((n) => n.id)).toEqual(["1"]);
	});
});

// The caller mints the note id, so the optimistic row is addressable the moment
// it renders — no `optimistic-` placeholder that gets swapped on ack.
const MINTED_ID = "01920000-0000-7000-8000-000000000abc";

describe("useCreateNote — optimistic placeholder", () => {
	it('inserts a placeholder at root (by-id "root") then swaps it for the real note', async () => {
		// Root notes share the one id-keyed cache under the 'root' sentinel.

		// Hold crdt_create pending so the optimistic placeholder is observable,
		// then resolve with the minted doc_id (the ok reply echoes the id we sent).
		let resolveCreate: () => void = () => {};
		crdtCreateNote.mockImplementation(
			(docId: string) =>
				new Promise<string>((r) => {
					resolveCreate = () => r(docId);
				}),
		);

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		seedRawFolders({ folders: [] });
		act(() => {
			result.current.mutate({ folder: "", id: MINTED_ID });
		});

		await waitFor(() => {
			const root = notesById("root");
			expect(root).toHaveLength(1);
			// Final id from the start — not a throwaway that gets swapped later.
			expect(root?.[0]?.id).toBe(MINTED_ID);
			expect(root?.[0]?.title).toBe("Untitled");
		});

		// The very id the row is already rendering under goes on the wire.
		expect(crdtCreateNote).toHaveBeenCalledWith(MINTED_ID, "Untitled.md", { genesis: true });

		resolveCreate();

		await waitFor(() => {
			const root = notesById("root");
			// Unchanged id; only `pending` settles.
			expect(root?.[0]?.id).toBe(MINTED_ID);
			expect(root?.[0]?.pending).toBe(false);
		});
	});

	// getQueryData(["vaults"]) bypasses useVaults's `select`, so the cache still
	// holds the wire shape ({ vaults: [...] }), not the post-select array. This
	// is the shape the key actually has whenever it was last populated by the
	// real queryFn or by useAppBootstrap's seed (see the useVaults describe
	// block below); reading it as a bare array throws inside onSuccess and
	// silently kills the navigate call.
	it("navigates to the vault-scoped route using the raw { vaults } cache shape", async () => {
		qc.setQueryData(["vaults"], { vaults: [{ id: "42", slug: "work" }] });

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ folder: "", id: MINTED_ID });
		});

		// The `justCreated` state is what puts the note page's inline title into
		// rename mode with "Untitled" selected — part of the create contract, not
		// incidental, so assert it rather than loosening to the path alone.
		expect(navigateSpy).toHaveBeenCalledWith(`/v/work/${MINTED_ID}`, {
			state: { justCreated: true },
		});
	});

	// The wire returns DERIVED folders (no marker row; listed because notes sit in them) with
	// a null id; `selectFolders` maps those to `syn:<path>` for consumers, but the
	// raw cache keeps the null. Resolving the target folder off the raw cache
	// therefore yielded null for most real-world folders, so the optimistic insert
	// was skipped entirely and the new note only appeared after a reload.
	it("inserts a placeholder into a DERIVED folder's list (null id -> syn:)", async () => {
		seedRawFolders({
			folders: [{ id: null, parent_id: null, name: "Media", count: 0 }],
		});

		let resolveCreate: () => void = () => {};
		crdtCreateNote.mockImplementation(
			(docId: string) =>
				new Promise<string>((r) => {
					resolveCreate = () => r(docId);
				}),
		);

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		act(() => {
			result.current.mutate({ folder: "Media", id: MINTED_ID });
		});

		await waitFor(() => {
			const rows = notesById("syn:Media");
			expect(rows).toHaveLength(1);
			expect(rows?.[0]?.path).toBe("Media/Untitled.md");
			expect(rows?.[0]?.id).toBe(MINTED_ID);
		});

		resolveCreate();

		await waitFor(() => {
			const rows = notesById("syn:Media");
			expect(rows?.[0]?.pending).toBe(false);
		});
	});

	// A collapsed folder has never fetched its notes, so there's no list to patch.
	// The create still has to mark it stale, or the note stays invisible until a
	// reload even after the server confirms it.
	it("invalidates the target folder's list when it wasn't cached", async () => {
		seedRawFolders({
			folders: [{ id: "f9", parent_id: null, name: "Archive", count: 0 }],
		});
		const invalidate = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		act(() => {
			result.current.mutate({ folder: "Archive", id: MINTED_ID });
		});

		await waitFor(() => expect(result.current.isSuccess).toBe(true));
		expect(invalidate).toHaveBeenCalledWith(
			expect.objectContaining({ queryKey: ["vault-tree", "42"] }),
		);
	});

	it("inserts a placeholder into the by-id list for a subfolder", async () => {
		seedRawFolders({
			folders: [{ id: "f9", parent_id: null, name: "sub", count: 0 }],
		});

		let resolveCreate: () => void = () => {};
		crdtCreateNote.mockImplementation(
			(docId: string) =>
				new Promise<string>((r) => {
					resolveCreate = () => r(docId);
				}),
		);

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		act(() => {
			result.current.mutate({ folder: "sub", id: MINTED_ID });
		});

		await waitFor(() => {
			const byId = notesById("f9");
			expect(byId).toHaveLength(1);
			expect(byId?.[0]?.id).toBe(MINTED_ID);
		});

		resolveCreate();

		await waitFor(() => {
			const byId = notesById("f9");
			expect(byId?.[0]?.id).toBe(MINTED_ID);
		});
	});

	it("bumps the name and retries when crdt_create fails with create_failed (path owned)", async () => {
		// First attempt: the path is already owned → create_failed. Second attempt
		// (bumped name) succeeds by echoing its minted id.
		crdtCreateNote
			.mockRejectedValueOnce(new CrdtOpError("create_failed", "crdt_create"))
			.mockImplementation((docId: string) => Promise.resolve(docId));

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ folder: "", id: MINTED_ID });
		});

		expect(crdtCreateNote).toHaveBeenCalledTimes(2);
		expect(crdtCreateNote.mock.calls[0]![1]).toBe("Untitled.md");
		expect(crdtCreateNote.mock.calls[1]![1]).toBe("Untitled 1.md");
		// Only the PATH is retried — a collision rejects the path, not the id, and
		// the optimistic row is already rendering under it.
		expect(crdtCreateNote.mock.calls[0]![0]).toBe(MINTED_ID);
		expect(crdtCreateNote.mock.calls[1]![0]).toBe(MINTED_ID);
	});

	// The unresolved-wikilink "create this note" affordance passes a specific
	// filename derived from the link target, instead of taking the "Untitled.md"
	// default — same mutation/hook as the sidebar "New note" button.
	it("creates at a caller-supplied name instead of Untitled.md", async () => {
		crdtCreateNote.mockImplementation((docId: string) => Promise.resolve(docId));

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ folder: "", id: MINTED_ID, name: "songebobsss.md" });
		});

		expect(crdtCreateNote).toHaveBeenCalledWith(MINTED_ID, "songebobsss.md", { genesis: true });
	});

	it("offers the upgrade at notes_cap_reached without retrying", async () => {
		const upgrade = vi.fn();
		setUpgradeHandler(upgrade);
		crdtCreateNote.mockRejectedValue(new CrdtOpError("notes_cap_reached", "crdt_create"));

		const { result } = renderHook(() => useCreateNote(), { wrapper });
		await expect(result.current.mutateAsync({ folder: "", id: MINTED_ID })).rejects.toMatchObject({
			reason: "notes_cap_reached",
		});
		expect(crdtCreateNote).toHaveBeenCalledTimes(1);
		await waitFor(() => expect(upgrade).toHaveBeenCalledWith("notes_cap_exceeded"));
		setUpgradeHandler(null);
	});
});

describe("useBatchMoveNotes", () => {
	it("sends one crdt_create per id at target_folder/basename (no batch REST)", async () => {
		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({
				ids: ["1", "2"],
				target_folder: "dst",
				paths: { "1": "a/x.md", "2": "b/y.md" },
			});
		});

		expect(crdtCreateNote).toHaveBeenCalledWith("1", "dst/x.md", { from: "a/x.md" });
		expect(crdtCreateNote).toHaveBeenCalledWith("2", "dst/y.md", { from: "b/y.md" });
		expect(post).not.toHaveBeenCalled();
	});

	it("moves to the vault root as a bare basename", async () => {
		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({
				ids: ["1"],
				target_folder: "",
				paths: { "1": "a/x.md" },
			});
		});
		expect(crdtCreateNote).toHaveBeenCalledWith("1", "x.md", { from: "a/x.md" });
	});

	it("optimistically strips moved notes from source lists before resolution", async () => {
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }, { id: "3" }]);
		seedFolderNotesById("9", [{ id: "4" }]);

		let resolveMove: () => void = () => {};
		crdtCreateNote.mockReturnValue(
			new Promise((r) => {
				resolveMove = () => r("1");
			}),
		);

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({
				ids: ["1", "2"],
				target_folder: "dst",
				paths: { "1": "x.md", "2": "y.md" },
			});
		});

		await waitFor(() => {
			const src = notesById("5");
			expect(src?.map((n) => n.id)).toEqual(["3"]);
		});

		resolveMove();
	});

	it("rolls back source list when a move rejects (target occupied)", async () => {
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }, { id: "3" }]);
		crdtCreateNote.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({
					ids: ["1", "2"],
					target_folder: "dst",
					paths: { "1": "x.md", "2": "y.md" },
				});
			} catch {
				// expected
			}
		});

		const src = notesById("5");
		expect(src?.map((n) => n.id).sort()).toEqual(["1", "2", "3"]);
	});

	it("optimistically updates folder counts so the tree rebuilds on a move", async () => {
		seedRawFolders({
			folders: [
				{ id: "5", parent_id: null, name: "src", count: 3 },
				{ id: "9", parent_id: null, name: "dst", count: 1 },
			],
		});
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }, { id: "3" }]);
		seedFolderNotesById("9", [{ id: "4" }]);

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1", "2"], target_folder: "dst" });
		});

		await waitFor(() => {
			const folders = readSeededTree();
			const byId = Object.fromEntries((folders?.folders ?? []).map((f) => [f.id, f.count]));
			expect(byId["5"]).toBe(1); // 3 source notes - 2 moved
			expect(byId["9"]).toBe(3); // 1 target note + 2 moved
		});

		resolvePost({ moved: 2 });
	});

	it("rolls back folder counts on server error", async () => {
		seedRawFolders({
			folders: [
				{ id: "5", parent_id: null, name: "src", count: 3 },
				{ id: "9", parent_id: null, name: "dst", count: 1 },
			],
		});
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }, { id: "3" }]);
		crdtCreateNote.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({
					ids: ["1", "2"],
					target_folder: "dst",
					paths: { "1": "src/1.md", "2": "src/2.md" },
				});
			} catch {
				// expected
			}
		});

		const folders = readSeededTree();
		const byId = Object.fromEntries((folders?.folders ?? []).map((f) => [f.id, f.count]));
		expect(byId["5"]).toBe(3);
		expect(byId["9"]).toBe(1);
	});

	it("moves notes to the vault root: appends to the by-id root list, strips the source", async () => {
		seedRawFolders({
			folders: [{ id: "5", parent_id: null, name: "src", count: 2 }],
		});
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }]);
		// Root shares the one id-keyed cache under the 'root' sentinel.

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1"], target_folder: "" });
		});

		await waitFor(() => {
			const root = notesById("root");
			expect(root?.map((n) => n.id)).toContain("1");
			expect(root?.find((n) => n.id === "1")?.folder).toBe("");
			const src = notesById("5");
			expect(src?.map((n) => n.id)).toEqual(["2"]);
		});

		resolvePost({ moved: 1 });
	});

	it("moves a note FROM the root into a folder (strips the by-id root list)", async () => {
		seedRawFolders({
			folders: [{ id: "9", parent_id: null, name: "dst", count: 0 }],
		});
		seedFolderNotesById("root", [{ id: "1", path: "a.md", folder: "" }]);

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1"], target_folder: "dst" });
		});

		await waitFor(() => {
			const root = notesById("root");
			expect(root?.map((n) => n.id)).toEqual([]);
			const dst = notesById("9");
			expect(dst?.map((n) => n.id)).toContain("1");
		});

		resolvePost({ moved: 1 });
	});

	it("moves notes into a DERIVED folder (no marker) keyed under its syn: id", async () => {
		seedRawFolders({
			// A derived folder comes back from the backend with a null id; the
			// optimistic patch must key its note list under syn:<path>, the same id
			// the loader uses, and bump its count by name (id is null in this cache).
			folders: [
				{ id: "5", parent_id: null, name: "src", count: 2 },
				{ id: null, parent_id: null, name: "Derived", count: 0 },
			] as unknown as Folder[],
		});
		seedFolderNotesById("5", [{ id: "1" }, { id: "2" }]);

		let resolveMove: () => void = () => {};
		crdtCreateNote.mockReturnValue(
			new Promise((r) => {
				resolveMove = () => r("1");
			}),
		);

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({
				ids: ["1"],
				target_folder: "Derived",
				paths: { "1": "src/x.md" },
			});
		});

		await waitFor(() => {
			const dst = notesById("syn:Derived");
			expect(dst?.map((n) => n.id)).toContain("1");
			expect(dst?.find((n) => n.id === "1")?.folder).toBe("Derived");
			const src = notesById("5");
			expect(src?.map((n) => n.id)).toEqual(["2"]);
			const folders = readSeededTree();
			expect(folders?.folders.find((f) => f.name === "Derived")?.count).toBe(1);
		});

		expect(crdtCreateNote).toHaveBeenCalledWith("1", "Derived/x.md", { from: "src/x.md" });
		expect(post).not.toHaveBeenCalled();

		resolveMove();
	});

	it("decrements a DERIVED source folder count when moving notes OUT of it", async () => {
		// Source is a derived folder (null id in the raw cache, note list keyed
		// under its syn:<path> loader id). The decrement must match it by name.
		seedRawFolders({
			folders: [
				{ id: null, parent_id: null, name: "Derived", count: 2 },
				{ id: "9", parent_id: null, name: "dst", count: 0 },
			] as unknown as Folder[],
		});
		seedFolderNotesById("syn:Derived", [{ id: "1" }, { id: "2" }]);

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1"], target_folder: "dst" });
		});

		await waitFor(() => {
			const folders = readSeededTree();
			expect(folders?.folders.find((f) => f.name === "Derived")?.count).toBe(1);
			const src = notesById("syn:Derived");
			expect(src?.map((n) => n.id)).toEqual(["2"]);
		});

		resolvePost({ moved: 1 });
	});

	it("reconciles server truth even on a (partial) failure — crdt_create per id is not atomic", async () => {
		// Promise.all over per-id crdt_create: a mid-batch reject leaves some ids
		// moved server-side while onError restores every optimistically re-pathed
		// row → notes shown in the OLD folder until an unrelated refetch. Reconcile
		// must run on the failure path too.
		crdtCreateNote.mockRejectedValue(new CrdtOpError("create_failed", "crdt_create"));
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({
					ids: ["1"],
					target_folder: "dst",
					paths: { "1": "src/a.md" },
				});
			} catch {
				// expected
			}
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});
});

describe("useBatchDeleteFolders", () => {
	it("POSTs ids with UUID idempotency header", async () => {
		post.mockResolvedValue({ deleted: 2 });

		const { result } = renderHook(() => useBatchDeleteFolders(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ ids: ["7", "8"] });
		});

		expect(post).toHaveBeenCalledWith(
			"/folders/batch-delete",
			{ ids: ["7", "8"] },
			expect.objectContaining({
				headers: expect.objectContaining({
					"X-Idempotency-Key": expect.stringMatching(UUID_RE),
				}),
			}),
		);
	});

	it("optimistically removes target folders + descendants from the folders cache", async () => {
		seedRawFolders({
			folders: [
				{ id: "7", parent_id: null, name: "top", count: 0 },
				{ id: "8", parent_id: "7", name: "top/sub", count: 0 },
				{ id: "9", parent_id: null, name: "other", count: 0 },
			],
		});
		seedFolderNotesById("7", [{ id: "1" }]);
		seedFolderNotesById("8", [{ id: "2" }]);

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchDeleteFolders(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["7"] });
		});

		await waitFor(() => {
			const folders = readSeededTree();
			expect(folders?.folders.map((f) => f.id).sort()).toEqual(["9"]);
		});

		// The notes inside the deleted folder and its descendant go with it —
		// `removeFolders` matches by path prefix, so the cascade needs no
		// descendant walk. The sibling is untouched.
		expect(notesById("7")).toEqual([]);
		expect(notesById("8")).toEqual([]);

		resolvePost({ deleted: 2 });
	});

	// #1145. The raw cache sends `id: null` for every DERIVED folder (one holding
	// no note directly). The tree only ever holds post-select ids, so it passes
	// `syn:<path>` for these — and the optimistic patch used to compare that
	// against the raw `null`, which never matches. Result: selecting a derived
	// folder produced no optimistic removal at all, and the row lingered until
	// the server round-trip landed. Same shape as the #1140 bug.
	it("optimistically removes a DERIVED folder selected by its synthetic id", async () => {
		seedRawFolders({
			folders: [
				{ id: null, parent_id: null, name: "derived", count: 2 },
				{ id: "9", parent_id: null, name: "other", count: 0 },
			],
		});
		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchDeleteFolders(), { wrapper });
		act(() => {
			result.current.mutate({ ids: [syntheticFolderId("derived")] });
		});

		await waitFor(() => {
			const folders = readSeededTree();
			expect(folders?.folders.map((f) => f.name)).toEqual(["other"]);
		});

		resolvePost({ deleted: 1 });
	});

	// The nastier half of the same bug: EVERY derived folder carries `id: null`,
	// so keying the cascade set on the raw id conflated them all. Deleting `top`
	// put `null` in the removed set via its derived child, and the filter then
	// matched that `null` against an UNRELATED derived folder elsewhere in the
	// tree — optimistically deleting a folder the user never selected.
	it("cascades onto a DERIVED child without taking unrelated derived folders with it", async () => {
		seedRawFolders({
			folders: [
				{ id: "7", parent_id: null, name: "top", count: 0 },
				// Derived child: no marker row of its own, so the wire sends a null
				// id — but its parent_id is the real parent, so the cascade walk
				// reaches it and must key it on its synthetic id.
				{ id: null, parent_id: "7", name: "top/sub", count: 3 },
				// Unrelated derived folder. Also `id: null`. Must survive.
				{ id: null, parent_id: "9", name: "other/keep", count: 1 },
				{ id: "9", parent_id: null, name: "other", count: 0 },
			],
		});
		seedTreeNotes([
			{ id: "s1", path: "top/sub/1.md" },
			{ id: "s2", path: "top/sub/2.md" },
			{ id: "s3", path: "top/sub/3.md" },
			{ id: "k1", path: "other/keep/1.md" },
		]);
		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchDeleteFolders(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["7"] });
		});

		await waitFor(() => {
			const folders = readSeededTree();
			expect(folders?.folders.map((f) => f.name).sort()).toEqual(["other", "other/keep"]);
		});

		resolvePost({ deleted: 2 });
	});

	it("rolls back the folders cache when the server rejects", async () => {
		seedRawFolders({
			folders: [
				{ id: "7", parent_id: null, name: "top", count: 0 },
				{ id: "9", parent_id: null, name: "other", count: 0 },
			],
		});
		post.mockRejectedValue(new ApiError(500, "boom"));

		const { result } = renderHook(() => useBatchDeleteFolders(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ ids: ["7"] });
			} catch {
				// expected
			}
		});

		const folders = readSeededTree();
		expect(folders?.folders.map((f) => f.id).sort()).toEqual(["7", "9"]);
	});

	it("reconciles server truth on the error path (lost ack after a committed delete)", async () => {
		// A single atomic POST, but a network error AFTER the server commits (or a
		// non-transactional partial delete) makes onError restore the folders while
		// the server actually dropped them → phantom folders until an unrelated
		// refetch. Reconciliation must run on the error path too.
		seedRawFolders({
			folders: [{ id: "7", parent_id: null, name: "top", count: 0 }],
		});
		post.mockRejectedValue(new ApiError(500, "boom"));
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchDeleteFolders(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ ids: ["7"] });
			} catch {
				// expected
			}
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});
});

describe("useBatchMoveFolders", () => {
	it("POSTs target_parent (NOT target_folder) with UUID idempotency header", async () => {
		post.mockResolvedValue({ moved: 1 });

		const { result } = renderHook(() => useBatchMoveFolders(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ ids: ["7"], target_parent: "dst" });
		});

		expect(post).toHaveBeenCalledWith(
			"/folders/batch-move",
			// Regression: the folders endpoint uses `target_parent`, NOT
			// `target_folder` (notes endpoint). Don't conflate them.
			{ ids: ["7"], target_parent: "dst" },
			expect.objectContaining({
				headers: expect.objectContaining({
					"X-Idempotency-Key": expect.stringMatching(UUID_RE),
				}),
			}),
		);
	});

	it("optimistically rewrites parent_id + name prefix for moved folder + descendants", async () => {
		seedRawFolders({
			folders: [
				{ id: "7", parent_id: null, name: "src", count: 0 },
				{ id: "8", parent_id: "7", name: "src/sub", count: 0 },
				{ id: "9", parent_id: null, name: "dst", count: 0 },
			],
		});

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchMoveFolders(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["7"], target_parent: "dst" });
		});

		await waitFor(() => {
			const folders = readSeededTree();
			expect(folders?.folders.find((f) => f.id === "7")?.name).toBe("dst/src");
		});

		const folders = readSeededTree();
		// Descendant's path prefix moves with its ancestor.
		expect(folders?.folders.find((f) => f.id === "8")?.name).toBe("dst/src/sub");
		// Unrelated folder untouched.
		expect(folders?.folders.find((f) => f.id === "9")?.name).toBe("dst");
		// `parent_id` is deliberately NOT patched: synthesizeFolders re-derives
		// every parent link from the path, so the path IS the parent linkage.
		// See synthesize-folders.test.ts.

		resolvePost({ moved: 2 });
	});

	it("re-parents a folder under a DERIVED parent (syn: id)", async () => {
		seedRawFolders({
			// Derived parent: backend id is null. The moved folder's parent_id must
			// flip to syn:<path> (the loader id), and its name prefix to the path.
			folders: [
				{ id: "7", parent_id: null, name: "src", count: 0 },
				{ id: null, parent_id: null, name: "Derived", count: 0 },
			] as unknown as Folder[],
		});

		let resolvePost!: (v: unknown) => void;
		post.mockReturnValue(
			new Promise((r) => {
				resolvePost = r;
			}),
		);

		const { result } = renderHook(() => useBatchMoveFolders(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["7"], target_parent: "Derived" });
		});

		await waitFor(() => {
			expect(readSeededTree().folders.find((f) => f.id === "7")?.name).toBe("Derived/src");
		});

		expect(post).toHaveBeenCalledWith(
			"/folders/batch-move",
			{ ids: ["7"], target_parent: "Derived" },
			expect.anything(),
		);

		resolvePost({ moved: 1 });
	});

	it("rolls back on error", async () => {
		seedRawFolders({
			folders: [
				{ id: "7", parent_id: null, name: "src", count: 0 },
				{ id: "8", parent_id: "7", name: "src/sub", count: 0 },
			],
		});
		post.mockRejectedValue(new ApiError(409, "conflict"));

		const { result } = renderHook(() => useBatchMoveFolders(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ ids: ["7"], target_parent: "dst" });
			} catch {
				// expected
			}
		});

		const folders = readSeededTree();
		expect(folders?.folders.find((f) => f.id === "7")?.name).toBe("src");
		expect(folders?.folders.find((f) => f.id === "7")?.parent_id).toBeNull();
		expect(folders?.folders.find((f) => f.id === "8")?.name).toBe("src/sub");
	});

	it("reconciles server truth on the error path (lost ack after a committed move)", async () => {
		// Single atomic POST, but a network error after the server commits (or a
		// non-transactional partial move) runs onError, which restores the
		// optimistically re-pathed folders the server actually moved → phantom
		// state until an unrelated refetch. Reconcile on both paths.
		seedRawFolders({
			folders: [{ id: "7", parent_id: null, name: "src", count: 0 }],
		});
		post.mockRejectedValue(new ApiError(500, "boom"));
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchMoveFolders(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ ids: ["7"], target_parent: "dst" });
			} catch {
				// expected
			}
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});
});

describe("useSearch", () => {
	it("forwards an abort signal so superseded searches are cancelled", async () => {
		post.mockResolvedValue({ results: [] });

		const { result } = renderHook(() => useSearch("alpha"), { wrapper });
		await waitFor(() => expect(result.current.isSuccess).toBe(true));

		expect(post).toHaveBeenCalledWith(
			"/search",
			{ query: "alpha", limit: 20 },
			{ signal: expect.any(AbortSignal) },
		);
	});

	it("keeps previous results visible while the next query is in flight", async () => {
		const firstResults = [{ id: "1", path: "a.md", title: "A" }];
		post.mockResolvedValueOnce({ results: firstResults });

		const { result, rerender } = renderHook(({ q }) => useSearch(q), {
			wrapper,
			initialProps: { q: "alpha" },
		});
		await waitFor(() => expect(result.current.data).toEqual(firstResults));

		// Second query never resolves during the assertion window — previous
		// results must remain rendered instead of flickering to empty.
		post.mockImplementationOnce(() => new Promise(() => {}));
		rerender({ q: "alpha beta" });

		expect(result.current.data).toEqual(firstResults);
		expect(result.current.isPlaceholderData).toBe(true);
	});

	it("posts type and date filters when provided", async () => {
		post.mockResolvedValue({ results: [] });

		renderHook(
			() =>
				useSearch("x", {
					type: "Playbook",
					createdAfter: "2026-01-01T00:00:00Z",
					createdBefore: "2026-06-01T00:00:00Z",
					updatedAfter: "2026-02-01T00:00:00Z",
					updatedBefore: "2026-07-01T00:00:00Z",
				}),
			{ wrapper },
		);

		await waitFor(() =>
			expect(post).toHaveBeenCalledWith(
				"/search",
				{
					query: "x",
					limit: 20,
					type: "Playbook",
					created_after: "2026-01-01T00:00:00Z",
					created_before: "2026-06-01T00:00:00Z",
					updated_after: "2026-02-01T00:00:00Z",
					updated_before: "2026-07-01T00:00:00Z",
				},
				{ signal: expect.any(AbortSignal) },
			),
		);
	});

	it("omits unset filters from the POST body", async () => {
		post.mockResolvedValue({ results: [] });

		renderHook(() => useSearch("x", { type: "Playbook" }), { wrapper });

		await waitFor(() =>
			expect(post).toHaveBeenCalledWith(
				"/search",
				{ query: "x", limit: 20, type: "Playbook" },
				{ signal: expect.any(AbortSignal) },
			),
		);
	});
});

describe("useTags", () => {
	// TagsController sends `%{tags: [%{name: ...}]}`, but the hook DECLARED
	// `string[]` — an unchecked assertion, so TypeScript believed it and every
	// consumer got objects while the types promised strings. Rendering one in an
	// <option> crashed the whole page with "Objects are not valid as a React
	// child". The hook's contract stays string[]; it now earns it.
	it("flattens the {name} rows the API actually sends into plain strings", async () => {
		get.mockResolvedValue({ tags: [{ name: "project" }, { name: "reading" }] });

		const { result } = renderHook(() => useTags(), { wrapper });

		await waitFor(() => expect(result.current.data).toEqual(["project", "reading"]));
	});

	// The `enabled: Boolean(vaultId)` guard is not covered here: this file mocks
	// useActiveVaultId to a constant "42" for every test, so there is no honest
	// way to observe the disabled state without changing that for all 90 of them.
});

describe("useTypes", () => {
	it("flattens the {name} rows the API actually sends into plain strings", async () => {
		get.mockResolvedValue({ types: [{ name: "meeting" }, { name: "playbook" }] });

		const { result } = renderHook(() => useTypes(), { wrapper });

		await waitFor(() => expect(result.current.data).toEqual(["meeting", "playbook"]));
	});
});

describe("useSearch filters for folder and tags", () => {
	it("posts folder and tags when provided", async () => {
		post.mockResolvedValue({ results: [] });

		renderHook(() => useSearch("x", { folder: "Archive", tags: ["a", "b"] }), { wrapper });

		await waitFor(() =>
			expect(post).toHaveBeenCalledWith(
				"/search",
				{ query: "x", limit: 20, folder: "Archive", tags: ["a", "b"] },
				{ signal: expect.any(AbortSignal) },
			),
		);
	});

	it("omits an empty tag list rather than sending []", async () => {
		post.mockResolvedValue({ results: [] });

		renderHook(() => useSearch("x", { tags: [] }), { wrapper });

		await waitFor(() =>
			expect(post).toHaveBeenCalledWith(
				"/search",
				{ query: "x", limit: 20 },
				{ signal: expect.any(AbortSignal) },
			),
		);
	});
});

describe("useRenameAttachment", () => {
	it("POSTs /attachments/rename with {old_path, new_path} and invalidates folders + attachments", async () => {
		post.mockResolvedValue({ renamed: true, old_path: "img/a.png", new_path: "img/b.png" });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useRenameAttachment(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ old_path: "img/a.png", new_path: "img/b.png" });
		});

		expect(post).toHaveBeenCalledWith("/attachments/rename", {
			old_path: "img/a.png",
			new_path: "img/b.png",
		});
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});

	it("surfaces 409 as ApiError", async () => {
		post.mockRejectedValue(new ApiError(409, "conflict"));

		const { result } = renderHook(() => useRenameAttachment(), { wrapper });
		await expect(
			result.current.mutateAsync({ old_path: "a.png", new_path: "b.png" }),
		).rejects.toMatchObject({ status: 409 });
	});

	it.each([
		[409, "A file with that name already exists."],
		[404, "File no longer exists."],
	])("a %i says file, not note", async (status, copy) => {
		vi.mocked(toast.error).mockClear();
		post.mockRejectedValue(new ApiError(status, "refused"));
		const { result } = renderHook(() => useRenameAttachment(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ old_path: "a.png", new_path: "b.png" }).catch(() => {});
		});
		expect(toast.error).toHaveBeenCalledWith(copy);
	});
});

describe("optimistic attachment rename / move / delete", () => {
	const seed = () =>
		qc.setQueryData(["vault-tree", "42"], {
			folders: [],
			notes: [],
			attachments: [
				{
					id: "a1",
					path: "a.zip",
					mime_type: "application/zip",
					size_bytes: 1,
					mtime: 0,
					updated_at: "s",
				},
			],
			change_seq: 1,
		});
	const paths = () => readSeededTree().attachments.map((x) => x.path);

	it("re-paths before the server answers, and rolls back on refusal", async () => {
		seed();
		let reject: (e: unknown) => void = () => {};
		post.mockReturnValue(
			new Promise((_r, rj) => {
				reject = rj;
			}),
		);
		const { result } = renderHook(() => useRenameAttachment(), { wrapper });
		act(() => {
			result.current.mutate({ old_path: "a.zip", new_path: "b.zip" });
		});
		await waitFor(() => expect(paths()).toEqual(["b.zip"]));
		await act(async () => {
			reject(new ApiError(409, "conflict"));
		});
		await waitFor(() => expect(paths()).toEqual(["a.zip"]));
	});

	it("moves and deletes before the server answers", async () => {
		seed();
		post.mockReturnValue(new Promise(() => undefined));
		const move = renderHook(() => useBatchMoveAttachments(), { wrapper });
		act(() => {
			move.result.current.mutate({ paths: ["a.zip"], target_folder: "files" });
		});
		await waitFor(() => expect(paths()).toEqual(["files/a.zip"]));

		const del = renderHook(() => useBatchDeleteAttachments(), { wrapper });
		act(() => {
			del.result.current.mutate({ paths: ["files/a.zip"] });
		});
		await waitFor(() => expect(paths()).toEqual([]));
	});
});

describe("moving onto a taken name", () => {
	it("names the file and folder when one file is refused", async () => {
		post.mockRejectedValue(new ApiError(409, "conflict"));
		const { result } = renderHook(() => useBatchMoveAttachments(), { wrapper });
		await act(async () => {
			await result.current
				.mutateAsync({ paths: ["a/song.flac"], target_folder: "music" })
				.catch(() => undefined);
		});
		expect(toast.error).toHaveBeenCalledWith("music already has a file named song.flac.");
	});

	it("says a name is taken when a batch is refused", async () => {
		post.mockRejectedValue(new ApiError(409, "conflict"));
		const { result } = renderHook(() => useBatchMoveAttachments(), { wrapper });
		await act(async () => {
			await result.current
				.mutateAsync({ paths: ["a.png", "b.png"], target_folder: "" })
				.catch(() => undefined);
		});
		expect(toast.error).toHaveBeenCalledWith(
			"Nothing was moved: a file with the same name is already there.",
		);
	});
});

describe("useBatchMoveAttachments", () => {
	it("POSTs paths + target_folder with UUID X-Idempotency-Key header", async () => {
		post.mockResolvedValue({ moved: 2 });

		const { result } = renderHook(() => useBatchMoveAttachments(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ paths: ["a.png", "b.png"], target_folder: "img" });
		});

		expect(post).toHaveBeenCalledWith(
			"/attachments/batch-move",
			{ paths: ["a.png", "b.png"], target_folder: "img" },
			expect.objectContaining({
				headers: expect.objectContaining({
					"X-Idempotency-Key": expect.stringMatching(UUID_RE),
				}),
			}),
		);
	});

	it("invalidates folders + attachments on success", async () => {
		post.mockResolvedValue({ moved: 1 });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchMoveAttachments(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ paths: ["a.png"], target_folder: "img" });
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});

	it("reconciles the attachments list on the error path (lost ack after a committed move)", async () => {
		post.mockRejectedValue(new ApiError(500, "boom"));
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchMoveAttachments(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ paths: ["a.png"], target_folder: "img" });
			} catch {
				// expected
			}
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});
});

describe("useBatchDeleteAttachments", () => {
	it("POSTs paths with UUID X-Idempotency-Key header", async () => {
		post.mockResolvedValue({ deleted: 2 });

		const { result } = renderHook(() => useBatchDeleteAttachments(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ paths: ["a.png", "b.png"] });
		});

		expect(post).toHaveBeenCalledWith(
			"/attachments/batch-delete",
			{ paths: ["a.png", "b.png"] },
			expect.objectContaining({
				headers: expect.objectContaining({
					"X-Idempotency-Key": expect.stringMatching(UUID_RE),
				}),
			}),
		);
	});

	it("invalidates folders + attachments on success", async () => {
		post.mockResolvedValue({ deleted: 2 });
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchDeleteAttachments(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync({ paths: ["a.png", "b.png"] });
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});

	it("reconciles the attachments list on the error path (lost ack after a committed delete)", async () => {
		// No optimistic removal here, so a lost ack (server committed, client saw a
		// network error) leaves the DELETED attachments still showing until a
		// refetch — onSuccess-only reconcile never fires. Reconcile on both paths.
		post.mockRejectedValue(new ApiError(500, "boom"));
		const invalidateSpy = vi.spyOn(qc, "invalidateQueries");

		const { result } = renderHook(() => useBatchDeleteAttachments(), { wrapper });
		await act(async () => {
			try {
				await result.current.mutateAsync({ paths: ["a.png"] });
			} catch {
				// expected
			}
		});

		expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
	});
});

describe("useUploadAttachment", () => {
	function wrapper() {
		const qc = new QueryClient({
			defaultOptions: { queries: { retry: false }, mutations: { retry: false } },
		});
		const Wrapper = ({ children }: { children: React.ReactNode }) => (
			<QueryClientProvider client={qc}>{children}</QueryClientProvider>
		);
		return { qc, Wrapper };
	}

	it("POSTs the raw file and invalidates the vault tree", async () => {
		postRaw.mockResolvedValue({ attachment: { id: "a1", path: "pic.png" } });
		const { qc, Wrapper } = wrapper();
		const spy = vi.spyOn(qc, "invalidateQueries");
		const { result } = renderHook(() => useUploadAttachment(), { wrapper: Wrapper });
		const file = new File(["abc"], "pic.png", {
			type: "image/png",
			lastModified: 1_718_000_000_500,
		});

		await act(async () => {
			await result.current.mutateAsync({ path: "pic.png", file });
		});

		expect(postRaw).toHaveBeenCalledWith(
			"/attachments",
			file,
			{ path: "pic.png", mtime: 1_718_000_000, mime_type: "image/png" },
			{ signal: expect.any(AbortSignal) },
		);
		// The account's signal: it aborts only on a sign-out or account change.
		expect(postRaw.mock.calls[0]![3].signal.aborted).toBe(false);
		expect(uploadInParts).not.toHaveBeenCalled();
		expect(spy).toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(spy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
	});

	it("uploads in parts only when the server offers them and the file is bigger than a part", async () => {
		captureServerFeatures({
			features: { chunked_attachment_upload: true, attachment_part_size: 4 },
		});
		uploadInParts.mockResolvedValue({ attachment: { id: "b", path: "big.bin" } });
		postRaw.mockResolvedValue({ attachment: { id: "s", path: "small.bin" } });
		const { Wrapper } = wrapper();
		const { result } = renderHook(() => useUploadAttachment(), { wrapper: Wrapper });

		await act(async () => {
			await result.current.mutateAsync({ path: "big.bin", file: new File(["12345"], "big.bin") });
			await result.current.mutateAsync({
				path: "small.bin",
				file: new File(["1234"], "small.bin"),
			});
		});

		expect(uploadInParts).toHaveBeenCalledTimes(1);
		expect(uploadInParts.mock.calls[0]![1]).toBe("big.bin");
		expect(postRaw).toHaveBeenCalledTimes(1);
	});

	it("hands progress and retry callbacks to the parts upload", async () => {
		captureServerFeatures({
			features: { chunked_attachment_upload: true, attachment_part_size: 4 },
		});
		uploadInParts.mockResolvedValue({ attachment: { id: "b", path: "big.bin" } });
		const { Wrapper } = wrapper();
		const { result } = renderHook(() => useUploadAttachment(), { wrapper: Wrapper });
		const onProgress = vi.fn();
		const onRetry = vi.fn();
		await act(async () => {
			await result.current.mutateAsync({
				path: "big.bin",
				file: new File(["12345"], "big.bin"),
				onProgress,
				onRetry,
			});
		});
		expect(uploadInParts.mock.calls[0]![2]).toMatchObject({ onProgress, onRetry });
	});

	it("sends a big file raw when the server has no parts", async () => {
		captureServerFeatures({ features: { chunked_attachment_upload: false } });
		postRaw.mockResolvedValue({ attachment: { id: "b", path: "big.bin" } });
		const { Wrapper } = wrapper();
		const { result } = renderHook(() => useUploadAttachment(), { wrapper: Wrapper });
		await act(async () => {
			await result.current.mutateAsync({ path: "big.bin", file: new File(["12345"], "big.bin") });
		});
		expect(uploadInParts).not.toHaveBeenCalled();
		expect(postRaw).toHaveBeenCalledTimes(1);
	});

	// The response is the full row, so a cached tree takes it as a patch instead
	// of re-downloading the vault per upload. The channel's echo of the same
	// upload then lands on a known path and is a no-op.
	it("patches the uploaded row into a cached tree without re-fetching it", async () => {
		const row = {
			id: "a1",
			path: "pic.png",
			mime_type: "image/png",
			size_bytes: 3,
			mtime: 1_718_000_000,
			updated_at: "u",
		};
		postRaw.mockResolvedValue({ attachment: row });
		const { qc, Wrapper } = wrapper();
		qc.setQueryData(["vault-tree", "42"], { folders: [], notes: [], attachments: [] });
		const spy = vi.spyOn(qc, "invalidateQueries");
		const { result } = renderHook(() => useUploadAttachment(), { wrapper: Wrapper });

		await act(async () => {
			await result.current.mutateAsync({ path: "pic.png", file: new File(["abc"], "pic.png") });
		});

		expect(spy).not.toHaveBeenCalledWith({ queryKey: ["vault-tree", "42"] });
		expect(qc.getQueryData<VaultTree>(["vault-tree", "42"])?.attachments).toEqual([row]);
		expect(spy).toHaveBeenCalledWith({ queryKey: ["folderNotes", "42"] });
	});
});

describe("useAppBootstrap seeding useVaults", () => {
	// Regression guard: useAppBootstrap seeds the ["vaults"] cache key with the
	// same wire shape ({ vaults: [...] }) the /vaults queryFn itself returns, so
	// useVaults's `select` unwraps it into the array on the very first render,
	// with no extra fetch. If the seed is ever "simplified" to a bare array,
	// `select` returns undefined and every vault-list consumer breaks silently.
	it("useVaults resolves the seeded vault array, not undefined", async () => {
		get.mockResolvedValueOnce({
			onboarding: { enabled: false },
			capabilities: { tier: "free", limits: {} },
			vaults: { vaults: [{ id: "42", slug: "work", name: "Work" }] },
		});

		const boot = renderHook(() => useAppBootstrap(), { wrapper });
		await waitFor(() => expect(boot.result.current.isSuccess).toBe(true));

		const vaults = renderHook(() => useVaults(), { wrapper });
		await waitFor(() => expect(vaults.result.current.isFetching).toBe(false));
		expect(vaults.result.current.data).toEqual([{ id: "42", slug: "work", name: "Work" }]);
	});

	it("tells the tree read whether this server has pages", async () => {
		get.mockResolvedValueOnce({
			onboarding: { enabled: false },
			capabilities: { tier: "free", limits: {} },
			vaults: { vaults: [], paged_vault_tree: true },
		});

		const boot = renderHook(() => useAppBootstrap(), { wrapper });
		await waitFor(() => expect(boot.result.current.isSuccess).toBe(true));

		expect(pagedTreeEnabled()).toBe(true);
		resetServerFeatures();
	});

	// The reconcile has to happen HERE, inside the queryFn, and not in an effect
	// on the gate: parent effects run after their children's, so by then the
	// sidebar's folder/attachment queries have already gone out under the dead
	// id and 404'd. Guards the wiring — the pick itself is covered in
	// active-vault.test.ts.
	it("re-points a stale persisted vault id at a vault the account owns", async () => {
		setActiveVaultId("vault-deleted-elsewhere");
		get.mockResolvedValueOnce({
			onboarding: { enabled: false },
			capabilities: { tier: "free", limits: {} },
			vaults: { vaults: [{ id: "42", slug: "work", name: "Work", is_default: true }] },
		});

		const boot = renderHook(() => useAppBootstrap(), { wrapper });
		await waitFor(() => expect(boot.result.current.isSuccess).toBe(true));

		expect(getActiveVaultId()).toBe("42");
	});

	// Deleting the LAST vault has to re-run the onboarding gate: the backend
	// answers `next_step: :vault` for an account owning none, but that verdict is
	// only read at bootstrap. Without the ["bootstrap"] invalidation the user sits
	// in an empty shell with no route out.
	it("re-runs the onboarding gate after a vault delete, not just the vault list", async () => {
		const spy = vi.spyOn(qc, "invalidateQueries");
		del.mockResolvedValueOnce({ deleted: true });

		const { result } = renderHook(() => useDeleteVault(), { wrapper });
		await act(async () => {
			await result.current.mutateAsync("42");
		});

		expect(spy).toHaveBeenCalledWith({ queryKey: ["vaults"] });
		expect(spy).toHaveBeenCalledWith({ queryKey: ["bootstrap"] });
	});

	// Deleting/purging a vault only invalidates ["vaults"], so the refetch is the
	// only thing standing between "user deleted the vault they were in" and a
	// store that keeps 404ing every request until a full page reload.
	it("re-points a stale vault id on the /vaults refetch too", async () => {
		setActiveVaultId("vault-deleted-in-session");
		get.mockResolvedValueOnce({ vaults: [{ id: "42", slug: "work", name: "Work" }] });

		const vaults = renderHook(() => useVaults(), { wrapper });
		await waitFor(() => expect(vaults.result.current.isSuccess).toBe(true));

		expect(getActiveVaultId()).toBe("42");
	});
});

describe("useMe outside a QueryClientProvider", () => {
	// ClerkAuthProvider renders ABOVE QueryClientProvider in main.tsx, so the
	// context lookup inside useQuery finds nothing and throws "No QueryClient
	// set" — synchronously, before `enabled` is read, which is why gating the
	// query does not avoid it. Passing the client explicitly is the only fix.
	// Regression: this took down every signed-in page behind the error boundary.
	it("throws without an explicit client", () => {
		expect(() => renderHook(() => useMe({ enabled: false }))).toThrow(/No QueryClient set/);
	});

	it("does not throw when the client is passed explicitly", () => {
		const client = new QueryClient();
		expect(() => renderHook(() => useMe({ enabled: false, client }))).not.toThrow();
	});
});

// A bulk move/delete is one crdt op per note, and the sync events for the
// first ones trigger a tree refetch while the rest are still in flight. That
// response is half-applied. Every tree fetch therefore re-applies the still-
// pending writes on top of what the server sent, so the optimistic state
// survives any refetch and nothing has to hold sync back.
describe("tree fetches rebase pending bulk writes", () => {
	const note = (id: string, path: string) => ({ id, path, created_at: "c", updated_at: "u" });
	const tree = (...notes: ReturnType<typeof note>[]): VaultTree => ({
		folders: [],
		notes,
		attachments: [],
	});
	const paths = () =>
		(qc.getQueryData<VaultTree>(["vault-tree", "42"])?.notes ?? [])
			.map((n) => `${n.id}:${n.path}`)
			.sort();
	const refetchTree = () => qc.fetchQuery({ ...vaultTreeQueryOptions("42"), staleTime: 0 });

	it("keeps a pending move when a half-applied tree lands", async () => {
		qc.setQueryData(["vault-tree", "42"], tree(note("1", "a/x.md"), note("2", "b/y.md")));
		const releases: Array<(v: string) => void> = [];
		crdtCreateNote.mockImplementation(() => new Promise((r) => releases.push(r)));
		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({
				ids: ["1", "2"],
				target_folder: "dst",
				paths: { "1": "a/x.md", "2": "b/y.md" },
			});
		});
		await waitFor(() => expect(releases).toHaveLength(2));

		// The server has committed note 1's move but not note 2's yet.
		get.mockResolvedValueOnce(tree(note("1", "dst/x.md"), note("2", "b/y.md")));
		await act(() => refetchTree());
		expect(paths()).toEqual(["1:dst/x.md", "2:dst/y.md"]);

		get.mockResolvedValue(tree(note("1", "dst/x.md"), note("2", "dst/y.md")));
		await act(async () => {
			for (const r of releases) {
				r("");
			}
		});
		await waitFor(() => expect(result.current.isSuccess).toBe(true));
		expect(paths()).toEqual(["1:dst/x.md", "2:dst/y.md"]);
	});

	it("keeps a pending delete when a half-applied tree lands", async () => {
		qc.setQueryData(
			["vault-tree", "42"],
			tree(note("1", "x.md"), note("2", "y.md"), note("3", "z.md")),
		);
		crdtDeleteNote.mockImplementation(() => new Promise(() => {}));
		const { result } = renderHook(() => useBatchDeleteNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1", "2"] });
		});
		await waitFor(() => expect(crdtDeleteNote).toHaveBeenCalledTimes(2));

		get.mockResolvedValueOnce(tree(note("2", "y.md"), note("3", "z.md")));
		await act(() => refetchTree());
		expect(paths()).toEqual(["3:z.md"]);
	});

	// The settle refetch runs after the failure; re-applying the failed move
	// there would show notes somewhere the server never put them.
	it("does not re-apply a move that failed", async () => {
		qc.setQueryData(["vault-tree", "42"], tree(note("1", "a/x.md")));
		crdtCreateNote.mockImplementation(() => Promise.reject(new Error("nope")));
		get.mockResolvedValue(tree(note("1", "a/x.md")));
		const { result } = renderHook(() => useBatchMoveNotes(), { wrapper });
		act(() => {
			result.current.mutate({ ids: ["1"], target_folder: "dst", paths: { "1": "a/x.md" } });
		});
		await waitFor(() => expect(result.current.isError).toBe(true));
		await act(() => refetchTree());
		expect(paths()).toEqual(["1:a/x.md"]);
	});
});

describe("useUpdateConnectionAccess", () => {
	const row = (over: Partial<Connection>) =>
		({ kind: "mcp", client_id: "c", family_id: "f1", key_id: null, ...over }) as Connection;

	it("PATCHes the grant by family and swaps only that row into the list", async () => {
		const other = row({ family_id: "f2" });
		const key = row({ kind: "pat", client_id: null, family_id: null, key_id: "k1" });
		qc.setQueryData(["connections"], [row({}), other, key]);
		const updated = row({ new_vaults: "read" });
		vi.mocked(api.patch).mockResolvedValueOnce(updated);
		const { result } = renderHook(() => useUpdateConnectionAccess(), { wrapper });
		await act(() =>
			result.current.mutateAsync({ connection: row({}), body: { default_access: "read" } }),
		);
		expect(api.patch).toHaveBeenCalledWith("/connections/oauth/c?family_id=f1", {
			default_access: "read",
		});
		expect(qc.getQueryData(["connections"])).toEqual([updated, other, key]);
	});

	// A failure after the server applied the change (a 404 rendering the row)
	// must not leave the list showing the old access.
	it("refetches the list when the save fails", async () => {
		qc.setQueryData(["connections"], [row({})]);
		const invalidate = vi.spyOn(qc, "invalidateQueries");
		vi.mocked(api.patch).mockRejectedValueOnce(new Error("404"));
		const { result } = renderHook(() => useUpdateConnectionAccess(), { wrapper });
		await act(() =>
			result.current
				.mutateAsync({ connection: row({}), body: { default_access: "read" } })
				.catch(() => {}),
		);
		expect(invalidate).toHaveBeenCalledWith({ queryKey: ["connections"] });
	});

	it("PATCHes a key by id", async () => {
		const key = row({ kind: "pat", client_id: null, family_id: null, key_id: "k1" });
		vi.mocked(api.patch).mockResolvedValueOnce(key);
		const { result } = renderHook(() => useUpdateConnectionAccess(), { wrapper });
		await act(() =>
			result.current.mutateAsync({ connection: key, body: { default_access: "none" } }),
		);
		expect(api.patch).toHaveBeenCalledWith("/connections/pat/k1", { default_access: "none" });
	});
});

describe("useFolderNotes", () => {
	it("follows next_cursor so a folder over one page shows every note", async () => {
		const n = (id: string) => ({ id, path: `Big/${id}.md`, title: id, tags: [] });
		get
			.mockResolvedValueOnce({ notes: [n("a"), n("b")], next_cursor: "c1" })
			.mockResolvedValueOnce({ notes: [n("c")], next_cursor: null });

		const { result } = renderHook(() => useFolderNotes("Big"), { wrapper });

		await waitFor(() => expect(result.current.isSuccess).toBe(true));
		expect(result.current.data?.map((x) => x.id)).toEqual(["a", "b", "c"]);
		expect(get).toHaveBeenNthCalledWith(1, "/folders/list?folder=Big", expect.anything());
		expect(get).toHaveBeenNthCalledWith(2, "/folders/list?folder=Big&cursor=c1", expect.anything());
	});

	it("restores title order across pages (pages arrive id-ordered)", async () => {
		const n = (id: string, title: string) => ({ id, path: `Big/${id}.md`, title, tags: [] });
		get
			.mockResolvedValueOnce({ notes: [n("1", "pear"), n("2", "apple")], next_cursor: "c1" })
			.mockResolvedValueOnce({ notes: [n("3", "banana")], next_cursor: null });

		const data = await fetchAllFolderNotes("Big");
		expect(data.notes.map((x) => x.title)).toEqual(["apple", "banana", "pear"]);
	});

	it("stops with an error when the server repeats a cursor", async () => {
		get.mockResolvedValue({ notes: [], next_cursor: "same" });
		await expect(fetchAllFolderNotes("Big")).rejects.toThrow(/repeated a cursor/);
		expect(get.mock.calls.length).toBeLessThan(5);
	});

	it("stops after the page cap even if every cursor is new", async () => {
		let i = 0;
		get.mockImplementation(async () => ({ notes: [], next_cursor: `c${i++}` }));
		await expect(fetchAllFolderNotes("Big")).rejects.toThrow(/exceeded/);
		expect(get.mock.calls.length).toBe(100);
	});

	it("passes the abort signal to every page request", async () => {
		const ctl = new AbortController();
		get
			.mockResolvedValueOnce({ notes: [], next_cursor: "c1" })
			.mockResolvedValueOnce({ notes: [], next_cursor: null });

		await fetchAllFolderNotes("Big", ctl.signal);
		for (const call of get.mock.calls) {
			expect(call[1]).toEqual({ signal: ctl.signal });
		}
	});
});

describe("useCreateFolder refusals", () => {
	it.each([["tool_folder", /isn't allowed/]])("a 422 %s says why", async (code, said) => {
		vi.mocked(toast.error).mockClear();
		const post = vi
			.spyOn(api, "post")
			.mockRejectedValue(new ApiError(422, "refused", undefined, code));
		const qc = new QueryClient();
		const wrapper = ({ children }: { children: React.ReactNode }) => (
			<QueryClientProvider client={qc}>{children}</QueryClientProvider>
		);
		const { result } = renderHook(() => useCreateFolder(), { wrapper });
		result.current.mutate({ parent: "" });
		await waitFor(() => expect(toast.error).toHaveBeenCalledWith(expect.stringMatching(said)));
		post.mockRestore();
	});

	// #2332: over the plan's folder limit, the shared upgrade dialog says so.
	it("a 422 folder_limit opens the upgrade dialog", async () => {
		vi.mocked(toast.error).mockClear();
		const upgrade = vi.fn();
		setUpgradeHandler(upgrade);
		const post = vi
			.spyOn(api, "post")
			.mockRejectedValue(new ApiError(422, "refused", undefined, "folder_limit"));
		const { result } = renderHook(() => useCreateFolder(), { wrapper });
		result.current.mutate({ parent: "" });
		await waitFor(() => expect(upgrade).toHaveBeenCalledWith("folders_cap_exceeded"));
		expect(toast.error).not.toHaveBeenCalled();
		post.mockRestore();
		setUpgradeHandler(null);
	});
});

it("builds the lists of a vault once for all hooks in use", () => {
	const client = new QueryClient();
	client.setQueryDefaults(["vault-tree"], { staleTime: Number.POSITIVE_INFINITY });
	client.setQueryData(["vault-tree", getActiveVaultId()], {
		folders: [{ id: "f", name: "F", count: 1, parent_id: null }],
		notes: [{ id: "n", path: "F/n.md", created_at: "s", updated_at: "s" }],
		attachments: [],
	});
	const { result } = renderHook(
		() => [useFolders().data, useFolders().data, useVaultNotes().data, useVaultNotes().data],
		{
			wrapper: ({ children }: { children: React.ReactNode }) => (
				<QueryClientProvider client={client}>{children}</QueryClientProvider>
			),
		},
	);
	const [folders, sameFolders, notes, sameNotes] = result.current;
	expect(folders).toHaveLength(1);
	expect(folders).toBe(sameFolders);
	expect(notes).toHaveLength(1);
	expect(notes).toBe(sameNotes);
});
