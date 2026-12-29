import { intlLocale } from "@/lib/intl-locale";

/** The time of day a daily count starts again, from its `resets_at`. */
export function resetTime(resetsAt: string, locale: Parameters<typeof intlLocale>[0]): string {
	return new Date(resetsAt).toLocaleTimeString(intlLocale(locale), { timeStyle: "short" });
}

/** Whether that moment is still to come: a cached meter can be yesterday's. */
export function isUpcoming(resetsAt: string | null | undefined): resetsAt is string {
	return typeof resetsAt === "string" && Date.parse(resetsAt) > Date.now();
}
