// The view side of MCP Apps (`io.modelcontextprotocol/ui`, spec 2026-01-26)
// for the upload widget: JSON-RPC 2.0 over postMessage with the host that
// renders `ui://engram/upload` in an iframe. Only what the widget needs:
// `ui/initialize` (+ `ui/notifications/initialized`), the tool result that
// carries the link, `ui/open-link` for the fallback and a size hint.
//
// Messages go to `window.parent` with target origin "*": the host's sandbox
// origin differs per host and is not known in advance. Nothing posted is a
// secret the parent does not already hold (the one-time link came from the
// parent's own tool result). Messages are accepted only from the parent.

import { isObject } from "../lib/is-object";

const PROTOCOL_VERSION = "2026-01-26";
const OPEN_LINK_TIMEOUT_MS = 3000;
const LINK_META = "engram.page/upload_link";

/** The upload link the host handed over in `create_upload_link`'s result. */
interface HostLink {
	/** The single-use link token, redeemed on the first file drop. */
	token: string;
	/** The plain /upload link (same token), the fallback for any failure. */
	url: string;
	/** What the link allows, when the host passed it on (display only). */
	folder?: string;
	maxFiles?: number;
	maxBytes?: number;
	expiresAt?: string;
}

interface HostBridge {
	/** Resolves with the link once the host sends the tool result; null when
	 *  this page is not inside a host at all. */
	link: Promise<HostLink | null>;
	/** Ask the host to open `url` (hosts often block a plain navigation from
	 *  the sandbox). Rejects when the host refuses or does not answer. */
	openLink: (url: string) => Promise<void>;
	dispose: () => void;
}

function str(v: unknown, key: string): string | undefined {
	const value: unknown = isObject(v) ? Reflect.get(v, key) : undefined;
	return typeof value === "string" ? value : undefined;
}

function num(v: unknown, key: string): number | undefined {
	const value: unknown = isObject(v) ? Reflect.get(v, key) : undefined;
	return typeof value === "number" ? value : undefined;
}

/** The link in a `CallToolResult`: the token from `_meta` (meant for the
 *  view), else from the url fragment, for a host that drops `_meta`. */
function linkFromResult(result: unknown): HostLink | null {
	if (!isObject(result) || Reflect.get(result, "isError") === true) {
		return null;
	}
	const content: unknown = Reflect.get(result, "structuredContent");
	const url = str(content, "url");
	if (!url) {
		return null;
	}
	const token = str(Reflect.get(result, "_meta"), LINK_META) ?? url.split("#")[1] ?? "";
	return token
		? {
				token,
				url,
				folder: str(content, "folder"),
				maxFiles: num(content, "max_files"),
				maxBytes: num(content, "max_bytes"),
				expiresAt: str(content, "expires_at"),
			}
		: null;
}

interface Pending {
	resolve: (v: unknown) => void;
	reject: (e: Error) => void;
}

/** `onContext` gets the host's context (theme, colors) at the start and on
 *  every change. */
function connectHost(
	win: Window = window,
	onContext: (context: unknown) => void = () => undefined,
): HostBridge {
	if (win.parent === win) {
		return {
			link: Promise.resolve(null),
			openLink: () => Promise.reject(new Error("no host")),
			dispose: () => undefined,
		};
	}

	let nextId = 1;
	const pending = new Map<number, Pending>();
	let resolveLink: (link: HostLink | null) => void = () => undefined;
	const link = new Promise<HostLink | null>((resolve) => {
		resolveLink = resolve;
	});

	const post = (msg: Record<string, unknown>) =>
		win.parent.postMessage({ jsonrpc: "2.0", ...msg }, "*");

	const request = (method: string, params: Record<string, unknown>) =>
		new Promise<unknown>((resolve, reject) => {
			const id = nextId++;
			pending.set(id, { resolve, reject });
			post({ id, method, params });
		});

	const onMessage = (e: MessageEvent) => {
		if (e.source !== win.parent || !isObject(e.data) || Reflect.get(e.data, "jsonrpc") !== "2.0") {
			return;
		}
		const msg: object = e.data;
		const id: unknown = Reflect.get(msg, "id");
		const method = str(msg, "method");
		if (typeof id === "number" && method === undefined) {
			const waiter = pending.get(id);
			pending.delete(id);
			const error: unknown = Reflect.get(msg, "error");
			if (error === undefined) {
				waiter?.resolve(Reflect.get(msg, "result"));
			} else {
				waiter?.reject(new Error(str(error, "message") ?? "host error"));
			}
			return;
		}
		if (method === "ui/notifications/tool-result") {
			const found = linkFromResult(Reflect.get(msg, "params"));
			if (found) {
				resolveLink(found);
			}
		} else if (method === "ui/notifications/host-context-changed") {
			onContext(Reflect.get(msg, "params"));
		}
	};
	win.addEventListener("message", onMessage);

	request("ui/initialize", {
		protocolVersion: PROTOCOL_VERSION,
		appInfo: { name: "engram-upload", version: "1" },
		appCapabilities: {},
	}).then(
		(result) => {
			onContext(isObject(result) ? Reflect.get(result, "hostContext") : undefined);
			post({ method: "ui/notifications/initialized", params: {} });
		},
		// A host that refuses initialize still may send the result; the
		// widget then waits, and its link stays the way out.
		() => undefined,
	);

	const openLink = (url: string) =>
		new Promise<void>((resolve, reject) => {
			const timer = setTimeout(
				() => reject(new Error("open-link timed out")),
				OPEN_LINK_TIMEOUT_MS,
			);
			request("ui/open-link", { url }).then(
				(result) => {
					clearTimeout(timer);
					if (isObject(result) && Reflect.get(result, "isError") === true) {
						reject(new Error("host refused open-link"));
					} else {
						resolve();
					}
				},
				(e: Error) => {
					clearTimeout(timer);
					reject(e);
				},
			);
		});

	return {
		link,
		openLink,
		dispose: () => win.removeEventListener("message", onMessage),
	};
}

/** Tell the host how tall the content is, so it can size the iframe. */
function reportSize(win: Window = window): () => void {
	if (win.parent === win || typeof ResizeObserver !== "function") {
		return () => undefined;
	}
	const el = win.document.documentElement;
	const observer = new ResizeObserver(() => {
		// The element's own height: scrollHeight is never less than the frame, so
		// a box the host already grew could not shrink again.
		const height = Math.ceil(el.getBoundingClientRect().height);
		win.parent.postMessage(
			{
				jsonrpc: "2.0",
				method: "ui/notifications/size-changed",
				params: { width: el.scrollWidth, height },
			},
			"*",
		);
	});
	observer.observe(el);
	return () => observer.disconnect();
}

export type { HostBridge, HostLink };
export { connectHost, linkFromResult, reportSize };
