import { useRef, useState } from "react";
import { useUploadAttachment } from "@/api/queries";
import { useUpgradeDialog } from "@/billing/upgrade-dialog-provider";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogTitle } from "@/components/ui/dialog";
import { ScrollArea } from "@/components/ui/scroll-area";
import { UploadRow } from "@/components/upload-row";
import { useConfig } from "@/config-context";
import { useT } from "@/i18n/locale-provider";
import type { Translate } from "@/i18n/translate";
import type { UIText } from "@/i18n/ui-text";
import { intlLocale } from "@/lib/intl-locale";
import { cn } from "@/lib/utils";
import { formatBytes } from "../attachment-preview";
import { FolderPicker } from "./folder-picker";
import { type UploadFailure, uploadFailure } from "./upload-failure";
import { claimUploadPath, withoutBlocked } from "./upload-files";

// "waiting" = the upload layer is backing off before a retry; not a failure.
type RowStatus = "pending" | "uploading" | "waiting" | "done" | "error";
interface Row {
	file: File;
	status: RowStatus;
	error?: UploadFailure;
	/** 0-100 for a parts upload; undefined = indeterminate (single request). */
	pct?: number;
	/** Vault path claimed on the first attempt; cleared if the folder changes. */
	path?: string;
}

// Stable default, so an omitted prop is not a new array every render.
const NO_ATTACHMENTS: readonly { path: string }[] = [];

interface Props {
	initialFiles: File[];
	/** The vault the files were picked for; the active one if absent. */
	vaultId?: string | null;
	/** `accountSignal()` of when they were picked. */
	signal?: AbortSignal;
	/** Refuses files that cannot upload (executables, over a plan limit), and says why. */
	screenFiles?: (files: File[]) => File[];
	/** The vault's attachments, so a new upload never takes an existing name. */
	existing?: readonly { path: string }[];
	folders: { name: string }[];
	// Pre-selected destination (e.g. the folder the user is browsing); '' = root.
	defaultFolder?: string;
	onClose: () => void;
}

function statusText(row: Row, t: Translate): UIText | "" {
	switch (row.status) {
		case "error":
			return row.error?.text ?? "";
		case "uploading":
			return t("Uploading…");
		case "waiting":
			return t("Waiting to retry");
		case "done":
			return t("Done");
		default:
			return "";
	}
}

const ROW_LOOK = {
	pending: "waiting",
	uploading: "active",
	waiting: "active",
	done: "done",
	error: "failed",
} as const;

const patch = (rows: Row[], i: number, next: Partial<Row>): Row[] =>
	rows.map((row, idx) => (idx === i ? { ...row, ...next } : row));

export function AttachmentUploadDialog({
	initialFiles,
	vaultId,
	signal,
	existing = NO_ATTACHMENTS,
	screenFiles,
	folders,
	defaultFolder,
	onClose,
}: Props) {
	const { t, renderedLocale } = useT();
	const size = (file: File) => formatBytes(file.size, intlLocale(renderedLocale));
	const [rows, setRows] = useState<Row[]>(() =>
		initialFiles.map((file): Row => ({ file, status: "pending" })),
	);
	const [folder, setFolderState] = useState(defaultFolder ?? ""); // '' = vault root
	// A new destination drops any path claimed for the old one.
	const setFolder = (next: string) => {
		setFolderState(next);
		setRows((r) => r.map((row) => (row.status === "done" ? row : { ...row, path: undefined })));
	};
	const [busy, setBusy] = useState(false);
	const addRef = useRef<HTMLInputElement>(null);
	const upload = useUploadAttachment();
	const { billingEnabled } = useConfig();
	const { showUpgrade } = useUpgradeDialog();

	async function uploadRow(i: number) {
		const row = rows[i];
		if (!row || row.status === "done") {
			return;
		}
		// Claimed once: a retry reuses it, so a failed first attempt that did land
		// on the server is replaced rather than duplicated under a second name.
		const path = row.path ?? claimUploadPath(existing, folder, row.file.name);
		setRows((r) => patch(r, i, { status: "uploading", error: undefined, pct: undefined, path }));
		try {
			await upload.mutateAsync({
				path,
				file: row.file,
				vaultId,
				signal,
				onProgress: (done, total) =>
					setRows((r) =>
						patch(r, i, { status: "uploading", pct: Math.floor((done / total) * 100) }),
					),
				onRetry: () => setRows((r) => patch(r, i, { status: "waiting" })),
			});
			setRows((r) => patch(r, i, { status: "done", pct: undefined }));
		} catch (err) {
			setRows((r) =>
				patch(r, i, { status: "error", error: uploadFailure(err, t), pct: undefined }),
			);
		}
	}

	async function commit() {
		setBusy(true);
		// Each file uploads independently so one failure never aborts the rest
		// (partial success is first-class).
		try {
			for (const i of rows.keys()) {
				await uploadRow(i);
			}
		} finally {
			// setBusy in finally so it always runs even if a mid-loop upload throws.
			setBusy(false);
		}
	}

	async function retryRow(i: number) {
		setBusy(true);
		try {
			await uploadRow(i);
		} finally {
			setBusy(false);
		}
	}

	function addFiles(picked: FileList | null) {
		const files = Array.from(picked ?? []);
		const more = screenFiles ? screenFiles(files) : withoutBlocked(files, t);
		if (more.length > 0) {
			setRows((r) => [...r, ...more.map((file): Row => ({ file, status: "pending" }))]);
		}
	}

	const allDone = rows.length > 0 && rows.every((r) => r.status === "done");

	return (
		<Dialog open onOpenChange={(open) => !open && onClose()}>
			<DialogContent
				aria-describedby={undefined}
				showCloseButton={false}
				className={cn(
					"flex max-w-xl flex-col gap-0 p-0 sm:max-w-xl",
					// Tall only when there is a folder list to scroll.
					folders.length > 0 && "h-[min(36rem,85vh)]",
				)}
			>
				<header className="flex items-center justify-between border-border border-b px-4 py-3">
					<DialogTitle className="text-sm">{t("Upload attachments")}</DialogTitle>
					<Button variant="ghost" size="sm" onClick={onClose}>
						{t("Close")}
					</Button>
				</header>

				<section className="flex min-h-0 flex-1 flex-col px-4 py-3">
					<h3 className="mb-2 font-semibold text-base text-foreground">
						{t("Destination folder")}
					</h3>
					{folders.length > 0 ? (
						<FolderPicker
							folders={folders.map((f) => f.name)}
							value={folder}
							onChange={setFolder}
							className="flex-1"
						/>
					) : (
						<p className="text-muted-foreground text-sm">
							{t("No folders yet. Files go to the top of your vault.")}
						</p>
					)}
				</section>

				<ScrollArea className="shrink-0 border-border border-t" viewportClassName="max-h-52">
					<ul className="divide-y divide-border/50 px-4">
						{rows.map((row, i) => (
							<UploadRow
								key={`${row.file.name}-${row.file.size}-${row.file.lastModified}`}
								file={row.file}
								detail={
									row.status === "pending"
										? t("{size} · {type}", {
												size: size(row.file),
												type: row.file.type || t("unknown"),
											})
										: size(row.file)
								}
								status={statusText(row, t)}
								state={ROW_LOOK[row.status]}
								pct={row.pct}
							>
								{row.status === "error" &&
								row.error?.upgradeReason !== undefined &&
								billingEnabled ? (
									<Button
										variant="link"
										size="sm"
										onClick={() => showUpgrade(row.error?.upgradeReason ?? "")}
									>
										{t("Upgrade")}
									</Button>
								) : null}
								{row.status === "error" && row.error?.retry ? (
									<Button variant="link" size="sm" disabled={busy} onClick={() => retryRow(i)}>
										{t("Try again")}
									</Button>
								) : null}
							</UploadRow>
						))}
					</ul>
				</ScrollArea>

				<footer className="flex items-center justify-end gap-2 border-border border-t px-4 py-3">
					<input
						ref={addRef}
						type="file"
						multiple
						hidden
						onChange={(e) => {
							addFiles(e.target.files);
							e.target.value = "";
						}}
					/>
					<Button variant="outline" onClick={() => addRef.current?.click()} disabled={busy}>
						{t("Upload more")}
					</Button>
					{allDone ? (
						<Button onClick={onClose}>{t("Done")}</Button>
					) : (
						<Button onClick={commit} disabled={busy || rows.length === 0}>
							{t("Upload")}
						</Button>
					)}
				</footer>
			</DialogContent>
		</Dialog>
	);
}
