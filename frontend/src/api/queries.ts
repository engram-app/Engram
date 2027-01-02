import {
	keepPreviousData,
	type MutationFunction,
	type QueryClient,
	type QueryFunctionContext,
	skipToken,
	type UseMutationOptions,
	useMutation,
	useQuery,
	useQueryClient,
} from "@tanstack/react-query";
import { useCallback, useMemo } from "react";
import { useNavigate } from "react-router";
import type { Tier } from "@/billing/tiers";
import type { AccessLevel } from "@/components/access-level-select";
import { useT } from "@/i18n/locale-provider";
import type { Translate } from "@/i18n/translate";
import { collideBump } from "@/lib/collide-bump";
import { noteName } from "@/lib/note-name";
import { notify } from "@/lib/notify";
import { encodePathSegments } from "@/lib/path";
import { randomUuid } from "@/lib/random-uuid";
import type { PaddleClientConfig } from "../billing/paddle-checkout";
import { heldOps } from "../crdt/held-ops";
import { LIMIT_REASONS, STALE_OP, UNSURE_OP } from "../crdt/op-dispatch";
import { OP_SAVED } from "../crdt/op-queue-controller";
import { isUnsentNote } from "../crdt/op-queue-persist";
import { uuid7 } from "../crdt/uuid7";
import { noteHref } from "../routes";
import type { PlanLimits } from "../viewer/attachment-upload/upload-limits";
import {
	isSyntheticFolderId,
	synthesizeFolders,
	syntheticFolderId,
	syntheticFolderPath,
} from "../viewer/tree/synthesize-folders";
import type { NoteLinkEdge } from "../viewer/wiki-link";
import { reconcileActiveVault, useActiveVaultId } from "./active-vault";
import { type UploadResult, uploadAttachment } from "./attachment-transfer";
import { crdtCreateNote, crdtCreateNoteWithContent, crdtDeleteNote } from "./channel";
import { ApiError, api, isNotFound, showUpgrade, UnsentNoteError } from "./client";
import { CrdtOpError, isNameTaken, isPermanentJoinRefusal, toastJoinRefused } from "./crdt-ops";
import { withVault } from "./request-vault";
import { captureVaultListFeatures, pagedTreeEnabled } from "./server-features";
import { openWhileLoading, readTreeCopy, type TreeProgress } from "./tree-store/read";
import {
	type AttachmentEvent,
	applyAttachmentEvents,
	applyFolderMarkers,
	applyHeldOps,
	applyNoteEvents,
	baseOf,
	type FolderMarkerEvent,
	// Path → parent folder, the same rule the backend uses when computing
	// `folder` on a NoteSummary. One definition, shared with the tree patches
	// so a path can't mean two things on the two sides of a mutation.
	dirOf as folderOf,
	isUnder,
	joinPath,
	moveAttachments,
	moveFolders,
	moveNotes,
	movesAcrossFolders,
	type NoteEvent,
	removeAttachments,
	removeFolders,
	removeNotes,
	renameFolders,
	renameNotes,
	takenNames,
	upsertNote,
} from "./vault-tree-patch";

/** `select` runs once for every hook in use: the ones that build a new list from
 *  a big vault share it. A tree is never edited in place, so it can be the key. */
function oncePerTree<T>(build: (tree: VaultTree) => T): (tree: VaultTree) => T {
	const built = new WeakMap<VaultTree, { value: T }>();
	return (tree) => {
		const known = built.get(tree) ?? { value: build(tree) };
		built.set(tree, known);
		return known.value;
	};
}

// Hoisted so React Query treats the select identity as stable; otherwise an
// inline arrow re-runs every render and returns a fresh array, breaking
// memoized consumers (e.g. useEngramTree's rebuild useEffect).
// Drop only the root row; give derived folders a stable synthetic id keyed on
// their path so the `Folder.id: string` contract holds and they aren't erased
// from the tree. synthesizeFolders then links parents/ancestors.
/**
 * The COMPLETE folder list, ancestors and all.
 *
 * `synthesizeFolders` runs here rather than in the sidebar because the wire
 * list is incomplete in two ways — it omits folders that hold only
 * sub-folders, and folders that exist only because an attachment is in them —
 * and it returns every derived folder unparented. The sidebar was the only
 * consumer that knew to repair that; the search filter, the note-page folder
 * picker and the attachment upload dialog all read the raw list and quietly
 * lost those folders. One select, one answer to "what folders are there".
 */
const selectFolders = oncePerTree((tree): Folder[] =>
	synthesizeFolders(
		tree.folders
			.filter((f) => f.name !== "")
			.map((f) => ({ ...f, id: f.id ?? syntheticFolderId(f.name) })),
		tree.attachments,
	),
);

const selectNotes = (data: { notes: NoteSummary[] }) => data.notes;

const selectAttachments = (tree: VaultTree): AttachmentSummary[] => tree.attachments;

// Every note in the vault, in the shape list consumers render. The sidebar
// tree takes this whole array and filters per folder itself, which is cheaper
// than a query per folder and cannot go stale relative to its siblings.
const selectAllNotes = oncePerTree((tree): NoteSummary[] => tree.notes.map(treeNoteToSummary));

// `ManifestNote` is `{ id, path }`; the tree rows carry those plus timestamps,
// which callers ignore.
// Attachments ride along for `[[` autocomplete, which links files as well as notes.
const selectManifest = (tree: VaultTree) => ({ notes: tree.notes, attachments: tree.attachments });

// Single source for the by-id note fetch used by useNote's queryFn.
function fetchNoteById(id: string): Promise<Note> {
	return api.get<Note>(`/notes/by-id/${id}`);
}

/**
 * Every optimistic mutation rolls back the same way now: put the one
 * `['vault-tree', vaultId]` snapshot back. A context only carries more than
 * that where a genuinely separate cache is involved — the note BODY
 * (`['note', vaultId, id]`), which holds content the tree does not.
 */
interface TreeContext {
	tree: VaultTree | undefined;
	// What the optimistic patch wrote. `onError` restores only if this is still
	// what's in the cache — see `restoreTree`.
	patched: VaultTree | undefined;
}

interface CreateNoteContext extends TreeContext {
	id: string;
}

/** True (and toasts) when `err` is a permanent join refusal. */
function joinRefused(err: unknown, t: Translate): boolean {
	if (err instanceof CrdtOpError && isPermanentJoinRefusal(err)) {
		toastJoinRefused(t);
		return true;
	}
	return false;
}

// Nothing to report or undo here: a newer op for the same note took over (a
// delete or rename of a note not created yet), the op is saved for the next
// connection, or an op that waited found the note changed, which
// `api/channel` already told the user.
const NOT_FAILED = new Set(["superseded", OP_SAVED, STALE_OP, UNSURE_OP]);

function settledElsewhere(err: unknown): boolean {
	return err instanceof CrdtOpError && NOT_FAILED.has(err.reason);
}

/** The op is queued and goes out later, so the list must keep showing it. */
function isSavedForLater(err: unknown): boolean {
	return err instanceof CrdtOpError && err.reason === OP_SAVED;
}

/** All of a batch, or its failure. That one op is only saved for later says
 *  nothing about the others, so then a real failure among them counts. */
async function allOfBatch(ops: readonly Promise<unknown>[]): Promise<void> {
	try {
		await Promise.all(ops);
	} catch (err) {
		if (!isSavedForLater(err)) {
			throw err;
		}
		const answers = await Promise.allSettled(ops);
		const failed = answers.find((a) => a.status === "rejected" && !settledElsewhere(a.reason));
		throw failed?.status === "rejected" ? failed.reason : err;
	}
}

/** The rows a delete takes off the tree, kept by `onMutate` for its
 *  `mutationFn`, which runs after. Keyed by the mutation's variables object. */
const deletedRows = new WeakMap<object, ReadonlyMap<string, VaultTreeNote>>();

function rememberRows(vars: object, tree: VaultTree | undefined, ids: readonly string[]): void {
	const wanted = new Set(ids);
	const rows = (tree?.notes ?? []).filter((n) => wanted.has(n.id));
	deletedRows.set(vars, new Map(rows.map((n) => [n.id, n])));
}

// 409/404/etc → human-grade toast copy. Centralised so all four
// mutations (and the standalone drop handler) speak the same dialect.
// Shared by note rename (CRDT → CrdtOpError) and folder/attachment rename
// (REST → ApiError). A note's target-occupied conflict surfaces as
// crdt_create's `id_conflict` (`create_failed` on older servers); the REST
// paths use HTTP 409/404.
// "file" is a note (the tree's word for it); "attachment" is any other file.
function renameErrorToast(
	err: unknown,
	kind: "file" | "folder" | "attachment",
	t: Translate,
	moved = false,
) {
	if (joinRefused(err, t)) {
		return;
	}
	// A folder move the server cannot make right now (503, release Q2): it
	// clears on its own, so it must not read as "already exists".
	if (err instanceof ApiError && err.status === 503 && err.message === "folder_unavailable") {
		notify.error(t("This folder can't be moved right now. Try again shortly."));
		return;
	}
	const conflict = (err instanceof ApiError && err.status === 409) || isNameTaken(err);
	const gone = err instanceof ApiError && err.status === 404;
	if (conflict && moved) {
		// The clash can be anything inside the folder, not the folder's name.
		notify.error(t("Can't move this folder. A name is already taken at the destination."));
	} else if (conflict) {
		notify.error(
			{
				file: t("A note with that name already exists."),
				folder: t("A folder with that name already exists."),
				attachment: t("A file with that name already exists."),
			}[kind],
		);
	} else if (gone) {
		notify.error(
			{
				file: t("Note no longer exists."),
				folder: t("Folder no longer exists."),
				attachment: t("File no longer exists."),
			}[kind],
		);
	} else {
		notify.error(t("Rename failed."));
	}
}

function deleteErrorToast(err: ApiError, kind: "file" | "folder", t: Translate) {
	if (joinRefused(err, t)) {
		return;
	}
	if (err.status === 404) {
		notify.error(kind === "file" ? t("Note no longer exists.") : t("Folder no longer exists."));
	} else {
		notify.error(t("Delete failed."));
	}
}

// The note id is stable across a rename, so only the BODY cache needs its own
// snapshot: rollback has to restore `path`/`folder` under the same key.
interface NoteBodyContext extends TreeContext {
	noteId: string;
	prevNote: Note | undefined;
}

interface DuplicateNoteContext extends TreeContext {
	placeholderId: string;
}

function idempotencyHeaders(): { headers: Record<string, string> } {
	return { headers: { "X-Idempotency-Key": randomUuid() } };
}

// Folder ids as the TREE holds them (a real marker id, else `syn:<path>`),
// resolved to the paths every tree patch works in. Ids the tree doesn't know
// are dropped: there is nothing to patch for them, and the settle refetch
// reconciles whatever the server did.
function folderPathsForIds(tree: VaultTree | undefined, ids: readonly string[]): string[] {
	if (!tree) {
		return [];
	}
	return ids
		.map((id) => folderPathForId(tree, id))
		.filter((path): path is string => path !== null && path !== "");
}

// Bumped by `invalidateVaultTree` — the single chokepoint every tree
// invalidation goes through, from `api/channel.ts` and from every mutation.
// `fetchVaultTreeFresh` reads it to tell whether a change landed while its
// request was in flight. Module-global rather than per-vault: a vault switch
// costs at most one extra refetch, which is not worth a Map to avoid.
let treeInvalidationGen = 0;

// Cap on consecutive "the tree I just fetched is already out of date" retries.
// ponytail: 3 is a backstop against a pathological event storm, not a tuning
// knob — the loop's own exit condition is what normally ends it. Past the cap
// we keep the newest snapshot we have; the NEXT invalidation then lands on a
// query that HAS data, which query-core restarts properly (Query.fetch takes
// the `cancel({silent:true})` branch when `cancelRefetch` is set, which
// `refetchQueries` defaults to true). So exceeding the cap degrades to the
// already-correct steady-state path, never to a hang.
const MAX_STALE_TREE_REFETCHES = 3;

const treeSoFarKey = (vaultId: string | null | undefined) =>
	["vault-tree-so-far", vaultId] as const;

/** True while the tree shown is the copy of last time and its read has not
 *  finished. Beside the tree, not in it: an optimistic patch of an old copy
 *  leaves it an old copy. */
const treeIsOldKey = (vaultId: string | null | undefined) =>
	["vault-tree-is-old", vaultId] as const;

function readWholeTree(vaultId: string | null, signal: AbortSignal): Promise<VaultTree> {
	return withVault(vaultId, () => api.get<VaultTree>("/vault/tree", { signal }));
}

/**
 * Fetch the vault tree, re-fetching if an invalidation landed mid-flight.
 *
 * This closes the one window the derived-query redesign left open. On the
 * FIRST-EVER fetch `state.data === undefined`, so `Query.fetch` takes the
 * `return this.#retryer.promise` branch and COALESCES the invalidation onto
 * the in-flight request instead of restarting it — and the `success` dispatch
 * then sets `isInvalidated: false`. The result: a snapshot that predates the
 * event lands marked fresh, and nothing ever asks again. Verified against
 * @tanstack/query-core 5.101.4 `src/query.ts`.
 *
 * `change_seq` would be the natural detector, but no sync-channel event
 * carries a seq to compare it against (see the `VaultTree` note), so we detect
 * the invalidation itself rather than the staleness it implies.
 *
 * Convergence: `seen` is re-captured immediately BEFORE each retry request is
 * issued, so the loop exits as soon as one request completes with no
 * invalidation having arrived during it. The condition is equality against a
 * monotonically increasing counter — never a comparison of payload contents —
 * so it cannot oscillate between two states; each iteration strictly consumes
 * the generation value that triggered it.
 */
async function fetchVaultTreeFresh({
	client,
	queryKey,
	signal,
}: QueryFunctionContext): Promise<VaultTree> {
	// The signal makes a cancelled fetch (a mutation's snapshot, a restart on
	// invalidation) abort its request instead of running a whole-vault
	// server-side decrypt for nobody. An abort rejects, which also ends the
	// retry loop below rather than chaining a re-fetch nobody will read.
	const [, key] = queryKey;
	const vaultId = typeof key === "string" || key === null ? key : undefined;
	// Sync events that arrive while a request is out are buffered here by
	// `applyVaultTreeEvents` and replayed onto its response. Each request gets a
	// fresh buffer: events seen before it was issued are already in its answer.
	let buffer = openTreeEventBuffer(vaultId);
	let landed = false;
	let seen = treeInvalidationGen;
	const partKey = treeSoFarKey(vaultId);
	const oldKey = treeIsOldKey(vaultId);
	const wanted = () => !signal.aborted && client.getQueryData(queryKey) === undefined;
	const progress: TreeProgress = {
		wanted,
		// `updatedAt: 0`: shown at once, still due for the read under way.
		whole: (tree) => {
			if (wanted()) {
				// Kept as long as the page: dropped early, the copy would pass as read.
				client.setQueryDefaults(oldKey, { gcTime: Number.POSITIVE_INFINITY });
				client.setQueryData(oldKey, true);
				client.setQueryData(queryKey, rebasePendingTreeWrites(client, vaultId, tree), {
					updatedAt: 0,
				});
			}
		},
		part: (tree) => {
			if (!signal.aborted) {
				client.setQueryData(partKey, tree);
			}
		},
	};
	try {
		const read = () =>
			vaultId && pagedTreeEnabled()
				? readTreeCopy(vaultId, signal, progress).catch((error: unknown) => {
						// A server without the paged reads (one rolled back).
						if (isNotFound(error)) {
							return readWholeTree(vaultId, signal);
						}
						throw error;
					})
				: readWholeTree(vaultId ?? null, signal);
		let tree = await read();
		let patched = replayTreeEvents(tree, buffer);
		for (
			let i = 0;
			(treeInvalidationGen !== seen || patched === null) && i < MAX_STALE_TREE_REFETCHES;
			i++
		) {
			seen = treeInvalidationGen;
			buffer = openTreeEventBuffer(vaultId);
			tree = await read();
			patched = replayTreeEvents(tree, buffer);
		}
		if (patched === null || treeInvalidationGen !== seen) {
			// Out of retries with an event that still needs the server (see
			// `replayTreeEvents`) or an invalidation that landed during the last
			// read. Owe one refetch rather than drop it. A timer, not a
			// direct call: invalidating before this fetch settles would be
			// coalesced into it and cleared by its success.
			setTimeout(() => invalidateVaultTree(client, vaultId), 0);
		}
		// Cancelled while it waited for the browser copy: its rows reach nobody.
		landed = !signal.aborted;
		return rebasePendingTreeWrites(client, vaultId, patched ?? tree);
	} finally {
		if (landed) {
			// Observers hear of this in the same batch as of the tree returned above.
			client.removeQueries({ queryKey: partKey, exact: true });
			client.setQueryData(oldKey, false);
		}
		if (treeEventBuffers.get(vaultId) === buffer) {
			treeEventBuffers.delete(vaultId);
			// A cancel drops events nothing else holds: it reverts to data that may
			// be marked fresh. Owe a refetch, on a timer for the same reason as
			// above. A failure needs none: the query is in `error`, so the next
			// event re-fetches (`applyVaultTreeEvents`), with no loop and no backoff
			// to bypass while the server keeps failing.
			// The same for an invalidation that left its re-read to this fetch.
			const owed = treeInvalidationGen !== seen || !isEmptyBuffer(buffer);
			if (signal.aborted && !landed && owed) {
				setTimeout(() => invalidateVaultTree(client, vaultId), 0);
			}
		}
	}
}

interface TreeEventBuffer {
	events: NoteEvent[];
	attachmentEvents: AttachmentEvent[];
	markers: FolderMarkerEvent[];
}

// The buffer of the tree request currently in flight, per vault. Keyed by
// vault so a vault switch never replays one vault's events onto another's tree.
const treeEventBuffers = new Map<unknown, TreeEventBuffer>();

function openTreeEventBuffer(vaultId: unknown): TreeEventBuffer {
	const buffer: TreeEventBuffer = { events: [], attachmentEvents: [], markers: [] };
	treeEventBuffers.set(vaultId, buffer);
	return buffer;
}

/**
 * Replay events that arrived during a request onto its response, or null when
 * one needs a request issued after it (the same rules as `applyVaultTreeEvents`).
 *
 * No seq says which events the response already reflects (see the `VaultTree`
 * note), so ALL of them are replayed, in arrival order within each kind (notes,
 * attachments, markers are separate rows). That is safe because
 * every patch is last-writer-wins per note or attachment: an event the snapshot
 * already contains re-applies the same value, and any later change to that row
 * has its own later event, here or still to come over the socket.
 */
function isEmptyBuffer(buffer: TreeEventBuffer): boolean {
	return (
		buffer.events.length === 0 &&
		buffer.attachmentEvents.length === 0 &&
		buffer.markers.length === 0
	);
}

function replayTreeEvents(tree: VaultTree, buffer: TreeEventBuffer): VaultTree | null {
	if (isEmptyBuffer(buffer)) {
		return tree;
	}
	return applySyncEvents(tree, buffer.events, buffer.attachmentEvents, buffer.markers);
}

// Every event kind the tree can absorb without the server, in one pass, or null
// when one of them needs a fresh fetch. Shared by the live patch and the replay
// onto an in-flight response, so the two can never disagree on what needs one.
function applySyncEvents(
	tree: VaultTree,
	events: readonly NoteEvent[],
	attachmentEvents: readonly AttachmentEvent[],
	markers: readonly FolderMarkerEvent[],
): VaultTree | null {
	// A move between folders can hide a folder rename, which the events do not
	// describe (see `movesAcrossFolders`). Only the server knows the markers.
	if (movesAcrossFolders(tree, events)) {
		return null;
	}
	// Null: an attachment row the events can't build (a new path, no id).
	const next = applyAttachmentEvents(applyNoteEvents(tree, events), attachmentEvents);
	return next && applyFolderMarkers(next, markers);
}

/**
 * Mutation key for the bulk note writes whose optimistic patch must survive a
 * refetch. Each is one crdt op per note, and the sync events for the first ones
 * trigger a tree refetch while the rest are still in flight, so the server's
 * answer is half-applied. Landing it as-is snapped the unfinished notes back
 * to where they came from until the batch settled.
 */
const TREE_WRITE_KEY = "vault-tree-write";

/** The write's optimistic patch, re-applied to every tree fetched while it is
 *  pending. Must be idempotent: the server may already have applied part or
 *  all of it. */
/** A write to the active vault. One made offline runs later, so it must keep the
 *  vault it was made in: the key makes React Query leave a pending write its own
 *  options when the vault changes, and `withVault` addresses its requests. */
function useVaultMutation<TData, TError = Error, TVariables = void, TContext = unknown>({
	mutationFn,
	...options
}: UseMutationOptions<TData, TError, TVariables, TContext> & {
	mutationFn: MutationFunction<TData, TVariables>;
}) {
	const vaultId = useActiveVaultId();
	return useMutation<TData, TError, TVariables, TContext>({
		mutationKey: ["vault-write", vaultId],
		...options,
		mutationFn: (vars, context) => withVault(vaultId, () => mutationFn(vars, context)),
	});
}

interface TreeWriteMeta extends Record<string, unknown> {
	// Method syntax on purpose: its parameters are bivariant, so each hook can
	// type `vars` as its own variables and still satisfy this.
	rebase(tree: VaultTree, vars: unknown): VaultTree;
}

/**
 * Server tree + the writes still in flight = what the user should see. Read
 * AFTER the fetch resolves, so a write that failed while the request was out
 * (its settle refetch is this very fetch) is no longer pending and is not
 * re-applied.
 */
function rebasePendingTreeWrites(
	client: QueryClient,
	vaultId: unknown,
	tree: VaultTree,
): VaultTree {
	const pending = client
		.getMutationCache()
		.findAll({ mutationKey: [TREE_WRITE_KEY, vaultId], status: "pending" });
	return pending.reduce(
		(t, m) => {
			const rebase = m.options.meta?.rebase;
			return typeof rebase === "function" ? rebase(t, m.state.variables) : t;
		},
		applyHeldOps(tree, heldOps(vaultId)),
	);
}

/**
 * A Note-shaped stand-in built from the vault tree, for a note we have not
 * fetched yet.
 *
 * The tree carries id/path/timestamps for every note in the vault, which is
 * everything NotePage's chrome renders. `content` is deliberately `""` and
 * `version` 0 (via `treeNoteToSummary`) — this value must never be written
 * back anywhere. It is safe today because nothing mutating reads them: the
 * duplicate mutation re-fetches its source over REST, and CRDT genesis seeds
 * from the Y.Doc's own text, never from this. Keep it that way.
 */
function noteFromVaultTree(
	qc: QueryClient,
	vaultId: string | null | undefined,
	id: string | null,
): Note | undefined {
	if (!id) {
		return;
	}
	const tree = qc.getQueryData<VaultTree>(["vault-tree", vaultId]);
	const row = tree?.notes.find((n) => n.id === id);
	return row ? { ...treeNoteToSummary(row), content: "" } : undefined;
}

// A `/vault/tree` note row in the `NoteSummary` shape every note-list cache
// carries. `title`/`tags`/`version` are not on the wire — see the controller
// moduledoc: the tree derives everything it renders from `path`.
function treeNoteToSummary(n: VaultTreeNote): NoteSummary {
	return {
		id: n.id,
		pending: n.pending,
		path: n.path,
		title: noteName(n.path),
		folder: folderOf(n.path),
		tags: [],
		version: 0,
		// Type divergence, not a bug (nothing reads NoteSummary.mtime today):
		// this is an ISO string, but a row fetched from /api/notes carries mtime
		// as an epoch float (note.ex's `mtime` field is `:float`). Don't do
		// arithmetic on this without normalizing first.
		mtime: n.updated_at,
		created_at: n.created_at,
		updated_at: n.updated_at,
	};
}

// Inverse of the id-keying every note-list cache uses: the vault root keys
// under the ROOT_FOLDER_ID sentinel (it has no marker row), a folder the
// backend returned with `id: null` — or one that only exists because a note
// sits in it — keys under `syn:<path>` exactly as synthesize-folders.ts
// derives, and everything else under its marker id. Null when the tree holds
// no such folder; the tree is the whole inventory, so that folder has no notes.
function folderPathForId(tree: VaultTree, folderId: string): string | null {
	if (folderId === ROOT_FOLDER_ID) {
		return "";
	}
	if (isSyntheticFolderId(folderId)) {
		return syntheticFolderPath(folderId);
	}
	return tree.folders.find((f) => f.id === folderId)?.name ?? null;
}

/**
 * Snapshot the one cache entry, having stopped anything in flight from
 * clobbering the patch that follows. The whole optimistic protocol is now
 * snapshot → patch → restore-on-error against a single key, which is why
 * every mutation's `onMutate` below is a handful of lines rather than the
 * per-cache bookkeeping this replaced.
 */
async function snapshotTree(
	qc: QueryClient,
	vaultId: string | null | undefined,
): Promise<VaultTree | undefined> {
	// This stops an in-flight tree fetch from LANDING on top of the patch below,
	// and aborts its request (`fetchVaultTreeFresh` passes the signal through).
	await qc.cancelQueries({ queryKey: ["vault-tree", vaultId] });
	return qc.getQueryData<VaultTree>(["vault-tree", vaultId]);
}

// Returns what it wrote, so `restoreTree` can tell "still mine" from
// "something else has landed since".
function patchTree(
	qc: QueryClient,
	vaultId: string | null | undefined,
	fn: (tree: VaultTree) => VaultTree,
): VaultTree | undefined {
	return qc.setQueryData<VaultTree>(["vault-tree", vaultId], (tree) => (tree ? fn(tree) : tree));
}

/**
 * Put a snapshot back, but ONLY if the tree is still exactly what this
 * mutation left there.
 *
 * The identity check is the price of collapsing four caches into one. Before,
 * two mutations touching different folders snapshotted different entries, so
 * rolling back one could not undo the other. Now they share an object, and an
 * unconditional restore would revert whatever landed in between — a second
 * mutation's optimistic patch, or a refetch carrying newer server state.
 *
 * Skipping the restore is the safe branch, not a silent failure: every caller
 * stales the tree in `onSettled`, so the refetch reconciles. Rolling back to a
 * computed inverse instead would be worse; an inverse is wrong exactly when
 * two mutations overlap, which is the case this guard exists for.
 *
 * `undefined` means the tree wasn't cached when the mutation started, so there
 * is nothing to put back.
 */
function restoreTree(
	qc: QueryClient,
	vaultId: string | null | undefined,
	snapshot: VaultTree | undefined,
	patched: VaultTree | undefined,
	err?: unknown,
): void {
	// `patched === undefined` means this mutation never wrote (the tree wasn't
	// cached, or an early return skipped the patch), so there is nothing of ours
	// to undo. Treating that as "restore anyway" is how the ONE branch that
	// patches nothing became the one branch that clobbers unconditionally.
	if (snapshot === undefined || patched === undefined) {
		return;
	}
	if (qc.getQueryData<VaultTree>(["vault-tree", vaultId]) !== patched) {
		return;
	}
	// A refused account keeps the ops of notes only this browser has, and the
	// server gives it no list to put them right with.
	const kept = isPermanentJoinRefusal(err) ? heldOps(vaultId) : [];
	qc.setQueryData<VaultTree>(["vault-tree", vaultId], applyHeldOps(snapshot, kept));
}

// Types matching backend JSON responses
//
// `name` carries the FULL folder path (e.g. `'top/sub'`) — load-bearing
// for legacy path-keyed consumers. `id` + `parent_id` were added by
// backend commit 935b7bbf so headless-tree can key nodes by id and
// discover tree shape via parent_id without parsing path strings.
// `GET /vaults`. `access_levels` is the backend's capability flag for
// per-vault access levels and `mcp:read` (#174, #332): absent on a backend
// that predates them.
interface VaultsPayload {
	vaults: Vault[];
	access_levels?: boolean;
	/** The tree can be read in pages. Here because this list is always read
	 *  before the tree, also in a browser that never joined the sync channel. */
	paged_vault_tree?: boolean;
}

const vaultsQuery = {
	queryKey: ["vaults"],
	queryFn: async () => {
		const data = await api.get<VaultsPayload>("/vaults");
		// Second reconcile point, and the one that covers in-session death of
		// the active vault: deleting/purging a vault only invalidates this key,
		// so without this the store would keep pointing at the vault the user
		// just deleted (404ing every request) until a full reload.
		captureVaultListFeatures(data);
		reconcileActiveVault(data.vaults);
		return data;
	},
	// Seeded fresh by useAppBootstrap on first load; vault mutations invalidate
	// this key explicitly, so a short staleTime just suppresses the redundant
	// refetch-on-mount of the seeded list.
	staleTime: 60_000,
};

export interface Folder {
	id: string;
	parent_id: string | null;
	name: string;
	count: number;
}

export interface NoteSummary {
	id: string;
	// Client-only: set on an optimistic row whose create hasn't been acked yet.
	// The row already carries its FINAL id (we mint it), so the id can no longer
	// signal "not real yet" — this flag does.
	pending?: boolean;
	path: string;
	title: string;
	folder: string;
	tags: string[];
	version: number;
	mtime: string;
	created_at: string;
	updated_at: string;
}

export interface Note extends NoteSummary {
	content: string;
	// Optional: older cached payloads (pre note-links backend rollout) lack it.
	links?: NoteLinkEdge[];
}

export interface SearchResult {
	// null for orphan path hits (Task 1 backend) — frontend should treat
	// these as non-clickable since there's no id-routable target.
	id: string | null;
	path: string;
	title: string;
	folder: string;
	heading_path: string | null;
	snippet: string;
	score: number;
	match_count: number;
}

export interface User {
	id: string;
	email: string;
	// "operator" is granted only from the release console (Engram.Release).
	role: "admin" | "member" | "operator";
	display_name: string | null;
	// UI language (BCP 47) as last reported by a client; null until one does.
	locale: string | null;
	// Keyed HMAC of the email, 64-char lowercase hex. Analytics identifies with
	// this, never with `email` above — see src/auth/use-identify-user-on-auth-change.ts.
	// Null only when the user opted out of analytics (`analytics_opt_out`).
	analytics_id: string | null;
	analytics_opt_out: boolean;
}

// Query hooks

export function useFolders(ofVault?: string | null) {
	const activeVaultId = useActiveVaultId();
	const vaultId = ofVault ?? activeVaultId;
	// A VIEW of the one vault-tree entry, not a cache of its own. `select` is
	// observer-level, so this shares the tree's single Query object: one fetch,
	// one thing to invalidate, and one thing a mutation has to patch.
	//
	// `enabled`: ungated, a deep link arriving before the bootstrap reconcile
	// would fetch (and server-side decrypt) some other vault's whole inventory.
	return useQuery({
		...vaultTreeQueryOptions(vaultId),
		enabled: Boolean(vaultId),
		select: selectFolders,
	});
}

/** Whether the tree on show is the copy of last time, not checked with the server
 *  yet. What it lacks may exist, so nothing may take a name for free by it. */
export function useTreeIsOld(ofVault?: string | null): boolean {
	const activeVaultId = useActiveVaultId();
	return (
		useQuery<boolean>({ queryKey: treeIsOldKey(ofVault ?? activeVaultId), queryFn: skipToken })
			.data === true
	);
}

/** The rows of a first load still running, for the sidebar; undefined otherwise.
 *  Everything else waits for the whole tree, or it would call an item missing
 *  that has not come yet. */
export function useTreeSoFar() {
	const vaultId = useActiveVaultId();
	const { data: tree } = useQuery<VaultTree>({
		queryKey: treeSoFarKey(vaultId),
		queryFn: skipToken,
	});
	return useMemo(
		() =>
			tree && {
				folders: selectFolders(tree),
				notes: selectAllNotes(tree),
				attachments: selectAttachments(tree),
			},
		[tree],
	);
}

/** Asks for what is in the folders open in the sidebar while a first load runs. */
export function useOpenWhileLoading(): (paths: string[]) => void {
	const vaultId = useActiveVaultId();
	return useCallback(
		(paths) => {
			if (vaultId) {
				// A failure costs nothing: the load brings the same rows later.
				openWhileLoading(vaultId, paths).catch(() => undefined);
			}
		},
		[vaultId],
	);
}

/** True once the server gave a note for this id. Known long before the list of
 *  a big vault is. */
export function useIsNote(id: string | undefined, { enabled }: { enabled: boolean }): boolean {
	const vaultId = useActiveVaultId();
	const holdsNote = useCallback((tree: VaultTree) => tree.notes.some((n) => n.id === id), [id]);
	const listed = useQuery({
		...vaultTreeQueryOptions(vaultId),
		enabled: false,
		select: holdsNote,
	}).data;
	const loaded = useQuery({
		...noteQueryOptions(vaultId, id ?? ""),
		enabled: enabled && Boolean(vaultId && id),
	}).isSuccess;
	return enabled && (listed === true || loaded);
}

export function useFolderNotes(folder: string, options?: { enabled?: boolean }) {
	const vaultId = useActiveVaultId();
	return useQuery({
		queryKey: ["folderNotes", vaultId, folder],
		queryFn: ({ signal }) => fetchAllFolderNotes(folder, signal),
		select: selectNotes,
		enabled: options?.enabled ?? folder.length > 0,
		// Mutations + channel events
		// invalidate; staleness only spans gaps those already don't cover.
		staleTime: FOLDER_NOTES_STALE_MS,
	});
}

// Headless-tree consumers key folder nodes by id and fetch their note
// children via the by-id endpoint (Task 6). Path-keyed `useFolderNotes`
// stays in place for the dashboard folder-browse view; the tree reads
// everything (root + subfolders) through this one id-keyed cache so a
// note mutation only has to patch a single place.
// 60s of staleness keeps re-expansions instant while a `notes.batch` channel
// event (or any single-note mutation) still invalidates the key and refetches.
export const FOLDER_NOTES_STALE_MS = 60_000;

export interface AttachmentSummary {
	id: string;
	path: string;
	mime_type: string;
	size_bytes: number;
	mtime: number;
	updated_at: string;
}

export function useAttachments(ofVault?: string | null) {
	const activeVaultId = useActiveVaultId();
	const vaultId = ofVault ?? activeVaultId;
	return useQuery({
		...vaultTreeQueryOptions(vaultId),
		enabled: Boolean(vaultId),
		select: selectAttachments,
	});
}

// Wikilink resolution (wiki-link-redirect.tsx) needs the vault-wide path→id
// inventory; the sync manifest is the one endpoint that has it. Also fetched
// on note mount (note-page.tsx) to feed [[ autocomplete (wiki-completion.ts).
// The 30s staleTime bounds both: link-hopping and repeated note mounts don't
// re-pull a large vault's manifest more than once per that window.
/**
 * The vault-wide path→id inventory behind `[[` autocomplete and
 * `/v/:slug/wiki/*` resolution.
 *
 * A view of the vault tree, NOT a call to `/sync/manifest`. That endpoint is
 * the plugin's (it carries content hashes, seqs and CRDT heads, and supports a
 * `since_seq` short-circuit); the web app only ever read `{id, path}` off it,
 * which the tree already holds. Calling it meant a second decrypt-heavy render
 * of the entire vault on every vault load, and a second thing to invalidate on
 * every note event.
 */
export function useSyncManifest() {
	const vaultId = useActiveVaultId();
	return useQuery({
		...vaultTreeQueryOptions(vaultId),
		enabled: Boolean(vaultId),
		select: selectManifest,
	});
}

export function useUploadAttachment() {
	const qc = useQueryClient();
	const activeVaultId = useActiveVaultId();
	return useVaultMutation<
		UploadResult,
		Error,
		{
			path: string;
			file: File;
			/** The vault the file was picked for; the active one if absent. */
			vaultId?: string | null;
			signal?: AbortSignal;
			/** Parts uploads only; a single-request upload has no progress to report. */
			onProgress?: (done: number, total: number) => void;
			onRetry?: (err: unknown) => void;
		}
	>({
		// Direct to storage when the server offers it, else the server routes
		// (attachment-transfer.ts).
		mutationFn: ({ path, file, vaultId, signal, onProgress, onRetry }) =>
			uploadAttachment(file, path, { signal, onProgress, onRetry, vaultId }),
		onSuccess: ({ attachment }, vars) => {
			const vaultId = vars.vaultId ?? activeVaultId;
			// A direct upload that committed and was since replaced: the tree
			// refetch shows the newer write.
			if (attachment === null) {
				invalidateVaultTree(qc, vaultId);
				qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
				return;
			}
			// New attachment row changes the tree's attachment list AND the
			// dashboard folder-browse list (which renders attachments). The
			// response is the full row, so the tree takes it as a patch; it
			// re-fetches only when a patch can't be trusted (see
			// applyVaultTreeEvents). Re-fetching per upload is what made a bulk
			// upload cost ~1.7 whole-vault downloads per file.
			// 402s (disabled / text-only / too-large / quota) throw LimitExceededError
			// AND open the global UpgradeRequiredDialog via the client's
			// upgradeHandler — nothing to handle here.
			if (!applyVaultTreeEvents(qc, vaultId, [], [{ kind: "upsert", ...attachment }])) {
				invalidateVaultTree(qc, vaultId);
			}
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

// The vault root has no folder-marker row (the by-id endpoint requires a
// non-null id), so it keys its note list under this sentinel — the same value
// the backend already uses as the batch-move root target. One id-space, one
// shape (`NoteSummary[]`), for every folder including root.
export const ROOT_FOLDER_ID = "root";

/**
 * Apply sync-channel note events to the tree IN PLACE — the alternative to
 * `invalidateVaultTree`, which re-downloads and server-side decrypts the whole
 * vault for every event burst, and which is why a busy vault used to leave the
 * sidebar waiting on up to four back-to-back `/vault/tree` fetches.
 *
 * Returns false when a patch can't be trusted, and the caller must invalidate:
 * - no tree cached yet: nothing to patch, and the first fetch includes the change;
 * - the tree is invalidated or errored: a refetch is still owed, and patching
 *   would mark it fresh and cancel that refetch;
 * - a note moved to a different folder: it may be part of a folder rename,
 *   and the events never say what happened to the folder marker;
 * - an attachment appeared at a path the tree lacks: the broadcast has no id;
 *
 * While a tree fetch is IN FLIGHT the events are not patched (the older
 * response would land on top and undo them) but buffered, and
 * `fetchVaultTreeFresh` replays them onto the response; this returns true.
 */
export function applyVaultTreeEvents(
	qc: QueryClient,
	vaultId: string | null | undefined,
	events: readonly NoteEvent[],
	attachmentEvents: readonly AttachmentEvent[] = [],
	markers: readonly FolderMarkerEvent[] = [],
): boolean {
	const state = qc.getQueryState<VaultTree>(["vault-tree", vaultId]);
	if (state?.fetchStatus === "fetching") {
		// Hand the events to the in-flight request instead of restarting it. During
		// a bulk sync events never stop, so restarting meant one whole-vault fetch
		// after another for the length of the sync.
		const buffer = treeEventBuffers.get(vaultId);
		if (!buffer) {
			return false;
		}
		buffer.events.push(...events);
		buffer.attachmentEvents.push(...attachmentEvents);
		buffer.markers.push(...markers);
		return true;
	}
	if (!state?.data) {
		return false;
	}
	// A refetch is still OWED: an earlier fallback invalidated the tree and the
	// fetch failed, or nothing was observing it yet. `setQueryData` would mark
	// the tree fresh and clear that debt, so whatever the owed fetch carried (an
	// attachment, a folder change) would never arrive.
	if (state.isInvalidated || state.status === "error") {
		return false;
	}
	const next = applySyncEvents(state.data, events, attachmentEvents, markers);
	if (next === null) {
		return false;
	}
	if (next === state.data) {
		return true;
	}
	qc.setQueryData<VaultTree>(["vault-tree", vaultId], next);
	return true;
}

export function useVaultNotes(opts: { enabled?: boolean } = {}) {
	const vaultId = useActiveVaultId();
	return useQuery({
		...vaultTreeQueryOptions(vaultId),
		enabled: Boolean(vaultId) && (opts.enabled ?? true),
		select: selectAllNotes,
	});
}

// GET /api/vault/tree row shapes (deliberately thin — see the controller's
// moduledoc: title/tags/version/mtime are omitted, the tree derives them from
// `path`). Distinct from `Folder`/`NoteSummary`/`AttachmentSummary`, which are
// the shapes the REST-per-folder hooks (and their caches) already carry.
export interface VaultTreeFolder {
	id: string | null;
	name: string;
	count: number;
	parent_id: string | null;
}
export interface VaultTreeNote {
	id: string;
	path: string;
	created_at: string;
	updated_at: string;
	// Set only on an optimistic row this client just created, and cleared when
	// the server's version lands. `realFilenames`-style collision checks skip
	// pending rows so our own placeholder doesn't bump the name we ask for.
	pending?: boolean;
}
export interface VaultTreeAttachment {
	id: string;
	path: string;
	mime_type: string;
	size_bytes: number;
	mtime: number;
	updated_at: string;
}
// `change_seq` is deliberately NOT declared here even though the endpoint
// returns it. It is the vault's monotonic write watermark, and it would be the
// natural way to detect that a tree snapshot predates a change we already know
// about — except no `sync:` channel event carries a seq to compare it against.
// `note_changed` (upsert and delete), `notes.batch` and `folders.batch` all ship
// without one, so the client never holds a second value to put it next to.
// Declaring a field nothing can use invites exactly the wrong fix: comparing
// two consecutive tree payloads' `change_seq` and skipping the refetch when
// they match. See `fetchVaultTreeFresh` for what is used instead, and the
// redesign report for what stamping a seq onto the broadcasts would cost.
export interface VaultTree {
	folders: VaultTreeFolder[];
	notes: VaultTreeNote[];
	attachments: VaultTreeAttachment[];
}

/**
 * One request for the whole tree — see the controller moduledoc for why (this
 * replaced one HTTP round-trip per folder, 20-33 on a real vault).
 *
 * This query IS the source for `useFolders`, `useAttachments`,
 * `useVaultNotes` and `useSyncManifest`: they derive their data from it instead of fetching
 * their own. Nothing writes into those caches sideways, so there is exactly one
 * place a stale sidebar can come from, and exactly one key to invalidate.
 *
 * Shared options rather than a hook alone, because the derived queryFns and the
 * tree loader all have to reach the SAME Query object.
 *
 * `staleTime` matches the derived views (FOLDER_NOTES_STALE_MS) on purpose.
 * Everything that can change the tree already invalidates this key —
 * `api/channel.ts` (note_changed / notes.batch / folders.batch / reconnect
 * backfill) and every mutation, via `invalidateVaultTree` — so 60s of
 * staleness only spans gaps nothing else would catch, and it is what lets a
 * folder expand (which fetches its derived note list) cost zero requests.
 */
export function vaultTreeQueryOptions(vaultId: string | null | undefined) {
	return {
		queryKey: ["vault-tree", vaultId] as const,
		queryFn: fetchVaultTreeFresh,
		staleTime: FOLDER_NOTES_STALE_MS,
	};
}

/**
 * Stale the vault tree, and with it every view of it.
 *
 * This is the ONLY sidebar invalidation there is. `useFolders`,
 * `useAttachments`, `useVaultNotes` and `useSyncManifest` are `select`
 * views of this one query, not caches of their own, so there is nothing else
 * to stale and no ordering to get wrong.
 *
 * The generation bump is what makes this work against a tree request that is
 * ALREADY in flight with no data yet — query-core coalesces that invalidation
 * instead of restarting it, so `fetchVaultTreeFresh` detects it out-of-band and
 * re-fetches. Bump BEFORE invalidating, so a fetch that completes between the
 * two lines still sees the new generation.
 */
export function invalidateVaultTree(qc: QueryClient, vaultId: string | null | undefined): void {
	treeInvalidationGen++;
	const queryKey = ["vault-tree", vaultId];
	// A read already out is not restarted: the server builds the abandoned one to
	// the end, and on a big vault that is seconds of work per click.
	// `fetchVaultTreeFresh` sees the new generation and reads again when this one
	// lands. Marked stale all the same, so a read that FAILS leaves it owed.
	const reading = qc.getQueryState(queryKey)?.fetchStatus === "fetching";
	qc.invalidateQueries(reading ? { queryKey, refetchType: "none" } : { queryKey });
}

/** One note's body. Shared by useNote and the first-view prefetch so both hit
 *  the same cache entry; the client's default staleTime keeps a body
 *  prefetched at boot (layout/first-view.ts) from refetching as NotePage
 *  mounts. */
export function noteQueryOptions(vaultId: string | null, id: string) {
	return {
		queryKey: ["note", vaultId, id] as const,
		queryFn: async () => {
			try {
				return await fetchNoteById(id);
			} catch (err) {
				throw isNotFound(err) && (await isUnsentNote(id)) ? new UnsentNoteError() : err;
			}
		},
	};
}

export function useNote(id: string | null) {
	const vaultId = useActiveVaultId();
	const qc = useQueryClient();

	// WHERE the note lives comes from the tree, always. The body response
	// carries a `path` too, but it is a snapshot from whenever the body was
	// fetched, so a rename used to need a hand-written patch of this cache
	// (plus its own rollback) just to keep the header from lagging the sidebar.
	// Overlaying instead means one authority for a note's location: patch the
	// tree and the header moves with it, roll the tree back and it moves back.
	//
	// `title` is deliberately NOT overlaid — the tree derives it from the path
	// while the server's is the document's H1, and those are different things.
	//
	// Memoized on the (referentially stable) notes array so this is one scan per
	// tree change, not an O(notes) walk on every render of an open note.
	const { data: notes } = useVaultNotes({ enabled: id !== null });
	const row = useMemo(() => (id ? notes?.find((n) => n.id === id) : undefined), [notes, id]);
	// Not on the server yet: a fetch would 404 and close the page. Its text is in
	// this browser's doc store, and the tree's row is enough to open that.
	const unsent = row?.pending === true;
	const placeholder = useCallback(
		(prev: Note | undefined) => (unsent ? undefined : prev) ?? noteFromVaultTree(qc, vaultId, id),
		[qc, vaultId, id, unsent],
	);
	const withTreePath = useCallback(
		(note: Note): Note => (row ? { ...note, path: row.path, folder: row.folder } : note),
		[row],
	);

	return useQuery({
		...noteQueryOptions(vaultId, id ?? ""),
		// Its own entry, so a 404 from before the list knew does not stick.
		...(unsent ? { queryKey: ["note", vaultId, id, "unsent"] } : {}),
		enabled: id !== null && !unsent,
		select: withTreePath,
		// Two different blank-outs, one setting.
		//
		// Navigating: the key changes, which without a placeholder drops to
		// no-data → NotePage's `isLoading` branch → the whole pane (header,
		// title, editor) replaced by a spinner for the length of one request.
		// Previous data wins here — swapping in the tree stub instead would put
		// the incoming note's chrome over the outgoing note's live document,
		// which is exactly the invariant NotePage exists to hold.
		//
		// First open of a session: there IS no previous note, so the above gave
		// nothing and the spinner won. The vault tree already knows this note's
		// id, path and title, so the chrome can render immediately and only the
		// body waits (#1317 — measured as a full-pane loading circle).
		// useCallback, not an inline arrow: query-core reuses the previous
		// placeholder only when this option is reference-equal to last render's,
		// so a fresh arrow re-ran the whole-vault `notes.find` scan plus a
		// deep-equal on EVERY render for the duration of the fetch — an O(notes)
		// walk on the exact frame budget this is meant to protect.
		placeholderData: placeholder,
	});
}

export interface Backlink {
	source_note_id: string;
	source_path: string;
	source_title: string | null;
	alias: string | null;
	anchor: string | null;
}

// Backlinks panel (right rail). Task 1 stores the forward edges on the note
// payload (`links`); this is the reverse lookup, so it needs its own request.
export function useBacklinks(noteId: string | null) {
	const vaultId = useActiveVaultId();
	return useQuery({
		queryKey: ["backlinks", vaultId, noteId],
		queryFn: () => api.get<{ backlinks: Backlink[] }>(`/notes/by-id/${noteId}/backlinks`),
		enabled: noteId !== null,
		// The API returns one row per link EDGE, so a source note linking twice
		// (e.g. plain + aliased) appears twice. The panel renders one row per
		// source note, so dedupe here (keep the first edge per source).
		select: (d) => {
			const seen = new Set<string>();
			return d.backlinks.filter((b) => {
				if (seen.has(b.source_note_id)) {
					return false;
				}
				seen.add(b.source_note_id);
				return true;
			});
		},
	});
}

// "Linked from" on the attachment page: notes that link to or embed the file,
// one row per note (the server dedupes).
export function useAttachmentBacklinks(attachmentId: string | null) {
	const vaultId = useActiveVaultId();
	return useQuery({
		queryKey: ["attachment-backlinks", vaultId, attachmentId],
		queryFn: () =>
			api.get<{ backlinks: Backlink[] }>(`/attachments/by-id/${attachmentId}/backlinks`),
		enabled: attachmentId !== null,
		select: (d) => d.backlinks,
	});
}

export function useUpdateNote() {
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation({
		mutationFn: ({ path, content, version }: { path: string; content: string; version?: number }) =>
			api.post<{ note: Note }>("/notes", {
				path,
				content,
				version,
				mtime: Date.now() / 1000,
			}),
		onSuccess: (data) => {
			// The note cache is keyed by id (`['note', vaultId, id]`), not
			// path. Invalidate the specific id when the server returns it,
			// and refresh folder listings so the title/mtime stay current.
			const id = data?.note?.id;
			if (id !== undefined) {
				qc.invalidateQueries({ queryKey: ["note", vaultId, id] });
			}
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
			// This edit may have changed the note's forward links, which changes
			// what OTHER notes' backlinks panels show -- same reasoning as the
			// note_changed handler in api/channel.ts.
			qc.invalidateQueries({ queryKey: ["backlinks"] });
		},
	});
}

export function useCreateNote() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	const navigate = useNavigate();

	return useVaultMutation<
		{ path: string; id: string },
		ApiError,
		// `name` defaults to "Untitled.md" (the sidebar "New note" button) — the
		// unresolved-wikilink "create this note" affordance passes the target's
		// derived filename instead. Either way collideBump still guards a race.
		{ folder: string; id: string; name?: string; renameOnArrive?: boolean },
		CreateNoteContext | undefined
	>({
		mutationFn: async ({ folder, id, name: desiredName = "Untitled.md" }) => {
			const taken = takenNames(qc.getQueryData<VaultTree>(["vault-tree", vaultId]), folder, id);

			const MAX_RACES = 5;
			for (let attempt = 0; attempt < MAX_RACES; attempt++) {
				const name = collideBump(taken, desiredName, { cap: 1000 });
				const path = joinPath(folder, name);
				try {
					// crdt_create genesis over the live channel (replaces POST /notes);
					// the ok reply echoes our minted note_id. The id is stable across
					// retries — a collision rejects the PATH, never the id, and the
					// optimistic row is already rendering under it.
					await withVault(vaultId, () => crdtCreateNote(id, path, { genesis: true }));
					return { path, id };
				} catch (err) {
					// The path is already owned (`isNameTaken`) or was
					// just deleted (delete-wins window) — bump the name and retry, the
					// CRDT twin of the old 409 loop. Cap/rate/disconnect propagate.
					if (
						isNameTaken(err) ||
						(err instanceof CrdtOpError && err.reason === "recently_deleted")
					) {
						taken.add(name);
						continue;
					}
					throw err;
				}
			}
			throw new ApiError(500, "useCreateNote: exceeded race retries");
		},
		// Offline too: only the op queue survives a reload. React Query would hold
		// the mutation in memory until the browser is back online.
		networkMode: "always",
		// Drop a pending row into the tree so the note appears instantly
		// (on-disk feel), then settle it to the server's path on success.
		onMutate: async ({ folder, id, name: desiredName = "Untitled.md" }) => {
			const tree = await snapshotTree(qc, vaultId);
			if (!tree) {
				return;
			}
			const now = new Date().toISOString();
			const patched = patchTree(qc, vaultId, (prev) =>
				upsertNote(prev, {
					// The id we're about to send, not a throwaway: the row is
					// addressable the moment it appears, so clicking it before the ack
					// opens the right note instead of a dead `optimistic-…` route.
					id,
					path: joinPath(
						folder,
						collideBump(takenNames(tree, folder, id), desiredName, { cap: 1000 }),
					),
					pending: true,
					created_at: now,
					updated_at: now,
				}),
			);
			return { tree, patched, id };
		},
		onSuccess: ({ id, path }, vars) => {
			// Settle the pending row onto the confirmed path before the refetch
			// lands, so the row never flashes out and back.
			patchTree(qc, vaultId, (prev) => {
				const row = prev.notes.find((n) => n.id === id);
				return row ? upsertNote(prev, { ...row, path, pending: false }) : prev;
			});
			invalidateVaultTree(qc, vaultId);
			// Keep the path-keyed list fresh for the dashboard folder-browse view.
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId, vars.folder] });
			// vaultId is already resolved in this mutation's closure; look up its
			// slug from the cache rather than re-deriving it (a hook is
			// unavailable here, since this runs inside a mutation callback).
			// getQueryData bypasses useVaults's `select`, so the raw cache entry
			// is still the wire shape ({ vaults }), not the post-select array.
			const slug = qc
				.getQueryData<{ vaults: Vault[] }>(["vaults"])
				?.vaults?.find((v) => v.id === vaultId)?.slug;
			// `justCreated` puts the note page's inline title straight into rename
			// mode with "Untitled" selected. Carried as navigation state rather than
			// a context because it must fire exactly once, and router state is
			// already scoped to a single navigation. Both creation entry points (the
			// tree's context menu and the sidebar button) route through here.
			// A wikilink create already knows the name — the link supplied it — so
			// it opts out and the note just opens. Defaults on for the tree and
			// sidebar buttons, which create "Untitled".
			navigate(noteHref(slug, id), {
				state: { justCreated: vars.renameOnArrive !== false },
			});
		},
		onError: (err, _vars, ctx) => {
			const superseded = settledElsewhere(err);
			if (!superseded) {
				restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			}
			// `onMutate` cancelled the read that was under way, also on a first load.
			invalidateVaultTree(qc, vaultId);
			if (superseded) {
				return; // the newer op's own patch is what the list should show
			}
			if (joinRefused(err, t)) {
				return;
			}
			const limit = err instanceof CrdtOpError ? LIMIT_REASONS.get(err.reason) : undefined;
			if (limit) {
				showUpgrade(limit);
			} else if (err instanceof CrdtOpError && err.reason === "disconnected") {
				notify.error(t("Reconnecting — can't create notes while offline."));
			} else {
				notify.error(t("Couldn't create the note. Try again."));
			}
		},
	});
}

export function useCreateFolder() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();

	return useVaultMutation<{ folder: string }, ApiError, { parent: string }>({
		mutationFn: async ({ parent }) => {
			const tree = qc.getQueryData<VaultTree>(["vault-tree", vaultId]);
			const existingFolders = tree?.folders.map((f) => f.name) ?? [];

			// Restrict to direct children of the parent — siblings only.
			const prefix = parent ? `${parent}/` : "";
			const childNames = new Set(
				existingFolders
					.filter((f) => (parent === "" ? !f.includes("/") : f.startsWith(prefix)))
					.map((f) => (parent === "" ? f : f.slice(prefix.length)))
					.map((f) => f.split("/")[0] ?? f),
			);

			const MAX_RACES = 5;
			for (let attempt = 0; attempt < MAX_RACES; attempt++) {
				const name = collideBump(childNames, "untitled", { cap: 1000 });
				const folder = parent ? `${parent}/${name}` : name;
				try {
					await withVault(vaultId, () =>
						api.post<{ folder: { name: string; count: number } }>("/folders", { folder }),
					);
					return { folder };
				} catch (err) {
					if (err instanceof ApiError && err.status === 409) {
						childNames.add(name);
						continue;
					}
					throw err;
				}
			}
			throw new ApiError(500, "useCreateFolder: exceeded race retries");
		},
		onSuccess: () => {
			invalidateVaultTree(qc, vaultId);
		},
		onError: (err) => {
			if (err instanceof ApiError && err.code === "folder_limit") {
				showUpgrade("folders_cap_exceeded");
			} else if (err instanceof ApiError && err.status === 422) {
				notify.error(t("That folder name isn't allowed."));
			} else if (err instanceof ApiError && err.status === 403) {
				notify.error(t("You don't have permission to create folders here."));
			} else {
				notify.error(t("Couldn't create the folder. Try again."));
			}
		},
	});
}

export interface SearchFilters {
	type?: string;
	folder?: string;
	tags?: string[];
	createdAfter?: string;
	createdBefore?: string;
	updatedAfter?: string;
	updatedBefore?: string;
}

export function useSearch(query: string, filters: SearchFilters = {}) {
	const vaultId = useActiveVaultId();
	return useQuery({
		queryKey: ["search", vaultId, query, filters],
		// Each search costs a Voyage embedding + Qdrant round trip server-side:
		// abort superseded requests, and keep the previous results rendered
		// while the next key loads so the panel doesn't flicker empty.
		queryFn: ({ signal }) =>
			api.post<{ results: SearchResult[] }>(
				"/search",
				{
					query,
					limit: 20,
					...(filters.type ? { type: filters.type } : {}),
					...(filters.folder ? { folder: filters.folder } : {}),
					...(filters.tags && filters.tags.length > 0 ? { tags: filters.tags } : {}),
					...(filters.createdAfter ? { created_after: filters.createdAfter } : {}),
					...(filters.createdBefore ? { created_before: filters.createdBefore } : {}),
					...(filters.updatedAfter ? { updated_after: filters.updatedAfter } : {}),
					...(filters.updatedBefore ? { updated_before: filters.updatedBefore } : {}),
				},
				{ signal },
			),
		select: (data) => data.results,
		enabled: query.length > 0,
		placeholderData: keepPreviousData,
	});
}

export function useTags() {
	const vaultId = useActiveVaultId();
	return useQuery({
		queryKey: ["tags", vaultId],
		// TagsController sends `[{name}]`, NOT bare strings. This was declared as
		// `string[]` — an unchecked assertion, so TypeScript believed it and the
		// first consumer to render a tag got an object. The hook keeps the useful
		// contract (string[]) and now actually produces it.
		queryFn: () => api.get<{ tags: Array<{ name: string }> }>("/tags"),
		select: (data) => data.tags.map((t) => t.name),
		// Same reasoning as useFolders: with no vault to scope the read to, a deep
		// link arriving before the bootstrap reconcile would fetch some other
		// vault's tag inventory.
		enabled: Boolean(vaultId),
	});
}

/**
 * The OKF `type` values actually present in the vault, for the search filter's
 * suggestions. Server-normalised (NFKC + lowercase) so the list matches the
 * filter's own buckets — `Playbook` and `playbook` arrive as one entry.
 */
export function useTypes() {
	const vaultId = useActiveVaultId();
	return useQuery({
		queryKey: ["types", vaultId],
		queryFn: () => api.get<{ types: Array<{ name: string }> }>("/types"),
		select: (data) => data.types.map((t) => t.name),
		enabled: Boolean(vaultId),
	});
}

/** `enabled` defaults true so existing callers are unchanged. The Clerk
 *  adapter passes false while signed out: it renders for anonymous visitors
 *  too, and an unconditional /me there 401s on every page load and stalls the
 *  redirect to sign-in.
 *
 *  `client` exists because ClerkAuthProvider sits ABOVE QueryClientProvider in
 *  main.tsx, so `useQueryClient()` has no context there and throws "No
 *  QueryClient set" — synchronously, before `enabled` is ever consulted, so
 *  gating does NOT avoid it. That adapter passes the singleton explicitly.
 *  Everyone else omits it and resolves through context as usual. */
export function useMe(options?: { enabled?: boolean; client?: QueryClient }) {
	return useQuery(
		{
			queryKey: ["me"],
			queryFn: () => api.get<{ user: User }>("/me"),
			select: (data) => data.user,
			enabled: options?.enabled ?? true,
		},
		options?.client,
	);
}

export function useUpdateProfile(options?: {
	retry?: (failureCount: number, error: Error) => boolean;
}) {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (body: {
			display_name?: string | null;
			locale?: string;
			analytics_opt_out?: boolean;
		}) => api.patch<{ user: User }>("/me", body),
		retry: options?.retry ?? false,
		// An opt-out save can commit and still fail on the wire: re-read what the
		// server stored so capture follows it.
		onError: (_err, body) =>
			"analytics_opt_out" in body ? qc.invalidateQueries({ queryKey: ["me"] }) : undefined,
		onSuccess: (data, body) => {
			// Write back only the fields this call sent: a slower response must not
			// undo a newer edit to a different field.
			const sent: Partial<User> = {};
			if ("display_name" in body) {
				sent.display_name = data.user.display_name;
			}
			if ("locale" in body) {
				sent.locale = data.user.locale;
			}
			if ("analytics_opt_out" in body) {
				sent.analytics_opt_out = data.user.analytics_opt_out;
				sent.analytics_id = data.user.analytics_id;
			}
			qc.setQueryData<{ user: User }>(["me"], (old) =>
				old ? { user: { ...old.user, ...sent } } : data,
			);
		},
	});
}

export function useDeleteSelf() {
	return useMutation<void, Error, { password: string }>({
		mutationFn: async ({ password }) => {
			// Body, never the query string: a password in a URL lands in Phoenix's
			// and the load balancer's access logs, in browser history, and in
			// Sentry's fetch breadcrumb — none of which the user consented to
			// when they typed it into a confirm dialog.
			await api.del<void>("/me", { password });
		},
	});
}

// Billing types
export interface BillingStatus {
	tier: Tier;
	active: boolean;
	trial_days_remaining: number;
	subscription: {
		status: string;
		tier: string;
		current_period_end: string;
	} | null;
	caps: {
		obsidian_connections: number | null;
		vaults: number | null;
	};
	// Bundled into /billing/status so the proactive cap UI (on /link and
	// /oauth/consent) can decide atCap from a single fetch — no separate
	// /connections call just to count.
	// MCP connections are uncapped (#1974), so only Obsidian is counted.
	current_connections: {
		obsidian: number;
	};
	// Hours remaining on the Free-tier device-swap cooldown after a recent
	// device revoke; `null` when no cooldown is in effect. Lets /link render
	// a cooldown banner + disable Authorize BEFORE the user trips the 402.
	device_swap_cooldown_remaining_hours: number | null;
}

// Billing hooks

export function useBillingStatus() {
	return useQuery({
		queryKey: ["billing", "status"],
		queryFn: () => api.get<BillingStatus>("/billing/status"),
		// Seeded fresh by useAppBootstrap on first load; mutations that change
		// billing invalidate this key explicitly, so a short staleTime just
		// suppresses a redundant refetch-on-mount of the seeded payload.
		staleTime: 60_000,
	});
}

// GET /billing/usage, the slice the usage meter and the embed-bucket row read.
// `limit: null` is uncapped.
export interface UsageEntry {
	used: number;
	limit: number | null;
}

/** Free's refilling embed budget from `GET /billing/usage`; null when the user has none. */
export interface EmbedBucket {
	available: number;
	capacity: number;
	refill_per_day: number;
	/** ISO timestamp the bucket is full again; null when it already is. */
	full_at: string | null;
	/** Notes waiting on the bucket, searchable by keyword until they fit. */
	parked_notes: number;
	/** When every waiting note fits; null when they fit now or never refill. */
	parked_ready_at: string | null;
}

/** A plan limit counted per day. Every field is null when the plan has none. */
export interface DailyMeter {
	limit: number | null;
	/** Next 00:00 UTC, when the count starts again. */
	resets_at: string | null;
}

export interface BillingUsage {
	tier: string;
	usage: {
		// Absent on an older backend. `remaining` is the count the limit is
		// enforced with. `used` is null here (older plugins need it so).
		ai_searches?: DailyMeter & { remaining?: number | null };
		interactions?: DailyMeter & { used: number | null };
		notes: UsageEntry;
		index_points?: UsageEntry;
		// Notes on keyword-only search (the floor tier).
		floor_notes?: number;
		embed_bucket?: EmbedBucket | null;
	};
}

export function useBillingUsage({ fresh = false } = {}) {
	return useQuery({
		queryKey: ["billing", "usage"],
		queryFn: () => api.get<BillingUsage>("/billing/usage"),
		staleTime: 60_000,
		// `fresh`: someone opened the page to read the numbers, so ask again.
		refetchOnMount: fresh ? "always" : true,
	});
}

// Same query key and payload as useBillingUsage, so both share one cache entry.
export function useEmbedBucket() {
	return useQuery({
		queryKey: ["billing", "usage"],
		queryFn: () => api.get<BillingUsage>("/billing/usage"),
		select: (data) => data?.usage?.embed_bucket ?? null,
		staleTime: 60_000,
	});
}

export interface BillingConfig extends PaddleClientConfig {
	price_ids: {
		// Null until its Paddle price is configured; absent on an older backend.
		personal?: { monthly: string | null; annual: string | null };
		starter: { monthly: string; annual: string };
		pro: { monthly: string; annual: string };
	};
	customer_email: string;
	// The user's Paddle customer id (`ctm_…`) once they have one, else null.
	// Absent on an older backend.
	customer_id?: string | null;
	// Same id for in-app Paddle Retain, null until the privacy version that
	// discloses Retain is in force.
	retain_customer_id?: string | null;
	// Passed verbatim to Paddle.Checkout.open as customData. `sig` is the
	// server's signature over user_id, checked by the webhook.
	custom_data: {
		user_id: string;
		sig: string;
	};
	// Maximum number of active vaults the user may have, or null for unlimited.
	vaults_cap: number | null;
}

export type BillingCadence = "monthly" | "annual";

/** Paddle.js boot config without a session: /pay opens checkout from Paddle
 *  email links, which land in fresh, often logged-out tabs. The server answers
 *  409 for a checkout that would start a second subscription. Null: no fetch. */
export function usePaddleClientConfig(transactionId: string | null) {
	return useQuery({
		queryKey: ["billing", "paddle-client", transactionId],
		queryFn: () =>
			api.get<PaddleClientConfig>(`/billing/paddle-client?transaction_id=${transactionId}`),
		enabled: transactionId !== null,
		staleTime: Number.POSITIVE_INFINITY,
		retry: false,
	});
}

export function useBillingConfig() {
	return useQuery({
		queryKey: ["billing", "config"],
		queryFn: () => api.get<BillingConfig>("/billing/config"),
		staleTime: Number.POSITIVE_INFINITY,
	});
}

export interface SubscriptionDetail {
	next_billed_at: string | null;
	amount: string | null;
	currency: string | null;
	billing_cycle: { interval: string; frequency: number } | null;
	scheduled_change: { action: string; effective_at: string } | null;
}

export interface PaymentMethod {
	type: string | null;
	card_brand: string | null;
	last4: string | null;
	exp_month: number | null;
	exp_year: number | null;
}

export interface BillingTransaction {
	id: string;
	billed_at: string | null;
	amount: string | null;
	currency: string | null;
	status: string;
	invoice_id: string | null;
	// Server-side rule: completed (or billed) and nonzero. Paddle has no PDF otherwise.
	// Optional: a backend older than this field omits it (the SPA ships first).
	invoice_available?: boolean;
}

export interface BillingHistory {
	payment_method: PaymentMethod | null;
	transactions: BillingTransaction[];
}

// Live read-through endpoints — only meaningful for users with a Paddle
// subscription (they 404 otherwise), so callers gate with `enabled`.
export function useBillingSubscriptionDetail(enabled: boolean) {
	return useQuery({
		queryKey: ["billing", "subscription"],
		queryFn: () => api.get<SubscriptionDetail>("/billing/subscription"),
		enabled,
	});
}

export function useBillingHistory(enabled: boolean) {
	return useQuery({
		queryKey: ["billing", "transactions"],
		queryFn: () => api.get<BillingHistory>("/billing/transactions"),
		enabled,
	});
}

// Onboarding types

export type OnboardingAction =
	| "first_vault_created"
	| "plugin_connected"
	| "ai_connected"
	| "connector_vault_provisioned"
	| "welcome_email"
	| `dismissed:${string}`;

export interface OnboardingStatus {
	enabled: boolean;
	terms_ok?: boolean;
	subscription_ok?: boolean;
	profile_complete?: boolean;
	// Echoed back once `set_profile/2` has run — drives the personalized
	// setup cards on the dashboard. Absent until the questionnaire is done.
	profile?: OnboardingProfile;
	// True when at least one non-deleted vault exists. The fresh-start
	// onboarding path (uses_obsidian=false) gates `next_step: "vault"` on
	// this; Obsidian users short-circuit past the gate (plugin creates the
	// vault on first OAuth sign-in).
	has_vault?: boolean;
	current_tos_version?: string;
	current_privacy_version?: string;
	// Unaccepted legal changes whose effective date is still ahead. Drives the
	// app banner and the "what changed" list on /onboard/agreement. Empty on
	// self-host.
	legal_notices?: LegalNotice[];
	next_step: OnboardingStep | "done";
	// The authoritative runtime verdict: may this user reach vault data? Ask
	// this, never `next_step === "done"`. The two deliberately disagree for
	// obsidian-path users, who are admitted by the gate while the wizard still
	// parks them on `"vault"` awaiting the plugin's first sync.
	gate_ok: boolean;
	// Full intended step chain for THIS account at this moment. Self-host
	// returns ["tools","vault"]; hosted returns ["agreement","billing",
	// "tools","vault"]. `:tools` collects the FTUX tool checkboxes; `:vault`
	// owns the obsidian/fresh source pick + first-vault creation. The
	// frontend uses this for "Step X of N" and to reject manual nav to a
	// step not in the chain (e.g. /onboard/agreement on self-host).
	steps: OnboardingStep[];
	// Post-wizard milestone log driving the persistent dashboard checklist.
	actions: OnboardingAction[];
	// Live vault count for checklist gating.
	vault_count: number;
}

export interface LegalNotice {
	document: "terms_of_service" | "privacy_policy";
	version: string;
	// ISO date (YYYY-MM-DD). Future for notice-only; a material notice stays listed after it.
	effective_date: string;
	// Material: must be accepted by the effective date. Otherwise notice-only.
	material: boolean;
	changelog: string | null;
	url: string;
	accept_url: string;
}

export type OnboardingStep = "agreement" | "billing" | "heard" | "vault";

// Partial mid-flow; treat absent fields as "not answered yet". `completed_at`
// stamps once the Obsidian question is answered (vault step, or /link) or a
// connector pre-filled the profile.
export interface OnboardingProfile {
	uses_obsidian?: boolean;
	tools?: string[];
	// Set only when an OAuth client answered the tool question before the
	// wizard began: marks a connector signup (vault provisioned, no vault
	// step). An ordinary answer must NOT set it.
	tools_prefilled?: boolean;
	// "plugin" for a signup that started on /link. Absent for web signups.
	signup_source?: "plugin";
	heard_from?: string;
	use_cases?: string[];
	survey_done_at?: string;
	// Stamped by the in-app survey (answer or skip); survey_done_at alone also
	// covers a web signup's answer on the "How did you hear" step.
	use_cases_done_at?: string;
	completed_at?: string;
}

// Onboarding hooks

// `enabled: false` lets a consumer that mounts alongside useAppBootstrap (the
// onboarding gate) wait for the bootstrap seed instead of racing it with its
// own /onboarding/status fetch.
export function useOnboardingStatus(opts: { enabled?: boolean } = {}) {
	return useQuery({
		queryKey: ["onboarding", "status"],
		queryFn: () => api.get<OnboardingStatus>("/onboarding/status"),
		staleTime: Number.POSITIVE_INFINITY,
		refetchOnWindowFocus: true,
		enabled: opts.enabled ?? true,
	});
}

export function useRecordOnboardingAction() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (action: OnboardingAction) =>
			api.post<{ status: string }>("/onboarding/actions", { action }),
		onSuccess: () => qc.invalidateQueries({ queryKey: ["onboarding", "status"] }),
		retry: 3,
	});
}

// ── Bootstrap ──────────────────────────────────────────────────────────────
//
// One round-trip on first load that returns onboarding + capabilities + vaults
// (+ billing when enabled), replacing the serial onboarding/billing/vaults
// fan-out the app used to make before becoming usable. See
// docs/context/spa-state-injection.md for why this is a fetch (the SaaS HTML is
// served by Cloudflare and can't inject per-user post-auth state at first paint).

// Resolved entitlement matrix. Every LimitKeys key: an integer cap, a boolean
// feature flag, or null (no cap / unlimited). Advisory for UX gating — the
// server still enforces every limit authoritatively.
export interface Capabilities {
	tier: Tier;
	limits: Record<string, number | boolean | null>;
	/** What each paid plan allows, for upgrade copy. Absent from an older server. */
	plan_limits?: PlanLimits;
}

export interface BootstrapPayload {
	onboarding: OnboardingStatus;
	capabilities: Capabilities;
	vaults: VaultsPayload;
	// Present only when billing is enabled (SaaS); absent on self-host.
	billing?: BillingStatus;
}

export function useCapabilities() {
	return useQuery({
		queryKey: ["capabilities"],
		// Normally read straight from the cache seeded by useAppBootstrap (staleTime
		// Infinity → no fetch). The queryFn is a fallback for any consumer that
		// mounts before the gate's bootstrap seed lands.
		queryFn: () => api.get<BootstrapPayload>("/bootstrap").then((b) => b.capabilities),
		staleTime: Number.POSITIVE_INFINITY,
	});
}

/**
 * Fetches the consolidated first-load payload and seeds the granular query
 * caches (onboarding, billing, vaults, capabilities) so the hooks that read
 * those keys resolve from cache instead of issuing their own requests. Mount
 * this at the top of the authenticated tree (the onboarding gate) so the seed
 * lands before any vault-scoped view mounts.
 */
export function useAppBootstrap() {
	const qc = useQueryClient();
	return useQuery({
		queryKey: ["bootstrap"],
		queryFn: async () => {
			const data = await api.get<BootstrapPayload>("/bootstrap");
			qc.setQueryData(["onboarding", "status"], data.onboarding);
			qc.setQueryData(["capabilities"], data.capabilities);
			qc.setQueryData(["vaults"], data.vaults);
			captureVaultListFeatures(data.vaults);
			// Runs here, not in an effect: parent effects fire AFTER their
			// children's, so a gate-level effect would land one render too late and
			// the sidebar's folder/attachment queries would already have gone out
			// under a dead vault id. See reconcileActiveVault.
			reconcileActiveVault(data.vaults.vaults);
			if (data.billing) {
				qc.setQueryData(["billing", "status"], data.billing);
			}
			return data;
		},
		staleTime: Number.POSITIVE_INFINITY,
	});
}

export function useAcceptTerms() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (body: {
			tos_version: string;
			tos_hash: string;
			privacy_version: string;
			privacy_hash: string;
		}) => api.post<{ version: string; accepted_at: string }>("/onboarding/accept-terms", body),
		// `await` is load-bearing: callers (agreement-page) navigate to /onboard
		// immediately after the mutation resolves, and OnboardRedirect reads cached
		// status to pick the next step. Without awaiting the refetch, the stale
		// `next_step: 'agreement'` bounces the user back to the same page and
		// they're forced to accept twice. invalidateQueries returns a Promise that
		// settles when active queries have refetched — await it.
		onSuccess: async () => {
			// Both settle before resolving. Accepting can provision the connector
			// vault, which a cached vault list would hide from the consent screen.
			await Promise.all([
				qc.invalidateQueries({ queryKey: ["onboarding", "status"] }),
				qc.invalidateQueries({ queryKey: ["vaults"] }),
			]);
		},
	});
}

// Partial body — the `:tools` screen POSTs `{ tools }`, the `:vault` screen
// POSTs `{ uses_obsidian }`. Either field may be present (or both, on a
// one-shot completion). Backend `set_profile/2` merges into the JSONB
// column and stamps `completed_at` once both halves have landed.
export function useSetOnboardingProfile() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (body: {
			uses_obsidian?: boolean;
			tools?: string[];
			tools_prefilled?: boolean;
			signup_source?: "plugin";
		}) => api.patch<OnboardingProfile>("/onboarding/profile", body),
		// AWAIT the invalidation so mutateAsync resolves only after
		// ['onboarding','status'] has refetched. Without the await,
		// OnboardingGate reads the still-cached next_step (e.g. "tools")
		// immediately after navigate and bounces back here. A pre-answered
		// tools step can provision the connector vault: refresh the list too.
		onSuccess: async () => {
			await Promise.all([
				qc.invalidateQueries({ queryKey: ["onboarding", "status"] }),
				qc.invalidateQueries({ queryKey: ["vaults"] }),
			]);
		},
	});
}

export type FeedbackBody =
	| {
			kind: "onboarding";
			heard_from?: string;
			use_cases?: string[];
			use_cases_detail?: string;
			heard_from_detail?: string;
			// The in-app survey saves the profile's tools in the same request.
			tools?: string[];
	  }
	| { kind: "cancel"; reason: string; detail?: string }
	| { kind: "delete_account"; reason?: string; detail?: string }
	| {
			kind: "general";
			message: string;
			category?: string;
			mood?: number;
			contact_ok: boolean;
			source: "web";
			area: string;
	  };

// User-voice answers -> backend -> PostHog (server-side, so ad blockers can't
// drop them). An onboarding submit (answer or skip) also completes the wizard's
// :about step, so it awaits the status refetch like useSetOnboardingProfile.
export function useSubmitFeedback() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (body: FeedbackBody) => api.post<{ status: "ok" }>("/feedback", body),
		onSuccess: async (_data, body) => {
			if (body.kind === "onboarding") {
				await qc.invalidateQueries({ queryKey: ["onboarding", "status"] });
			}
		},
	});
}

// API key result shape — created by useCreatePat below; kept as a named
// type because the reveal modal in settings/connections-page.tsx imports it.

export interface CreatedApiKey {
	id: string;
	name: string;
	key: string;
}

// ── Connections ─────────────────────────────────────────────

export type ConnectionKind = "obsidian" | "mcp" | "pat";

export interface Connection {
	kind: ConnectionKind;
	client_id: string | null;
	/** The grant lineage this row IS. One OAuth client can hold several grants
	 *  over different vault sets, each rendered as its own row, so `client_id`
	 *  alone cannot address the row the user clicked. Null for PATs. */
	family_id: string | null;
	key_id: string | null;
	name: string | null;
	/** The user's own name for this connection. `name` falls back through the
	 *  client's self-reported and catalog names; this is only ever theirs. */
	label: string | null;
	software_id: string | null;
	software_version: string | null;
	verified: boolean;
	logo: string | null;
	slug: string | null;
	/** Vaults this connection may reach. Null means all vaults. */
	vault_ids: string[] | null;
	/** Positional against `vault_ids`. An entry is null when the vault is gone
	 *  or outside the caller's own grant scope. */
	vault_names: (string | null)[] | null;
	/** #174 / #332: the level on each of the caller's vaults ("none"
	 *  included) and the level vaults created later get.
	 *  Absent from a backend that predates levels. */
	vault_levels?: { vault_id: string; vault_name: string | null; level: AccessLevel }[];
	new_vaults?: AccessLevel;
	scope: string | null;
	last_used_at: string | null;
	connected_at: string | null;
	first_user_agent: string | null;
	first_ip: string | null;
	/** Where this grant's authorization code was actually delivered. This, not
	 *  `redirect_uris`, decides `verified`. Null for non-OAuth connections and
	 *  for grants issued before it was recorded. */
	redirect_uri: string | null;
	/** Every redirect the client registered. Informational only: a client may
	 *  register several and pick one per authorization, so a vendor host here
	 *  proves nothing about this grant. */
	redirect_uris: string[];
	/** CIMD metadata-document URL. Present only for clients that published one;
	 *  it is the client's public identifier and the reason it can be verified
	 *  despite redirecting to loopback. */
	cimd_url: string | null;
}

export interface CapErrorBody {
	error: "connection_cap_reached";
	kind: "obsidian" | "mcp";
	current: number;
	limit: number;
	upgrade_url: string;
}

export function useConnections(opts?: { enabled?: boolean }) {
	return useQuery({
		queryKey: ["connections"],
		queryFn: () => api.get<Connection[]>("/connections"),
		enabled: opts?.enabled ?? true,
	});
}

/** `POST /connections/pat`. `vault_access`/`default_access` echo what the
 *  backend stored; absent from a backend that predates levels. */
export interface CreatedPat {
	key: string;
	id: string;
	name: string;
	vault_access?: Record<string, AccessLevel>;
	default_access?: AccessLevel;
}

export function useCreatePat() {
	const qc = useQueryClient();
	return useMutation({
		// No `vault_access`/`default_access` = a key on every vault with write
		// access, exactly as before #332.
		mutationFn: (params: {
			name: string;
			vault_access?: Record<string, AccessLevel>;
			default_access?: AccessLevel;
		}) => api.post<CreatedPat>("/connections/pat", params),
		onSuccess: () => {
			qc.invalidateQueries({ queryKey: ["connections"] });
		},
	});
}

/** Revokes one grant when `familyId` is given, otherwise the whole client.
 *  The connections list passes it so Disconnect kills only the row clicked;
 *  the cap-swap flows (ExistingConnectionsPanel, the OAuth consent page) call
 *  `api.del` without it on purpose — the cap counts clients, not grants, so a
 *  per-grant revoke would not free a slot. */
export function useRevokeOauthConnection() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: ({ clientId, familyId }: { clientId: string; familyId?: string | null }) =>
			api.del(
				familyId
					? `/connections/oauth/${clientId}?family_id=${encodeURIComponent(familyId)}`
					: `/connections/oauth/${clientId}`,
			),
		onSuccess: () => qc.invalidateQueries({ queryKey: ["connections"] }),
	});
}

/** `PATCH /connections/oauth/:client_id?family_id=` (a grant) or
 *  `PATCH /connections/pat/:id` (a key with levels). The body always says
 *  what the credential gets; the response is the updated row, swapped into
 *  the list in place. */
export function useUpdateConnectionAccess() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: ({
			connection,
			body,
		}: {
			connection: Connection;
			body: { vault_access?: Record<string, AccessLevel>; default_access: AccessLevel };
		}) =>
			api.patch<Connection>(
				connection.kind === "pat"
					? `/connections/pat/${connection.key_id}`
					: `/connections/oauth/${connection.client_id}?family_id=${encodeURIComponent(connection.family_id ?? "")}`,
				body,
			),
		onSuccess: (row) =>
			qc.setQueryData<Connection[]>(["connections"], (list) =>
				list?.map((c) =>
					c.kind === row.kind &&
					(row.kind === "pat" ? c.key_id === row.key_id : c.family_id === row.family_id)
						? row
						: c,
				),
			),
		// The change may have landed before the failure (a 404 rendering the
		// row): reload rather than keep showing the old access.
		onError: () => qc.invalidateQueries({ queryKey: ["connections"] }),
	});
}

export function useRevokeDeviceConnection() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (familyId: string) => api.del(`/connections/device/${familyId}`),
		onSuccess: () => qc.invalidateQueries({ queryKey: ["connections"] }),
	});
}

export function useRevokePat() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (id: string) => api.del(`/connections/pat/${id}`),
		onSuccess: () => {
			qc.invalidateQueries({ queryKey: ["connections"] });
		},
	});
}

// Vault types

export interface Vault {
	id: string;
	name: string;
	slug: string;
	is_default: boolean;
	created_at: string;
	deleted_at?: string | null;
	purge_at?: string | null;
	note_count?: number;
	attachment_count?: number;
	/** A note other than the seeded welcome note exists. */
	populated?: boolean;
	/** File name of the vault's index notes. Null while the server has them off. */
	index_name?: string | null;
}

// Vault hooks

export function useVaults(opts?: { enabled?: boolean }) {
	return useQuery({
		...vaultsQuery,
		select: (data: VaultsPayload) => data.vaults,
		enabled: opts?.enabled ?? true,
	});
}

/** Whether the backend stores per-vault access levels and `mcp:read`. A
 *  backend that predates them silently ignores those fields and grants full
 *  access, so no screen may offer them unless this is true. */
export function useAccessLevelsSupported(): boolean {
	return (
		useQuery({ ...vaultsQuery, select: (data: VaultsPayload) => data.access_levels === true })
			.data === true
	);
}

export function useEncryptVault() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (id: string) => api.post<{ vault: Vault }>(`/vaults/${id}/encrypt`),
		onSuccess: () => {
			qc.invalidateQueries({ queryKey: ["vaults"] });
			qc.invalidateQueries({ queryKey: ["encryption-progress"] });
		},
	});
}

export function useDeletedVaults() {
	return useQuery({
		queryKey: ["vaults", "deleted"],
		queryFn: () => api.get<{ vaults: Vault[] }>("/vaults?deleted=true"),
		select: (data) => data.vaults,
	});
}

// Vault count is an onboarding input: the backend answers `next_step: :vault`
// for an account that owns none, and OnboardingGate redirects there. That
// verdict is computed once, at bootstrap — so a user who deletes their LAST
// vault mid-session would otherwise sit in a shell with nothing to show and no
// route out, every request 404ing on `no_default_vault` until a manual reload.
// Invalidating ["bootstrap"] alongside ["vaults"] re-runs the gate.
export function useDeleteVault() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (id: string) => api.del<{ deleted: boolean }>(`/vaults/${id}`),
		onSuccess: () =>
			Promise.all([
				qc.invalidateQueries({ queryKey: ["vaults"] }),
				qc.invalidateQueries({ queryKey: ["bootstrap"] }),
			]),
	});
}

export function useRestoreVault() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (id: string) => api.post<{ vault: Vault }>(`/vaults/${id}/restore`),
		// Restoring the only vault has to flip the gate back the other way
		// (`:vault` -> `:done`), or the user is stuck on the wizard step.
		onSuccess: () =>
			Promise.all([
				qc.invalidateQueries({ queryKey: ["vaults"] }),
				qc.invalidateQueries({ queryKey: ["bootstrap"] }),
			]),
	});
}

export function usePurgeVault() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (id: string) => api.post<{ purged: boolean }>(`/vaults/${id}/purge`),
		onSuccess: () =>
			Promise.all([
				qc.invalidateQueries({ queryKey: ["vaults"] }),
				qc.invalidateQueries({ queryKey: ["bootstrap"] }),
			]),
	});
}

export function useUpdateVault() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: ({
			id,
			...attrs
		}: {
			id: string;
			name?: string;
			is_default?: boolean;
			index_name?: string;
		}) => api.patch<{ vault: Vault }>(`/vaults/${id}`, attrs),
		onSuccess: () => qc.invalidateQueries({ queryKey: ["vaults"] }),
	});
}

export function useCreateVault() {
	const qc = useQueryClient();
	return useMutation({
		// POST /vaults/register is the only create endpoint, and it is
		// idempotent by client_id: a retry after a timeout or a double submit
		// resolves to the vault the first attempt already created instead of
		// minting a second one. Callers must therefore hold `client_id` STABLE
		// across retries of one user intent — mint it when the form mounts, not
		// per submit, or the idempotency is a no-op. Responds with the vault
		// flat (plus `status`), not wrapped in `{ vault }`.
		mutationFn: (attrs: { name: string; client_id: string }) =>
			api.post<Vault>("/vaults/register", attrs),
		onSuccess: async () => {
			qc.invalidateQueries({ queryKey: ["vaults"] });
			// Backend records `first_vault_created` in Vaults.register_vault/4.
			// AWAITED: the onboarding vault step navigates to a parked OAuth
			// consent as soon as mutateAsync resolves, and consent reads
			// `gate_ok` from this cache. A stale `false` bounces the user back
			// into the wizard and they land on `/` instead of Approve.
			await qc.invalidateQueries({ queryKey: ["onboarding", "status"] });
		},
	});
}

// Inline billing mutations replacing the portal redirect — each invalidates
// /billing/status + /billing/subscription so the StatusCard reflects the
// new scheduled change immediately, before webhook sync catches up.

/**
 * Invalidate every cache derived from the user's subscription state — the
 * volatile billing slices AND the cached capability matrix (`['capabilities']`,
 * the tier+limits map seeded by bootstrap). Call after ANY subscription change
 * (checkout completed, activation push, plan change, cancel, reverse-cancel) so
 * the tier badge, caps, plan-change "current" highlight, and free-tier gates
 * all refresh together. Missing one key here is how an upgrade leaves the UI
 * stuck on the old tier until a manual refresh (#603). Returns a promise so
 * callers that need fresh data before navigating can await it.
 */
export function invalidateBillingState(qc: QueryClient) {
	return Promise.all([
		qc.invalidateQueries({ queryKey: ["billing", "status"] }),
		qc.invalidateQueries({ queryKey: ["billing", "subscription"] }),
		qc.invalidateQueries({ queryKey: ["billing", "transactions"] }),
		// Previews are priced from the plan the user is leaving. Marked stale only:
		// a refetch here would call Paddle for a panel that is about to close.
		qc.invalidateQueries({ queryKey: ["billing", "plan-change"], refetchType: "none" }),
		qc.invalidateQueries({ queryKey: ["capabilities"] }),
	]);
}

export function useCancelSubscription() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: () => api.post<Record<string, unknown>>("/billing/cancel-subscription"),
		onSuccess: () => invalidateBillingState(qc),
	});
}

export function useReverseCancel() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: () => api.post<Record<string, unknown>>("/billing/reverse-cancel"),
		onSuccess: () => invalidateBillingState(qc),
	});
}

export function useResumeSubscription() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: () => api.post<Record<string, unknown>>("/billing/resume"),
		// Settled, not success: a declined resume can still move the subscription.
		onSettled: () => invalidateBillingState(qc),
	});
}

export interface PlanChangePreview {
	new_total: number;
	immediate_charge_or_credit: number;
	next_billed_at: string;
}

export function usePlanChangePreview(targetPriceId: string | null) {
	return useQuery({
		queryKey: ["billing", "plan-change", "preview", targetPriceId],
		enabled: targetPriceId !== null,
		queryFn: () =>
			api.post<PlanChangePreview>("/billing/plan-change/preview", {
				target_price_id: targetPriceId,
			}),
		// Preview hits Paddle. Without these, every window focus/refocus
		// (alt-tab back to the picker tab) re-POSTs to Paddle. The data
		// is stable for the lifetime of the picker session — proration
		// math only changes when the user picks a different target or
		// a webhook flips their subscription (both invalidate the key).
		staleTime: 5 * 60_000,
		refetchOnWindowFocus: false,
	});
}

export function useConfirmPlanChange() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: (targetPriceId: string) =>
			api.post<Record<string, unknown>>("/billing/plan-change/confirm", {
				target_price_id: targetPriceId,
			}),
		onSuccess: () => invalidateBillingState(qc),
	});
}

// ── Tree mutations (rename / delete / duplicate) ─────────────
//
// Folder/note rename + delete on the tree. Rename endpoints return 409
// on target-exists (collision) and 404 if the source is missing — both
// surface as ApiError to the caller via api.post / api.del.
//
// Each mutation runs optimistically: `onMutate` snapshots the affected
// caches, applies the change locally so the UI updates synchronously,
// and stashes the snapshot in the mutation context. `onError` restores
// the snapshot and toasts the failure. `onSettled` invalidates the
// affected query families so the server stays the source of truth and
// out-of-band changes (Phoenix channel push, other-tab edits) get
// reconciled.

export function useRenameNote() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ renamed: boolean; old_path: string; new_path: string },
		CrdtOpError,
		{ id: string; old_path: string; new_path: string },
		TreeContext
	>({
		// Rename/move = crdt_create for a KNOWN live id at a new FREE path — the
		// backend relocates the row in place (rename-as-move, notes.ex Phase E2),
		// keeping the note_id + content. A path OCCUPIED by a different note comes
		// back as id_conflict (create_failed from older servers; `isNameTaken`).
		// Replaces POST /notes/rename.
		mutationFn: async ({ id, old_path, new_path }) => {
			await crdtCreateNote(id, new_path, { from: old_path });
			return { renamed: true, old_path, new_path };
		},
		networkMode: "always", // as in useCreateNote
		// Only the tree is patched. `useNote` reads a note's path off the tree
		// (see the overlay there), so an open editor's header flips the moment
		// the user commits and reverts with the tree if the rename is refused —
		// no second cache to write, and no second rollback to keep in step.
		onMutate: async ({ id, new_path }) => {
			const tree = await snapshotTree(qc, vaultId);
			const patched = patchTree(qc, vaultId, (prev) =>
				renameNotes(prev, [{ id, newPath: new_path }]),
			);
			return { tree, patched };
		},
		onError: (err, _vars, ctx) => {
			if (settledElsewhere(err)) {
				return;
			}
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			renameErrorToast(err, "file", t);
		},
		onSettled: () => {
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
			qc.invalidateQueries({ queryKey: ["note", vaultId] });
		},
	});
}

export function useRenameFolder() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ renamed: boolean; old_path: string; new_path: string; count: number },
		ApiError,
		{ old_path: string; new_path: string },
		TreeContext
	>({
		mutationFn: (vars) =>
			api.post<{
				renamed: boolean;
				old_path: string;
				new_path: string;
				count: number;
			}>("/folders/rename", vars),
		// Exact, not coarse. The old patch rewrote folder names and then DROPPED
		// every cached note list under the old prefix, because re-pathing notes
		// across per-folder caches was too fiddly to get right. One tree makes the
		// descendant re-path a single pass, so nothing has to be thrown away and
		// refetched on next expand.
		onMutate: async ({ old_path, new_path }) => {
			const tree = await snapshotTree(qc, vaultId);
			const patched = patchTree(qc, vaultId, (prev) =>
				renameFolders(prev, [{ oldPath: old_path, newPath: new_path }]),
			);
			// Deliberately NOT re-pathing descendants' `['note', vaultId, id]`
			// entries: there is no rollback wired for them, so an optimistic flip
			// would show an unconfirmed path if the rename fails. The settle
			// refetch below moves them once the server confirms.
			return { tree, patched };
		},
		onError: (err, { old_path, new_path }, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			// A move reaches this endpoint as a rename into another parent.
			renameErrorToast(err, "folder", t, folderOf(old_path) !== folderOf(new_path));
		},
		onSettled: () => {
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
			qc.invalidateQueries({ queryKey: ["note", vaultId] });
		},
	});
}

export function useDeleteNote() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ deleted: boolean } | undefined,
		ApiError,
		// `path` is unused now that the tree is patched by id, but callers pass it
		// and the CRDT delete signature may want it back; keep it on the contract.
		{ id: string; path: string },
		NoteBodyContext
	>({
		// Delete over the live crdt channel (replaces DELETE /notes/by-id). The ack
		// is idempotent — resolving means durably deleted (even if already gone).
		mutationFn: async (vars) => {
			await crdtDeleteNote(vars.id, deletedRows.get(vars)?.get(vars.id));
			return { deleted: true };
		},
		networkMode: "always", // as in useCreateNote
		onMutate: async (vars) => {
			const { id } = vars;
			const tree = await snapshotTree(qc, vaultId);
			rememberRows(vars, tree, [id]);
			const noteKey = ["note", vaultId, id] as const;
			await qc.cancelQueries({ queryKey: noteKey });
			const prevNote = qc.getQueryData<Note>(noteKey);

			const patched = patchTree(qc, vaultId, (prev) => removeNotes(prev, [id]));

			// invalidateQueries, not removeQueries: removeQueries destroys the
			// cached Query object outright, which orphans any CURRENTLY MOUNTED
			// useNote(id) observer (e.g. NotePage on the note you just deleted),
			// it keeps rendering the last-known content forever, because nothing
			// forces that specific observer to reconnect to a freshly-built query.
			// invalidateQueries marks the SAME Query object stale and refetches it
			// in place (default refetchType "active"), so every existing observer
			// gets the 404 and NotePage's `error` branch renders correctly instead
			// of a frozen, already-deleted note. See e2e "deleting the open note".
			qc.invalidateQueries({ queryKey: noteKey });
			return { tree, patched, noteId: id, prevNote };
		},
		onError: (err, _vars, ctx) => {
			if (!ctx || isSavedForLater(err)) {
				return;
			}
			restoreTree(qc, vaultId, ctx.tree, ctx.patched);
			if (ctx.prevNote !== undefined) {
				qc.setQueryData(["note", vaultId, ctx.noteId], ctx.prevNote);
			}
			if (!settledElsewhere(err)) {
				deleteErrorToast(err, "file", t);
			}
		},
		onSettled: () => {
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

export function useDeleteFolder() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ deleted: boolean } | undefined,
		ApiError,
		{ path: string },
		TreeContext
	>({
		// recursive=true: this hook only ever deletes a DERIVED folder (one with no
		// marker row of its own). Without it the server clears a marker that was
		// never there, deletes nothing, and the folder re-derives from the notes
		// still inside it the moment we refetch.
		mutationFn: ({ path }) =>
			api.del<{ deleted: boolean }>(`/folders/${encodePathSegments(path)}?recursive=true`),
		onMutate: async ({ path }) => {
			const tree = await snapshotTree(qc, vaultId);
			// Matches the server's cascade: descendant folders, and the notes and
			// attachments inside them, all go. Attachment-only folders included —
			// they used to survive the optimistic patch and re-derive themselves
			// from a stale attachments cache, undoing the delete on screen.
			const patched = patchTree(qc, vaultId, (prev) => removeFolders(prev, [path]));
			return { tree, patched };
		},
		onError: (err, _vars, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			deleteErrorToast(err, "folder", t);
		},
		onSettled: () => {
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

// Duplicate a note: read source content over REST, then genesis-create a
// fresh note at a caller-chosen `new_path` over the CRDT channel. The
// collision-free name is computed by the caller (see
// `viewer/tree-actions/duplicate.ts#nextCopyName`) — keeping this mutation a
// thin GET-then-crdt_create means tests don't need to reason about siblings,
// and the name policy stays in one place.
//
// Optimistic strategy: drop a placeholder NoteSummary into the new
// folder's list immediately so the row appears in the tree. The GET +
// genesis-create happens in the background; on success the placeholder is
// replaced (via onSettled refetch); on error the placeholder is pulled.

export function useDuplicateNote() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ id: string; path: string },
		ApiError | CrdtOpError,
		{ src_path: string; new_path: string },
		DuplicateNoteContext
	>({
		// Read the source over REST (reads stay REST), then genesis-create the copy
		// WITH content over the crdt channel (crdt_create + b64) — replaces the
		// second leg's POST /notes. The ok reply echoes our minted id.
		mutationFn: async ({ src_path, new_path }) => {
			const src = await api.get<Note>(`/notes/${encodePathSegments(src_path)}`);
			const id = await withVault(vaultId, () =>
				crdtCreateNoteWithContent(uuid7(), new_path, src.content ?? ""),
			);
			return { id, path: new_path };
		},
		onMutate: async ({ new_path }) => {
			const tree = await snapshotTree(qc, vaultId);
			// Placeholder id — the real one arrives with the crdt_create reply.
			// `optimistic-` prefix avoids collisions with real backend uuids;
			// onSuccess swaps it for the server-assigned id.
			const placeholderId = `optimistic-${randomUuid()}`;
			const now = new Date().toISOString();
			const patched = patchTree(qc, vaultId, (prev) =>
				upsertNote(prev, {
					id: placeholderId,
					path: new_path,
					pending: true,
					created_at: now,
					updated_at: now,
				}),
			);
			return { tree, patched, placeholderId };
		},
		onSuccess: (data, _vars, ctx) => {
			if (!(ctx && data.id)) {
				return;
			}
			// Swap placeholder id → the minted id so a tree consumer keying on
			// `n.id` transitions smoothly (the settle refetch also runs; the swap
			// avoids a momentary "missing note" flash).
			const now = new Date().toISOString();
			patchTree(qc, vaultId, (prev) =>
				upsertNote(removeNotes(prev, [ctx.placeholderId]), {
					id: data.id,
					path: data.path,
					created_at: now,
					updated_at: now,
				}),
			);
		},
		onError: (err, _vars, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			const conflict = (err instanceof ApiError && err.status === 409) || isNameTaken(err);
			if (conflict) {
				notify.error(t("A note with that name already exists."));
			} else if (!joinRefused(err, t)) {
				notify.error(t("Failed to duplicate."));
			}
		},
		onSettled: () => {
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

// ── Batch mutations (tree multi-select — Task 19) ─────────────
//
// Four hooks fronting `/api/{notes,folders}/batch-{delete,move}`. The
// backend treats every batch atomically (all-or-nothing); the
// `X-Idempotency-Key` header is REQUIRED by the IdempotencyKey plug
// installed in Tasks 7/8 — a missing or replay-on-different-body header
// produces a 4xx the user shouldn't ever see.
//
// Optimistic strategy mirrors the per-row mutations above: snapshot
// `['vault-tree', vaultId]`, patch it, restore it on error, and stale it on
// settle so the server reconciles authoritative state.
//
// `['folderNotes', vaultId, folder]` is invalidated alongside. It is NOT a
// view of the tree — `/folders/list` is its own endpoint feeding the dashboard
// folder-browse screen, which renders tags the tree payload doesn't carry.

export function useBatchDeleteNotes() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<{ deleted: number }, ApiError, { ids: string[] }, TreeContext>({
		// No batch crdt op — one crdt_delete per id (replaces POST
		// /notes/batch-delete). The Promise.all only enqueues: the op queue
		// sends one at a time and retries a busy / rate_limited reply on
		// backoff (op-queue-controller.test.ts). ponytail: N round trips + non-atomic — a
		// mid-batch reject fails the whole Promise.all → onError rollback; the
		// onSettled invalidation reconciles server truth on BOTH paths (a partial
		// failure leaves some ids deleted while onError restores every row).
		// Fine for typical multi-selects; add a server batch op if very large
		// selections appear.
		mutationKey: [TREE_WRITE_KEY, vaultId],
		meta: {
			rebase: (prev: VaultTree, v: { ids: string[] }) => removeNotes(prev, v.ids),
		} satisfies TreeWriteMeta,
		mutationFn: async (vars) => {
			const rows = deletedRows.get(vars);
			await allOfBatch(vars.ids.map((id) => crdtDeleteNote(id, rows?.get(id))));
			return { deleted: vars.ids.length };
		},
		networkMode: "always", // as in useCreateNote
		onMutate: async (vars) => {
			const { ids } = vars;
			const tree = await snapshotTree(qc, vaultId);
			rememberRows(vars, tree, ids);
			const patched = patchTree(qc, vaultId, (prev) => removeNotes(prev, ids));
			// invalidateQueries, not removeQueries: removeQueries destroys the
			// cached Query object outright, which orphans any CURRENTLY MOUNTED
			// useNote(id) observer (e.g. NotePage on the note you just deleted) —
			// it keeps rendering the last-known content forever. See the same note
			// in useDeleteNote, and the e2e "deleting the open note".
			for (const id of ids) {
				qc.invalidateQueries({ queryKey: ["note", vaultId, id] });
			}
			return { tree, patched };
		},
		onError: (err, _vars, ctx) => {
			if (isSavedForLater(err)) {
				return;
			}
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched, err);
			if (!(settledElsewhere(err) || joinRefused(err, t))) {
				notify.error(t("Batch delete failed."));
			}
		},
		onSettled: () => {
			// Reconcile after success AND partial failure — Promise.all is not
			// atomic, so onError's full restore can resurrect already-deleted rows.
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

export function useBatchMoveNotes() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ moved: number },
		CrdtOpError,
		{ ids: string[]; target_folder: string; paths?: Record<string, string> },
		TreeContext
	>({
		mutationKey: [TREE_WRITE_KEY, vaultId],
		meta: {
			rebase: (prev: VaultTree, v: { ids: string[]; target_folder: string }) =>
				moveNotes(prev, v.ids, v.target_folder),
		} satisfies TreeWriteMeta,
		// Move = one crdt_create per id at `target_folder/<current basename>` (the
		// rename-as-move relocate). `paths` (id → current path) MUST be resolved by
		// the caller BEFORE the optimistic onMutate re-paths the tree — resolving
		// from the cache here would read the already-moved path. No batch op —
		// concurrent, non-atomic; a reject rolls back the whole optimistic move.
		// Replaces POST /notes/batch-move.
		mutationFn: async ({ ids, target_folder, paths = {} }) => {
			await allOfBatch(
				ids.map((id) => {
					const cur = paths[id];
					if (cur === undefined) {
						return Promise.resolve();
					}
					return crdtCreateNote(id, joinPath(target_folder, baseOf(cur)), { from: cur });
				}),
			);
			return { moved: ids.length };
		},
		networkMode: "always", // as in useCreateNote
		// Folder counts follow automatically: they are recomputed from the notes
		// in the tree, so the source decrement and destination bump that used to
		// be hand-written (and keyed by name, because a derived folder's raw row
		// had a null id) no longer exist.
		onMutate: async ({ ids, target_folder }) => {
			const tree = await snapshotTree(qc, vaultId);
			const patched = patchTree(qc, vaultId, (prev) => moveNotes(prev, ids, target_folder));
			// Deliberately NOT re-pathing the moved notes' `['note', vaultId, id]`
			// caches: no rollback is wired for them, so an optimistic flip would
			// show an unconfirmed path if the move fails. The settle refetch
			// re-paths them once the server confirms.
			return { tree, patched };
		},
		onError: (err, _vars, ctx) => {
			if (settledElsewhere(err)) {
				return;
			}
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched, err);
			if (!joinRefused(err, t)) {
				notify.error(t("Batch move failed."));
			}
		},
		onSettled: () => {
			// crdt_create per id is non-atomic (Promise.all): a mid-batch reject
			// leaves some ids moved server-side while onError restores every row,
			// so reconcile must run on both paths.
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
			qc.invalidateQueries({ queryKey: ["note", vaultId] });
		},
	});
}

export function useBatchDeleteFolders() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<{ deleted: number }, ApiError, { ids: string[] }, TreeContext>({
		mutationFn: ({ ids }) =>
			api.post<{ deleted: number }>("/folders/batch-delete", { ids }, idempotencyHeaders()),
		onMutate: async ({ ids }) => {
			const tree = await snapshotTree(qc, vaultId);
			// No descendant collection: `removeFolders` matches by path prefix, so
			// the server's cascade and ours agree without walking a parent_id
			// chain through rows whose ids are half null.
			const patched = patchTree(qc, vaultId, (prev) =>
				removeFolders(prev, folderPathsForIds(tree, ids)),
			);
			return { tree, patched };
		},
		onError: (err, _vars, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			if (!joinRefused(err, t)) {
				notify.error(t("Batch delete failed."));
			}
		},
		onSettled: () => {
			// Reconcile on both paths: a lost ack (server committed, client saw a
			// network error) or a non-transactional partial delete would otherwise
			// leave onError's restore showing folders the server actually dropped.
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

export function useBatchMoveFolders() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ moved: number },
		ApiError,
		{ ids: string[]; target_parent: string },
		TreeContext
	>({
		mutationFn: ({ ids, target_parent }) =>
			api.post<{ moved: number }>(
				"/folders/batch-move",
				// Move by PATH (target_parent) so a derived parent with no marker works.
				{ ids, target_parent },
				idempotencyHeaders(),
			),
		onMutate: async ({ ids, target_parent }) => {
			const tree = await snapshotTree(qc, vaultId);
			const sources = folderPathsForIds(tree, ids);
			// Cycle defense by path: the target is one of the moved folders or
			// sits under one. Skip the optimistic patch and let the server reject
			// (it has the authoritative check). Frontend silence beats lying.
			if (sources.some((src) => isUnder(target_parent, src))) {
				// Nothing patched, so nothing to roll back — `restoreTree` reads the
				// undefined `patched` as exactly that and leaves the cache alone.
				return { tree, patched: undefined };
			}
			const patched = patchTree(qc, vaultId, (prev) => moveFolders(prev, sources, target_parent));
			return { tree, patched };
		},
		onError: (err, _vars, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			if (!joinRefused(err, t)) {
				notify.error(t("Batch move failed."));
			}
		},
		onSettled: () => {
			// Reconcile on both paths: a lost ack (server committed, client saw a
			// network error) leaves onError's restore showing folders the server
			// actually moved until an unrelated refetch.
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

// Attachment rename/move/delete patch the tree up front, like notes: the
// page, tree and pickers all read it, so the change shows on commit and rolls
// back if the server refuses.
export function useRenameAttachment() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ renamed: boolean; old_path: string; new_path: string },
		ApiError,
		{ old_path: string; new_path: string },
		TreeContext
	>({
		mutationFn: (vars) =>
			api.post<{ renamed: boolean; old_path: string; new_path: string }>(
				"/attachments/rename",
				vars,
			),
		onMutate: async ({ old_path, new_path }) => {
			const tree = await snapshotTree(qc, vaultId);
			const patched = patchTree(qc, vaultId, (prev) =>
				moveAttachments(prev, [{ oldPath: old_path, newPath: new_path }]),
			);
			return { tree, patched };
		},
		onError: (err, _vars, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			renameErrorToast(err, "attachment", t);
		},
		onSettled: () => {
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
	});
}

export function useBatchMoveAttachments() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<
		{ moved: number },
		ApiError,
		{ paths: string[]; target_folder: string },
		TreeContext
	>({
		mutationFn: ({ paths, target_folder }) =>
			api.post<{ moved: number }>(
				"/attachments/batch-move",
				{ paths, target_folder },
				idempotencyHeaders(),
			),
		onMutate: async ({ paths, target_folder }) => {
			const tree = await snapshotTree(qc, vaultId);
			const patched = patchTree(qc, vaultId, (prev) =>
				moveAttachments(
					prev,
					paths.map((p) => ({ oldPath: p, newPath: joinPath(target_folder, baseOf(p)) })),
				),
			);
			return { tree, patched };
		},
		onSettled: () => {
			// Reconcile on both paths: a lost ack (server committed, client saw a
			// network error) leaves the attachments shown at their old paths until
			// an unrelated refetch.
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
		// Batch moves are fire-and-forget (.mutate, no caller .catch) — surface
		// failures here, matching the note/folder batch hooks.
		onError: (err, { paths, target_folder }, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			if (joinRefused(err, t)) {
				return;
			}
			// 409: a file of that name is already in the target. The server refuses
			// the whole batch (nothing moves), like Obsidian's "Destination file
			// already exists", so say which name when there is only one.
			if (err instanceof ApiError && err.status === 409) {
				const [only] = paths;
				notify.error(
					paths.length === 1 && only
						? t("{folder} already has a file named {name}.", {
								folder: target_folder || t("Vault root"),
								name: baseOf(only),
							})
						: t("Nothing was moved: a file with the same name is already there."),
				);
				return;
			}
			notify.error(t("Batch move failed."));
		},
	});
}

export function useBatchDeleteAttachments() {
	const { t } = useT();
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useVaultMutation<{ deleted: number }, ApiError, { paths: string[] }, TreeContext>({
		mutationFn: ({ paths }) =>
			api.post<{ deleted: number }>("/attachments/batch-delete", { paths }, idempotencyHeaders()),
		onMutate: async ({ paths }) => {
			const tree = await snapshotTree(qc, vaultId);
			const patched = patchTree(qc, vaultId, (prev) => removeAttachments(prev, paths));
			return { tree, patched };
		},
		onSettled: () => {
			// Reconcile on both paths: a lost ack (server committed, client saw a
			// network error) must not leave the tree showing the restored rows.
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
		},
		onError: (err, _vars, ctx) => {
			restoreTree(qc, vaultId, ctx?.tree, ctx?.patched);
			if (!joinRefused(err, t)) {
				notify.error(t("Batch delete failed."));
			}
		},
	});
}

// `/folders/list` returns one page (500 notes by default, ordered by id) and a
// `next_cursor` until the last. Follow it so a big folder still shows every
// note, then restore the title order the server used to return in one piece.
// The bounds are a tripwire for a server bug (a repeated cursor would loop
// forever): 7.4k notes, the largest folder, is 15 pages.
export async function fetchAllFolderNotes(
	folder: string,
	signal?: AbortSignal,
): Promise<{ notes: NoteSummary[] }> {
	const MAX_FOLDER_NOTE_PAGES = 100;
	const base = `/folders/list?folder=${encodeURIComponent(folder)}`;
	const notes: NoteSummary[] = [];
	const seen = new Set<string>();
	let cursor: string | null = null;
	for (let pages = 0; pages < MAX_FOLDER_NOTE_PAGES; pages++) {
		const url: string = cursor ? `${base}&cursor=${encodeURIComponent(cursor)}` : base;
		const page: { notes: NoteSummary[]; next_cursor?: string | null } = await api.get(url, {
			signal,
		});
		notes.push(...page.notes);
		cursor = page.next_cursor ?? null;
		if (!cursor) {
			notes.sort((a, b) => (a.title < b.title ? -1 : a.title > b.title ? 1 : 0));
			return { notes };
		}
		if (seen.has(cursor)) {
			throw new Error("folder listing repeated a cursor");
		}
		seen.add(cursor);
	}
	throw new Error(`folder listing exceeded ${MAX_FOLDER_NOTE_PAGES} pages`);
}
