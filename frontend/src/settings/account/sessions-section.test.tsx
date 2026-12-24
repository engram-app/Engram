import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { SessionsSection } from "./sessions-section";

const current = {
	id: "sess_current",
	status: "active",
	latestActivity: { deviceType: "Mac", browserName: "Chrome" },
	revoke: vi.fn(),
};
const other = {
	id: "sess_other",
	status: "active",
	latestActivity: { deviceType: "iPhone", browserName: "Safari" },
	revoke: vi.fn().mockResolvedValue({}),
};

const getSessions = vi.fn();
const user = { id: "user_1", getSessions };

vi.mock("@clerk/react", () => ({
	useUser: () => ({ isLoaded: true, user }),
	useSession: () => ({ session: { id: "sess_current" } }),
	// This browser's sessions only. The section must not read it: the iPhone
	// is signed in elsewhere and is missing here.
	useSessionList: () => ({ isLoaded: true, sessions: [current] }),
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

function renderSection() {
	const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	return render(
		<QueryClientProvider client={client}>
			<SessionsSection />
		</QueryClientProvider>,
	);
}

describe("SessionsSection", () => {
	beforeEach(() => {
		vi.clearAllMocks();
		getSessions.mockResolvedValue([current, other]);
	});

	it("lists a session signed in on another device", async () => {
		renderSection();
		expect(await screen.findByText(/iphone/iu)).toBeInTheDocument();
	});

	it("marks the current session and hides its revoke button", async () => {
		renderSection();
		expect(await screen.findByText("Current")).toBeInTheDocument();
		expect(screen.queryByRole("button", { name: /revoke mac/iu })).not.toBeInTheDocument();
	});

	it("revokes another session and drops it from the list", async () => {
		renderSection();
		const button = await screen.findByRole("button", { name: /revoke .*iphone/iu });
		fireEvent.click(button);
		await waitFor(() => expect(other.revoke).toHaveBeenCalled());
		await waitFor(() => expect(screen.queryByText(/iphone/iu)).not.toBeInTheDocument());
	});

	it("leaves out a session that has ended", async () => {
		getSessions.mockResolvedValue([current, { ...other, status: "ended" }]);
		renderSection();
		expect(await screen.findByText("Current")).toBeInTheDocument();
		expect(screen.queryByText(/iphone/iu)).not.toBeInTheDocument();
	});

	it("says so when the list cannot be loaded", async () => {
		getSessions.mockRejectedValue(new Error("offline"));
		renderSection();
		expect(await screen.findByRole("alert")).toBeInTheDocument();
	});
});
