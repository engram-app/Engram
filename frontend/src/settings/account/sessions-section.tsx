import { useSession, useUser } from "@clerk/react";
import type { SessionWithActivitiesResource } from "@clerk/shared/types";
import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { Button } from "@/components/ui/button";
import { useT } from "@/i18n/locale-provider";
import { notify } from "@/lib/notify";
import { SettingsSectionCard } from "./section-card";

// Clerk also returns ended, expired and revoked sessions.
const SIGNED_IN = new Set(["active", "pending"]);

export function SessionsSection() {
	const { t } = useT();
	const { user } = useUser();
	const { session: active } = useSession();

	// `user.getSessions()` covers every device. `useSessionList()` holds only the
	// sessions of this browser, so a sign-in elsewhere never showed up here.
	const { data, isError } = useQuery({
		queryKey: ["account-sessions", user?.id],
		queryFn: () => user?.getSessions() ?? [],
		enabled: Boolean(user),
	});
	// Clerk caches `getSessions()` on the user object, so asking again after a
	// revoke returns the same list. Drop the row here instead.
	const [revoked, setRevoked] = useState<readonly string[]>([]);

	if (!(data || isError)) {
		return null;
	}

	const list = (data ?? []).filter((s) => SIGNED_IN.has(s.status) && !revoked.includes(s.id));

	async function revoke(s: SessionWithActivitiesResource) {
		try {
			await s.revoke();
			setRevoked((ids) => [...ids, s.id]);
			notify.success(t("Session revoked"));
		} catch {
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
					{t("Could not load your sessions. Try again.")}
				</p>
			) : null}
			<ul className="space-y-2">
				{list.map((s) => {
					const a = s.latestActivity;
					const name = t("{device} · {browser}", {
						device: a?.deviceType ?? t("Device"),
						browser: a?.browserName ?? t("Browser"),
					});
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
							</span>
							{!isCurrent && (
								<Button
									variant="destructive"
									aria-label={t("Revoke {name}", { name })}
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
