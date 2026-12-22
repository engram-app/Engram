import { defaultKeymap } from "@codemirror/commands";
import { yaml } from "@codemirror/lang-yaml";
import { Annotation, EditorState } from "@codemirror/state";
import { EditorView, keymap } from "@codemirror/view";
import { useEffect, useRef, useState } from "react";
import type * as Y from "yjs";
import { useT } from "@/i18n/locale-provider";
import { parseFrontmatter } from "../../crdt/frontmatter-codec";
import {
	applyParsedFrontmatter,
	emitFrontmatterText,
	frontmatterMaps,
} from "../../crdt/frontmatter-doc";
import { type FrontmatterEmit, frontmatterEmitter } from "../../lib/engram-core";

/** Marks a re-seed from the doc: shown, never committed back. */
const Reseed = Annotation.define<boolean>();

const asBlock = (text: string) => (text === "" || text.endsWith("\n") ? text : `${text}\n`);

export const COMMIT_DEBOUNCE_MS = 400;

/**
 * Parse `text` as a frontmatter block and apply it to the doc's frontmatter
 * Y.Map. Returns "invalid" and leaves the Y.Map untouched on a parse
 * failure — last-valid state stays authoritative until the user fixes the
 * YAML. `base` is the text the edit started from: only what differs from it
 * is written (`applyParsedFrontmatter`).
 */
export function commitYaml(doc: Y.Doc, text: string, base?: string): "ok" | "invalid" {
	const parsed = parseFrontmatter(asBlock(text));
	if (parsed === null) {
		return "invalid";
	}
	applyParsedFrontmatter(doc, parsed, base === undefined ? null : parseFrontmatter(asBlock(base)));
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

	useEffect(() => {
		const parent = hostRef.current;
		if (!parent || typeof emit !== "function") {
			return;
		}

		const render = () => emitFrontmatterText(doc, emit);
		// The text the doc and this editor last agreed on.
		let base = render();
		const commit = (text: string) => {
			const result = commitYaml(doc, text, base);
			timer.current = null;
			setInvalid(result === "invalid");
			if (result === "ok") {
				base = text;
				refresh();
			}
		};
		const view = new EditorView({
			state: EditorState.create({
				doc: base,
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
		function refresh() {
			if (view.hasFocus || timer.current) {
				return;
			}
			const next = render();
			if (next !== view.state.doc.toString()) {
				base = next;
				setInvalid(false);
				view.dispatch({
					changes: { from: 0, to: view.state.doc.length, insert: next },
					annotations: Reseed.of(true),
				});
			}
		}
		values.observeDeep(refresh);
		order.observe(refresh);

		return () => {
			values.unobserveDeep(refresh);
			order.unobserve(refresh);
			if (timer.current) {
				clearTimeout(timer.current);
				timer.current = null;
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
