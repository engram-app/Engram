import {
	type InfiniteData,
	useInfiniteQuery,
	useMutation,
	useQueryClient,
} from "@tanstack/react-query";
import { useActiveVaultId } from "@/api/active-vault";
import { api } from "@/api/client";
import { invalidateVaultTree } from "@/api/queries";
import { withVault } from "@/api/request-vault";

export interface TrashPageData {
	items: TrashItem[];
	/** Days a deleted note stays restorable on this plan. */
	retention_days: number;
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
	});
}

export function useRestoreTrashItem() {
	const qc = useQueryClient();
	const vaultId = useActiveVaultId();
	return useMutation({
		mutationFn: ({ kind, id }: TrashItem) =>
			withVault(vaultId, () => api.post<{ path: string }>(`/trash/${kind}/${id}/restore`)),
		onSuccess: (_data, { id }) => {
			// Gone from the list at once; the re-reads below confirm it.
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
			invalidateVaultTree(qc, vaultId);
			qc.invalidateQueries({ queryKey: ["folderNotes", vaultId] });
			qc.invalidateQueries({ queryKey: ["note", vaultId] });
		},
		onError: () => {
			qc.invalidateQueries({ queryKey: ["trash", vaultId] });
		},
	});
}
