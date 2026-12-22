import { closeBrackets, closeBracketsKeymap } from "@codemirror/autocomplete";
import { defaultKeymap } from "@codemirror/commands";
import { markdown, markdownLanguage } from "@codemirror/lang-markdown";
import { defaultHighlightStyle, syntaxHighlighting } from "@codemirror/language";
import { search, searchKeymap } from "@codemirror/search";
import { Compartment, EditorState, Prec } from "@codemirror/state";
import { oneDarkTheme } from "@codemirror/theme-one-dark";
import { drawSelection, EditorView, keymap } from "@codemirror/view";
import { useCallback, useEffect, useRef } from "react";
import { yCollab, yUndoManagerKeymap } from "y-codemirror.next";
import type { Awareness } from "y-protocols/awareness";
import type * as Y from "yjs";
import { requestVaultId } from "@/api/request-vault";
import { useStableT, useT } from "@/i18n/locale-provider";
import type { Translate } from "@/i18n/translate";
import { notify } from "@/lib/notify";
import { useAttachments, useUploadAttachment } from "../api/queries";
import { undoManagerFor } from "../crdt/undo";
import { useTheme } from "../theme/theme-provider";
import { loadAttachmentUrl, resolveAttachmentTarget } from "./attachment-blob";
import { announceUploads, uploadFilesTo } from "./attachment-upload/upload-files";
import { refreshAttachmentEmbeds } from "./editor/attachment-embed";
import { indentKeymap } from "./editor/format-commands";
import { frontmatterShortcut } from "./editor/frontmatter-shortcut";
import { headingFoldWith, noParagraphFold } from "./editor/heading-fold";
import { itemDrop } from "./editor/item-drop";
import { toolbarScrollMargin } from "./editor/keyboard-bar";
import { livePreviewExtensions } from "./editor/live-preview";
import { translator, translatorCompartment } from "./editor/translator";
import { type DraggedVaultItem, linkTextFor } from "./vault-item-drag";

// height:auto + overflow:visible hand scrolling to the page's ScrollArea, so
// the inline title and properties scroll with the text instead of staying
// pinned above it. CodeMirror still viewport-renders against the scrolling
// ancestor. 16px on .cm-content prevents iOS Safari auto-zoom. Transparent
// background so the card shows through.
const editorTheme = EditorView.theme({
	// color: oneDarkTheme paints the root #abb2bf, which only plain paragraphs
	// inherit (headings and lists take --atomic-editor-fg), so in dark mode body
	// text read dimmer than the rest. One body colour for every line, both modes.
	"&": { height: "auto", backgroundColor: "transparent", color: "var(--atomic-editor-fg)" },
	".cm-scroller": {
		fontFamily: "inherit",
		// Inert while the page owns the scrollbar; the styling rules below are
		// likewise inert but cost nothing and matter again if this is reverted.
		overflow: "visible",
		backgroundColor: "transparent",
		scrollbarWidth: "thin",
		scrollbarColor: "var(--border) transparent",
	},
	".cm-scroller::-webkit-scrollbar": { width: "10px", height: "10px" },
	".cm-scroller::-webkit-scrollbar-track": { backgroundColor: "transparent" },
	".cm-scroller::-webkit-scrollbar-thumb": {
		backgroundColor: "var(--border)",
		borderRadius: "9999px",
		border: "1px solid transparent",
		backgroundClip: "padding-box",
	},
	".cm-gutters": { backgroundColor: "transparent", border: "none" },
	".cm-content": { fontSize: "16px", padding: "20px 20px 30vh" },
	// The find/replace fields. CodeMirror's base theme sets them to 70% (~11px),
	// which iOS zooms on focus; 16px matches .cm-content for the same reason.
	".cm-textfield": { fontSize: "16px" },
});

export type EditorMode = "rendered" | "raw";

export interface NoteEditorProps {
	ytext: Y.Text;
	awareness: Awareness;
	mode: EditorMode;
	resolveWikiLink: (name: string) => string;
	/** Click-to-open a wikilink target — router-navigates from the React tree. */
	openWikiLink: (name: string) => void;
	/** Vault-wide note paths for `[[` autocomplete (see editor/wiki-completion.ts). */
	wikiCompletionPaths: () => string[];
	/** See LivePreviewOpts.openMarkdownLink. */
	openMarkdownLink: (href: string) => boolean;
	/** Reaches the live EditorView out to a caller (e.g. the formatting toolbar). */
	onView?: (view: EditorView | null) => void;
	/**
	 * `---` was typed on the first line. Return true to accept the gesture, in
	 * which case the fence is removed from the body; false leaves it as an
	 * ordinary horizontal rule. See `editor/frontmatter-shortcut`.
	 */
	onFrontmatterShortcut?: () => boolean;
}

// One shared compartment instance: reconfiguring it swaps the decoration layer
// without recreating the view, so yCollab stays attached to the same Y.Text.
// The base extensions (below) NEVER include a markdown language -- the
// compartment is the ONLY source of the markdown grammar, in both modes, so
// creating the view in either mode and later switching leaves the doc with a
// working language either way.
export const decorationsCompartment = new Compartment();

/**
 * The per-mode compartment payload. Rendered mode gets the full live-preview
 * extension set (markdown language + atomic decorations); raw mode gets a
 * plain markdown language only, no decorations. Exported so tests can drive
 * `decorationsCompartment.reconfigure(...)` directly against a mounted view.
 */
export function decorationsFor(
	mode: EditorMode,
	resolveWikiLink: (name: string) => string,
	openWikiLink: (name: string) => void,
	wikiCompletionPaths: () => string[],
	openMarkdownLink: (href: string) => boolean,
	resolveAttachment?: (target: string) => string | null,
) {
	return mode === "rendered"
		? livePreviewExtensions({
				resolveWikiLink,
				openWikiLink,
				wikiCompletionPaths,
				openMarkdownLink,
				attachments: resolveAttachment
					? { resolve: resolveAttachment, load: loadAttachmentUrl }
					: undefined,
			})
		: [markdown({ base: markdownLanguage, extensions: noParagraphFold })];
}

/**
 * Build the initial EditorState for a CRDT-bound editor.
 *
 * CRITICAL: `doc` MUST be seeded with `ytext.toString()`. y-codemirror.next's
 * ySync plugin only forwards INCREMENTAL Y.Text deltas into the view — it does
 * not insert content that already exists in the Y.Text when the binding
 * attaches. So an editor created with an empty doc against a non-empty Y.Text
 * (loaded from IndexedDB, or a STEP2 that landed before mount) renders blank
 * forever. Seeding the doc to the current Y.Text content is the canonical
 * yCollab setup and the fix for the "editor is empty but the note has content"
 * bug. Exported so it can be unit-tested without a DOM (EditorState is pure).
 */
export function buildEditorState(
	ytext: Y.Text,
	awareness: Awareness,
	dark: boolean,
	mode: EditorMode,
	resolveWikiLink: (name: string) => string,
	openWikiLink: (name: string) => void,
	wikiCompletionPaths: () => string[],
	openMarkdownLink: (href: string) => boolean,
	translateText: Translate,
	onFrontmatterShortcut?: () => boolean,
	resolveAttachment?: (target: string) => string | null,
	drop?: Parameters<typeof itemDrop>[0],
): EditorState {
	return EditorState.create({
		doc: ytext.toString(),
		extensions: [
			...(onFrontmatterShortcut ? [frontmatterShortcut(onFrontmatterShortcut)] : []),
			// Sidebar note/attachment dropped on the text becomes a link/embed. Base
			// (not the mode compartment) so it also works in Raw mode.
			...(drop ? [itemDrop(drop)] : []),
			// CodeMirror's content DOM turns spellcheck, autocorrect,
			// autocapitalize and writing suggestions off by default (it's built
			// for code, not prose). This is a markdown/prose editor, so turn them
			// back on. Spellcheck is the only squiggly-underline signal this
			// editor gets. The other three matter most on iPhone: with prediction
			// off, iOS fills the empty QuickType row with a site AutoFill
			// suggestion, and tapping it closes the keyboard. No `autocomplete`:
			// it is only defined for form controls, not a contenteditable. The
			// raw frontmatter editor keeps CodeMirror's defaults (YAML keys must
			// not be capitalised or corrected).
			EditorView.contentAttributes.of({
				spellcheck: "true",
				autocorrect: "on",
				autocapitalize: "sentences",
				writingsuggestions: "true",
			}),
			// The editable region is a textbox; unnamed, a screen reader says only
			// "edit text". Read from the translator facet so a language switch
			// (which swaps the compartment) renames it without a rebuild.
			EditorView.contentAttributes.compute([translator], (state) => {
				// Bound to `t` so the i18n key scanner sees the literal.
				const t = state.facet(translator);
				return { "aria-label": t("Note text") };
			}),
			// Scroll the caret into view above the mobile formatting toolbar.
			toolbarScrollMargin,
			drawSelection(),
			EditorView.lineWrapping,
			// Base, not the mode compartment: the fold service comes from
			// markdown() in BOTH modes, so Raw gets collapsible headings too.
			headingFoldWith(translateText),
			// Strings drawn by widgets and tooltips read this (editor/translator.ts).
			translatorCompartment.of(translator.of(translateText)),
			Prec.highest(keymap.of(yUndoManagerKeymap)),
			// Obsidian/VS Code-style bracket behavior: typing ( [ { ' " ` inserts
			// the closer, typing the closer over an auto-inserted one skips it,
			// and typing an opener with a selection SURROUNDS the selection
			// instead of replacing it. The keymap makes Backspace delete an
			// empty pair; it must sit before defaultKeymap to win the key.
			closeBrackets(),
			keymap.of(closeBracketsKeymap),
			// closeBrackets reads its bracket set from languageData; markdown
			// declares none, so provide one everywhere — the default set plus
			// backtick (inline code is a first-class markdown pairing).
			EditorState.languageData.of(() => [
				{ closeBrackets: { brackets: ["(", "[", "{", "'", '"', "`"] } },
			]),
			keymap.of(defaultKeymap),
			// Ctrl/Cmd+F find (the panel has a replace field), F3 next. Base (not the mode
			// compartment) so both Raw and Rendered get it; without it Ctrl+F fell
			// through to the browser page-search.
			search({ top: true }),
			keymap.of(searchKeymap),
			// Tab/Shift-Tab indent-dedent (Obsidian parity). Base, not the mode
			// compartment, so it works in both rendered and raw mode.
			indentKeymap,
			// Highlight style for the markdown grammar tags -- kept in base (not the
			// compartment) so raw mode is highlighted too; harmless in rendered mode
			// since atomicMarkdownSyntax layers its own token colors on top.
			syntaxHighlighting(defaultHighlightStyle, { fallback: true }),
			// oneDarkTheme = the dark editor chrome ONLY (caret, selection, gutters).
			// We deliberately do NOT use the bundled `oneDark`, which also ships
			// oneDarkHighlightStyle and colors headings/tokens with One Dark's palette
			// (e.g. headings #e06c75 red) -- that overrode the Obsidian text color.
			// atomicMarkdownSyntax + the --atomic-editor-* vars own token colors now.
			...(dark ? [oneDarkTheme] : []),
			// Prec.highest so the transparent background + layout beat any theme's
			// own surface color (the dark theme sets its own background otherwise).
			Prec.highest(editorTheme),
			// The ONLY source of the markdown language: swapping this compartment is
			// what toggles Rendered vs Raw mode. See decorationsFor above.
			decorationsCompartment.of(
				decorationsFor(
					mode,
					resolveWikiLink,
					openWikiLink,
					wikiCompletionPaths,
					openMarkdownLink,
					resolveAttachment,
				),
			),
			// yCollab keeps the view and Y.Text in sync AFTER this initial seed and
			// wires local edits back into the Y.Text (→ CRDT channel). MUST stay in
			// the base extensions (never in the compartment) -- reconfiguring the
			// compartment on mode switch must never detach this binding.
			// The shared per-doc history, so Ctrl+Z here also walks back
			// property edits made in the widget (crdt/undo.ts).
			yCollab(ytext, awareness, ytext.doc ? { undoManager: undoManagerFor(ytext.doc) } : undefined),
		],
	});
}

// Uncontrolled raw EditorView: yCollab owns the document. We do NOT use
// @uiw/react-codemirror here — it is a controlled wrapper that re-dispatches a
// doc replace whenever its `value` prop differs from the editor content, which
// fights yCollab and clobbers concurrent edits. A directly-managed view sidesteps
// that entirely.
export default function NoteEditor({
	ytext,
	awareness,
	mode,
	resolveWikiLink,
	openWikiLink,
	wikiCompletionPaths,
	openMarkdownLink,
	onView,
	onFrontmatterShortcut,
}: NoteEditorProps) {
	const { resolved } = useTheme();
	const { t, renderedLocale } = useT();
	const stable = useStableT();
	const { data: attachments } = useAttachments();
	// Read through a ref: the extension is baked into the state at creation, and a
	// new list must neither recreate the view nor reconfigure the decoration layer
	// (that would rebuild the markdown language and re-parse the whole note after
	// every upload). Embeds are told to re-resolve with an effect instead (below).
	const attachmentsRef = useRef(attachments);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Stable wrappers must always call the latest value without being recreated.
	attachmentsRef.current = attachments;
	const resolveAttachment = useCallback(
		(target: string) => resolveAttachmentTarget(attachmentsRef.current ?? [], target),
		[],
	);
	// Stable for the view's lifetime, but always calls the latest translator, so
	// a language switch reaches widgets built afterwards without recreating the
	// view (which would detach yCollab).
	const tRef = useRef(t);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Stable wrappers must always call the latest value without being recreated.
	tRef.current = t;
	const translateText = useRef<Translate>((en, vars) => tRef.current(en, vars)).current;
	const upload = useUploadAttachment();
	const uploadRef = useRef(upload.mutateAsync);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Stable wrappers must always call the latest value without being recreated.
	uploadRef.current = upload.mutateAsync;
	// Sidebar items and OS files dropped on the text. Files go to the vault root
	// (Obsidian's default), under a name that does not clobber an existing file,
	// and come back as ![[embeds]] for the editor to insert.
	const drop = useRef<Parameters<typeof itemDrop>[0]>({
		linkText: (item: DraggedVaultItem) => linkTextFor(item, attachmentsRef.current ?? []),
		onFiles: async (files) => {
			const view = viewRef.current;
			const existing = attachmentsRef.current;
			if (!existing) {
				// Without the list a taken name looks free, and the upload would replace that file.
				notify.error(
					stable.t("Couldn't check your vault's files, so nothing was uploaded. Try again."),
				);
				return [];
			}
			const paths = await uploadFilesTo({
				upload: uploadRef.current,
				vaultId: requestVaultId(),
				existing,
				files,
				folder: "",
				t: translateText,
			});
			if (viewRef.current !== view) {
				// The note was closed meanwhile, so there is no text to put a link in.
				announceUploads(paths, "", stable.t, stable.tn);
				return [];
			}
			return paths.map((path) => `![[${path}]]`);
		},
	}).current;
	const hostRef = useRef<HTMLDivElement>(null);
	const viewRef = useRef<EditorView | null>(null);
	// Ref-style callback: always holds the latest onView without being an effect
	// dependency, so a caller re-rendering with a new onView identity never
	// recreates the view.
	const onViewRef = useRef(onView);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Stable wrappers must always call the latest value without being recreated.
	onViewRef.current = onView;
	// Same treatment: the extension is baked into the state at creation, so it
	// must read through a ref or a new callback identity would force a rebuild
	// and detach yCollab.
	const onShortcutRef = useRef(onFrontmatterShortcut);
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Stable wrappers must always call the latest value without being recreated.
	onShortcutRef.current = onFrontmatterShortcut;
	// Same treatment for the link callbacks, for a stronger reason: they live in
	// the decorations compartment, and reconfiguring it rebuilds the markdown
	// language and re-parses the whole note (the doc flashes unhighlighted).
	// Callers re-render with new identities on every edit, so the compartment
	// must only ever see these stable wrappers and swap on a mode change alone.
	const linksRef = useRef({ resolveWikiLink, openWikiLink, wikiCompletionPaths, openMarkdownLink });
	// biome-ignore lint/nursery/useReactCompiler: latest-ref pattern, deliberate. Stable wrappers must always call the latest value without being recreated.
	linksRef.current = { resolveWikiLink, openWikiLink, wikiCompletionPaths, openMarkdownLink };
	const links = useRef({
		resolveWikiLink: (name: string) => linksRef.current.resolveWikiLink(name),
		openWikiLink: (name: string) => linksRef.current.openWikiLink(name),
		wikiCompletionPaths: () => linksRef.current.wikiCompletionPaths(),
		openMarkdownLink: (href: string) => linksRef.current.openMarkdownLink(href),
	}).current;

	// Create the view only when the bound doc or theme changes (NOT on mode).
	// mode intentionally excluded: a mode switch must reconfigure the
	// decorationsCompartment on the existing view (below), never recreate it
	// -- recreating here would detach yCollab and re-seed the doc on every toggle.
	// onView intentionally excluded too (read via onViewRef): it's an escape
	// hatch for the toolbar, not a doc/theme dependency -- including it would
	// tear down and recreate the view (yCollab-detach hazard) whenever the
	// caller passes a differently-identitied callback.
	// biome-ignore lint/correctness/useExhaustiveDependencies: mode is intentionally excluded, see comment above.
	useEffect(() => {
		const parent = hostRef.current;
		if (!parent) {
			return;
		}
		const view = new EditorView({
			state: buildEditorState(
				ytext,
				awareness,
				resolved === "dark",
				mode,
				links.resolveWikiLink,
				links.openWikiLink,
				links.wikiCompletionPaths,
				links.openMarkdownLink,
				translateText,
				() => Boolean(onShortcutRef.current?.()),
				resolveAttachment,
				drop,
			),
			parent,
		});
		viewRef.current = view;
		onViewRef.current?.(view);
		return () => {
			view.destroy();
			viewRef.current = null;
			onViewRef.current?.(null);
		};
	}, [ytext, awareness, resolved]);

	// The list can land (or change) after the view mounted: tell the embeds to
	// resolve again. `attachments` is the trigger, not an input of the effect.
	// biome-ignore lint/correctness/useExhaustiveDependencies: see above
	useEffect(() => {
		viewRef.current?.dispatch({ effects: refreshAttachmentEmbeds.of(null) });
	}, [attachments]);

	// A language switch: hand the editor a NEW translate function (the facet
	// value's identity is what widgets compare), without recreating the view.
	const seenLocale = useRef(renderedLocale);
	useEffect(() => {
		if (seenLocale.current === renderedLocale) {
			return;
		}
		seenLocale.current = renderedLocale;
		const next: Translate = (en, vars) => tRef.current(en, vars);
		viewRef.current?.dispatch({ effects: translatorCompartment.reconfigure(translator.of(next)) });
	}, [renderedLocale]);

	// Swap the decoration layer live when mode changes — view stays, yCollab
	// stays. Mode is the ONLY trigger (see linksRef above), and the mount render
	// is skipped: the view was just built for this mode, a reconfigure would
	// only re-parse the note a second time.
	const seenMode = useRef(mode);
	// biome-ignore lint/correctness/useExhaustiveDependencies: links and resolveAttachment are stable for the component's lifetime; mode is the sole trigger, see comment above.
	useEffect(() => {
		if (seenMode.current === mode) {
			return;
		}
		seenMode.current = mode;
		viewRef.current?.dispatch({
			effects: decorationsCompartment.reconfigure(
				decorationsFor(
					mode,
					links.resolveWikiLink,
					links.openWikiLink,
					links.wikiCompletionPaths,
					links.openMarkdownLink,
					resolveAttachment,
				),
			),
		});
	}, [mode]);

	// data-file-drop: the upload provider leaves OS-file drops on this element to
	// the editor (see attachment-upload/provider).
	return <div ref={hostRef} data-file-drop />;
}
