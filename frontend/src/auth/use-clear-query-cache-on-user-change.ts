import type { QueryClient } from "@tanstack/react-query";
import { useEffect, useRef } from "react";
import { endAccountWork } from "../api/account-work";
import { clearPendingAuthorization } from "../oauth/pending-authorization";
import { clearAttachmentUrls } from "../viewer/attachment-blob";

// Wipe the React Query cache whenever the signed-in user changes. The cache is
// a module singleton (api/query-client.ts) and survives Clerk sign-out, so
// without this, a sign-out → sign-up in the same tab serves the previous
// account's cached `/api/onboarding/status` (`staleTime: Infinity`) to the new
// user and the onboarding gate lets them straight into the vault. Only clear
// on transitions away from a previously-known identity; first-mount and
// first-sign-in shouldn't fire (there's nothing to wipe).
export function useClearQueryCacheOnUserChange(
	queryClient: QueryClient,
	userId: string | undefined,
): void {
	const prevRef = useRef<string | undefined>(undefined);
	useEffect(() => {
		if (prevRef.current === userId) {
			return;
		}
		if (prevRef.current !== undefined) {
			endAccountWork();
			queryClient.clear();
			// Same threat, different store. A parked OAuth authorization is
			// sessionStorage, so it outlives sign-out too: A parks a consent
			// request, signs out from the wizard header, B signs up in that tab
			// and finishes the wizard, and B is handed A's consent screen with
			// A's `state` and `redirect_uri`. Approving would mint a grant on
			// B's account and ship the code to A's redirect.
			clearPendingAuthorization();
			// Embedded images are cached as object URLs, which are one user's private bytes.
			clearAttachmentUrls();
		}
		prevRef.current = userId;
	}, [queryClient, userId]);
}
