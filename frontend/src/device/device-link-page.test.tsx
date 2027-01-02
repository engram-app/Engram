import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { MemoryRouter, Route, Routes, useLocation } from "react-router";
import { afterEach, describe, expect, it, vi } from "vitest";
import { track } from "../analytics/track";
import { ApiError } from "../api/client";
import { signInRedirectTarget } from "../auth/sign-in-redirect";
import { peekPendingAuthorization, stashPendingDeviceLink } from "../oauth/pending-authorization";
import DeviceLinkPage from "./device-link-page";

vi.mock("../analytics/track", () => ({ track: vi.fn() }));
const mockTrack = vi.mocked(track);

const { get, post, del } = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn(), del: vi.fn() }));
vi.mock("../api/client", async (importOriginal) => ({
	...(await importOriginal<typeof import("../api/client")>()),
	api: { get, post, del },
}));

const { setActiveVaultId } = vi.hoisted(() => ({ setActiveVaultId: vi.fn() }));
vi.mock("../api/active-vault", () => ({ setActiveVaultId }));

const authState = vi.hoisted(() => ({ current: { isSignedIn: true } as { isSignedIn: boolean } }));
// useAuthAdapter must expose getToken: DeviceLinkPage mounts useVaultReadyEvents,
// whose effect calls `await getToken()`. Without it the fire-and-forget connect()
// rejects with "getToken is not a function" (an unhandled rejection that fails the
// run even though assertions pass). Returning null makes connect() early-return —
// no socket opened in the unit test. Spread authState last so per-test isSignedIn
// still applies.
vi.mock("../auth/use-auth-adapter", () => ({
	useAuthAdapter: () => ({ getToken: () => Promise.resolve(null), ...authState.current }),
}));

// The success step listens for `vault_populated` over a socket. Capture how it
// is mounted so a test can prove it does NOT open one when there is no 0->1
// transition left to hear about.
const vaultReadyArgs = vi.hoisted(() => ({ last: null as any }));
vi.mock("../onboarding/use-vault-ready-events", () => ({
	useVaultReadyEvents: (args: any) => {
		vaultReadyArgs.last = args;
		return { vaultPopulated: false, vaultId: null };
	},
}));

vi.mock("../theme/theme-toggle", () => ({
	default: () => <button type="button">theme</button>,
}));

// The /link page now reads /billing/status to drive the proactive cap UI.
// Default: unlimited (atCap=false) so existing tests still see the normal flow.
interface FakeBilling {
	caps: {
		obsidian_connections: number | null;
		vaults?: number | null;
	};
	current_connections: { obsidian: number };
	device_swap_cooldown_remaining_hours: number | null;
}
const billingPending = vi.hoisted(() => ({ current: false }));
// Default: onboarded. A plugin-first signup arrives with gate_ok false.
const setProfile = vi.hoisted(() => vi.fn().mockResolvedValue({}));
const onboardingState = vi.hoisted(() => ({
	current: { gate_ok: true } as
		| { gate_ok: boolean; profile?: { uses_obsidian?: boolean } }
		| undefined,
}));
const billingState = vi.hoisted(() => ({
	current: {
		caps: { obsidian_connections: null },
		current_connections: { obsidian: 0 },
		device_swap_cooldown_remaining_hours: null,
	} as FakeBilling,
}));
vi.mock("../api/queries", async (importOriginal) => {
	const actual = await importOriginal<typeof import("../api/queries")>();
	return {
		...actual,
		useBillingStatus: () => ({
			data: billingPending.current ? undefined : billingState.current,
			isPending: billingPending.current,
		}),
		useMe: () => ({ data: { id: 1, email: "me@example.com" } }),
		useOnboardingStatus: () => ({ data: onboardingState.current }),
		useSetOnboardingProfile: () => ({ mutateAsync: setProfile }),
		// The cap panel reads this — keep it deterministic across tests so we
		// don't trigger real network fetches via the partial-mock pass-through.
		useConnections: () => ({
			data: [
				{
					kind: "obsidian",
					// Device-flow rows carry their family id here (connectionId reads it).
					client_id: "family-old-laptop",
					key_id: null,
					name: "Old laptop",
					software_id: null,
					software_version: null,
					verified: false,
					logo: null,
					vault_ids: ["1"],
					vault_names: ["Personal"],
					scope: null,
					last_used_at: null,
					connected_at: null,
					first_user_agent: null,
					first_ip: null,
					redirect_uri: null,
					redirect_uris: [],
					cimd_url: null,
				},
			],
			isLoading: false,
		}),
	};
});

// Renders the router's own location so a test can assert what the URL bar
// would show. The page scrubs through the router, and react-router's location
// is the only thing that reflects that — `window.location` is decoupled here.
function LocationProbe() {
	const { pathname, search } = useLocation();
	return <span data-testid="location">{`${pathname}${search}`}</span>;
}

function pageTree(entry: string, qc: QueryClient) {
	return (
		<QueryClientProvider client={qc}>
			<MemoryRouter initialEntries={[entry]}>
				<Routes>
					<Route path="/link" element={<DeviceLinkPage />} />
					<Route path="/onboard" element={<span>wizard</span>} />
				</Routes>
				<LocationProbe />
			</MemoryRouter>
		</QueryClientProvider>
	);
}

// A code that arrived in the URL stops on the "did you start this?" step.
async function confirmLink() {
	fireEvent.click(await screen.findByRole("button", { name: /yes, i started this/iu }));
}

function renderPage(entry = "/link") {
	const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
	return { qc, ...render(pageTree(entry, qc)) };
}

afterEach(() => {
	vi.restoreAllMocks();
	vi.clearAllMocks();
	// A handoff is per-tab and survives a render; without this a stash from one
	// test would be consumed by the next.
	window.sessionStorage.clear();
	billingPending.current = false;
	onboardingState.current = { gate_ok: true };
	// mutateAsync always returns a promise; a bare reset would return undefined.
	setProfile.mockReset().mockResolvedValue({});
	vaultReadyArgs.last = null;
	window.history.replaceState({}, "", "/link");
	authState.current = { isSignedIn: true };
	billingState.current = {
		caps: { obsidian_connections: null },
		current_connections: { obsidian: 0 },
		device_swap_cooldown_remaining_hours: null,
	};
});

describe("DeviceLinkPage", () => {
	// Plugin-first signup (prod 2026-09-25): Obsidian opens /link, the user signs
	// up there, and lands on a vault picker whose Sync button 403s with
	// onboarding_required forever — /link sits outside OnboardingGate. Send them
	// through the wizard first and bring the code back, as /oauth/consent does.
	describe("before onboarding is finished", () => {
		it("sends the user to the wizard with the code parked", async () => {
			onboardingState.current = { gate_ok: false };
			get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
			renderPage("/link?code=ENGR-7X4K");

			await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/onboard"));
			expect(peekPendingAuthorization()?.returnTo).toBe("/link?code=ENGR-7X4K");
			expect(post).not.toHaveBeenCalled();
		});

		// Arriving from the plugin IS the answer to "do you already use
		// Obsidian?" — the wizard must not ask it.
		it("pre-answers uses_obsidian before handing over to the wizard", async () => {
			onboardingState.current = { gate_ok: false };
			setProfile.mockResolvedValue({});
			renderPage("/link?code=ENGR-7X4K");

			await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/onboard"));
			expect(setProfile).toHaveBeenCalledWith({ uses_obsidian: true, signup_source: "plugin" });
		});

		// A returning user whose gate closed for another reason (new ToS, lapsed
		// plan) already answered this. Opening /link must not rewrite it.
		it("leaves an existing uses_obsidian answer alone", async () => {
			onboardingState.current = { gate_ok: false, profile: { uses_obsidian: false } };
			renderPage("/link?code=ENGR-7X4K");

			await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/onboard"));
			expect(setProfile).not.toHaveBeenCalled();
		});

		// No storage (Safari private mode, quota): bouncing would lose the code,
		// and the vault step would then wait on a sync that can never happen.
		it("stays on /link and points to setup when the code cannot be parked", async () => {
			onboardingState.current = { gate_ok: false };
			const setItem = vi.spyOn(window.sessionStorage, "setItem").mockImplementation(() => {
				throw new Error("QuotaExceededError");
			});
			try {
				renderPage("/link?code=ENGR-7X4K");

				expect(await screen.findByRole("link", { name: /finish setting up/iu })).toHaveAttribute(
					"href",
					"/onboard",
				);
				expect(screen.getByTestId("location")).toHaveTextContent(/^\/link/u);
			} finally {
				setItem.mockRestore();
			}
		});

		// The pre-answer is a convenience. Failing it must not strand the user.
		it("still hands over to the wizard when the pre-answer fails", async () => {
			onboardingState.current = { gate_ok: false };
			setProfile.mockRejectedValue(new Error("boom"));
			const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
			renderPage("/link?code=ENGR-7X4K");

			await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/onboard"));
			warn.mockRestore();
		});

		it("parks the code handed over from a sign-in redirect", async () => {
			onboardingState.current = { gate_ok: false };
			signInRedirectTarget({ pathname: "/link", search: "?code=ENGR-7X4K", hash: "" });
			renderPage("/link");

			await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/onboard"));
			expect(peekPendingAuthorization()?.returnTo).toBe("/link?code=ENGR-7X4K");
		});

		it("does not bounce while the onboarding status is still loading", () => {
			onboardingState.current = undefined;
			renderPage("/link?code=ENGR-7X4K");

			expect(screen.getByTestId("location")).toHaveTextContent(/^\/link/u);
			expect(peekPendingAuthorization()).toBeNull();
		});

		// Back from the wizard: the parked trip is spent, and a stash that
		// outlives it would divert a later, unrelated pass through the wizard.
		it("clears the parked link once onboarding is done", async () => {
			stashPendingDeviceLink("ENGR-7X4K");
			get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
			renderPage("/link?code=ENGR-7X4K");

			await confirmLink();
			expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
			expect(peekPendingAuthorization()).toBeNull();
		});
	});

	it("shows a sign-in prompt when signed out", () => {
		authState.current = { isSignedIn: false };
		renderPage();
		expect(screen.getByText(/sign in to link/iu)).toBeInTheDocument();
	});

	// The code field is the only thing to do on this step — you shouldn't have to
	// click into it before typing the code you came here to type.
	it("focuses the code field on arrival", () => {
		renderPage();
		expect(screen.getByPlaceholderText(/XXXX-XXXX/iu)).toHaveFocus();
	});

	// RFC 8628 verification_uri_complete. The plugin opens /link?code=ENGR-7X4K,
	// so the user never retypes what their own machine already knows.
	it("auto-verifies a code supplied in the query string", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage("/link?code=ENGR-7X4K");

		await waitFor(() => expect(get).toHaveBeenCalledWith("/vaults?user_code=ENGR-7X4K"));
		await confirmLink();
		expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
	});

	// The auto-verify is asynchronous (it waits on /billing/status, then
	// /vaults), so starting on the code step meant painting a form the user
	// never has to touch and yanking it away a moment later. From their side
	// that reads as being bounced past a screen they were still looking at.
	it("shows a checking state instead of the code form when the code arrived in the URL", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage("/link?code=ENGR-7X4K");

		// Asserted on the FIRST paint, before any await: the form must never
		// appear, not appear-and-vanish.
		expect(screen.queryByPlaceholderText(/XXXX-XXXX/iu)).not.toBeInTheDocument();
		expect(screen.getByRole("status")).toHaveTextContent(/checking your code/iu);

		await confirmLink();
		expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
	});

	// The signed-out arrival — the COMMON case, since the plugin opens
	// verification_uri_complete for someone who has never signed in on this
	// browser. Stripping the code out of `return_to` (so it never reaches the
	// address bar, history, or Clerk) broke exactly this, and every other test
	// in this file passes the code in the query string, so none of them noticed.
	it("auto-verifies a code handed over from a sign-in redirect", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		// What signInRedirectTarget does on the way to Clerk.
		signInRedirectTarget({ pathname: "/link", search: "?code=ENGR-7X4K", hash: "" });

		renderPage("/link");

		await waitFor(() => expect(get).toHaveBeenCalledWith("/vaults?user_code=ENGR-7X4K"));
		await confirmLink();
		expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
	});

	// The stale-handoff regression. The wizard's Obsidian branch sends the user
	// to a bare /link expecting an EMPTY field to type a fresh code into. An
	// abandoned earlier attempt must not be consumed here and auto-verified
	// into "This code is invalid or has expired."
	it("ignores a handoff captured somewhere other than /link", async () => {
		signInRedirectTarget({ pathname: "/some-vault", search: "?code=PROMO123", hash: "" });

		renderPage("/link");

		expect(screen.getByPlaceholderText(/XXXX-XXXX/iu)).toHaveValue("");
		await waitFor(() => expect(get).not.toHaveBeenCalled());
	});

	// Authorizing is still an explicit act: auto-verify only lists the vaults.
	// Nothing is linked until the user picks one and clicks Sync.
	it("does not authorize on its own after auto-verifying", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage("/link?code=ENGR-7X4K");

		await confirmLink();
		await screen.findByRole("radio", { name: /personal/iu });
		expect(post).not.toHaveBeenCalled();
	});

	// A single-use code shouldn't linger in history, bookmarks, or a shared URL.
	//
	// Asserted on the ROUTER's location, which is what the address bar shows on
	// createBrowserRouter. The old version checked `window.location` under a
	// MemoryRouter — two decoupled things — so it passed no matter what the
	// page did, including when the code was still live in `useLocation()` and
	// being re-emitted into the billing links.
	it("scrubs the code out of the URL once it has been read", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage("/link?code=ENGR-7X4K");

		await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/link"));
		expect(screen.getByTestId("location").textContent).not.toContain("ENGR");
	});

	// Scrub the credential, not the whole query string: other params on this
	// URL belong to whoever put them there.
	it("leaves unrelated query params alone", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage("/link?code=ENGR-7X4K&ref=newsletter");

		await waitFor(() => expect(get).toHaveBeenCalled());
		const url = screen.getByTestId("location").textContent ?? "";
		expect(url).toContain("ref=newsletter");
		expect(url).not.toContain("code=");
	});

	// The default vault selection is cap-aware, and the cap arrives from
	// /billing/status. Typing a code takes longer than that fetch, so only the
	// auto path can outrun it — and when it did, an at-cap user was defaulted
	// onto a create-new row that renders disabled, with Sync still armed for a
	// guaranteed 402.
	it("waits for the vault cap before auto-verifying", async () => {
		billingPending.current = true;
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		const { qc, rerender } = renderPage("/link?code=ENGR-7X4K");

		expect(get).not.toHaveBeenCalled();

		// Same mount, cap now known — the verify must resume on its own rather
		// than needing another visit.
		billingPending.current = false;
		rerender(pageTree("/link?code=ENGR-7X4K", qc));
		await waitFor(() => expect(get).toHaveBeenCalledWith("/vaults?user_code=ENGR-7X4K"));
	});

	describe("at the Free vault cap", () => {
		const atVaultCap = (vaults: number | null) => {
			billingState.current = {
				caps: {
					obsidian_connections: null,
					vaults,
				},
				current_connections: { obsidian: 0 },
				device_swap_cooldown_remaining_hours: null,
			};
		};

		// Linking a second device to the one Free vault is the normal path, so
		// this is a quiet note with an upgrade link, not a warning.
		it("notes the one-vault plan, offers an upgrade, and drops the create rows", async () => {
			atVaultCap(1);
			get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
			renderPage("/link?code=ENGR-7X4K");

			await confirmLink();
			expect(await screen.findByText(/free plan includes 1 vault/iu)).toBeInTheDocument();
			expect(screen.queryByText(/vault limit reached/iu)).not.toBeInTheDocument();
			expect(screen.getByRole("button", { name: /upgrade/iu })).toBeInTheDocument();
			expect(screen.getByRole("radio", { name: /personal/iu })).toBeChecked();
			expect(screen.queryByText("Or create a new vault")).not.toBeInTheDocument();
		});

		it("shows no warning while the account is under the cap", async () => {
			atVaultCap(2);
			get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
			renderPage("/link?code=ENGR-7X4K");

			await confirmLink();
			await screen.findByRole("radio", { name: /personal/iu });
			expect(screen.queryByText(/free plan includes 1 vault/iu)).not.toBeInTheDocument();
		});

		it("does not claim a one-vault Free plan at a two-vault cap", async () => {
			atVaultCap(2);
			get.mockResolvedValue({
				vaults: [
					{ id: 7, name: "Home", note_count: 0 },
					{ id: 8, name: "Work", note_count: 0 },
				],
			});
			renderPage("/link?code=ENGR-7X4K");

			await confirmLink();
			expect(await screen.findByText(/reached your vault limit/iu)).toBeInTheDocument();
			expect(screen.getByRole("button", { name: /upgrade/iu })).toBeInTheDocument();
			expect(screen.queryByText(/free plan includes 1 vault/iu)).not.toBeInTheDocument();
		});
	});

	// RFC 8628 §5.4: typing the code IS the anti-phishing beat, and arriving
	// with ?code= skips it. The suggested vault name comes from an
	// unauthenticated endpoint, so it is not evidence of who is asking.
	it("warns about the requesting device only when the code arrived in the URL", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage("/link?code=ENGR-7X4K");

		await confirmLink();
		expect(
			await screen.findByText(/continue only if you started this link yourself/iu),
		).toBeInTheDocument();
	});

	// RFC 8628 §5.4 remote phishing: someone starts a link and sends the
	// victim /link?code=. A prefilled code must never go straight to the vault
	// picker; it stops on an explicit confirm that names the device, says
	// where the request came from, and shows the code to compare.
	describe("confirm step for a code from a URL", () => {
		const verified = (extra: Record<string, unknown> = {}) =>
			get.mockResolvedValue({
				vaults: [{ id: 7, name: "Personal", note_count: 0 }],
				user_code_valid: true,
				...extra,
			});

		it("stops before the vault picker and shows the device and the code", async () => {
			verified({ suggested_device_name: "Work laptop", requested_from_this_network: true });
			renderPage("/link?code=ENGR-7X4K");

			expect(
				await screen.findByRole("heading", { name: /did you start this link/iu }),
			).toBeInTheDocument();
			expect(screen.getByText("Work laptop")).toBeInTheDocument();
			expect(screen.getByText("ENGR-7X4K")).toBeInTheDocument();
			expect(screen.getByText(/same network as this browser/iu)).toBeInTheDocument();
			expect(screen.queryByRole("radio")).not.toBeInTheDocument();
			expect(post).not.toHaveBeenCalled();
		});

		it("continues to the vault picker only after the user confirms", async () => {
			verified();
			renderPage("/link?code=ENGR-7X4K");

			await confirmLink();
			expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
		});

		it("warns loudly when the request came from another network", async () => {
			verified({ requested_from_this_network: false });
			renderPage("/link?code=ENGR-7X4K");

			expect(await screen.findByRole("alert")).toHaveTextContent(/different network/iu);
		});

		it("names an unnamed device as one you started just now", async () => {
			verified({ suggested_device_name: null, requested_from_this_network: null });
			renderPage("/link?code=ENGR-7X4K");

			expect(await screen.findByText(/a device you started just now/iu)).toBeInTheDocument();
			expect(screen.queryByText(/same network/iu)).not.toBeInTheDocument();
			expect(screen.queryByText(/different network/iu)).not.toBeInTheDocument();
		});

		it("cancel returns to an empty code form and links nothing", async () => {
			verified();
			renderPage("/link?code=ENGR-7X4K");

			fireEvent.click(await screen.findByRole("button", { name: /^cancel$/iu }));

			expect(screen.getByPlaceholderText(/XXXX-XXXX/iu)).toHaveValue("");
			expect(screen.queryByRole("radio")).not.toBeInTheDocument();
			expect(post).not.toHaveBeenCalled();
		});

		it("a typed code needs no confirm: typing it was the check", async () => {
			verified();
			renderPage();

			fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), {
				target: { value: "ENGR7X4K" },
			});
			fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

			expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
			expect(
				screen.queryByRole("heading", { name: /did you start this link/iu }),
			).not.toBeInTheDocument();
		});
	});

	it("does not warn when the user typed the code themselves", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		await screen.findByRole("radio", { name: /personal/iu });
		expect(
			screen.queryByText(/continue only if you started this link yourself/iu),
		).not.toBeInTheDocument();
	});

	it("does not auto-verify when no code was supplied", () => {
		renderPage();
		expect(get).not.toHaveBeenCalled();
	});

	// The backend answers 200 with the user's vault list regardless of whether
	// the code is real — `user_code_valid` is the only signal. Before this,
	// every 8-character string sailed through to the picker and only failed at
	// authorize, three clicks later.
	it("rejects a typed code the backend reports as invalid", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			user_code_valid: false,
		});
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ZZZZZZZZ" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		expect(await screen.findByRole("alert")).toHaveTextContent(/invalid or has expired/iu);
		expect(screen.queryByRole("radio", { name: /personal/iu })).not.toBeInTheDocument();
		// Formatted, not left as the raw 8 characters the user typed: every other
		// value in this field renders as XXXX-XXXX.
		expect(screen.getByPlaceholderText(/XXXX-XXXX/iu)).toHaveValue("ZZZZ-ZZZZ");
	});

	it("rejects an invalid code that arrived in the query string", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			user_code_valid: false,
		});
		renderPage("/link?code=ZZZZ-ZZZZ");

		expect(await screen.findByRole("alert")).toHaveTextContent(/invalid or has expired/iu);
		expect(screen.queryByRole("radio", { name: /personal/iu })).not.toBeInTheDocument();
		// The checking state has to hand back a usable form, or a bad URL code
		// leaves the user staring at a dead-end error with nowhere to retype.
		expect(screen.getByPlaceholderText(/XXXX-XXXX/iu)).toHaveValue("ZZZZ-ZZZZ");
	});

	// A valid code whose plugin sent no vault-name hint reports
	// suggested_vault_name: null. That must NOT read as invalid.
	it("accepts a valid code that has no suggested vault name", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			suggested_vault_name: null,
			user_code_valid: true,
		});
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
	});

	// Forward compatibility: a frontend deployed ahead of the backend sees no
	// `user_code_valid` at all. Rejecting on undefined would break every link.
	it("proceeds when the backend omits user_code_valid entirely", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		expect(await screen.findByRole("radio", { name: /personal/iu })).toBeInTheDocument();
	});

	it("rejects a code that is not 8 characters", () => {
		renderPage();
		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ABC" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		expect(screen.getByRole("alert")).toHaveTextContent(/8 characters/iu);
		expect(get).not.toHaveBeenCalled();
	});

	it("verifies a valid code and authorizes the chosen vault", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		await waitFor(() =>
			expect(post).toHaveBeenCalledWith(
				"/auth/device/authorize",
				expect.objectContaining({ user_code: "ENGR-7X4K", vault_id: 7 }),
			),
		);
		expect(await screen.findByText(/your vault is linked/iu)).toBeInTheDocument();
	});

	async function reachPicker(vaults: unknown[]) {
		get.mockResolvedValue({ vaults });
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();
		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		await screen.findByRole("button", { name: /^sync$/iu });
	}

	describe("vault picker", () => {
		it("sends the connection name the user typed", async () => {
			await reachPicker([{ id: 7, name: "Personal", note_count: 3 }]);
			fireEvent.click(screen.getByRole("radio", { name: /personal/iu }));
			fireEvent.change(screen.getByLabelText(/name this connection/iu), {
				target: { value: "  Work laptop " },
			});
			fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));
			await waitFor(() =>
				expect(post).toHaveBeenCalledWith(
					"/auth/device/authorize",
					expect.objectContaining({ vault_id: 7, label: "Work laptop" }),
				),
			);
		});

		it("suggests a label for the device this browser is on", async () => {
			vi.spyOn(window.navigator, "userAgent", "get").mockReturnValue(
				"Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/130",
			);
			await reachPicker([{ id: 7, name: "Personal", note_count: 3 }]);
			const input = screen.getByLabelText(/name this connection/iu);
			expect(input).toHaveValue("Windows PC");
			fireEvent.click(screen.getByRole("radio", { name: /personal/iu }));
			fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));
			await waitFor(() =>
				expect(post).toHaveBeenCalledWith(
					"/auth/device/authorize",
					expect.objectContaining({ label: "Windows PC" }),
				),
			);
		});

		it("prefers the name the plugin suggested over the browser guess", async () => {
			vi.spyOn(window.navigator, "userAgent", "get").mockReturnValue(
				"Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/130",
			);
			get.mockResolvedValue({
				vaults: [{ id: 7, name: "Personal", note_count: 3 }],
				suggested_device_name: "todd-laptop",
			});
			post.mockResolvedValue({ ok: true, vault_id: 7 });
			renderPage();
			fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), {
				target: { value: "ENGR7X4K" },
			});
			fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
			expect(await screen.findByLabelText(/name this connection/iu)).toHaveValue("todd-laptop");
		});

		it("seeds the new-vault name with the plugin's suggestion and creates it", async () => {
			get.mockResolvedValue({
				vaults: [{ id: 7, name: "Personal", note_count: 3 }],
				suggested_vault_name: "Brain Dump",
			});
			post.mockResolvedValue({ ok: true, vault_id: 8 });
			renderPage();
			fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), {
				target: { value: "ENGR7X4K" },
			});
			fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
			expect(await screen.findByLabelText(/new vault name/iu)).toHaveValue("Brain Dump");
			fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));
			await waitFor(() =>
				expect(post).toHaveBeenCalledWith(
					"/auth/device/authorize",
					expect.objectContaining({ vault_id: "new", vault_name: "Brain Dump" }),
				),
			);
		});

		it("suggests and preselects the existing vault that matches the plugin's name", async () => {
			get.mockResolvedValue({
				vaults: [
					{ id: 7, name: "Personal", note_count: 3 },
					{ id: 8, name: "Health", note_count: 9 },
				],
				suggested_vault_name: "health",
			});
			post.mockResolvedValue({ ok: true, vault_id: 8 });
			renderPage();
			fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), {
				target: { value: "ENGR7X4K" },
			});
			fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
			expect(await screen.findByText("Sync with your matching vault")).toBeInTheDocument();
			expect(screen.getByRole("radio", { name: /health/iu })).toBeChecked();
			expect(screen.getByLabelText(/new vault name/iu)).toHaveValue("");
			// Listed once: the suggestion is not repeated in the list below.
			expect(screen.getAllByRole("radio", { name: /health/iu })).toHaveLength(1);
			fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));
			await waitFor(() =>
				expect(post).toHaveBeenCalledWith(
					"/auth/device/authorize",
					expect.objectContaining({ vault_id: 8 }),
				),
			);
		});

		it("says what is still selected while a search hides it", async () => {
			await reachPicker(
				Array.from({ length: 9 }, (_, i) => ({ id: i + 1, name: `Vault ${i + 1}`, note_count: 0 })),
			);
			fireEvent.click(screen.getByRole("radio", { name: /vault 2\b/iu }));
			fireEvent.click(screen.getByRole("button", { name: /search vaults/iu }));
			fireEvent.change(screen.getByRole("searchbox", { name: /search vaults/iu }), {
				target: { value: "zzz" },
			});
			expect(screen.getByText("Selected: Vault 2")).toBeInTheDocument();
		});

		it("shows no suggestion when the name matches nothing", async () => {
			await reachPicker([{ id: 7, name: "Personal", note_count: 3 }]);
			expect(screen.queryByText("Sync with your matching vault")).toBeNull();
		});

		it("omits the label when the user clears it", async () => {
			await reachPicker([{ id: 7, name: "Personal", note_count: 3 }]);
			fireEvent.change(screen.getByLabelText(/name this connection/iu), { target: { value: "" } });
			fireEvent.click(screen.getByRole("radio", { name: /personal/iu }));
			fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));
			await waitFor(() => expect(post).toHaveBeenCalled());
			expect(post.mock.calls[0]?.[1]).not.toHaveProperty("label");
		});

		it("shows note and file counts and the default tag", async () => {
			await reachPicker([
				{ id: 7, name: "Personal", note_count: 1200, attachment_count: 4, is_default: true },
			]);
			expect(screen.getByText("1,200 notes · 4 files")).toBeInTheDocument();
			expect(screen.getByText("default")).toBeInTheDocument();
		});

		it("offers search only for long vault lists", async () => {
			await reachPicker([{ id: 1, name: "One", note_count: 0 }]);
			expect(screen.queryByRole("button", { name: /search vaults/iu })).toBeNull();
		});

		it("filters a long vault list by name", async () => {
			await reachPicker(
				Array.from({ length: 9 }, (_, i) => ({ id: i + 1, name: `Vault ${i + 1}`, note_count: 0 })),
			);
			fireEvent.click(screen.getByRole("button", { name: /search vaults/iu }));
			fireEvent.change(screen.getByRole("searchbox", { name: /search vaults/iu }), {
				target: { value: "vault 9" },
			});
			expect(screen.getByRole("radio", { name: /vault 9/iu })).toBeInTheDocument();
			expect(screen.queryByRole("radio", { name: /vault 1\b/iu })).toBeNull();
		});
	});

	// This is the actual device-link (plugin-connect) flow — the brief's
	// "onboarding-shell.tsx" file name for this event doesn't match a real
	// step-prop'd component in this codebase; this page's Sync click is the
	// real attempt/success/failure boundary.
	it("emits plugin_connect_started and plugin_connect_succeeded around a successful link", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		expect(mockTrack).toHaveBeenCalledWith("plugin_connect_started", expect.anything());
		await waitFor(() =>
			expect(mockTrack).toHaveBeenCalledWith(
				"plugin_connect_succeeded",
				expect.objectContaining({ vault_id: 7 }),
			),
		);
	});

	it("emits plugin_connect_failed when authorize rejects", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		post.mockRejectedValue(new ApiError(404, "code not found or expired"));
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		await waitFor(() =>
			expect(mockTrack).toHaveBeenCalledWith(
				"plugin_connect_failed",
				expect.objectContaining({ reason: "not_found" }),
			),
		);
	});

	// A code that expires while the user sits on the picker used to leave them
	// there with the error and no way to enter the fresh code from Obsidian.
	it("returns to an empty code form when the code expires at authorize", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		post.mockRejectedValue(new ApiError(404, "code not found or expired"));
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		expect(await screen.findByRole("alert")).toHaveTextContent(/invalid or has expired/iu);
		expect(await screen.findByPlaceholderText(/XXXX-XXXX/iu)).toHaveValue("");
		expect(screen.queryByRole("button", { name: /^sync$/iu })).toBeNull();
	});

	// A 403 "vault not found or not owned by user" also says "not found". It is
	// not an expired code: the code is still good and must stay on the picker.
	it("keeps the picker and the code when authorize fails with a non-404", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		post.mockRejectedValue(new ApiError(403, "vault not found or not owned by user"));
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		// The server's 403 is shown as itself (localized), never as an expiry.
		const alert = await screen.findByRole("alert");
		expect(alert).toHaveTextContent(/permission/iu);
		expect(alert).not.toHaveTextContent(/invalid or has expired/iu);
		expect(screen.getByRole("radio", { name: /personal/iu })).toBeChecked();
	});

	it("says the account is suspended when the vaults are refused for it", async () => {
		get.mockRejectedValue(new ApiError(403, "account_suspended"));
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		expect(await screen.findByRole("alert")).toHaveTextContent(
			"This account is suspended. Contact support.",
		);
	});

	// No vault yet: greet rather than ask to "choose" from an empty list.
	it("welcomes a first vault instead of asking to choose one", async () => {
		get.mockResolvedValue({ vaults: [], user_code_valid: true, suggested_vault_name: "My Notes" });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		expect(await screen.findByRole("heading", { name: "Welcome to Engram" })).toBeVisible();
		expect(
			screen.getByText("Name your first vault. Your Obsidian notes will sync into it."),
		).toBeVisible();
		expect(screen.queryByRole("heading", { name: "Choose a vault to sync" })).toBeNull();
	});

	// The heading used to stay "Link Obsidian Vault" on the success step — a
	// title for a job already finished. It should name the step you're on.
	it("retitles the page for each step", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			user_code_valid: true,
		});
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();
		expect(screen.getByRole("heading", { name: /link obsidian vault/iu })).toBeInTheDocument();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		expect(
			await screen.findByRole("heading", { name: /choose a vault to sync/iu }),
		).toBeInTheDocument();

		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		expect(
			await screen.findByRole("heading", { name: /finish in obsidian/iu }),
		).toBeInTheDocument();
		expect(
			screen.queryByRole("heading", { name: /link obsidian vault/iu }),
		).not.toBeInTheDocument();
	});

	it("lets you continue to the web app without waiting for the first sync", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			user_code_valid: true,
		});
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		expect(
			await screen.findByRole("button", { name: /continue to web app/iu }),
		).toBeInTheDocument();
	});

	// `vault_populated` fires when a vault goes from 0 to 1 notes. Link into a
	// vault that already has notes and it can never fire — so waiting on it is
	// waiting on nothing. The picker already knows note_count; use it.
	it("does not wait for a first sync when the linked vault already has notes", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 12 }],
			user_code_valid: true,
		});
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		// The user still has to go back to Obsidian and finish the sync, so the
		// step MUST render. What can't happen is the waiting — `vault_populated`
		// is a 0->1 event and this vault is already past that.
		expect(
			await screen.findByRole("heading", { name: /finish in obsidian/iu }),
		).toBeInTheDocument();
		expect(screen.queryByText(/waiting for your first sync/iu)).not.toBeInTheDocument();
		expect(screen.queryByText(/the moment it lands/iu)).not.toBeInTheDocument();
	});

	// An empty vault genuinely can produce the event, so the wait is real there.
	// A vault made in the web app holds only the seeded welcome note:
	// note_count 1, but the backend's vault_populated still has its 0->1 to
	// fire on the first real note. Waiting must follow `populated`, not
	// `note_count`, or the page never forwards.
	it("waits for the first sync when the vault holds only the welcome note", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 1, populated: false }],
			user_code_valid: true,
		});
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		expect(await screen.findByText(/waiting for your first sync/iu)).toBeInTheDocument();
	});

	it("waits for the first sync when the linked vault is empty", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			user_code_valid: true,
		});
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		expect(await screen.findByText(/waiting for your first sync/iu)).toBeInTheDocument();
	});

	// Obsidian registers the `obsidian://` URI scheme, so getting the user back
	// to their editor is a link, not an integration. The vault name is the one
	// the plugin sent at device-flow start — i.e. the LOCAL Obsidian vault name,
	// which is exactly what `obsidian://open?vault=` addresses.
	it("offers a deep link back to Obsidian once the vault is linked", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			suggested_vault_name: "My Local Notes",
			user_code_valid: true,
		});
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		const link = await screen.findByRole("link", { name: /open obsidian/iu });
		expect(link).toHaveAttribute("href", "obsidian://open?vault=My%20Local%20Notes");
	});

	// No hint means we cannot address a vault, and `obsidian://open` without one
	// is not a thing. Hide the button rather than render a broken link.
	it("hides the Obsidian deep link when the plugin sent no vault name", async () => {
		get.mockResolvedValue({
			vaults: [{ id: 7, name: "Personal", note_count: 0 }],
			user_code_valid: true,
		});
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		expect(await screen.findByText(/your vault is linked/iu)).toBeInTheDocument();
		expect(screen.queryByRole("link", { name: /open obsidian/iu })).not.toBeInTheDocument();
	});

	it("forwards to the linked vault (sets it active) after authorizing", async () => {
		get.mockResolvedValue({
			vaults: [
				{ id: 7, name: "Personal", note_count: 0 },
				{ id: 9, name: "Work", note_count: 3 },
			],
		});
		post.mockResolvedValue({ ok: true, vault_id: 9 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));

		fireEvent.click(await screen.findByRole("radio", { name: /work/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		await waitFor(() => expect(setActiveVaultId).toHaveBeenCalledWith(9));
	});

	// An empty vault has a 0->1 transition left, so the step promises an
	// automatic hand-off and must be listening for it.
	it("listens for the first sync when the linked vault is empty", async () => {
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		post.mockResolvedValue({ ok: true, vault_id: 7 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		await screen.findByText(/your vault is linked/iu);
		expect(vaultReadyArgs.last?.enabled).toBe(true);
	});

	// A vault that already holds notes will never emit `vault_populated`, and
	// the step says so. Opening the socket anyway meant an unrelated broadcast
	// could still forward the user — doing the thing we just told them we
	// would not do.
	it("does NOT open the socket when the linked vault already has notes", async () => {
		get.mockResolvedValue({ vaults: [{ id: 9, name: "Work", note_count: 3 }] });
		post.mockResolvedValue({ ok: true, vault_id: 9 });
		renderPage();

		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		fireEvent.click(await screen.findByRole("radio", { name: /work/iu }));
		fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));

		await screen.findByText(/your vault is linked/iu);
		expect(vaultReadyArgs.last?.enabled).toBe(false);
	});

	it("shows the heads-up banner (but keeps the code input) when at the Obsidian cap", () => {
		// Free-tier user already syncing one Obsidian device — landing on /link
		// shows a banner explaining the swap (this device will replace the existing
		// one), but the code input stays visible so they can still proceed.
		billingState.current = {
			caps: { obsidian_connections: 2 },
			current_connections: { obsidian: 2 },
			device_swap_cooldown_remaining_hours: null,
		};
		renderPage();
		expect(screen.getByRole("status")).toHaveTextContent(/heads up/iu);
		expect(screen.getByRole("status")).toHaveTextContent(/device limit \(2\)/iu);
		expect(screen.getByRole("status")).toHaveTextContent(/will disconnect/iu);
		expect(screen.getByPlaceholderText(/XXXX-XXXX/iu)).toBeInTheDocument();
	});

	// At the cap, Sync first disconnects the old device. One already revoked
	// elsewhere answers 404: that is the outcome we wanted, not an expired code.
	describe("swap at the device cap", () => {
		const atCap = () => {
			billingState.current = {
				caps: { obsidian_connections: 2 },
				current_connections: { obsidian: 2 },
				device_swap_cooldown_remaining_hours: null,
			};
			get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		};
		const syncPersonal = async () => {
			fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), {
				target: { value: "ENGR7X4K" },
			});
			fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
			fireEvent.click(await screen.findByRole("radio", { name: /personal/iu }));
			fireEvent.click(screen.getByRole("button", { name: /^sync$/iu }));
		};

		it("links anyway when the old device was already disconnected (404)", async () => {
			atCap();
			del.mockRejectedValue(new ApiError(404, "not found"));
			post.mockResolvedValue({ ok: true, vault_id: "7" });
			renderPage();
			await syncPersonal();

			await waitFor(() => expect(post).toHaveBeenCalled());
			expect(del).toHaveBeenCalledWith("/connections/device/family-old-laptop");
			expect(await screen.findByRole("heading", { name: /finish in obsidian/iu })).toBeVisible();
		});

		it("reports a failed disconnect as itself, not as an expired code", async () => {
			atCap();
			del.mockRejectedValue(new ApiError(500, "server exploded"));
			renderPage();
			await syncPersonal();

			await waitFor(() => expect(del).toHaveBeenCalled());
			const alert = await screen.findByRole("alert");
			expect(alert).not.toHaveTextContent(/invalid or has expired/iu);
			expect(post).not.toHaveBeenCalled();
			expect(screen.getByRole("radio", { name: /personal/iu })).toBeInTheDocument();
		});
	});

	it("shows a cooldown banner and disables Sync when atCap and a swap cooldown is active", async () => {
		// Free-tier user just swapped: they're at the obsidian cap AND inside the
		// 24h swap-cooldown window. The implicit-swap UX would disconnect the
		// existing device and then trip the 402 on authorize, leaving them at 0
		// connections — so we block the action and surface the wait time instead.
		billingState.current = {
			caps: { obsidian_connections: 1 },
			current_connections: { obsidian: 1 },
			device_swap_cooldown_remaining_hours: 17,
		};
		get.mockResolvedValue({ vaults: [{ id: 7, name: "Personal", note_count: 0 }] });
		renderPage();

		const alert = screen.getByRole("alert");
		expect(alert).toHaveTextContent(/recently swapped devices/iu);
		expect(alert).toHaveTextContent(/swap again in 17h/iu);
		// The normal "linking will disconnect" heads-up should NOT render when the
		// cooldown banner is up.
		expect(screen.queryByRole("status")).not.toBeInTheDocument();

		// Walk through to the pick-vault step so the Sync button is on screen.
		fireEvent.change(screen.getByPlaceholderText(/XXXX-XXXX/iu), { target: { value: "ENGR7X4K" } });
		fireEvent.click(screen.getByRole("button", { name: /verify/iu }));
		const sync = await screen.findByRole("button", { name: /^sync$/iu });
		expect(sync).toBeDisabled();
	});
});
