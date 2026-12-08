import { render } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import PaddleRetain from "./paddle-retain";

const { sync, useBillingConfig, useConfig } = vi.hoisted(() => ({
	sync: vi.fn(),
	useBillingConfig: vi.fn(),
	useConfig: vi.fn(),
}));
vi.mock("./paddle-checkout", () => ({ syncRetainCustomer: sync, resetPaddleForTests: vi.fn() }));
vi.mock("../api/queries", () => ({ useBillingConfig }));
vi.mock("../config-context", () => ({ useConfig }));

const cfg = (retain_customer_id: string | null) => ({
	data: {
		client_token: "tok",
		environment: "production",
		customer_id: retain_customer_id,
		retain_customer_id,
	},
});

describe("PaddleRetain", () => {
	beforeEach(() => {
		sync.mockReset();
		useBillingConfig.mockReset();
		useConfig.mockReturnValue({ billingEnabled: true });
	});

	it("syncs the ctm_ id", () => {
		useBillingConfig.mockReturnValue(cfg("ctm_1"));
		render(<PaddleRetain />);
		expect(sync).toHaveBeenCalledWith({ client_token: "tok", environment: "production" }, "ctm_1");
	});

	it("passes null when the user has no customer id", () => {
		useBillingConfig.mockReturnValue(cfg(null));
		render(<PaddleRetain />);
		expect(sync).toHaveBeenCalledWith(expect.anything(), null);
	});

	it("does not share the checkout customer id before Retain is disclosed", () => {
		useBillingConfig.mockReturnValue({
			data: {
				client_token: "tok",
				environment: "production",
				customer_id: "ctm_1",
				retain_customer_id: null,
			},
		});
		render(<PaddleRetain />);
		expect(sync).not.toHaveBeenCalledWith(expect.anything(), "ctm_1");
	});

	it("does nothing on self-host, not even the billing config fetch", () => {
		useConfig.mockReturnValue({ billingEnabled: false });
		useBillingConfig.mockReturnValue(cfg("ctm_1"));
		render(<PaddleRetain />);
		expect(sync).not.toHaveBeenCalled();
		expect(useBillingConfig).not.toHaveBeenCalled();
	});

	it("clears the customer on unmount (logout)", () => {
		useBillingConfig.mockReturnValue(cfg("ctm_1"));
		const { unmount } = render(<PaddleRetain />);
		unmount();
		expect(sync).toHaveBeenLastCalledWith(expect.anything(), null);
	});

	it("updates on user switch", () => {
		useBillingConfig.mockReturnValue(cfg("ctm_1"));
		const { rerender } = render(<PaddleRetain />);
		useBillingConfig.mockReturnValue(cfg("ctm_2"));
		rerender(<PaddleRetain />);
		expect(sync).toHaveBeenCalledWith(expect.anything(), "ctm_2");
	});
});
