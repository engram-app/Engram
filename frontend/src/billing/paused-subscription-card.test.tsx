import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import PausedSubscriptionCard from "./paused-subscription-card";

const { post } = vi.hoisted(() => ({ post: vi.fn(async () => ({})) }));
vi.mock("../api/client", async (importOriginal) => ({
	...(await importOriginal<typeof import("../api/client")>()),
	api: { post },
}));

function renderCard(onUpdatePayment = vi.fn()) {
	render(
		<QueryClientProvider client={new QueryClient()}>
			<PausedSubscriptionCard onUpdatePayment={onUpdatePayment} />
		</QueryClientProvider>,
	);
	return onUpdatePayment;
}

describe("PausedSubscriptionCard", () => {
	it("resumes the subscription", async () => {
		renderCard();
		fireEvent.click(screen.getByRole("button", { name: "Resume subscription" }));
		await waitFor(() => expect(post).toHaveBeenCalledWith("/billing/resume"));
	});

	it("offers a payment method update", () => {
		const onUpdate = renderCard();
		fireEvent.click(screen.getByRole("button", { name: "Update payment method" }));
		expect(onUpdate).toHaveBeenCalled();
	});
});
