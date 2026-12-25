import { afterEach, describe, expect, it, vi } from "vitest";
import { englishT } from "@/i18n/translate";
import { connectChannel, disconnectChannel } from "./channel";

// A socket auth-reject loop replayed one frozen expired token for hours (prod
// 2026-07-15): phoenix re-reads authToken() per attempt, but latestToken only
// changed on connectChannel/reconnectWithFreshToken, and the health triggers
// (focus/online/visibility) demonstrably don't fire on an unattended — or even
// an actively used — tab. socket.onError is the one signal that fires on every
// failed attempt, so the token now refreshes there.

interface MockSocket {
	opts: { authToken: () => string };
	connect: ReturnType<typeof vi.fn>;
	disconnect: ReturnType<typeof vi.fn>;
	isConnected: ReturnType<typeof vi.fn>;
	onOpen: ReturnType<typeof vi.fn>;
	onError: ReturnType<typeof vi.fn>;
	channel: ReturnType<typeof vi.fn>;
}

const { socketCtor, sockets } = vi.hoisted(() => {
	const sockets: MockSocket[] = [];
	const socketCtor = vi.fn(function MockSocket(this: MockSocket, _url: string, opts: never) {
		this.opts = opts;
		this.connect = vi.fn();
		this.disconnect = vi.fn((cb?: () => void) => cb?.());
		this.isConnected = vi.fn(() => true);
		this.onOpen = vi.fn();
		this.onError = vi.fn();
		this.channel = vi.fn(() => ({
			on: vi.fn(),
			join: vi.fn(() => ({ receive: () => ({ receive: () => {} }) })),
			leave: vi.fn(),
			onError: vi.fn(),
		}));
		sockets.push(this);
	});
	return { socketCtor, sockets };
});

vi.mock("phoenix", () => ({ Socket: socketCtor, Channel: vi.fn() }));

const queryClient = { invalidateQueries: vi.fn() } as never;

const flush = () => new Promise((r) => setTimeout(r, 0));

afterEach(() => {
	disconnectChannel();
	sockets.length = 0;
	vi.clearAllMocks();
});

describe("token refresh on socket error", () => {
	it("re-fetches the token when a connect attempt errors, so the next retry uses it", async () => {
		let current = "tok-A";
		await connectChannel({
			userId: "u1",
			vaultId: "v1",
			getToken: async () => current,
			queryClient,
			t: englishT,
		});
		expect(sockets[0]!.opts.authToken()).toBe("tok-A");
		expect(sockets[0]!.onError).toHaveBeenCalled();

		current = "tok-B";
		const errorCb = sockets[0]!.onError.mock.calls[0]![0] as () => void;
		errorCb();
		await flush();

		expect(sockets[0]!.opts.authToken()).toBe("tok-B");
	});

	// A browser clock a few seconds behind the server makes Clerk's cache hand
	// back a token the server already rejects as expired (prod 2026-10-17: one
	// tab replayed the same exp-past token 14 times in 70 s). The retry path
	// must bypass that cache.
	it("bypasses the token cache on the error path", async () => {
		const getToken = vi.fn(async (_opts?: { skipCache?: boolean }) => "tok-A");
		await connectChannel({ userId: "u1", vaultId: "v1", getToken, queryClient, t: englishT });

		const errorCb = sockets[0]!.onError.mock.calls[0]![0] as () => void;
		errorCb();
		await flush();

		expect(getToken).toHaveBeenLastCalledWith({ skipCache: true });
	});

	// During a backend outage every retry errors. A forced mint per retry would
	// hit Clerk from every open tab every ~5 s; the cache absorbs the rest.
	it("forces a fresh mint at most once per 30 s", async () => {
		vi.useFakeTimers({ toFake: ["Date"] });
		try {
			const getToken = vi.fn(async (_opts?: { skipCache?: boolean }) => "tok-A");
			await connectChannel({ userId: "u1", vaultId: "v1", getToken, queryClient, t: englishT });
			const errorCb = sockets[0]!.onError.mock.calls[0]![0] as () => void;

			errorCb();
			await flush();
			errorCb();
			await flush();
			expect(getToken).toHaveBeenLastCalledWith({ skipCache: false });

			vi.setSystemTime(Date.now() + 30_000);
			errorCb();
			await flush();
			expect(getToken).toHaveBeenLastCalledWith({ skipCache: true });
		} finally {
			vi.useRealTimers();
		}
	});

	it("keeps the previous token when the refresh itself fails", async () => {
		let fail = false;
		await connectChannel({
			userId: "u1",
			vaultId: "v1",
			getToken: async () => {
				if (fail) {
					throw new Error("clerk down");
				}
				return "tok-A";
			},
			queryClient,
			t: englishT,
		});

		fail = true;
		const errorCb = sockets[0]!.onError.mock.calls[0]![0] as () => void;
		errorCb();
		await flush();

		expect(sockets[0]!.opts.authToken()).toBe("tok-A");
	});

	it("a refresh resolving after teardown does not touch the next connection's token", async () => {
		let release: (v: string) => void = () => {};
		let slow = false;
		await connectChannel({
			userId: "u1",
			vaultId: "v1",
			getToken: () =>
				slow
					? new Promise<string>((r) => {
							release = r;
						})
					: Promise.resolve("tok-A"),
			queryClient,
			t: englishT,
		});
		slow = true;
		const errorCb = sockets[0]!.onError.mock.calls[0]![0] as () => void;
		errorCb(); // refresh now pending on `release`

		disconnectChannel();
		await connectChannel({
			userId: "u1",
			vaultId: "v2",
			getToken: async () => "tok-NEW",
			queryClient,
			t: englishT,
		});

		release("tok-STALE");
		await flush();
		expect(sockets[1]!.opts.authToken()).toBe("tok-NEW");
	});
});

describe("stuck refresh flag (review 2026-07-15)", () => {
	// Prod 2026-12-20: one tab sent the same expired token for 22 hours. A
	// getToken that never settles kept every later refresh from starting.
	it("a getToken that never settles does not block refreshes for good", async () => {
		vi.useFakeTimers({ toFake: ["Date"] });
		try {
			let hang = false;
			const getToken = vi.fn((_opts?: { skipCache?: boolean }) =>
				hang ? new Promise<string>(() => {}) : Promise.resolve("tok-A"),
			);
			await connectChannel({ userId: "u1", vaultId: "v1", getToken, queryClient, t: englishT });
			const errorCb = sockets[0]!.onError.mock.calls[0]![0] as () => void;

			hang = true;
			errorCb();
			await flush();
			expect(getToken).toHaveBeenCalledTimes(2);

			// Still waiting on that one: a retry does not pile up another.
			vi.setSystemTime(Date.now() + 29_000);
			errorCb();
			await flush();
			expect(getToken).toHaveBeenCalledTimes(2);

			hang = false;
			getToken.mockResolvedValueOnce("tok-B");
			vi.setSystemTime(Date.now() + 1000);
			errorCb();
			await flush();
			// Past the cache, which can hold the request that never settled.
			expect(getToken).toHaveBeenLastCalledWith({ skipCache: true });
			expect(sockets[0]!.opts.authToken()).toBe("tok-B");
		} finally {
			vi.useRealTimers();
		}
	});

	it("a getToken hung across a teardown does not block the next connection's refresh", async () => {
		let hang = false;
		await connectChannel({
			userId: "u1",
			vaultId: "v1",
			getToken: () => (hang ? new Promise<string>(() => {}) : Promise.resolve("tok-A")),
			queryClient,
			t: englishT,
		});
		hang = true;
		(sockets[0]!.onError.mock.calls[0]![0] as () => void)(); // refresh now hangs forever

		disconnectChannel();
		await connectChannel({
			userId: "u1",
			vaultId: "v2",
			getToken: async () => "tok-NEW",
			queryClient,
			t: englishT,
		});
		let current = "tok-NEW";
		// Swap the getToken result and fire an error on the new socket: without
		// the teardown reset, the hung refresh still counts as running and this
		// refresh is silently skipped — the frozen-token loop all over again.
		current = "tok-NEWER";
		await connectChannel({
			userId: "u1",
			vaultId: "v2",
			getToken: async () => current,
			queryClient,
			t: englishT,
		});
		(sockets[2]!.onError.mock.calls[0]![0] as () => void)();
		current = "tok-FINAL";
		(sockets[2]!.onError.mock.calls[0]![0] as () => void)();
		await flush();
		expect(sockets[2]!.opts.authToken()).not.toBe("tok-A");
		expect(["tok-NEWER", "tok-FINAL"]).toContain(sockets[2]!.opts.authToken());
	});
});
