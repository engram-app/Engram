// frontend/scripts/csp-headers.ts
// Builds the Content-Security-Policy for app.engram.page (the Cloudflare
// Worker-assets saas build) from scripts/csp-policy.json, the same file
// lib/engram_web/csp.ex reads for the Phoenix-served SPA (staging, self-host).
// Per-environment hosts come from the build's own config, never from a list:
//   - Clerk Frontend API host: decoded from VITE_CLERK_PUBLISHABLE_KEY, so a
//     pk_live build trusts clerk.engram.page and nothing on clerk.accounts.dev.
//   - API origin: VITE_API_BASE / VITE_WS_BASE.
//   - Attachment store (direct transfer): VITE_STORAGE_ORIGIN.
//   - Report endpoint: Sentry's security endpoint, derived from VITE_SENTRY_DSN.
// Inline scripts in the built index.html are allowed by sha256 hash, computed
// from the final file, so a changed inline script can never ship unhashed.
import { createHash } from "node:crypto";
import policy from "./csp-policy.json" with { type: "json" };

type Env = Record<string, string | undefined>;
type Directives = Map<string, string[]>;

const REPORT_GROUP = "csp-endpoint";

const HOSTNAME = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+$/;

const hash = (text: string) =>
	`'sha256-${createHash("sha256").update(text, "utf8").digest("base64")}'`;

function origin(url: string | undefined): string[] {
	return url ? [new URL(url).origin] : [];
}

function add(directives: Directives, name: string, sources: readonly string[]) {
	const current = directives.get(name) ?? [];
	directives.set(name, [...new Set([...current, ...sources])]);
}

function build(
	clerkOrigin: string,
	extra: Record<string, string[]>,
	reportOnly: boolean,
): Directives {
	const directives: Directives = new Map();
	const overrides: Record<string, string[]> = reportOnly ? policy.report_only_overrides : {};
	for (const [name, sources] of Object.entries(policy.base)) {
		directives.set(name, [...(overrides[name] ?? sources)]);
	}
	for (const name of policy.clerk_directives) {
		add(directives, name, [clerkOrigin]);
	}
	for (const integration of Object.values(policy.integrations)) {
		for (const [name, sources] of Object.entries(integration)) {
			add(directives, name, sources);
		}
	}
	for (const [name, sources] of Object.entries(extra)) {
		add(directives, name, sources);
	}
	return directives;
}

function render(directives: Directives, tail: string[] = []): string {
	const parts = policy.directive_order
		.map((name) => [name, ...(directives.get(name) ?? [])])
		.filter((d) => d.length > 1)
		.map((d) => d.join(" "));
	return [...parts, ...tail].join("; ");
}

export const CSP_MARKER =
	"#! content-security-policy: generated at build time by scripts/csp-headers.ts";

/** `https://<host>` encoded in a Clerk publishable key, or null if it is not one. */
export function clerkFrontendApiOrigin(publishableKey: string | undefined): string | null {
	const encoded = /^pk_(?:live|test)_(?<host>[A-Za-z0-9+/=]+)$/.exec(publishableKey ?? "")?.groups
		?.host;
	if (!encoded) {
		return null;
	}
	const decoded = Buffer.from(encoded, "base64").toString("utf8");
	const host = decoded.endsWith("$") ? decoded.slice(0, -1) : decoded;
	return HOSTNAME.test(host) ? `https://${host}` : null;
}

/** Sentry's CSP report URL for a browser DSN, or null when there is no DSN. */
export function sentrySecurityEndpoint(
	dsn: string | undefined,
	environment = "production",
): string | null {
	if (!dsn) {
		return null;
	}
	const url = new URL(dsn);
	const projectId = url.pathname.replace(/^\/+|\/+$/g, "");
	if (!(url.username && projectId && HOSTNAME.test(url.hostname))) {
		throw new Error("[csp] VITE_SENTRY_DSN is not a Sentry DSN");
	}
	return `https://${url.host}/api/${projectId}/security/?sentry_key=${url.username}&sentry_environment=${environment}`;
}

/** Bodies of the attribute-less inline `<tag>` blocks (external/module scripts carry attributes). */
export function inlineBlocks(html: string, tag: "script" | "style"): string[] {
	const re = new RegExp(`<${tag}>([\\s\\S]*?)</${tag}>`, "g");
	return [...html.matchAll(re)].map((m) => m[1] ?? "");
}

export interface SaasPolicies {
	enforced: string;
	reportOnly: string;
	reportEndpoint: string | null;
}

export function saasPolicies(env: Env, indexHtml: string): SaasPolicies {
	const clerkOrigin = clerkFrontendApiOrigin(env.VITE_CLERK_PUBLISHABLE_KEY);
	if (!clerkOrigin) {
		throw new Error(
			"[csp] cannot derive the Clerk Frontend API host from VITE_CLERK_PUBLISHABLE_KEY",
		);
	}
	const scriptHashes = inlineBlocks(indexHtml, "script").map(hash);
	const styleHashes = inlineBlocks(indexHtml, "style").map(hash);
	// The attachment store's presign origin: the browser PUTs and GETs direct
	// attachment parts there (src/api/attachment-transfer.ts).
	const api = {
		"connect-src": [
			...origin(env.VITE_API_BASE),
			...origin(env.VITE_WS_BASE),
			...origin(env.VITE_STORAGE_ORIGIN),
		],
	};
	const reportEndpoint = sentrySecurityEndpoint(env.VITE_SENTRY_DSN);
	const reportTail = reportEndpoint
		? [`report-uri ${reportEndpoint}`, `report-to ${REPORT_GROUP}`]
		: [];

	const enforced = render(
		build(clerkOrigin, { ...api, "script-src": scriptHashes }, false),
		reportTail,
	);
	const reportOnly = render(
		build(clerkOrigin, { ...api, "script-src": scriptHashes, "style-src": styleHashes }, true),
	);
	return { enforced, reportOnly, reportEndpoint };
}

/** Replace the marker line in public/_headers with the generated header lines. */
export function injectCsp(
	template: string,
	{ enforced, reportOnly, reportEndpoint }: SaasPolicies,
): string {
	const lines = template.split("\n");
	const at = lines.findIndex((line) => line.trim() === CSP_MARKER);
	if (at < 0) {
		throw new Error(`[csp] _headers has no marker line "${CSP_MARKER}"`);
	}
	const indent = lines[at]?.match(/^\s*/)?.[0] ?? "  ";
	const generated = [
		`Content-Security-Policy: ${enforced}`,
		`Content-Security-Policy-Report-Only: ${reportOnly}`,
		...(reportEndpoint ? [`Reporting-Endpoints: ${REPORT_GROUP}="${reportEndpoint}"`] : []),
	].map((line) => indent + line);
	lines.splice(at, 1, ...generated);
	return lines.join("\n");
}
