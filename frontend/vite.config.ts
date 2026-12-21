import { readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { sentryVitePlugin } from "@sentry/vite-plugin";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import type { HtmlTagDescriptor, Plugin } from "vite";
import { defineConfig } from "vite";
import { bootstrapConfigFromEnv } from "./scripts/bootstrap-config";
import { injectCsp, saasPolicies } from "./scripts/csp-headers";

/// <reference types="vitest" />

const apiTarget = process.env.VITE_API_TARGET ?? "http://localhost:4000";

// Saas-only bootstrap optimizations, gated on VITE_INLINE_BOOTSTRAP_CONFIG=1
// (set by `bun run build:saas`). The selfhost build leaves the flag unset, so
// this plugin is a no-op and the SSR-injected / fetched config path is wholly
// untouched. It does three things to cut time-to-login-modal:
//   1. preconnect + dns-prefetch to clerk.engram.page so the TLS handshake to
//      Clerk's FAPI happens DURING main-bundle parse, not after React mounts.
//   2. inline window.__ENGRAM_CONFIG__ so loadConfig() resolves synchronously
//      and the SPA never blocks first render on a /config.json round trip.
//   3. modulepreload the Clerk vendor + auth-provider + sign-in chunks so they
//      download in parallel with the main bundle instead of in a lazy waterfall.
function inlineBootstrap(): Plugin {
	const CLERK_CHUNKS = new Set(["clerk-auth-provider", "clerk-sign-in"]);
	return {
		name: "engram-inline-bootstrap",
		apply: "build",
		transformIndexHtml: {
			order: "post",
			handler(html, ctx) {
				if (process.env.VITE_INLINE_BOOTSTRAP_CONFIG !== "1") {
					return;
				}

				const { config, errors } = bootstrapConfigFromEnv(process.env);
				if (errors.length > 0) {
					throw new Error(`[inline-bootstrap] ${errors.join("; ")}`);
				}

				const tags: HtmlTagDescriptor[] = [
					{
						tag: "link",
						attrs: { rel: "preconnect", href: "https://clerk.engram.page", crossorigin: "" },
						injectTo: "head-prepend",
					},
					{
						tag: "link",
						attrs: { rel: "dns-prefetch", href: "https://clerk.engram.page" },
						injectTo: "head-prepend",
					},
					{
						tag: "script",
						children: `window.__ENGRAM_CONFIG__=${JSON.stringify(config)}`,
						injectTo: "head",
					},
				];

				for (const output of Object.values(ctx.bundle ?? {})) {
					if (output.type === "chunk" && CLERK_CHUNKS.has(output.name)) {
						tags.push({
							tag: "link",
							attrs: { rel: "modulepreload", href: `/${output.fileName}` },
							injectTo: "head",
						});
					}
				}

				return { html, tags };
			},
		},
	};
}

// Saas-only (same VITE_INLINE_BOOTSTRAP_CONFIG gate): write the enforced
// Content-Security-Policy into dist/_headers, which Cloudflare serves for
// app.engram.page. Runs after the bundle is written so the inline-script
// hashes come from the final index.html, including the config script that
// inlineBootstrap() adds. Any failure fails the build: shipping without the
// policy, or with a stale hash that blanks the app, are both worse.
function cspHeaders(): Plugin {
	let outDir = "";
	return {
		name: "engram-csp-headers",
		apply: "build",
		configResolved(config) {
			outDir = resolve(config.root, config.build.outDir);
		},
		closeBundle() {
			if (process.env.VITE_INLINE_BOOTSTRAP_CONFIG !== "1") {
				return;
			}
			const indexHtml = readFileSync(join(outDir, "index.html"), "utf8");
			const template = readFileSync(
				fileURLToPath(new URL("./public/_headers", import.meta.url)),
				"utf8",
			);
			writeFileSync(
				join(outDir, "_headers"),
				injectCsp(template, saasPolicies(process.env, indexHtml)),
			);
		},
	};
}

// Sentry source-map upload + release tagging. Active only when
// SENTRY_AUTH_TOKEN is present at build time (i.e. CI on the deploy
// workflow, never local dev). Plugin is a no-op otherwise — set
// `disable: true` so it doesn't try to upload empty assets.
const sentryAuthToken = process.env.SENTRY_AUTH_TOKEN;

// Source maps must NEVER ship to the public asset directory — they fully
// de-minify and expose application source. Sentry's plugin deletes them
// after upload, but ONLY when it is active; the Cloudflare Workers saas
// deploy builds with no SENTRY_AUTH_TOKEN, so the plugin self-disables and
// the maps would otherwise be served at app.engram.page. This fallback
// strips every leftover *.map from the build output whenever Sentry is not
// doing the upload (and therefore not deleting them itself).
function stripSourceMaps(outDir: string): Plugin {
	const deleteMaps = (dir: string) => {
		for (const entry of readdirSync(dir, { withFileTypes: true })) {
			const full = join(dir, entry.name);
			if (entry.isDirectory()) {
				deleteMaps(full);
			} else if (entry.name.endsWith(".map")) {
				rmSync(full);
			}
		}
	};

	return {
		name: "engram-strip-source-maps",
		apply: "build",
		closeBundle() {
			try {
				deleteMaps(outDir);
			} catch {
				// outDir may not exist (aborted build) — nothing to strip.
			}
		},
	};
}

const buildOutDir = fileURLToPath(new URL("../priv/static/app", import.meta.url));

export default defineConfig({
	test: {
		environment: "happy-dom",
		globals: true,
		// CI-only stopgap: shared runner VM is overloaded (load 21-26 on 8 cores), so
		// 5s defaults flake. Revert once the medium runner label (Engram#2943) lands.
		...(process.env.CI ? { testTimeout: 20_000, hookTimeout: 20_000 } : {}),
		setupFiles: ["./src/test-setup.ts"],
		// e2e specs run under Playwright; only the pure helpers in e2e/support are unit-tested.
		exclude: ["**/node_modules/**", "**/dist/**", "**/e2e/**/*.spec.ts"],
		// @atomic-editor/editor's compiled dist/*.js uses extensionless relative
		// imports (e.g. `from './AtomicCodeMirrorEditor'`), which is invalid under
		// Node's native ESM resolver. Vitest externalizes node_modules deps to
		// Node's loader by default; `inline` routes it through Vite's own
		// (extension-tolerant) transform instead. Bundlers (esbuild/Vite build)
		// already tolerate this without any config — only Vitest's SSR path needs it.
		server: { deps: { inline: ["@atomic-editor/editor"] } },
	},
	// Tailwind v4 loads the typography plugin via `@plugin` in main.css —
	// the vite plugin's `plugins` option is ignored in this version.
	plugins: [
		react(),
		tailwindcss(),
		sentryVitePlugin({
			org: process.env.SENTRY_ORG ?? "engram-app",
			project: process.env.SENTRY_PROJECT ?? "engram-frontend",
			authToken: sentryAuthToken,
			disable: !sentryAuthToken,
			release: { name: process.env.VITE_GIT_SHA },
			// When Sentry IS uploading, have it delete the maps it just uploaded.
			sourcemaps: { filesToDeleteAfterUpload: ["**/*.map"] },
			// A Sentry API blip must NOT fail the production image build (it broke a
			// deploy on 2026-06-24). errorHandler downgrades upload/release failures
			// to a warning so the build — and the deploy — proceeds. The app ships
			// fine without sourcemaps; only Sentry stack-trace readability degrades.
			errorHandler: (err) => {
				console.warn(
					"[sentry-vite-plugin] non-fatal: sourcemap/release step failed, continuing build:",
					err?.message ?? err,
				);
			},
		}),
		// Backstop for builds where Sentry is disabled (no auth token).
		stripSourceMaps(buildOutDir),
		// Saas-only: inline config + preconnect + clerk modulepreload (no-op
		// unless VITE_INLINE_BOOTSTRAP_CONFIG=1).
		inlineBootstrap(),
		cspHeaders(),
	],
	resolve: {
		alias: {
			"@": fileURLToPath(new URL("./src", import.meta.url)),
		},
	},
	base: "/",
	// The v3 sealing worker (src/api/v3-seal-client.ts) is a module Worker:
	// emit it as ES so it can share chunks with the app.
	worker: { format: "es" },
	// Scan only the app's own page for deps to pre-bundle. Vite's default scans
	// every *.html, which includes the MCP upload widget (src/upload-link/
	// widget.html): its `virtual:engram-core-wasm` import only resolves under
	// vite.widget.config.ts, and one unresolved import makes Vite skip the
	// WHOLE scan. Deps were then found at runtime, and each late find answers
	// "504 Outdated Optimize Dep" and full-reloads the page mid-use (the
	// dark-mode e2e sign-in that lost its session, #3121). The CI e2e step
	// fails if "Failed to run dependency scan" comes back.
	optimizeDeps: { entries: ["index.html"] },
	build: {
		outDir: "../priv/static/app",
		emptyOutDir: true,
		// 'hidden' generates maps (so Sentry can de-minify stack traces) but omits
		// the //# sourceMappingURL comment, so browsers never auto-fetch them.
		// The maps themselves are removed from served output after build by the
		// Sentry plugin (on upload) or the stripSourceMaps backstop (otherwise).
		sourcemap: "hidden",
	},
	server: {
		port: 5173,
		// Dev-only: lets a cloudflared quick tunnel (https://<id>.trycloudflare.com)
		// reach the dev server, e.g. to see Paddle's real checkout frame.
		allowedHosts: [".trycloudflare.com"],
		proxy: {
			// changeOrigin rewrites the Host header to the target — required when
			// VITE_API_TARGET points at a remote host routed by Host (e.g. Cloudflare);
			// harmless against localhost.
			//
			// Anchored as a RegExp (a leading ^ makes Vite treat the key as one)
			// because a bare "/api" is a PREFIX match. Vault URLs now live under
			// /v/ so a slug can no longer be mistaken for an API path at all,
			// but the anchor still matters for any other top-level route whose
			// name starts with "api" (and it documents the trap). Proxying it
			// serves Phoenix's prebuilt index.html into the dev server, whose
			// hashed asset URLs 404 — the app then hangs on "Loading…".
			//
			// The `?` in the class matters: Vite matches against the RAW req.url,
			// query string included, so `[/?]` is what keeps /api?foo=1 proxied
			// while /api-2?foo=1 still reaches the SPA.
			"^/api(?:$|[/?])": {
				target: apiTarget,
				changeOrigin: true,
			},
			// OAuth API endpoints — Phoenix-served JSON. /oauth/consent is a SPA
			// route (React renders consent UI) so we DON'T proxy that one.
			// Paddle notification destination, so one tunnel to :5173 also carries
			// webhooks to Phoenix.
			"^/webhooks/": { target: apiTarget, changeOrigin: true },
			"/oauth/register": { target: apiTarget, changeOrigin: true },
			"/oauth/token": { target: apiTarget, changeOrigin: true },
			"/oauth/revoke": { target: apiTarget, changeOrigin: true },
			"/oauth/authorize": { target: apiTarget, changeOrigin: true },
			"/.well-known": {
				target: apiTarget,
				changeOrigin: true,
			},
			// Anchored for the same reason as /api above. Vault slugs now live
			// under /v/ so they can no longer be confused with this prefix, but
			// the anchor still keeps any other top-level path beginning "socket"
			// off the WebSocket proxy. The upgrade handler matches on the raw
			// req.url too, so /socket/websocket?vsn=2.0.0 still proxies.
			"^/socket(?:$|[/?])": {
				target: apiTarget,
				changeOrigin: true,
				ws: true,
			},
		},
	},
});
