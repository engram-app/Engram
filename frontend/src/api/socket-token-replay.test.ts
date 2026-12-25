import { renderHook } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { englishT } from "@/i18n/translate";
import { useSubscriptionActivatedEvents } from "../billing/use-subscription-activated-events";
import { useVaultReadyEvents } from "../onboarding/use-vault-ready-events";
import { connectChannel, disconnectChannel } from "./channel";

// Real phoenix against a server that refuses every connection, as it does once
// a login token has expired. No socket may keep sending the token it was built
// with (prod 2026-12-20: one browser replayed a single token for 22 h).

const { getToken } = vi.hoisted(() => {
	let minted = 0;
	return { getToken: vi.fn(async () => `tok-${++minted}`) };
});
vi.mock("../auth/use-auth-adapter", () => ({ useAuthAdapter: () => ({ getToken }) }));

const BEARER = "base64url.bearer.phx.";
const sent: string[] = [];

class RefusingWebSocket {
	readyState = 0;
	onerror?: (e: unknown) => void;
	onclose?: (e: unknown) => void;
	constructor(_url: string, protocols: string[]) {
		const bearer = protocols.find((p) => p.startsWith(BEARER));
		sent.push(atob(bearer!.slice(BEARER.length)));
		setTimeout(() => {
			this.readyState = 3;
			this.onerror?.({});
			this.onclose?.({ code: 1006 });
		}, 5);
	}
	close() {
		this.readyState = 3;
	}
	send() {}
}

beforeEach(() => {
	vi.useFakeTimers();
	vi.stubGlobal("WebSocket", RefusingWebSocket);
	sent.length = 0;
});

afterEach(() => {
	disconnectChannel();
	vi.unstubAllGlobals();
	vi.useRealTimers();
});

const onActivated = () => {};
const queryClient = { invalidateQueries: vi.fn() } as never;

describe("a refused socket does not replay its first token", () => {
	it.each([
		[
			"billing",
			() =>
				renderHook(() =>
					useSubscriptionActivatedEvents({ userId: "u1", enabled: true, onActivated }),
				).unmount,
		],
		[
			"onboarding",
			() => renderHook(() => useVaultReadyEvents({ userId: "u1", enabled: true })).unmount,
		],
		[
			"main",
			() => {
				connectChannel({ userId: "u1", vaultId: "v1", getToken, queryClient, t: englishT });
				return disconnectChannel;
			},
		],
	])("%s socket", async (_name, open) => {
		const close = open();
		await vi.advanceTimersByTimeAsync(60_000);

		expect(sent.length).toBeGreaterThan(5);
		// Every retry renews, so no token is sent more than twice.
		const uses = Math.max(...sent.map((t) => sent.filter((s) => s === t).length));
		expect(uses).toBeLessThanOrEqual(2);
		close();
	});
});
