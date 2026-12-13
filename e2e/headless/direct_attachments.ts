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
	seen.push({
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

main()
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
