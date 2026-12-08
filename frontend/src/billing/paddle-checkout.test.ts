import { beforeEach, describe, expect, it, vi } from "vitest";
import {
	initPaddle,
	type PaddleClientConfig,
	resetPaddleForTests,
	syncRetainCustomer,
} from "./paddle-checkout";

const { initializePaddle } = vi.hoisted(() => ({ initializePaddle: vi.fn() }));
vi.mock("@paddle/paddle-js", () => ({ initializePaddle }));

const config: PaddleClientConfig = { client_token: "live_tok", environment: "production" };

describe("Paddle.js single init (checkout + Retain)", () => {
	const Update = vi.fn();
	beforeEach(() => {
		resetPaddleForTests();
		Update.mockReset();
		initializePaddle.mockReset();
		initializePaddle.mockImplementation(async () => ({ Update }));
	});

	it("does not load Paddle.js for a user with no customer id", async () => {
		await syncRetainCustomer(config, null);
		expect(initializePaddle).not.toHaveBeenCalled();
	});

	it("initializes once with only the ctm_ id as pwCustomer", async () => {
		await syncRetainCustomer(config, "ctm_01abc");
		expect(initializePaddle).toHaveBeenCalledTimes(1);
		const opts = initializePaddle.mock.calls[0]?.[0];
		expect(opts?.pwCustomer).toEqual({ id: "ctm_01abc" });
		expect(opts?.token).toBe("live_tok");
	});

	it("does not re-initialize for the same id or for the billing page", async () => {
		await syncRetainCustomer(config, "ctm_01abc");
		await syncRetainCustomer(config, "ctm_01abc");
		await initPaddle(config, true, vi.fn());
		expect(initializePaddle).toHaveBeenCalledTimes(1);
		expect(Update).toHaveBeenCalledWith(
			expect.objectContaining({ pwCustomer: { id: "ctm_01abc" }, checkout: expect.anything() }),
		);
	});

	it("updates pwCustomer on user switch and clears it on logout", async () => {
		await syncRetainCustomer(config, "ctm_01abc");
		await syncRetainCustomer(config, "ctm_02def");
		expect(Update).toHaveBeenLastCalledWith({ pwCustomer: { id: "ctm_02def" } });
		await syncRetainCustomer(config, null);
		expect(Update).toHaveBeenLastCalledWith({ pwCustomer: {} });
		expect(initializePaddle).toHaveBeenCalledTimes(1);
	});

	it("checkout page opened first still carries the customer id from a later sync", async () => {
		await initPaddle(config, false, vi.fn());
		expect(initializePaddle.mock.calls[0]?.[0].pwCustomer).toBeUndefined();
		await syncRetainCustomer(config, "ctm_01abc");
		expect(initializePaddle).toHaveBeenCalledTimes(1);
		expect(Update).toHaveBeenCalledWith({ pwCustomer: { id: "ctm_01abc" } });
	});

	// pwCustomer: {} is Paddle's "anonymous visitor" Retain mode. Without a
	// Retain id (none yet, or before the disclosing privacy version is in
	// force) a reopened billing page or a sync must not turn it on.
	it("never sends an anonymous pwCustomer when Retain was never given an id", async () => {
		await initPaddle(config, true, vi.fn());
		await initPaddle(config, true, vi.fn());
		await syncRetainCustomer(config, null);
		for (const [opts] of Update.mock.calls) {
			expect(opts).not.toHaveProperty("pwCustomer");
		}
	});

	it("clears the id once on logout, then stops sending pwCustomer", async () => {
		await syncRetainCustomer(config, "ctm_01abc");
		await syncRetainCustomer(config, null);
		expect(Update).toHaveBeenLastCalledWith({ pwCustomer: {} });
		await initPaddle(config, true, vi.fn());
		expect(Update.mock.lastCall?.[0]).not.toHaveProperty("pwCustomer");
	});

	it("resolves when an ad blocker stops Paddle.js, so Retain never raises an unhandled rejection", async () => {
		initializePaddle.mockImplementation(() =>
			Promise.reject(new Error("Failed to load Paddle.js - v1")),
		);
		await expect(syncRetainCustomer(config, "ctm_01abc")).resolves.toBeUndefined();
		await expect(syncRetainCustomer(config, null)).resolves.toBeUndefined();
		// The billing page still sees the failure and shows its own error.
		await expect(initPaddle(config, false, vi.fn())).rejects.toThrow("Failed to load Paddle.js");
	});
});
