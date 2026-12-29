import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen } from "@testing-library/react";
import { MemoryRouter, useLocation } from "react-router";
import { describe, expect, it, vi } from "vitest";
import { track } from "../analytics/track";
import { UpgradeRequiredDialog } from "./upgrade-required-dialog";
import { upgradeSource } from "./upgrade-source";

vi.mock("../analytics/track", () => ({ track: vi.fn() }));

const { get } = vi.hoisted(() => ({ get: vi.fn() }));
vi.mock("../api/client", async (importOriginal) => ({
	...(await importOriginal<typeof import("../api/client")>()),
	api: { get, post: vi.fn(), patch: vi.fn(), del: vi.fn() },
}));

function LocationProbe() {
	const loc = useLocation();
	return <output data-testid="loc">{`${loc.pathname}${loc.hash}`}</output>;
}

function renderWithRouter(ui: React.ReactNode) {
	return render(
		<MemoryRouter initialEntries={["/start"]}>
			<LocationProbe />
			{ui}
		</MemoryRouter>,
	);
}

describe("UpgradeRequiredDialog", () => {
	it("renders title + body from copyFor(reason)", () => {
		renderWithRouter(
			<UpgradeRequiredDialog reason="attachments_disabled" open={true} onOpenChange={() => {}} />,
		);
		expect(screen.getByText("Attachments are turned off")).toBeInTheDocument();
		expect(screen.queryByText(/pro feature/iu)).not.toBeInTheDocument();
		// Off by an override, which no plan lifts.
		expect(screen.queryByRole("button", { name: "Upgrade" })).not.toBeInTheDocument();
	});

	it("says when the daily AI search count starts again", async () => {
		get.mockResolvedValue({
			usage: { ai_searches: { limit: 50, remaining: 0, resets_at: "2999-01-02T00:00:00Z" } },
		});
		renderWithRouter(
			<QueryClientProvider client={new QueryClient()}>
				<UpgradeRequiredDialog
					reason="ai_searches_per_day_exceeded"
					open={true}
					onOpenChange={() => {}}
				/>
			</QueryClientProvider>,
		);
		const time = new Date("2999-01-02T00:00:00Z").toLocaleTimeString("en", { timeStyle: "short" });
		expect(await screen.findByText(`The count starts again at ${time}.`)).toBeInTheDocument();
		expect(get).toHaveBeenCalledWith("/billing/usage");
	});

	it("Upgrade button navigates to the settings billing hash", () => {
		renderWithRouter(
			<UpgradeRequiredDialog reason="notes_cap_exceeded" open={true} onOpenChange={() => {}} />,
		);
		fireEvent.click(screen.getByRole("button", { name: /upgrade/iu }));
		expect(screen.getByTestId("loc")).toHaveTextContent("/start#settings/billing");
	});

	it("Upgrade records the paywall as the upgrade source", () => {
		renderWithRouter(
			<UpgradeRequiredDialog reason="notes_cap_exceeded" open={true} onOpenChange={() => {}} />,
		);
		fireEvent.click(screen.getByRole("button", { name: /upgrade/iu }));
		expect(vi.mocked(track)).toHaveBeenCalledWith("upgrade_link_clicked", { source: "paywall" });
		expect(upgradeSource()).toBe("paywall");
	});

	it("has no explicit Dismiss button — X / outside click / Escape still close", () => {
		renderWithRouter(
			<UpgradeRequiredDialog reason="notes_cap_exceeded" open={true} onOpenChange={() => {}} />,
		);
		expect(screen.queryByRole("button", { name: /dismiss/iu })).not.toBeInTheDocument();
	});
});
