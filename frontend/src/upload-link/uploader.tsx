import { Check, ExternalLink } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { isBlockedFileName } from "@/api/server-features";
import { Button } from "@/components/ui/button";
import { UploadRow } from "@/components/upload-row";
import { useWindowFileDrop } from "@/hooks/use-window-file-drop";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";
import { intlLocale } from "@/lib/intl-locale";
import { destructiveAlert } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import { ROUTES } from "@/routes";
import { formatBytes } from "@/viewer/attachment-preview";
import { ChatPicker, SavesTo, useTouch } from "./chat-parts";
import { Destination } from "./destination";
import { IDLE_MINUTES, linkExpiry, nearLimit } from "./link-facts";
import { isLost, linkFailure } from "./link-failure";
import type { HostBridge } from "./mcp-app";
import { isNoteName } from "./names";
import type { LinkSession } from "./redeem";
import { steadily } from "./steady-upload";
import { uploadIntoFolder } from "./upload-file";
import { ScrollingList, ShortList } from "./upload-list";
import { FilePicker, UploadHeader } from "./upload-parts";

type FileState = "queued" | "uploading" | "done" | "failed";

interface Row {
	id: number;
	file: File;
	state: FileState;
	sent: number;
	/** Name it landed under (after any `(n)` suffix). */
	name: string;
	error?: UIText;
	retry?: boolean;
	/** The connection is lost and another try follows. */
	waiting?: boolean;
}

/** Refused files named one by one; the rest are a count. */
const REFUSED_SHOWN = 3;

const ROW_LOOK = {
	queued: "waiting",
	uploading: "active",
	done: "done",
	failed: "failed",
} as const;

/** Same name, size and modified time: the same file picked again. */
function fileKey(file: File): string {
	return `${file.name}\u0000${file.size}\u0000${file.lastModified}`;
}

interface UploaderProps {
	session: LinkSession;
	/** The widget's picker already fell back to one file at a time. */
	initialSingle?: boolean;
	/** Files the user already chose before the link was redeemed (the MCP
	 *  Apps widget redeems on the first drop); taken once, on mount. */
	initialFiles?: File[];
	/** The in-chat box: its own small layout, nothing of the page's card. */
	compact?: boolean;
	/** The chat the box is in. */
	host?: HostBridge;
	/** Files saved through this link so far, after each one. */
	onSaved?: (files: number) => void;
}

/** What the assistant is told, in English like the tool's own results. */
function savedReport(folder: string, names: string[]): string {
	const files = names.length === 1 ? "1 file" : `${names.length} files`;
	const place = folder ? `the folder "${folder}"` : "the top folder";
	return `I uploaded ${files} to ${place} of my Engram vault: ${names.join(", ")}`;
}

/** Closing or reloading loses the single-use session, so the browser asks. */
function useLeaveWarning(on: boolean) {
	useEffect(() => {
		if (!on) {
			return;
		}
		const ask = (e: BeforeUnloadEvent) => e.preventDefault();
		window.addEventListener("beforeunload", ask);
		return () => window.removeEventListener("beforeunload", ask);
	}, [on]);
}

/** The upload form for a redeemed link session, shared by the /upload page
 *  and the MCP Apps widget: per-file progress, the link's remaining files
 *  and bytes, `name (n).ext` retries, and the stop messages. */
function Uploader({
	session,
	initialFiles,
	initialSingle = false,
	compact = false,
	host,
	onSaved,
}: UploaderProps) {
	const { t, tn, renderedLocale } = useT();
	const locale = intlLocale(renderedLocale);
	const [rows, setRows] = useState<Row[]>([]);
	const touch = useTouch();
	const [busy, setBusy] = useState(false);
	const [batch, setBatch] = useState(0);
	const [notice, setNotice] = useState<string | null>(null);
	const [stopped, setStopped] = useState(false);
	const [overLimit, setOverLimit] = useState(false);
	const [rejected, setRejected] = useState<UIText[]>([]);
	const [told, setTold] = useState(false);
	const [single, setSingle] = useState(initialSingle);

	const done = rows.filter((r) => r.state === "done");
	const doneBytes = done.reduce((sum, r) => sum + r.file.size, 0);
	const remainingFiles = Math.max(0, session.max_files - session.used_files - done.length);
	const remainingBytes = Math.max(0, session.max_bytes - session.used_bytes - doneBytes);
	const { folder } = session;

	const patch = (id: number, change: Partial<Row>) =>
		setRows((all) => all.map((r) => (r.id === id ? { ...r, ...change } : r)));

	// Names in the vault, over all batches: each model update replaces the last.
	const saved = useRef<string[]>([]);

	async function run(list: Row[]) {
		setBusy(true);
		setTold(false);
		setBatch((n) => n + 1);
		// Once a file used up its tries, the next ones get one each until
		// something works again.
		let down = false;
		const before = saved.current.length;
		for (const row of list) {
			patch(row.id, { state: "uploading", sent: 0, error: undefined });
			try {
				const { name } = await steadily(
					() =>
						uploadIntoFolder(row.file, folder, {
							onProgress: (sent) => patch(row.id, { sent }),
						}),
					{ tries: down ? 1 : undefined, onWait: (waiting) => patch(row.id, { waiting }) },
				);
				down = false;
				patch(row.id, { state: "done", sent: row.file.size, name });
				saved.current.push(name);
				onSaved?.(saved.current.length);
			} catch (e) {
				down = isLost(e);
				const { text, stop, retry } = linkFailure(e, t);
				patch(row.id, { state: "failed", error: stop ? t("Not uploaded") : text, retry });
				if (stop) {
					setStopped(true);
					setNotice(text);
					// The rest of the batch looks the same: none of it can upload now.
					setRows((all) =>
						all.map((r) =>
							r.state === "queued" ? { ...r, state: "failed", error: t("Not uploaded") } : r,
						),
					);
					break;
				}
			}
		}
		if (saved.current.length > before) {
			host?.updateContext(savedReport(folder, saved.current));
		}
		setBusy(false);
	}

	useLeaveWarning(busy);

	function accept(files: File[]) {
		const bad: UIText[] = [];
		let over = false;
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
			} else if (isNoteName(file.name)) {
				bad.push(
					t("{name}: {reason}", {
						name: file.name,
						reason: t("Markdown and canvas files are notes, not attachments."),
					}),
				);
			} else if (filesLeft < 1 || file.size > bytesLeft) {
				over = true;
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
		setOverLimit(over);
		if (good.length === 0) {
			return;
		}
		setRows((all) => [...all, ...good]);
		// run() reports every failure on its row; nothing reaches this catch.
		run(good).catch(() => undefined);
	}

	// Always on: while busy or stopped a drop is ignored, never a navigation,
	// which would lose this single-use session.
	const { dragging, take } = useWindowFileDrop((files) => {
		if (!(busy || stopped)) {
			accept(files);
		}
	});

	// Taken once: StrictMode runs effects twice, and a second take would
	// upload the same files again.
	const tookInitial = useRef(false);
	useEffect(() => {
		if (tookInitial.current || !initialFiles?.length) {
			return;
		}
		tookInitial.current = true;
		take(initialFiles);
	}, [initialFiles, take]);

	const settled = rows.length > 0 && !busy;
	const finished = settled && done.length === rows.length;
	const canAdd = !stopped && remainingFiles > 0 && remainingBytes > 0;
	const size = (bytes: number) => formatBytes(bytes, locale);
	const showLimits = overLimit || nearLimit(remainingFiles, remainingBytes, session.max_bytes);
	const limits = t("{files} and {bytes} left", {
		files: tn({ one: "{count} file", other: "{count} files" }, remainingFiles),
		bytes: size(remainingBytes),
	});
	const summary = finished
		? tn({ one: "{count} file saved", other: "{count} files saved" }, done.length)
		: settled
			? t("{done} of {total} files saved", { done: done.length, total: rows.length })
			: null;

	function rowStatus(r: Row): UIText {
		switch (r.state) {
			case "done":
				return r.name === r.file.name ? t("Saved") : t("Saved as {name}", { name: r.name });
			case "failed":
				return r.error ?? t("Upload failed.");
			case "uploading":
				if (r.waiting) {
					return t("Waiting for your connection…");
				}
				return r.sent >= r.file.size ? t("Finishing…") : t("Uploading…");
			default:
				return t("Waiting");
		}
	}

	const canRetry = (r: Row) =>
		r.state === "failed" && r.retry === true && canAdd && r.file.size <= remainingBytes;
	const retry = (list: Row[]) => {
		// run() reports every failure on its row.
		run(list).catch(() => undefined);
	};

	const items = rows.map((r) => ({
		id: r.id,
		state: r.state,
		row: (
			<UploadRow
				key={r.id}
				rowId={r.id}
				file={r.file}
				detail={size(r.file.size)}
				status={rowStatus(r)}
				state={ROW_LOOK[r.state]}
				pct={r.file.size > 0 ? Math.floor((r.sent / r.file.size) * 100) : undefined}
			>
				{!compact && canRetry(r) ? (
					<Button
						type="button"
						variant="outline"
						size="sm"
						disabled={busy}
						aria-label={t("Try again: {name}", { name: r.file.name })}
						onClick={() => retry([r])}
					>
						{t("Try again")}
					</Button>
				) : null}
			</UploadRow>
		),
	}));

	const refused = [
		...rejected.slice(0, REFUSED_SHOWN),
		...(rejected.length > REFUSED_SHOWN
			? [
					tn(
						{ one: "{count} more file refused.", other: "{count} more files refused." },
						rejected.length - REFUSED_SHOWN,
					),
				]
			: []),
	];
	// Always mounted, so a screen reader hears the change.
	const announced = (
		<p role="status" className="sr-only">
			{summary}
		</p>
	);

	if (compact) {
		const place = folder.split("/").filter(Boolean).at(-1) ?? session.vault.name;
		const failed = busy ? [] : rows.filter(canRetry);
		const canTell = settled && done.length > 0 && !told && host?.canMessage() === true;
		const tell = () => {
			setTold(true);
			host?.message(savedReport(folder, saved.current)).then(setTold);
		};
		return (
			<>
				{announced}
				{notice ? (
					<p role="alert" className="text-destructive">
						{notice}
					</p>
				) : null}
				{refused.length > 0 ? (
					<ul role="alert" className="wrap-anywhere text-destructive">
						{refused.map((r) => (
							<li key={r}>{r}</li>
						))}
					</ul>
				) : null}
				<ChatPicker
					single={single}
					onSingle={() => setSingle(true)}
					disabled={busy || stopped}
					onFiles={accept}
					zone={rows.length === 0}
					dragging={dragging && canAdd && !busy}
					folder={folder}
					limits={showLimits ? limits : null}
					addMore={settled && canAdd ? t("Add more files") : undefined}
					action={
						failed.length > 0 ? (
							<Button type="button" size={touch ? "lg" : "sm"} onClick={() => retry(failed)}>
								{t("Try again")}
							</Button>
						) : canTell ? (
							<Button type="button" size={touch ? "lg" : "sm"} onClick={tell}>
								{t("Tell the assistant")}
							</Button>
						) : null
					}
				>
					{rows.length > 0 ? (
						<>
							{settled ? (
								<p className="flex items-center gap-1.5 font-medium text-foreground">
									{finished ? (
										<Check
											aria-hidden="true"
											className="size-4 shrink-0 rounded-full bg-success p-0.5 text-success-foreground"
										/>
									) : null}
									<span className="truncate" title={place}>
										{finished
											? tn(
													{
														one: "{count} file saved to {place}",
														other: "{count} files saved to {place}",
													},
													done.length,
													{ place },
												)
											: t("{done} of {total} files saved to {place}", {
													done: done.length,
													total: rows.length,
													place,
												})}
									</span>
								</p>
							) : (
								<SavesTo folder={folder} />
							)}
							<ShortList items={items} maxHeight={host?.maxHeight()} />
							{showLimits && !stopped ? <p className="text-muted-foreground">{limits}</p> : null}
						</>
					) : null}
				</ChatPicker>
			</>
		);
	}

	return (
		<>
			<UploadHeader
				done={finished}
				title={
					summary && done.length > 0
						? summary
						: session.max_files === 1
							? t("Upload a file to")
							: t("Upload files to")
				}
			>
				<Destination vault={session.vault.name} folder={folder} short={rows.length > 0} />
				{finished ? (
					<p className="text-foreground text-sm">
						{canAdd
							? t("Tell the assistant you are done, or add more files.")
							: t("Tell the assistant you are done.")}
					</p>
				) : (
					<>
						<p className="text-foreground text-sm">
							{t("This link works until {when}, or {minutes} minutes without activity.", {
								when: linkExpiry(session.session_expires_at, locale),
								minutes: IDLE_MINUTES,
							})}
						</p>
						<p className="wrap-anywhere text-muted-foreground text-sm">
							{t("Vault owner: {owner}", { owner: session.owner_hint })}
						</p>
					</>
				)}
			</UploadHeader>
			{announced}
			{notice ? (
				<p role="alert" className={cn(destructiveAlert, "p-3 text-foreground")}>
					{notice}
				</p>
			) : null}
			{refused.length > 0 ? (
				<ul
					role="alert"
					className={cn(destructiveAlert, "wrap-anywhere space-y-1 p-3 text-foreground")}
				>
					{refused.map((r) => (
						<li key={r}>{r}</li>
					))}
				</ul>
			) : null}
			<FilePicker
				single={single}
				onSingle={() => setSingle(true)}
				disabled={busy || stopped}
				onFiles={accept}
				zone={rows.length === 0}
				dragging={dragging && canAdd && !busy}
				limits={showLimits ? limits : null}
				label={
					busy
						? t("Uploading…")
						: canAdd
							? rows.length > 0
								? t("Add more files")
								: t("Choose files")
							: undefined
				}
				after={
					settled ? (
						<Button asChild className="flex-1">
							{/* A new tab: leaving this one ends the single-use session. */}
							<a href={ROUTES.HOME} target="_blank" rel="noopener noreferrer">
								{t("Open Engram")}
								<ExternalLink aria-hidden="true" data-icon="inline-end" />
							</a>
						</Button>
					) : null
				}
			>
				{rows.length > 0 ? (
					<>
						<ScrollingList items={items} batch={batch} />
						{showLimits && !stopped ? (
							<p className="text-muted-foreground text-sm">{limits}</p>
						) : null}
					</>
				) : null}
			</FilePicker>
		</>
	);
}

export { Uploader };
