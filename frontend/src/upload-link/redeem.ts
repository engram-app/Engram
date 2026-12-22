import { getApiBase, joinApiUrl } from "../api/base";
import { isObject } from "../lib/is-object";

/** The reply of `POST /api/upload-links/redeem`. */
interface LinkSession {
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

/** `unavailable`: the server refused the token (used, expired, revoked,
 *  unknown). `network`: no answer we could read (offline, a CORS preflight a
 *  chat host's sandbox origin failed, a 5xx), so the token may
 *  still be unspent and the plain link can still work. `busy`: a rate limit;
 *  the token is unspent and works again in a minute. */
type RedeemFailure = "unavailable" | "network" | "busy";

type Redeemed = { ok: true; session: LinkSession } | { ok: false; reason: RedeemFailure };

const STRING_FIELDS = ["session_token", "owner_hint", "folder", "session_expires_at"];
const NUMBER_FIELDS = ["max_files", "max_bytes", "used_files", "used_bytes", "part_size"];

function isLinkSession(v: unknown): v is LinkSession {
	if (!isObject(v)) {
		return false;
	}
	const vault: unknown = Reflect.get(v, "vault");
	return (
		isObject(vault) &&
		typeof Reflect.get(vault, "id") === "string" &&
		typeof Reflect.get(vault, "name") === "string" &&
		STRING_FIELDS.every((k) => typeof Reflect.get(v, k) === "string") &&
		NUMBER_FIELDS.every((k) => typeof Reflect.get(v, k) === "number") &&
		Array.isArray(Reflect.get(v, "formats"))
	);
}

/** The link token from the URL fragment, which is then cleared from the
 *  address bar (history, Referer, error reports) before anything else runs. */
function takeLinkToken(): string {
	const token = window.location.hash.replace(/^#/u, "");
	window.history.replaceState(null, "", window.location.pathname + window.location.search);
	return token;
}

async function redeem(token: string): Promise<Redeemed> {
	if (!token) {
		return { ok: false, reason: "unavailable" };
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
		if (res.status === 410) {
			return { ok: false, reason: "unavailable" };
		}
		if (res.status === 429) {
			return { ok: false, reason: "busy" };
		}
		if (!res.ok) {
			return { ok: false, reason: "network" };
		}
		const body: unknown = await res.json();
		return isLinkSession(body) ? { ok: true, session: body } : { ok: false, reason: "network" };
	} catch {
		return { ok: false, reason: "network" };
	}
}

// One redeem per page load. The token is single use and React StrictMode runs
// effects twice; a second run would find the hash already cleared.
let started: Promise<Redeemed> | null = null;

async function redeemOnce(): Promise<Redeemed> {
	const token = takeLinkToken();
	const result = await redeem(token);
	if (!result.ok && result.reason !== "unavailable") {
		// Unspent, or perhaps so: the reload the page asks for needs it back.
		const { pathname, search } = window.location;
		window.history.replaceState(null, "", `${pathname}${search}#${token}`);
	}
	return result;
}

/** Redeem the link in this page's URL, once. */
function redeemFromLocation(): Promise<Redeemed> {
	started ??= redeemOnce();
	return started;
}

/** Test seam. */
function resetRedeem(): void {
	started = null;
}

export type { LinkSession, Redeemed, RedeemFailure };
export { redeem, redeemFromLocation, resetRedeem, takeLinkToken };
