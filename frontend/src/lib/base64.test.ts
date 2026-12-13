import { describe, expect, test } from "vitest";
import { fromB64, toB64 } from "./base64";

describe("base64", () => {
	test("round-trips every byte value", () => {
		const all = Uint8Array.from({ length: 256 }, (_, i) => i);
		expect(fromB64(toB64(all))).toEqual(all);
	});

	test("is the padded standard alphabet", () => {
		expect(toB64(new Uint8Array([0xfb, 0xff]))).toBe("+/8=");
		expect(toB64(new Uint8Array(0))).toBe("");
	});
});
