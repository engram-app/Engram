import { Socket, type SocketConnectOption } from "phoenix";
import { getWsBase, joinWsUrl } from "./base";
import type { SocketToken } from "./socket-token";

/**
 * The one constructor for every SPA connection to the backend UserSocket.
 *
 * The credential goes in phoenix's `authToken`, which sends it in the
 * `sec-websocket-protocol` header, so it never appears in the socket URL.
 * Every reconnect reads the current token, and every failed attempt renews it,
 * so no socket can keep replaying an expired one. Put only non-secret values in
 * `params`; they ride the URL query string.
 */
export function createUserSocket(
	token: SocketToken,
	opts: Partial<Omit<SocketConnectOption, "authToken">> = {},
): Socket {
	const socket = new Socket(joinWsUrl(getWsBase(), "/socket"), {
		...opts,
		authToken: token.current,
	});
	// Fires on every failed (re)connect attempt, incl. a 403 on an expired token.
	socket.onError(() => {
		token.refreshAfterError();
	});
	return socket;
}
