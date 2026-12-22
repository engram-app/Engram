import { useCallback, useState } from "react";
import { useT } from "@/i18n/locale-provider";
import { cn } from "@/lib/utils";

const MAX_LINES = 2;

/** Folder names as one line of text. The space before a slash does not break,
 *  so a wrapped line never starts with "/". */
function joinPath(names: string[]): string {
	return names.join("\u00a0/ ");
}

/** The path in full, then ever shorter: middle folders give way to "…" and the
 *  last folder always stays. */
function pathChoices(folder: string): string[] {
	const names = folder.split("/").filter(Boolean);
	const [first = "", ...rest] = names;
	const choices = [joinPath(names)];
	for (let from = 1; from < rest.length; from++) {
		choices.push(joinPath([first, "…", ...rest.slice(from)]));
	}
	if (rest.length > 0) {
		choices.push(joinPath(["…", ...rest.slice(-1)]));
	}
	return choices;
}

/** The longest choice that fits two lines at this width. A last folder too
 *  long even alone is cut by the line clamp. */
function ShortPath({ folder }: { folder: string }) {
	const choices = pathChoices(folder);
	const [full = ""] = choices;
	const [shown, setShown] = useState(full);
	// An invisible copy with the same width tries each choice.
	const probe = useCallback(
		(el: HTMLSpanElement) => {
			const fit = () => {
				const lines = MAX_LINES * Number.parseFloat(getComputedStyle(el).lineHeight);
				const all = pathChoices(folder);
				const found = all.find((choice) => {
					el.textContent = choice;
					return el.offsetHeight <= Math.ceil(lines);
				});
				el.textContent = "";
				setShown(found ?? all.at(-1) ?? "");
			};
			const observer = new ResizeObserver(fit);
			// The column, not the probe: its own text must not trigger a new fit.
			observer.observe(el.parentElement ?? el);
			return () => observer.disconnect();
		},
		[folder],
	);
	const cut = shown !== full;
	return (
		<>
			{cut ? <span className="sr-only">{full}</span> : null}
			<span aria-hidden={cut || undefined} title={full} className="line-clamp-2">
				{shown}
			</span>
			<span
				ref={probe}
				aria-hidden="true"
				className="pointer-events-none invisible absolute inset-x-0 top-0"
			/>
		</>
	);
}

interface Props {
	/** Absent in the chat box before the link is redeemed. */
	vault?: string;
	folder: string;
	compact?: boolean;
	/** Files are listed below and need the room: two lines at most. */
	short?: boolean;
}

/** Where the files go. */
function Destination({ vault, folder, compact = false, short = false }: Props) {
	const { t } = useT();
	const value = cn(
		"wrap-anywhere relative min-w-0",
		compact ? "text-foreground" : "text-primary-ink",
	);
	return (
		<dl
			className={cn(
				"grid grid-cols-[auto_1fr] gap-x-2 gap-y-0.5",
				// The consent flow's h2, one step under the title.
				compact ? "font-medium text-sm" : "mb-1 font-semibold text-lg",
			)}
		>
			{vault ? (
				<>
					<dt className="text-muted-foreground">{t("Vault:")}</dt>
					<dd className={value} translate="no">
						<span className={short ? "line-clamp-2" : undefined} title={short ? vault : undefined}>
							{vault}
						</span>
					</dd>
				</>
			) : null}
			<dt className="text-muted-foreground">{t("Path:")}</dt>
			{folder ? (
				<dd className={value} translate="no">
					{short ? <ShortPath folder={folder} /> : pathChoices(folder)[0]}
				</dd>
			) : (
				<dd className={value}>{t("Vault root")}</dd>
			)}
		</dl>
	);
}

export { Destination, pathChoices };
