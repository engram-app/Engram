import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { AccountEndedError, accountSignal, endAccountWork } from "./account-work";
import { setActiveVaultId } from "./active-vault";
import { uploadAttachment } from "./attachment-transfer";
import { api, setTokenGetter } from "./client";
import { captureServerFeatures, resetServerFeatures } from "./server-features";

// Through the real client, down to `fetch`: every request that leaves the browser counts.
const PART = 8;
const row = { id: "a1", path: "big.bin" };
let token = "";
let sent: string[] = [];
let vaults: (string | null)[] = [];
/** Answers of the n-th request, if not the usual one. */
let answers: Record<number, () => Response> = {};
let onSend: (n: number) => void = () => undefined;

const json = (body: unknown, status = 200, headers = {}) =>
	new Response(JSON.stringify(body), { status, headers });
const signIn = (next: string) => {
	endAccountWork();
	token = next;
};

beforeEach(() => {
	token = "tokenA";
	sent = [];
	vaults = [];
	answers = {};
	onSend = () => undefined;
	setTokenGetter(async () => token || null);
	setActiveVaultId("vault-A");
	captureServerFeatures({
		features: { chunked_attachment_upload: true, attachment_part_size: PART },
	});
	vi.spyOn(globalThis, "fetch").mockImplementation(async (url, init) => {
		init?.signal?.throwIfAborted();
		const path = new URL(String(url), "http://x").pathname.replace("/api/", "");
		sent.push(`${new Headers(init?.headers).get("Authorization")} ${init?.method} ${path}`);
		vaults.push(new Headers(init?.headers).get("X-Vault-ID"));
		const n = sent.length;
		onSend(n);
		if (answers[n]) {
			return answers[n]();
		}
		if (path === "attachment-uploads") {
			return json({ upload_id: "u1", part_size: PART, part_count: 3 });
		}
		return json(path.endsWith("u1") ? { done: [] } : { attachment: row });
	});
});
afterEach(() => {
	vi.restoreAllMocks();
	resetServerFeatures();
	setActiveVaultId(null);
});

const run = (size = 3 * PART, opts = {}) =>
	uploadAttachment(new File([new Uint8Array(size)], "big.bin"), "big.bin", opts);
const asOther = () => sent.filter((r) => !r.startsWith("Bearer tokenA"));

describe.each([
	{ what: "a sign-out", next: "" },
	{ what: "another account", next: "tokenB" },
])("$what in the middle of an upload", ({ next }) => {
	it("before the first request", async () => {
		const upload = run(PART);
		signIn(next);
		await expect(upload).rejects.toBeInstanceOf(AccountEndedError);
		expect(sent).toEqual([]);
	});

	it.each([1, 2, 3, 4])("after request %i: the rest and the cleanup stay here", async (n) => {
		onSend = (count) => count === n && signIn(next);
		await expect(run()).rejects.toBeInstanceOf(AccountEndedError);
		expect(sent).toHaveLength(n);
		expect(asOther()).toEqual([]);
	});

	it("while a part waits to be sent again", async () => {
		answers[2] = () => json({ error: "down" }, 503, { "retry-after": "0" });
		onSend = (count) => count === 2 && setTimeout(() => signIn(next), 0);
		await expect(run()).rejects.toBeInstanceOf(AccountEndedError);
		expect(asOther()).toEqual([]);
	});

	it("while the cleanup of a failed upload waits to be sent again", async () => {
		answers[2] = () => json({ error: "no" }, 400);
		answers[3] = () => json({ error: "busy" }, 429, { "retry-after": "0" });
		onSend = (count) => count === 3 && signIn(next);
		await expect(run()).rejects.toBeInstanceOf(AccountEndedError);
		expect(sent.at(-1)).toContain("DELETE attachment-uploads/u1");
		expect(asOther()).toEqual([]);
	});
});

it.each([0, 1, 3, 4])(
	"a file sent in parts keeps its vault, switched after request %i",
	async (n) => {
		onSend = (count) => count === n && setActiveVaultId("vault-B");
		const upload = run();
		if (n === 0) {
			setActiveVaultId("vault-B");
		}
		await upload;
		expect(vaults).toEqual(Array.from({ length: 5 }, () => "vault-A"));
	},
);

it("a file picked before the change does not start after it", async () => {
	const signal = accountSignal();
	signIn("tokenB");
	await expect(run(PART, { signal })).rejects.toBeInstanceOf(AccountEndedError);
	expect(sent).toEqual([]);
	await run(PART);
	expect(sent).toHaveLength(1); // the new account's own upload works
});

it("a request whose token came from the next account is not sent", async () => {
	setTokenGetter(async () => {
		signIn("tokenB");
		return token;
	});
	await expect(api.post("/attachments")).rejects.toBeInstanceOf(AccountEndedError);
	expect(sent).toEqual([]);
});
