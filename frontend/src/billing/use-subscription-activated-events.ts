import type { Socket } from "phoenix";
import { useEffect } from "react";
import { createSocketToken } from "../api/socket-token";
import { createUserSocket } from "../api/user-socket";
import { useAuthAdapter } from "../auth/use-auth-adapter";

interface Options {
	userId: string | null | undefined;
	enabled: boolean;
	onActivated: (payload: SubscriptionActivatedPayload) => void;
}

export interface SubscriptionActivatedPayload {
	tier: string;
	status: string;
	subscription_id: string;
}

/**
 * Subscribes to `user:{id}` for `subscription_activated` broadcasts. Fires
 * `onActivated` when the Paddle webhook flips the user's subscription to
 * trialing/active server-side (or when activated/updated events land for
 * existing subs). Replaces the prior polling-based activation watcher.
 *
 * Mirrors `useVaultReadyEvents` — same channel topic, same socket
 * lifecycle, same auth pattern.
 */
export function useSubscriptionActivatedEvents({ userId, enabled, onActivated }: Options): void {
	const { getToken } = useAuthAdapter();

	useEffect(() => {
		if (!enabled || userId === null || userId === undefined) {
			return;
		}

		let socket: Socket | null = null;
		let cancelled = false;

		async function connect() {
			const token = await getToken();
			if (cancelled || !token) {
				return;
			}

			socket = createUserSocket(createSocketToken(getToken, token));
			socket.connect();

			const channel = socket.channel(`user:${userId}`);

			channel.on("subscription_activated", (payload: SubscriptionActivatedPayload) => {
				onActivated(payload);
			});

			channel.join().receive("error", (resp) => {
				console.error("user channel join failed (subscription activation listener)", resp);
			});
		}

		// Never let the fire-and-forget promise dangle: a rejecting getToken()
		// would otherwise escape as an unhandled rejection. Swallow + log,
		// mirroring the channel-join error path.
		connect().catch((err) => {
			console.error("user channel connect failed (subscription activation listener)", err);
		});

		return () => {
			cancelled = true;
			if (socket) {
				socket.disconnect();
			}
		};
	}, [userId, enabled, getToken, onActivated]);
}
