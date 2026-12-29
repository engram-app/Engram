import { describe, expect, it } from "vitest";
import { LimitExceededError } from "./client";
import { queryClient } from "./query-client";

describe("query retry", () => {
	// Asking again cannot lift a plan limit; it only reopens the upgrade dialog.
	it("does not retry a plan-limit refusal", () => {
		const retry = queryClient.getDefaultOptions().queries?.retry as (
			failureCount: number,
			error: Error,
		) => boolean;
		const refused = new LimitExceededError("ai_searches_per_day_exceeded", null, 50, 50, null);
		expect(retry(0, refused)).toBe(false);
		expect(retry(0, new Error("Network down"))).toBe(true);
	});
});
