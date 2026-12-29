import { AccountEndedError } from "@/api/account-work";
import { ApiError, LimitExceededError } from "@/api/client";
import { copyFor } from "@/billing/limit-copy";
import type { Translate } from "@/i18n/translate";
import type { UIText } from "@/i18n/ui-text";

// instanceof can fail across module copies (tests, HMR), so fall back to the name.
const isLimit = (err: unknown): err is LimitExceededError =>
	err instanceof LimitExceededError || (err instanceof Error && err.name === "LimitExceededError");
const isApi = (err: unknown): err is ApiError =>
	err instanceof ApiError || (err instanceof Error && err.name === "ApiError");

/** The server refused a `.md` or `.canvas` path: final, no retry can store it. */
export const isNotePath = (err: unknown): boolean =>
	isApi(err) && (err.code === "note_path" || err.message === "note_path");

export interface UploadFailure {
	text: UIText;
	/** Set when raising the plan fixes it: the reason the upgrade dialog explains. */
	upgradeReason?: string;
	/** True when sending the same file again can work. */
	retry?: boolean;
}

/** The one mapping from an upload error to what the user is told and offered. */
export function uploadFailure(err: unknown, t: Translate): UploadFailure {
	if (err instanceof AccountEndedError) {
		return { text: t("You signed out or changed accounts, so the upload stopped.") };
	}
	if (isLimit(err)) {
		switch (err.reason) {
			case "attachments_disabled":
				// An override turned them off, so no plan turns them on.
				return { text: t(copyFor(err.reason).title) };
			case "attachment_must_be_text":
				return { text: t("Free tier: text files only"), upgradeReason: err.reason };
			case "file_too_large":
				return { text: t("This file is over your plan's size limit."), upgradeReason: err.reason };
			case "attachments_quota_exceeded":
				return { text: t("Your storage is full."), upgradeReason: err.reason };
			case "link_files":
			case "link_bytes":
				// The upload link's own cap, which no plan raises.
				return {
					text: t("This link can't take any more files. Ask the assistant for a new link."),
				};
			default:
				return { text: t("This file can't be uploaded."), upgradeReason: err.reason };
		}
	}
	if (isApi(err) && err.status === 415) {
		return { text: t("Executable files don't sync.") };
	}
	if (isNotePath(err)) {
		return { text: t("Markdown and canvas files are notes, not attachments.") };
	}
	return { text: t("Upload failed. Try again."), retry: true };
}
