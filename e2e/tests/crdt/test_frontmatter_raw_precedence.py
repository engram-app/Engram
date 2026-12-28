"""A web-app property edit must win over a key's stored raw YAML text (#1932).

A key whose YAML the backend cannot encode as a value ("degraded", e.g. a
flow map with a list key) is kept verbatim in the `frontmatter_raw` Y.Map,
and every reader (server, plugin, web) renders that span in place of the value.
So the web app must clear the span in the transaction that writes the value;
left behind, the edit shows in the widget and never reaches a disk.

The control key (`status`) is edited after the degraded one and arrives, so a
failure on `date` cannot be a delivery delay.
"""

from __future__ import annotations

import pytest
from playwright.async_api import expect

from helpers.latency import DELIVERY_TIMEOUT
from helpers.vault import read_note, wait_for_content

MS = DELIVERY_TIMEOUT * 1_000
DEGRADED = "date: {[a, b]: 1}"
# Not a date: the widget shows one in the page's locale, not as stored.
EDITED = "next week"


@pytest.mark.asyncio
async def test_web_edit_of_degraded_key_reaches_obsidian(
    vault_b, cdp_b, api_sync, web, sync_vault_id
):
    path = "E2E/Crdt/FmRawPrecedence.md"
    api_sync.create_note(path, f"---\nstatus: draft\n{DEGRADED}\n---\n\nbase line.\n")
    await cdp_b.trigger_full_sync()
    seeded = wait_for_content(vault_b, path, "base line", timeout=DELIVERY_TIMEOUT)
    assert DEGRADED in seeded, f"fixture did not keep the raw span: {seeded!r}"

    note_id = api_sync.wait_for_note_id(path)
    await web.open_note(note_id, sync_vault_id)
    await expect(web.property_value_locator("status")).to_have_text(
        "draft", timeout=MS
    )

    await web.set_property("date", EDITED)
    # The widget took the edit: this rules out a read-only degraded row.
    await expect(web.property_value_locator("date")).to_have_text(
        EDITED, timeout=MS
    )
    await web.set_property("status", "published")

    # Control: a plain key edited AFTER the degraded one has arrived.
    await cdp_b.trigger_full_sync()
    wait_for_content(vault_b, path, "published", timeout=DELIVERY_TIMEOUT)
    disk = read_note(vault_b, path)

    assert EDITED in disk and DEGRADED not in disk, (
        "the web edit of `date` was lost: `status` synced, but `date` still "
        f"renders its stored raw text. Disk: {disk!r}"
    )
