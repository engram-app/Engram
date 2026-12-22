import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DirectFallback } from "@/api/attachment-transfer";
import { ApiError } from "@/api/client";
import { steadily } from "./steady-upload";

const lost = () =>
	new DirectFallback("storage PUT transport", { cause: new TypeError("Failed to fetch") });

let online = true;
let visible = true;
beforeEach(() => {
	online = true;
	visible = true;
	vi.useFakeTimers();
	vi.spyOn(navigator, "onLine", "get").mockImplementation(() => online);
	vi.spyOn(document, "visibilityState", "get").mockImplementation(() =>
		visible ? "visible" : "hidden",
	);
});
afterEach(() => {
	vi.useRealTimers();
	vi.restoreAllMocks();
});

describe("steadily", () => {
	it("tries again after a lost connection, and says it is waiting", async () => {
		const send = vi.fn().mockRejectedValueOnce(lost()).mockResolvedValueOnce("saved");
		const onWait = vi.fn();
		const result = steadily(send, { onWait });
		await vi.advanceTimersByTimeAsync(20_000);
		await expect(result).resolves.toBe("saved");
		expect(send).toHaveBeenCalledTimes(2);
		expect(onWait.mock.calls).toEqual([[true], [false]]);
	});

	it("waits until the page is online and visible", async () => {
		const send = vi.fn().mockRejectedValueOnce(lost()).mockResolvedValueOnce("saved");
		online = false;
		visible = false;
		const result = steadily(send);
		await vi.advanceTimersByTimeAsync(3_600_000);
		expect(send).toHaveBeenCalledTimes(1);
		online = true;
		window.dispatchEvent(new Event("online"));
		await vi.advanceTimersByTimeAsync(60_000);
		expect(send).toHaveBeenCalledTimes(1);
		visible = true;
		document.dispatchEvent(new Event("visibilitychange"));
		await expect(result).resolves.toBe("saved");
	});

	it("gives up after a few tries with the last error", async () => {
		const send = vi.fn().mockRejectedValue(lost());
		const result = steadily(send, { tries: 3 });
		const failed = expect(result).rejects.toBeInstanceOf(DirectFallback);
		await vi.advanceTimersByTimeAsync(60_000);
		await failed;
		expect(send).toHaveBeenCalledTimes(3);
	});

	it("does not repeat a refusal", async () => {
		const send = vi.fn().mockRejectedValue(new ApiError(415, "extension_not_allowed"));
		await expect(steadily(send)).rejects.toBeInstanceOf(ApiError);
		expect(send).toHaveBeenCalledTimes(1);
	});
});
