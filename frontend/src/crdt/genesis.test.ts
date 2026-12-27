import * as decoding from "lib0/decoding";
import * as encoding from "lib0/encoding";
import { beforeAll, describe, expect, it } from "vitest";
import * as syncProtocol from "y-protocols/sync";
import * as Y from "yjs";
import { type FrontmatterEmit, frontmatterEmitter, setSegmentCoreBytes } from "../lib/engram-core";
import { wasmBytes } from "../lib/engram-core-wasm.test-support";
import { emitFrontmatterText } from "./frontmatter-doc";
import { buildGenesisFrame } from "./genesis";

let emit: FrontmatterEmit;
beforeAll(async () => {
	setSegmentCoreBytes(wasmBytes());
	emit = await frontmatterEmitter();
});

const MESSAGE_SYNC = 0;

// Apply a genesis frame the same way the backend room does: decode the
// messageSync wrapper and fold the update into a fresh doc. Then reconstruct
// the note's markdown the way materialization does: frontmatter block + body.
function applyAndRead(frameB64: string): string {
	const doc = new Y.Doc();
	const bytes = Uint8Array.from(atob(frameB64), (c) => c.charCodeAt(0));
	const decoder = decoding.createDecoder(bytes);
	decoding.readVarUint(decoder); // skip the messageSync tag (asserted in its own test)
	const replyEncoder = encoding.createEncoder();
	encoding.writeVarUint(replyEncoder, MESSAGE_SYNC);
	syncProtocol.readSyncMessage(decoder, replyEncoder, doc, "test");
	return emitFrontmatterText(doc, emit) + doc.getText("content").toString();
}

describe("buildGenesisFrame", () => {
	it("round-trips a plain body (no frontmatter)", () => {
		const md = "# Title\n\nsome body\nsecond line\n";
		expect(applyAndRead(buildGenesisFrame(md, emit))).toBe(md);
	});

	it("round-trips body + frontmatter", () => {
		const md = "---\ntitle: Hi\ntags: a\n---\n# Body\ntext\n";
		// Codec normalizes frontmatter; assert the reconstruction is stable
		// (idempotent) rather than byte-identical to arbitrary input.
		const once = applyAndRead(buildGenesisFrame(md, emit));
		const twice = applyAndRead(buildGenesisFrame(once, emit));
		expect(twice).toBe(once);
		// Body survives verbatim after the frontmatter block.
		expect(once.endsWith("# Body\ntext\n")).toBe(true);
	});

	// Docs hold LF only: a CRLF or classic-Mac source (a duplicated legacy note)
	// enters the doc as LF.
	it("seeds a CRLF or lone-CR source as LF", () => {
		expect(applyAndRead(buildGenesisFrame("# T\r\nbody\rmore\r\n", emit))).toBe(
			"# T\nbody\nmore\n",
		);
	});

	it("round-trips empty content", () => {
		expect(applyAndRead(buildGenesisFrame("", emit))).toBe("");
	});

	it("preserves malformed-frontmatter content as body (no data loss)", () => {
		const md = "---\na: [unclosed\n---\nbody here\n";
		expect(applyAndRead(buildGenesisFrame(md, emit))).toBe(md);
	});

	it("keeps a number's characters, and leaves the block to the server without the writer", () => {
		const md = "---\nzip: 01234\nversions:\n  1.0: first\n  1.10: x\n---\nbody\n";
		expect(applyAndRead(buildGenesisFrame(md, emit))).toBe(
			"zip: '01234'\nversions:\n  '1.0': first\n  '1.10': x\nbody\n",
		);
		expect(applyAndRead(buildGenesisFrame(md, null))).toBe(md);
	});

	it("produces a messageSync-wrapped update frame", () => {
		const bytes = Uint8Array.from(atob(buildGenesisFrame("x", emit)), (c) => c.charCodeAt(0));
		expect(decoding.readVarUint(decoding.createDecoder(bytes))).toBe(MESSAGE_SYNC);
	});
});
