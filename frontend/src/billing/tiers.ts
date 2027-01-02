import { msg } from "@/i18n/msg";
import { asMsgKey, type MsgKey } from "@/i18n/ui-text";

/** The paid plans, cheapest first. The one list: types, cards and analytics derive from it. */
export const PLAN_TIERS = ["personal", "starter", "pro"] as const;
export type PlanTier = (typeof PLAN_TIERS)[number];

export type Tier = "free" | PlanTier;
export const TIERS: readonly Tier[] = ["free", ...PLAN_TIERS];

export const TIER_NAMES: Record<Tier, MsgKey> = {
	free: msg("Free"),
	// Not a catalog key: a plan name stays English, and t() returns an unknown key
	// as is. See PERSONAL_PLAN in translate-profile.ts.
	personal: asMsgKey("Personal"),
	starter: msg("Starter"),
	pro: msg("Pro"),
};
