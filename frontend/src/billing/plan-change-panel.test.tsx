import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { BillingStatus } from "../api/queries";
import PlanChangePanel from "./plan-change-panel";

const { get, post } = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn() }));
vi.mock("../api/client", () => ({
	api: { get, post, patch: vi.fn(), del: vi.fn() },
	setTokenGetter: vi.fn(),
}));

let qc: QueryClient;

const config = {
	client_token: "tok",
	environment: "sandbox" as const,
	price_ids: {
		starter: { monthly: "pri_s_m", annual: "pri_s_a" },
		pro: { monthly: "pri_p_m", annual: "pri_p_a" },
	},
	customer_email: "a@b.test",
	custom_data: { user_id: 1 },
	vaults_cap: 5,
};

beforeEach(() => {
	get.mockReset();
	post.mockReset();
	qc = new QueryClient({
		defaultOptions: { queries: { retry: false }, mutations: { retry: false } },
	});
	qc.setQueryData(["billing", "config"], config);
});

afterEach(() => {
	qc.clear();
});

function Wrapper({ children }: { children: ReactNode }) {
	return <QueryClientProvider client={qc}>{children}</QueryClientProvider>;
}

function billing(overrides: Partial<BillingStatus> = {}): BillingStatus {
	return {
		tier: "starter",
		active: true,
		trial_days_remaining: 0,
		subscription: { status: "active", tier: "starter", current_period_end: "2026-07-01" },
		caps: { obsidian_connections: 1, vaults: null },
		current_connections: { obsidian: 0 },
		device_swap_cooldown_remaining_hours: null,
		...overrides,
	};
}

describe("PlanChangePanel", () => {
	it("offers Personal only when this server has its price", async () => {
		const ui = <PlanChangePanel billing={billing()} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />;
		const { unmount } = render(ui, { wrapper: Wrapper });
		expect(screen.queryByText("Personal")).not.toBeInTheDocument();
		unmount();

		qc.setQueryData(["billing", "config"], {
			...config,
			price_ids: { personal: { monthly: "pri_l_m", annual: "pri_l_a" }, ...config.price_ids },
		});
		post.mockResolvedValue({});
		render(ui, { wrapper: Wrapper });
		const card = screen.getByText("Personal").closest("li");
		expect(card).toHaveTextContent("$3.75/mo");
		fireEvent.click(within(card!).getByRole("button", { name: "Select" }));
		await waitFor(() =>
			expect(JSON.stringify([get, post].map((m) => m.mock.calls))).toContain("pri_l_m"),
		);
	});

	it("shows a Personal subscriber their own plan as current", () => {
		qc.setQueryData(["billing", "config"], {
			...config,
			price_ids: { personal: { monthly: "pri_l_m", annual: "pri_l_a" }, ...config.price_ids },
		});
		render(
			<PlanChangePanel
				billing={billing({
					tier: "personal",
					subscription: { status: "active", tier: "personal", current_period_end: "2027-02-01" },
				})}
				onClose={vi.fn()}
				onSwitchToCancel={vi.fn()}
			/>,
			{ wrapper: Wrapper },
		);
		expect(
			within(screen.getByText("Personal").closest("li")!).getByText("You're on this plan"),
		).toBeInTheDocument();
	});

	it("renders Starter + Pro cards using shared PlanCard styling", () => {
		render(<PlanChangePanel billing={billing()} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});
		expect(screen.getByText("Starter")).toBeInTheDocument();
		expect(screen.getByText("Pro")).toBeInTheDocument();
		expect(screen.getByText("$7/mo")).toBeInTheDocument();
		expect(screen.getByText("$14/mo")).toBeInTheDocument();
	});

	it("marks the user current tier and shows the inert You are on this plan indicator", () => {
		render(<PlanChangePanel billing={billing()} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});
		// Starter is current → 'Your plan' badge + inert "You're on this plan" status
		expect(screen.getAllByText(/your plan/iu).length).toBeGreaterThan(0);
		expect(screen.getByRole("status", { name: /your current plan/iu })).toBeInTheDocument();
	});

	it("fetches preview when a target is selected and shows proration", async () => {
		post.mockResolvedValue({
			new_total: 1400,
			immediate_charge_or_credit: 350,
			next_billed_at: "2026-07-01T00:00:00Z",
		});

		render(<PlanChangePanel billing={billing()} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});
		fireEvent.click(screen.getByRole("button", { name: /^select$/iu }));

		await waitFor(() =>
			expect(post).toHaveBeenCalledWith("/billing/plan-change/preview", {
				target_price_id: "pri_p_m",
			}),
		);
		expect(await screen.findByText(/charged \$3\.50 today/iu)).toBeInTheDocument();
	});

	it("confirm fires the mutation and onClose on success", async () => {
		post
			.mockResolvedValueOnce({
				new_total: 1400,
				immediate_charge_or_credit: 350,
				next_billed_at: "2026-07-01T00:00:00Z",
			})
			.mockResolvedValueOnce({ transaction_id: "txn_xyz" });

		const onClose = vi.fn();
		render(<PlanChangePanel billing={billing()} onClose={onClose} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});
		fireEvent.click(screen.getByRole("button", { name: /^select$/iu }));
		await screen.findByText(/charged \$3\.50 today/iu);
		fireEvent.click(screen.getByRole("button", { name: /confirm change/iu }));

		await waitFor(() =>
			expect(post).toHaveBeenCalledWith("/billing/plan-change/confirm", {
				target_price_id: "pri_p_m",
			}),
		);
		await waitFor(() => expect(onClose).toHaveBeenCalled());
	});

	it("preview error: surfaces inline message and keeps Confirm clickable", async () => {
		// Backend bucketed Paddle errors as :paddle_unavailable (503) or
		// :no_active_subscription (422) — both surface as ApiError.throw, query
		// → isError. Without the inline message + open-confirm fix, the user
		// saw "Loading proration…" flash then disappear with a permanently
		// disabled Confirm and no clue why.
		post.mockRejectedValue(new Error("paddle_unavailable"));

		render(<PlanChangePanel billing={billing()} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});
		fireEvent.click(screen.getByRole("button", { name: /^select$/iu }));

		expect(await screen.findByText(/could not load proration/iu)).toBeInTheDocument();
		const confirmBtn = screen.getByRole("button", { name: /confirm change/iu });
		await waitFor(() => expect(confirmBtn).not.toBeDisabled());
	});

	it('proration $0: shows "No charge today" instead of Credited $0.00', async () => {
		post.mockResolvedValue({
			new_total: 700,
			immediate_charge_or_credit: 0,
			next_billed_at: "2026-07-01T00:00:00Z",
		});

		render(<PlanChangePanel billing={billing()} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});
		fireEvent.click(screen.getByRole("button", { name: /^select$/iu }));
		expect(await screen.findByText(/no charge today/iu)).toBeInTheDocument();
		expect(screen.queryByText(/credited \$0\.00/iu)).not.toBeInTheDocument();
	});

	it("re-prices a target previewed before the last plan change", async () => {
		const preview = (cents: number) => ({
			new_total: 7620,
			immediate_charge_or_credit: cents,
			next_billed_at: "2027-07-01T00:00:00Z",
		});
		let changed = false;
		post.mockImplementation((url: string, body: { target_price_id: string }) => {
			if (url.endsWith("/confirm")) {
				changed = true;
				return Promise.resolve({});
			}
			return Promise.resolve(preview(body.target_price_id === "pri_p_a" && !changed ? 9000 : 8000));
		});
		const props = { onClose: vi.fn(), onSwitchToCancel: vi.fn() };
		const first = render(<PlanChangePanel billing={billing()} {...props} />, { wrapper: Wrapper });
		const pickPro = (cadence: RegExp) => {
			fireEvent.click(screen.getByRole("radio", { name: cadence }));
			const card = screen.getByText("Pro").closest("li")!;
			fireEvent.click(within(card).getByRole("button", { name: "Select" }));
		};
		pickPro(/^annual/iu);
		await screen.findByText(/charged \$90\.00 today/iu);
		pickPro(/^monthly/iu);
		await screen.findByText(/charged \$80\.00 today/iu);
		fireEvent.click(screen.getByRole("button", { name: /confirm change/iu }));
		await waitFor(() => expect(props.onClose).toHaveBeenCalled());
		first.unmount();

		const pro = { status: "active", tier: "pro", current_period_end: "2027-02-01" };
		render(<PlanChangePanel billing={billing({ tier: "pro", subscription: pro })} {...props} />, {
			wrapper: Wrapper,
		});
		pickPro(/^annual/iu);
		const line = await screen.findByText(/today\. next bill/iu);
		expect(line).toHaveTextContent("Charged $80.00 today");
	});

	it("Cancel button closes without firing a mutation", () => {
		const onClose = vi.fn();
		render(<PlanChangePanel billing={billing()} onClose={onClose} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});
		fireEvent.click(screen.getByRole("button", { name: /^cancel$/iu }));
		expect(post).not.toHaveBeenCalled();
		expect(onClose).toHaveBeenCalled();
	});

	it("trial subscription: shows TrialNotice instead of picker; no preview POST", () => {
		// Paddle rejects items-array mutations on a trialing subscription
		// (`subscription_trialing_items_update_invalid_options` for tier swaps,
		// `subscription_new_items_not_valid` for cadence swaps). The picker
		// would 422 on every selection — render the notice instead.
		const trial = billing({
			tier: "pro",
			trial_days_remaining: 4,
			subscription: { status: "trialing", tier: "pro", current_period_end: "2026-06-11" },
		});

		render(<PlanChangePanel billing={trial} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});

		expect(screen.getByText(/payment processor.*doesn't allow plan changes/iu)).toBeInTheDocument();
		expect(screen.getByRole("button", { name: /cancel free trial/iu })).toBeInTheDocument();
		expect(screen.queryByRole("button", { name: /^select$/iu })).not.toBeInTheDocument();
		expect(post).not.toHaveBeenCalled();
	});

	it('trial: "Cancel free trial" button invokes onSwitchToCancel', () => {
		const onSwitchToCancel = vi.fn();
		const trial = billing({
			tier: "pro",
			subscription: { status: "trialing", tier: "pro", current_period_end: "2026-06-11" },
		});

		render(
			<PlanChangePanel billing={trial} onClose={vi.fn()} onSwitchToCancel={onSwitchToCancel} />,
			{ wrapper: Wrapper },
		);
		fireEvent.click(screen.getByRole("button", { name: /cancel free trial/iu }));

		expect(onSwitchToCancel).toHaveBeenCalledOnce();
	});

	it("trial with cancel already scheduled: hides Cancel button, points at PendingChangeBanner", () => {
		// Without this guard, a second click on Cancel free trial calls
		// Paddle's cancel endpoint again and gets a 422
		// (`subscription_locked_renewal` or similar) — the user has no way
		// to know they already canceled.
		const trial = billing({
			tier: "pro",
			subscription: { status: "trialing", tier: "pro", current_period_end: "2026-06-11" },
		});

		qc.setQueryData(["billing", "subscription"], {
			currency: "USD",
			amount: null,
			billing_cycle: { interval: "month", frequency: 1 },
			next_billed_at: null,
			scheduled_change: { action: "cancel", effective_at: "2026-06-11T20:56:02Z" },
		});

		render(<PlanChangePanel billing={trial} onClose={vi.fn()} onSwitchToCancel={vi.fn()} />, {
			wrapper: Wrapper,
		});

		expect(screen.getByText(/already scheduled to cancel/iu)).toBeInTheDocument();
		expect(screen.getByText(/Keep my subscription/iu)).toBeInTheDocument();
		expect(screen.queryByRole("button", { name: /cancel free trial/iu })).not.toBeInTheDocument();
		expect(screen.getByRole("button", { name: /close/iu })).toBeInTheDocument();
	});
});
