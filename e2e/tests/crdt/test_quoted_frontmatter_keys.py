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
import hashlib
import json
import os
import re
import subprocess
import time
import uuid
from datetime import UTC, datetime

import pytest

from helpers.cdp import ENGINE_PATH, PLUGIN_PATH
from helpers.crdt_doc_probe import read_server_doc
from helpers.frontmatter_first_sync import fm_block, fm_keys
from helpers.latency import DELIVERY_TIMEOUT
from helpers.quiescence import await_quiescent
from helpers.vault import read_note, wait_for_content, write_note

KEYS = {"yes", "2024", "status"}
NOTE = '---\n"yes": 1\n2024: x\nstatus: draft\n---\n\nbody line\n'


# Every way a file can spell a key that the 0.119.1 server's order regex or
# 1.45.0's may miss. On the fixed server none may be lost.
SHAPES = {
    "status": "status",
    "yes": '"yes"',
    "2024": "2024",
    "2025": '"2025"',
    "true": "true",
    "single": "'single'",
    "spaced": "spaced ",
    "a:b": "a:b",
    "with: colon": '"with: colon"',
}
WATCH_S = 75
QUIET_S = 40  # nothing may change in the last part of the watch
_KEY = re.compile(
    r"""^(?:"((?:[^"\\]|\\.)*)"|'((?:[^']|'')*)'|([^\s"'#-].*?))\s*:(?:\s|$)""", re.M
)


def _yaml_keys(text: str) -> list[str]:
    return [a or b or c for a, b, c in _KEY.findall(fm_block(text) or "")]


def _say(capsys, line: str) -> None:
    with capsys.disabled():
        print(f"\nOBSERVED {line}", flush=True)


def _snapshot(note_id, path, api_sync, sync_vault_id, vaults) -> dict:
    note = api_sync.get_note(path)
    doc = read_server_doc(sync_vault_id, note_id)
    snap = {
        "version": note["version"],
        "server_text": hashlib.sha256(note["content"].encode()).hexdigest()[:8],
        "doc_state": hashlib.sha256(doc.state_vector.encode()).hexdigest()[:8],
        "order_entries": len(doc.order),
    }
    for name, vault in vaults.items():
        full = vault / path
        snap[f"mtime_{name}"] = full.stat().st_mtime_ns
        snap[f"file_{name}"] = hashlib.sha256(full.read_bytes()).hexdigest()[:8]
    return snap


async def _watch(capsys, stage, where, cdps) -> list[str]:
    """Watch a settled note, without triggering any sync, for writes nobody made.
    Returns the changes seen in the last QUIET_S: a save loop keeps them coming."""
    note_id, path, api_sync, _, _ = where
    for cdp in cdps:
        await cdp.enable_remote_logging()
    began = datetime.now(UTC)
    start = time.monotonic()
    last = first = _snapshot(*where)
    late, total = [], 0
    while (at := time.monotonic() - start) < WATCH_S:
        await asyncio.sleep(3)
        now = _snapshot(*where)
        changed = [k for k in now if now[k] != last[k]]
        if changed:
            total += 1
            at = time.monotonic() - start
            _say(capsys, f"{stage}: change at {at:.0f}s: {', '.join(changed)}")
            if at > WATCH_S - QUIET_S:
                late.append(f"{at:.0f}s {','.join(changed)}")
        last = now
    _say(
        capsys,
        f"{stage}: watched {WATCH_S}s, {total} changes, {len(late)} in the last "
        f"{QUIET_S}s; version {first['version']} -> {last['version']}; "
        f"order entries {first['order_entries']} -> {last['order_entries']}",
    )

    for cdp in cdps:
        await cdp.flush_remote_logs()
    rows = api_sync.list_logs(limit=1000, since=began.isoformat())
    hits: dict[str, int] = {}
    for row in rows:
        message = str(row.get("message") or "")
        if path in message or note_id in message:
            verb = " ".join(message.split()[:1])
            key = f"{row.get('category')}/{verb}"
            hits[key] = hits.get(key, 0) + 1
    _say(capsys, f"{stage}: plugin log rows fetched {len(rows)}, naming the note while watched: {hits}")

    server = subprocess.run(
        ["docker", "logs", "--since", began.isoformat(), os.environ["CI_ENGRAM_CONTAINER"]],
        capture_output=True, text=True, timeout=30,
    )
    lines = (server.stdout + server.stderr).splitlines()
    named = [ln for ln in lines if note_id in ln]
    bad = [ln for ln in lines if re.search(r"\berror\b|\[error\]", ln, re.I)]
    _say(
        capsys,
        f"{stage}: server log lines while watched {len(lines)}, "
        f"naming the note {len(named)}, errors {len(bad)}",
    )
    return late


def _shapes_lost(capsys, stage, where) -> list[str]:
    note_id, path, api_sync, sync_vault_id, vaults = where
    doc = read_server_doc(sync_vault_id, note_id)
    places = {
        "doc order": doc.order,
        "doc values": list(doc.values),
        "server text": _yaml_keys(api_sync.get_note(path)["content"]),
    }
    places |= {f"file {n}": _yaml_keys(read_note(v, path)) for n, v in vaults.items()}
    all_lost = []
    for place, keys in places.items():
        lost = sorted(set(SHAPES) - {k.strip() for k in keys})
        extra = sorted({k.strip() for k in keys} - set(SHAPES))
        _say(capsys, f"{stage}: {place}: lost {lost or 'none'}" + (f", unexpected {extra}" if extra else ""))
        all_lost += [f"{stage}: {place}: {key}" for key in lost]
    return all_lost


async def _observe_shapes(capsys, vault_a, vault_b, cdp_a, cdp_b, api_sync, sync_vault_id) -> list[str]:
    lost: list[str] = []
    path = _path()
    vaults = {"A": vault_a, "B": vault_b}
    block = "".join(f"{spelled}: {i}\n" for i, spelled in enumerate(SHAPES.values()))
    write_note(vault_a, path, f"---\n{block}---\n\nbody line\n")
    where = (api_sync.wait_for_note_id(path), path, api_sync, sync_vault_id, vaults)

    async def stage(name: str, marker: str, watch: bool = False) -> None:
        try:
            for vault in vaults.values():
                wait_for_content(vault, path, marker, timeout=DELIVERY_TIMEOUT)
            await _settle(api_sync, cdp_a, cdp_b)
            await asyncio.sleep(5)
        except (AssertionError, TimeoutError) as exc:
            _say(capsys, f"{name}: DID NOT SETTLE: {type(exc).__name__}")
            lost.append(f"{name}: did not settle")
        lost.extend(_shapes_lost(capsys, name, where))
        if watch:
            late = await _watch(capsys, name, where, (cdp_a, cdp_b))
            lost.extend(f"{name}: still saving at {at}" for at in late)
            lost.extend(_shapes_lost(capsys, f"{name}, after the watch", where))

    await stage("shapes 1 first sync", "body line")
    text = read_note(vault_a, path)
    write_note(vault_a, path, text.replace("body line", "body line, device edit"))
    await stage("shapes 2 device edit", "device edit")
    # What an MCP or REST edit does: the server re-reads the whole note's text.
    text = api_sync.get_note(path)["content"]
    api_sync.create_note(path, text.replace("device edit", "server edit"), overwrite=True)
    await stage("shapes 3 server-side edit", "server edit", watch=True)
    text = read_note(vault_a, path)
    write_note(vault_a, path, text.replace("server edit", "last edit"))
    await stage("shapes 4 device edit after it", "last edit", watch=True)
    # The names spelled bare (`2024:`, `true:`), which 0.119.1 answers with a 500.
    api_sync.create_note(path, f"---\n{block}---\n\nbare names rewrite\n", overwrite=True)
    await stage("shapes 5 server-side rewrite, bare names", "bare names rewrite", watch=True)
    return lost


async def _plain_notes_changed(capsys, vaults, cdps, api_sync) -> list[str]:
    """Ordinary notes must come through a REST rewrite exactly as sent."""
    wrong = []
    for name, fm in (
        ("plain properties", "---\ntitle: Plain\ncount: 3\ntags:\n  - one\n  - two\n---\n\n"),
        ("no properties", ""),
    ):
        path = _path()
        write_note(vaults["A"], path, fm + "first text\n")
        api_sync.wait_for_note_id(path)
        wait_for_content(vaults["B"], path, "first text", timeout=DELIVERY_TIMEOUT)
        await _settle(api_sync, *cdps)
        sent = fm + "second text\n"
        api_sync.create_note(path, sent, overwrite=True)
        for vault in vaults.values():
            wait_for_content(vault, path, "second text", timeout=DELIVERY_TIMEOUT)
        await _settle(api_sync, *cdps)
        places = {"server text": api_sync.get_note(path)["content"]}
        places |= {f"file {n}": read_note(v, path) for n, v in vaults.items()}
        bad = [f"{name}: {place} differs" for place, text in places.items() if text != sent]
        _say(capsys, f"{name}: after a REST rewrite: {bad or 'exactly as sent everywhere'}")
        wrong += bad
    return wrong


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


@pytest.mark.timeout(1200)
@pytest.mark.asyncio
async def test_quoted_keys_survive_first_sync_and_closed_edit(
    vault_a, vault_b, cdp_a, cdp_b, api_sync, sync_vault_id, capsys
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

    _say(capsys, f"main note: lost after first sync {after_first}, after closed edit {after_edit}")
    late = await _watch(capsys, "main note", where, (cdp_a, cdp_b))
    shapes_lost = await _observe_shapes(capsys, vault_a, vault_b, cdp_a, cdp_b, api_sync, sync_vault_id)

    shapes_lost += await _plain_notes_changed(
        capsys, {"A": vault_a, "B": vault_b}, (cdp_a, cdp_b), api_sync
    )

    # Both stages in one message: the first says who lost a key first.
    assert (after_first, after_edit) == ([], []), (
        "properties lost\nafter the first sync:\n  "
        + "\n  ".join(after_first or ["none"])
        + "\nafter the closed edit:\n  "
        + "\n  ".join(after_edit or ["none"])
    )
    assert read_note(vault_a, path) == edited, "sync rewrote the user's own file"
    assert late == [], f"the settled note keeps being saved: {late}"
    assert shapes_lost == [], "\n".join(shapes_lost)


@pytest.mark.asyncio
async def test_note_damaged_by_an_old_plugin_keeps_the_key_its_file_has(
    vault_a, vault_b, cdp_a, cdp_b, api_sync, sync_vault_id, capsys
):
    """The shape 1.45.0 left behind: the value in the doc, no order entry, and
    a file that still has the key. Staged in A's own doc, as a local change,
    then the plugin is reloaded (the update to a fixed version)."""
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

    deadline = time.monotonic() + DELIVERY_TIMEOUT
    while "yes" in read_server_doc(sync_vault_id, note_id).order:
        assert time.monotonic() < deadline, "the staged damage never reached the server"
        await asyncio.sleep(1)
    await _settle(api_sync, cdp_a, cdp_b)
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
    _say(capsys, f"damaged note: lost after the update {lost}")
    late = await _watch(capsys, "damaged note", where, (cdp_a, cdp_b))
    assert lost == [], "properties lost after the update:\n  " + "\n  ".join(lost)
    assert late == [], f"the settled note keeps being saved: {late}"
