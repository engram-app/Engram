import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { toast } from "sonner";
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
	lastActiveAt: new Date("2026-12-20T10:00:00Z"),
	latestActivity: { deviceType: "iPhone", browserName: "Safari", city: "Warsaw", country: "PL" },
	revoke: vi.fn(),
};

const getSessions = vi.fn();
// Clerk's wrapper: a refused call prompts, then runs again. `prompt` is the
// user's answer; it rejects when they close the dialog.
const prompt = vi.fn();
class Cancelled extends Error {}
const user = { id: "user_1", getSessions };

vi.mock("@clerk/react", () => ({
	useReverification:
		(fn: (...args: unknown[]) => Promise<unknown>) =>
		async (...args: unknown[]) => {
			try {
				return await fn(...args);
			} catch {
				await prompt();
				return await fn(...args);
			}
		},
	useUser: () => ({ isLoaded: true, user }),
	useSession: () => ({ session: { id: "sess_current" } }),
	// This browser's sessions only. The section must not read it: the iPhone
	// is signed in elsewhere and is missing here.
	useSessionList: () => ({ isLoaded: true, sessions: [current] }),
}));
vi.mock("@clerk/react/errors", () => ({
	isReverificationCancelledError: (e: unknown) => e instanceof Cancelled,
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
		// Clerk updates the session object in place.
		other.status = "active";
		other.revoke.mockReset().mockImplementation(async () => {
			other.status = "revoked";
		});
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

	it("asks to verify again, then revokes", async () => {
		other.revoke.mockRejectedValueOnce(new Error("403"));
		prompt.mockResolvedValue(undefined);
		renderSection();
		fireEvent.click(await screen.findByRole("button", { name: /revoke .*iphone/iu }));
		await waitFor(() => expect(screen.queryByText(/iphone/iu)).not.toBeInTheDocument());
		expect(prompt).toHaveBeenCalledOnce();
	});

	it("keeps the row and shows no error when the prompt is closed", async () => {
		other.revoke.mockRejectedValueOnce(new Error("403"));
		prompt.mockRejectedValue(new Cancelled());
		renderSection();
		fireEvent.click(await screen.findByRole("button", { name: /revoke .*iphone/iu }));
		await waitFor(() => expect(prompt).toHaveBeenCalledOnce());
		expect(screen.getByText(/iphone/iu)).toBeInTheDocument();
		expect(toast.error).not.toHaveBeenCalled();
	});

	// Offline, Clerk's revoke() resolves without revoking anything.
	it("keeps the row and says so when nothing was revoked", async () => {
		other.revoke.mockReset().mockResolvedValue(undefined);
		renderSection();
		fireEvent.click(await screen.findByRole("button", { name: /revoke .*iphone/iu }));
		await waitFor(() => expect(toast.error).toHaveBeenCalledWith("Could not revoke"));
		expect(screen.getByText(/iphone/iu)).toBeInTheDocument();
		expect(toast.success).not.toHaveBeenCalled();
	});

	it("lists a session that still has a sign-in step to finish", async () => {
		getSessions.mockResolvedValue([current, { ...other, status: "pending" }]);
		renderSection();
		expect(await screen.findByText(/iphone/iu)).toBeInTheDocument();
	});

	it("shows where and when a session was last active", async () => {
		renderSection();
		expect(await screen.findByText(/Warsaw · PL · .*2026/u)).toBeInTheDocument();
	});

	// Clerk swallows a failed request and returns an empty list.
	it("says so when the list cannot be loaded", async () => {
		getSessions.mockResolvedValue([]);
		renderSection();
		expect(await screen.findByRole("alert")).toBeInTheDocument();
	});
});
