import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, render, screen } from "@testing-library/react";
import type { ReactNode } from "react";
import { MemoryRouter } from "react-router";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { BillingUsage } from "../api/queries";
import { UsageBanner, UsagePanel } from "./usage-limits";

const { get } = vi.hoisted(() => ({ get: vi.fn() }));
const { track } = vi.hoisted(() => ({ track: vi.fn() }));
vi.mock("../analytics/track", () => ({ track }));
vi.mock("../api/client", () => ({
	api: { get, post: vi.fn(), patch: vi.fn(), del: vi.fn() },
	setTokenGetter: vi.fn(),
}));

let qc: QueryClient;

beforeEach(() => {
	get.mockReset();
	track.mockReset();
	qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
});

afterEach(() => qc.clear());

function Wrapper({ children }: { children: ReactNode }) {
	return (
		<MemoryRouter>
			<QueryClientProvider client={qc}>{children}</QueryClientProvider>
		</MemoryRouter>
	);
}

function serve(body: BillingUsage) {
	get.mockImplementation(() => Promise.resolve(body));
}

function usage(over: Partial<BillingUsage["usage"]> = {}): BillingUsage {
	return {
		tier: "free",
		usage: {
			notes: { used: 100, limit: 2000 },
			index_points: { used: 600, limit: 12_000 },
			floor_notes: 0,
			...over,
		},
	};
}

describe("UsagePanel", () => {
	it("shows notes and search passages against their caps", async () => {
		serve(usage());
		render(<UsagePanel />, { wrapper: Wrapper });

		expect(await screen.findByText("Notes: 100 of 2000")).toBeTruthy();
		expect(screen.getByText("Full search: 600 of 12000 passages")).toBeTruthy();
	});

	it("hides the passages row while there is no passages limit", async () => {
		serve(usage({ index_points: { used: 600, limit: null } }));
		render(<UsagePanel />, { wrapper: Wrapper });

		expect(await screen.findByText("Notes: 100 of 2000")).toBeTruthy();
		expect(screen.queryByText(/passages/)).toBeNull();
	});

	it("says how many notes are keyword-only", async () => {
		serve(usage({ floor_notes: 3 }));
		render(<UsagePanel />, { wrapper: Wrapper });

		expect(
			await screen.findByText("3 notes are found by keyword only (exact words, not meaning)."),
		).toBeTruthy();
	});

	it("shows how many AI searches are left today and when they come back", async () => {
		serve(usage({ ai_searches: { limit: 50, remaining: 47, resets_at: "2030-01-02T00:00:00Z" } }));
		render(<UsagePanel />, { wrapper: Wrapper });

		expect(await screen.findByText("AI searches: 47 of 50 left today")).toBeTruthy();
		const time = new Date("2030-01-02T00:00:00Z").toLocaleTimeString(undefined, {
			timeStyle: "short",
		});
		expect(
			screen.getByText(
				`The count starts again at ${time}. Searches in the web app, the Obsidian plugin and your AI apps all count.`,
			),
		).toBeTruthy();
	});

	it.each([
		["an unlimited plan", { limit: null, remaining: null, resets_at: null }],
		["a backend that does not send the count yet", { limit: 50, resets_at: null }],
	])("has no AI search row for %s", async (_name, ai_searches) => {
		serve(usage({ ai_searches }));
		render(<UsagePanel />, { wrapper: Wrapper });

		expect(await screen.findByText("Notes: 100 of 2000")).toBeTruthy();
		expect(screen.queryByText(/AI searches/)).toBeNull();
	});

	it("asks again when opened, so a search made since then is counted", async () => {
		qc.setQueryData(
			["billing", "usage"],
			usage({ ai_searches: { limit: 50, remaining: 50, resets_at: "2030-01-02T00:00:00Z" } }),
		);
		serve(usage({ ai_searches: { limit: 50, remaining: 49, resets_at: "2030-01-02T00:00:00Z" } }));
		render(<UsagePanel />, { wrapper: Wrapper });

		expect(await screen.findByText("AI searches: 49 of 50 left today")).toBeTruthy();
	});
});

describe("UsageBanner", () => {
	it("is silent well under every cap", async () => {
		serve(usage());
		const { container } = render(<UsageBanner />, { wrapper: Wrapper });
		await screen.findByTestId("usage-banner-ready");
		expect(container.querySelector("aside")).toBeNull();
	});

	it("warns at 80% of the notes cap and says what happens at it", async () => {
		serve(usage({ notes: { used: 1700, limit: 2000 } }));
		render(<UsageBanner />, { wrapper: Wrapper });

		expect(
			await screen.findByText(
				"You have used 85% of your 2000 notes. At 2000, new notes stop syncing until you upgrade or remove some.",
			),
		).toBeTruthy();
	});

	it("explains keyword-only search when the passages are full", async () => {
		serve(usage({ index_points: { used: 12_000, limit: 12_000 }, floor_notes: 4 }));
		render(<UsageBanner />, { wrapper: Wrapper });

		expect(
			await screen.findByText(
				"Your full-search passages are used up. 4 older notes are found by keyword only (exact words, not meaning). Nothing is deleted. Upgrade to bring full search back.",
			),
		).toBeTruthy();
	});

	// #2332: an AI app and the plugin spend these, so the web app is where the
	// person learns of it (an AI reply may not carry an upgrade offer).
	it.each([
		[
			"AI searches",
			{ ai_searches: { limit: 50, remaining: 0, resets_at: "2999-01-02T00:00:00Z" } },
			"Daily AI search limit reached",
		],
		[
			"tool calls",
			{ interactions: { used: 60, limit: 60, resets_at: "2999-01-02T00:00:00Z" } },
			"Daily tool call limit reached",
		],
	])("offers the upgrade once today's %s are used up", async (_name, over, title) => {
		serve(usage(over));
		render(<UsageBanner />, { wrapper: Wrapper });

		expect(await screen.findByText(title)).toBeTruthy();
		expect(screen.getByRole("status").textContent).toMatch(/Upgrade for unlimited/);
		expect(screen.getByRole("link", { name: "See usage" })).toBeTruthy();
	});

	it.each([
		["one is left", 1, "2999-01-02T00:00:00Z"],
		["the day they belong to is over", 0, "2020-01-02T00:00:00Z"],
	])("says nothing about AI searches when %s", async (_name, remaining, resets_at) => {
		serve(usage({ ai_searches: { limit: 50, remaining, resets_at } }));
		render(<UsageBanner />, { wrapper: Wrapper });

		expect(await screen.findByTestId("usage-banner-ready")).toBeTruthy();
	});
});

describe("UsageBanner on a paid plan", () => {
	it("does not name the Free plan to a Personal user at 400 calls", async () => {
		const interactions = { used: 400, limit: 400, resets_at: "2999-01-02T00:00:00Z" };
		serve({ ...usage({ interactions }), tier: "personal" });
		render(<UsageBanner />, { wrapper: Wrapper });

		await screen.findByText("Daily tool call limit reached");
		expect(screen.getByRole("status").textContent).not.toMatch(/Free plan/);
	});
});

describe("UsageBanner paywall event", () => {
	const spent = () =>
		usage({
			ai_searches: { limit: 50, remaining: 0, resets_at: "2999-01-02T00:00:00Z" },
			interactions: { used: 60, limit: 60, resets_at: "2999-01-02T00:00:00Z" },
		});

	it("records each used-up daily limit once, not again on a refetch", async () => {
		serve(spent());
		render(<UsageBanner />, { wrapper: Wrapper });
		await screen.findByText("Daily AI search limit reached");

		serve({ ...spent(), usage: { ...spent().usage, notes: { used: 101, limit: 2000 } } });
		await act(() => qc.refetchQueries());
		expect(get).toHaveBeenCalledTimes(2);

		expect(track.mock.calls).toEqual([
			["paywall_shown", { limit_key: "ai_searches_per_day_exceeded" }],
			["paywall_shown", { limit_key: "interactions_per_day_exceeded" }],
		]);
	});

	it("records nothing while no daily limit is used up", async () => {
		serve(usage({ notes: { used: 2000, limit: 2000 } }));
		render(<UsageBanner />, { wrapper: Wrapper });
		await screen.findByRole("status");
		expect(track).not.toHaveBeenCalled();
	});
});
