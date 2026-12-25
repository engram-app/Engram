import { useEffect, useState } from "react";
import { useLocation, useNavigate } from "react-router";
import {
	linkCredential,
	stashCredential,
	takeCredential,
	withoutLinkCredentials,
} from "./credential-handoff";

/**
 * The credential a link carries for the page at `path`, taken out of the
 * address bar at once: while it sits there it is in browser history and on
 * every Sentry event.
 *
 * Falls back to the sessionStorage handoff, which covers a signed-out arrival
 * that was redirected through sign-in, and a RELOAD after the scrub. Clear it
 * with `takeCredential(name, path)` once it is spent.
 */
export function useLinkSecret(name: string, path: string): string {
	const location = useLocation();
	const navigate = useNavigate();
	const fromUrl = linkCredential(name, location);
	const [held, setHeld] = useState(() => {
		if (fromUrl) {
			return fromUrl;
		}
		// Put it back: `take` deletes on read, and a user who reloads twice
		// would otherwise be stranded on the second one.
		const stashed = takeCredential(name, path);
		stashCredential(name, stashed, path);
		return stashed;
	});

	// A second link opened in this tab changes only the fragment, so the page
	// does not remount.
	if (fromUrl && fromUrl !== held) {
		setHeld(fromUrl);
	}

	useEffect(() => {
		if (!fromUrl) {
			return;
		}
		// Stash before scrubbing so a reload can still find it.
		stashCredential(name, fromUrl, path);
		// Through the router, not window.history: this app runs on a data
		// router, which does not observe a raw replaceState.
		navigate(withoutLinkCredentials(location), { replace: true });
	}, [name, path, fromUrl, location, navigate]);

	return fromUrl || held;
}
