import { afterEach, describe, expect, it, vi } from "vitest";
import { englishT } from "@/i18n/translate";
import { connectChannel, disconnectChannel } from "./channel";

// Minimal phoenix mock: capture the onOpen callback and the channel handlers.
// Uses vi.hoisted + a constructor function (not arrow) so `new Socket(...)` works.
const {
	onOpen,
	channelOn: _channelOn,
	join: _join,
	socketCtor,
} = vi.hoisted(() => {
	const onOpen = vi.fn();
	const channelOn = vi.fn();
	const join = vi.fn(() => ({ receive: () => ({ receive: () => {} }) }));
	const socketCtor = vi.fn(function MockSocket(this: object) {
		Object.assign(this, {
			connect: vi.fn(),
			disconnect: vi.fn(),
			onError: vi.fn(),
			onOpen,
			channel: vi.fn(() => ({ on: channelOn, join, leave: vi.fn(), onError: vi.fn() })),
		});
	});
	return { onOpen, channelOn, join, socketCtor };
});

vi.mock("phoenix", () => ({
	Socket: socketCtor,
	Channel: vi.fn(),
}));

afterEach(() => {
	disconnectChannel();
	vi.clearAllMocks();
});

describe("connectChannel onOpen — structural backfill", () => {
	// The socket drops events while disconnected (no replay), so a reconnect must
	// reconcile everything a backgrounded/offline tab could have missed. The web
	// has no local mirror — reconciling = invalidating the react-query caches so
	// they refetch current state. This replaced the deleted /sync/changes cursor
	// feed (backend #1036): folder markers never rode that feed anyway (#976), and
	// note/attachment structural changes are covered the same snapshot-diff way.
	it("stales the vault tree and the dashboard note lists on (re)connect", async () => {
		const invalidateQueries = vi.fn();
		const queryClient = { invalidateQueries, getQueryState: () => undefined } as never;

		await connectChannel({
			userId: "u1",
			vaultId: "v1",
			getToken: async () => "t",
			queryClient,
			t: englishT,
		});

		const registered = onOpen.mock.calls[0]![0] as () => void;
		registered();

		// The whole sidebar — folders, attachments, every folder's notes — is a
		// view of this one key, so staling it is the entire catch-up. The old
		// per-family fan-out (with refetchType "all", because those views had no
		// observers of their own) is gone with the families.
		expect(invalidateQueries).toHaveBeenCalledWith({ queryKey: ["vault-tree", "v1"] });
		expect(invalidateQueries).toHaveBeenCalledWith({ queryKey: ["folderNotes", "v1"] });
		// No `['syncManifest']` line: the `[[` autocomplete inventory is a view of
		// the tree too, so it converges with it.
	});
});

describe("connectChannel socket params", () => {
	// The SPA opts in to a final reply for a taken name (`id_conflict`), as the
	// plugin does: the backend answers it only to a socket that says it handles
	// it (`caps=name_taken`). An older bundle, which bumps names only on
	// `create_failed`, sends no caps and keeps that reply.
	it("connects with caps=name_taken and the token in authToken, not params", async () => {
		await connectChannel({
			userId: "u1",
			vaultId: "v1",
			getToken: async () => "t",
			queryClient: { invalidateQueries: vi.fn() } as never,
			t: englishT,
		});

		const call = socketCtor.mock.calls[0] as unknown[];
		const opts = call[1] as { params: () => Record<string, string>; authToken: () => string };
		// The token rides the sec-websocket-protocol header, never the URL.
		expect(opts.params()).toEqual({ caps: "name_taken" });
		expect(opts.authToken()).toBe("t");
	});
});
