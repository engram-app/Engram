import { describe, expect, it } from "vitest";
import { DirectFallback } from "@/api/attachment-transfer";
import { ApiError, LimitExceededError } from "@/api/client";
import { untranslated } from "@/i18n/ui-text";
import { SegmentCoreUnavailable } from "@/lib/engram-core";
import { isLost, linkFailure } from "./link-failure";

const t = (key: string) => untranslated(key);
const wrapped = (cause: unknown) => new DirectFallback("status", { cause });
const limit = (reason: string) => new LimitExceededError(reason, null, null, null, null);

describe("isLost", () => {
	// The shapes api/attachment-transfer.ts really throws.
	it.each([
		[
			"API transport",
			new DirectFallback("status=none", { cause: new TypeError("Failed to fetch") }),
		],
		[
			"storage transport",
			new DirectFallback("storage PUT transport", { cause: new TypeError("x") }),
		],
		["wrapped twice", wrapped(wrapped(new TypeError("Failed to fetch")))],
		["503 on start", new DirectFallback("status=503", { cause: new ApiError(503, "busy") })],
		["a per-file 503", new DirectFallback("unavailable")],
		["storage refused a part", new DirectFallback("part_put")],
		["429", new ApiError(429, "too_many_uploads", 10)],
	])("%s is a lost connection", (_name, error) => {
		expect(isLost(error)).toBe(true);
	});

	it.each([
		["expired session", new ApiError(401, "unauthorized")],
		["suspended", wrapped(new ApiError(403, "account_suspended"))],
		["outside the folder", new DirectFallback("forbidden")],
		["too large", new DirectFallback("too_large")],
		["no WASM", new DirectFallback("no_wasm_core", { cause: new SegmentCoreUnavailable() })],
		["no WebCrypto", new DirectFallback("no_webcrypto")],
		["link limit", limit("link_files")],
		["an unknown error", new Error("?")],
	])("%s is not", (_name, error) => {
		expect(isLost(error)).toBe(false);
	});
});

describe("linkFailure", () => {
	it.each([
		["link files", limit("link_files"), /^This link can't take any more files/u, false],
		["link bytes", limit("link_bytes"), /^This link can't take any more files/u, false],
		["a plan limit", limit("file_too_large"), /plan's size/u, false],
		["an unknown limit", limit("new_thing"), /can't be uploaded/u, false],
		["suspended (403)", wrapped(new ApiError(403, "account_suspended")), /suspended/u, true],
		["suspended (402)", limit("account_suspended"), /suspended/u, true],
		["read-only vault", new ApiError(403, "read_only_vault"), /read-only/u, true],
		["read-only connection", wrapped(new ApiError(403, "read_only_grant")), /read-only/u, true],
		["expired or revoked", new ApiError(401, "unauthorized"), /expired or was turned off/u, true],
		[
			"another 403",
			wrapped(new ApiError(403, "something_new")),
			/^Uploads from this link stopped/u,
			true,
		],
		["too large", new DirectFallback("too_large"), /too big/u, false],
		["a note", new ApiError(422, "note_path"), /^Markdown and canvas files are notes/u, false],
		["an executable", new ApiError(415, "extension_not_allowed"), /can't be uploaded\.$/u, false],
		["lost", wrapped(new TypeError("Failed to fetch")), /^Connection lost/u, false],
		["an unknown code", new ApiError(422, "something_new"), /^Upload failed/u, false],
	])("%s says its own cause", (_name, error, text, stop) => {
		const f = linkFailure(error, t);
		expect(f.text).toMatch(text);
		expect(f.stop ?? false).toBe(stop);
		expect(f.text).not.toMatch(/Upgrade required|sync/u);
	});
});
