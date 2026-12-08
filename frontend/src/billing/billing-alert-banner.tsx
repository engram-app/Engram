import { SubscriptionAlert } from "@/components/subscription-alert";
import { useBillingStatus } from "../api/queries";

/** App-shell banner for a subscription that needs the user: payment failed or paused. */
export function BillingAlertBanner() {
	const { data: billing } = useBillingStatus();
	const status = billing?.subscription?.status;
	if (status !== "past_due" && status !== "paused") {
		return null;
	}
	return (
		<SubscriptionAlert
			// Both the card update and the resume button live on the billing page.
			subscription={{ status, updatePaymentMethodUrl: "#settings/billing" }}
			className="relative z-10 rounded-none border-x-0 border-t-0"
		/>
	);
}
