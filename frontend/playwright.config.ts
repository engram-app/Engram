import { defineConfig, devices } from "@playwright/test";

const isCI = Boolean(process.env.CI);

// Ports — configurable via env for parallel CI, defaults for local dev
const LOCAL_BACKEND_PORT = Number(process.env.PW_LOCAL_BACKEND_PORT ?? 4000);
const LOCAL_VITE_PORT = Number(process.env.PW_LOCAL_VITE_PORT ?? 5173);
const CLERK_BACKEND_PORT = Number(process.env.PW_CLERK_BACKEND_PORT ?? 4001);
const CLERK_VITE_PORT = Number(process.env.PW_CLERK_VITE_PORT ?? 5174);

// Clerk webServers are only started when Clerk credentials are available.
const clerkPublishableKey = process.env.VITE_CLERK_PUBLISHABLE_KEY ?? "";
const hasClerkCreds = clerkPublishableKey.length > 0;

// Vite 8.4 locks one dev server per project; we run two (local and clerk auth).
const viteDev = (port: number) => `bun run dev -- --port ${port} --bypass-lock`;

export default defineConfig({
	testDir: "./e2e",
	timeout: 30_000,
	expect: { timeout: 10_000 },
	fullyParallel: false,
	forbidOnly: isCI,
	// One worker in CI. Each spec drives two browser contexts (tabs A+B) doing
	// live CRDT, so running spec files in parallel piles context onto the shared
	// self-hosted runner and starves the SPA's lazy note/editor load past the
	// wait budgets (the note-live-update / tree-ops / note-properties flakes,
	// issue #547). Locally, leave Playwright to pick worker count.
	workers: isCI ? 1 : undefined,
	// One retry in CI. retries: 0 (#2013) turned known tree-ops-sync flakes red
	// on every main run. A pass-on-retry is still RECORDED: the json reporter
	// below marks it `flaky`, so the flake ledger can count it.
	retries: isCI ? 1 : 0,
	// list: per-test durations in the CI log (the github reporter prints only
	// failures, so nobody could see which spec ate the 10+ minutes). json: a
	// machine-readable record (incl. the `flaky` outcome) for the flake ledger.
	reporter: isCI
		? [["github"], ["list"], ["json", { outputFile: "test-results/results.json" }]]
		: "html",
	globalSetup: "./e2e/global-setup.ts",
	globalTeardown: "./e2e/global-teardown.ts",
	use: {
		trace: "on-first-retry",
		screenshot: "only-on-failure",
		...devices["Desktop Chrome"],
		// The app follows navigator.languages; pin English so specs do not depend on the dev machine's locale.
		locale: "en-US",
	},

	projects: [
		{
			name: "local",
			testMatch:
				/\/(?:local-auth|dark-mode|mobile|note-live-update|note-properties|tree-ops-sync|wiki-nav|i18n-detection|i18n-onboarding|device-link)\.spec\.ts$/u,
			use: {
				baseURL: `http://localhost:${LOCAL_VITE_PORT}`,
			},
		},
		{
			// iPhone geometry and touch (iPhone 15 descriptor), run in CHROMIUM.
			// WebKit would be the faithful engine, but it needs gstreamer and
			// other system libraries the CI runner VMs lack, and the job user has
			// no sudo to `playwright install --with-deps` them per run. The spec
			// asserts DOM attributes, computed font sizes and element roles,
			// which do not differ by engine. Switch to webkit once the runner
			// image has `playwright install-deps webkit` baked in.
			name: "ios",
			testMatch: /\/ios-keyboard\.spec\.ts$/u,
			use: {
				...devices["iPhone 15"],
				browserName: "chromium",
				locale: "en-US",
				baseURL: `http://localhost:${LOCAL_VITE_PORT}`,
			},
		},
		{
			// Audits the production bundle Phoenix serves, not the Vite dev server
			// (see the spec), so its baseURL is the backend.
			name: "lighthouse",
			testMatch: /\/lighthouse\.spec\.ts$/u,
			use: {
				baseURL: `http://localhost:${LOCAL_BACKEND_PORT}`,
			},
		},
		{
			name: "clerk",
			testMatch:
				/\/(?:clerk-auth|onboarding-ftux|oauth-consent-onboarding|mcp-first-journey|web-first-journey|i18n-onboarding-clerk)\.spec\.ts$/u,
			use: {
				baseURL: `http://localhost:${CLERK_VITE_PORT}`,
			},
		},
	],

	webServer: [
		{
			command: "mix phx.server",
			cwd: "..",
			// /api/health is a bare liveness check (always 200 once the Endpoint
			// boots) — it doesn't prove Postgres is attached, so it can pass
			// before the app can actually serve a real request. /health/deep
			// round-trips Ecto.Repo, which is the earliest point the backend is
			// genuinely usable (#964 — boot-race false-ready flake).
			url: `http://localhost:${LOCAL_BACKEND_PORT}/api/health/deep`,
			timeout: 120_000,
			reuseExistingServer: !isCI,
			stdout: "pipe",
			stderr: "pipe",
			env: {
				MIX_ENV: "dev",
				// :debug logs every SQL query (~55k lines per CI run).
				LOG_LEVEL: process.env.LOG_LEVEL ?? (isCI ? "info" : "debug"),
				AUTH_PROVIDER: "local",
				// First-run admin claim token; e2e/support/api.ts sends the same default.
				ENGRAM_SETUP_TOKEN: process.env.ENGRAM_SETUP_TOKEN ?? "e2e-setup-token",
				PHX_SERVER: "true",
				PORT: String(LOCAL_BACKEND_PORT),
				// ENCRYPTION_MASTER_KEY: MIX_ENV=dev falls back to the dev-only key
				// (Engram.RuntimeConfig.dev_encryption_master_key/0).
				KEY_PROVIDER: process.env.KEY_PROVIDER ?? "local",
			},
		},
		{
			command: viteDev(LOCAL_VITE_PORT),
			cwd: ".",
			// A bare `port:` check only proves Vite accepted a TCP connection —
			// not that its /api proxy can actually reach Phoenix (#964). Poll
			// through the proxy so this only goes green once the whole chain
			// (Vite -> proxy -> Phoenix -> Postgres) is really up.
			url: `http://localhost:${LOCAL_VITE_PORT}/api/health/deep`,
			// Must cover Phoenix's boot budget too: this URL proxies to Phoenix,
			// so a 15s cap would fail Vite while Phoenix is still legitimately booting.
			timeout: 120_000,
			reuseExistingServer: !isCI,
			env: {
				VITE_AUTH_PROVIDER: "local",
				VITE_API_TARGET: `http://localhost:${LOCAL_BACKEND_PORT}`,
			},
		},
		// Clerk servers are only started when credentials are present (CI or explicit local dev).
		...(hasClerkCreds
			? [
					{
						command: "mix phx.server",
						cwd: "..",
						// A locally reused server (reuseExistingServer) must have ENGRAM_FRONTEND_URL set, or mcp-first fails with a relative redirect.
						// See the "local" project's Phoenix webServer entry above (#964).
						url: `http://localhost:${CLERK_BACKEND_PORT}/api/health/deep`,
						timeout: 120_000,
						reuseExistingServer: !isCI,
						stdout: "pipe" as const,
						stderr: "pipe" as const,
						env: {
							MIX_ENV: "dev",
							LOG_LEVEL: process.env.LOG_LEVEL ?? (isCI ? "info" : "debug"),
							AUTH_PROVIDER: "clerk",
							PHX_SERVER: "true",
							PORT: String(CLERK_BACKEND_PORT),
							KEY_PROVIDER: process.env.KEY_PROVIDER ?? "local",
							CLERK_JWKS_URL: process.env.CLERK_JWKS_URL ?? "",
							CLERK_ISSUER: process.env.CLERK_ISSUER ?? "",
							CLERK_PUBLISHABLE_KEY: clerkPublishableKey,
							// The saas split: Phoenix and the SPA on different origins, so
							// /oauth/authorize 302s to the SPA's consent page absolutely.
							// mcp-first-journey.spec.ts drives a real MCP client through it.
							ENGRAM_FRONTEND_URL: `http://localhost:${CLERK_VITE_PORT}`,
						},
					},
					{
						command: viteDev(CLERK_VITE_PORT),
						cwd: ".",
						// See the "local" project's Vite webServer entry above (#964).
						url: `http://localhost:${CLERK_VITE_PORT}/api/health/deep`,
						// Same Phoenix-boot budget as the local Vite entry above.
						timeout: 120_000,
						reuseExistingServer: !isCI,
						env: {
							VITE_AUTH_PROVIDER: "clerk",
							VITE_CLERK_PUBLISHABLE_KEY: clerkPublishableKey,
							VITE_API_TARGET: `http://localhost:${CLERK_BACKEND_PORT}`,
						},
					},
				]
			: []),
	],
});
