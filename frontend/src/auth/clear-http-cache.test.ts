import { afterEach, describe, expect, it, vi } from "vitest";
import { setApiBase } from "../api/base";
import { setTokenGetter } from "../api/client";
import { clearHttpCache } from "./clear-http-cache";

describe("clearHttpCache", () => {
	afterEach(() => {
		vi.restoreAllMocks();
		setApiBase("");
		setTokenGetter(async () => null);
	});

	it("POSTs /api/auth/clear-cache on the API origin with the session token, with keepalive", async () => {
		setApiBase("https://api.example.test/api");
		setTokenGetter(async () => "session-token");
		const fetchMock = vi
			.spyOn(globalThis, "fetch")
			.mockResolvedValue(new Response(null, { status: 204 }));

		clearHttpCache();

		await vi.waitFor(() =>
			expect(fetchMock).toHaveBeenCalledWith(
				"https://api.example.test/api/auth/clear-cache",
				expect.objectContaining({
					method: "POST",
					credentials: "include",
					keepalive: true,
					headers: { Authorization: "Bearer session-token" },
				}),
			),
		);
	});

	it("returns at once even when the browser never answers", () => {
		vi.spyOn(globalThis, "fetch").mockReturnValue(new Promise(() => undefined));

		expect(clearHttpCache()).toBeUndefined();
	});

	it("returns at once even when the token never arrives", () => {
		setTokenGetter(() => new Promise(() => undefined));

		expect(clearHttpCache()).toBeUndefined();
	});

	it("never throws: a failed request is logged, not raised", async () => {
		const error = vi.spyOn(console, "error").mockImplementation(() => undefined);
		vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("offline"));

		clearHttpCache();

		await vi.waitFor(() => expect(error).toHaveBeenCalled());
	});

	it("never throws: a failed token lookup is logged, not raised", async () => {
		const error = vi.spyOn(console, "error").mockImplementation(() => undefined);
		setTokenGetter(() => Promise.reject(new Error("clerk down")));

		clearHttpCache();

		await vi.waitFor(() => expect(error).toHaveBeenCalled());
	});
});
