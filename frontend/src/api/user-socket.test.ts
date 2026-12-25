import { describe, expect, it } from "vitest";
import { createSocketToken } from "./socket-token";
import { createUserSocket } from "./user-socket";

// Records what the real phoenix Socket hands its transport, so the test sees
// the exact URL and subprotocols a browser WebSocket would be opened with.
const opened: { url: string; protocols: string[] | undefined }[] = [];
class RecordingTransport {
	readyState = 0;
	constructor(url: string, protocols?: string[]) {
		opened.push({ url, protocols });
	}
	close() {}
	send() {}
}

const noMint = async () => null;

const PREFIX = "base64url.bearer.phx.";

function tokenFromProtocols(protocols: string[] | undefined): string | undefined {
	const entry = protocols?.find((p) => p.startsWith(PREFIX));
	return entry === undefined ? undefined : atob(entry.slice(PREFIX.length));
}

describe("createUserSocket", () => {
	it("keeps the token out of the URL and sends it as a subprotocol", () => {
		opened.length = 0;
		const socket = createUserSocket(createSocketToken(noMint, "secret.jwt-token_value"), {
			transport: RecordingTransport as never,
		});
		socket.connect();

		const { url, protocols } = opened[0]!;
		expect(url).not.toContain("token");
		expect(url).not.toContain("secret");
		expect(protocols).toContain("phoenix");
		expect(tokenFromProtocols(protocols)).toBe("secret.jwt-token_value");
		socket.disconnect();
	});

	it("reads the latest token on every (re)connect", async () => {
		opened.length = 0;
		const token = createSocketToken(noMint, "first");
		const socket = createUserSocket(token, {
			transport: RecordingTransport as never,
		});
		socket.connect();
		socket.disconnect();
		await token.renew(async () => "second");
		socket.connect();

		expect(opened.map((o) => tokenFromProtocols(o.protocols))).toEqual(["first", "second"]);
		socket.disconnect();
	});

	it("passes other params through in the URL", () => {
		opened.length = 0;
		const socket = createUserSocket(createSocketToken(noMint, "t"), {
			params: () => ({ caps: "name_taken" }),
			transport: RecordingTransport as never,
		});
		socket.connect();

		expect(opened[0]!.url).toContain("caps=name_taken");
		expect(opened[0]!.url).not.toContain("token");
		socket.disconnect();
	});
});
