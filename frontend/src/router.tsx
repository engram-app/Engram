import { lazy, type ReactNode, Suspense } from "react";
import { createBrowserRouter, Navigate, Outlet } from "react-router";
import { whenLoaded } from "@/lib/when-loaded";
import AuthGuard from "./auth/auth-guard";
import CatchAllRoute from "./auth/catch-all-route";
import SignInPage from "./auth/sign-in";
import SignUpPage from "./auth/sign-up";
import { UnsentCheckHost } from "./auth/unsent-check";
import { UpgradeDialogProvider } from "./billing/upgrade-dialog-provider";
import type { EngramConfig } from "./config";
import LoadingScreen from "./layout/loading-screen";
import RouteErrorBoundary from "./route-error-boundary";
import { ROUTES, TRASH_SEGMENT, VAULT_PREFIX } from "./routes";
// Settings is a hash overlay mounted at the AuthGuard level (not inside
// AppLayout) so /link and /oauth/consent, which sit outside the app shell
// and link to `#settings/billing`, still resolve the overlay. Eager: it is a
// ~2 KB pass-through (the dialog itself stays lazy), and as its own chunk it
// sat alone in the boot path as one more sequential round trip.
import SettingsOverlayHost from "./settings/settings-overlay-host";
import LoadingPane from "./viewer/loading-pane";
import { VaultItemPage } from "./viewer/note-chunks";

// Route-level code splitting. The viewer stack alone (remark/rehype +
// KaTeX wiring + CodeMirror behind NotePage) dominated a 1.78 MB main
// chunk that even the sign-in page had to parse. Entry surfaces
// (sign-in/up, guards) stay eager; everything behind navigation —
// including the authenticated app shell — loads on demand.

// The app-shell layouts all resolve through ONE barrel module so they share a
// single async chunk (no gate → shell → layout chunk waterfall). This is what
// keeps yjs / phoenix / react-resizable-panels / the folder tree out of the
// eager bundle that gates the sign-in page.
const AppLayout = lazy(() =>
	whenLoaded(import("./layout/app-shell")).then((m) => ({ default: m.AppLayout })),
);
const OnboardingGate = lazy(() =>
	whenLoaded(import("./layout/app-shell")).then((m) => ({ default: m.OnboardingGate })),
);
const OnboardingShell = lazy(() =>
	whenLoaded(import("./layout/app-shell")).then((m) => ({ default: m.OnboardingShell })),
);
// Onboarding entry surface — same one-chunk barrel pattern.
const OnboardLayout = lazy(() =>
	whenLoaded(import("./onboarding/onboard-entry")).then((m) => ({ default: m.OnboardLayout })),
);
const OnboardRedirect = lazy(() =>
	whenLoaded(import("./onboarding/onboard-entry")).then((m) => ({ default: m.OnboardRedirect })),
);
const Dashboard = lazy(() => whenLoaded(import("./viewer/dashboard")));
const VaultRoute = lazy(() =>
	whenLoaded(import("./layout/app-shell")).then((m) => ({ default: m.VaultRoute })),
);
const VaultRedirect = lazy(() => whenLoaded(import("./viewer/vault-redirect")));
const LegacyNoteRedirect = lazy(() => whenLoaded(import("./viewer/legacy-note-redirect")));
// Wikilink hrefs name notes by path/title; this resolves them to /v/:slug/:id.
const TrashPage = lazy(() => whenLoaded(import("./trash/trash-page")));
const PayPage = lazy(() => whenLoaded(import("./billing/pay-page")));
const ResetPasswordPage = lazy(() => whenLoaded(import("./features/auth/ResetPasswordPage")));
const UploadLinkPage = lazy(() => whenLoaded(import("./upload-link/upload-page")));
const DeviceLinkPage = lazy(() => whenLoaded(import("./device/device-link-page")));
const OAuthAuthorizePage = lazy(() => whenLoaded(import("./oauth/oauth-authorize-page")));
// Dev-only (see the guarded route below). The `lazy()` MUST live inside the
// DEV ternary, not at plain module scope: a bare `lazy(() => import(...))`
// still emits its chunk in a production build even when the only route
// referencing it is guarded away. Verified the hard way, it shipped 4.3 kB of
// dead weight. With the dynamic import in a statically-false branch, Rollup
// drops it entirely.
const ConnectorQcPage = import.meta.env.DEV
	? lazy(() => whenLoaded(import("./dev/connector-qc-page")))
	: null;
// `/settings` and `/settings/*` are the old path route. Phoenix still serves
// the SPA for those paths, so old bookmarks boot and land here.
const LegacySettingsRedirect = lazy(() =>
	whenLoaded(import("./settings/legacy-settings-redirect")),
);
const AgreementPage = lazy(() => whenLoaded(import("./onboarding/agreement-page")));
const HeardPage = lazy(() => whenLoaded(import("./onboarding/heard-page")));
const OnboardBillingPage = lazy(() => whenLoaded(import("./onboarding/onboard-billing-page")));
const OnboardVaultPage = lazy(() => whenLoaded(import("./onboarding/onboard-vault-page")));
// Operator-only; renders the 404 page for everyone else.
const OperatorInsightsPage = lazy(() => whenLoaded(import("./operator/insights-page")));

const routeFallback = <LoadingPane />;

function suspended(el: ReactNode) {
	return <Suspense fallback={routeFallback}>{el}</Suspense>;
}

// Layout-level boundary: full-screen fallback matching AuthGuard's own
// loading state, so the auth-resolve → shell-chunk-fetch handoff doesn't
// flash between two different spinners.
function suspendedScreen(el: ReactNode) {
	return <Suspense fallback={<LoadingScreen />}>{el}</Suspense>;
}

// Root layout — mounts the UpgradeDialogProvider INSIDE the router so the
// dialog's `useNavigate` works, and so any nested API call that 402s opens
// the modal via the module-level handler. Wrapping `RouterProvider` from
// `main.tsx` would not give the provider router context.
function RootLayout() {
	// Dev-only route-level crash trigger — the twin of main.tsx's `?boom` (which
	// throws ABOVE the router to hit RootErrorBoundary). This throws INSIDE the
	// router, so it exercises the route errorElement (RouteErrorBoundary) — the
	// path a real route crash like the note editor takes. Visit `?routeboom`.
	// Stripped from prod by the import.meta.env.DEV gate.
	if (import.meta.env.DEV && new URLSearchParams(window.location.search).has("routeboom")) {
		throw new Error("Intentional crash (?routeboom) — testing the route error boundary");
	}
	return (
		<UpgradeDialogProvider>
			<Outlet />
			<UnsentCheckHost />
		</UpgradeDialogProvider>
	);
}

// Router is constructed inside `createAppRouter(config)` so the auth-provider
// and billing-enabled branches can read runtime config. Module-level
// consumers (e.g. clerk-auth-provider's `routerPush`) read `appRouter`,
// which AppShell populates BEFORE first render via `appRouterFor`.
type AppRouter = ReturnType<typeof createBrowserRouter>;

let _appRouter: AppRouter | null = null;

let _routerConfig: EngramConfig | null = null;

// The ONE router for a config: builds and installs it on the first call,
// returns that same instance after. Render calls this, and StrictMode
// double-invokes render work in dev; a second build would leave Clerk's
// getAppRouter() driving a router the screen never shows.
export function appRouterFor(config: EngramConfig): AppRouter {
	if (!_appRouter || _routerConfig !== config) {
		_appRouter = createAppRouter(config);
		_routerConfig = config;
	}
	return _appRouter;
}

// Lazy getter used by code paths that need to imperatively navigate
// (e.g. Clerk's routerPush). Throws if invoked before BootstrapGate
// mounted — that would be a wiring regression worth surfacing loudly.
export function getAppRouter(): AppRouter {
	if (!_appRouter) {
		throw new Error("Router accessed before appRouterFor() ran");
	}
	return _appRouter;
}

// ponytail: `config` is unused now that settings (the only config-branching
// route) moved into settings-layout.tsx. Kept as a parameter (renamed with
// the `_` prefix biome expects for intentionally-unused args) because
// main.tsx and BootstrapGate call createAppRouter(config) and a future
// config-gated route is a plausible reason to re-add branching here.
export function createAppRouter(_config: EngramConfig): AppRouter {
	return createBrowserRouter([
		{
			element: <RootLayout />,
			// Global route error boundary. RR bubbles any descendant route throw to
			// the nearest errorElement; this is the only one, so every route crash
			// (incl. lazy-chunk load failures past the vite:preloadError guard)
			// renders the app's ErrorFallback instead of RR's default page.
			errorElement: <RouteErrorBoundary />,
			children: [
				// Public routes
				{ path: ROUTES.SIGN_IN, element: <SignInPage /> },
				{ path: ROUTES.SIGN_UP, element: <SignUpPage /> },
				// Public reset — the one-time token IS the credential.
				{ path: ROUTES.RESET_PASSWORD, element: suspended(<ResetPasswordPage />) },
				// Public: MCP upload link. The fragment token is the credential and the
				// page runs without the auth provider (see main.tsx).
				{ path: ROUTES.UPLOAD, element: suspended(<UploadLinkPage />) },
				// Public: Paddle email links (`?_ptxn=`) land in logged-out tabs.
				{ path: ROUTES.PAY, element: suspended(<PayPage />) },
				// Dev-only connector QC gallery — spreads into nothing in production.
				...(ConnectorQcPage
					? [{ path: "/__qc/connectors", element: suspended(<ConnectorQcPage />) }]
					: []),

				// Authenticated routes
				{
					element: <AuthGuard />,
					children: [
						{
							// Hash-addressed settings overlays EVERY authenticated route,
							// including /link and /oauth/consent which sit outside the app
							// shell and link to `#settings/billing`.
							element: suspendedScreen(<SettingsOverlayHost />),
							children: [
								// Onboarding wizard — itself protected by AuthGuard, but NOT by
								// OnboardingGate (would redirect-loop).
								{
									path: "/onboard",
									element: suspendedScreen(<OnboardLayout />),
									children: [
										{ index: true, element: suspended(<OnboardRedirect />) },
										{ path: "agreement", element: suspended(<AgreementPage />) },
										{ path: "billing", element: suspended(<OnboardBillingPage />) },
										{ path: "heard", element: suspended(<HeardPage />) },
										{ path: "vault", element: suspended(<OnboardVaultPage />) },
										// Removed steps (tools, about) and anything else stale: back to
										// the resolver, which sends the user to their real next step.
										{ path: "*", element: <Navigate to="/onboard" replace /> },
									],
								},

								// /link is reachable mid-onboarding — the wizard's Obsidian branch
								// requires the user to complete device-flow here before progressing.
								// Sits OUTSIDE the OnboardingGate to dodge the redirect-to-/onboard.
								{ path: ROUTES.DEVICE_LINK, element: suspended(<DeviceLinkPage />) },

								// OAuth consent — reachable mid-onboarding so an MCP client (e.g.
								// Claude Desktop) initiating a connection during signup can complete
								// the OAuth dance without being bounced to /onboard.
								{ path: ROUTES.OAUTH_CONSENT, element: suspended(<OAuthAuthorizePage />) },

								// Operator insights: outside the onboarding gate and the app shell.
								{
									path: ROUTES.OPERATOR_INSIGHTS,
									// The 404 is handed in, not imported by the lazy page: that
									// import split the auth shell out of the entry chunk (+4 KB
									// gzipped initial JS, over the bundle budget).
									element: suspended(<OperatorInsightsPage notFound={<CatchAllRoute />} />),
								},

								// Dashboard tree — gated by OnboardingGate.
								{
									element: suspendedScreen(<OnboardingGate />),
									children: [
										{
											// OnboardingShell wraps the dashboard tree so the first-vault
											// modal and checklist only mount on the main app surface —
											// NOT on /settings/*, /device-link, or /oauth.
											element: suspendedScreen(
												<OnboardingShell>
													<Outlet />
												</OnboardingShell>,
											),
											children: [
												{
													element: suspendedScreen(<AppLayout />),
													children: [
														// Bare `/` picks a vault; `/note/:id` is the pre-vault-scoping URL shape.
														{ path: ROUTES.HOME, element: suspended(<VaultRedirect />) },
														// Bare `/v` — truncating a vault URL to its own prefix is a
														// natural move once the scheme is `/v/<something>`. Reuses
														// the same picker `/` uses rather than 404ing.
														{ path: VAULT_PREFIX, element: suspended(<VaultRedirect />) },
														{ path: "/note/:id", element: suspended(<LegacyNoteRedirect />) },
														// Vault-scoped, under the `/v` prefix. The prefix is what keeps a
														// user-named vault from ever shadowing (or being shadowed by) a
														// top-level route — no reserved-slug list required. Listed last
														// for readability only; RR ranks static segments above dynamic
														// ones during matching regardless of declaration order.
														{
															path: `${VAULT_PREFIX}/:slug`,
															element: suspended(<VaultRoute />),
															children: [
																{ index: true, element: suspended(<Dashboard />) },
																{ path: TRASH_SEGMENT, element: suspended(<TrashPage />) },
																{ path: ":itemId", element: suspended(<VaultItemPage />) },
															],
														},
													],
												},
											],
										},
									],
								},

								// Legacy path settings. Phoenix still serves the SPA for these
								// (router.ex) so old bookmarks boot and land on the hash form.
								{ path: "/settings", element: suspended(<LegacySettingsRedirect />) },
								{ path: "/settings/*", element: suspended(<LegacySettingsRedirect />) },
							],
						},
					],
				},

				// Catch-all — auth-aware: signed-out visitors are bounced to sign-in
				// (with return_to), signed-in users see the real 404. A typo for a
				// logged-in user is just a typo; for a logged-out one there's nothing
				// to do on a 404 but authenticate.
				{ path: "*", element: <CatchAllRoute /> },
			],
		},
	]);
}
