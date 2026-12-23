import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { STORAGE_PROBE_TIMEOUT_MS } from "@/api/attachment-transfer";
import { setApiBase } from "@/api/base";
import { remoteLog, rlog } from "@/observability/remote-log";
import type { HostBridge, HostLink, HostOutcome } from "./mcp-app";
import { UploadWidget } from "./widget";

// The served probe URL: presigned URLs are path style, so the bucket root.
const STORE = "https://s3.us-east-1.amazonaws.com/engram-bucket/";
const LINK: HostLink = { token: "eup_tok", url: "https://app.engram.page/upload#eup_tok" };

const session = {
	session_token: "eul_x",
	vault: { id: "v1", name: "Notes" },
	owner_hint: "t***@example.com",
	folder: "inbox",
	max_files: 5,
	max_bytes: 1000,
	used_files: 0,
	used_bytes: 0,
	formats: [2],
	part_size: 8_388_608,
	session_expires_at: "2026-12-18T20:00:00Z",
};

function host(
	link: HostOutcome = LINK,
	more: Partial<HostBridge> = {},
): HostBridge {
	return {
		link: Promise.resolve(link),
		openLink: vi.fn(),
		canMessage: () => false,
		message: vi.fn(() => Promise.resolve(true)),
		updateContext: vi.fn(),
		maxHeight: () => undefined,
		dispose: vi.fn(),
		...more,
	};
}

const file = () => new File(["hi"], "a.txt", { type: "text/plain" });

async function choose() {
	const input = await screen.findByLabelText("Choose files");
	fireEvent.change(input, { target: { files: [file()] } });
}

afterEach(() => {
	localStorage.clear();
	setApiBase("");
	vi.unstubAllGlobals();
});

describe("UploadWidget", () => {
	it("shows the picker and the plain link, and redeems nothing before a file is chosen", async () => {
		const fetchMock = vi.fn();
		vi.stubGlobal("fetch", fetchMock);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} />);
		await screen.findByLabelText("Choose files");
		expect(screen.getByRole("link", { name: "Open upload page" }).getAttribute("href")).toBe(
			LINK.url,
		);
		expect(fetchMock).not.toHaveBeenCalled();
	});

	it("says what the link allows from the host's result, before it is redeemed", async () => {
		const link = { ...LINK, folder: "a/b", maxFiles: 3, maxBytes: 1024 };
		render(<UploadWidget host={host(link)} loadCore={() => Promise.resolve()} />);
		await screen.findByText("Saves to a / b");
		expect(screen.getByText("3 files and 1 kB left")).toBeTruthy();
	});

	it("ready: only the zone, the button, one line and the link", async () => {
		const link = { ...LINK, folder: "a/b", maxFiles: 50, maxBytes: 1024 };
		render(<UploadWidget host={host(link)} loadCore={() => Promise.resolve()} />);
		await screen.findByText("Saves to a / b");
		expect(screen.getByRole("main").textContent?.replaceAll("\u00a0", " ")).toBe(
			"Upload files to EngramDrop files hereChoose filesSaves to a / bOpen upload page",
		);
		expect(screen.getByRole("heading").className).toBe("sr-only");
		expect(document.querySelector("dl")).toBe(null);
	});

	const redeemed = (answer: () => Response) =>
		vi.stubGlobal(
			"fetch",
			vi.fn(async (url: string) =>
				url.includes("/upload-links/redeem") ? answer() : new Response("{}", { status: 422 }),
			),
		);
	const show = (h: HostBridge) =>
		render(<UploadWidget host={h} loadCore={() => Promise.resolve()} />);

	it("a cancelled tool call ends the wait", async () => {
		show(host("cancelled"));
		expect((await screen.findByRole("alert")).textContent).toBe(
			"No upload box was made. Ask again.",
		);
	});

	it("shows nothing when the assistant uploads the file itself", async () => {
		const { container } = render(<UploadWidget host={host("agent")} />);
		await waitFor(() => expect(container.textContent).toBe(""));
		expect(screen.queryByRole("alert")).toBe(null);
		// Something with a height must stay, or the host is never told to shrink.
		expect(container.childElementCount).toBe(1);
	});

	it("a host that sends no result for long: says what to do, and a late link still opens", async () => {
		vi.useFakeTimers({ shouldAdvanceTime: true });
		try {
			let send: (link: HostLink) => void = () => undefined;
			const link = new Promise<HostLink>((resolve) => {
				send = resolve;
			});
			show(host(LINK, { link }));
			expect(screen.getByRole("status").textContent).toBe("Waiting for your upload link...");
			await act(() => vi.advanceTimersByTimeAsync(30_000));
			expect(screen.getByRole("status").textContent).toBe(
				"Still waiting for your upload link. If none comes, ask the assistant again.",
			);
			send(LINK);
			await screen.findByRole("button", { name: "Choose files" });
		} finally {
			vi.useRealTimers();
		}
	});

	it("a box opened after its link expired says so", async () => {
		show(host({ ...LINK, expiresAt: "2020-01-01T00:00:00Z" }));
		expect((await screen.findByRole("alert")).textContent).toBe(
			"This upload link has expired. Ask for a new one.",
		);
		expect(screen.queryByLabelText("Choose files")).toBe(null);
	});

	it("a reopened box says its link was used, not a fresh drop zone", async () => {
		redeemed(() => new Response(JSON.stringify(session), { status: 200 }));
		const { unmount } = show(host());
		await choose();
		await screen.findByText(/saved to inbox$/u);
		unmount();
		show(host());
		expect((await screen.findByRole("alert")).textContent).toBe(
			"This upload link was already used. 0 files were saved.",
		);
		expect(screen.queryByLabelText("Choose files")).toBe(null);
	});

	it("too many tries: says to wait and keeps the link unspent", async () => {
		redeemed(() => new Response("{}", { status: 429 }));
		show(host());
		await choose();
		expect((await screen.findByRole("alert")).textContent).toBe(
			"Too many tries. Wait a minute and try again.",
		);
		expect(screen.getByLabelText("Choose files")).toBeTruthy();
		expect(localStorage.length).toBe(0);
	});

	it("moves focus to the new content when the focused button goes away", async () => {
		redeemed(() => new Response("{}", { status: 410 }));
		show(host());
		const button = await screen.findByRole("button", { name: "Choose files" });
		button.focus();
		await choose();
		await screen.findByRole("heading", { name: "Link unavailable" });
		await waitFor(() => expect(document.activeElement).toBe(screen.getByRole("main")));
	});

	it("does not take focus when it only loads", async () => {
		show(host());
		await screen.findByRole("button", { name: "Choose files" });
		expect(document.activeElement).toBe(document.body);
	});

	it("the link opens through the host when it can", async () => {
		const h = host();
		render(<UploadWidget host={h} loadCore={() => Promise.resolve()} />);
		fireEvent.click(await screen.findByRole("link", { name: "Open upload page" }));
		expect(h.openLink).toHaveBeenCalledWith(LINK.url);
	});

	it("WASM blocked: shows the plain link and never spends the token", async () => {
		const fetchMock = vi.fn();
		vi.stubGlobal("fetch", fetchMock);
		render(<UploadWidget host={host()} loadCore={() => Promise.reject(new Error("no wasm"))} />);
		await choose();
		await screen.findByRole("alert");
		expect(screen.getByRole("link", { name: "Open upload page" }).getAttribute("href")).toBe(
			LINK.url,
		);
		expect(fetchMock).not.toHaveBeenCalled();
	});

	it("CORS or network failure on redeem: shows the plain link", async () => {
		vi.stubGlobal(
			"fetch",
			vi.fn(() => Promise.reject(new TypeError("Failed to fetch"))),
		);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} />);
		await choose();
		await screen.findByRole("alert");
		expect(screen.getByRole("link", { name: "Open upload page" })).toBeTruthy();
	});

	it("storage CORS blocked: shows the plain link and never spends the token", async () => {
		const fetchMock = vi.fn((url: string) =>
			url.startsWith(STORE)
				? Promise.reject(new TypeError("Failed to fetch"))
				: Promise.resolve(new Response(JSON.stringify(session), { status: 200 })),
		);
		vi.stubGlobal("fetch", fetchMock);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} storageProbe={STORE} />);
		await choose();
		await screen.findByRole("alert");
		expect(screen.getByRole("link", { name: "Open upload page" }).getAttribute("href")).toBe(
			LINK.url,
		);
		expect(fetchMock.mock.calls.some(([url]) => url.includes("/upload-links/redeem"))).toBe(false);
	});

	it("storage probe hangs: falls back within the probe timeout, token unspent", async () => {
		vi.useFakeTimers({ shouldAdvanceTime: true });
		try {
			// A black-holed connection: no answer until the request is aborted.
			const fetchMock = vi.fn(
				(url: string, init?: RequestInit) =>
					new Promise<Response>((_resolve, reject) => {
						if (!url.startsWith(STORE)) {
							reject(new Error(`unexpected fetch ${url}`));
						}
						init?.signal?.addEventListener("abort", () => reject(init.signal?.reason));
					}),
			);
			vi.stubGlobal("fetch", fetchMock);
			render(
				<UploadWidget host={host()} loadCore={() => Promise.resolve()} storageProbe={STORE} />,
			);
			await choose();
			await waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(1));
			expect(fetchMock.mock.calls[0]?.[0]).toBe(STORE);
			await vi.advanceTimersByTimeAsync(STORAGE_PROBE_TIMEOUT_MS);
			await screen.findByRole("alert");
			expect(fetchMock).toHaveBeenCalledTimes(1);
		} finally {
			vi.useRealTimers();
		}
	});

	it("probes the store with a part PUT's shape before it redeems", async () => {
		// The redeem answers 410 so the test stops there, before the uploader.
		const fetchMock = vi.fn(async (url: string) =>
			url.startsWith(STORE)
				? new Response("<Error><Code>AccessDenied</Code></Error>", { status: 403 })
				: new Response('{"error":"link_unavailable"}', { status: 410 }),
		);
		vi.stubGlobal("fetch", fetchMock);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} storageProbe={STORE} />);
		await choose();
		await screen.findByRole("heading", { name: "Link unavailable" });
		const [probeUrl, probe] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
		expect(probeUrl).toBe(STORE);
		expect(probe).toMatchObject({ method: "PUT", credentials: "omit" });
		expect(Object.keys(probe.headers ?? {})).toEqual(["x-amz-checksum-sha256"]);
		expect(fetchMock.mock.calls[1]?.[0]).toContain("/upload-links/redeem");
		expect(fetchMock).toHaveBeenCalledTimes(2);
	});

	it("a used link: says so, with no dead link to open", async () => {
		vi.stubGlobal(
			"fetch",
			vi.fn(async () => new Response('{"error":"link_unavailable"}', { status: 410 })),
		);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} />);
		await choose();
		await waitFor(() =>
			expect(screen.getByRole("alert").textContent).toBe(
				"This link was already used or has expired. Ask the assistant for a new one.",
			),
		);
		expect(screen.queryByRole("link")).toBe(null);
	});

	it("redeems with the host's token on the first file, then shows the shared uploader", async () => {
		const fetchMock = vi.fn(async (url: string, init: RequestInit) => {
			if (!url.includes("/upload-links/redeem")) {
				return new Response("{}", { status: 503 });
			}
			expect(JSON.parse(String(init.body))).toEqual({ token: "eup_tok" });
			return new Response(JSON.stringify(session), { status: 200 });
		});
		vi.stubGlobal("fetch", fetchMock);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} />);
		await choose();
		await screen.findByText(/files? saved to inbox$/u);
		expect(fetchMock.mock.calls[0]?.[0]).toContain("/upload-links/redeem");
	});

	it("outside a host: says the link is unavailable", async () => {
		render(<UploadWidget host={host(null)} loadCore={() => Promise.resolve()} />);
		await screen.findByRole("heading", { name: "Link unavailable" });
	});

	it("an empty FileList switches the picker to single-file mode without redeeming", async () => {
		const fetchMock = vi.fn();
		vi.stubGlobal("fetch", fetchMock);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} />);
		const input = (await screen.findByLabelText("Choose files")) as HTMLInputElement;
		expect(input.multiple).toBe(true);
		fireEvent.change(input, { target: { files: [] } });
		expect(input.multiple).toBe(false);
		expect(screen.getByText(/one at a time/u)).toBeTruthy();
		expect(fetchMock).not.toHaveBeenCalled();
	});

	it("single-file mode carries into the shared uploader after the first file", async () => {
		vi.stubGlobal(
			"fetch",
			vi.fn(async () => new Response(JSON.stringify(session), { status: 200 })),
		);
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} />);
		const first = await screen.findByLabelText("Choose files");
		fireEvent.change(first, { target: { files: [] } });
		await choose();
		await screen.findByText(/files? saved to inbox$/u);
		const next = screen.queryByLabelText("Choose files") as HTMLInputElement;
		expect(next.multiple).toBe(false);
	});

	// The served base already ends in /api (ApiUrl.client_base/0), #3120.
	it("ships widget logs with the session token, never to a doubled /api path", async () => {
		const fetchMock = vi.fn(async (url: string, _init?: RequestInit) =>
			url.endsWith("/upload-links/redeem")
				? new Response(JSON.stringify(session), { status: 200 })
				: new Response("{}", { status: 503 }),
		);
		vi.stubGlobal("fetch", fetchMock);
		setApiBase("https://engram.example/api");
		render(<UploadWidget host={host()} loadCore={() => Promise.resolve()} />);
		await choose();
		await screen.findByText(/files? saved to inbox$/u);
		rlog().warn("upload", "boom");
		await remoteLog.flush();

		const urls = fetchMock.mock.calls.map(([url]) => url);
		expect(urls.filter((url) => url.includes("/api/api/"))).toEqual([]);
		const logs = fetchMock.mock.calls.find(([url]) => url.endsWith("/logs"));
		expect(logs?.[0]).toBe("https://engram.example/api/logs");
		expect(logs?.[1]?.headers).toMatchObject({
			Authorization: "Bearer eul_x",
			"X-Vault-ID": "v1",
		});
	});
});
