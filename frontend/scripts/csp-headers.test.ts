// @vitest-environment node
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
	CSP_MARKER,
	clerkFrontendApiOrigin,
	injectCsp,
	inlineBlocks,
	saasPolicies,
	sentrySecurityEndpoint,
} from "./csp-headers";

// Clerk publishable keys are `pk_<env>_` + base64("<frontend api host>$").
const pk = (env: "live" | "test", host: string) =>
	`pk_${env}_${Buffer.from(`${host}$`).toString("base64")}`;

const PROD_ENV = {
	VITE_CLERK_PUBLISHABLE_KEY: pk("live", "clerk.engram.page"),
	VITE_API_BASE: "https://api.engram.page",
	VITE_WS_BASE: "wss://api.engram.page",
	VITE_STORAGE_ORIGIN: "https://s3.amazonaws.com",
	VITE_SENTRY_DSN: "https://abc123@o42.ingest.us.sentry.io/77",
};

const THEME = `"use strict"; document.documentElement.classList.add('dark');`;
const CONFIG = `window.__ENGRAM_CONFIG__={"authProvider":"clerk"}`;
const SPLASH = "@layer splash { body { margin: 0; } }";
const INDEX_HTML = `<!doctype html><html><head><style>${SPLASH}</style><script>${THEME}</script>
<script type="module" crossorigin src="/assets/index-abc.js"></script><script>${CONFIG}</script></head><body></body></html>`;

const sha = (text: string) =>
	`'sha256-${createHash("sha256").update(text, "utf8").digest("base64")}'`;

function directive(policy: string, name: string): string[] {
	const found = policy
		.split(";")
		.map((d) => d.trim().split(/\s+/))
		.find(([n]) => n === name);
	if (!found) {
		throw new Error(`no ${name} in ${policy}`);
	}
	return found.slice(1);
}

describe("prod (app.engram.page) policy", () => {
	const { enforced, reportOnly } = saasPolicies(PROD_ENV, INDEX_HTML);

	it("allows no inline or eval script, only hashes of the shell's own inline scripts", () => {
		const scriptSrc = directive(enforced, "script-src");
		expect(scriptSrc).not.toContain("'unsafe-inline'");
		expect(scriptSrc).not.toContain("'unsafe-eval'");
		expect(scriptSrc).toContain(sha(THEME));
		expect(scriptSrc).toContain(sha(CONFIG));
		expect(scriptSrc.filter((s) => s.startsWith("'sha256-"))).toHaveLength(2);
	});

	it("lets the attachment core compile and reach the attachment store, nothing wider", () => {
		expect(directive(enforced, "script-src")).toContain("'wasm-unsafe-eval'");
		const connect = directive(enforced, "connect-src");
		expect(connect).toContain("https://s3.amazonaws.com");
		expect(connect.filter((s) => s.includes("amazonaws"))).toEqual(["https://s3.amazonaws.com"]);
	});

	it("trusts only the prod Clerk Frontend API host, never a Clerk dev-instance wildcard", () => {
		expect(enforced).not.toContain("clerk.accounts.dev");
		expect(enforced).not.toMatch(/https:\/\/\*\.clerk\.com(?:\s|;|$)/);
		expect(directive(enforced, "script-src")).toContain("https://clerk.engram.page");
		expect(directive(enforced, "connect-src")).toContain("https://clerk.engram.page");
		expect(directive(enforced, "frame-src")).toContain("https://clerk.engram.page");
	});

	it("locks down framing, plugins, base and forms", () => {
		expect(directive(enforced, "frame-ancestors")).toEqual(["'none'"]);
		expect(directive(enforced, "object-src")).toEqual(["'none'"]);
		expect(directive(enforced, "base-uri")).toEqual(["'self'"]);
		expect(directive(enforced, "form-action")).toEqual(["'self'"]);
	});

	it("reaches the API over https and wss, plus Paddle, Retain, Sentry and the CF beacon", () => {
		const connect = directive(enforced, "connect-src");
		for (const host of [
			"https://api.engram.page",
			"wss://api.engram.page",
			"https://*.paddle.com",
			"https://retain-api.profitwell.com",
			"https://*.ingest.us.sentry.io",
			"https://cloudflareinsights.com",
		]) {
			expect(connect).toContain(host);
		}
		expect(directive(enforced, "script-src")).toContain("https://*.paddle.com");
		expect(directive(enforced, "script-src")).toContain("https://challenges.cloudflare.com");
	});

	// Attachment previews hand the browser an object URL: the PDF viewer
	// fetches it (connect-src) and <audio>/<video> play it (media-src, which
	// otherwise falls back to default-src 'self'). 'self' never matches blob:.
	it("lets attachment previews load their blob: object URLs", () => {
		expect(directive(enforced, "connect-src")).toContain("blob:");
		expect(directive(enforced, "media-src")).toEqual(["'self'", "blob:"]);
	});

	it("reports violations to Sentry's security endpoint", () => {
		const url =
			"https://o42.ingest.us.sentry.io/api/77/security/?sentry_key=abc123&sentry_environment=production";
		expect(directive(enforced, "report-uri")).toEqual([url]);
		expect(directive(enforced, "report-to")).toEqual(["csp-endpoint"]);
	});

	it("runs a stricter report-only policy: styles without unsafe-inline", () => {
		const style = directive(reportOnly, "style-src");
		expect(style).not.toContain("'unsafe-inline'");
		expect(style).toContain(sha(SPLASH));
		expect(directive(reportOnly, "script-src")).not.toContain("'unsafe-inline'");
		expect(reportOnly).not.toContain("report-uri");
	});
});

describe("clerkFrontendApiOrigin", () => {
	it("decodes the Frontend API host from a live or test publishable key", () => {
		expect(clerkFrontendApiOrigin(pk("live", "clerk.engram.page"))).toBe(
			"https://clerk.engram.page",
		);
		expect(clerkFrontendApiOrigin(pk("test", "key-longhorn-79.clerk.accounts.dev"))).toBe(
			"https://key-longhorn-79.clerk.accounts.dev",
		);
	});

	it("rejects anything that is not a clean hostname", () => {
		expect(clerkFrontendApiOrigin("")).toBeNull();
		expect(clerkFrontendApiOrigin("pk_live_notbase64!!")).toBeNull();
		expect(clerkFrontendApiOrigin(pk("live", "evil.com; script-src *"))).toBeNull();
		expect(clerkFrontendApiOrigin(pk("live", "*.clerk.accounts.dev"))).toBeNull();
	});
});

describe("sentrySecurityEndpoint", () => {
	it("is null without a DSN, so no report directives are emitted", () => {
		expect(sentrySecurityEndpoint(undefined)).toBeNull();
		const { enforced } = saasPolicies({ ...PROD_ENV, VITE_SENTRY_DSN: "" }, INDEX_HTML);
		expect(enforced).not.toContain("report-uri");
		expect(enforced).not.toContain("report-to");
	});
});

describe("saasPolicies input checks", () => {
	it("fails the build when the Clerk host cannot be derived", () => {
		expect(() =>
			saasPolicies({ ...PROD_ENV, VITE_CLERK_PUBLISHABLE_KEY: "nope" }, INDEX_HTML),
		).toThrow(/Clerk/);
	});

	it("ignores external and module scripts when hashing", () => {
		expect(inlineBlocks(INDEX_HTML, "script")).toEqual([THEME, CONFIG]);
	});
});

describe("public/_headers (served by Cloudflare for app.engram.page)", () => {
	const template = readFileSync(
		fileURLToPath(new URL("../public/_headers", import.meta.url)),
		"utf8",
	);

	it("carries no hand-written CSP: the policy is generated at build time", () => {
		expect(template).not.toMatch(/^\s*Content-Security-Policy/im);
		expect(template).toContain(CSP_MARKER);
	});

	it("enforces the generated policy and a path-free referrer policy", () => {
		const built = injectCsp(template, saasPolicies(PROD_ENV, INDEX_HTML));
		expect(built).toMatch(/^ {2}Content-Security-Policy: default-src 'self'/m);
		expect(built).toMatch(/^ {2}Content-Security-Policy-Report-Only: /m);
		expect(built).toMatch(/^ {2}Reporting-Endpoints: csp-endpoint="https:\/\/o42\.ingest/m);
		expect(built).toMatch(/^ {2}Referrer-Policy: strict-origin$/m);
		expect(built).not.toContain(CSP_MARKER);
	});

	it("refuses a template without the marker", () => {
		expect(() =>
			injectCsp("/*\n  X-Frame-Options: DENY\n", saasPolicies(PROD_ENV, INDEX_HTML)),
		).toThrow(/marker/);
	});
});
