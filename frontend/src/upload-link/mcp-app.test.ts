import { afterEach, describe, expect, it, vi } from "vitest";
import { connectHost, linkFromResult, reportSize } from "./mcp-app";

const URL_WITH_TOKEN = "https://app.engram.page/upload#eup_abc";

/** A fake host: records what the view posts and lets a test answer. */
function fakeHost() {
	const posted: Record<string, unknown>[] = [];
	const parent = {
		postMessage: vi.fn((msg: Record<string, unknown>) => posted.push(msg)),
	};
	const listeners: Array<(e: MessageEvent) => void> = [];
	const win = {
		parent,
		addEventListener: (_: string, l: (e: MessageEvent) => void) => listeners.push(l),
		removeEventListener: vi.fn(),
	} as unknown as Window;
	const send = (data: unknown, source: unknown = parent) => {
		for (const l of listeners) {
			l({ data, source } as MessageEvent);
		}
	};
	return { win, posted, send };
}

afterEach(() => {
	vi.useRealTimers();
});

describe("linkFromResult", () => {
	it("prefers the token in the result _meta", () => {
		expect(
			linkFromResult({
				structuredContent: { url: URL_WITH_TOKEN },
				_meta: { "engram.page/upload_link": "eup_meta" },
			}),
		).toEqual({ token: "eup_meta", url: URL_WITH_TOKEN });
	});

	it("falls back to the url fragment when a host drops _meta", () => {
		expect(linkFromResult({ structuredContent: { url: URL_WITH_TOKEN } })).toEqual({
			token: "eup_abc",
			url: URL_WITH_TOKEN,
		});
	});

	it("carries what the link allows, for display", () => {
		const structuredContent = {
			url: URL_WITH_TOKEN,
			folder: "inbox",
			max_files: 5,
			max_bytes: 9,
			expires_at: "2026-12-18T20:00:00Z",
		};
		expect(linkFromResult({ structuredContent })).toMatchObject({
			folder: "inbox",
			maxFiles: 5,
			maxBytes: 9,
			expiresAt: "2026-12-18T20:00:00Z",
		});
	});

	it("is null for an error result or one without a url", () => {
		expect(linkFromResult({ isError: true, structuredContent: { url: URL_WITH_TOKEN } })).toBe(
			null,
		);
		expect(linkFromResult({ content: [] })).toBe(null);
		expect(linkFromResult(null)).toBe(null);
	});
});

describe("connectHost", () => {
	it("initializes with the host, then resolves the link from the tool result", async () => {
		const { win, posted, send } = fakeHost();
		const host = connectHost(win);

		const [init] = posted;
		expect(init?.method).toBe("ui/initialize");
		send({ jsonrpc: "2.0", id: init?.id, result: { protocolVersion: "2026-01-26" } });
		await vi.waitFor(() =>
			expect(posted.some((m) => m.method === "ui/notifications/initialized")).toBe(true),
		);

		send({
			jsonrpc: "2.0",
			method: "ui/notifications/tool-result",
			params: { structuredContent: { url: URL_WITH_TOKEN } },
		});
		await expect(host.link).resolves.toEqual({ token: "eup_abc", url: URL_WITH_TOKEN });
	});

	it("ignores messages that do not come from the parent window", async () => {
		const { win, send } = fakeHost();
		const host = connectHost(win);
		send(
			{
				jsonrpc: "2.0",
				method: "ui/notifications/tool-result",
				params: { structuredContent: { url: "https://evil.example/upload#eup_x" } },
			},
			{},
		);
		send({
			jsonrpc: "2.0",
			method: "ui/notifications/tool-result",
			params: { structuredContent: { url: URL_WITH_TOKEN } },
		});
		await expect(host.link).resolves.toEqual({ token: "eup_abc", url: URL_WITH_TOKEN });
	});

	it("resolves null outside an iframe", async () => {
		const win = {
			addEventListener: vi.fn(),
			removeEventListener: vi.fn(),
		} as unknown as Window;
		(win as unknown as { parent: Window }).parent = win;
		await expect(connectHost(win).link).resolves.toBe(null);
	});

	/** A host that answered initialize with these capabilities and context. */
	async function connected(hostCapabilities = {}, hostContext = {}) {
		const fake = fakeHost();
		const open = vi.fn();
		const host = connectHost(Object.assign(fake.win, { open }));
		fake.send({
			jsonrpc: "2.0",
			id: fake.posted[0]?.id,
			result: { hostCapabilities, hostContext },
		});
		const sent = (method: string) => fake.posted.filter((m) => m.method === method);
		await vi.waitUntil(() => sent("ui/notifications/initialized").length === 1);
		return { ...fake, host, open, sent };
	}

	it.each([
		["a cancelled tool", "ui/notifications/tool-cancelled", { reason: "user action" }],
		["an error result", "ui/notifications/tool-result", { isError: true, content: [] }],
	])("%s ends the wait", async (_name, method, params) => {
		const { send, host } = await connected();
		send({ jsonrpc: "2.0", method, params });
		await expect(host.link).resolves.toBe("cancelled");
	});

	it.each([
		["agent", "agent"],
		["user", { token: "eup_tok", url: "https://app.engram.page/upload#eup_tok" }],
	])("a result whose source is %s", async (source, expected) => {
		const { send, host } = await connected();
		const url = "https://app.engram.page/upload#eup_tok";
		send({
			jsonrpc: "2.0",
			method: "ui/notifications/tool-result",
			params: { structuredContent: { source, url } },
		});
		await expect(host.link).resolves.toEqual(expected);
	});

	it("a failed call for the agent's own upload still says so", async () => {
		const { send, host } = await connected();
		send({
			jsonrpc: "2.0",
			method: "ui/notifications/tool-result",
			params: { isError: true, structuredContent: { source: "agent" } },
		});
		await expect(host.link).resolves.toBe("cancelled");
	});

	it("answers ping and teardown, and refuses requests it does not know", async () => {
		const { send, posted } = await connected();
		send({ jsonrpc: "2.0", id: "a", method: "ping" });
		expect(posted.at(-1)).toEqual({ jsonrpc: "2.0", id: "a", result: {} });
		send({ jsonrpc: "2.0", id: 7, method: "ui/resource-teardown", params: { reason: "x" } });
		expect(posted.at(-1)).toEqual({ jsonrpc: "2.0", id: 7, result: {} });
		send({ jsonrpc: "2.0", id: 8, method: "tools/call" });
		expect(posted.at(-1)).toMatchObject({ id: 8, error: { code: -32_601 } });
		const count = posted.length;
		send({ jsonrpc: "2.0", method: "ui/notifications/unknown" });
		expect(posted).toHaveLength(count);
	});

	it("sends the model context and a chat message only to a host that takes them", async () => {
		const able = await connected({ updateModelContext: { text: {} }, message: { text: {} } });
		expect(able.host.canMessage()).toBe(true);
		able.host.updateContext("saved a.txt");
		expect(able.sent("ui/update-model-context")[0]?.params).toEqual({
			content: [{ type: "text", text: "saved a.txt" }],
		});
		const told = able.host.message("done");
		const [message] = able.sent("ui/message");
		expect(message?.params).toEqual({
			role: "user",
			content: [{ type: "text", text: "done" }],
		});
		able.send({ jsonrpc: "2.0", id: message?.id, result: { isError: true } });
		await expect(told).resolves.toBe(false);

		const plain = await connected();
		expect(plain.host.canMessage()).toBe(false);
		plain.host.updateContext("saved a.txt");
		await expect(plain.host.message("done")).resolves.toBe(false);
		expect(plain.sent("ui/update-model-context")).toEqual([]);
		expect(plain.sent("ui/message")).toEqual([]);
	});

	it("knows the host's tallest box, and follows changes", async () => {
		const { host, send } = await connected({}, { containerDimensions: { maxHeight: 300 } });
		expect(host.maxHeight()).toBe(300);
		const change = (params: object) =>
			send({ jsonrpc: "2.0", method: "ui/notifications/host-context-changed", params });
		change({ theme: "dark" });
		expect(host.maxHeight()).toBe(300);
		change({ containerDimensions: { height: 200 } });
		expect(host.maxHeight()).toBe(200);
		change({ containerDimensions: { width: 400 } });
		expect(host.maxHeight()).toBe(undefined);
	});

	it("opens a window itself only when the host does not open links", async () => {
		const plain = await connected();
		plain.host.openLink(URL_WITH_TOKEN);
		expect(plain.open).toHaveBeenCalledWith(URL_WITH_TOKEN, "_blank", "noopener,noreferrer");
		expect(plain.sent("ui/open-link")).toEqual([]);
	});

	it("leaves it at the host's answer when the host opens links", async () => {
		const { host, open, send, sent } = await connected({ openLinks: {} });
		vi.useFakeTimers();
		host.openLink(URL_WITH_TOKEN);
		const [req] = sent("ui/open-link");
		expect(req?.params).toEqual({ url: URL_WITH_TOKEN });
		await vi.advanceTimersByTimeAsync(60_000);
		send({ jsonrpc: "2.0", id: req?.id, error: { code: -32_000, message: "denied" } });
		await vi.advanceTimersByTimeAsync(0);
		expect(open).not.toHaveBeenCalled();
	});

	it("passes on the host's context at the start and on each change", async () => {
		const { win, posted, send } = fakeHost();
		const onContext = vi.fn();
		connectHost(win, onContext);
		send({ jsonrpc: "2.0", id: posted[0]?.id, result: { hostContext: { theme: "dark" } } });
		await vi.waitFor(() => expect(onContext).toHaveBeenCalledWith({ theme: "dark" }));
		send({
			jsonrpc: "2.0",
			method: "ui/notifications/host-context-changed",
			params: { theme: "light" },
		});
		expect(onContext).toHaveBeenLastCalledWith({ theme: "light" });
	});
});

describe("reportSize", () => {
	it("reports the content's height as it grows and shrinks, never 0 or the frame's", () => {
		let fire: () => void = () => undefined;
		vi.stubGlobal(
			"ResizeObserver",
			class {
				constructor(cb: () => void) {
					fire = cb;
				}
				observe() {}
				disconnect() {}
			},
		);
		const { win, posted } = fakeHost();
		let height = 210.4;
		const documentElement = {
			scrollWidth: 360,
			scrollHeight: 900,
			getBoundingClientRect: () => ({ height }),
		};
		reportSize(Object.assign(win, { document: { documentElement } }));
		fire();
		expect(posted.at(-1)?.params).toEqual({ width: 360, height: 211 });
		height = 90;
		fire();
		height = 0;
		fire();
		expect(posted.at(-1)?.params).toEqual({ width: 360, height: 90 });
		vi.unstubAllGlobals();
	});
});
