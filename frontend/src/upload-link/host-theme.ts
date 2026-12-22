import { isObject } from "../lib/is-object";
import { applyThemeClass, getSystemPreference, PREFERS_DARK, resolveTheme } from "../theme/resolve";
import type { ThemeChoice } from "../theme/storage";

// The host's own colors and font (MCP Apps `hostContext.styles.variables`)
// onto our tokens, so the box reads as part of the chat.
const HOST_TOKENS = {
	"--color-background-primary": "--background",
	"--color-background-secondary": "--muted",
	"--color-text-primary": "--foreground",
	"--color-text-secondary": "--muted-foreground",
	"--color-border-primary": "--border",
	"--font-sans": "--host-font",
} as const;

const SIDES = ["top", "right", "bottom", "left"] as const;

/** Follows the chat host's light or dark theme, and the system's until (or
 *  unless) the host names one. */
export function followHostTheme() {
	const root = document.documentElement;
	let choice: ThemeChoice = "system";
	const paint = () => {
		const theme = resolveTheme(choice, getSystemPreference());
		applyThemeClass(theme);
		// Also resolves the `light-dark()` values hosts send.
		root.style.colorScheme = theme;
	};
	const media = window.matchMedia?.(PREFERS_DARK);
	media?.addEventListener("change", paint);
	paint();

	return {
		/** A full or partial `hostContext`; fields it leaves out stay. */
		apply(context: unknown) {
			if (!isObject(context)) {
				return;
			}
			const theme: unknown = Reflect.get(context, "theme");
			if (theme === "light" || theme === "dark") {
				choice = theme;
				paint();
			}
			const insets: unknown = Reflect.get(context, "safeAreaInsets");
			for (const side of SIDES) {
				const px: unknown = isObject(insets) ? Reflect.get(insets, side) : undefined;
				if (typeof px === "number") {
					// widget.css pads the body by these.
					root.style.setProperty(`--safe-${side}`, `${px}px`);
				}
			}
			const styles: unknown = Reflect.get(context, "styles");
			const variables: unknown = isObject(styles) ? Reflect.get(styles, "variables") : undefined;
			if (!isObject(variables)) {
				return;
			}
			for (const [from, to] of Object.entries(HOST_TOKENS)) {
				const value: unknown = Reflect.get(variables, from);
				if (typeof value === "string" && value) {
					root.style.setProperty(to, value);
				}
			}
		},
		stop() {
			media?.removeEventListener("change", paint);
		},
	};
}
