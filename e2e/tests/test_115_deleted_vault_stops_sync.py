"""Test 115: deleting a vault on the server ends sync on the devices linked to it.

A device used to keep its link to a deleted vault. Attachments go over HTTP,
which does not depend on the live channel, so it kept uploading to a vault that
was gone (prod 2026-12-23: about 6,500 refused uploads a day from one device).

  - connected: the server announces the delete and the plugin unlinks;
  - offline during the delete: the refused channel join tells it.

Either way sync stops, local files stay, and nothing more is uploaded.
"""

import asyncio
import json
import time
import uuid

import pytest

from helpers.billing import grant_vault_headroom
from helpers.latency import DELIVERY_TIMEOUT

PLUGIN = "app.plugins.plugins['engram-vault-sync']"
SPY = f"{PLUGIN}.api.__e2eUploads"


async def _wait_unlinked(cdp) -> None:
    deadline = time.monotonic() + DELIVERY_TIMEOUT
    state: dict = {}
    while time.monotonic() < deadline:
        state = await cdp.vault_binding_state()
        if state.get("settings") is None and state.get("blocked"):
            return
        await asyncio.sleep(0.5)
    raise TimeoutError(f"the plugin is still linked to the deleted vault: {state}")


async def _spy_uploads(cdp) -> None:
    """Count attachment uploads. `delete api.pushAttachment` undoes it."""
    await cdp.evaluate(
        f"""
        (() => {{
            const api = {PLUGIN}.api;
            const real = Object.getPrototypeOf(api).pushAttachment;
            api.__e2eUploads = 0;
            api.pushAttachment = function (...args) {{
                api.__e2eUploads++;
                return real.apply(this, args);
            }};
            return 'armed';
        }})()
        """
    )


async def _add_picture(cdp, name: str) -> None:
    await cdp.evaluate(
        f"app.vault.createBinary({json.dumps(name)}, new Uint8Array([1, 2, 3]).buffer)"
        ".then(() => 'ok')",
        await_promise=True,
    )


async def _wait_uploaded(cdp) -> None:
    deadline = time.monotonic() + DELIVERY_TIMEOUT
    while time.monotonic() < deadline:
        if await cdp.evaluate(SPY) >= 1:
            return
        await asyncio.sleep(0.5)
    raise TimeoutError("no upload was counted while the vault was still there")


@pytest.mark.asyncio
@pytest.mark.parametrize("offline", [False, True], ids=["connected", "offline"])
async def test_deleted_vault_stops_sync(isolation_user, vault_c, cdp_c, api_iso, offline):
    run = uuid.uuid4().hex[:8]
    grant_vault_headroom(isolation_user[0])
    before = await cdp_c.evaluate(f"{PLUGIN}.settings.vaultId")
    accepted = await cdp_c.evaluate(f"{PLUGIN}.syncGateAcceptedFor")

    resp, status = api_iso.register_vault(f"e2e-gone-{run}", f"gone-{run}")
    doomed = resp.get("vault", resp).get("id")
    assert doomed and doomed != before, f"no throwaway vault (status={status}): {resp}"

    kept = f"Kept-{run}.png"
    picture = f"Gone-{run}.png"
    try:
        await cdp_c.restore_vault_identity(doomed, accepted)
        await _spy_uploads(cdp_c)
        # Shows the counter sees real uploads, and is the file that must survive.
        await _add_picture(cdp_c, kept)
        await _wait_uploaded(cdp_c)

        if offline:
            await cdp_c.disconnect_stream()
        assert api_iso.delete_vault(doomed) == 200
        if offline:
            await cdp_c.evaluate(f"{PLUGIN}.noteStream.connect()")

        await _wait_unlinked(cdp_c)

        # Uploads already on their way when the vault went are not the point.
        await cdp_c.evaluate(f"{SPY} = 0")
        await _add_picture(cdp_c, picture)
        await asyncio.sleep(5)
        assert await cdp_c.evaluate(SPY) == 0, "still uploading to a deleted vault"
        assert (vault_c / kept).exists(), "local files must stay"
    finally:
        await cdp_c.evaluate(f"delete {PLUGIN}.api.pushAttachment")
        await cdp_c.dismiss_modals()
        for name in (kept, picture):
            (vault_c / name).unlink(missing_ok=True)
        await cdp_c.restore_vault_identity(before, accepted)
