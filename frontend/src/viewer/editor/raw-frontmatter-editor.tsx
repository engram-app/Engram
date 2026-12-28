import { defaultKeymap } from "@codemirror/commands";
import { yaml } from "@codemirror/lang-yaml";
import { Annotation, EditorState } from "@codemirror/state";
import { EditorView, keymap } from "@codemirror/view";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type * as Y from "yjs";
import { useT } from "@/i18n/locale-provider";
import { type ParsedFrontmatter, parseFrontmatter } from "../../crdt/frontmatter-codec";
import {
	applyParsedFrontmatter,
	emitFrontmatterText,
	frontmatterMaps,
	rawMap,
	readEmitted,
} from "../../crdt/frontmatter-doc";
import { type FrontmatterEmit, frontmatterEmitter } from "../../lib/engram-core";

/** Marks a re-seed from the doc: shown, never committed back. */
const Reseed = Annotation.define<boolean>();

/** Blank text is an empty block (every property removed), not invalid YAML. */
function asBlock(text: string): string {
	if (text.trim() === "") {
		return "";
	}
	return text.endsWith("\n") ? text : `${text}\n`;
}

export const COMMIT_DEBOUNCE_MS = 400;

/**
 * Parse `text` as a frontmatter block and apply it to the doc's frontmatter
 * Y.Map. Returns "invalid" and leaves the Y.Map untouched on a parse
 * failure — last-valid state stays authoritative until the user fixes the
 * YAML. `base` is the block the edit started from: only what differs from it
 * is written (`applyParsedFrontmatter`).
 */
export function commitYaml(
	doc: Y.Doc,
	text: string,
	emit: FrontmatterEmit,
	base: ParsedFrontmatter | null = null,
): "ok" | "invalid" {
	const parsed = parseFrontmatter(asBlock(text), emit);
	if (parsed === null) {
		return "invalid";
	}
	applyParsedFrontmatter(doc, parsed, base);
	return "ok";
}

export function RawFrontmatterEditor({ doc }: { doc: Y.Doc }) {
	const { t } = useT();
	const hostRef = useRef<HTMLDivElement>(null);
	const [invalid, setInvalid] = useState(false);
	// The writer is engram_core.wasm: it loads once per page, and may be refused
	// (no WebAssembly, e.g. iOS Lockdown Mode).
	const [emit, setEmit] = useState<FrontmatterEmit | "unavailable" | null>(null);
	const timer = useRef<ReturnType<typeof setTimeout> | null>(null);

	useEffect(() => {
		let live = true;
		frontmatterEmitter().then(
			(loaded) => live && setEmit(() => loaded),
			() => live && setEmit("unavailable"),
		);
		return () => {
			live = false;
		};
	}, []);

	// Layout, not passive: leaving the page destroys the doc in the page's own
	// effect cleanup, which React runs before a child's. The save on close has to
	// come before that, or it is written to a dead doc and never sent.
	useLayoutEffect(() => {
		const parent = hostRef.current;
		if (!parent || typeof emit !== "function") {
			return;
		}

		const render = () => emitFrontmatterText(doc, emit);
		const readBase = () => readEmitted(doc, emit);
		// The block the doc and this editor last agreed on.
		let base = readBase();
		// The shown text is not valid YAML, so only this editor holds it.
		let unsaved = false;
		const commit = (text: string) => {
			const result = commitYaml(doc, text, emit, base);
			timer.current = null;
			unsaved = result === "invalid";
			setInvalid(unsaved);
			if (!unsaved) {
				base = parseFrontmatter(asBlock(text), emit) ?? base;
				refresh();
			}
		};
		const view = new EditorView({
			state: EditorState.create({
				doc: render(),
				extensions: [
					yaml(),
					keymap.of(defaultKeymap),
					EditorView.updateListener.of((update) => {
						if (!update.docChanged || update.transactions.some((tr) => tr.annotation(Reseed))) {
							return;
						}
						if (timer.current) {
							clearTimeout(timer.current);
						}
						const text = update.state.doc.toString();
						timer.current = setTimeout(() => commit(text), COMMIT_DEBOUNCE_MS);
					}),
				],
			}),
			parent,
		});

		// Re-seed from the maps on remote changes, but only while the editor is
		// unfocused with nothing left to commit: otherwise a remote pill edit
		// yanks the caret mid-type. `commit` re-seeds once it has merged.
		const { values, order } = frontmatterMaps(doc);
		const raws = rawMap(doc);
		function refresh() {
			if (view.hasFocus || timer.current || unsaved) {
				return;
			}
			const next = render();
			if (next !== view.state.doc.toString()) {
				base = readBase();
				view.dispatch({
					changes: { from: 0, to: view.state.doc.length, insert: next },
					annotations: Reseed.of(true),
				});
			}
		}
		values.observeDeep(refresh);
		order.observe(refresh);
		raws.observe(refresh);

		return () => {
			values.unobserveDeep(refresh);
			order.unobserve(refresh);
			raws.unobserve(refresh);
			if (timer.current) {
				// Closed before the debounce ran: save now, or the edit is lost.
				clearTimeout(timer.current);
				timer.current = null;
				commitYaml(doc, view.state.doc.toString(), emit, base);
			}
			view.destroy();
		};
	}, [doc, emit]);

	return (
		<section aria-label={t("Frontmatter (raw YAML)")}>
			<div className="select-none px-3 pt-2 font-mono text-muted-foreground text-xs">---</div>
			<div ref={hostRef} className="px-1" />
			<div className="select-none px-3 pb-2 font-mono text-muted-foreground text-xs">---</div>
			{emit === "unavailable" ? (
				<p className="px-3 pb-1 text-destructive text-xs">{t("Something went wrong")}</p>
			) : null}
			{invalid ? (
				<p className="px-3 pb-1 text-destructive text-xs">{t("Invalid YAML — not saved yet")}</p>
			) : null}
		</section>
	);
}
