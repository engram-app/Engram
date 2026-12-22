import { Check, Upload } from "lucide-react";
import { type ReactNode, useId, useRef } from "react";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";
import { heading } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";

interface HeaderProps {
	title: ReactNode;
	/** Chat box: the host's text sizes. */
	compact?: boolean;
	/** Everything is saved: a success mark beside the title. */
	done?: boolean;
	children?: ReactNode;
}

/** Title and facts, laid out like the OAuth consent card's header. */
function UploadHeader({ title, compact = false, done = false, children }: HeaderProps) {
	return (
		<header className="flex flex-col gap-1">
			<h1
				className={cn(
					"wrap-anywhere",
					compact ? "font-semibold text-base text-foreground" : heading,
					done && "flex items-center gap-2.5",
				)}
			>
				{done ? (
					<Check
						aria-hidden="true"
						className={cn(
							"shrink-0 rounded-full bg-success text-success-foreground",
							compact ? "size-5 p-1" : "size-8 p-1.5",
						)}
					/>
				) : null}
				{title}
			</h1>
			{children}
		</header>
	);
}

interface PickerProps {
	onFiles: (files: File[]) => void;
	/** One file per pick: the input drops `multiple`. */
	single: boolean;
	/** The picker came back empty, so switch to one-at-a-time. */
	onSingle: () => void;
	disabled?: boolean;
	/** The dashed zone; off once files are listed. */
	zone: boolean;
	/** Files are over the window. */
	dragging: boolean;
	/** What is left, in the zone; null when there is plenty. */
	limits?: ReactNode;
	compact?: boolean;
	/** The button's text; absent = no more files can be added. */
	label?: UIText;
	/** The other button of the pair. When present after the picker's, it is the
	 *  main action and the picker's button steps back to outline. */
	before?: ReactNode;
	after?: ReactNode;
	/** Between the zone and the buttons (the file list). */
	children?: ReactNode;
}

/** The drop zone, the file list's place and the button row, shared by the
 *  /upload page and the MCP Apps widget. The Claude mobile app returns an EMPTY
 *  FileList for a multi-select (anthropics/claude-ai-mcp#416); a change with no
 *  files means that, since a cancelled pick fires no change event. Then ask for
 *  one file at a time. */
function FilePicker({
	onFiles,
	single,
	onSingle,
	disabled,
	zone,
	dragging,
	limits,
	compact = false,
	label,
	before,
	after,
	children,
}: PickerProps) {
	const { t } = useT();
	const id = useId();
	const input = useRef<HTMLInputElement>(null);
	return (
		<>
			{zone || dragging ? (
				<label
					htmlFor={id}
					data-dragging={dragging}
					className={cn(
						"flex cursor-pointer flex-col items-center gap-2 rounded-lg border border-border border-dashed bg-muted/30 text-center transition-colors hover:border-primary/60 hover:bg-primary/5",
						"data-[dragging=true]:border-primary data-[dragging=true]:border-solid data-[dragging=true]:bg-primary/10",
						compact ? "px-4 py-5" : "px-4 py-8",
					)}
				>
					<Upload
						aria-hidden="true"
						className={cn("text-muted-foreground", compact ? "size-5" : "size-6")}
					/>
					<span className="font-medium text-foreground text-sm pointer-coarse:hidden">
						{dragging ? t("Drop to upload") : t("Drop files here")}
					</span>
					{limits ? null : (
						<span className="hidden font-medium text-foreground text-sm pointer-coarse:inline">
							{t("Tap to choose files")}
						</span>
					)}
					{limits ? <span className="text-muted-foreground text-sm">{limits}</span> : null}
				</label>
			) : null}
			{children}
			{single ? (
				<p className="text-muted-foreground text-sm">
					{t("Your device can only pick one file at a time. Add files one at a time.")}
				</p>
			) : null}
			{/* Hidden: the button below is its keyboard and screen reader control. */}
			<input
				id={id}
				ref={input}
				type="file"
				hidden
				aria-label={t("Choose files")}
				multiple={!single}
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
			{label || before || after ? (
				<footer className="flex gap-3">
					{before}
					{label ? (
						<Button
							type="button"
							variant={after ? "outline" : "default"}
							disabled={disabled}
							onClick={() => input.current?.click()}
							className="flex-1"
						>
							{label}
						</Button>
					) : null}
					{after}
				</footer>
			) : null}
		</>
	);
}

/** The ready screen's shape while the link opens. */
function UploadSkeleton({ label, compact = false }: { label: UIText; compact?: boolean }) {
	const still = "motion-reduce:animate-none";
	return (
		<>
			<UploadHeader title={label} compact={compact}>
				<Skeleton className={cn(still, "mt-1 h-4 w-1/2")} />
			</UploadHeader>
			<Skeleton className={cn(still, compact ? "h-24" : "h-32")} />
			<Skeleton className={cn(still, "h-control rounded-lg")} />
			<p role="status" className="sr-only">
				{label}
			</p>
		</>
	);
}

export { FilePicker, UploadHeader, UploadSkeleton };
