import { Socket, type SocketConnectOption } from "phoenix";
import { getWsBase, joinWsUrl } from "./base";

/**
 * The one constructor for every SPA connection to the backend UserSocket.
 *
 * The credential goes in phoenix's `authToken`, which sends it in the
 * `sec-websocket-protocol` header, so it never appears in the socket URL.
 * Pass a function so every reconnect reads the current token. Put only
 * non-secret values in `params`; they ride the URL query string.
 */
export function createUserSocket(
	authToken: () => string,
	opts: Partial<Omit<SocketConnectOption, "authToken">> = {},
): Socket {
	return new Socket(joinWsUrl(getWsBase(), "/socket"), { ...opts, authToken });
}
