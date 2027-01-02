import { useQueryClient } from "@tanstack/react-query";
import { useCallback, useState } from "react";
import { Navigate, useNavigate } from "react-router";
import { Button } from "@/components/ui/button";
import { ScrollArea } from "@/components/ui/scroll-area";
import { useStableT, useT } from "@/i18n/locale-provider";
import { msg } from "@/i18n/msg";
import { notify } from "@/lib/notify";
import { cn } from "@/lib/utils";
import { api } from "../api/client";
import {
	type OnboardingStatus,
	useBillingConfig,
	useBillingStatus,
	useOnboardingStatus,
} from "../api/queries";
import BillingPage from "../billing/billing-page";
import { FREE_TIER, plansOnSale } from "../billing/plan-cards";
import LoadingScreen from "../layout/loading-screen";
import { onboardingNext } from "./onboarding-next";

export default function OnboardBillingPage() {
	const { t } = useT();
	// Stable: handleContinueFree is a dependency of effects that must not re-run on a language change.
	const { t: tLater } = useStableT();
	const navigate = useNavigate();
	const qc = useQueryClient();
	const { data: onboarding } = useOnboardingStatus();
	const { data: billing, isLoading: billingLoading } = useBillingStatus();
	const threePlans = plansOnSale(useBillingConfig().data).length > 2;
	const [freeLoading, setFreeLoading] = useState(false);
	// True while the inline Paddle checkout view is open — hides our own header +
	// free link so they don't sit stuck above/below the payment form.
	const [checkoutActive, setCheckoutActive] = useState(false);
	// Narrower: true only while the Paddle frame itself is showing. Drives the
	// card's forced-light background — the slow/finalizing states covered by
	// checkoutActive render our own theme-aware components and must stay
	// theme-following, not forced light.
	const [showingPaddleFrame, setShowingPaddleFrame] = useState(false);

	const onActivated = useCallback(
		(status: OnboardingStatus) => {
			navigate(onboardingNext(status), { replace: true });
		},
		[navigate],
	);

	const handleContinueFree = useCallback(async () => {
		setFreeLoading(true);
		try {
			const status = await api.post<OnboardingStatus>("/onboarding/accept_free_tier");
			qc.setQueryData(["onboarding", "status"], status);
			const next = onboardingNext(status);
			navigate(next, { replace: true });
		} catch {
			notify.error(tLater(msg("Could not continue. Please try again.")));
		} finally {
			setFreeLoading(false);
		}
	}, [navigate, qc, tLater]);

	// Cached/fetched status already past billing (e.g. user advanced in another
	// tab, or returned to /onboard/billing after subscribing) — bounce forward
	// to their actual next step instead of re-showing the plan picker. Keys off
	// `next_step`. Only an account past the terms with no plan is still served
	// this step; every new signup starts on Free inside its first Terms accept
	// (`Engram.Onboarding.accept_terms/6`).
	// Only a live subscription bounces — the same `active` signal BillingPage
	// uses to choose plan picker vs plan panel. Free users are exempt: the tools
	// step and the checklist link them here to upgrade, and bouncing them made
	// that link a dead end. A lapsed subscriber arrives as tier `free` with the
	// old plan only in `subscription`, so they reach the picker too. Never
	// bounce mid-checkout: billing flips active before onActivated runs, and
	// unmounting there drops the "Setting up your account" bridge.
	// (Self-host never reaches here: billing isn't in `steps`.)
	if (onboarding && onboarding.next_step !== "billing" && !checkoutActive) {
		// Cold cache: hold a loader so a paid user never gets a clickable picker.
		if (billingLoading) {
			return <LoadingScreen />;
		}
		// No billing answer (fetch failed): BillingPage has no error branch and
		// would sit on its skeleton, so fall back to the onboarding status alone.
		if (!billing || billing.active) {
			return <Navigate to={onboardingNext(onboarding)} replace />;
		}
	}

	return (
		<ScrollArea
			// Scrolls inside itself, never the page: see AuthPanel.
			className={cn(
				"m-auto flex max-h-full min-h-0 w-full max-w-2xl flex-col",
				threePlans && "lg:max-w-4xl",
			)}
			viewportClassName="h-auto min-h-0 flex-1 px-4 pt-5 pb-8 sm:pt-8"
		>
			<div
				className={cn(
					"rounded-2xl border p-4 sm:p-8",
					// Paddle's checkout theme is pinned to light (see billing-page.tsx)
					// — force this card light too while the Paddle frame is showing, so
					// it doesn't sit on a dark surface behind it. Scoped to
					// showingPaddleFrame, not the broader checkoutActive, since
					// slow/finalizing render our own theme-aware components.
					showingPaddleFrame ? "border-gray-200 bg-white" : "border-border bg-background",
				)}
			>
				{/* Header is hidden once a plan is chosen (checkout view open) so it
            doesn't sit stuck above the Paddle payment form. */}
				{!checkoutActive && (
					<header className="mb-4 text-center sm:mb-8">
						<h1 className="font-extrabold text-2xl text-foreground tracking-tight sm:text-4xl">
							{t("Choose your plan")}
						</h1>
						<p className="mx-auto mt-1.5 max-w-md text-balance text-muted-foreground text-sm sm:mt-3 sm:text-base">
							{t("Paid plans come with a 14-day money-back guarantee.")}
						</p>
					</header>
				)}
				{/* Mobile: Free joins the secondary-tier accordion inside BillingPage
            (one shared open-at-a-time state) via freeOption. Desktop keeps the
            understated bottom link below. */}
				<BillingPage
					hideHeading
					onActivated={onActivated}
					freeOption={{ onContinue: handleContinueFree, loading: freeLoading }}
					onCheckoutActiveChange={setCheckoutActive}
					onCheckoutFrameActiveChange={setShowingPaddleFrame}
				/>
				{/* Desktop: understated bottom link — also hidden during checkout so it
            doesn't sit stuck below the payment form. */}
				{!checkoutActive && (
					<section className="mt-12 hidden border-border border-t pt-8 text-center sm:block">
						<Button
							type="button"
							variant="ghost"
							onClick={handleContinueFree}
							disabled={freeLoading}
						>
							{t("Continue with Free →")}
						</Button>
						<p className="mt-2 text-muted-foreground text-xs">
							{t("{summary} · upgrade anytime", { summary: t(FREE_TIER.summary) })}
						</p>
					</section>
				)}
			</div>
		</ScrollArea>
	);
}
