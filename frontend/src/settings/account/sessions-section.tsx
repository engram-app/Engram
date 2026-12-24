import { useReverification, useSession, useUser } from "@clerk/react";
import { isReverificationCancelledError } from "@clerk/react/errors";
import type { SessionWithActivitiesResource } from "@clerk/shared/types";
import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { Button } from "@/components/ui/button";
import { useT } from "@/i18n/locale-provider";
import { intlLocale } from "@/lib/intl-locale";
import { notify } from "@/lib/notify";
import { SettingsSectionCard } from "./section-card";

// Clerk also returns ended, expired and revoked sessions.
const SIGNED_IN = new Set(["active", "pending"]);

export function SessionsSection() {
	const { t, renderedLocale } = useT();
	const { user } = useUser();
	const { session: active } = useSession();

	// `user.getSessions()` covers every device. `useSessionList()` holds only the
	// sessions of this browser, so a sign-in elsewhere never showed up here.
	const { data, isError } = useQuery({
		queryKey: ["account-sessions", user?.id],
		queryFn: async () => {
			const sessions = (await user?.getSessions()) ?? [];
			// Clerk answers a failed request with an empty list. A good answer always
			// holds this session, so without it nothing here can be trusted.
			if (!sessions.some((s) => s.id === active?.id)) {
				throw new Error("sessions unavailable");
			}
			return sessions;
		},
		enabled: Boolean(user && active),
		// Clerk caches the failed answer too; only a page reload asks again.
		retry: false,
	});
	// Clerk refuses a revoke more than 10 minutes after sign-in until the user
	// verifies again; this shows that prompt.
	const revokeSession = useReverification((s: SessionWithActivitiesResource) => s.revoke());
	// Clerk caches `getSessions()` on the user object, so asking again after a
	// revoke returns the same list. Drop the row here instead.
	const [revoked, setRevoked] = useState<readonly string[]>([]);

	if (!(data || isError)) {
		return null;
	}

	const list = (data ?? []).filter((s) => SIGNED_IN.has(s.status) && !revoked.includes(s.id));

	async function revoke(s: SessionWithActivitiesResource) {
		try {
			await revokeSession(s);
			// Offline, Clerk resolves without revoking. A real revoke updates the status.
			if (SIGNED_IN.has(s.status)) {
				throw new Error("not revoked");
			}
			setRevoked((ids) => [...ids, s.id]);
			notify.success(t("Session revoked"));
		} catch (e) {
			if (isReverificationCancelledError(e)) {
				return;
			}
			notify.error(t("Could not revoke"));
		}
	}

	return (
		<SettingsSectionCard
			title={t("Active sessions")}
			description={t("Devices signed in to your account.")}
		>
			{isError ? (
				<p className="text-destructive text-sm" role="alert">
					{t("Could not load your sessions. Reload the page.")}
				</p>
			) : null}
			<ul className="space-y-2">
				{list.map((s) => {
					const a = s.latestActivity;
					const name = t("{device} · {browser}", {
						device: a?.deviceType ?? t("Device"),
						browser: a?.browserName ?? t("Browser"),
					});
					// Tells two "Mac · Chrome" rows apart.
					const detail = [
						a?.city,
						a?.country,
						s.lastActiveAt?.toLocaleString(intlLocale(renderedLocale)),
					]
						.filter(Boolean)
						.join(" · ");
					const isCurrent = s.id === active?.id;
					return (
						<li key={s.id} className="flex items-center justify-between gap-2 text-sm">
							<span className="text-foreground">
								{name}
								{isCurrent && (
									<span className="ml-2 rounded bg-muted px-1.5 py-0.5 text-muted-foreground text-xs">
										{t("Current")}
									</span>
								)}
								<small className="block text-muted-foreground text-xs">{detail}</small>
							</span>
							{!isCurrent && (
								<Button
									variant="destructive"
									aria-label={t("Revoke {name}", { name: `${name} ${detail}` })}
									onClick={() => revoke(s)}
								>
									{t("Revoke")}
								</Button>
							)}
						</li>
					);
				})}
			</ul>
		</SettingsSectionCard>
	);
}
