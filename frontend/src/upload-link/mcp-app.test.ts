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
		};
		expect(linkFromResult({ structuredContent })).toMatchObject({
			folder: "inbox",
			maxFiles: 5,
			maxBytes: 9,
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

	it("openLink asks the host, and rejects on a host error so the caller can fall back", async () => {
		const { win, posted, send } = fakeHost();
		const host = connectHost(win);
		const opening = host.openLink(URL_WITH_TOKEN);
		const req = posted.find((m) => m.method === "ui/open-link");
		expect(req?.params).toEqual({ url: URL_WITH_TOKEN });
		send({ jsonrpc: "2.0", id: req?.id, error: { code: -32_601, message: "no" } });
		await expect(opening).rejects.toThrow();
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
