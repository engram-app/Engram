import { UPGRADE_SOURCES, type UpgradeSource } from "../analytics/events";
import { isMember } from "../lib/is-member";

// Where the user last chose to upgrade from, for `checkout_opened.source`.
// Module state on purpose: the click and the checkout are in one page load,
// and nothing about it should outlive the tab.
let last: UpgradeSource | null = null;

export function noteUpgradeSource(source: UpgradeSource): void {
	last = source;
}

/**
 * The `src` a link from outside the app carried (`?src=mcp#settings/billing`,
 * built by the backend's `LimitCopy.upgrade_url/1`), or null when absent or
 * not a known source. Read from the real query string: the app uses a browser
 * router, so the `#settings/billing` fragment comes after it.
 */
export function sourceFromSearch(search: string): UpgradeSource | null {
	const src = new URLSearchParams(search).get("src");
	return src !== null && isMember(UPGRADE_SOURCES, src) ? src : null;
}

/**
 * The last noted source, else the `?src=` of the link that opened the app,
 * else "direct" for a user who opened billing unprompted.
 */
export function upgradeSource(): UpgradeSource {
	return last ?? sourceFromSearch(window.location.search) ?? "direct";
}
