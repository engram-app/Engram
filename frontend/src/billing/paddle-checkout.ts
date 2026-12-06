// Paddle.js setup shared by every page that opens a checkout: the billing
// page (plan purchase, payment-method update) and /pay (Paddle's default
// payment link). One init and one settings shape, so a checkout opened from a
// Paddle email link behaves like one opened in the app.
import {
	type CheckoutSettings,
	initializePaddle,
	type Paddle,
	type PaddleEventData,
} from "@paddle/paddle-js";

// ONE Paddle.js instance per page load. Paddle.Initialize may only run once;
// every later caller (billing page, /pay, Retain) goes through Paddle.Update.
let instance: Promise<Paddle | undefined> | null = null;
// Paddle customer id (ctm_) for Retain, remembered so a checkout page that
// boots Paddle first still carries it. Never an email or our own user id.
let retainCustomerId: string | null = null;
// True while Paddle holds a Retain id. `pwCustomer: {}` is Paddle's anonymous
// Retain mode, so it is sent only to clear an id Paddle already has (logout),
// never to a page that has not been given one: before the privacy version
// disclosing in-app Retain is in force the backend sends no id at all.
let retainIdSent = false;

function retainFields(id: string | null): { pwCustomer?: { id?: string } } {
	if (id) {
		retainIdSent = true;
		return { pwCustomer: { id } };
	}
	if (!retainIdSent) {
		return {};
	}
	retainIdSent = false;
	return { pwCustomer: {} };
}

/** What Paddle.js needs to boot: the public client-side token + environment. */
export interface PaddleClientConfig {
	client_token: string;
	environment: "sandbox" | "production";
}

export const INLINE_FRAME_TARGET = "paddle-checkout";

// Paddle's branded-inline-checkout dashboard config (Paddle > Checkout
// > Branded inline checkout) is a single static color set with no
// light/dark variant, tuned for light. `theme: "light"` matches it so
// the unbranded chrome (page background behind fields, default text)
// doesn't clash with the branded fields. Fixed, not tied to the app's
// live theme — a dynamic value here tore down/rebuilt the Paddle
// instance on every app theme toggle, stranding an open checkout.
// Stable inputs only (isInline): the init effect depends on this shape, and
// the locale is layered on at call time. Each Checkout.open gets the FULL
// object, because Paddle.js's merge of partial per-open settings over the
// init defaults is undocumented and this is the payments path.
// `allowLogout: false` on every checkout: the buyer cannot switch email inside
// Paddle and split into a second Paddle customer from the signed-in account.
export function checkoutSettings(isInline: boolean): CheckoutSettings {
	return isInline
		? {
				displayMode: "inline",
				frameTarget: INLINE_FRAME_TARGET,
				frameInitialHeight: 450,
				// No fixed min-height: Paddle auto-resizes the iframe to fit its
				// content, and a hard floor overrode the downward resize — so the
				// short post-payment success screen was stranded in a tall 450px
				// box. frameInitialHeight covers the initial paint before Paddle
				// reports the real height. (min-width matches Paddle's own sample.)
				frameStyle: "width:100%; min-width:312px; background:transparent; border:none;",
				theme: "light",
				variant: "one-page",
				allowLogout: false,
			}
		: { displayMode: "overlay", theme: "light", variant: "one-page", allowLogout: false };
}

export function resetPaddleForTests() {
	instance = null;
	retainCustomerId = null;
	retainIdSent = false;
}

// `locale: "en"` is only the default; every Checkout.open passes the full
// settings again with the rendered app locale (see checkoutSettings).
export function initPaddle(
	config: PaddleClientConfig,
	isInline: boolean,
	eventCallback?: (event: PaddleEventData) => void,
): Promise<Paddle | undefined> {
	const checkout = { settings: { ...checkoutSettings(isInline), locale: "en" } };
	if (instance) {
		return instance.then((paddle) => {
			paddle?.Update({ eventCallback, checkout, ...retainFields(retainCustomerId) });
			return paddle;
		});
	}
	instance = initializePaddle({
		token: config.client_token,
		environment: config.environment,
		eventCallback,
		checkout,
		...retainFields(retainCustomerId),
	});
	return instance;
}

/**
 * Paddle Retain (in-app payment recovery) needs Paddle.js on logged-in pages
 * with the Paddle customer id. Users without one (free, never checked out)
 * load nothing. A changed id or logout (null) goes through Paddle.Update.
 */
export async function syncRetainCustomer(
	config: PaddleClientConfig,
	customerId: string | null,
): Promise<void> {
	retainCustomerId = customerId;
	try {
		if (instance) {
			const paddle = await instance;
			const fields = retainFields(customerId);
			if (fields.pwCustomer) {
				paddle?.Update(fields);
			}
			return;
		}
		if (!customerId) {
			return;
		}
		instance = initializePaddle({
			token: config.client_token,
			environment: config.environment,
			...retainFields(customerId),
		});
		await instance;
	} catch {
		// Retain is best-effort on every logged-in page: an ad blocker or CDN
		// outage stopping Paddle.js is expected and not actionable, and must not
		// surface as an unhandled rejection in Sentry once per page load. The
		// billing page awaits the same promise and shows its own error.
	}
}
