import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { followHostTheme } from "./host-theme";

const root = document.documentElement;
let systemDark = false;
let changed: () => void = () => undefined;

beforeEach(() => {
	systemDark = false;
	vi.stubGlobal("matchMedia", () => ({
		get matches() {
			return systemDark;
		},
		addEventListener: (_: string, cb: () => void) => {
			changed = cb;
		},
		removeEventListener: vi.fn(),
	}));
});
afterEach(() => {
	vi.unstubAllGlobals();
	root.removeAttribute("style");
	root.className = "";
});

const isDark = () => root.classList.contains("dark");

describe("followHostTheme", () => {
	it("follows the system until the host names a theme, then only the host", () => {
		systemDark = true;
		const theme = followHostTheme();
		expect(isDark()).toBe(true);
		theme.apply({ theme: "light" });
		expect(isDark()).toBe(false);
		expect(root.style.colorScheme).toBe("light");
		changed();
		expect(isDark()).toBe(false);
	});

	it("tracks a system change when the host sends no theme", () => {
		const theme = followHostTheme();
		theme.apply(undefined);
		theme.apply({ theme: "sepia" });
		systemDark = true;
		changed();
		expect(isDark()).toBe(true);
	});

	it("takes the host's colors and font, and nothing else it sends", () => {
		followHostTheme().apply({
			styles: {
				variables: {
					"--color-text-primary": "#111",
					"--font-sans": "Host Sans",
					"--primary": "red",
				},
			},
		});
		expect(root.style.getPropertyValue("--foreground")).toBe("#111");
		expect(root.style.getPropertyValue("--host-font")).toBe("Host Sans");
		expect(root.style.getPropertyValue("--primary")).toBe("");
	});

	it("keeps clear of the host's safe areas", () => {
		const { apply } = followHostTheme();
		apply({ safeAreaInsets: { top: 0, right: 4, bottom: 34, left: "x" } });
		expect(root.style.getPropertyValue("--safe-bottom")).toBe("34px");
		expect(root.style.getPropertyValue("--safe-right")).toBe("4px");
		expect(root.style.getPropertyValue("--safe-left")).toBe("");
	});
});
