import { useEffect } from "react";
import { Link } from "react-router";
import { useT } from "@/i18n/locale-provider";
import type { UIText } from "@/i18n/ui-text";
import { track } from "../analytics/track";
import { type BillingUsage, type UsageEntry, useBillingUsage } from "../api/queries";
import { SettingsSectionCard } from "../settings/account/section-card";
import { copyFor } from "./limit-copy";
import { isUpcoming, resetTime } from "./reset-time";

// No invisible limits (review H3 of #2067): the notes cap and the v5 search
// passage budget are shown where they are spent, and a banner says what
// happens before and after either one binds. "Passages" are search points;
// past the passage budget older notes drop to keyword-only search (the floor
// tier), and nothing is deleted.

const WARN_AT = 0.8;

function percent(entry: UsageEntry | undefined): number | null {
	return entry?.limit ? Math.floor((100 * entry.used) / entry.limit) : null;
}

type T = ReturnType<typeof useT>;

function notices(usage: BillingUsage["usage"], { t, tn }: Pick<T, "t" | "tn">): UIText[] {
	const out: UIText[] = [];
	const { notes, index_points: points } = usage;
	const notesPct = percent(notes);

	if (notes.limit && notes.used >= notes.limit) {
		out.push(
			t(
				"You have reached your {cap} notes. New notes stop syncing until you upgrade or remove some.",
				{
					cap: notes.limit,
				},
			),
		);
	} else if (notesPct !== null && notesPct >= WARN_AT * 100) {
		out.push(
			t(
				"You have used {percent}% of your {cap} notes. At {cap}, new notes stop syncing until you upgrade or remove some.",
				{ percent: notesPct, cap: notes.limit ?? 0 },
			),
		);
	}

	const pointsPct = percent(points);

	const floor = usage.floor_notes ?? 0;

	if (floor > 0) {
		out.push(
			tn(
				{
					one: "Your full-search passages are used up. {count} older note is found by keyword only (exact words, not meaning). Nothing is deleted. Upgrade to bring full search back.",
					other:
						"Your full-search passages are used up. {count} older notes are found by keyword only (exact words, not meaning). Nothing is deleted. Upgrade to bring full search back.",
				},
				floor,
			),
		);
	} else if (pointsPct !== null && pointsPct >= WARN_AT * 100) {
		out.push(
			t(
				"You have used {percent}% of your {cap} full-search passages. Past that, older notes are found by keyword only (exact words, not meaning). Nothing is deleted.",
				{ percent: pointsPct, cap: points?.limit ?? 0 },
			),
		);
	}

	return out;
}

// Daily limits used up right now. AI apps, the plugin and API keys spend them,
// and an AI reply may not offer an upgrade (`Engram.DailyBudget.message/2`),
// so this is where their user meets the offer.
function dailyLimitsHit({ ai_searches: searches, interactions: calls }: BillingUsage["usage"]) {
	const hit: string[] = [];
	if (searches?.remaining === 0 && isUpcoming(searches.resets_at)) {
		hit.push("ai_searches_per_day_exceeded");
	}
	if (
		calls &&
		calls.limit !== null &&
		(calls.used ?? 0) >= calls.limit &&
		isUpcoming(calls.resets_at)
	) {
		hit.push("interactions_per_day_exceeded");
	}
	return hit;
}

// Mounted while its limit is used up, so the effect runs once per appearance:
// this is "saw the paywall" for a limit spent outside the web app.
function DailyNotice({ reason }: { reason: string }) {
	const { t } = useT();
	const { title, body } = copyFor(reason);
	useEffect(() => {
		track("paywall_shown", { limit_key: reason });
	}, [reason]);
	return (
		<li>
			<strong>{t(title)}</strong> {t(body)}
		</li>
	);
}

function Banner() {
	const { t, tn } = useT();
	const { data } = useBillingUsage();
	if (!data) {
		return null;
	}
	const lines = notices(data.usage, { t, tn });
	const daily = dailyLimitsHit(data.usage);
	if (lines.length + daily.length === 0) {
		return <span hidden data-testid="usage-banner-ready" />;
	}
	return (
		<aside
			role="status"
			className="flex flex-wrap items-center justify-center gap-x-4 gap-y-1 bg-amber-50 px-4 py-2 text-amber-950 text-sm dark:bg-amber-950/40 dark:text-amber-100"
		>
			<ul>
				{lines.map((line) => (
					<li key={line}>{line}</li>
				))}
				{daily.map((reason) => (
					<DailyNotice key={reason} reason={reason} />
				))}
			</ul>
			<Link to={{ hash: "#settings/billing" }} className="font-medium underline underline-offset-4">
				{t("See usage")}
			</Link>
		</aside>
	);
}

// Free's daily AI search limit. `remaining` comes from the counter that refuses
// the search, so this can never disagree with it.
function SearchesLeft({ meter }: { meter: BillingUsage["usage"]["ai_searches"] }) {
	const { t, renderedLocale } = useT();
	if (!meter?.resets_at || meter.limit === null || typeof meter.remaining !== "number") {
		return null;
	}
	const time = resetTime(meter.resets_at, renderedLocale);
	return (
		<li>
			{t("AI searches: {left} of {cap} left today", { left: meter.remaining, cap: meter.limit })}
			<p className="text-muted-foreground">
				{t(
					"The count starts again at {time}. Searches in the web app, the Obsidian plugin and your AI apps all count.",
					{ time },
				)}
			</p>
		</li>
	);
}

function Panel() {
	const { t, tn } = useT();
	const { data } = useBillingUsage({ fresh: true });
	if (!data) {
		return null;
	}
	const { notes, index_points: points, floor_notes: floor = 0, ai_searches: searches } = data.usage;

	return (
		<SettingsSectionCard title={t("Usage")}>
			<ul className="space-y-2 text-sm">
				<li>
					{notes.limit === null
						? t("Notes: {used}", { used: notes.used })
						: t("Notes: {used} of {cap}", { used: notes.used, cap: notes.limit })}
				</li>
				{!points || points.limit === null ? null : (
					<li>
						{t("Full search: {used} of {cap} passages", { used: points.used, cap: points.limit })}
						<p className="text-muted-foreground">
							{t(
								"A passage is one searchable piece of a note. Past this, older notes are found by keyword only (exact words, not meaning). Nothing is deleted.",
							)}
						</p>
					</li>
				)}
				{floor > 0 ? (
					<li>
						{tn(
							{
								one: "{count} note is found by keyword only (exact words, not meaning).",
								other: "{count} notes are found by keyword only (exact words, not meaning).",
							},
							floor,
						)}
					</li>
				) : null}
				<SearchesLeft meter={searches} />
			</ul>
		</SettingsSectionCard>
	);
}

export function UsageBanner() {
	return <Banner />;
}

export function UsagePanel() {
	return <Panel />;
}
