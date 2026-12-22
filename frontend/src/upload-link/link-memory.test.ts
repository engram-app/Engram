import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { linkMemory } from "./link-memory";

beforeEach(() => localStorage.clear());
afterEach(() => vi.restoreAllMocks());

describe("linkMemory", () => {
	it("remembers how many files a link saved, without storing the token", async () => {
		const memory = await linkMemory("eup_secret");
		expect(memory.saved()).toBe(null);
		memory.save(0);
		memory.save(3);
		expect((await linkMemory("eup_secret")).saved()).toBe(3);
		expect((await linkMemory("eup_other")).saved()).toBe(null);
		const stored = Array.from({ length: localStorage.length }, (_, i) => {
			const key = localStorage.key(i) ?? "";
			return `${key}=${localStorage.getItem(key)}`;
		}).join();
		expect(stored).not.toContain("secret");
	});

	it("forgets links from long ago", async () => {
		vi.spyOn(Date, "now").mockReturnValue(0);
		(await linkMemory("old")).save(1);
		vi.restoreAllMocks();
		(await linkMemory("new")).save(1);
		expect((await linkMemory("old")).saved()).toBe(null);
		expect(localStorage.length).toBe(1);
	});

	it("does nothing when the sandbox blocks storage", async () => {
		vi.spyOn(window, "localStorage", "get").mockImplementation(() => {
			throw new DOMException("blocked", "SecurityError");
		});
		const memory = await linkMemory("eup_secret");
		expect(() => memory.save(2)).not.toThrow();
		expect(memory.saved()).toBe(null);
	});
});
