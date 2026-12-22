import { Check, Upload } from "lucide-react";
import { type ReactNode, type Ref, useId, useRef } from "react";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";
import { heading } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import { useTouch } from "./chat-parts";
import { FileInput, type FileInputProps } from "./file-input";

interface HeaderProps {
	/** The title, for moving focus to it. */
	ref?: Ref<HTMLHeadingElement>;
	title: ReactNode;
	/** Everything is saved: a success mark beside the title. */
	done?: boolean;
	children?: ReactNode;
}

/** Title and facts, laid out like the OAuth consent card's header. */
function UploadHeader({ ref, title, done = false, children }: HeaderProps) {
	return (
		<header className="flex flex-col gap-1">
			<h1
				ref={ref}
				tabIndex={-1}
				className={cn("wrap-anywhere outline-none", heading, done && "flex items-center gap-2.5")}
			>
				{done ? (
					<Check
						aria-hidden="true"
						className={cn("size-8 shrink-0 rounded-full bg-success p-1.5 text-success-foreground")}
					/>
				) : null}
				{title}
			</h1>
			{children}
		</header>
	);
}

interface PickerProps extends Omit<FileInputProps, "id" | "ref"> {
	/** The dashed zone; off once files are listed. */
	zone: boolean;
	/** Files are over the window. */
	dragging: boolean;
	/** What is left, in the zone; null when there is plenty. */
	limits?: ReactNode;
	/** The button's text; absent = no more files can be added. */
	label?: UIText;
	/** The main action beside it; the picker's button then steps back to
	 *  outline. */
	after?: ReactNode;
	/** Between the zone and the buttons (the file list). */
	children?: ReactNode;
}

/** The page's drop zone, the file list's place and the button row. */
function FilePicker({ zone, dragging, limits, label, after, children, ...input }: PickerProps) {
	const { t } = useT();
	const id = useId();
	const ref = useRef<HTMLInputElement>(null);
	const touch = useTouch();
	return (
		<>
			{zone || dragging ? (
				<label
					htmlFor={id}
					data-dragging={dragging}
					className={cn(
						"flex cursor-pointer flex-col items-center gap-2 rounded-lg border border-border border-dashed bg-muted/30 px-4 py-8 text-center transition-colors hover:border-primary/60 hover:bg-primary/5",
						"data-[dragging=true]:border-primary data-[dragging=true]:border-solid data-[dragging=true]:bg-primary/10",
					)}
				>
					<Upload aria-hidden="true" className="size-6 text-muted-foreground" />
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
			{input.single ? (
				<p className="text-muted-foreground text-sm">
					{t("Your device can only pick one file at a time. Add files one at a time.")}
				</p>
			) : null}
			<FileInput {...input} id={id} ref={ref} />
			{label || after ? (
				<footer className="flex gap-3">
					{label ? (
						<Button
							type="button"
							variant={after ? "outline" : "default"}
							size={touch ? "lg" : "default"}
							disabled={input.disabled}
							onClick={() => ref.current?.click()}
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
function UploadSkeleton({ label }: { label: UIText }) {
	const still = "motion-reduce:animate-none";
	return (
		<>
			<UploadHeader title={label}>
				<Skeleton className={cn(still, "mt-1 h-4 w-1/2")} />
			</UploadHeader>
			<Skeleton className={cn(still, "h-32")} />
			<Skeleton className={cn(still, "h-control rounded-lg")} />
			<p role="status" className="sr-only">
				{label}
			</p>
		</>
	);
}

export { FilePicker, UploadHeader, UploadSkeleton };
