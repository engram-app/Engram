"""Test 114: at the plan's folder limit, a note in a new folder waits on the device.

The real plugin against the real server:
  - a note that needs a new folder stays on this device, listed as held, and
    the server gets neither the note nor the folder;
  - a new note in a folder the server has still syncs, and so does an edit;
  - freeing a folder sends the held note, with no restart and no user action.

The server refuses such a note only to a plugin that can hold it (1.48.0 and
later). A build from main keeps the last release's number until the release
PR merges, so the test raises a lower one.
"""

import asyncio
import time

import pytest

from helpers.billing import set_limit
from helpers.latency import DELIVERY_TIMEOUT
from helpers.vault import write_note

ROOT = "FolderLimit114"
HOLDS_FROM = "1.48.0"
MANIFEST = "app.plugins.manifests['engram-vault-sync']"
ISSUES = "app.plugins.plugins['engram-vault-sync'].syncEngine.issues"


def _folders(api) -> set[str]:
    """What the limit counts. The top of a vault with notes in it is listed
    too, with an empty name, and is no folder."""
    return {f["name"] for f in api.get_vault_tree()["folders"] if f["name"]}


async def _wait_held(cdp, path: str) -> None:
    deadline = time.monotonic() + DELIVERY_TIMEOUT
    issue = None
    while time.monotonic() < deadline:
        issue = await cdp.evaluate(f"{ISSUES}.get({path!r})?.category ?? null")
        if issue == "folder_limit":
            return
        await asyncio.sleep(0.5)
    raise TimeoutError(f"{path} never listed as held at the folder limit (issue: {issue})")


async def _raise_version(cdp) -> str:
    """The version before. The plugin reads its manifest again on a reload."""
    before = await cdp.evaluate(f"{MANIFEST}.version")
    if [int(n) for n in before.split(".")] < [int(n) for n in HOLDS_FROM.split(".")]:
        await _set_version(cdp, HOLDS_FROM)
    return before


async def _set_version(cdp, version: str) -> None:
    await cdp.evaluate(f"{MANIFEST}.version = {version!r}")
    await cdp.reload_plugin()
    await cdp.wait_for_stream_connected()


@pytest.mark.asyncio
async def test_note_in_new_folder_waits_at_the_limit(isolation_user, vault_c, cdp_c, api_iso):
    email = isolation_user[0]
    first, second = f"{ROOT}/First.md", f"{ROOT}/Second.md"
    held = f"{ROOT}/New/Held.md"

    version = await _raise_version(cdp_c)
    try:
        assert api_iso.create_folder(f"{ROOT}/Spare") in (200, 201)
        write_note(vault_c, first, "# First")
        api_iso.wait_for_note(first)

        # Full: the limit is what the vault holds now.
        before = _folders(api_iso)
        assert {ROOT, f"{ROOT}/Spare"} <= before
        set_limit(email, "folders_cap", len(before))

        write_note(vault_c, held, "# Held\nwritten at the limit")
        await _wait_held(cdp_c, held)

        # A folder the server has takes new notes and edits.
        write_note(vault_c, second, "# Second")
        write_note(vault_c, first, "# First\nedited at the limit")
        api_iso.wait_for_note(second)
        api_iso.wait_for_note_content(first, "edited at the limit")

        assert api_iso.get_note(held) is None
        assert _folders(api_iso) == before
        assert (vault_c / held).read_text() == "# Held\nwritten at the limit"

        # One folder freed: the held note goes out by itself.
        assert api_iso.delete_folder(f"{ROOT}/Spare") == 204
        api_iso.wait_for_note_content(held, "written at the limit")
        assert _folders(api_iso) == (before - {f"{ROOT}/Spare"}) | {f"{ROOT}/New"}
    finally:
        set_limit(email, "folders_cap", None)
        if version != await cdp_c.evaluate(f"{MANIFEST}.version"):
            await _set_version(cdp_c, version)
