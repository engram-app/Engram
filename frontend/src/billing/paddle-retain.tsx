import { useEffect } from "react";
import { useBillingConfig } from "../api/queries";
import { useConfig } from "../config-context";
import { syncRetainCustomer } from "./paddle-checkout";

function RetainCustomerSync() {
	const { data: config } = useBillingConfig();
	// Not `customer_id`: the backend sends this one only once the privacy
	// version disclosing in-app Retain is in force.
	const customerId = config?.retain_customer_id ?? null;
	const token = config?.client_token;
	const environment = config?.environment;

	useEffect(() => {
		if (token && environment) {
			syncRetainCustomer({ client_token: token, environment }, customerId);
		}
	}, [token, environment, customerId]);

	// Logout / unmount: drop the customer so a next user never inherits it.
	useEffect(
		() => () => {
			if (token && environment) {
				syncRetainCustomer({ client_token: token, environment }, null);
			}
		},
		[token, environment],
	);
	return null;
}

/**
 * Boots Paddle.js for Paddle Retain on logged-in pages. Renders nothing.
 * Only the Paddle customer id (ctm_) is shared, and only when one exists.
 * Self-host (billing off) renders nothing and fetches nothing.
 */
export default function PaddleRetain() {
	const { billingEnabled } = useConfig();
	return billingEnabled ? <RetainCustomerSync /> : null;
}
