import { CheckoutEventNames, type CheckoutOpenOptions, type Paddle } from "@paddle/paddle-js";
import { useQueryClient } from "@tanstack/react-query";
import { Loader2 } from "lucide-react";
import { useCallback, useEffect, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { intlLocale } from "@/lib/intl-locale";
import { notify } from "@/lib/notify";
import { SUPPORT_MAILTO } from "@/lib/support";
import type { CheckoutMethod } from "../analytics/events";
import { track } from "../analytics/track";
import { ApiError, api } from "../api/client";
import {
	type BillingCadence,
	type BillingStatus,
	invalidateBillingState,
	type OnboardingStatus,
	useBillingConfig,
	useBillingHistory,
	useBillingStatus,
	useBillingSubscriptionDetail,
	useMe,
} from "../api/queries";
import { useStableT, useT } from "../i18n/locale-provider";
import { msg } from "../i18n/msg";
import { paddleLocale } from "../i18n/vendor-locales";
import BillingHistoryTable from "./billing-history-table";
import CancelPanel from "./cancel-panel";
import CurrentPlanCard from "./current-plan-card";
import { downloadInvoice } from "./download-invoice";
import EmbedBucketRow from "./embed-bucket-row";
import { checkoutSettings, INLINE_FRAME_TARGET, initPaddle } from "./paddle-checkout";
import PausedSubscriptionCard from "./paused-subscription-card";
import PaymentMethodCard from "./payment-method-card";
import PendingChangeBanner from "./pending-change-banner";
import {
	CadenceToggle,
	CheckoutSummary,
	type CheckoutTotals,
	checkoutTotals,
	FREE_TIER,
	formatPlanPrice,
	PLAN_CATALOG,
	PlanAccordionRow,
	PlanCard,
	type PlanTier,
	useRenewalNotice,
} from "./plan-cards";
import PlanChangePanel from "./plan-change-panel";
import { upgradeSource } from "./upgrade-source";
import { UsagePanel } from "./usage-limits";
import {
	type SubscriptionActivatedPayload,
	useSubscriptionActivatedEvents,
} from "./use-subscription-activated-events";

// Time after CHECKOUT_COMPLETED we keep Paddle's own "Payment successful"
// screen visible while waiting for the backend subscription_activated push.
// Past this we close Paddle and surface a small recovery banner — the push
// listener stays connected, so a late broadcast still routes the user.
const COOLDOWN_MS = 15_000;

// A checkout closed after PAYMENT_INITIATED with no COMPLETED may still have
// taken the money (redirect flows like 3DS or PayPal can drop COMPLETED). Wait
// this long for the activation push or a paying billing state, refetching
// every CONFIRM_POLL_MS, before saying the buyer is not subscribed.
const CONFIRM_WINDOW_MS = 30_000;
const CONFIRM_POLL_MS = 5000;

// Paddle transaction statuses that mean the money was taken (or invoiced).
const PAID_TRANSACTION_STATUSES = new Set(["billed", "paid", "completed"]);

// Paddle's status for the caller's checkout transaction; null when the backend
// does not know it (404), "error" when the check itself failed.
async function checkoutTransactionStatus(transactionId: string): Promise<string | null> {
	try {
		const { status } = await api.get<{ status: string }>(
			`/billing/checkout-transactions/${encodeURIComponent(transactionId)}`,
		);
		return status;
	} catch (err) {
		return err instanceof ApiError && err.status === 404 ? null : "error";
	}
}

function isPayingStatus(status: string | undefined): status is "active" | "trialing" {
	return status === "active" || status === "trialing";
}

// Dev-only: Paddle's checkout iframe can't embed on a non-default-port
// localhost origin (its frame-ancestors only allows the bare host at :80/:443),
// so `vite dev` swaps the real frame for a stub that lets you walk the whole
// onboarding flow. `import.meta.env.DEV` is false in production builds, so this
// path is compiled out and never ships. Excluded under `TEST` so unit tests
// exercise the real inline-frame path (vitest sets DEV=true too).
//
// Only on a loopback host: reached through an HTTPS tunnel (bare host on :443)
// the real frame embeds fine, and the stub would hide the screen being tested.
const DEV_FAKE_CHECKOUT =
	import.meta.env.DEV &&
	!import.meta.env.TEST &&
	["localhost", "127.0.0.1"].includes(window.location.hostname);

// Paddle's own CheckoutEventsPaymentMethodTypes ("apple-pay", "google-pay", …)
// use hyphens; CHECKOUT_METHODS uses underscores to match every other enum
// member in this app. Anything Paddle adds later (Alipay, WeChat Pay, …)
// collapses to "unknown" rather than growing this analytics enum silently.
function toCheckoutMethod(type: string | undefined): CheckoutMethod {
	switch (type) {
		case "card":
			return "card";
		case "apple-pay":
			return "apple_pay";
		case "google-pay":
			return "google_pay";
		case "paypal":
			return "paypal";
		default:
			return "unknown";
	}
}

// Every Paddle.js checkout event's `data` carries this shape once a payment
// method has been chosen, but the SDK's own per-event union types don't
// narrow it for us here — walked defensively, same as the eventCallback's
// transaction_id extraction below.
function paymentMethodFrom(data: unknown): string | undefined {
	if (typeof data !== "object" || data === null || !("payment" in data)) {
		return undefined;
	}
	const { payment } = data;
	if (typeof payment !== "object" || payment === null || !("method_details" in payment)) {
		return undefined;
	}
	const { method_details } = payment;
	if (
		typeof method_details !== "object" ||
		method_details === null ||
		!("type" in method_details)
	) {
		return undefined;
	}
	const { type } = method_details;
	return typeof type === "string" ? type : undefined;
}

interface BillingPageProps {
	hideHeading?: boolean;
	onActivated?: (status: OnboardingStatus) => void;
	// Onboarding-only: renders a "Free" row in the mobile accordion group so all
	// tiers share one open-at-a-time state. Settings omits it (no free option
	// there). Routes through a different handler than the paid checkout.
	freeOption?: { onContinue: () => void; loading?: boolean };
	// Onboarding-only: fired when the inline Paddle checkout view opens/closes so
	// the wrapper can hide its own chrome (header, free link) during payment.
	onCheckoutActiveChange?: (active: boolean) => void;
	// Onboarding-only: fired specifically while the Paddle frame itself (or its
	// dev stand-in) is showing — narrower than onCheckoutActiveChange, which
	// also covers the slow/finalizing states. Those render our own
	// theme-aware SlowActivationBanner/spinner, so the wrapper must NOT force
	// its card light for them the way it does for the Paddle-branded frame.
	onCheckoutFrameActiveChange?: (active: boolean) => void;
}

function SlowActivationBanner({
	transactionId,
	onRefresh,
}: {
	transactionId: string | null;
	onRefresh: () => void;
}) {
	const { t } = useT();
	return (
		<div role="alert" className="rounded-lg border border-border bg-muted/50 p-4 text-sm">
			<p className="font-medium text-foreground">
				{t("Payment received. We're finishing your activation in the background.")}
			</p>
			<p className="mt-1 text-muted-foreground">
				{t("This usually takes seconds. Refresh in a moment, or contact support if it persists.")}
			</p>
			<div className="mt-3 flex flex-wrap gap-2">
				<Button size="sm" onClick={onRefresh}>
					{t("Refresh")}
				</Button>
				<Button
					size="sm"
					variant="outline"
					onClick={() => {
						const subject = encodeURIComponent("Activation taking too long");
						const body = encodeURIComponent(
							`Hi — my payment went through but my account hasn't activated.\n\nReference: ${transactionId ?? "n/a"}`,
						);
						window.location.href = `${SUPPORT_MAILTO}?subject=${subject}&body=${body}`;
					}}
				>
					{t("Contact support")}
				</Button>
			</div>
			{transactionId ? (
				<p className="mt-3 text-muted-foreground text-xs">
					{t("Reference number: {id}", { id: transactionId })}
				</p>
			) : null}
		</div>
	);
}

// The buyer closed Paddle after starting a payment but before COMPLETED (a
// dismissed wallet sheet, an abandoned 3DS challenge). Nothing was activated,
// so say so plainly; never "received" or "activating" here.
function CheckingPaymentNotice() {
	const { t } = useT();
	return (
		<section
			aria-live="polite"
			className="flex flex-col items-center justify-center gap-3 py-16 text-center"
		>
			<Loader2 className="size-6 animate-spin text-primary-ink" aria-hidden="true" />
			<p className="text-muted-foreground text-sm">{t("Checking your payment…")}</p>
		</section>
	);
}

function UnfinishedPaymentBanner({ onRetry }: { onRetry: () => void }) {
	const { t } = useT();
	return (
		<div role="alert" className="rounded-lg border border-border bg-muted/50 p-4 text-sm">
			<p className="font-medium text-foreground">
				{t("Your payment did not finish, so you have not been subscribed.")}
			</p>
			<div className="mt-3">
				<Button size="sm" onClick={onRetry}>
					{t("Try again")}
				</Button>
			</div>
		</div>
	);
}

// Skeleton placeholder that matches the post-load layout so the page does
// not jump when billing status + Paddle init resolve. Shape: optional
// heading, cadence toggle row, two cards in the same grid as the real cards.
function BillingPageSkeleton({ hideHeading }: { hideHeading: boolean }) {
	const { t } = useT();
	return (
		<article className="space-y-6" aria-busy="true" aria-label={t("Loading billing")}>
			{!hideHeading && (
				<header className="space-y-2">
					<Skeleton className="h-6 w-32" />
					<Skeleton className="h-4 w-64" />
				</header>
			)}
			<section className="space-y-4">
				<Skeleton className="h-9 w-48" />
				<ul className="grid items-stretch gap-4 sm:grid-cols-2">
					{[0, 1].map((i) => (
						<li key={i} className="flex flex-col gap-4 rounded-lg border border-border bg-card p-6">
							<Skeleton className="h-6 w-24" />
							<Skeleton className="h-9 w-32" />
							<Skeleton className="h-3 w-40" />
							<ul className="space-y-2 pt-2">
								{[0, 1, 2, 3].map((j) => (
									<li key={j}>
										<Skeleton className="h-4 w-full" />
									</li>
								))}
							</ul>
							<Skeleton className="mt-2 h-10 w-full" />
						</li>
					))}
				</ul>
			</section>
		</article>
	);
}

export default function BillingPage({
	hideHeading = false,
	onActivated,
	freeOption,
	onCheckoutActiveChange,
	onCheckoutFrameActiveChange,
}: BillingPageProps) {
	// Onboarding mounts BillingPage with onActivated; settings does not. The
	// prop's presence is what flips Paddle from overlay → inline. Inline gives
	// the wizard step a continuous look (plan cards swap to Paddle's frame in
	// the same panel); overlay is the right shape for an on-demand settings
	// action where users expect a modal.
	const isInline = typeof onActivated === "function";

	const { data: billing, isLoading } = useBillingStatus();
	const { data: config } = useBillingConfig();
	const catalog = PLAN_CATALOG;
	const renewal = useRenewalNotice();
	const { data: me } = useMe();
	const hasSubscription = Boolean(billing?.subscription);
	const { data: detail } = useBillingSubscriptionDetail(hasSubscription);
	const { data: history } = useBillingHistory(hasSubscription);
	const qc = useQueryClient();
	// Per-checkout, NOT in the init effect: that effect rebuilds the Paddle
	// instance, which strands an open checkout (see the theme note there).
	const { t, renderedLocale } = useT();
	const { t: tLater } = useStableT();
	const checkoutLocale = paddleLocale(renderedLocale);
	const priceLocale = intlLocale(renderedLocale, "en-US");
	// Ref mirror: the Paddle init effect must not re-run (and strand an open
	// checkout) when the UI language changes, so its eventCallback reads t here.
	const tRef = useRef(t);
	tRef.current = t;
	const [paddle, setPaddle] = useState<Paddle>();
	// Ref mirror of `paddle` so the eventCallback (captured pre-instance) can
	// call Checkout.close() on push activation or cooldown without re-init.
	const paddleRef = useRef<Paddle | undefined>(undefined);
	// Which tier the currently-open checkout is for — set when the user starts
	// one, read by the CHECKOUT_LOADED handler (captured pre-render, so it
	// can't come from a render-time variable).
	const checkoutTierRef = useRef<"starter" | "pro" | null>(null);
	// The cadence the checkout opened with: the Paddle callback below is bound
	// once, so it cannot read the `cadence` state of a later render.
	const checkoutCadenceRef = useRef<BillingCadence>("annual");
	// The payment method selected mid-checkout, tracked so checkout_completed/
	// checkout_stalled can report it — Paddle's own COMPLETED/FAILED payloads
	// don't reliably carry method_details, but PAYMENT_SELECTED always does.
	const checkoutMethodRef = useRef<CheckoutMethod>("unknown");
	// True once CHECKOUT_COMPLETED (or the activation push) marks the open checkout paid, the only
	// thing that tells CHECKOUT_CLOSED apart from an abandon: our OWN code
	// calls Checkout.close() after a successful activation too (see
	// handleSubscriptionActivated below), and that close event mustn't read as
	// an abandonment just because it lands after this flag was reset.
	const checkoutCompletedRef = useRef(false);
	// Per attempt, for the exit report (reportCheckoutExit): a checkout frame
	// is up (and which one, by Paddle's `che_` id), a payment was started in
	// it, and its exit was already reported (checkout.closed and pagehide can
	// both fire; count it once).
	const checkoutOpenRef = useRef(false);
	const checkoutIdRef = useRef<string | null>(null);
	const paymentAttemptedRef = useRef(false);
	const checkoutExitReportedRef = useRef(false);
	// The options the current tier checkout opened with. A stale customer id
	// fails as checkout.error, so that handler reopens these once by email.
	const checkoutOptionsRef = useRef<CheckoutOpenOptions | null>(null);

	// A checkout ended without completing. In the frame (checkout.closed): a
	// payment already started means the buyer got stuck mid-payment (a
	// dismissed Apple Pay sheet, an unanswered 3DS challenge), which Paddle.js
	// has no event for, so that is reported as a stall too. On pagehide (most
	// real abandons close the tab, so checkout.closed never fires) only a
	// checkout with NO payment started is reported: once a payment is in
	// flight the page can unload for a redirect-based method or a dropped
	// checkout.completed, and the server (webhooks + the stalled scan) is the
	// authority on whether it finished.
	const reportCheckoutExit = useCallback((beacon: boolean) => {
		if (
			!checkoutOpenRef.current ||
			checkoutCompletedRef.current ||
			checkoutExitReportedRef.current ||
			(beacon && paymentAttemptedRef.current)
		) {
			return;
		}
		checkoutExitReportedRef.current = true;
		const method = checkoutMethodRef.current;
		if (paymentAttemptedRef.current) {
			track("checkout_stalled", { method, reason: "payment_unfinished" }, { beacon });
		}
		track("checkout_abandoned", { method }, { beacon });
	}, []);

	useEffect(() => {
		// `persisted` = entering the back/forward cache: the page may come back
		// and the buyer finish, so it is not a departure.
		const onPageHide = (event: PageTransitionEvent) => {
			if (!event.persisted) {
				reportCheckoutExit(true);
			}
		};
		window.addEventListener("pagehide", onPageHide);
		return () => window.removeEventListener("pagehide", onPageHide);
	}, [reportCheckoutExit]);

	// Annual by default: it buys RETENTION, not payment-fee savings. The 17%
	// discount costs more than the flat $0.50/transaction fee saves ($66.00 vs
	// $73.80 net per year at list). It wins on churn — a monthly cohort at 5%/mo
	// averages ~9.3 paid months in year one ($57.20 net). Do not "improve" this
	// by discounting further to save fees; that rationale is arithmetically
	// false. See engram-workspace docs/context/pricing-tiers-v2-decisions.md.
	const [cadence, setCadence] = useState<BillingCadence>("annual");
	// Mobile tier accordion: which row is expanded. Exactly one is always open
	// (re-clicking the open tier keeps it open); Pro is the default.
	const [openTier, setOpenTier] = useState<"pro" | "starter" | "free">("pro");

	// View states for the plan-picker section.
	//   idle      → plan cards visible
	//   checkout  → inline mode: Paddle frame mounted; overlay mode: modal open
	//   slow      → cooldown elapsed without a push event; show recovery banner
	const [checkingOut, setCheckingOut] = useState(false);
	// The open tier checkout and Paddle's latest totals for it, for the inline
	// order summary (CheckoutSummary).
	const [summaryTier, setSummaryTier] = useState<PlanTier | null>(null);
	const [summaryTotals, setSummaryTotals] = useState<CheckoutTotals | null>(null);
	const [completedAt, setCompletedAt] = useState<number | null>(null);
	const [slow, setSlow] = useState(false);
	// checkout.closed after PAYMENT_INITIATED with no COMPLETED: show the
	// "not subscribed, try again" banner.
	const [unfinished, setUnfinished] = useState(false);
	// Between that close and the banner: checking whether the payment landed
	// after all (see CONFIRM_WINDOW_MS). Ref-mirrored for the push handler.
	const [confirming, setConfirming] = useState(false);
	const confirmingRef = useRef(false);
	confirmingRef.current = confirming;
	// Set by the activation push, so the checkout.closed that our own
	// Checkout.close() triggers there is not read as an unfinished payment.
	const activatedRef = useRef(false);
	// Onboarding-only bridge: held from activation until the redirect fires, so we
	// show a single steady "finishing up" view instead of flashing the empty plan
	// picker while queries invalidate + status refetches.
	const [finalizing, setFinalizing] = useState(false);
	const [transactionId, setTransactionId] = useState<string | null>(null);
	// Inline panel state for the in-app cancel + plan-change flows (replaces
	// the previous openPortal('cancel') / portal-redirect path).
	const [panel, setPanel] = useState<"cancel" | "change" | null>(null);
	// Shared latch for any click that does an api.get → Paddle round-trip
	// before navigating away or opening the overlay. The portal-redirect and
	// payment-update flows both incur the same backend round-trip, so the
	// user needs immediate feedback that the click registered.
	const [portalLoading, setPortalLoading] = useState(false);

	// Latch — onActivated must fire at most once even if the broadcast lands
	// multiple times (subscription.created followed by subscription.activated
	// on a trial→active flip).
	const onActivatedFiredRef = useRef(false);
	const onActivatedRef = useRef(onActivated);
	onActivatedRef.current = onActivated;

	// Cooldown timer — starts on CHECKOUT_COMPLETED. If the activation push
	// doesn't land within COOLDOWN_MS, swap from Paddle's own success screen
	// to our recovery banner. The push listener stays connected.
	useEffect(() => {
		if (completedAt === null) {
			return;
		}
		const timer = setTimeout(() => {
			paddleRef.current?.Checkout.close();
			setSlow(true);
			setCheckingOut(false);
		}, COOLDOWN_MS);
		return () => clearTimeout(timer);
	}, [completedAt]);

	// Push handler — Paddle webhook flipped the subscription server-side and
	// the user channel just told us. Close Paddle, refresh local query state,
	// and (in onboarding mode) fetch the fresh onboarding/status to decide
	// where to route the user next.
	const handleSubscriptionActivated = useCallback(
		async (payload: Pick<SubscriptionActivatedPayload, "status">) => {
			const paying = isPayingStatus(payload.status);
			// The push fires on every subscription mutation, including an older
			// subscription going canceled or past_due. While a checkout is open,
			// closing Paddle on one of those kills a live wallet sheet and hides
			// the unfinished-payment banner, so only refresh state. Same while
			// checking a closed payment: it must not end the check as "activated".
			if ((checkoutOpenRef.current || confirmingRef.current) && !paying) {
				await invalidateBillingState(qc);
				return;
			}
			// Onboarding: hold a steady "finishing up" view across the async work below
			// so we never flash the empty plan picker before the redirect. Gate on the
			// fire latch too: a duplicate/late activation broadcast after the first
			// fire must NOT re-raise `finalizing` (the reset/navigate path below is
			// skipped once fired, which would otherwise strand the spinner forever).
			if (onActivatedRef.current && !onActivatedFiredRef.current) {
				setFinalizing(true);
			}
			// The push can beat Paddle.js's checkout.completed. It carries no
			// transaction id, and it also fires for an older subscription's update or
			// cancel. A checkout only opens for a user with no paying plan, so a
			// paying status while one is open is the subscription it created: report
			// the completion from here (Paddle's late event is then skipped) and mark
			// it before closing, so the checkout.closed our close fires is not
			// reported as a stall/abandon. A non-paying push returned above.
			if (checkoutOpenRef.current && !checkoutCompletedRef.current) {
				checkoutCompletedRef.current = true;
				track("checkout_completed", { method: checkoutMethodRef.current });
			}
			activatedRef.current = true;
			setConfirming(false);
			setUnfinished(false);
			paddleRef.current?.Checkout.close();
			setCheckingOut(false);
			setCompletedAt(null);
			setSlow(false);
			await invalidateBillingState(qc);
			await qc.invalidateQueries({ queryKey: ["onboarding", "status"] });

			if (onActivatedRef.current && !onActivatedFiredRef.current) {
				try {
					const status = await qc.fetchQuery<OnboardingStatus>({
						queryKey: ["onboarding", "status"],
						queryFn: () => api.get<OnboardingStatus>("/onboarding/status"),
						staleTime: 0,
					});
					if (!onActivatedFiredRef.current) {
						onActivatedFiredRef.current = true;
						onActivatedRef.current(status);
					}
				} catch (err) {
					console.error("failed to refetch onboarding/status after activation", err);
					setFinalizing(false);
				}
			}
		},
		[qc],
	);

	useSubscriptionActivatedEvents({
		userId: me?.id ?? null,
		enabled: true,
		onActivated: handleSubscriptionActivated,
	});

	// Checking a closed mid-payment checkout: refetch billing state until the
	// window ends, then say the payment did not finish.
	useEffect(() => {
		if (!confirming) {
			return;
		}
		const poll = setInterval(() => {
			invalidateBillingState(qc);
		}, CONFIRM_POLL_MS);
		const giveUp = setTimeout(() => {
			setConfirming(false);
			setUnfinished(true);
		}, CONFIRM_WINDOW_MS);
		return () => {
			clearInterval(poll);
			clearTimeout(giveUp);
		};
	}, [confirming, qc]);

	// Billing state showing a paying subscription while checking (or after the
	// banner) is the payment landing without a push: take the activated path.
	const billingSubStatus = billing?.subscription?.status;
	useEffect(() => {
		if ((confirming || unfinished) && isPayingStatus(billingSubStatus)) {
			handleSubscriptionActivated({ status: billingSubStatus });
		}
	}, [confirming, unfinished, billingSubStatus, handleSubscriptionActivated]);

	// Mount-time cache check: if the user lands on billing with a cached
	// onboarding status already past 'billing' AND has a paid subscription,
	// fire onActivated synchronously instead of waiting on a push event
	// (paid in another tab, browser-back, refresh). Only meaningful in
	// onboarding mode, which only an account stuck at the plan step (terms
	// accepted before every signup started on Free) still reaches. Skipped
	// for Free users, who are not bounced forward.
	// biome-ignore lint/correctness/useExhaustiveDependencies: mount-only synchronous cache check; qc identity is stable and onActivated is read via ref, and billing?.active is intentionally sampled on first paint only (the page renders Loading first anyway).
	useEffect(() => {
		if (!onActivatedRef.current) {
			return;
		}
		if (!billing?.active) {
			return;
		}
		const cached = qc.getQueryData<OnboardingStatus>(["onboarding", "status"]);
		if (cached && cached.next_step !== "billing" && !onActivatedFiredRef.current) {
			onActivatedFiredRef.current = true;
			onActivatedRef.current(cached);
		}
	}, []);

	useEffect(() => {
		if (!config) {
			return;
		}
		let cancelled = false;
		initPaddle(config, isInline, (event) => {
			if (cancelled) {
				return;
			}
			switch (event.name) {
				case CheckoutEventNames.CHECKOUT_LOADED: {
					// A NEW checkout (by its `che_` id) gets a fresh exit report; this
					// also covers the payment-method-update frame, which skips
					// handleStartCheckout. Paddle documents one loaded per checkout, but
					// a repeat for the same id must not wipe an attempt in flight.
					checkoutOpenRef.current = true;
					{
						const data: unknown = event.data;
						const id =
							typeof data === "object" &&
							data !== null &&
							"id" in data &&
							typeof data.id === "string"
								? data.id
								: null;
						if (id === null || id !== checkoutIdRef.current) {
							checkoutIdRef.current = id;
							paymentAttemptedRef.current = false;
							checkoutExitReportedRef.current = false;
						}
					}
					// Only for a tier checkout (handleStartCheckout set the ref) — the
					// payment-method-update flow (handleUpdatePayment) also opens a
					// Paddle frame via a bare transactionId, and that isn't the
					// signup/upgrade funnel this event exists to measure.
					const tier = checkoutTierRef.current;
					if (tier) {
						setSummaryTotals(checkoutTotals(event.data));
						track("checkout_opened", {
							method: "unknown",
							tier,
							cadence: checkoutCadenceRef.current,
							source: upgradeSource(),
						});
					}
					break;
				}
				case CheckoutEventNames.CHECKOUT_UPDATED: {
					// Address or discount changed: tax and totals move with it.
					const totals = checkoutTotals(event.data);
					if (totals) {
						setSummaryTotals(totals);
					}
					break;
				}
				case CheckoutEventNames.CHECKOUT_PAYMENT_SELECTED: {
					checkoutMethodRef.current = toCheckoutMethod(paymentMethodFrom(event.data));
					break;
				}
				case CheckoutEventNames.CHECKOUT_PAYMENT_INITIATED: {
					paymentAttemptedRef.current = true;
					// Do NOT arm the activation cooldown here. Paddle fires this when
					// the buyer taps Apple Pay or Google Pay, before the wallet sheet
					// opens, so a cooldown armed here closed the checkout under a
					// live wallet sheet and claimed "Payment received". Only
					// CHECKOUT_COMPLETED arms it; a dropped COMPLETED is covered by
					// the subscription_activated push over the user channel.
					const data: unknown = event.data;
					const txn =
						typeof data === "object" &&
						data !== null &&
						"transaction_id" in data &&
						typeof data.transaction_id === "string"
							? data.transaction_id
							: null;
					setTransactionId(txn);
					invalidateBillingState(qc);
					break;
				}
				case CheckoutEventNames.CHECKOUT_COMPLETED: {
					// The activation push already reported (and closed) this checkout.
					if (checkoutCompletedRef.current) {
						break;
					}
					// Don't close Paddle — its built-in "Payment successful" screen
					// is the visible confirmation while we wait for the backend
					// webhook to fire the subscription_activated push. The cooldown
					// timer is the fallback if the push never arrives. This is the
					// only place it is armed (see PAYMENT_INITIATED).
					setCompletedAt((prev) => prev ?? Date.now());
					invalidateBillingState(qc);
					checkoutCompletedRef.current = true;
					// COMPLETED's own payload carries method_details too — prefer it,
					// fall back to whatever PAYMENT_SELECTED last recorded.
					const method = paymentMethodFrom(event.data);
					track("checkout_completed", {
						method: method ? toCheckoutMethod(method) : checkoutMethodRef.current,
					});
					break;
				}
				case CheckoutEventNames.CHECKOUT_PAYMENT_FAILED: {
					// Reported below as payment_declined; a close after this decline
					// must not report the same attempt again as payment_unfinished.
					paymentAttemptedRef.current = false;
					// A declined card is a normal, retryable state: Paddle keeps its
					// inline frame open and shows the reason ("card declined",
					// "insufficient funds", …) with a retry. Leave the frame mounted
					// (do NOT setCheckingOut(false)) so the user sees WHY and can try
					// another card, instead of being bounced back to the plan picker
					// with no explanation. Only clear the completion cooldown/recovery
					// state so a stale COMPLETED/INITIATED timer can't fire.
					setCompletedAt(null);
					setSlow(false);
					// This is the real "payment failed" signal Paddle.js exposes —
					// there is no separate "action_required" event to distinguish an
					// outright decline from a payment left awaiting the user (e.g. a
					// dismissed native Apple Pay sheet). That case has no event here
					// at all; see the task report.
					track("checkout_stalled", {
						method: checkoutMethodRef.current,
						reason: "payment_declined",
					});
					break;
				}
				case CheckoutEventNames.CHECKOUT_CLOSED: {
					// Read before reportCheckoutExit, which only reads these refs.
					if (
						checkoutTierRef.current &&
						paymentAttemptedRef.current &&
						!checkoutCompletedRef.current &&
						!activatedRef.current
					) {
						setCheckingOut(false);
						setConfirming(true);
						invalidateBillingState(qc);
					}
					reportCheckoutExit(false);
					checkoutOpenRef.current = false;
					break;
				}
				case CheckoutEventNames.CHECKOUT_PAYMENT_ERROR:
				case CheckoutEventNames.CHECKOUT_ERROR: {
					// A saved customer id can be stale (archived customer, or an id
					// from another env in a copied DB), and every retry with it fails
					// the same way. Reopen once by email; the next error is real.
					const opened = checkoutOptionsRef.current;
					if (
						event.name === CheckoutEventNames.CHECKOUT_ERROR &&
						opened?.customer &&
						"id" in opened.customer &&
						config.customer_email
					) {
						console.warn("Paddle checkout.error with a saved customer id, reopening by email", {
							customer_id: opened.customer.id,
						});
						const retry = { ...opened, customer: { email: config.customer_email } };
						checkoutOptionsRef.current = retry;
						paddleRef.current?.Checkout.open(retry);
						break;
					}
					// Genuine checkout-level error (not a routine decline) — the frame
					// may be in a broken state, so close it and surface a message.
					setCheckingOut(false);
					// Not an abandon: a later tab close must not report one.
					checkoutOpenRef.current = false;
					setCompletedAt(null);
					setSlow(false);
					// msg() marks the key for the scanner, which cannot see a call through tRef.
					notify.error(tRef.current(msg("Something went wrong with checkout. Please try again.")));
					break;
				}
				default:
					break;
			}
		}).then((instance) => {
			if (cancelled) {
				return;
			}
			if (instance) {
				paddleRef.current = instance;
				setPaddle(instance);
			}
		});
		return () => {
			cancelled = true;
			paddleRef.current = undefined;
			setPaddle(undefined);
		};
	}, [config, qc, isInline, reportCheckoutExit]);

	// Open checkout. In inline mode we set checkingOut first so the mount
	// div is in the DOM before Paddle tries to find it.
	const handleStartCheckout = useCallback(
		(tier: "starter" | "pro") => {
			setSummaryTier(tier);
			setSummaryTotals(null);
			// Dev stub: skip the (un-embeddable) Paddle frame, show the stand-in.
			if (DEV_FAKE_CHECKOUT) {
				setCheckingOut(true);
				return;
			}
			if (!(paddle && config)) {
				return;
			}
			// Reset per-attempt tracking state — each Sync click is a fresh attempt
			// (see the four dead Apple Pay attempts in two minutes this exists to
			// distinguish from one another).
			checkoutTierRef.current = tier;
			checkoutCadenceRef.current = cadence;
			checkoutMethodRef.current = "unknown";
			checkoutCompletedRef.current = false;
			checkoutOpenRef.current = true;
			checkoutIdRef.current = null;
			paymentAttemptedRef.current = false;
			checkoutExitReportedRef.current = false;
			activatedRef.current = false;
			setConfirming(false);
			setUnfinished(false);
			if (isInline) {
				setCheckingOut(true);
			}
			// Paddle finds the .paddle-checkout div by class — the div is rendered
			// synchronously by the same render cycle as the setCheckingOut update.
			// React 18 batches state into the same commit, so the DOM is ready by
			// the time Paddle queries it on the next microtask.
			queueMicrotask(() => {
				const options: CheckoutOpenOptions = {
					// Fall back to monthly when the annual id is absent. BillingConfig
					// types `annual: string`, but billing_controller returns nil when the
					// env var is unset, and annual is now the DEFAULT cadence — so an env
					// with monthly ids only would send priceId: undefined into Checkout on
					// the very first click, and checkoutReady would not catch it.
					items: [
						{
							priceId: config.price_ids[tier][cadence] ?? config.price_ids[tier].monthly,
							quantity: 1,
						},
					],
					// Paddle takes id OR email, not both. A known id keeps a returning
					// buyer on their existing Paddle customer.
					customer: config.customer_id
						? { id: config.customer_id }
						: { email: config.customer_email },
					customData: config.custom_data,
					settings: { ...checkoutSettings(isInline), locale: checkoutLocale },
				};
				checkoutOptionsRef.current = options;
				paddle.Checkout.open(options);
			});
		},
		[paddle, config, cadence, isInline, checkoutLocale],
	);

	// Try again after an unfinished payment: re-check billing state first, so a
	// payment that landed late never opens a second checkout (and a second
	// subscription). If the check itself fails, do not open blind.
	const handleRetryCheckout = useCallback(async () => {
		const tier = checkoutTierRef.current;
		if (!tier) {
			return;
		}
		await qc.refetchQueries({ queryKey: ["billing", "status"] });
		const state = qc.getQueryState<BillingStatus>(["billing", "status"]);
		if (state?.status === "error") {
			notify.error(tLater(msg("Something went wrong with checkout. Please try again.")));
			return;
		}
		const status = state?.data?.subscription?.status;
		if (isPayingStatus(status)) {
			await handleSubscriptionActivated({ status });
			return;
		}
		// Our webhook can still be in Paddle's retry backoff, longer than
		// CONFIRM_WINDOW_MS. Paddle's own transaction status is the truth: paid
		// means show "payment received", never a second checkout.
		if (transactionId) {
			const paddleStatus = await checkoutTransactionStatus(transactionId);
			if (paddleStatus === "error") {
				notify.error(tLater(msg("Something went wrong with checkout. Please try again.")));
				return;
			}
			if (paddleStatus && PAID_TRANSACTION_STATUSES.has(paddleStatus)) {
				setUnfinished(false);
				setSlow(true);
				return;
			}
		}
		handleStartCheckout(tier);
	}, [qc, tLater, transactionId, handleSubscriptionActivated, handleStartCheckout]);

	// Dev stub success: satisfy the backend onboarding gate via the free-tier
	// path (the only billing decision we can make without Paddle) so the wizard
	// advances to the next step. Dev-only; never invoked in production.
	const handleDevCheckoutSuccess = useCallback(async () => {
		setFinalizing(true);
		try {
			const status = await api.post<OnboardingStatus>("/onboarding/accept_free_tier");
			qc.setQueryData(["onboarding", "status"], status);
			setCheckingOut(false);
			// Honor the at-most-once latch like the real activation path, so a
			// trailing push/mount-fire can't double-invoke onActivated.
			if (!onActivatedFiredRef.current) {
				onActivatedFiredRef.current = true;
				onActivatedRef.current?.(status);
			}
		} catch {
			setFinalizing(false);
			notify.error(tLater(msg("Could not simulate checkout. Please try again.")));
		}
	}, [qc, tLater]);

	// Tell the onboarding wrapper when the inline checkout view is showing (paddle
	// frame or the slow-activation banner) so it can hide its own header + free
	// link during payment. Ref-mirrored so the effect only depends on the boolean.
	const checkoutActive = isInline && (checkingOut || slow || finalizing);
	const onCheckoutActiveChangeRef = useRef(onCheckoutActiveChange);
	onCheckoutActiveChangeRef.current = onCheckoutActiveChange;
	useEffect(() => {
		onCheckoutActiveChangeRef.current?.(checkoutActive);
	}, [checkoutActive]);

	// Narrower than checkoutActive: true only for the branch that actually
	// renders the Paddle frame (or its dev stand-in) — matches the ternary
	// condition below exactly. slow/finalizing render our own components and
	// must not be included, or the wrapper's forced-light card (see
	// onboard-billing-page.tsx) makes their theme-aware text illegible.
	const showingPaddleFrame = isInline && checkingOut && !slow && !finalizing;
	const onCheckoutFrameActiveChangeRef = useRef(onCheckoutFrameActiveChange);
	onCheckoutFrameActiveChangeRef.current = onCheckoutFrameActiveChange;
	useEffect(() => {
		onCheckoutFrameActiveChangeRef.current?.(showingPaddleFrame);
	}, [showingPaddleFrame]);

	if (isLoading || !billing) {
		return <BillingPageSkeleton hideHeading={hideHeading} />;
	}

	// A paused subscription is still live at Paddle: a fresh checkout would add a
	// second one beside it, so its way back is the resume card, not the picker.
	const needsSubscription = !billing.active && billing.subscription?.status !== "paused";
	// Keep the panel mounted across the activation flip: the push that raises the
	// `finalizing` bridge also flips billing.active → needsSubscription false.
	const showPlanSection = needsSubscription || finalizing;
	const checkoutReady = Boolean(paddle && config);

	async function openPortal(action?: string) {
		setPortalLoading(true);
		try {
			const path = action ? `/billing/portal?action=${action}` : "/billing/portal";
			const { url } = await api.get<{ url: string }>(path);
			window.location.href = url;
		} catch {
			notify.error(t("Could not open the billing portal. Please try again."));
			setPortalLoading(false);
		}
	}

	async function handleUpdatePayment() {
		// Paddle's update-payment transaction covers active and past_due only; a
		// paused subscription changes its card in the customer portal.
		if (!paddle || billing?.subscription?.status === "paused") {
			openPortal("update_payment");
			return;
		}

		setPortalLoading(true);
		try {
			const { transaction_id } = await api.get<{ transaction_id: string }>(
				"/billing/payment-update-transaction",
			);
			paddle.Checkout.open({
				transactionId: transaction_id,
				settings: { ...checkoutSettings(isInline), locale: checkoutLocale },
			});
		} catch {
			notify.error(t("Could not start the payment update. Please try again."));
		} finally {
			setPortalLoading(false);
		}
	}

	return (
		<article className="space-y-6">
			{!hideHeading && (
				<header>
					<h1 className="font-semibold text-foreground text-xl">{t("Billing")}</h1>
					<p className="mt-1 text-muted-foreground text-sm">
						{t("Manage your plan and payment method.")}
					</p>
				</header>
			)}

			{!hideHeading && (
				<CurrentPlanCard billing={billing} details={<EmbedBucketRow />}>
					{billing.subscription && panel !== "change" && (
						<div className="flex flex-wrap justify-end gap-3">
							<Button onClick={() => setPanel("change")}>{t("Change plan")}</Button>
							{/* Hide Cancel when (a) the subscription is already canceled,
                  OR (b) a scheduled cancel is in flight — Paddle keeps
                  status='active' until the effective date, so without the
                  scheduled_change check the button stays clickable and the
                  second click 5xx's ('subscription already scheduled to
                  cancel') with a vague 'Could not cancel' toast. */}
							{billing.subscription.status !== "canceled" &&
								detail?.scheduled_change?.action !== "cancel" && (
									<Button variant="destructive" onClick={() => setPanel("cancel")}>
										{t("Cancel subscription")}
									</Button>
								)}
						</div>
					)}
					{billing.subscription && panel === "change" && (
						<PlanChangePanel
							billing={billing}
							onClose={() => setPanel(null)}
							onSwitchToCancel={() => setPanel("cancel")}
						/>
					)}
					{billing.subscription && panel === "cancel" && (
						<CancelPanel
							detail={
								detail ?? {
									next_billed_at: billing.subscription.current_period_end,
									amount: null,
									currency: null,
									billing_cycle: null,
									scheduled_change: null,
								}
							}
							tier={billing.tier}
							onClose={() => setPanel(null)}
						/>
					)}
				</CurrentPlanCard>
			)}

			{billing.subscription?.status === "paused" && (
				<PausedSubscriptionCard onUpdatePayment={handleUpdatePayment} />
			)}

			{!hideHeading && <UsagePanel />}

			{/* showPlanSection = needsSubscription || finalizing — keeps the bridge
			    mounted across the activation flip so it doesn't flash blank before
			    the wizard navigates to the next step. */}
			{showPlanSection ? (
				<section className="space-y-4">
					{finalizing ? (
						<section
							aria-live="polite"
							className="flex flex-col items-center justify-center gap-3 py-16 text-center"
						>
							<Loader2 className="size-6 animate-spin text-primary-ink" aria-hidden="true" />
							<p className="text-muted-foreground text-sm">{t("Setting up your account…")}</p>
						</section>
					) : slow ? (
						<SlowActivationBanner
							transactionId={transactionId}
							onRefresh={() => window.location.reload()}
						/>
					) : confirming ? (
						<CheckingPaymentNotice />
					) : unfinished ? (
						<UnfinishedPaymentBanner onRetry={handleRetryCheckout} />
					) : isInline && checkingOut ? (
						<>
							<button
								type="button"
								onClick={() => {
									paddleRef.current?.Checkout.close();
									setCheckingOut(false);
									setCompletedAt(null);
								}}
								// Fixed light-gray, not theme tokens: this button sits on the
								// checkout card, which is forced light (see
								// onboard-billing-page.tsx) regardless of app theme.
								className="text-gray-700 text-sm underline-offset-4 hover:text-gray-900 hover:underline"
							>
								{t("← Choose a different plan")}
							</button>
							{summaryTier ? (
								<CheckoutSummary tier={summaryTier} cadence={cadence} totals={summaryTotals} />
							) : null}
							{DEV_FAKE_CHECKOUT ? (
								// Fixed light colors throughout, not theme tokens: this stub
								// only ever renders inside the forced-light checkout card (see
								// onboard-billing-page.tsx), so text-foreground/text-muted-foreground
								// would resolve to their dark-mode (light-on-light) values here.
								<div className="rounded-lg border border-primary/50 border-dashed bg-gray-50 p-6 text-center">
									<p className="font-medium text-gray-900 text-sm">
										{t("Test checkout (dev only)")}
									</p>
									<p className="mx-auto mt-1 max-w-sm text-gray-500 text-xs">
										{t(
											"Paddle's checkout can't embed on localhost, so this stand-in lets you walk the flow. Not shown in production.",
										)}
									</p>
									<div className="mt-4 flex flex-col gap-2 sm:flex-row sm:justify-center">
										<button
											type="button"
											onClick={handleDevCheckoutSuccess}
											className="rounded-lg bg-gray-900 px-4 py-2 font-medium text-sm text-white hover:bg-gray-700"
										>
											{t("Simulate successful payment")}
										</button>
										<button
											type="button"
											onClick={() => {
												setCheckingOut(false);
												notify.error(t("Payment did not go through. Please try again."));
											}}
											className="rounded-lg border border-gray-300 px-4 py-2 font-medium text-gray-900 text-sm hover:bg-gray-100"
										>
											{t("Simulate failure")}
										</button>
									</div>
								</div>
							) : (
								<div className={INLINE_FRAME_TARGET} />
							)}
						</>
					) : (
						<>
							{!hideHeading && (
								<>
									<h2 className="font-semibold text-foreground text-lg">{t("Choose a Plan")}</h2>
									<p className="text-muted-foreground text-sm">
										{t("Both plans come with a 14-day money-back guarantee.")}
									</p>
								</>
							)}
							<CadenceToggle cadence={cadence} onChange={setCadence} />
							{/* Desktop: side-by-side full cards. */}
							<ul className="hidden items-stretch gap-4 sm:grid sm:grid-cols-2">
								<PlanCard
									name={catalog.starter.name}
									cadence={cadence}
									monthlyPrice={catalog.starter.monthlyPrice}
									annualPrice={catalog.starter.annualPrice}
									features={catalog.starter.features}
									tier="starter"
									onAction={handleStartCheckout}
									disabled={!checkoutReady}
								/>
								<PlanCard
									name={catalog.pro.name}
									cadence={cadence}
									monthlyPrice={catalog.pro.monthlyPrice}
									annualPrice={catalog.pro.annualPrice}
									features={catalog.pro.features}
									tier="pro"
									onAction={handleStartCheckout}
									disabled={!checkoutReady}
									recommended
								/>
							</ul>
							{/* Mobile: all tiers as a single one-open-at-a-time accordion.
                  Pro is open by default + visually emphasized; opening any tier
                  collapses the others. */}
							<ul className="flex flex-col gap-2 sm:hidden">
								<PlanAccordionRow
									name={catalog.pro.name}
									price={formatPlanPrice(catalog.pro, cadence, t, priceLocale)}
									summary={t("Unlimited vaults · 50 GB · cross-vault search + API")}
									features={catalog.pro.features}
									ctaLabel={t("Choose Pro")}
									renewalNote={renewal(catalog.pro, cadence)}
									ctaNote={t("14-day money-back guarantee · cancel anytime")}
									onClick={() => handleStartCheckout("pro")}
									disabled={!checkoutReady}
									recommended
									open={openTier === "pro"}
									onOpen={() => setOpenTier("pro")}
								/>
								<PlanAccordionRow
									name={catalog.starter.name}
									price={formatPlanPrice(catalog.starter, cadence, t, priceLocale)}
									summary={t("10 vaults · 10 GB · unlimited AI")}
									features={catalog.starter.features}
									ctaLabel={t("Choose Starter")}
									renewalNote={renewal(catalog.starter, cadence)}
									ctaNote={t("14-day money-back guarantee · cancel anytime")}
									onClick={() => handleStartCheckout("starter")}
									disabled={!checkoutReady}
									open={openTier === "starter"}
									onOpen={() => setOpenTier("starter")}
								/>
								{freeOption ? (
									<PlanAccordionRow
										name={FREE_TIER.name}
										price={FREE_TIER.price}
										summary={t(FREE_TIER.summary)}
										features={[...FREE_TIER.features]}
										ctaLabel={t("Choose Free")}
										onClick={freeOption.onContinue}
										disabled={freeOption.loading}
										quietCta
										open={openTier === "free"}
										onOpen={() => setOpenTier("free")}
									/>
								) : null}
							</ul>
						</>
					)}
				</section>
			) : null}

			{!hideHeading && billing.subscription && (
				<>
					<PendingChangeBanner scheduledChange={detail?.scheduled_change ?? null} />
					<PaymentMethodCard
						paymentMethod={history?.payment_method ?? null}
						onUpdate={handleUpdatePayment}
						updating={portalLoading}
					/>
					<BillingHistoryTable
						transactions={history?.transactions ?? []}
						onDownload={(id) => downloadInvoice(id, t)}
					/>
					{/* Escape hatch: if the inline panels above fail (Paddle UI bug,
              network blip, an action we don't yet support inline) the user
              can still self-serve through Paddle's hosted portal. Sits
              outside the cards so it reads as a fallback option, not as
              one of the primary plan actions. */}
					<div className="flex flex-col items-center gap-1.5 pt-2">
						<Button
							type="button"
							variant="outline"
							onClick={() => openPortal()}
							disabled={portalLoading}
						>
							{Boolean(portalLoading) && (
								<Loader2 data-icon="inline-start" aria-hidden className="animate-spin" />
							)}
							{portalLoading ? t("Opening Paddle…") : t("Open Paddle billing portal")}
						</Button>
						<p className="text-muted-foreground text-xs">
							{t(
								"Paddle is our payment processor. Use this if the controls above don't cover what you need.",
							)}
						</p>
					</div>
				</>
			)}
		</article>
	);
}
