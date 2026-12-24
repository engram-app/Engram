// Server capabilities advertised on the sync channel's join reply. A
// self-hosted backend can be older than this app, so a new wire shape is used
// only once the server says it takes it.
let partSize: number | null = null;
// Extensions the server refuses (".exe"). Empty until a join reply lists them,
// so an older server never makes the app refuse what it would accept.
let blocked = new Set<string>();
// Direct-to-storage, client-sealed attachment transfer (the service flag, on
// a store that presigns, for a credential the direct routes accept). Off
// until a join reply says so.
let direct = false;
// The formats a direct upload may seal (`attachment_formats`): [2] until a
// join reply lists more, so an older server is only ever sent format 2.
let formats: unknown = [2];

// The paged vault tree. Remembered across loads: the tree can be read before any
// reply is here.
const PAGED_TREE_KEY = "engram-paged-tree";

function rememberPagedTree(on: boolean): void {
	try {
		if (on) {
			globalThis.localStorage?.setItem(PAGED_TREE_KEY, "1");
		} else {
			globalThis.localStorage?.removeItem(PAGED_TREE_KEY);
		}
	} catch {
		// Storage blocked: the whole-tree read stays.
	}
}

/** Record what the vault list (`GET /vaults`, or in `/bootstrap`) says of the tree.
 *  A list without it (an older server) leaves the state as it was. */
export function captureVaultListFeatures(list: { paged_vault_tree?: unknown }): void {
	if (typeof list.paged_vault_tree === "boolean") {
		rememberPagedTree(list.paged_vault_tree);
	}
}

/** Record the features of a sync join reply. A reply without them (an older
 *  server) leaves the state as it was. */
export function captureServerFeatures(resp: unknown): void {
	const features =
		typeof resp === "object" && resp !== null && "features" in resp ? resp.features : undefined;
	if (typeof features !== "object" || features === null) {
		return;
	}
	const size = "attachment_part_size" in features ? features.attachment_part_size : undefined;
	const chunked = "chunked_attachment_upload" in features && features.chunked_attachment_upload;
	partSize = chunked === true && typeof size === "number" && size > 0 ? size : null;
	direct = "direct_attachments" in features && features.direct_attachments === true;
	// An upload link's reply says nothing about the tree.
	if ("paged_vault_tree" in features) {
		rememberPagedTree(features.paged_vault_tree === true);
	}
	formats = "attachment_formats" in features ? features.attachment_formats : [2];
	const list = "blocked_extensions" in features ? features.blocked_extensions : undefined;
	if (Array.isArray(list)) {
		blocked = new Set(list.filter((e): e is string => typeof e === "string"));
	}
}

/** Set the features from an upload-link redeem reply, which has no sync
 *  channel to carry them: direct on, the reply's formats and part size. Goes
 *  through captureServerFeatures so there is one parser. */
export function setLinkServerFeatures(link: {
	formats: unknown;
	part_size: unknown;
	blocked_extensions?: unknown;
}): void {
	captureServerFeatures({
		features: {
			direct_attachments: true,
			chunked_attachment_upload: true,
			attachment_part_size: link.part_size,
			attachment_formats: link.formats,
			blocked_extensions: link.blocked_extensions,
		},
	});
}

/** True when the tree is read in pages into a copy in this browser. */
export function pagedTreeEnabled(): boolean {
	try {
		return globalThis.localStorage?.getItem(PAGED_TREE_KEY) === "1";
	} catch {
		return false;
	}
}

/** Part size when attachments can be uploaded in parts, else null. */
export function attachmentPartSize(): number | null {
	return partSize;
}

/** True when attachments may go straight to storage (sealed here). */
export function directAttachmentsEnabled(): boolean {
	return direct;
}

/** The socket's `attachment_formats` as sent (the direct-transfer core's
 *  `writeFormat` reads it). */
export function attachmentFormats(): unknown {
	return formats;
}

/**
 * True when the server would refuse this file as an executable. Same rule as
 * the server's: trailing dots and spaces dropped (Windows does that on write),
 * then the last extension, case-insensitive. A dotfile has no extension.
 */
export function isBlockedFileName(name: string): boolean {
	const trimmed = name.replace(/[. ]+$/u, "");
	const dot = trimmed.lastIndexOf(".");
	return dot > 0 && blocked.has(trimmed.slice(dot).toLowerCase());
}

/** Test seam. */
export function resetServerFeatures(): void {
	partSize = null;
	blocked = new Set();
	direct = false;
	formats = [2];
	rememberPagedTree(false);
}
