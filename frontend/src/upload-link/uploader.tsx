import { useEffect, useRef, useState } from "react";
import { DirectFallback } from "@/api/attachment-transfer";
import { ApiError, LimitExceededError } from "@/api/client";
import { isBlockedFileName } from "@/api/server-features";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";
import { SegmentCoreUnavailable } from "@/lib/engram-core";
import { heading } from "@/lib/ui-classes";
import { formatBytes } from "@/viewer/attachment-preview";
import { isNotePath } from "@/viewer/attachment-upload/upload-failure";
import type { LinkSession } from "./redeem";
import { isExists, uploadIntoFolder } from "./upload-file";

type FileState = "queued" | "uploading" | "done" | "failed";

interface Row {
	id: number;
	file: File;
	state: FileState;
	sent: number;
	/** Name it landed under (after any `(n)` suffix). */
	name: string;
	error?: string;
}

/** Same name, size and modified time: the same file picked again. */
function fileKey(file: File): string {
	return `${file.name}\u0000${file.size}\u0000${file.lastModified}`;
}

interface PickerProps {
	onFiles: (files: File[]) => void;
	/** One file per pick: the input drops `multiple`. */
	single: boolean;
	/** The picker came back empty, so switch to one-at-a-time. */
	onSingle: () => void;
	disabled?: boolean;
}

/** The file input shared by the /upload page and the MCP Apps widget. The
 *  Claude mobile app returns an EMPTY FileList for a multi-select (anthropics/
 *  claude-ai-mcp#416); a change with no files means that, since a cancelled
 *  pick fires no change event. Then ask for one file at a time. */
function FilePicker({ onFiles, single, onSingle, disabled }: PickerProps) {
	const { t } = useT();
	return (
		<>
			<label className="block cursor-pointer rounded-lg border border-dashed p-6 text-sm">
				{t("Drop files here or choose files")}
				<input
					type="file"
					multiple={!single}
					className="mt-2 block w-full"
					disabled={disabled}
					onChange={(e) => {
						const files = Array.from(e.target.files ?? []);
						e.target.value = "";
						if (files.length === 0) {
							onSingle();
						} else {
							onFiles(files);
						}
					}}
				/>
			</label>
			{single ? (
				<p>{t("Your device can only pick one file at a time. Add files one at a time.")}</p>
			) : null}
		</>
	);
}

interface UploaderProps {
	session: LinkSession;
	/** The widget's picker already fell back to one file at a time. */
	initialSingle?: boolean;
	/** Files the user already chose before the link was redeemed (the MCP
	 *  Apps widget redeems on the first drop); taken once, on mount. */
	initialFiles?: File[];
}

/** The upload form for a redeemed link session, shared by the /upload page
 *  and the MCP Apps widget: per-file progress, the link's remaining files
 *  and bytes, `name (n).ext` retries, and the stop messages. */
function Uploader({ session, initialFiles, initialSingle = false }: UploaderProps) {
	const { t, tn } = useT();
	const [rows, setRows] = useState<Row[]>([]);
	const [busy, setBusy] = useState(false);
	const [notice, setNotice] = useState<string | null>(null);
	const [stopped, setStopped] = useState(false);
	const [rejected, setRejected] = useState<UIText[]>([]);
	const [single, setSingle] = useState(initialSingle);

	const done = rows.filter((r) => r.state === "done");
	const doneBytes = done.reduce((sum, r) => sum + r.file.size, 0);
	const remainingFiles = Math.max(0, session.max_files - session.used_files - done.length);
	const remainingBytes = Math.max(0, session.max_bytes - session.used_bytes - doneBytes);
	const { folder } = session;
	const vault = session.vault.name;
	const expires = new Date(session.session_expires_at).toLocaleString();

	const patch = (id: number, change: Partial<Row>) =>
		setRows((all) => all.map((r) => (r.id === id ? { ...r, ...change } : r)));

	function failureText(e: unknown): { text: string; stop: boolean } {
		if (e instanceof SegmentCoreUnavailable) {
			return { text: t("This browser cannot prepare uploads."), stop: true };
		}
		if (e instanceof DirectFallback) {
			return e.cause instanceof SegmentCoreUnavailable
				? { text: t("This browser cannot prepare uploads."), stop: true }
				: { text: t("Uploads from this link stopped. Ask the assistant again."), stop: true };
		}
		if (isExists(e)) {
			return {
				text: t("A file with this name and five numbered copies already exist."),
				stop: false,
			};
		}
		if (e instanceof LimitExceededError) {
			return { text: t("Over the limit for this account."), stop: false };
		}
		if (e instanceof ApiError && (e.status === 401 || e.status === 403)) {
			return { text: t("This link expired. Ask the assistant for a new one."), stop: true };
		}
		if (isNotePath(e)) {
			return {
				text: t("Markdown and canvas files are notes, not attachments."),
				stop: false,
			};
		}
		return { text: t("Upload failed."), stop: false };
	}

	async function run(list: Row[]) {
		setBusy(true);
		for (const row of list) {
			patch(row.id, { state: "uploading" });
			try {
				const { name } = await uploadIntoFolder(row.file, folder, {
					onProgress: (sent) => patch(row.id, { sent }),
				});
				patch(row.id, { state: "done", sent: row.file.size, name });
			} catch (e) {
				const { text, stop } = failureText(e);
				patch(row.id, { state: "failed", error: text });
				if (stop) {
					setStopped(true);
					setNotice(text);
					break;
				}
			}
		}
		setBusy(false);
	}

	function accept(files: File[]) {
		const bad: UIText[] = [];
		let filesLeft =
			remainingFiles - rows.filter((r) => r.state !== "failed" && r.state !== "done").length;
		let bytesLeft = remainingBytes;
		const good: Row[] = [];
		// One file at a time makes picking the same file twice easy; a second
		// copy would land as `name (1).ext` and spend a slot of the link's cap.
		// A failed row does not count, so picking it again retries.
		const seen = new Set(rows.filter((r) => r.state !== "failed").map((r) => fileKey(r.file)));
		for (const file of files) {
			const key = fileKey(file);
			if (seen.has(key)) {
				continue;
			}
			seen.add(key);
			if (isBlockedFileName(file.name)) {
				bad.push(t("{name}: this file type is not allowed.", { name: file.name }));
			} else if (filesLeft < 1 || file.size > bytesLeft) {
				bad.push(t("{name}: over this link's limit.", { name: file.name }));
			} else {
				filesLeft -= 1;
				bytesLeft -= file.size;
				good.push({
					id: rows.length + good.length,
					file,
					state: "queued",
					sent: 0,
					name: file.name,
				});
			}
		}
		setRejected(bad);
		if (good.length === 0) {
			return;
		}
		setRows((all) => [...all, ...good]);
		// run() reports every failure on its row; nothing reaches this catch.
		run(good).catch(() => undefined);
	}

	// The whole page is the drop zone: a file dropped anywhere is taken (or
	// ignored while busy) instead of the browser navigating to it, which would
	// lose this single-use session.
	const onDrop = useRef<(files: File[]) => void>(() => undefined);
	useEffect(() => {
		onDrop.current = (files) => {
			if (!(busy || stopped)) {
				accept(files);
			}
		};
	});
	useEffect(() => {
		const over = (e: globalThis.DragEvent) => e.preventDefault();
		const drop = (e: globalThis.DragEvent) => {
			e.preventDefault();
			onDrop.current(Array.from(e.dataTransfer?.files ?? []));
		};
		window.addEventListener("dragover", over);
		window.addEventListener("drop", drop);
		return () => {
			window.removeEventListener("dragover", over);
			window.removeEventListener("drop", drop);
		};
	}, []);

	// Taken once: StrictMode runs effects twice, and a second take would
	// upload the same files again.
	const tookInitial = useRef(false);
	useEffect(() => {
		if (tookInitial.current || !initialFiles?.length) {
			return;
		}
		tookInitial.current = true;
		onDrop.current(initialFiles);
	}, [initialFiles]);

	const title = folder
		? t("Uploading to {vault} / {folder} (owner {owner})", {
				vault,
				folder,
				owner: session.owner_hint,
			})
		: t("Uploading to {vault} (owner {owner})", { vault, owner: session.owner_hint });
	const finished = rows.length > 0 && !busy && rows.every((r) => r.state === "done");

	return (
		<main className="mx-auto max-w-xl space-y-4 p-6">
			<h1 className={heading}>{title}</h1>
			{finished ? (
				<p role="status">
					{tn(
						{
							one: "{count} file added to {folder}. You can close this tab and tell the assistant.",
							other:
								"{count} files added to {folder}. You can close this tab and tell the assistant.",
						},
						done.length,
						{ count: done.length, folder: folder || vault },
					)}
				</p>
			) : null}
			{finished && !single ? null : (
				<FilePicker
					single={single}
					onSingle={() => setSingle(true)}
					disabled={busy || stopped}
					onFiles={accept}
				/>
			)}
			{notice ? <p role="alert">{notice}</p> : null}
			{rejected.length > 0 && (
				<ul role="alert">
					{rejected.map((r) => (
						<li key={r}>{r}</li>
					))}
				</ul>
			)}
			<p>
				{t("{files} files and {bytes} left. Link expires {when}.", {
					files: remainingFiles,
					bytes: formatBytes(remainingBytes),
					when: expires,
				})}
			</p>
			{rows.length > 0 && (
				<ol className="space-y-2">
					{rows.map((r) => (
						<li key={r.id}>
							<label className="block text-sm">
								{r.name}
								<progress className="block w-full" max={r.file.size || 1} value={r.sent}>
									{r.sent}
								</progress>
							</label>
							{r.error ? <span role="alert">{r.error}</span> : null}
						</li>
					))}
				</ol>
			)}
		</main>
	);
}

export { FilePicker, Uploader };
