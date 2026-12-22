import * as Y from "yjs";
import { fromB64, toB64 } from "@/lib/base64";
import { frontmatterEmitter } from "@/lib/engram-core";
import { toLf } from "@/lib/line-endings";
import { docMarkdown, keyOrder } from "./frontmatter-doc";

/** The state vector of a document with nothing in it. */
export const EMPTY_SV = toB64(Y.encodeStateVector(new Y.Doc()));

/** The note's row, as a refused delete returns it. */
export interface LiveRow {
	path: string;
	updated_at: string;
	content: string;
}

/** The row in a refused delete's reply, or null. */
export function liveRowOf(reply: unknown): LiveRow | null {
	const row =
		typeof reply === "object" && reply !== null && "change" in reply ? reply.change : null;
	return typeof row === "object" &&
		row !== null &&
		"path" in row &&
		typeof row.path === "string" &&
		"updated_at" in row &&
		typeof row.updated_at === "string" &&
		"content" in row &&
		typeof row.content === "string"
		? { path: row.path, updated_at: row.updated_at, content: row.content }
		: null;
}

/**
 * The state vector of the server's live document `state` (a base64 update) if it
 * still has the text of `row`, else null. The row's date alone does not tell: it
 * is written up to a minute after someone types.
 */
export async function stateIfUnchanged(row: LiveRow, state: string): Promise<string | null> {
	if (row.path.toLowerCase().endsWith(".canvas")) {
		return null; // a board lives in maps this app cannot turn into its file
	}
	const doc = new Y.Doc();
	try {
		Y.applyUpdate(doc, fromB64(state));
		// Without the shared emitter the properties cannot be compared.
		const emit = keyOrder(doc).length > 0 ? await frontmatterEmitter().catch(() => null) : () => "";
		return emit && toLf(docMarkdown(doc, emit)) === toLf(row.content)
			? toB64(Y.encodeStateVector(doc))
			: null;
	} finally {
		doc.destroy();
	}
}
