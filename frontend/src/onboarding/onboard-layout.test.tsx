import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { MemoryRouter, Route, Routes } from "react-router";
import { afterEach, describe, expect, it, vi } from "vitest";
import { track } from "../analytics/track";
import { useOnboardingStatus } from "../api/queries";
import { stashPendingAuthorization } from "../oauth/pending-authorization";
import OnboardLayout from "./onboard-layout";
import { markStepCompleted, resetStepCompletion } from "./step-completion";

const logout = vi.fn();

vi.mock("../auth/use-auth-adapter", () => ({
	useAuthAdapter: () => ({ logout }),
}));

vi.mock("../theme/theme-toggle", () => ({
	default: () => null,
}));

vi.mock("../api/queries", () => ({
	useOnboardingStatus: vi.fn(),
}));

vi.mock("../analytics/track", () => ({ track: vi.fn() }));
const mockTrack = vi.mocked(track);

type Steps = ("agreement" | "billing" | "heard" | "vault")[];

function renderAt(path: string, steps: Steps) {
	vi.mocked(useOnboardingStatus).mockReturnValue({
		data: { enabled: true, next_step: "heard", steps },
		isLoading: false,
		isError: false,
	} as never);

	return render(
		<MemoryRouter initialEntries={[path]}>
			<Routes>
				<Route element={<OnboardLayout />}>
					<Route path="/onboard/agreement" element={<p>agreement step</p>} />
					<Route path="/onboard/billing" element={<p>billing step</p>} />
					<Route path="/onboard/heard" element={<p>heard step</p>} />
					<Route path="/onboard/vault" element={<p>vault step</p>} />
				</Route>
				<Route path="/onboard" element={<p>resolver landing</p>} />
			</Routes>
		</MemoryRouter>,
	);
}

const SAAS: Steps = ["agreement", "billing", "heard", "vault"];
const SELF: Steps = ["vault"];

// Mid-OAuth signup shows no "Connecting {app}" bar: it cluttered the wizard,
// and the consent screen at the end names the app anyway. It still offers a
// refusal the client actually hears (access_denied), rather than a tab the
// client waits on forever.
describe("OnboardLayout pending authorization", () => {
	const PARKED = "?redirect_uri=https://app/cb&state=xyz";

	afterEach(() => {
		window.sessionStorage.clear();
		vi.restoreAllMocks();
	});

	it("shows no connecting bar while an authorization is parked", () => {
		stashPendingAuthorization(PARKED, true);

		renderAt("/onboard/heard", SAAS);

		expect(screen.queryByText(/connecting/iu)).toBeNull();
	});

	it("offers no Cancel when the redirect was never confirmed", () => {
		stashPendingAuthorization(PARKED);

		renderAt("/onboard/heard", SAAS);

		expect(screen.queryByRole("button", { name: /stop connecting/iu })).toBeNull();
	});

	it("offers no Cancel when no authorization is pending", () => {
		renderAt("/onboard/heard", SAAS);

		expect(screen.queryByRole("button", { name: /stop connecting/iu })).toBeNull();
	});

	// One stray tap on an X must not refuse the connection and leave the site.
	it("asks before refusing", () => {
		stashPendingAuthorization(PARKED, true);
		const assign = vi.spyOn(window.location, "assign").mockImplementation(() => {});

		renderAt("/onboard/heard", SAAS);
		fireEvent.click(screen.getByRole("button", { name: /stop connecting/iu }));
		fireEvent.click(screen.getByRole("button", { name: /keep setting up/iu }));

		expect(assign).not.toHaveBeenCalled();
		expect(window.sessionStorage.getItem("engram:pending-oauth")).not.toBeNull();
	});

	// Phones lack room for the counter next to three icons.
	it("hides the step counter on phones while a refusal is offered", () => {
		stashPendingAuthorization(PARKED, true);

		renderAt("/onboard/heard", SAAS);

		expect(screen.getByText(/step 3 of 4/iu)).toHaveClass("hidden", "sm:block");
	});

	it("reports access_denied to the client and drops the parked request", () => {
		stashPendingAuthorization(PARKED, true);
		const assign = vi.spyOn(window.location, "assign").mockImplementation(() => {});

		renderAt("/onboard/heard", SAAS);
		fireEvent.click(screen.getByRole("button", { name: /stop connecting/iu }));
		fireEvent.click(
			within(screen.getByRole("dialog")).getByRole("button", { name: /^stop connecting$/iu }),
		);

		expect(assign).toHaveBeenCalledWith("https://app/cb?error=access_denied&state=xyz");
		expect(window.sessionStorage.getItem("engram:pending-oauth")).toBeNull();
	});
});

describe("OnboardLayout", () => {
	it("renders loading screen while status is pending", () => {
		vi.mocked(useOnboardingStatus).mockReturnValue({
			data: undefined,
			isLoading: true,
			isError: false,
		} as never);
		render(
			<MemoryRouter initialEntries={["/onboard/heard"]}>
				<Routes>
					<Route element={<OnboardLayout />}>
						<Route path="/onboard/heard" element={<p>heard step</p>} />
					</Route>
				</Routes>
			</MemoryRouter>,
		);
		expect(screen.getByText(/loading/iu)).toBeInTheDocument();
	});

	it("numbers hosted agreement step 1 of 4", () => {
		renderAt("/onboard/agreement", SAAS);
		expect(screen.getByText(/step 1 of 4/iu)).toBeInTheDocument();
	});

	it("shows step 2 of 4 on billing (hosted)", () => {
		renderAt("/onboard/billing", SAAS);
		expect(screen.getByText(/step 2 of 4/iu)).toBeInTheDocument();
		expect(screen.getByText("billing step")).toBeInTheDocument();
	});

	it("shows step 3 of 4 on heard (hosted)", () => {
		renderAt("/onboard/heard", SAAS);
		expect(screen.getByText(/step 3 of 4/iu)).toBeInTheDocument();
	});

	it("shows step 4 of 4 on vault (hosted)", () => {
		renderAt("/onboard/vault", SAAS);
		expect(screen.getByText(/step 4 of 4/iu)).toBeInTheDocument();
	});

	it("shows step 1 of 1 on vault (self-host)", () => {
		renderAt("/onboard/vault", SELF);
		expect(screen.getByText(/step 1 of 1/iu)).toBeInTheDocument();
	});

	it("redirects /onboard/heard to /onboard when self-host chain skips it", () => {
		renderAt("/onboard/heard", SELF);
		expect(screen.getByText("resolver landing")).toBeInTheDocument();
	});

	it("redirects /onboard/agreement to /onboard when self-host chain skips it", () => {
		renderAt("/onboard/agreement", SELF);
		expect(screen.getByText("resolver landing")).toBeInTheDocument();
	});

	it("redirects /onboard/billing to /onboard when self-host chain skips it", () => {
		renderAt("/onboard/billing", SELF);
		expect(screen.getByText("resolver landing")).toBeInTheDocument();
	});

	it("signs the user out mid-flow", async () => {
		renderAt("/onboard/heard", SAAS);
		fireEvent.click(screen.getByRole("button", { name: /sign out/iu }));
		await waitFor(() => expect(logout).toHaveBeenCalled());
	});
});

// The blind spot this closes: dgonzalez hit the onboarding wall, came back
// two days later, hit it again, and left with zero notes — and nothing
// recorded any of it. `onboarding_step_viewed` is the minimum signal that
// would have shown someone stuck on one step across two visits.
describe("OnboardLayout step tracking", () => {
	afterEach(() => {
		mockTrack.mockClear();
	});

	it("emits onboarding_step_viewed for the step named by the URL", () => {
		renderAt("/onboard/agreement", SAAS);
		expect(mockTrack).toHaveBeenCalledWith("onboarding_step_viewed", { step: "agreement" });
	});

	it("does not re-fire on a re-render of the same step", () => {
		const { rerender } = renderAt("/onboard/heard", SAAS);
		expect(mockTrack).toHaveBeenCalledTimes(1);
		rerender(
			<MemoryRouter initialEntries={["/onboard/heard"]}>
				<Routes>
					<Route element={<OnboardLayout />}>
						<Route path="/onboard/heard" element={<p>heard step</p>} />
					</Route>
				</Routes>
			</MemoryRouter>,
		);
		expect(mockTrack).toHaveBeenCalledTimes(1);
	});

	it("does not emit for a step outside the account's chain (redirected before rendering)", () => {
		renderAt("/onboard/agreement", SELF);
		expect(mockTrack).not.toHaveBeenCalled();
	});
});

describe("OnboardLayout abandonment beacon", () => {
	const pagehide = (persisted: boolean) =>
		window.dispatchEvent(Object.assign(new Event("pagehide"), { persisted }));

	afterEach(() => {
		mockTrack.mockClear();
		resetStepCompletion();
	});

	it("beacons onboarding_step_abandoned with the step and time on it at pagehide", () => {
		renderAt("/onboard/heard", SAAS);

		pagehide(false);

		expect(mockTrack).toHaveBeenCalledWith(
			"onboarding_step_abandoned",
			{ step: "heard", duration_ms: expect.any(Number) },
			{ beacon: true },
		);
	});

	it("does not report a step as abandoned after it completed (reload or redirect)", () => {
		renderAt("/onboard/heard", SAAS);
		markStepCompleted("heard");

		pagehide(false);

		expect(mockTrack.mock.calls.filter(([e]) => e === "onboarding_step_abandoned")).toEqual([]);
	});

	it("does not count entering the back/forward cache as a departure", () => {
		renderAt("/onboard/heard", SAAS);

		pagehide(true);
		expect(mockTrack.mock.calls.filter(([e]) => e === "onboarding_step_abandoned")).toEqual([]);

		// Control: the same render does report a real departure.
		pagehide(false);
		expect(mockTrack.mock.calls.filter(([e]) => e === "onboarding_step_abandoned")).toHaveLength(1);
	});
});
