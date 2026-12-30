import { KeyRound, type LucideIcon, Monitor, Plug, Unplug } from "lucide-react";
import { Button } from "@/components/ui/button";
import { useT } from "@/i18n/locale-provider";
import { msg } from "@/i18n/msg";
import type { MsgKey } from "@/i18n/ui-text";
import { intlLocale } from "@/lib/intl-locale";
import { SettingsSectionCard } from "@/settings/account/section-card";
import { EmptyState } from "@/settings/empty-state";
import { type SecurityEvent, useSecurityEvents } from "@/settings/use-security-events";

function describe(event: SecurityEvent): { icon: LucideIcon; label: MsgKey } {
	switch (event.kind) {
		case "app_connected":
			return { icon: Plug, label: msg("App connected") };
		case "device_linked":
			return { icon: Monitor, label: msg("Device linked") };
		case "api_key_created":
			return { icon: KeyRound, label: msg("API key created") };
		case "api_key_revoked":
			return { icon: Unplug, label: msg("API key revoked") };
		case "connection_revoked":
			return {
				icon: Unplug,
				label: event.connection === "device" ? msg("Device removed") : msg("App disconnected"),
			};
		default:
			return { icon: Plug, label: msg("Access changed") };
	}
}

function EventRow({ event }: { event: SecurityEvent }) {
	const { t, renderedLocale } = useT();
	const { icon: Icon, label } = describe(event);
	return (
		<li className="flex items-start gap-3 py-3 first:pt-0 last:pb-0">
			<Icon aria-hidden className="mt-0.5 size-4 shrink-0 text-muted-foreground" />
			<p className="min-w-0 flex-1 text-sm sm:flex sm:items-baseline sm:justify-between sm:gap-4">
				<span className="block min-w-0">
					<span className="block break-words font-medium text-foreground">
						{event.name ?? t("Unnamed")}
					</span>
					<span className="block text-muted-foreground">{t(label)}</span>
				</span>
				<time dateTime={event.inserted_at} className="block shrink-0 text-muted-foreground">
					{new Date(event.inserted_at).toLocaleString(intlLocale(renderedLocale), {
						dateStyle: "medium",
						timeStyle: "short",
					})}
				</time>
			</p>
		</li>
	);
}

/** What got access to the account and what lost it, for spotting a stranger. */
export function RecentAccess() {
	const { t } = useT();
	const list = useSecurityEvents();
	const events = list.data?.pages.flatMap((page) => page.events) ?? [];

	return (
		<SettingsSectionCard
			title={t("Recent access")}
			description={t(
				"Added or removed in the last 90 days. Revoke anything above that you don't recognize.",
			)}
		>
			{list.isPending ? <p className="text-muted-foreground text-sm">{t("Loading…")}</p> : null}
			{list.isSuccess && events.length === 0 ? <EmptyState text={t("Nothing yet.")} /> : null}
			{events.length > 0 ? (
				<ul className="divide-y divide-border">
					{events.map((event) => (
						<EventRow key={event.id} event={event} />
					))}
				</ul>
			) : null}
			{list.isError ? (
				<section role="alert" className="flex flex-col items-start gap-3 pt-3">
					<p className="text-destructive text-sm">{t("Couldn't load recent access.")}</p>
					<Button
						variant="outline"
						onClick={() => (list.isFetchNextPageError ? list.fetchNextPage() : list.refetch())}
					>
						{t("Try again")}
					</Button>
				</section>
			) : null}
			{list.hasNextPage && !list.isError ? (
				<Button
					variant="outline"
					className="mt-3"
					disabled={list.isFetchingNextPage}
					onClick={() => list.fetchNextPage()}
				>
					{list.isFetchingNextPage ? t("Loading…") : t("Show more")}
				</Button>
			) : null}
		</SettingsSectionCard>
	);
}
