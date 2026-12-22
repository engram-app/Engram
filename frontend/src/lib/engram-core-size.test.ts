import { statSync } from "node:fs";
import { describe, expect, test } from "vitest";
import { WASM_PATH } from "./engram-core-wasm.test-support";

/** The most bytes the committed engram_core.wasm may have. It ships in the
 *  web app's bundle (and inlined into the plugin's main.js), so growth is a
 *  review decision, not an accident: raise this only with the reason in the
 *  same change. Set from the CI-built release module with zstd linked in
 *  (format v3): 603,171 bytes (was 73,395 before zstd). Raised for the
 *  canonical frontmatter writer (`fm_emit`, #3036), which replaces a TS copy
 *  of the Rust serializer: measured 693,380 bytes. */
const WASM_BUDGET_BYTES = 720_000;

describe("engram_core.wasm size budget", () => {
	test(`stays under ${WASM_BUDGET_BYTES} bytes`, () => {
		expect(statSync(WASM_PATH).size).toBeLessThan(WASM_BUDGET_BYTES);
	});
});
