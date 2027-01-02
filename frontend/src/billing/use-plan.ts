import type { MsgKey } from "@/i18n/ui-text";
import { useBillingStatus } from "../api/queries";
import { useConfig } from "../config-context";
import { isMember } from "../lib/is-member";
import { TIER_NAMES, TIERS, type Tier } from "./tiers";

export interface CurrentPlan {
	name: MsgKey;
	tier: Tier;
}

/**
 * The plan to show, or null when there is nothing to show: self-host (no
 * billing, though the backend still says "free"), status not loaded yet, or a
 * tier this build does not know (a newer backend, a partial payload), which
 * shows nothing rather than crashing the surface it renders in.
 */
export function usePlan(): CurrentPlan | null {
	const { billingEnabled } = useConfig();
	const { data } = useBillingStatus();
	if (!(billingEnabled && data)) {
		return null;
	}
	return isMember(TIERS, data.tier) ? { name: TIER_NAMES[data.tier], tier: data.tier } : null;
}
