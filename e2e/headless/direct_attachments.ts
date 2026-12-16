// e2e/headless/direct_attachments.ts
//
// Direct-to-S3 attachments driven by the REAL plugin client (Engram #2896,
// spec docs/superpowers/specs/2026-12-09-direct-s3-attachments.md): the
// plugin's own EngramApi, its attachment transfer code and its committed wasm
// core (engram_core), with Obsidian's requestUrl backed by real fetch. Where
// test_111 proves the server with an independent Python sealer, this proves
// the shipped client against the real server and S3:
//
//   1. a small file and a file over 11 MB upload through the direct path
//      (S3 part PUTs seen, no `POST /attachments`, no chunked parts route);
//   2. both round-trip byte for byte (SHA-256) through download-targets and
//      ranged S3 GETs, opened by the plugin, after the read-back verify;
//   3. S3 enforces what the URL signs, using the plugin's own presigned part
//      URL: one byte longer is refused 403, same length with a flipped byte
//      is refused 400 BadDigest. The honest PUT then succeeds.
//
// Staging (or a local stack) only. Uses the staging validation API key
// (engram-workspace docs/context/staging-test-api-key.md): writes only under
// zz-validation/<run-id>/ and deletes it at the end, pass or fail.
//
// Run:
//   ENGRAM_PLUGIN_SRC=<plugin worktree> \
//     bun --preload ./e2e/headless/preload.ts ./e2e/headless/direct_attachments.ts
// Env: ENGRAM_API_URL (default https://staging.engram.page/api),
//   ENGRAM_API_KEY_FILE (default ~/.config/engram/staging-api-key),
//   ENGRAM_VAULT_ID (default the validation key's "My Vault").
// Exit 0 = every check passed.

import { createHash, randomUUID } from "node:crypto";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

// Manual staging test: skip cleanly (exit 0) when the plugin build, its wasm
// core or the validation key is absent, instead of failing as a setup error.
function skip(why: string): never {
	console.log(`[direct-s3] SKIP  ${why}`);
	process.exit(0);
}
const PLUGIN_SRC = process.env.ENGRAM_PLUGIN_SRC ?? skip("ENGRAM_PLUGIN_SRC unset");
const API_URL = (
	process.env.ENGRAM_API_URL ?? "https://staging.engram.page/api"
).replace(/\/+$/, "");
const KEY_FILE =
	process.env.ENGRAM_API_KEY_FILE ??
	path.join(os.homedir(), ".config/engram/staging-api-key");
const VAULT_ID =
	process.env.ENGRAM_VAULT_ID ?? "81eedf6f-3ce0-402b-8833-c3c8aab3967f";
const ALLOWED_HOSTS = new Set([
	"staging.engram.page",
	"localhost",
	"127.0.0.1",
]);
const RUN = `zz-validation/direct-s3-plugin-${new Date().toISOString().slice(0, 10)}-${randomUUID().slice(0, 8)}`;

// biome-ignore lint/suspicious/noExplicitAny: cross-repo dynamic import, no shared types.
function imp(rel: string): Promise<any> {
	return import(path.join(PLUGIN_SRC, rel));
}

/** Presigned URLs are bearer secrets: only the host and the API route are
 *  ever printed. */
function where(url: string): string {
	const u = new URL(url);
	return u.host === new URL(API_URL).host
		? u.pathname.replace(/[0-9a-f-]{36}/g, ":id")
		: `storage:${u.host}`;
}

/** Error text can embed a presigned URL (fetch failures do): strip every URL. */
const redact = (m: string) => m.replace(/https?:\/\/\S+/g, "<url>");

const sha256 = (b: ArrayBuffer | Uint8Array) =>
	createHash("sha256").update(new Uint8Array(b)).digest("hex");

interface Seen {
	method: string;
	where: string;
	status: number;
	range?: string;
	/** A server `?raw=1` read (`where` drops the query string). */
	raw?: boolean;
}
const seen: Seen[] = [];

/** One tamper pair, armed per upload: runs on the next S3 part PUT, before
 *  the plugin's honest PUT goes out with the same presigned URL. */
let tamperNext = false;
const tamper: { longer?: string; flipped?: string } = {};

async function s3Code(res: Response): Promise<string> {
	const text = await res.text();
	return `${res.status} ${/<Code>([^<]+)<\/Code>/.exec(text)?.[1] ?? ""}`.trim();
}

/** Obsidian's requestUrl over real fetch: binary bodies and responses, and
 *  the throw-on-4xx contract unless `throw: false`. */
async function requestUrl(opts: {
	url: string;
	method?: string;
	headers?: Record<string, string>;
	body?: string | ArrayBuffer;
	throw?: boolean;
}): Promise<unknown> {
	const method = opts.method ?? "GET";
	const storage = where(opts.url).startsWith("storage:");
	if (
		storage &&
		method === "PUT" &&
		tamperNext &&
		opts.body instanceof ArrayBuffer
	) {
		tamperNext = false;
		const sum = opts.headers?.["x-amz-checksum-sha256"] ?? "";
		const longer = new Uint8Array(opts.body.byteLength + 1);
		longer.set(new Uint8Array(opts.body));
		tamper.longer = await s3Code(
			await fetch(opts.url, { method, headers: opts.headers, body: longer }),
		);
		const flipped = new Uint8Array(opts.body.slice(0));
		flipped[flipped.length - 1] ^= 1;
		tamper.flipped = await s3Code(
			await fetch(opts.url, {
				method,
				headers: { "x-amz-checksum-sha256": sum },
				body: flipped,
			}),
		);
	}
	const res = await fetch(opts.url, {
		method,
		headers: opts.headers,
		body: opts.body,
	});
	const buf = await res.arrayBuffer();
	if (!MATRIX) seen.push({
		method,
		where: where(opts.url),
		status: res.status,
		range: opts.headers?.Range,
	});
	const text = new TextDecoder().decode(buf);
	let json: unknown;
	try {
		json = text ? JSON.parse(text) : undefined;
	} catch {
		json = undefined;
	}
	const headers: Record<string, string> = {};
	res.headers.forEach((v, k) => {
		headers[k] = v;
	});
	if (res.status >= 400 && opts.throw !== false) {
		throw Object.assign(new Error(`request failed: ${res.status}`), {
			status: res.status,
			headers,
			text,
		});
	}
	return { status: res.status, json, text, arrayBuffer: buf, headers };
}

function random(n: number): ArrayBuffer {
	const out = new Uint8Array(n);
	for (let i = 0; i < n; i += 65536)
		crypto.getRandomValues(out.subarray(i, i + 65536));
	return out.buffer;
}

const results: { name: string; ok: boolean; detail: string }[] = [];
function check(name: string, ok: boolean, detail: string): void {
	results.push({ name, ok, detail });
	console.log(`[direct-s3] ${ok ? "PASS" : "FAIL"}  ${name}  ${detail}`);
}

async function main(): Promise<void> {
	const host = new URL(API_URL).hostname;
	if (!ALLOWED_HOSTS.has(host))
		throw new Error(`refusing ${host}: staging or local only`);
	if (!fs.existsSync(KEY_FILE)) skip(`no validation key at ${KEY_FILE}`);
	if (!fs.existsSync(path.join(PLUGIN_SRC, "wasm/engram_core.wasm")))
		skip("plugin build has no wasm/engram_core.wasm");
	const key = fs.readFileSync(KEY_FILE, "utf8").trim();

	const obs = await import("obsidian");
	(
		obs as unknown as { setRequestUrlHandler: (fn: typeof requestUrl) => void }
	).setRequestUrlHandler(requestUrl);
	const { loadWasmCore } = await imp("src/wasm-core.ts");
	await loadWasmCore(
		new Uint8Array(
			fs.readFileSync(path.join(PLUGIN_SRC, "wasm/engram_core.wasm")),
		),
	);
	// As main.ts does at load: every plugin request reports its version, which
	// is also what keeps a plugin's API-key sync off the interactions budget.
	const { setPluginVersion } = await imp("src/plugin-version.ts");
	setPluginVersion(
		JSON.parse(fs.readFileSync(path.join(PLUGIN_SRC, "manifest.json"), "utf8"))
			.version,
	);
	const { EngramApi } = await imp("src/api.ts");
	const api = new EngramApi(API_URL, key);
	api.setVaultId(VAULT_ID);
	// What the join reply advertises on staging (direct_attachments on).
	api.setRawAttachmentUpload(true);
	api.setRawAttachmentDownload(true);
	api.setChunkedAttachmentUpload(true);
	api.setDirectAttachments(true);
	console.log(`[direct-s3] api=${API_URL} folder=${RUN}`);

	const files = [
		{ name: "small.bin", bytes: random(200 * 1024) },
		{ name: "big.bin", bytes: random(12 * 1024 * 1024 + 4321) },
	];
	const pushed: string[] = [];
	try {
		for (const f of files) {
			const p = `${RUN}/${f.name}`;
			const from = seen.length;
			tamperNext = f.name === "big.bin";
			pushed.push(p); // before the push: a mid-upload failure is still cleaned
			const resp = await api.pushAttachment(
				p,
				() => "",
				"application/octet-stream",
				1_765_000_000,
				f.bytes,
			);
			const calls = seen.slice(from);
			const puts = calls.filter(
				(c) => c.method === "PUT" && c.where.startsWith("storage:"),
			);
			const server = calls.filter(
				(c) => c.where === "/api/attachments" || c.where.includes("/parts/"),
			);
			check(
				`${f.name} (${f.bytes.byteLength} B) uploads direct`,
				puts.length ===
					Math.max(1, Math.ceil(f.bytes.byteLength / (8 << 20))) &&
					puts.every((c) => c.status === 200) &&
					server.length === 0 &&
					typeof resp?.attachment?.content_hash === "string",
				`part PUTs=${puts.map((c) => c.status).join(",")} server-route calls=${server.length}`,
			);
		}

		check(
			"S3 refuses a part one byte longer than signed (plugin's own URL)",
			/^403 \S+/.test(tamper.longer ?? ""),
			`got ${tamper.longer}`,
		);
		check(
			"S3 refuses a same-length part whose SHA-256 differs from the signed checksum",
			tamper.flipped === "400 BadDigest",
			`got ${tamper.flipped}`,
		);

		for (const f of files) {
			const p = `${RUN}/${f.name}`;
			const from = seen.length;
			const deadline = Date.now() + 180_000;
			let got: { bytes?: ArrayBuffer } | undefined;
			let last = "";
			while (Date.now() < deadline) {
				try {
					got = await api.getAttachment(p);
					break;
				} catch (e) {
					last = `status=${(e as { status?: number }).status ?? "none"}`;
					// 503 verify_pending until the read-back job commits its verdict.
					await new Promise((r) => setTimeout(r, 3000));
				}
			}
			const calls = seen.slice(from);
			const gets = calls.filter(
				(c) =>
					c.method === "GET" &&
					c.where.startsWith("storage:") &&
					c.status === 206,
			);
			const raw = calls.filter(
				(c) => c.method === "GET" && c.where.startsWith("/api/attachments/"),
			);
			check(
				`${f.name} round-trips byte for byte via download-targets`,
				got?.bytes !== undefined &&
					sha256(got.bytes) === sha256(f.bytes) &&
					gets.length > 0 &&
					raw.length === 0,
				`sha256 ${got?.bytes ? (sha256(got.bytes) === sha256(f.bytes) ? "match" : "MISMATCH") : `none (${last})`}, ranged GETs=${gets.length}, ?raw=1 GETs=${raw.length}`,
			);
		}
	} finally {
		let cleaned = true;
		for (const p of pushed) {
			try {
				await api.deleteAttachment(p, VAULT_ID);
			} catch {
				cleaned = false;
			}
		}
		console.log(
			`[direct-s3] cleanup ${cleaned ? "ok" : `FAILED, remove ${RUN} by hand`}`,
		);
		check("cleanup of zz-validation run folder", cleaned, RUN);
	}
}

// ── Format v3 staging matrix (DIRECT_S3_MATRIX=1) ────────────────────
//
// Spec docs/superpowers/specs/2026-12-16-attachments-v3-compression.md
// section 9. Per client (the plugin at ENGRAM_PLUGIN_SRC and, with
// ENGRAM_WEB_SRC, the web app's own attachment-transfer.ts) and per case
// (0 B, 1 KB text, 3 MiB text, exactly 8 MiB, 8 MiB + 1, 20 MiB text plus
// random, 10 MiB random): upload direct, read the row's stored format and
// sealed size and wait for the read-back verify (backend rpc over
// E2E_RPC_SSH, default the FastRaid host), download through the client's
// ranged GETs and through `?raw=1`, through an older v2-only plugin
// (ENGRAM_PLUGIN_V2_SRC, e.g. the latest release) too, overwrite during a
// download (3 MiB and 20 MiB cases: the pinned version must finish), rename
// then download, delete. Ends with a markdown table; MATRIX_OUT=<file> also
// writes the rows as JSON. The clients seal what the server advertises:
// `UserChannel.features/1` for an API-key socket, read over the same rpc.

const MATRIX = process.env.DIRECT_S3_MATRIX === "1";
const WEB_SRC = process.env.ENGRAM_WEB_SRC;
const V2_PLUGIN_SRC = process.env.ENGRAM_PLUGIN_V2_SRC;
const RPC_SSH = process.env.E2E_RPC_SSH ?? "root@10.0.20.214";
const RPC_CONTAINER = process.env.CI_ENGRAM_CONTAINER ?? "engram-saas";
const MIB = 1 << 20;

const q = (s: string) => `'${s.replace(/'/g, `'"'"'`)}'`;

/** Evaluate `expr` on the backend; returns its value JSON-decoded. */
function rpc(expr: string): unknown {
	const argv = ["docker", "exec", "-i", RPC_CONTAINER, "/app/bin/engram", "rpc"];
	const cmd = `${argv.join(" ")} ${q(`IO.puts("RESULT=" <> Jason.encode!(${expr}))`)}`;
	const out = Bun.spawnSync(["ssh", "-o", "BatchMode=yes", RPC_SSH, cmd], {
		stdout: "pipe",
		stderr: "pipe",
	});
	const m = /^RESULT=(.*)$/m.exec(out.stdout.toString());
	if (!m) throw new Error(`rpc printed no RESULT (exit ${out.exitCode})`);
	return JSON.parse(m[1]);
}

interface Row {
	format: number;
	size: number;
	sealed: number | null;
	verified: boolean;
	failure: string | null;
	deleted: boolean;
}

function row(id: string): Row | undefined {
	if (!/^[0-9a-f-]{36}$/.test(id)) throw new Error("bad attachment id");
	const sql =
		"select encryption_version, size_bytes, sealed_size, verified, verify_failure::text, deleted_at is not null from attachments where id = $1";
	const rows = rpc(
		`Engram.Repo.cross_tenant(fn -> Ecto.Adapters.SQL.query!(Engram.Repo.maintenance(), "${sql}", [Ecto.UUID.dump!("${id}")]).rows end)`,
	) as [number, number, number | null, boolean, string | null, boolean][];
	const r = rows[0];
	return r
		? { format: r[0], size: r[1], sealed: r[2], verified: r[3], failure: r[4], deleted: r[5] }
		: undefined;
}

/** The read-back verify's verdict: polls until verified or failed. */
async function verdict(id: string, timeoutMs = 240_000): Promise<Row | undefined> {
	const deadline = Date.now() + timeoutMs;
	let r = row(id);
	while (r && !r.verified && !r.failure && Date.now() < deadline) {
		await new Promise((res) => setTimeout(res, 4000));
		r = row(id);
	}
	return r;
}

/** Seeded text from a 2000-word vocabulary: compresses about 3-5x, well
 *  under v3's 32x raw-seal cap. */
function text(n: number, seed: number): Uint8Array {
	let a = seed >>> 0;
	const rnd = () => {
		a = (a + 0x6d2b79f5) >>> 0;
		let t = a;
		t = Math.imul(t ^ (t >>> 15), t | 1);
		t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
		return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
	};
	const vocab = Array.from({ length: 2000 }, (_, i) =>
		(i * 7919).toString(36).slice(0, 3 + (i % 7)),
	);
	const out = new Uint8Array(n);
	const enc = new TextEncoder();
	let o = 0;
	let w = 0;
	while (o < n) {
		const word = enc.encode(`${vocab[Math.floor(rnd() * vocab.length)]}${++w % 12 === 0 ? ".\n" : " "}`);
		out.set(word.subarray(0, n - o), o);
		o += word.length;
	}
	return out;
}

const rand = (n: number) => new Uint8Array(random(n));
function concat(...parts: Uint8Array[]): Uint8Array {
	const out = new Uint8Array(parts.reduce((a, p) => a + p.length, 0));
	let o = 0;
	for (const p of parts) {
		out.set(p, o);
		o += p.length;
	}
	return out;
}

interface Case {
	name: string;
	bytes: Uint8Array;
	kind: "text" | "random" | "mixed" | "empty";
	overwrite?: boolean;
}

/** MATRIX_CASES=<name,...> runs only those cases. */
function cases(): Case[] {
	const only = process.env.MATRIX_CASES?.split(",");
	return allCases().filter((k) => !only || only.includes(k.name));
}

function allCases(): Case[] {
	return [
		{ name: "empty.bin", bytes: new Uint8Array(0), kind: "empty" },
		{ name: "text-1k.txt", bytes: text(1024, 1), kind: "text" },
		{ name: "text-3m.txt", bytes: text(3 * MIB, 2), kind: "text", overwrite: true },
		{ name: "text-8m.txt", bytes: text(8 * MIB, 3), kind: "text" },
		{ name: "text-8m1.txt", bytes: text(8 * MIB + 1, 4), kind: "text" },
		{
			name: "mixed-20m.bin",
			bytes: concat(text(8 * MIB, 5), rand(8 * MIB), text(2 * MIB, 6), rand(2 * MIB)),
			kind: "mixed",
			overwrite: true,
		},
		{ name: "random-10m.bin", bytes: rand(10 * MIB), kind: "random" },
	];
}

interface Client {
	name: string;
	upload(p: string, bytes: Uint8Array): Promise<string | undefined>;
	download(p: string): Promise<Uint8Array>;
	rename(from: string, to: string): Promise<void>;
	remove(p: string): Promise<void>;
}

const status = (e: unknown) => (e as { status?: number }).status;

/** Retries what a just-uploaded file answers while its read-back runs
 *  (503 verify_pending), as the shipped clients do. */
async function pending<T>(fn: () => Promise<T>, timeoutMs = 240_000): Promise<T> {
	const deadline = Date.now() + timeoutMs;
	for (;;) {
		try {
			return await fn();
		} catch (e) {
			if (status(e) !== 503 || Date.now() > deadline) throw e;
			await new Promise((r) => setTimeout(r, 3000));
		}
	}
}

async function pluginClient(name: string, src: string, key: string, formats: unknown): Promise<Client> {
	const load = (rel: string) => import(path.join(src, rel));
	const { loadWasmCore } = await load("src/wasm-core.ts");
	await loadWasmCore(new Uint8Array(fs.readFileSync(path.join(src, "wasm/engram_core.wasm"))));
	const { setPluginVersion } = await load("src/plugin-version.ts");
	setPluginVersion(JSON.parse(fs.readFileSync(path.join(src, "manifest.json"), "utf8")).version);
	const { EngramApi } = await load("src/api.ts");
	const api = new EngramApi(API_URL, key);
	api.setVaultId(VAULT_ID);
	api.setRawAttachmentUpload(true);
	api.setRawAttachmentDownload(true);
	api.setChunkedAttachmentUpload(true);
	api.setDirectAttachments(true);
	// An older build has no format list: it seals and reads as v2 only.
	if (typeof api.setAttachmentFormats === "function") api.setAttachmentFormats(formats);
	return {
		name,
		async upload(p, bytes) {
			const buf = bytes.slice().buffer;
			const resp = await api.pushAttachment(p, () => "", "application/octet-stream", 1_765_000_000, buf);
			return resp?.attachment?.id;
		},
		async download(p) {
			const got = await pending(() => api.getAttachment(p));
			return new Uint8Array(got.bytes ?? Buffer.from(got.content_base64 ?? "", "base64"));
		},
		rename: (from, to) => api.renameAttachment(from, to),
		async remove(p) {
			await api.deleteAttachment(p, VAULT_ID);
			if (typeof api.flushAttachmentDeletes === "function") await api.flushAttachmentDeletes();
		},
	};
}

async function webClient(src: string, key: string, features: unknown): Promise<Client> {
	const load = (rel: string) => import(path.join(src, rel));
	const client = await load("src/api/client.ts");
	client.setTokenGetter(async () => key);
	(await load("src/api/base.ts")).setApiBase(API_URL);
	(await load("src/api/active-vault.ts")).setActiveVaultId(VAULT_ID);
	(await load("src/api/server-features.ts")).captureServerFeatures({ features });
	(await load("src/lib/engram-core.ts")).setSegmentCoreBytes(
		new Uint8Array(fs.readFileSync(path.join(src, "src/wasm/engram_core.wasm"))),
	);
	const t = await load("src/api/attachment-transfer.ts");
	return {
		name: "web",
		async upload(p, bytes) {
			// directUpload, not uploadAttachment: a fallback to the server
			// route must fail the case, not pass it.
			const res = await t.directUpload(new File([bytes], path.basename(p)), p);
			return res.attachment?.id;
		},
		async download(p) {
			const blob: Blob = await pending(() => t.directDownload(p));
			return new Uint8Array(await blob.arrayBuffer());
		},
		async rename(from, to) {
			await client.api.post("/attachments/rename", { old_path: from, new_path: to });
		},
		async remove(p) {
			await client.api.post(
				"/attachments/batch-delete",
				{ paths: [p] },
				{ headers: { "X-Idempotency-Key": randomUUID() } },
			);
		},
	};
}

/** Runs once, after the next download-targets answer and before its first
 *  storage GET: an overwrite landing mid-download. */
let afterTarget: (() => Promise<void>) | undefined;

function recordFetches(): void {
	const real = globalThis.fetch;
	globalThis.fetch = Object.assign(
		async (input: RequestInfo | URL, init?: RequestInit) => {
			const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
			const method = init?.method ?? (input instanceof Request ? input.method : "GET");
			const res = await real(input, init);
			const h = new Headers(init?.headers);
			seen.push({
				method,
				where: where(url),
				status: res.status,
				range: h.get("range") ?? undefined,
				raw: /[?&]raw=1/.test(url),
			});
			if (afterTarget && url.includes("/attachments/download-targets")) {
				const hook = afterTarget;
				afterTarget = undefined;
				await hook();
			}
			return res;
		},
		{ preconnect: real.preconnect },
	) as typeof fetch;
}

/** `GET ?raw=1`, the server-decrypted route every client falls back to. */
async function rawGet(key: string, p: string): Promise<{ status: number; bytes: Uint8Array }> {
	const res = await fetch(`${API_URL}/attachments/${p.split("/").map(encodeURIComponent).join("/")}?raw=1`, {
		headers: { Authorization: `Bearer ${key}`, "X-Vault-ID": VAULT_ID },
	});
	return { status: res.status, bytes: new Uint8Array(await res.arrayBuffer()) };
}

function via(from: number): string {
	const calls = seen.slice(from);
	const gets = calls.filter((c) => c.method === "GET" && c.where.startsWith("storage:")).length;
	const raw = calls.filter((c) => c.method === "GET" && c.raw).length;
	return gets > 0 && raw === 0 ? `direct(${gets} GET)` : raw > 0 ? `server(?raw=1 x${raw})` : "other";
}

interface MatrixRow {
	client: string;
	case: string;
	plain: number;
	format: number | string;
	sealed: number | string;
	upload: string;
	verify: string;
	clientRead: string;
	rawRead: string;
	v2Read: string;
	overwrite: string;
	rename: string;
	remove: string;
}

async function matrix(): Promise<void> {
	const host = new URL(API_URL).hostname;
	if (!ALLOWED_HOSTS.has(host)) throw new Error(`refusing ${host}: staging or local only`);
	if (!fs.existsSync(KEY_FILE)) skip(`no validation key at ${KEY_FILE}`);
	const key = fs.readFileSync(KEY_FILE, "utf8").trim();
	const obs = await import("obsidian");
	(obs as unknown as { setRequestUrlHandler: (fn: typeof requestUrl) => void }).setRequestUrlHandler(requestUrl);
	recordFetches();

	const features = rpc("EngramWeb.UserChannel.features(%{})") as Record<string, unknown>;
	const formats = features.attachment_formats;
	check(
		"server advertises attachment_formats [2, 3] to an API-key socket",
		JSON.stringify(formats) === "[2,3]",
		`attachment_formats=${JSON.stringify(formats)} direct_attachments=${features.direct_attachments}`,
	);

	const clients: Client[] = [await pluginClient("plugin", PLUGIN_SRC, key, formats)];
	if (WEB_SRC) clients.push(await webClient(WEB_SRC, key, features));
	const v2 = V2_PLUGIN_SRC ? await pluginClient("plugin-v2", V2_PLUGIN_SRC, key, [2]) : undefined;
	console.log(`[direct-s3] matrix api=${API_URL} folder=${RUN} clients=${clients.map((c) => c.name).join(",")} v2=${v2 ? "yes" : "no"}`);

	const table: MatrixRow[] = [];
	const touched = new Set<string>();
	try {
		for (const c of clients) {
			for (const k of cases()) {
				const p = `${RUN}/${c.name}/${k.name}`;
				const moved = `${RUN}/${c.name}/moved-${k.name}`;
				touched.add(p).add(moved);
				const want = sha256(k.bytes);
				const r: MatrixRow = {
					client: c.name, case: k.name, plain: k.bytes.length, format: "?", sealed: "?",
					upload: "-", verify: "-", clientRead: "-", rawRead: "-", v2Read: "-",
					overwrite: "-", rename: "-", remove: "-",
				};
				table.push(r);
				const tag = `${c.name} ${k.name}`;
				try {
					let from = seen.length;
					const id = await c.upload(p, k.bytes);
					const calls = seen.slice(from);
					const puts = calls.filter((x) => x.method === "PUT" && x.where.startsWith("storage:"));
					const server = calls.filter((x) => x.where === "/api/attachments" || x.where.includes("/parts/"));
					const direct = puts.length > 0 && puts.every((x) => x.status === 200) && server.length === 0;
					r.upload = direct ? `direct(${puts.length} PUT)` : `FAIL puts=${puts.length} server=${server.length}`;
					check(`${tag} uploads direct`, direct && !!id, `${r.upload} id=${id ? "yes" : "none"}`);
					if (!id) continue;

					const v = await verdict(id);
					r.format = v?.format ?? "none";
					r.sealed = v?.sealed ?? "null";
					r.verify = v?.verified ? "pass" : `FAIL ${v?.failure ?? "timeout"}`;
					check(`${tag} stored as format 3`, v?.format === 3, `format=${v?.format} plain=${v?.size} sealed=${v?.sealed}`);
					check(`${tag} read-back verify passes`, v?.verified === true && !v.failure, r.verify);
					if (k.kind === "random")
						check(`${tag} incompressible stays raw (sealed >= plain)`, (v?.sealed ?? 0) >= k.bytes.length, `sealed=${v?.sealed}`);
					if (k.kind === "text" && k.bytes.length >= MIB)
						check(`${tag} text compresses (sealed < plain)`, (v?.sealed ?? Infinity) < k.bytes.length, `sealed=${v?.sealed}`);

					from = seen.length;
					const got = await c.download(p);
					r.clientRead = `${sha256(got) === want ? "match" : "MISMATCH"} ${via(from)}`;
					check(`${tag} client download byte-identical`, sha256(got) === want && via(from).startsWith("direct"), r.clientRead);

					const raw = await rawGet(key, p);
					r.rawRead = raw.status === 200 && sha256(raw.bytes) === want ? "match" : `FAIL ${raw.status}`;
					check(`${tag} ?raw=1 byte-identical`, r.rawRead === "match", r.rawRead);

					if (v2) {
						from = seen.length;
						const old = await v2.download(p);
						r.v2Read = `${sha256(old) === want ? "match" : "MISMATCH"} ${via(from)}`;
						check(`${tag} v2-only client reads it`, sha256(old) === want, r.v2Read);
					}

					let current = k.bytes;
					if (k.overwrite) {
						const next = concat(text(k.bytes.length - 7, 99), rand(7));
						let newId: string | undefined;
						afterTarget = async () => {
							newId = await c.upload(p, next);
						};
						const pinned = await c.download(p);
						const pinnedOk = sha256(pinned) === want && afterTarget === undefined;
						const nv = newId ? await verdict(newId) : undefined;
						const after = await c.download(p);
						const newOk = sha256(after) === sha256(next);
						r.overwrite = `pinned ${pinnedOk ? "old" : "FAIL"}, then ${newOk ? "new" : "FAIL"} (f${nv?.format})`;
						check(`${tag} overwrite mid-download: pinned old finishes, then new`, pinnedOk && newOk && nv?.verified === true, r.overwrite);
						current = next;
					}

					await c.rename(p, moved);
					const mv = await c.download(moved);
					const gone = await rawGet(key, p);
					r.rename = sha256(mv) === sha256(current) && gone.status === 404 ? "match" : `FAIL old=${gone.status}`;
					check(`${tag} rename then download`, r.rename === "match", r.rename);

					await c.remove(moved);
					const del = await rawGet(key, moved);
					r.remove = del.status === 404 || del.status === 410 ? `ok(${del.status})` : `FAIL ${del.status}`;
					check(`${tag} delete`, r.remove.startsWith("ok"), r.remove);
				} catch (e) {
					check(`${tag} ran`, false, redact((e as Error).message));
				}
			}
		}
	} finally {
		afterTarget = undefined;
		const cleaner = clients[0];
		let cleaned = true;
		for (const p of touched) {
			const left = await rawGet(key, p).catch(() => ({ status: 0, bytes: new Uint8Array() }));
			if (left.status === 404 || left.status === 410) continue;
			try {
				await cleaner.remove(p);
			} catch {
				cleaned = false;
			}
		}
		check("cleanup of zz-validation run folder", cleaned, RUN);
		const cols = Object.keys(table[0] ?? {}) as (keyof MatrixRow)[];
		console.log(`\n| ${cols.join(" | ")} |\n|${cols.map(() => "---").join("|")}|`);
		for (const r of table) console.log(`| ${cols.map((k) => r[k]).join(" | ")} |`);
		if (process.env.MATRIX_OUT) fs.writeFileSync(process.env.MATRIX_OUT, JSON.stringify(table, null, 1));
	}
}

(MATRIX ? matrix() : main())
	.catch((e) => {
		check("setup", false, redact((e as Error).message));
	})
	.finally(() => {
		const failed = results.filter((r) => !r.ok).length;
		console.log(
			`[direct-s3] ${results.length - failed}/${results.length} passed`,
		);
		process.exit(failed === 0 && results.length > 0 ? 0 : 1);
	});
