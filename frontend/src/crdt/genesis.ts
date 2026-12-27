import * as encoding from "lib0/encoding";
import * as syncProtocol from "y-protocols/sync";
import * as Y from "yjs";
import { toB64 } from "@/lib/base64";
import { toLf } from "@/lib/line-endings";
import type { FrontmatterEmit } from "../lib/engram-core";
import { parseFrontmatter, splitFrontmatter } from "./frontmatter-codec";
import { applyParsedFrontmatter } from "./frontmatter-doc";

/** Outer y-protocols message-type tag — we only speak `messageSync`. */
const MESSAGE_SYNC = 0;

/**
 * Build the base64 `messageSync` update frame that seeds a brand-new note's
 * content on the `crdt_create` frame (the web's create-with-content path,
 * e.g. duplicate + onboarding welcome-note — issue #1101).
 *
 * A note's Y.Doc holds the body in the `content` Y.Text and frontmatter in the
 * frontmatter maps, so a genesis doc is built from markdown with the SAME codec
 * the editor uses (splitFrontmatter → parseFrontmatter → applyParsedFrontmatter
 * + content insert), then its full state is wrapped as a messageSync update —
 * byte-identical to a live `crdt_msg` (CrdtChannel.sendUpdateRaw) and to the
 * plugin's batch-genesis frame, so the backend room applies it uniformly.
 *
 * `emit` null (its wasm was refused): properties cannot be read without risk to
 * a number's characters, so they go in as text, which the server reads.
 */
export function buildGenesisFrame(source: string, emit: FrontmatterEmit | null): string {
	// Docs hold LF only; a duplicated legacy note can still be CRLF.
	const markdown = toLf(source);
	const doc = new Y.Doc();
	const { fmBlock, body } = splitFrontmatter(markdown);
	const read = (block: string) => (emit === null ? null : parseFrontmatter(block, emit));
	const parsed = fmBlock === null ? { order: [], values: {} } : read(fmBlock);
	doc.transact(() => {
		if (parsed === null) {
			// Malformed frontmatter YAML — don't drop it. Seed the whole markdown as
			// plain body so no content is lost (matches "keep raw" editor behavior
			// closely enough for a genesis; structured fm only applies to valid YAML).
			if (markdown.length > 0) {
				doc.getText("content").insert(0, markdown);
			}
		} else {
			if (body.length > 0) {
				doc.getText("content").insert(0, body);
			}
			applyParsedFrontmatter(doc, parsed);
		}
	});

	const encoder = encoding.createEncoder();
	encoding.writeVarUint(encoder, MESSAGE_SYNC);
	syncProtocol.writeUpdate(encoder, Y.encodeStateAsUpdate(doc));
	const frame = toB64(encoding.toUint8Array(encoder));
	doc.destroy();
	return frame;
}
