import { getApiBase, joinApiUrl } from "../api/base";

/** The reply of `POST /api/upload-links/redeem`. */
export interface LinkSession {
	session_token: string;
	vault: { id: string; name: string };
	owner_hint: string;
	folder: string;
	max_files: number;
	max_bytes: number;
	used_files: number;
	used_bytes: number;
	formats: number[];
	part_size: number;
	session_expires_at: string;
}

export type Redeemed = { ok: true; session: LinkSession } | { ok: false };

function isLinkSession(v: unknown): v is LinkSession {
	if (typeof v !== "object" || v === null) {
		return false;
	}
	const r = v as Record<string, unknown>;
	const vault = r.vault as Record<string, unknown> | null | undefined;
	return (
		typeof r.session_token === "string" &&
		typeof vault?.id === "string" &&
		typeof vault?.name === "string" &&
		typeof r.owner_hint === "string" &&
		typeof r.folder === "string" &&
		typeof r.max_files === "number" &&
		typeof r.max_bytes === "number" &&
		typeof r.used_files === "number" &&
		typeof r.used_bytes === "number" &&
		Array.isArray(r.formats) &&
		typeof r.part_size === "number" &&
		typeof r.session_expires_at === "string"
	);
}

/** The link token from the URL fragment, which is then cleared from the
 *  address bar (history, Referer, error reports) before anything else runs. */
export function takeLinkToken(): string {
	const token = window.location.hash.replace(/^#/u, "");
	window.history.replaceState(null, "", window.location.pathname + window.location.search);
	return token;
}

async function redeem(token: string): Promise<Redeemed> {
	if (!token) {
		return { ok: false };
	}
	try {
		// No Authorization header: the token in the body is the credential.
		const res = await fetch(joinApiUrl(getApiBase(), "/api/upload-links/redeem"), {
			method: "POST",
			headers: { "content-type": "application/json" },
			body: JSON.stringify({ token }),
			credentials: "omit",
			referrerPolicy: "no-referrer",
		});
		if (!res.ok) {
			return { ok: false };
		}
		const body: unknown = await res.json();
		return isLinkSession(body) ? { ok: true, session: body } : { ok: false };
	} catch {
		return { ok: false };
	}
}

// One redeem per page load. The token is single use and React StrictMode runs
// effects twice; a second run would find the hash already cleared.
let started: Promise<Redeemed> | null = null;

/** Redeem the link in this page's URL, once. */
export function redeemFromLocation(): Promise<Redeemed> {
	started ??= redeem(takeLinkToken());
	return started;
}

/** Test seam. */
export function resetRedeem(): void {
	started = null;
}
