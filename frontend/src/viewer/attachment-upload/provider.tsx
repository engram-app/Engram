import { createContext, useCallback, useContext, useEffect, useRef, useState } from "react";
import { accountSignal } from "@/api/account-work";
import { useActiveVaultId } from "@/api/active-vault";
import {
	useAttachments,
	useCapabilities,
	useFolders,
	useTreeIsOld,
	useUploadAttachment,
} from "@/api/queries";
import { requestVaultId } from "@/api/request-vault";
import { useConfig } from "@/config-context";
import { useStableT } from "@/i18n/locale-provider";
import { notify } from "@/lib/notify";
import { AttachmentUploadDialog } from "./upload-dialog";
import { announceUploads, uploadFilesTo, withoutBlocked } from "./upload-files";
import { UploadLimitDialog } from "./upload-limit-dialog";
import { type Screened, screenUploads, type UploadLimits } from "./upload-limits";

interface UploadApi {
	// The Upload button's path: opens the OS picker, then the dialog to choose a
	// destination. defaultFolder pre-selects it (e.g. the folder the user is
	// browsing); omit for vault root.
	openUpload: (files?: File[], defaultFolder?: string) => void;
	// The drop path: upload straight into `folder` ("" = root), no dialog.
	uploadFiles: (files: File[], folder: string) => Promise<void>;
}

const Ctx = createContext<UploadApi | null>(null);

function hasFiles(e: DragEvent): boolean {
	return Array.from(e.dataTransfer?.types ?? []).includes("Files");
}

// Elements that take file drops themselves (the note text, the file tree). Mark
// one with `data-file-drop`.
function overFileDropTarget(e: DragEvent): boolean {
	return e.target instanceof Element && e.target.closest("[data-file-drop]") !== null;
}

function partition<T>(items: T[], keep: (item: T) => boolean): [T[], T[]] {
	return [items.filter(keep), items.filter((item) => !keep(item))];
}

export function useAttachmentUpload(): UploadApi {
	const v = useContext(Ctx);
	if (!v) {
		throw new Error("useAttachmentUpload must be used within AttachmentUploadProvider");
	}
	return v;
}

/** `uploadFiles` for drop targets, or null outside the provider (unit tests). */
export function useFileDropUpload(): UploadApi["uploadFiles"] | null {
	return useContext(Ctx)?.uploadFiles ?? null;
}

export function AttachmentUploadProvider({ children }: { children: React.ReactNode }) {
	const { t, tn } = useStableT();
	// The files in the dialog, and the vault and account they were picked for; null = closed.
	const [picked, setPicked] = useState<{
		files: File[];
		vaultId: string | null;
		signal: AbortSignal;
	} | null>(null);
	const [pendingFolder, setPendingFolder] = useState(""); // default dest for the next dialog
	const pickerRef = useRef<HTMLInputElement>(null);
	const activeVaultId = useActiveVaultId();
	const listVaultId = picked?.vaultId ?? activeVaultId;
	const folders = useFolders(listVaultId).data ?? [];
	const attachmentsQuery = useAttachments(listVaultId);
	// Last visit's copy does not count: a file added elsewhere since is not in it.
	const listIsOld = useTreeIsOld(listVaultId);
	const attachments = listIsOld ? undefined : attachmentsQuery.data;
	const upload = useUploadAttachment();
	const capabilities = useCapabilities().data;
	const { billingEnabled } = useConfig();
	// Files refused for size or storage before any upload; non-null = dialog open.
	const [refused, setRefused] = useState<Screened | null>(null);

	const cap = (key: string): number | null => {
		const v = capabilities?.limits[key];
		return typeof v === "number" ? v : null;
	};
	const limits: UploadLimits = {
		maxFileBytes: cap("max_file_bytes"),
		storageCap: cap("attachment_bytes_cap"),
		usedBytes: (attachments ?? []).reduce((sum, a) => sum + (a.size_bytes ?? 0), 0),
	};
	const limitsRef = useRef(limits);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. The screening callback reads current limits without changing identity each render.
	limitsRef.current = limits;

	// New paths are claimed against the vault's attachments, and storage is
	// screened against their sizes. Before the list loads (first paint, a vault
	// switch) it reads as empty: a claim would take an existing name and the
	// server's upsert by path would silently replace that file. So every entry
	// point waits here first.
	const attachmentsRef = useRef(attachments);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. A deferred upload must claim against the list as it is once loaded, not as it was when the files arrived.
	attachmentsRef.current = attachments;
	const retryFailedList = attachmentsQuery.isError
		? () => {
				attachmentsQuery.refetch({ cancelRefetch: false }).catch(() => undefined);
			}
		: null;
	const retryFailedListRef = useRef(retryFailedList);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Read together with attachmentsRef, so both describe the same render.
	retryFailedListRef.current = retryFailedList;
	const listVaultRef = useRef(listVaultId);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Read together with attachmentsRef, so both describe the same render.
	listVaultRef.current = listVaultId;
	const waiters = useRef<{ vaultId: string | null; run: () => void; fail: () => void }[]>([]);
	useEffect(() => {
		// Files for a vault that is no longer open: its list will not come.
		const [here, gone] = partition(waiters.current.splice(0), (w) => w.vaultId === listVaultId);
		waiters.current = here;
		for (const w of gone) {
			w.fail();
		}
		if (attachments) {
			for (const w of waiters.current.splice(0)) {
				w.run();
			}
		} else if (attachmentsQuery.isError) {
			for (const w of waiters.current.splice(0)) {
				w.fail();
			}
		}
	}, [attachments, attachmentsQuery.isError, listVaultId]);
	// Runs `run` now if the list is in, else once it loads. A list that fails to
	// load uploads nothing, and says so rather than leaving the files hanging.
	const whenListLoaded = useCallback(
		(run: () => void, fail: () => void = () => undefined) => {
			const vaultId = requestVaultId();
			const refuse = () => {
				notify.error(t("Couldn't check your vault's files, so nothing was uploaded. Try again."));
				fail();
			};
			if (vaultId !== listVaultRef.current) {
				// The dialog is still open for another vault. Its list would call a
				// name free that is taken in this one, and the upload would replace it.
				refuse();
			} else if (attachmentsRef.current) {
				run();
			} else if (retryFailedListRef.current) {
				// Already failed: nothing would wake a waiter. Read again for the next try.
				retryFailedListRef.current();
				refuse();
			} else {
				waiters.current.push({ vaultId, run, fail: refuse });
			}
		},
		[t],
	);

	// Every way files enter (picker, drop, the dialog's Upload more) goes
	// through here: executables and files over a plan limit are refused before
	// any dialog or request, and the limit ones are explained.
	const screenFiles = useCallback(
		(incoming: File[]): File[] => {
			const screened = screenUploads(withoutBlocked(incoming, t), limitsRef.current);
			if (screened.tooLarge.length > 0 || screened.noRoom.length > 0) {
				setRefused(screened);
			}
			return screened.allowed;
		},
		[t],
	);

	// No files → open the OS picker (the dialog opens once files are chosen, so
	// the button never flashes an empty dialog). Files present → open directly.
	const openUpload = useCallback(
		(dropped?: File[], defaultFolder = "") => {
			setPendingFolder(defaultFolder);
			if (!dropped || dropped.length === 0) {
				pickerRef.current?.click();
				return;
			}
			const vaultId = requestVaultId();
			const signal = accountSignal();
			whenListLoaded(() => {
				const allowed = screenFiles(dropped);
				if (allowed.length > 0) {
					setPicked({ files: allowed, vaultId, signal });
				}
			});
		},
		[screenFiles, whenListLoaded],
	);

	const uploadFiles = useCallback(
		async (dropped: File[], folder: string) => {
			const vaultId = requestVaultId();
			const signal = accountSignal();
			const existing = await new Promise<{ path: string }[] | null>((resolve) =>
				whenListLoaded(
					() => resolve(attachmentsRef.current ?? []),
					() => resolve(null),
				),
			);
			if (!existing) {
				return;
			}
			const done = await uploadFilesTo({
				upload: upload.mutateAsync,
				vaultId,
				signal,
				existing,
				files: screenFiles(dropped),
				folder,
				t,
			});
			announceUploads(done, folder, t, tn);
		},
		[upload.mutateAsync, t, tn, screenFiles, whenListLoaded],
	);

	// A file dropped anywhere that is not a drop target does nothing, and must not
	// fall through to the browser opening it in place of the app. The drop cursor
	// shows "not allowed" there. The dialog is the Upload button's, never a drop's.
	useEffect(() => {
		const onOver = (e: DragEvent) => {
			if (!hasFiles(e) || overFileDropTarget(e)) {
				return;
			}
			e.preventDefault();
			if (e.dataTransfer) {
				e.dataTransfer.dropEffect = "none";
			}
		};
		const onDrop = (e: DragEvent) => {
			if (hasFiles(e)) {
				e.preventDefault();
			}
		};
		window.addEventListener("dragover", onOver);
		window.addEventListener("drop", onDrop);
		return () => {
			window.removeEventListener("dragover", onOver);
			window.removeEventListener("drop", onDrop);
		};
	}, []);

	return (
		<Ctx.Provider value={{ openUpload, uploadFiles }}>
			{children}
			<input
				ref={pickerRef}
				type="file"
				multiple
				hidden
				onChange={(e) => {
					// Executables are refused here, before the dialog: choosing a folder
					// for a file that can never upload would only waste the user's time.
					const chosen = Array.from(e.target.files ?? []);
					e.target.value = "";
					const vaultId = requestVaultId();
					const signal = accountSignal();
					whenListLoaded(() => {
						const allowed = screenFiles(chosen);
						if (allowed.length > 0) {
							setPicked({ files: allowed, vaultId, signal });
						}
					});
				}}
			/>
			{picked !== null && (
				<AttachmentUploadDialog
					initialFiles={picked.files}
					vaultId={picked.vaultId}
					signal={picked.signal}
					existing={attachments}
					screenFiles={screenFiles}
					folders={folders.map((f) => ({ name: f.name }))}
					defaultFolder={pendingFolder}
					onClose={() => setPicked(null)}
				/>
			)}
			{refused !== null && (
				<UploadLimitDialog
					tooLarge={refused.tooLarge}
					noRoom={refused.noRoom}
					tier={capabilities?.tier ?? "free"}
					limits={limits}
					planLimits={capabilities?.plan_limits ?? {}}
					billingEnabled={billingEnabled}
					onClose={() => setRefused(null)}
				/>
			)}
		</Ctx.Provider>
	);
}
