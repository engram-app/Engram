"""Property names YAML needs quoted survive sync, in real Obsidian (Engram-obsidian#795).

Plugins 1.10.0 to 1.45.0 read the key order off the raw text with a `key:`
regex, so `"yes": 1` never reached `frontmatter_order`. A key missing from the
order is never projected: the server and every other device lost the property.
A key like `2024` was lost one step later, when a device read back the
`"2024":` it had written itself. The server had the same flaw (Engram#3142).

Every write here is a file edit on a device, never REST or MCP, and each check
reads the SERVER doc as well as its text, so a failure says where a key went:

  - missing from the doc's order: the plugin that wrote the doc dropped it
    ("value still in the doc" means dropped from the order only);
  - in the order, missing from the server's text: the server dropped it;
  - in both, missing from a file: that device's plugin stripped it.

Each test uses its own run-unique note; nothing here counts vault-wide.
"""

from __future__ import annotations

import asyncio
import json
import time
import uuid

import pytest

from helpers.cdp import ENGINE_PATH, PLUGIN_PATH
from helpers.crdt_doc_probe import read_server_doc, wait_server_doc
from helpers.frontmatter_first_sync import fm_keys
from helpers.latency import DELIVERY_TIMEOUT
from helpers.quiescence import await_quiescent
from helpers.vault import read_note, wait_for_content, write_note

KEYS = {"yes", "2024", "status"}
VALUES = {"yes": "1", "2024": '"x"', "status": '"draft"'}  # JSON, as the doc stores them
NOTE = '---\n"yes": 1\n2024: x\nstatus: draft\n---\n\nbody line\n'


def _path() -> str:
    return f"E2E/QuotedKeys-{uuid.uuid4().hex[:12]}.md"


def _names(text: str) -> set[str]:
    return {key.strip("'\"") for key in fm_keys(text)}


def _missing(note_id, path, api_sync, sync_vault_id, vaults) -> list[str]:
    """Where each lost property went missing, one line per place."""
    doc = read_server_doc(sync_vault_id, note_id)
    note = api_sync.get_note(path)
    assert note is not None, f"{path} is not on the server"
    lost = []
    for key in sorted(KEYS - set(doc.order)):
        kept = "value still in the doc" if key in doc.values else "value gone"
        lost.append(f"server doc order: {key} ({kept})")
    lost += [f"server doc value: {k}" for k, v in VALUES.items() if doc.values.get(k) != v]
    places = {"server text": note["content"]}
    places |= {f"file on {name}": read_note(v, path) for name, v in vaults.items()}
    for place, text in places.items():
        lost += [f"{place}: {key}" for key in sorted(KEYS - _names(text))]
    return lost


async def _wait_nothing_missing(*args) -> list[str]:
    """Poll until no property is missing anywhere; the last answer if never."""
    deadline = time.monotonic() + 30
    while (lost := _missing(*args)) and time.monotonic() < deadline:
        await asyncio.sleep(1)
    return lost


async def _settle(api_sync, *cdps) -> None:
    for cdp in cdps:
        await cdp.trigger_full_sync()
    for cdp in cdps:
        await await_quiescent(cdp, api_sync)


async def _first_sync(path, vault_a, vault_b, cdp_a, cdp_b, api_sync) -> str:
    version = await cdp_a.evaluate(f"{PLUGIN_PATH}.manifest.version")
    print(f"\nplugin manifest version: {version}")
    write_note(vault_a, path, NOTE)
    note_id = api_sync.wait_for_note_id(path)
    wait_for_content(vault_b, path, "body line", timeout=DELIVERY_TIMEOUT)
    await _settle(api_sync, cdp_a, cdp_b)
    return note_id


@pytest.mark.asyncio
async def test_quoted_keys_survive_first_sync_and_closed_edit(
    vault_a, vault_b, cdp_a, cdp_b, api_sync, sync_vault_id
):
    path = _path()
    note_id = await _first_sync(path, vault_a, vault_b, cdp_a, cdp_b, api_sync)
    where = (note_id, path, api_sync, sync_vault_id, {"A": vault_a, "B": vault_b})
    after_first = await _wait_nothing_missing(*where)

    # The note was never opened in Obsidian, so this is a closed-note edit.
    edited = read_note(vault_a, path).replace("body line", "body line, edited closed")
    write_note(vault_a, path, edited)
    api_sync.wait_for_note_content(path, "edited closed")
    wait_for_content(vault_b, path, "edited closed", timeout=DELIVERY_TIMEOUT)
    await _settle(api_sync, cdp_a, cdp_b)
    after_edit = await _wait_nothing_missing(*where)

    # Both stages in one message: the first says who lost a key first.
    assert (after_first, after_edit) == ([], []), (
        "properties lost\nafter the first sync:\n  "
        + "\n  ".join(after_first or ["none"])
        + "\nafter the closed edit:\n  "
        + "\n  ".join(after_edit or ["none"])
    )
    assert read_note(vault_a, path) == edited, "sync rewrote the user's own file"


@pytest.mark.asyncio
async def test_note_damaged_by_an_old_plugin_keeps_the_key_its_file_has(
    vault_a, vault_b, cdp_a, cdp_b, api_sync, sync_vault_id
):
    """A note 1.45.0 damaged, on a device whose file still has the key: the
    value is in the doc, its order entry is gone. (In the 1.45.0 run the
    author's file lost the key too once sync settled; that case is not covered
    here.) Staged in A's own doc, as a local change, then the plugin is
    reloaded (the update to a fixed version)."""
    path = _path()
    note_id = await _first_sync(path, vault_a, vault_b, cdp_a, cdp_b, api_sync)
    where = (note_id, path, api_sync, sync_vault_id, {"A": vault_a, "B": vault_b})

    dropped = await cdp_a.evaluate(
        f"""{ENGINE_PATH}.crdt.getDoc({json.dumps(note_id)}).then((doc) => {{
            const order = doc.getArray("frontmatter_order");
            const at = order.toArray().indexOf("yes");
            if (at >= 0) order.delete(at, 1);
            return at;
        }})""",
        await_promise=True,
    )
    assert dropped >= 0, "the plugin under test lost `yes` on the first sync already"

    def damaged(doc) -> bool:
        return "yes" not in doc.order and "yes" in doc.values

    await wait_server_doc(sync_vault_id, note_id, damaged, "`yes` in the values, not in the order")
    await _settle(api_sync, cdp_a, cdp_b)
    assert damaged(read_server_doc(sync_vault_id, note_id)), (
        "fixture: the damage was healed before the plugin reloaded"
    )
    assert "yes" in _names(read_note(vault_a, path)), (
        "fixture: A's file must still have the key when the plugin reloads"
    )

    await cdp_a.reload_plugin()
    await cdp_a.wait_for_stream_connected()
    edited = read_note(vault_a, path).replace("body line", "body line, after update")
    write_note(vault_a, path, edited)
    api_sync.wait_for_note_content(path, "after update")
    wait_for_content(vault_b, path, "after update", timeout=DELIVERY_TIMEOUT)
    await _settle(api_sync, cdp_a, cdp_b)

    lost = await _wait_nothing_missing(*where)
    assert lost == [], "properties lost after the update:\n  " + "\n  ".join(lost)
    assert read_note(vault_a, path) == edited, "sync rewrote the user's own file"
