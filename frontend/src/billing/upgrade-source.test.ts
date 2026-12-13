import { afterEach, describe, expect, it } from "vitest";
import { sourceFromSearch, upgradeSource } from "./upgrade-source";

describe("sourceFromSearch", () => {
	it("reads every source the backend puts in an upgrade link", () => {
		for (const src of ["mcp", "mcp_warn", "plugin", "email"] as const) {
			expect(sourceFromSearch(`?src=${src}`)).toBe(src);
		}
	});

	it("ignores an absent, empty or unknown src", () => {
		expect(sourceFromSearch("")).toBeNull();
		expect(sourceFromSearch("?src=")).toBeNull();
		expect(sourceFromSearch("?src=evil")).toBeNull();
		expect(sourceFromSearch("?other=mcp")).toBeNull();
	});

	it("finds src among other params", () => {
		expect(sourceFromSearch("?a=1&src=mcp_warn&b=2")).toBe("mcp_warn");
	});
});

describe("upgradeSource", () => {
	afterEach(() => window.history.replaceState(null, "", "/"));

	// The backend link is `https://app.engram.page/?src=mcp#settings/billing`:
	// the query sits before the fragment, so it survives as location.search.
	it("falls back to the opening link's src, fragment and all", () => {
		window.history.replaceState(null, "", "/?src=mcp#settings/billing");
		expect(window.location.hash).toBe("#settings/billing");
		expect(upgradeSource()).toBe("mcp");
	});

	it("is direct with no src", () => {
		window.history.replaceState(null, "", "/#settings/billing");
		expect(upgradeSource()).toBe("direct");
	});
});
