import { Loader2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { useT } from "@/i18n/locale-provider";
import type { Locale } from "@/i18n/locales";
import { Trans } from "@/i18n/trans";
import type { Translate } from "@/i18n/translate";
import { intlLocale } from "@/lib/intl-locale";
import { isMember } from "@/lib/is-member";
import { notify } from "@/lib/notify";
import { cn } from "@/lib/utils";
import {
	type BillingCadence,
	type BillingStatus,
	type SubscriptionDetail,
	useBillingConfig,
	useBillingSubscriptionDetail,
	useConfirmPlanChange,
	usePlanChangePreview,
} from "../api/queries";
import { CadenceToggle, PLAN_CATALOG, PlanCard, plansOnSale } from "./plan-cards";
import { PLAN_TIERS, type PlanTier } from "./tiers";

interface PlanChangePanelProps {
	billing: BillingStatus;
	onClose: () => void;
	// Trial users can't change plan shape via Paddle (see TrialNotice). The
	// panel offers a "Cancel free trial" path instead — parent owns the
	// panel-swap so we don't reach into siblings.
	onSwitchToCancel: () => void;
}

function formatCents(cents: number | null | undefined): string {
	if (cents === null || cents === undefined) {
		return "—";
	}
	// Paddle returns totals as raw cents (USD only for now). Zero-decimal
	// currencies (JPY/KRW/CLP) would need a separate code path — defer until
	// the proration UI supports non-USD.
	const sign = cents < 0 ? "-" : "";
	const abs = Math.abs(cents);
	return `${sign}$${(abs / 100).toFixed(2)}`;
}

function deriveCurrentTier(billing: BillingStatus): PlanTier | null {
	const tier = billing.subscription?.tier;
	return isMember(PLAN_TIERS, tier) ? tier : null;
}

// Cadence comes from /billing/subscription's billing_cycle.interval; if the
// detail hasn't loaded (or never resolves for sideloaded dev subs), default
// to monthly so the panel still renders. The toggle is the user's lever to
// override regardless.
function deriveCurrentCadence(detail: SubscriptionDetail | undefined): BillingCadence {
	return detail?.billing_cycle?.interval === "year" ? "annual" : "monthly";
}

function PlanChangePicker({ billing, onClose }: { billing: BillingStatus; onClose: () => void }) {
	const { t, renderedLocale } = useT();

	const { data: config } = useBillingConfig();
	const catalog = PLAN_CATALOG;
	const plans = plansOnSale(config);
	const { data: detail } = useBillingSubscriptionDetail(Boolean(billing.subscription));
	const currentTier = deriveCurrentTier(billing);
	const currentCadence = deriveCurrentCadence(detail);
	// Open the toggle on the user's existing cadence so the first card grid
	// they see reflects 'what would change' rather than always-Monthly.
	const [cadence, setCadence] = useState<BillingCadence>(currentCadence);
	const [selectedTier, setSelectedTier] = useState<PlanTier | null>(null);
	// useState only captures currentCadence at mount. If the panel opens
	// before /billing/subscription resolves (common: detail is fetched lazily
	// when billing.subscription is truthy), currentCadence flips from the
	// monthly default to the real value AFTER mount — and our cadence state
	// would silently keep the stale default, mislabeling a Pro Annual user's
	// panel as Pro Monthly. Sync once when detail resolves, BUT only if the
	// user hasn't already touched the toggle themselves (don't clobber a
	// deliberate cadence pick mid-interaction).
	const userToggledRef = useRef(false);
	useEffect(() => {
		if (!userToggledRef.current) {
			setCadence(currentCadence);
		}
	}, [currentCadence]);

	const targetPriceId =
		selectedTier && config ? (config.price_ids[selectedTier]?.[cadence] ?? null) : null;

	const preview = usePlanChangePreview(targetPriceId);
	const confirm = useConfirmPlanChange();

	if (!config) {
		return (
			<section aria-label={t("Change plan")} className="py-2">
				<p className="text-muted-foreground text-sm">{t("Loading plan options…")}</p>
			</section>
		);
	}

	async function onConfirm() {
		if (!targetPriceId) {
			return;
		}
		try {
			await confirm.mutateAsync(targetPriceId);
			notify.success(t("Plan change confirmed."));
			onClose();
		} catch {
			notify.error(t("Could not change plan. Please try again."));
		}
	}

	return (
		<section aria-label={t("Change plan")} className="space-y-5 pt-2">
			<header>
				<h2 className="font-semibold text-base text-foreground">{t("Change your plan")}</h2>
				<p className="mt-2 text-muted-foreground text-sm">
					{t(
						"Proration applies immediately. The selected card shows what'll be charged or credited before you confirm.",
					)}
				</p>
			</header>

			<CadenceToggle
				cadence={cadence}
				onChange={(next) => {
					userToggledRef.current = true;
					setCadence(next);
					setSelectedTier(null);
				}}
			/>

			<ul
				className={cn(
					"grid items-stretch gap-4",
					plans.length > 2 ? "lg:grid-cols-3" : "sm:grid-cols-2",
				)}
			>
				{plans.map((tier) => {
					const meta = catalog[tier];
					// 'Current' only matches when the toggle is on the user's
					// existing cadence — flipping to Annual surfaces Pro again as a
					// selectable upgrade target so monthly→annual is a real path.
					const isCurrent = tier === currentTier && cadence === currentCadence;
					const isSelected = tier === selectedTier;
					return (
						<PlanCard
							key={tier}
							name={meta.name}
							cadence={cadence}
							monthlyPrice={meta.monthlyPrice}
							annualPrice={meta.annualPrice}
							features={meta.features}
							tier={tier}
							onAction={(picked) => setSelectedTier(picked)}
							current={isCurrent}
							selected={isSelected}
							ctaLabel={isSelected ? t("Selected") : t("Select")}
							ctaSubLabel={
								isSelected && preview.isFetching
									? t("Loading proration…")
									: isSelected && preview.data
										? formatProration(preview.data, t, renderedLocale)
										: isSelected && preview.isError
											? t(
													"Could not load proration. You can still confirm — final charge applies on confirm.",
												)
											: undefined
							}
						/>
					);
				})}
			</ul>

			<div className="flex gap-2">
				<Button
					onClick={onConfirm}
					disabled={!(selectedTier && targetPriceId) || preview.isFetching || confirm.isPending}
				>
					{Boolean(confirm.isPending) && (
						<Loader2 data-icon="inline-start" aria-hidden className="animate-spin" />
					)}
					{confirm.isPending ? t("Applying…") : t("Confirm change")}
				</Button>
				<Button variant="outline" onClick={onClose} disabled={confirm.isPending}>
					{t("Cancel")}
				</Button>
			</div>
		</section>
	);
}

// Renders when the user is on a Paddle free trial. Paddle won't accept
// items-array mutations on a trialing subscription, so a picker would
// just produce 422s for every selection (verified on staging 2026-06-06:
// `subscription_trialing_items_update_invalid_options` for tier swaps,
// `subscription_new_items_not_valid` for cadence swaps). Surface the
// constraint honestly instead of pretending the picker works.
//
// Two states:
//   1. Trial active, no cancel scheduled — offer Cancel free trial.
//   2. Trial active, cancel already scheduled — point at the existing
//      PendingChangeBanner ("Keep my subscription") at the top of the
//      page; do NOT offer another Cancel button (a second cancel call
//      would 422 with `subscription_locked_renewal` or similar).
function TrialNotice({
	billing,
	onClose,
	onSwitchToCancel,
}: {
	billing: BillingStatus;
	onClose: () => void;
	onSwitchToCancel: () => void;
}) {
	const { t, renderedLocale } = useT();
	const localeTag = intlLocale(renderedLocale);
	const { data: detail } = useBillingSubscriptionDetail(Boolean(billing.subscription));
	const alreadyCanceled = detail?.scheduled_change?.action === "cancel";
	const cancelAt = detail?.scheduled_change?.effective_at
		? new Date(detail.scheduled_change.effective_at).toLocaleDateString(localeTag)
		: null;
	const renewsAt = billing.subscription?.current_period_end
		? new Date(billing.subscription.current_period_end).toLocaleDateString(localeTag)
		: null;

	if (alreadyCanceled) {
		return (
			<section aria-label={t("Change plan")} className="space-y-4 pt-2">
				<header>
					<h2 className="font-semibold text-base text-foreground">{t("Change your plan")}</h2>
					<p className="mt-2 text-muted-foreground text-sm">
						{cancelAt ? (
							<Trans
								text="Your free trial is already scheduled to cancel on {date}. You won't be charged. You can subscribe to the plan you want once your trial ends."
								slots={{ date: <strong>{cancelAt}</strong> }}
							/>
						) : (
							t(
								"Your free trial is already scheduled to cancel. You won't be charged. You can subscribe to the plan you want once your trial ends.",
							)
						)}
					</p>
				</header>
				<div className="rounded-md border border-border bg-muted/40 p-4 text-muted-foreground text-sm">
					<p className="font-medium text-foreground">{t("Changed your mind?")}</p>
					<p className="mt-1">
						<Trans
							text="Use {action} right below the Current Plan section to reverse the cancellation."
							slots={{ action: <strong>{t("Keep my subscription")}</strong> }}
						/>
					</p>
				</div>
				<div className="flex justify-end gap-2">
					<Button onClick={onClose}>{t("Close")}</Button>
				</div>
			</section>
		);
	}

	return (
		<section aria-label={t("Change plan")} className="space-y-4 pt-2">
			<header>
				<h2 className="font-semibold text-base text-foreground">{t("Change your plan")}</h2>
				<p className="mt-2 text-muted-foreground text-sm">
					{renewsAt ? (
						<Trans
							text="You're on a free trial. Paddle, our payment processor, doesn't allow plan changes while a subscription is in trial — your trial converts on {date}."
							slots={{ date: <strong>{renewsAt}</strong> }}
						/>
					) : (
						t(
							"You're on a free trial. Paddle, our payment processor, doesn't allow plan changes while a subscription is in trial.",
						)
					)}
				</p>
			</header>
			<div className="rounded-md border border-border bg-muted/40 p-4 text-muted-foreground text-sm">
				<p className="font-medium text-foreground">{t("Want a different plan?")}</p>
				<p className="mt-1">
					{t(
						"Cancel the free trial below — you won't be charged. You can subscribe to the plan you want at any time.",
					)}
				</p>
			</div>
			<div className="flex gap-2">
				<Button variant="destructive" onClick={onSwitchToCancel}>
					{t("Cancel free trial")}
				</Button>
				<Button variant="outline" onClick={onClose}>
					{t("Close")}
				</Button>
			</div>
		</section>
	);
}

function formatProration(
	data: {
		immediate_charge_or_credit: number;
		new_total: number;
		next_billed_at: string;
	},
	t: Translate,
	locale: Locale,
): string {
	const renewal = new Date(data.next_billed_at).toLocaleDateString(intlLocale(locale));
	const newTotal = formatCents(data.new_total);
	// Exact-cadence flips (e.g. monthly→monthly mid-cycle of the same
	// tier) come back as 0 — "Credited $0.00 today" reads as a billing
	// mistake. Make the no-op explicit.
	if (data.immediate_charge_or_credit === 0) {
		return t("No charge today. Next bill: {total} on {renewal}", { total: newTotal, renewal });
	}
	const amount = formatCents(Math.abs(data.immediate_charge_or_credit));
	return data.immediate_charge_or_credit > 0
		? t("Charged {amount} today. Next bill: {total} on {renewal}", {
				amount,
				total: newTotal,
				renewal,
			})
		: t("Credited {amount} today. Next bill: {total} on {renewal}", {
				amount,
				total: newTotal,
				renewal,
			});
}

export default function PlanChangePanel({
	billing,
	onClose,
	onSwitchToCancel,
}: PlanChangePanelProps) {
	// Paddle refuses any items-array mutation on a trialing subscription —
	// both tier swaps (`subscription_trialing_items_update_invalid_options`)
	// AND cadence swaps (`subscription_new_items_not_valid`). We can't work
	// around it client-side; the trial has to end first. Render an
	// explanatory state instead of a picker that's guaranteed to 422.
	if (billing.subscription?.status === "trialing") {
		return <TrialNotice billing={billing} onClose={onClose} onSwitchToCancel={onSwitchToCancel} />;
	}

	return <PlanChangePicker billing={billing} onClose={onClose} />;
}
