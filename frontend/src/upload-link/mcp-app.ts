// The view side of MCP Apps (`io.modelcontextprotocol/ui`, spec 2026-01-26)
// for the upload widget: JSON-RPC 2.0 over postMessage with the host that
// renders `ui://engram/upload` in an iframe. Only what the widget needs:
// `ui/initialize` (+ `ui/notifications/initialized`), the tool result that
// carries the link, `ui/open-link` for the fallback, what was saved
// (`ui/update-model-context`, `ui/message`) and a size hint. How a host says it
// takes those two (`hostCapabilities.updateModelContext`, `.message`) and the
// array form of `content` are not in the dated spec text; they are in the
// project's published types (ext-apps `src/spec.types.ts`), which hosts run.
//
// Messages go to `window.parent` with target origin "*": the host's sandbox
// origin differs per host and is not known in advance. So whatever is posted,
// the parent page can read: the link (from its own tool result) and, once
// files are saved, their names and folder, meant for its model. Never the
// session token or a file's content. Names are quoted and cleaned first
// (`quotedName`). Messages are accepted only from the parent.

import { isObject } from "../lib/is-object";

const PROTOCOL_VERSION = "2026-01-26";
const METHOD_NOT_FOUND = -32_601;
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
	/** Until when the link can be opened. */
	expiresAt?: string;
}

/** The tool's outcome: the link, "cancelled" when the tool made none, "agent"
 *  when the assistant uploads the file itself (nothing for the user to do), or
 *  null when this page is not inside a host. */
type HostOutcome = HostLink | "cancelled" | "agent" | null;

interface HostBridge {
	/** Resolves once the host sends the tool's outcome. */
	link: Promise<HostOutcome>;
	/** Opens `url` through the host, whose answer (it may ask the user) is
	 *  final; in a window only when the host does not open links. */
	openLink: (url: string) => void;
	/** The host takes `message`. */
	canMessage: () => boolean;
	/** Sends a chat message as the user; false when it was not sent. Only ever
	 *  on a click. */
	message: (text: string) => Promise<boolean>;
	/** Tells the model something for its next turn (replaces the last one),
	 *  where the host supports that. */
	updateContext: (text: string) => void;
	/** The tallest the host lets this box be, when it said. */
	maxHeight: () => number | undefined;
	dispose: () => void;
}

const field = (v: unknown, key: string): unknown => (isObject(v) ? Reflect.get(v, key) : undefined);

function str(v: unknown, key: string): string | undefined {
	const value = field(v, key);
	return typeof value === "string" ? value : undefined;
}

function num(v: unknown, key: string): number | undefined {
	const value = field(v, key);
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

/** The outcome in a `CallToolResult`. The host opens this box for every result
 *  of the tool, also one whose `source` says it is not for the user. */
function outcomeFromResult(result: unknown): Exclude<HostOutcome, null> {
	const forAgent =
		field(result, "isError") !== true &&
		str(field(result, "structuredContent"), "source") === "agent";
	return forAgent ? "agent" : (linkFromResult(result) ?? "cancelled");
}

interface Pending {
	resolve: (v: unknown) => void;
	reject: (e: Error) => void;
}

const openWindow = (win: Window, url: string) => {
	win.open(url, "_blank", "noopener,noreferrer");
};

/** `onContext` gets the host's context (theme, colors) at the start and on
 *  every change. */
function connectHost(
	win: Window = window,
	onContext: (context: unknown) => void = () => undefined,
): HostBridge {
	if (win.parent === win) {
		return {
			link: Promise.resolve(null),
			openLink: (url) => openWindow(win, url),
			canMessage: () => false,
			message: () => Promise.resolve(false),
			updateContext: () => undefined,
			maxHeight: () => undefined,
			dispose: () => undefined,
		};
	}

	let nextId = 1;
	const pending = new Map<number, Pending>();
	let capabilities: unknown;
	let maxHeight: number | undefined;
	let resolveLink: (link: HostOutcome) => void = () => undefined;
	const link = new Promise<HostOutcome>((resolve) => {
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

	/** A host's context, whole or only what changed. */
	const takeContext = (context: unknown) => {
		const box = field(context, "containerDimensions");
		if (isObject(box)) {
			maxHeight = num(box, "maxHeight") ?? num(box, "height");
		}
		onContext(context);
	};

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
		if (method !== undefined && (typeof id === "number" || typeof id === "string")) {
			post(
				method === "ping" || method === "ui/resource-teardown"
					? { id, result: {} }
					: { id, error: { code: METHOD_NOT_FOUND, message: "Method not found" } },
			);
		} else if (method === "ui/notifications/tool-result") {
			resolveLink(outcomeFromResult(Reflect.get(msg, "params")));
		} else if (method === "ui/notifications/tool-cancelled") {
			resolveLink("cancelled");
		} else if (method === "ui/notifications/host-context-changed") {
			takeContext(Reflect.get(msg, "params"));
		}
	};
	win.addEventListener("message", onMessage);

	request("ui/initialize", {
		protocolVersion: PROTOCOL_VERSION,
		appInfo: { name: "engram-upload", version: "1" },
		appCapabilities: {},
	}).then(
		(result) => {
			capabilities = field(result, "hostCapabilities");
			takeContext(field(result, "hostContext"));
			post({ method: "ui/notifications/initialized", params: {} });
		},
		// A host that refuses initialize still may send the result; the
		// widget then waits, and its link stays the way out.
		() => undefined,
	);

	const can = (capability: string) => isObject(field(capabilities, capability));
	const text = (value: string) => [{ type: "text", text: value }];

	return {
		link,
		openLink(url) {
			if (can("openLinks")) {
				// Declined or failed: the host has told the user.
				request("ui/open-link", { url }).catch(() => undefined);
			} else {
				openWindow(win, url);
			}
		},
		canMessage: () => can("message"),
		message: (value) =>
			can("message")
				? request("ui/message", { role: "user", content: text(value) }).then(
						(result) => field(result, "isError") !== true,
						() => false,
					)
				: Promise.resolve(false),
		updateContext(value) {
			if (can("updateModelContext")) {
				// Refused: the user can still tell the assistant.
				request("ui/update-model-context", { content: text(value) }).catch(() => undefined);
			}
		},
		maxHeight: () => maxHeight,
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
		if (height === 0) {
			return;
		}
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

export type { HostBridge, HostLink, HostOutcome };
export { connectHost, linkFromResult, reportSize };
