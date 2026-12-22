import { DirectFallback } from "@/api/attachment-transfer";
import { ApiError, LimitExceededError } from "@/api/client";
import type { Translate } from "@/i18n/translate";
import type { UIText } from "@/i18n/ui-text";
import { SegmentCoreUnavailable } from "@/lib/engram-core";
import { isNotePath, uploadFailure } from "@/viewer/attachment-upload/upload-failure";
import { isExists } from "./upload-file";

interface LinkFailure {
	text: UIText;
	/** The link itself is finished: nothing after this can upload. */
	stop?: boolean;
	/** Sending the same file again can work. */
	retry?: boolean;
}

/** `directUpload` wraps what went wrong in DirectFallback (its other callers
 *  then take the server route, which a link session has not). The cause says
 *  what it was; a DirectFallback without one is its own answer. */
function rootOf(e: unknown): unknown {
	return e instanceof DirectFallback && e.cause !== undefined ? rootOf(e.cause) : e;
}

/** DirectFallback reasons that sending the file again cannot change. */
const FINAL_REASONS = new Set(["forbidden", "too_large", "no_webcrypto"]);

/** The connection, the server or the storage failed, not this file: the same
 *  upload can work in a moment. */
function isLost(e: unknown): boolean {
	const root = rootOf(e);
	if (root instanceof ApiError) {
		return root.status >= 500 || root.status === 429;
	}
	return root instanceof DirectFallback
		? !FINAL_REASONS.has(root.reason)
		: // What fetch rejects with when there is no answer.
			root instanceof TypeError;
}

const SUSPENDED = "account_suspended";
const READ_ONLY = new Set(["read_only_vault", "read_only_grant"]);

/** What to tell the user about a failed file, by its cause. */
function linkFailure(e: unknown, t: Translate): LinkFailure {
	const root = rootOf(e);
	const reason = root instanceof DirectFallback ? root.reason : null;
	if (root instanceof SegmentCoreUnavailable || reason === "no_webcrypto") {
		return { text: t("This browser cannot prepare uploads."), stop: true };
	}
	if (reason === "too_large") {
		return { text: t("This file is too big to upload.") };
	}
	if (isLost(root)) {
		return { text: t("Connection lost."), retry: true };
	}
	if (isExists(root)) {
		return { text: t("A file with this name and five numbered copies already exist.") };
	}
	const status = root instanceof ApiError ? root.status : null;
	const code = root instanceof ApiError ? root.message : null;
	if (code === SUSPENDED || (root instanceof LimitExceededError && root.reason === SUSPENDED)) {
		return { text: t("This account is suspended. Contact support."), stop: true };
	}
	if (code !== null && READ_ONLY.has(code)) {
		return { text: t("This vault is read-only for this link."), stop: true };
	}
	if (status === 401) {
		// One answer for an expired session, an idle one and a removed connection.
		return {
			text: t("This link expired or was turned off. Ask the assistant for a new one."),
			stop: true,
		};
	}
	if (status === 403 || reason === "forbidden") {
		return {
			text: t("Uploads from this link stopped. Ask the assistant for a new one."),
			stop: true,
		};
	}
	if (status === 415) {
		return { text: t("Executable files can't be uploaded.") };
	}
	if (root instanceof LimitExceededError || isNotePath(root)) {
		return { text: uploadFailure(root, t).text };
	}
	return { text: t("Upload failed."), retry: true };
}

export { isLost, linkFailure };
