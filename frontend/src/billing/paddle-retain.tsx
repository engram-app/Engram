import { useEffect } from "react";
import { useBillingConfig } from "../api/queries";
import { useConfig } from "../config-context";
import { syncRetainCustomer } from "./paddle-checkout";

/**
 * Boots Paddle.js for Paddle Retain on logged-in pages. Renders nothing.
 * Only the Paddle customer id (ctm_) is shared, and only when one exists.
 */
export default function PaddleRetain() {
	const { billingEnabled } = useConfig();
	const { data: config } = useBillingConfig();
	const customerId = config?.customer_id ?? null;
	const token = config?.client_token;
	const environment = config?.environment;

	useEffect(() => {
		if (!(billingEnabled && token && environment)) {
			return;
		}
		void syncRetainCustomer({ client_token: token, environment }, customerId);
	}, [billingEnabled, token, environment, customerId]);

	// Logout / unmount: drop the customer so a next user never inherits it.
	useEffect(
		() => () => {
			if (token && environment) {
				void syncRetainCustomer({ client_token: token, environment }, null);
			}
		},
		[token, environment],
	);
	return null;
}
