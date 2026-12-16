import { describe, expect, it } from "vitest";
import { hash } from "../i18n/core/core";
import core from "./direct-transfer-core/core.ts?raw";
import segments from "./direct-transfer-core/segments.ts?raw";

// The core is vendored into the plugin; its header hash is how a copy edited in
// place (or this canonical copy edited without a sync) is caught.
describe("direct-transfer core header", () => {
	it.each([
		["core.ts", core],
		["segments.ts", segments],
	])(
		"%s matches its content (run `bun scripts/direct-transfer-core-sync.ts` after editing)",
		(_name, text) => {
			const nl = text.indexOf("\n");
			expect(text.slice(0, nl)).toBe(`// direct-transfer-core ${hash(text.slice(nl + 1))}`);
		},
	);
});
