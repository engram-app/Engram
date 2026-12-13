// @vitest-environment node
import { readdirSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";

// Everything in public/ is copied verbatim into every build and served from
// the app origin. Only static, script-free files belong here; dev and test
// pages live in dev-pages/, which the Vite dev server serves and builds skip.
it("public/ ships no HTML pages", () => {
	const dir = fileURLToPath(new URL("../public", import.meta.url));
	const html = readdirSync(dir, { recursive: true, encoding: "utf8" }).filter((f) =>
		/\.html?$/i.test(f),
	);
	expect(html).toEqual([]);
});
