// The in-chat box's own layout: a chat host gives it a small frame, so it is
// only the drop zone or the files, one line of text and at most two actions at
// the bottom. The /upload page (upload-parts.tsx) keeps the full card.
import { Upload } from "lucide-react";
import {
	type ComponentProps,
	type ReactNode,
	type RefObject,
	useEffect,
	useId,
	useRef,
} from "react";
import { Button } from "@/components/ui/button";
import { useMediaQuery } from "@/hooks/use-media-query";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";
import { cn } from "@/lib/utils";
import { FittedPath } from "./destination";
import { FileInput, type FileInputProps } from "./file-input";

/** 44 px buttons under a finger, compact ones under a pointer. */
function useTouch(): boolean {
	return useMediaQuery("(pointer: coarse)");
}

interface HeldButtonProps extends ComponentProps<typeof Button> {
	/** Off for now, but it keeps focus, which `disabled` would drop. */
	held?: boolean;
}

function HeldButton({ held, onClick, className, ...props }: HeldButtonProps) {
	return (
		<Button
			type="button"
			aria-disabled={held || undefined}
			onClick={held ? undefined : onClick}
			className={cn("aria-disabled:pointer-events-none aria-disabled:opacity-50", className)}
			{...props}
		/>
	);
}

/** When the focused control goes away (the picker once files are chosen, a
 *  pressed "Try again"), focus moves to `target` instead of the page's start. */
function useFocusKept(target: RefObject<HTMLElement | null>, on = true) {
	useEffect(() => {
		if (!on) {
			return;
		}
		const { body } = document;
		let last: Element | null = null;
		const onFocus = (e: FocusEvent) => {
			last = e.target instanceof Element ? e.target : null;
		};
		const observer = new MutationObserver(() => {
			const { activeElement } = document;
			if (last && !last.isConnected && (!activeElement || activeElement === body)) {
				last = null;
				target.current?.focus();
			}
		});
		body.addEventListener("focusin", onFocus);
		observer.observe(body, { childList: true, subtree: true });
		return () => {
			body.removeEventListener("focusin", onFocus);
			observer.disconnect();
		};
	}, [target, on]);
}

/** The box: no border (the host draws one) and a hidden title. */
function ChatBox({ title, children }: { title: UIText; children: ReactNode }) {
	const box = useRef<HTMLElement>(null);
	useFocusKept(box);
	return (
		<main ref={box} tabIndex={-1} className="flex flex-col gap-1.5 p-2 text-sm outline-none">
			<h1 className="sr-only">{title}</h1>
			{children}
		</main>
	);
}

/** Where files go, on one line. */
function SavesTo({ folder }: { folder: string }) {
	const { t } = useT();
	return (
		<p className="relative w-full min-w-0 text-muted-foreground" translate="no">
			{folder ? (
				<FittedPath folder={folder} lines={1} text={(place) => t("Saves to {place}", { place })} />
			) : (
				t("Saves to your vault")
			)}
		</p>
	);
}

interface ChatPickerProps extends Omit<FileInputProps, "id" | "ref"> {
	/** The drop zone; off once files are listed. */
	zone: boolean;
	dragging: boolean;
	/** Absent when the host did not say. */
	folder?: string;
	/** What is left, only near a limit. */
	limits?: ReactNode;
	/** Shown under the files; absent = no more can be added. */
	addMore?: UIText;
	/** The other action at the bottom. */
	action?: ReactNode;
	children?: ReactNode;
}

function ChatPicker({
	zone,
	dragging,
	folder,
	limits,
	addMore,
	action,
	children,
	...input
}: ChatPickerProps) {
	const { t } = useT();
	const id = useId();
	const ref = useRef<HTMLInputElement>(null);
	const touch = useTouch();
	const open = () => ref.current?.click();
	return (
		<>
			{zone || dragging ? (
				<section
					data-dragging={dragging}
					className={cn(
						"relative flex flex-col items-center gap-1.5 rounded-lg border border-border border-dashed bg-muted/30 px-3 py-2 text-center transition-colors hover:border-primary/60 hover:bg-primary/5",
						"data-[dragging=true]:border-primary data-[dragging=true]:border-solid data-[dragging=true]:bg-primary/10",
					)}
				>
					{/* Stretched, so the whole zone opens the picker; a phone has no
					    dragging and gets the button alone. */}
					<label
						htmlFor={id}
						className="cursor-pointer font-medium text-foreground after:absolute after:inset-0 pointer-coarse:hidden"
					>
						{dragging ? t("Drop to upload") : t("Drop files here")}
					</label>
					<HeldButton
						size={touch ? "lg" : "default"}
						held={input.disabled}
						onClick={open}
						className="relative px-4"
					>
						<Upload aria-hidden="true" data-icon="inline-start" />
						{t("Choose files")}
					</HeldButton>
					{folder === undefined ? null : <SavesTo folder={folder} />}
					{limits ? <p className="relative text-muted-foreground">{limits}</p> : null}
				</section>
			) : null}
			{children}
			{input.single ? (
				<p className="text-muted-foreground">
					{t("Your device can only pick one file at a time. Add files one at a time.")}
				</p>
			) : null}
			<FileInput {...input} id={id} ref={ref} />
			{addMore || action ? (
				<footer className="flex flex-wrap gap-2">
					{action}
					{addMore ? (
						<Button type="button" variant="outline" size={touch ? "lg" : "sm"} onClick={open}>
							{addMore}
						</Button>
					) : null}
				</footer>
			) : null}
		</>
	);
}

export { ChatBox, ChatPicker, HeldButton, SavesTo, useFocusKept, useTouch };
