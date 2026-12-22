import { act, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { Destination, FittedPath, pathChoices } from "./destination";

const plain = (s: string | null | undefined) => s?.replaceAll("\u00a0", " ");

afterEach(() => {
	vi.unstubAllGlobals();
	vi.restoreAllMocks();
});

/** A browser where a line holds `perLine` characters. */
function layout(perLine: number) {
	let measure: () => void = () => undefined;
	vi.stubGlobal(
		"ResizeObserver",
		class {
			constructor(cb: () => void) {
				measure = cb;
			}
			observe() {}
			disconnect() {}
		},
	);
	vi.stubGlobal("getComputedStyle", () => ({ lineHeight: "20px" }));
	vi.spyOn(HTMLElement.prototype, "offsetHeight", "get").mockImplementation(function (
		this: HTMLElement,
	) {
		return Math.ceil((this.textContent?.length ?? 0) / perLine) * 20;
	});
	return () => act(() => measure());
}

describe("pathChoices", () => {
	it("drops middle folders first and always keeps the last", () => {
		expect(pathChoices("a/b/c/d").map(plain)).toEqual([
			"a / b / c / d",
			"a / … / c / d",
			"a / … / d",
			"… / d",
		]);
		expect(pathChoices("a").map(plain)).toEqual(["a"]);
	});

	it("never lets a line start with a slash", () => {
		for (const choice of pathChoices("a b/c/d")) {
			expect(choice).not.toMatch(/[^\u00a0]\//u);
		}
	});
});

describe("Destination", () => {
	const folder = "Projects/House/2026/Photos before demolition";

	it("shows the whole path until files are listed", () => {
		render(<Destination vault="Personal" folder={folder} />);
		expect(plain(screen.getByText(/Photos/u).textContent)).toBe(folder.replaceAll("/", " / "));
	});

	it("shortens to two lines, with the full path in the tooltip and for screen readers", () => {
		const measure = layout(21);
		render(<Destination vault="Personal" folder={folder} short />);
		measure();
		const shown = document.querySelector("dd [title][aria-hidden]");
		expect(plain(shown?.textContent)).toBe("Projects / … / Photos before demolition");
		expect(plain(shown?.getAttribute("title"))).toBe(folder.replaceAll("/", " / "));
		expect(plain(document.querySelector(".sr-only")?.textContent)).toBe(
			folder.replaceAll("/", " / "),
		);
	});

	it("fits one line, counting the words around the path", () => {
		const measure = layout(48);
		const text = (path: string) => `Saves to ${path}`;
		render(<FittedPath folder={folder} lines={1} text={text} />);
		measure();
		expect(plain(document.querySelector("[title]")?.textContent)).toBe(
			"Saves to Projects / … / Photos before demolition",
		);
	});

	it("leaves a path that fits alone", () => {
		const measure = layout(80);
		render(<Destination vault="Personal" folder={folder} short />);
		measure();
		expect(document.querySelector(".sr-only")).toBe(null);
	});
});
