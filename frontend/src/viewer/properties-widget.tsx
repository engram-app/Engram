import { ChevronRight, Plus } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import type * as Y from "yjs";
import { HelpTip } from "@/components/help-tip";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { useT } from "@/i18n/locale-provider";
import { Trans } from "@/i18n/trans";
import { notify } from "@/lib/notify";
import { FIELD_TEXT } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import {
	addKey,
	fieldKeyLabel,
	frontmatterMaps,
	isOkfMatch,
	isTaken,
	OKF_FIELD_HELP,
	type PropertyRow,
	readRows,
	removeKey,
	renameKey,
	setType,
	setValue,
} from "../crdt/frontmatter-doc";
import { htmlInputType, PropertyField } from "./property-fields";
import { type Focusable, PropertyTypeMenu } from "./property-type-menu";
import { coerceValue, effectiveType, type PropertyType } from "./property-types";
import { RenameInput } from "./tree-actions/rename-input";
import { useFrontmatterEmitter } from "./use-frontmatter-emitter";

// Obsidian's --metadata-label-width is 9em against the 16px root, so 144px,
// and it does NOT shrink — long values never squeeze the key column. The right
// border is Obsidian's --metadata-divider turned on: stock Obsidian ships it
// at 0 width, which leaves an empty value as an invisible target with no hint
// that the row is even editable.
const KEY_CELL = "flex min-h-7 min-w-0 items-center overflow-hidden border-border border-r";

// One box per row so the key/value boundary and the row boundary both read.
// Each row is a subgrid of the list, so every key cell shares one column that
// is as wide as the longest key (capped at half the width; longer truncates).
const ROW = "col-span-2 grid grid-cols-subgrid items-stretch rounded-md border border-border";

// A key's name, committed or being authored. field-sizing-content sizes the
// input to its text, which is what lets the key column fit the longest key.
const KEY_INPUT = `field-sizing-content min-w-0 max-w-full border-0 bg-transparent px-2 py-1 outline-none ${FIELD_TEXT}`;

// The value side of a row.
const VALUE_CELL = "flex min-h-7 items-center gap-1 pl-2";

// Anything this editor opens that renders outside its own DOM subtree. Treated
// as "inside" for the click-away rule.
const PORTALLED_SURFACES =
	'[data-radix-popper-content-wrapper],[role="menu"],[role="listbox"],[role="dialog"]';

/**
 * The property's name, editable in place like Obsidian's key input.
 *
 * A button until tapped, then RenameInput, the same swap the inline title
 * does: see CELL_BUTTON in property-fields.tsx for why a live input at rest
 * broke iOS's prev/next arrows. RenameInput keeps its own draft, so a remote
 * edit elsewhere in the doc cannot rewrite the text under the caret. A
 * rejected rename (a name already taken) closes back to the old name with a
 * toast rather than leaving a name the doc does not have.
 */
function PropertyKeyInput({
	doc,
	name,
	okf,
	handleRef,
}: {
	doc: Y.Doc;
	name: string;
	/** Key Engram reads AND whose value is the shape that field needs. */
	okf: boolean;
	/** Hands the row (where the type menu lives) a way to put the caret in
	 *  this name. Focusing it OPENS the editor: the name is a button at rest,
	 *  and focusing the button would leave the next keystroke nowhere. */
	handleRef?: (handle: Focusable | null) => void;
}) {
	const { t } = useT();
	const [editing, setEditing] = useState(false);
	const emit = useFrontmatterEmitter(editing);
	useEffect(() => {
		handleRef?.({ focus: () => setEditing(true) });
		return () => handleRef?.(null);
	}, [handleRef]);
	const label = t("Rename {name}", { name });
	// Highlighted when Engram READS the key rather than merely storing it.
	// No tooltip: the `?` beside the heading is where the explanation lives,
	// and a per-key hover repeating it is noise on every row.
	const look = cn(KEY_INPUT, "truncate", okf ? "text-primary-ink" : "text-muted-foreground");

	if (!editing) {
		return (
			<button
				type="button"
				aria-label={label}
				className={cn(look, "cursor-text text-left")}
				onClick={() => setEditing(true)}
			>
				{name}
			</button>
		);
	}

	return (
		<RenameInput
			initial={name}
			label={label}
			commitOnBlur
			className={cn(look, "rounded-none")}
			onCommit={(next) => {
				setEditing(false);
				// Refusing is right; refusing in silence is not. In a chromeless
				// field a name snapping back is easy to miss, and the user walks away
				// believing the rename landed.
				if (!renameKey(doc, name, next, typeof emit === "function" ? emit : null)) {
					notify.error(
						isTaken(doc, next)
							? t("A property named \u0022{name}\u0022 already exists", { name: next })
							: t("Cannot rename \u0022{name}\u0022: invalid YAML", { name }),
					);
				}
			}}
			onCancel={() => setEditing(false)}
		/>
	);
}

interface Props {
	doc: Y.Doc;
	/**
	 * Show the editor even with no properties yet, for the `---` gesture.
	 * LOCAL-ONLY state: an "open but empty" block must never reach the Y.Doc,
	 * or every other device would grow an empty properties section.
	 */
	draft?: boolean;
	/** Focus left the editor with nothing added — the draft should close. */
	onAbandonDraft?: () => void;
}

/** What the `?` beside the Properties heading says.
 *
 *  Two questions, in the order someone actually asks them: what IS this block,
 *  and does what I put in it matter. The second is the reason this exists --
 *  most keys are stored and handed back unchanged, but a handful are read,
 *  indexed and used by search, and nothing on screen said which. */
function PropertiesHelp() {
	const { t, renderedLocale } = useT();
	return (
		<>
			<p>
				<Trans
					text="Properties are the note's {frontmatter}: a block at the very top of the file, fenced by {fence}. Obsidian shows the same block as Properties, so a note edited in either place reads the same in both."
					slots={{
						frontmatter: <strong>{t("frontmatter")}</strong>,
						fence: <code>---</code>,
					}}
				/>
			</p>
			<p className="mt-2">
				<Trans
					text="Every property you add is stored and synced. These are the ones Engram also {reads} — it indexes them into their own columns and search uses them, so filling them in does more than record a note about the note:"
					slots={{ reads: <strong>{t("reads")}</strong> }}
				/>
			</p>
			<dl className="mt-2 space-y-1">
				{OKF_FIELD_HELP.map(({ key, aliases, expectsLabel, what }) => {
					// The key's name in the UI language (generated, frontmatter-keys.ts):
					// the backend reads `種類` as `type`, so the help says so.
					const local = fieldKeyLabel(key, renderedLocale);
					return (
						<div key={key} className="flex gap-2">
							<dt className="w-24 shrink-0 font-mono text-foreground">{key}</dt>
							<dd className="flex-1 text-muted-foreground">
								{t("{what} Wants {expectsLabel}.", {
									what: t(what),
									expectsLabel: t(expectsLabel),
								})}

								{local !== undefined && local !== key ? (
									<span className="block opacity-80">
										{t("use {alias} or {key}", { alias: `\`${local}\``, key: `\`${key}\`` })}
									</span>
								) : null}

								{aliases.length > 0 ? (
									<span className="block opacity-80">
										{t("also accepts {aliases}", {
											aliases: aliases.map((a) => `\`${a}\``).join(` ${t("or")} `),
										})}
									</span>
								) : null}
							</dd>
						</div>
					);
				})}
			</dl>
			<p className="mt-2">
				{t(
					"A nested name such as {example} cannot be edited here or in Obsidian; only a raw edit, MCP or an AI writes it.",
					{ example: "generated.at" },
				)}
			</p>
			<p className="mt-2">
				<Trans
					text="These field names come from the {okf}, an open standard that Engram follows. Using them keeps your notes portable to any other app that reads OKF. Any other name is yours to invent; it syncs like everything else."
					slots={{
						okf: (
							<a
								href="https://github.com/GoogleCloudPlatform/knowledge-catalog/tree/main/okf"
								target="_blank"
								rel="noreferrer noopener"
								className="text-primary-ink underline underline-offset-2"
							>
								{t("Open Knowledge Format")}
							</a>
						),
					}}
				/>
			</p>
		</>
	);
}

export function PropertiesWidget({ doc, draft = false, onAbandonDraft }: Props) {
	const { t } = useT();
	const [rows, setRows] = useState<PropertyRow[]>(() => readRows(doc));
	const newKeyRef = useRef<HTMLInputElement>(null);
	const addButtonRef = useRef<HTMLButtonElement>(null);
	// Holds whichever control the chosen type renders — a checkbox is a
	// button, not an input, so this is widened to HTMLElement.
	const newValueRef = useRef<HTMLElement | null>(null);
	const rootRef = useRef<HTMLElement>(null);
	const detailsRef = useRef<HTMLDetailsElement>(null);
	// Key inputs by property name, so choosing a type can put the caret on the
	// name it belongs to. Keyed by name rather than index: a rename swaps the
	// key and an index would then point at a different row.
	const keyEls = useRef(new Map<string, Focusable>());

	useEffect(() => {
		const refresh = () => setRows(readRows(doc));
		const { values, order, types } = frontmatterMaps(doc);
		values.observeDeep(refresh);
		order.observe(refresh);
		types.observe(refresh);
		refresh();
		return () => {
			values.unobserveDeep(refresh);
			order.unobserve(refresh);
			types.unobserve(refresh);
		};
	}, [doc]);

	const [newKey, setNewKey] = useState("");
	const [newValue, setNewValue] = useState("");
	const [newType, setNewType] = useState<PropertyType>("text");
	// Obsidian shows no placeholder row: the list is exactly the properties you
	// have, and "Add property" appends one to author. `adding` is that row.
	const [adding, setAdding] = useState(false);

	const cancelAdding = () => {
		setNewKey("");
		setNewValue("");
		// Every new property starts as text. The picker is per-property, not a
		// mode, so carrying the last choice forward silently typed the next
		// property as whatever the previous one happened to be. This is the only
		// path that closes the row (commit, Escape and click-away all land here),
		// so resetting once here covers reopening from anywhere.
		setNewType("text");
		setAdding(false);
		// Always tell the parent the row is gone, committed or not. `draft` is a
		// REQUEST to open, and the parent lowers its flag here; leaving it raised
		// latches the editor shut, because asking again just sets an unchanged
		// flag and React bails out. The `---` gesture would then eat the user's
		// three characters and open nothing.
		onAbandonDraft?.();
	};

	/**
	 * `duplicate` is NOT a failure to discard — the user typed a real name that
	 * happens to be taken. Collapsing it into "nothing was entered" threw away
	 * both the key and the value they had just typed.
	 */
	const commitNewKey = (): "committed" | "empty" | "duplicate" => {
		const key = newKey.trim();
		if (key === "") {
			return "empty";
		}
		if (!addKey(doc, newKey, newType)) {
			notify.error(t("A property named \u0022{name}\u0022 already exists", { name: key }));
			return "duplicate";
		}
		if (newValue !== "") {
			setValue(doc, key, coerceValue(newValue, newType));
		}
		cancelAdding();
		return "committed";
	};

	// Read by the click-away effect, which must not re-subscribe on every
	// keystroke just to see the latest text.
	const leaving = useRef<{ commit: typeof commitNewKey; cancel: () => void } | null>(null);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Writing during render is the point: it keeps the callback identity stable so the consuming effect does not re-fire on every render. See the comment above.
	leaving.current = { commit: commitNewKey, cancel: cancelAdding };

	// The `---` gesture means "I want a property", so it opens the new row
	// directly rather than making the user find the button.
	useEffect(() => {
		if (draft) {
			// biome-ignore lint/nursery/useReactCompiler: opening the new-property row is a reaction to the `---` gesture, not derived state -- `adding` is also cleared by cancelAdding() while `draft` is still set, so deriving it from `draft` would make the row impossible to close.
			setAdding(true);
		}
	}, [draft]);

	useEffect(() => {
		if (!adding) {
			return;
		}
		// The block may be COLLAPSED. Its contents are then not rendered, so
		// focus() is a no-op and the note menu's "Add property" looks like it did
		// nothing — while the dismiss listener is armed, so the next click outside
		// quietly throws the row away. Opening first is what makes the command
		// visible. Set imperatively because `details` is uncontrolled here on
		// purpose: React must not own the state the user toggles.
		if (detailsRef.current) {
			detailsRef.current.open = true;
		}
		newKeyRef.current?.focus();
	}, [adding]);

	// An empty draft closes as soon as the user goes elsewhere. Watched on the
	// document rather than as an onBlur prop: clicking dead space blurs the
	// input without focusing anything, so a relatedTarget check would miss the
	// most ordinary way to dismiss this. pointerdown covers the mouse, focusin
	// covers tabbing away. Reads the doc, not `rows`, so a key added in this
	// same interaction already counts.
	useEffect(() => {
		if (!adding) {
			return;
		}
		const dismiss = (event: Event) => {
			const root = rootRef.current;
			const target = event.target instanceof Element ? event.target : null;
			if (!root || root.contains(target)) {
				return;
			}
			// Radix portals menus to document.body, so a click on a type option is
			// physically outside `root` while being very much inside this editor.
			// Without this the type picker destroyed the draft it was opened from.
			if (target?.closest?.(PORTALLED_SURFACES)) {
				return;
			}
			// A half-filled row is still the user's work, so leaving saves it
			// rather than throwing it away. Only a row with no key at all counts
			// as "never mind"; a name that collides keeps the row open so the
			// user can fix it instead of losing what they typed.
			const outcome = leaving.current?.commit();
			if (outcome !== "empty") {
				return;
			}
			leaving.current?.cancel();
		};
		document.addEventListener("pointerdown", dismiss);
		document.addEventListener("focusin", dismiss);
		return () => {
			document.removeEventListener("pointerdown", dismiss);
			document.removeEventListener("focusin", dismiss);
		};
		// `doc` and `onAbandonDraft` are reached through `leaving`, so they are
		// deliberately not deps — re-subscribing on every keystroke would be
		// churn for no behaviour change.
	}, [adding]);

	// A note with no frontmatter gets no bordered strip of nothing. Returning
	// null keeps the component MOUNTED and its Yjs observers live, so the
	// widget reappears the moment a key arrives from a remote peer or the raw
	// editor. Unmounting it at the call site instead would leave nobody
	// listening for that.
	if (rows.length === 0 && !draft && !adding) {
		return null;
	}

	return (
		// Row geometry is Obsidian's app.css: 3px between rows, a 9em key column,
		// 28px row height. The vertical rhythm around the block is NOT theirs.
		//
		// Equal 24px air on both sides of the block, tuned by eye. Up top that is
		// pt-5 against the title's own pb-1; below it is pb-1 plus CodeMirror's
		// 20px top padding, which is why the two paddings are not the same number.
		// Obsidian can nest this inside .cm-content and let one padding do both
		// jobs; ours is a sibling above the editor, so anything set here stacks on
		// top of that 20px instead of sharing it.
		<section className="mb-0 px-5 pt-5 pb-1" data-testid="note-properties" ref={rootRef}>
			{/* Obsidian's collapsible "Properties" heading. `details` carries the
			    open/closed state, the disclosure semantics and the keyboard
			    handling for free, so there is no state to hold here — and unlike a
			    button + conditional render, the rows stay in the DOM while closed,
			    which keeps the Yjs-driven `rows` and its observers untouched.

			    Marker hidden both ways: `list-none` covers Firefox, the
			    ::-webkit-details-marker rule covers Safari. */}
			<details ref={detailsRef} open className="group/props">
				{/* biome-ignore lint/a11y/noStaticElementInteractions: <summary> is NOT a
				    static element -- it is natively focusable and has activation
				    behaviour, which is exactly why this handler has to exist. The rule's
				    element list simply does not know about it; the keyboard path it
				    would ask for is already native. */}
				<summary
					data-testid="note-properties-toggle"
					// The `?` lives in here so it sits with the label. Cancel the toggle
					// for clicks that came from it, or reading the help collapses the
					// thing you asked about.
					//
					// preventDefault is safe HERE and nowhere earlier. Radix opens the
					// popover from the button's own handler, which has already run by the
					// time this bubbles to the summary; doing it in a capture-phase
					// listener instead hands Radix a default-prevented click, which it
					// ignores, and the popover never opens at all.
					//
					// Mostly belt and braces: a <button> inside a <summary> is the
					// innermost element WITH activation behaviour, so the summary's never
					// runs -- verified in Chromium, with Firefox and Safari 17+ agreeing.
					// It still matters for Safari 16, and for happy-dom, which toggles
					// regardless and is what the unit test observes.
					onClick={(e) => {
						if (e.target instanceof Element && e.target.closest("[data-properties-help]")) {
							e.preventDefault();
						}
					}}
					className="group/summary flex cursor-pointer list-none items-center gap-1 pb-1 font-semibold text-base text-muted-foreground hover:text-foreground [&::-webkit-details-marker]:hidden"
				>
					{/* The chevron hangs in the section's own left padding (14px icon +
					    4px gap) so the WORD "Properties" starts on the same x as the
					    title above it. Left in the flow it pushed the label 18px right
					    of everything else and read as a nested item.

					    Revealed on hover, and on keyboard focus too — the summary is
					    focusable, so hover alone leaves a tabbing user pressing Enter
					    on a control with no visible affordance. Faded rather than
					    `hidden`: it keeps its box, so the label never jumps. */}
					<ChevronRight
						aria-hidden="true"
						className="-ml-[18px] size-3.5 opacity-100 transition-[opacity,rotate] group-open/props:rotate-90 group-open/props:opacity-0 group-open/props:group-hover/summary:opacity-100 group-open/props:group-focus-visible/summary:opacity-100"
					/>
					{t("Properties")}
					{/* Inside the summary so it sits with the label — which means a
					    click on it would also fire the summary's default action and
					    COLLAPSE the thing you just asked about.

					    Undone rather than prevented -- see the ref above for why
					    preventDefault is not available here. */}
					<span className="ml-1 inline-flex align-middle">
						<HelpTip label={t("About properties")} align="start">
							<PropertiesHelp />
						</HelpTip>
					</span>
				</summary>
				<dl className="grid grid-cols-[fit-content(50%)_1fr] gap-y-[3px]">
					{rows.map((row) => {
						const type = effectiveType(row.value, row.typeOverride);
						return (
							<div key={row.key} className={ROW} data-testid={`property-row-${row.key}`}>
								<dt className={KEY_CELL}>
									<PropertyTypeMenu
										value={type}
										onChange={(next) => setType(doc, row.key, next)}
										focusAfterSelect={() => keyEls.current.get(row.key) ?? null}
										onRemove={() => removeKey(doc, row.key)}
										focusAfterRemove={() => {
											const i = rows.findIndex((r) => r.key === row.key);
											const next = rows[i + 1] ?? rows[i - 1];
											return (next && keyEls.current.get(next.key)) ?? addButtonRef.current;
										}}
									/>
									<PropertyKeyInput
										doc={doc}
										name={row.key}
										okf={isOkfMatch(row.key, type, row.value)}
										handleRef={(handle) => {
											if (handle) {
												keyEls.current.set(row.key, handle);
											} else {
												keyEls.current.delete(row.key);
											}
										}}
									/>
								</dt>
								<dd className={VALUE_CELL}>
									<PropertyField
										type={type}
										value={row.value}
										label={row.key}
										onCommit={(v) => setValue(doc, row.key, v)}
									/>
								</dd>
							</div>
						);
					})}

					{/* The row being authored. Same geometry as a committed one, so
				    naming a property looks like the row it is about to become. */}
					{adding ? (
						<div className={ROW} data-testid="new-property-row">
							<dt className={KEY_CELL}>
								<PropertyTypeMenu
									value={newType}
									onChange={(next) => {
										if (next === newType) {
											return;
										}
										setNewType(next);
										// Reset the pending value with the type. A half-typed
										// string means nothing to the new control (a date input
										// silently drops "hello"), and an unchecked checkbox has
										// to commit `false` rather than commit nothing at all —
										// commitNewKey skips an empty value.
										setNewValue(next === "checkbox" ? "false" : "");
									}}
									focusAfterSelect={() => newKeyRef.current}
								/>
								<input
									ref={newKeyRef}
									className={cn(
										KEY_INPUT,
										"text-muted-foreground placeholder:text-muted-foreground/60",
									)}
									placeholder={t("Property name")}
									autoComplete="off"
									// Enter moves on to the value; see onKeyDown.
									enterKeyHint="next"
									value={newKey}
									onChange={(e) => setNewKey(e.target.value)}
									// Enter moves ALONG the row rather than committing —
									// committing from the key would close the row before its
									// value could be typed.
									onKeyDown={(e) => {
										if (e.key === "Enter") {
											e.preventDefault();
											newValueRef.current?.focus();
										} else if (e.key === "Escape") {
											e.preventDefault();
											cancelAdding();
										}
									}}
								/>
							</dt>
							<dd className={VALUE_CELL}>
								{newType === "checkbox" ? (
									<Checkbox
										ref={(el) => {
											newValueRef.current = el;
										}}
										aria-label={t("New property value")}
										// Every other value control here cancels on Escape. Without
										// this the checkbox branch swallowed it, and tabbing away
										// then COMMITTED the property the user was cancelling.
										// Radix preventDefaults Enter, but composeEventHandlers
										// runs this first, so Enter still commits.
										onKeyDown={(e) => {
											if (e.key === "Enter") {
												e.preventDefault();
												commitNewKey();
											} else if (e.key === "Escape") {
												e.preventDefault();
												cancelAdding();
											}
										}}
										checked={newValue === "true"}
										onCheckedChange={(c) => setNewValue(c === true ? "true" : "false")}
									/>
								) : (
									<input
										ref={(el) => {
											newValueRef.current = el;
										}}
										type={htmlInputType(newType)}
										aria-label={t("New property value")}
										className={cn(
											"w-full min-w-0 border-0 bg-transparent py-1 pr-2 text-foreground outline-none placeholder:text-muted-foreground/60",
											FIELD_TEXT,
										)}
										// A date/datetime/number input draws its own skeleton
										// (mm/dd/yyyy, the spinner); a placeholder on top of that
										// is noise, and browsers ignore it anyway.
										placeholder={newType === "text" || newType === "list" ? t("Value") : undefined}
										autoComplete="off"
										enterKeyHint="done"
										value={newValue}
										onChange={(e) => setNewValue(e.target.value)}
										onKeyDown={(e) => {
											if (e.key === "Enter") {
												e.preventDefault();
												commitNewKey();
											} else if (e.key === "Escape") {
												e.preventDefault();
												cancelAdding();
											}
										}}
									/>
								)}
							</dd>
						</div>
					) : null}
				</dl>

				<Button
					type="button"
					variant="ghost"
					size="sm"
					ref={addButtonRef}
					aria-label={t("Add property")}
					className="mt-2"
					onClick={() => setAdding(true)}
				>
					<Plus data-icon="inline-start" aria-hidden="true" />
					{t("Add property")}
				</Button>
			</details>
		</section>
	);
}
