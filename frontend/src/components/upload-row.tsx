import {
	Check,
	CircleAlert,
	FileAudio,
	File as FileIcon,
	FileSpreadsheet,
	FileText,
	FileVideo,
	Image as ImageIcon,
} from "lucide-react";
import { type ReactNode, useCallback } from "react";
import { Progress } from "@/components/ui/progress";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";
import { cn } from "@/lib/utils";
import { type PreviewKind, previewKind } from "@/viewer/attachment-preview";

const icon = { "aria-hidden": true, className: "size-5" } as const;

function KindIcon({ kind }: { kind: PreviewKind | null }) {
	switch (kind) {
		case "image":
			return <ImageIcon {...icon} />;
		case "pdf":
		case "text":
			return <FileText {...icon} />;
		case "csv":
			return <FileSpreadsheet {...icon} />;
		case "audio":
			return <FileAudio {...icon} />;
		case "video":
			return <FileVideo {...icon} />;
		default:
			return <FileIcon {...icon} />;
	}
}

// Longer names keep their last characters, so the extension and a trailing
// number stay readable while the middle is cut.
const NAME_TAIL = 10;
const SPLIT_FROM = 24;

function FileName({ name }: { name: string }) {
	const cut = name.length > SPLIT_FROM ? name.length - NAME_TAIL : name.length;
	return (
		<span
			className="flex min-w-0 whitespace-pre font-medium text-foreground text-sm"
			title={name}
			translate="no"
		>
			<span className="truncate">{name.slice(0, cut)}</span>
			{name.slice(cut)}
		</span>
	);
}

/** Decoding a larger picture for a 40 px square can take all of a phone's
 *  memory. */
const PREVIEW_MAX_BYTES = 20 * 1024 * 1024;

/** Its type's icon, and for a picked image the picture over it. One the
 *  browser (or a chat host's CSP) will not show is hidden, so the icon stays. */
function FileThumb({ file, compact }: { file: File; compact?: boolean }) {
	const kind = previewKind(file.name, file.type);
	const show = useCallback(
		(img: HTMLImageElement) => {
			const url = URL.createObjectURL(file);
			const fail = () => {
				img.hidden = true;
			};
			img.addEventListener("error", fail);
			img.src = url;
			return () => {
				img.removeEventListener("error", fail);
				URL.revokeObjectURL(url);
			};
		},
		[file],
	);
	return (
		<span
			className={cn(
				"relative flex shrink-0 items-center justify-center overflow-hidden rounded-md bg-muted text-muted-foreground",
				compact ? "size-8" : "size-10",
			)}
		>
			<KindIcon kind={kind} />
			{kind === "image" && file.size <= PREVIEW_MAX_BYTES ? (
				<img
					ref={show}
					alt=""
					loading="lazy"
					decoding="async"
					className="absolute inset-0 size-full bg-muted object-cover"
				/>
			) : null}
		</span>
	);
}

interface UploadRowProps {
	file: File;
	/** Lets a list find this row. */
	rowId?: number;
	/** Size, type: shown before the status, never announced. */
	detail?: string;
	/** The only announced text. */
	status?: UIText | "";
	state: "waiting" | "active" | "done" | "failed";
	/** Percent sent; undefined while active = indeterminate. */
	pct?: number;
	/** Tighter, for a small frame. */
	compact?: boolean;
	/** Buttons for this file (try again, upgrade). */
	children?: ReactNode;
}

/** One file of an upload, for the vault's upload dialog and upload links. */
function UploadRow({ file, rowId, detail, status, state, pct, compact, children }: UploadRowProps) {
	const { t } = useT();
	// An error needs the line to itself.
	const shown = state === "failed" ? undefined : detail;
	return (
		<li
			data-row={rowId}
			className={cn("flex items-center", compact ? "gap-2 py-1.5" : "gap-3 py-2.5")}
		>
			<FileThumb file={file} compact={compact} />
			<section className="flex min-w-0 flex-1 flex-col gap-1">
				<FileName name={file.name} />
				<p className="flex flex-wrap gap-x-1.5 text-muted-foreground text-xs tabular-nums">
					{shown ? <span>{shown}</span> : null}
					{shown && status ? <span aria-hidden="true">·</span> : null}
					<output className={cn("wrap-anywhere", state === "failed" && "text-destructive")}>
						{status}
					</output>
					{state === "active" && pct !== undefined ? (
						<span className="ms-auto">{t("{pct}%", { pct })}</span>
					) : null}
				</p>
				{state === "active" ? (
					<Progress aria-label={t("Uploading {name}", { name: file.name })} value={pct} max={100} />
				) : null}
			</section>
			{children}
			{state === "done" ? (
				<Check
					aria-hidden="true"
					className="size-5 shrink-0 rounded-full bg-success p-1 text-success-foreground"
				/>
			) : null}
			{state === "failed" ? (
				<CircleAlert aria-hidden="true" className="size-5 shrink-0 text-destructive" />
			) : null}
		</li>
	);
}

export { UploadRow };
