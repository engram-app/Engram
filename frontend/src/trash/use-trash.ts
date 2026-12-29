import {
	type InfiniteData,
	type QueryClient,
	useInfiniteQuery,
	useMutation,
	useQueryClient,
} from "@tanstack/react-query";
import { useActiveVaultId } from "@/api/active-vault";
import { api } from "@/api/client";
import { invalidateVaultTree } from "@/api/queries";
import { withVault } from "@/api/request-vault";

/** How often the list is read again while the server empties the trash. */
const EMPTYING_POLL_MS = 3000;

/** Drops an item from the list at once; a re-read confirms it. */
function dropItem(qc: QueryClient, vaultId: string | null, id: string) {
	qc.setQueryData<InfiniteData<TrashPageData>>(["trash", vaultId], (prev) =>
		prev
			? {
					...prev,
					pages: prev.pages.map((page) => ({
						...page,
						items: page.items.filter((item) => item.id !== id),
					})),
				}
			: prev,
	);
}

export interface TrashPageData {
	items: TrashItem[];
	/** Days a deleted note stays restorable on this plan. */
	retention_days: number;
	/** An "Empty trash" is still at work on the server. */
	emptying: boolean;
	/** The last "Empty trash" gave up. What it left may not be listed. */
	empty_failed: boolean;
	next_cursor: string | null;
}

export interface TrashItem {
	id: string;
	kind: "note" | "attachment";
	/** Where a restore puts it back; null when the item cannot be read. */
	path: string | null;
	readable: boolean;
	deleted_at: string;
	expires_at: string;
}

/** The active vault's deleted notes and attachments, newest first. */
export function useTrash() {
	const vaultId = useActiveVaultId();
	return useInfiniteQuery({
		queryKey: ["trash", vaultId],
		queryFn: ({ pageParam }) =>
			api.get<TrashPageData>(
				pageParam ? `/trash?cursor=${encodeURIComponent(pageParam)}` : "/trash",
			),
		initialPageParam: "",
		getNextPageParam: (last) => last.next_cursor,
		// Deletes reach the server from everywhere; a cached list may be old.
		refetchOnMount: "always",
		refetchInterval: ({ state }) => (state.data?.pages[0]?.emptying ? EMPTYING_POLL_MS : false),
	});
}

export function useRestoreTrashItem() {
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useMutation({
		mutationFn: ({ kind, id }: TrashItem) =>
			withVault(vaultId, () => api.post<{ path: string }>(`/trash/${kind}/${id}/restore`)),
		onSuccess: (_data, { id }) => {
			dropItem(qc, vaultId, id);
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
			qc.invalidateQueries({ queryKey: ["note", vaultId] });
		},
		onError: () => {
			qc.invalidateQueries({ queryKey: ["trash", vaultId] });
		},
	});
}

/** Erases one item for good. */
export function useEraseTrashItem() {
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useMutation({
		mutationFn: ({ kind, id }: TrashItem) =>
			withVault(vaultId, () => api.del(`/trash/${kind}/${id}`)),
		onSuccess: (_data, { id }) => dropItem(qc, vaultId, id),
		onError: () => {
			qc.invalidateQueries({ queryKey: ["trash", vaultId] });
		},
	});
}

/** Starts erasing everything in the trash. Answers the moment it covers:
 *  only items deleted before `before` go. */
export function useEmptyTrash() {
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	const queryKey = ["trash", vaultId];
	return useMutation({
		mutationFn: () => withVault(vaultId, () => api.post<{ before: string }>("/trash/empty")),
		onSuccess: async () => {
			// A read from before the request would say it is not running.
			await qc.cancelQueries({ queryKey });
			// The first page only: the poll reads every loaded page again.
			qc.setQueryData<InfiniteData<TrashPageData>>(queryKey, (prev) =>
				prev
					? {
							pages: prev.pages.slice(0, 1).map((page) => ({ ...page, emptying: true })),
							pageParams: prev.pageParams.slice(0, 1),
						}
					: prev,
			);
			qc.invalidateQueries({ queryKey });
		},
	});
}
