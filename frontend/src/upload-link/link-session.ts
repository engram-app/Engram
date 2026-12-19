import { setTransientActiveVaultId } from "../api/active-vault";
import { setTokenGetter } from "../api/client";
import { setLinkServerFeatures } from "../api/server-features";
import type { LinkSession } from "./redeem";

/** Point the shared upload modules at a redeemed link session: its token for
 *  `Authorization`, its vault for `X-Vault-ID`, its formats and part size for
 *  `directUpload`. The /upload page and the MCP Apps widget both call this. */
export function wireLinkSession(session: LinkSession): void {
	setTokenGetter(() => Promise.resolve(session.session_token));
	setTransientActiveVaultId(session.vault.id);
	setLinkServerFeatures(session);
}
