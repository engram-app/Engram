import { msg } from "@/i18n/msg";
import type { MsgKey } from "@/i18n/ui-text";

const TABLE: Record<LimitReason, LimitCopy> = {
	notes_cap_exceeded: {
		title: msg("You've hit your note limit"),
		body: msg("Upgrade to keep adding notes."),
	},
	folders_cap_exceeded: {
		title: msg("This vault is at its folder limit"),
		body: msg("Folders it already has keep working. Delete some folders or upgrade to add more."),
	},
	vaults_cap_exceeded: {
		title: msg("You've reached your vault limit"),
		body: msg("Upgrade for more vaults."),
	},
	attachments_disabled: {
		title: msg("Attachments are turned off"),
		body: msg("Images, PDFs, and other files cannot be synced or uploaded on this account."),
		upgradeHelps: false,
	},
	attachments_quota_exceeded: {
		title: msg("Attachment storage full"),
		body: msg("Upgrade for more storage."),
	},
	file_too_large: {
		title: msg("File too large"),
		body: msg("Upgrade to upload larger files."),
	},
	concurrent_devices_exceeded: {
		title: msg("Device sync limit reached"),
		body: msg(
			"You've reached the number of devices your Free plan syncs at a time. Disconnect a device you're not using to switch, or upgrade to sync more devices.",
		),
	},
	device_swap_cooldown: {
		title: msg("Device swap cooldown active"),
		body: msg("Wait before swapping devices, or upgrade."),
	},
	ai_searches_per_day_exceeded: {
		title: msg("Daily AI search limit reached"),
		body: msg(
			"Your Free plan includes 50 AI searches per day, shared across the web app, the Obsidian plugin, and MCP clients. Upgrade for unlimited.",
		),
	},
	// Reached outside the web app, so it is shown by the usage banner.
	interactions_per_day_exceeded: {
		title: msg("Daily tool call limit reached"),
		body: msg(
			"Your AI apps and API keys have used today's tool calls on the Free plan. Upgrade for unlimited.",
		),
	},
	attachment_must_be_text: {
		title: msg("Free plan: text attachments only"),
		body: msg(
			"Your Free plan can attach text files (.md, .txt, .csv, .html, code). Upgrade to attach images, audio, video, PDFs, and office documents.",
		),
	},
	obsidian_connections_exceeded: {
		title: msg("Device limit reached"),
		body: msg(
			"You've reached the device limit on your Free plan. Disconnect a device you're not using to connect this one, or upgrade to connect more devices.",
		),
	},
	account_suspended: {
		title: msg("Account suspended"),
		body: msg("Contact support to restore access."),
	},
	no_tier: {
		title: msg("Account setup incomplete"),
		body: msg("Please complete onboarding."),
	},
};

const FALLBACK: LimitCopy = {
	title: msg("Limit reached"),
	body: msg("Upgrade to continue."),
};

type LimitReason =
	| "notes_cap_exceeded"
	| "folders_cap_exceeded"
	| "vaults_cap_exceeded"
	| "attachments_disabled"
	| "attachments_quota_exceeded"
	| "file_too_large"
	| "concurrent_devices_exceeded"
	| "device_swap_cooldown"
	| "ai_searches_per_day_exceeded"
	| "interactions_per_day_exceeded"
	| "attachment_must_be_text"
	| "obsidian_connections_exceeded"
	| "account_suspended"
	| "no_tier";

interface LimitCopy {
	title: MsgKey;
	body: MsgKey;
	/** False when no plan lifts the limit, so no upgrade is offered. */
	upgradeHelps?: boolean;
}

// `reason` arrives off the wire, so it is a plain string; TABLE's own keys are
// the authority on which ones we have copy for.
function isLimitReason(k: string): k is LimitReason {
	return k in TABLE;
}

export function copyFor(reason: string): LimitCopy {
	return isLimitReason(reason) ? TABLE[reason] : FALLBACK;
}

export type { LimitCopy, LimitReason };
