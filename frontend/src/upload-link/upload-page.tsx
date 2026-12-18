import { useEffect, useRef, useState } from "react";
import { setTransientActiveVaultId } from "@/api/active-vault";
import { DirectFallback } from "@/api/attachment-transfer";
import { ApiError, LimitExceededError, setTokenGetter } from "@/api/client";
import { isBlockedFileName, setLinkServerFeatures } from "@/api/server-features";
import { useT } from "@/i18n/locale-provider";
import { untranslated } from "@/i18n/ui-text";
import { SegmentCoreUnavailable } from "@/lib/engram-core";
import { heading } from "@/lib/ui-classes";
import { formatBytes } from "@/viewer/attachment-preview";
import { type LinkSession, redeemFromLocation } from "./redeem";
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

type Load =
	| { status: "loading" }
	| { status: "unavailable" }
	| { status: "ready"; session: LinkSession };

/** Wire the shared upload modules to this link's session. */
function useLinkSession(): Load {
	const [load, setLoad] = useState<Load>({ status: "loading" });
	useEffect(() => {
		let live = true;
		redeemFromLocation().then((r) => {
			if (!live) {
				return;
			}
			if (!r.ok) {
				setLoad({ status: "unavailable" });
				return;
			}
			const { session } = r;
			setTokenGetter(() => Promise.resolve(session.session_token));
			setTransientActiveVaultId(session.vault.id);
			setLinkServerFeatures(session);
			setLoad({ status: "ready", session });
		});
		return () => {
			live = false;
		};
	}, []);
	return load;
}

function UploadPage() {
	const { t } = useT();
	const load = useLinkSession();

	if (load.status === "loading") {
		return (
			<main className="mx-auto max-w-xl p-6">
				<p role="status">{t("Opening your upload link...")}</p>
			</main>
		);
	}
	if (load.status === "unavailable") {
		return (
			<main className="mx-auto max-w-xl p-6">
				<h1 className={heading}>{t("Link unavailable")}</h1>
				<p role="alert">
					{t("This link was already used or has expired. Ask the assistant for a new one.")}
				</p>
			</main>
		);
	}
	return <Uploader session={load.session} />;
}

function Uploader({ session }: { session: LinkSession }) {
	const { t, tn } = useT();
	const [rows, setRows] = useState<Row[]>([]);
	const [busy, setBusy] = useState(false);
	const [notice, setNotice] = useState<string | null>(null);
	const [stopped, setStopped] = useState(false);
	const [rejected, setRejected] = useState<string[]>([]);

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
		const bad: string[] = [];
		let filesLeft =
			remainingFiles - rows.filter((r) => r.state !== "failed" && r.state !== "done").length;
		let bytesLeft = remainingBytes;
		const good: Row[] = [];
		for (const file of files) {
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
			) : (
				<label className="block cursor-pointer rounded-lg border border-dashed p-6 text-sm">
					{t("Drop files here or choose files")}
					<input
						type="file"
						multiple
						className="mt-2 block w-full"
						disabled={busy || stopped}
						onChange={(e) => {
							accept(Array.from(e.target.files ?? []));
							e.target.value = "";
						}}
					/>
				</label>
			)}
			{notice ? <p role="alert">{notice}</p> : null}
			{rejected.length > 0 && (
				<ul role="alert">
					{rejected.map((r) => (
						<li key={r}>{untranslated(r)}</li>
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

export default UploadPage;
