import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { saveBlob } from "@/lib/save-blob";
import { api } from "./client";

interface ExportArchive {
	part: number;
	vault_name: string | null;
	size_bytes: number;
	/** Items left out or incomplete, listed in the zip's EXPORT-WARNINGS.txt. */
	warnings: number;
}

interface AccountExport {
	id: string;
	status: "pending" | "running" | "ready" | "failed" | "expired";
	requested_at: string;
	expires_at: string | null;
	size_bytes: number | null;
	/** Why it failed, when there is more to say than that it did. */
	error: "too_large" | null;
	archives: ExportArchive[];
}

interface AccountExports {
	enabled: boolean;
	exports: AccountExport[];
	blocked: "already_running" | "lifetime_exceeded" | "rate_exceeded" | "too_large" | null;
	retry_at: string | null;
}

const KEY = ["account-exports"];
const PATH = "/account/exports";
const POLL_MS = 5000;

export function isExportActive(e: AccountExport | undefined): boolean {
	return e?.status === "pending" || e?.status === "running";
}

export function useAccountExports() {
	return useQuery({
		queryKey: KEY,
		queryFn: () => api.get<AccountExports>(PATH),
		refetchInterval: (query) => (isExportActive(query.state.data?.exports[0]) ? POLL_MS : false),
	});
}

export function useRequestExport() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: () => api.post<AccountExports>(PATH),
		onSuccess: (data) => qc.setQueryData(KEY, data),
		// Refused: what is on screen is out of date.
		onError: () => qc.invalidateQueries({ queryKey: KEY }),
	});
}

/** Saves one archive. The link works for a few minutes, so it is asked for per
 *  click. A server whose storage the browser cannot reach sends the zip itself. */
export function useDownloadExport() {
	const qc = useQueryClient();
	return useMutation({
		mutationFn: async ({ id, part }: { id: string; part: number }) => {
			const base = `${PATH}/${id}/parts/${part}`;
			const { url } = await api.post<{ url: string | null }>(`${base}/download`);
			if (url) {
				// Served as an attachment: the page stays where it is.
				window.location.assign(url);
				return;
			}
			saveBlob(await api.getBlob(`${base}/file`), `engram-export-${part}.zip`);
		},
		// Refused: it may have expired since the list was read.
		onError: () => qc.invalidateQueries({ queryKey: KEY }),
	});
}

export type { AccountExport, AccountExports };
