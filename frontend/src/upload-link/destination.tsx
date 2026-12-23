import { useCallback, useState } from "react";
import { useT } from "@/i18n/locale-provider";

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

const asIs = (path: string) => path;

/** The longest choice that fits `lines` at this width, inside a `relative`
 *  parent. A last folder too long even alone is cut by the clamp. */
function FittedPath({
	folder,
	lines,
	text = asIs,
}: {
	folder: string;
	lines: 1 | 2;
	/** The words around the path, which take room too. */
	text?: (path: string) => string;
}) {
	const choices = pathChoices(folder);
	const [fits, setFits] = useState(0);
	const index = Math.min(fits, choices.length - 1);
	// An invisible copy with the same width tries each choice.
	const probe = useCallback(
		(el: HTMLSpanElement) => {
			const fit = () => {
				const max = lines * Number.parseFloat(getComputedStyle(el).lineHeight);
				const all = pathChoices(folder);
				const found = all.findIndex((choice) => {
					el.textContent = text(choice);
					return el.offsetHeight <= Math.ceil(max);
				});
				el.textContent = "";
				setFits(found === -1 ? all.length - 1 : found);
			};
			const observer = new ResizeObserver(fit);
			// The parent, not the probe: its own text must not trigger a new fit.
			observer.observe(el.parentElement ?? el);
			return () => observer.disconnect();
		},
		[folder, lines, text],
	);
	const full = choices[0] ?? "";
	return (
		<>
			{index > 0 ? <span className="sr-only">{text(full)}</span> : null}
			<span
				aria-hidden={index > 0 || undefined}
				title={full}
				className={lines === 1 ? "block truncate" : "line-clamp-2"}
			>
				{text(choices[index] ?? full)}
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
	vault: string;
	folder: string;
	/** Files are listed below and need the room: two lines at most. */
	short?: boolean;
}

/** Where the files go, on the page. */
function Destination({ vault, folder, short = false }: Props) {
	const { t } = useT();
	const value = "wrap-anywhere relative min-w-0 text-primary-ink";
	return (
		// The consent flow's h2, one step under the title.
		<dl className="mb-1 grid grid-cols-[auto_1fr] gap-x-2 gap-y-0.5 font-semibold text-lg">
			<dt className="text-muted-foreground">{t("Vault:")}</dt>
			<dd className={value} translate="no">
				<span className={short ? "line-clamp-2" : undefined} title={short ? vault : undefined}>
					{vault}
				</span>
			</dd>
			<dt className="text-muted-foreground">{t("Path:")}</dt>
			{folder ? (
				<dd className={value} translate="no">
					{short ? <FittedPath folder={folder} lines={2} /> : pathChoices(folder)[0]}
				</dd>
			) : (
				<dd className={value}>{t("Vault root")}</dd>
			)}
		</dl>
	);
}

export { Destination, FittedPath, pathChoices };
