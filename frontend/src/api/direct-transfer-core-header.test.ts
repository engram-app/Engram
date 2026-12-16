import { describe, expect, it } from "vitest";
import { hash } from "../i18n/core/core";
import core from "./direct-transfer-core/core.ts?raw";

// The core is vendored into the plugin; its header hash is how a copy edited in
// place (or this canonical copy edited without a sync) is caught.
describe("direct-transfer core header", () => {
	it("core.ts matches its content (run `bun scripts/direct-transfer-core-sync.ts` after editing)", () => {
		const nl = core.indexOf("\n");
		expect(core.slice(0, nl)).toBe(`// direct-transfer-core ${hash(core.slice(nl + 1))}`);
	});
});
