"""Test 113: a note renamed and edited offline, then a restart, keeps its text once.

Engram-obsidian#833 (fix: Engram-obsidian#844). While a rename waits for the
server, the server still has the note at its old path. After a restart the
plugin found the renamed file's edit, took the note for one the server does not
have, and put the whole file into an empty note document. Once connected the
server merged that with its own copy: the old text was there twice, everywhere.

What the bug needs, and how the test makes sure of it:
  * a note this device only ever caught up on, so its document has no history:
    B is offline until A's note and its live update are out, and never opens it;
  * a rename that is saved but not sent: `relocating` on its row in data.json;
  * a startup pass that looks for edited files before the socket is up. Against
    a local server that is a race, so B's sockets stay refused until it is done.
  * that pass really running. The plugin skips it when its note documents
    (`crdtManager`) are not ready by then, and they wait for a server reply and
    the wasm core, a few milliseconds either way. Skipped, the file is read only
    after the rename has landed, and the text is there once even with the bug
    (run 51339595247). So the test holds the pass until the documents are
    ready, the order a slower manifest reply gives, and records what it read.

`reload` restarts only the plugin and uses the suite's own A and B. `quit` and
`kill` restart Obsidian itself, on a pair of their own (`fresh_instance_pair`),
so the shared devices are never stopped here.

Not covered: a kill before the rename is saved (the next start cannot know of
it), an open editor, and a new note made at the old name.
"""

from __future__ import annotations

import asyncio
import json
import time
import uuid

import pytest

from helpers.cdp import PLUGIN_ID, PLUGIN_PATH
from helpers.fanout import wait_fanout_sent
from helpers.folder_ops import run_cleanup
from helpers.latency import DELIVERY_TIMEOUT
from helpers.vault import files_under, read_note, wait_for_content, write_note

# Server and both devices must agree on one state for this long.
SETTLE_S = 10


async def _wait_saved_row(inst, cdp, path: str, field: str) -> None:
    def has_field(data: dict) -> bool:
        return ((data.get("syncState") or {}).get(path) or {}).get(field) is not None

    await inst.wait_for_saved_data(cdp, has_field, f"`{field}` on the row of {path}", timeout=30)


# Runs before the plugin loads. Obsidian puts a new instance into
# `app.plugins.plugins` before it calls onload, so a setter there gets hold of
# it before any startup code. What the pass did stays in `window.__e2ePass`.
_WATCH_STARTUP_PASS = """
(() => {
    const id = %s, all = app.plugins.plugins;
    if (all[id]) throw new Error('the plugin is loaded already: too late to watch');
    const pass = window.__e2ePass = { state: 'not started', notes: {} };
    const undo = [];
    window.__e2eStopWatching = () => {
        undo.splice(0).forEach((step) => step());
        // Still our setter when no plugin instance came: a later load is not ours.
        if (!all[id]) delete all[id];
        delete window.__e2ePass;
        delete window.__e2eStopWatching;
    };
    const watch = (manager) => {
        const { projectedText, applyLocalEdit } = manager;
        undo.push(() => Object.assign(manager, { projectedText, applyLocalEdit }));
        const note = (docId) => (pass.notes[docId] ??= {});
        manager.projectedText = async function (docId) {
            const text = await projectedText.apply(this, arguments);
            note(docId).text = text;
            return text;
        };
        manager.applyLocalEdit = async function (docId) {
            try {
                return await applyLocalEdit.apply(this, arguments);
            } finally {
                note(docId).offered = true;
            }
        };
    };
    Object.defineProperty(all, id, {
        configurable: true,
        enumerable: false,
        get: () => undefined,
        set: (plugin) => {
            Object.defineProperty(all, id, {
                configurable: true, enumerable: true, writable: true, value: plugin,
            });
            const before = plugin.reconcileThenReplayGateJournal;
            undo.push(() => { plugin.reconcileThenReplayGateJournal = before; });
            plugin.reconcileThenReplayGateJournal = async function () {
                await before.apply(this, arguments);
                pass.state = 'waiting for crdtManager';
                for (let i = 0; !plugin.crdtManager && i < 1500; i++) {
                    await new Promise((done) => setTimeout(done, 20));
                }
                if (!plugin.crdtManager) return;
                watch(plugin.crdtManager);
                pass.state = 'running';
            };
        },
    });
    return true;
})()
""" % json.dumps(PLUGIN_ID)


async def _start_offline_and_watched(cdp) -> None:
    await cdp.refuse_socket()
    await cdp.evaluate(_WATCH_STARTUP_PASS)


async def _wait_startup_pass(cdp, note_id: str, disk: str) -> None:
    """Poll until the startup pass has dealt with the note's edited file: it
    offered the text to the note's document, or found it there already."""
    deadline = time.monotonic() + 60
    while True:
        seen = await cdp.evaluate("window.__e2ePass ?? null")
        note = ((seen or {}).get("notes") or {}).get(note_id) or {}
        if note.get("offered") or note.get("text") == disk:
            return
        assert time.monotonic() < deadline, (
            f"precondition: the startup pass never read the note: {seen}"
        )
        await asyncio.sleep(0.5)


async def _stop_watching(cdp) -> None:
    """Take the hooks off again: B is shared, later tests get the plain plugin."""
    await cdp.evaluate("(window.__e2eStopWatching?.(), true)")


async def _load_if_missing(cdp) -> None:
    """A reload that failed halfway leaves the plugin disabled."""
    if not await cdp.evaluate(f"!!{PLUGIN_PATH}"):
        await cdp.reload_plugin()


def _snapshot(api, vaults: dict, folder: str) -> dict[str, dict[str, str]]:
    """{place: {path: text}} under `folder` for the server and each device."""
    paths = [n["path"] for n in api.get_manifest()["notes"] if n["path"].startswith(f"{folder}/")]
    places = {"server": {p: (api.get_note(p) or {}).get("content", "") for p in paths}}
    for who, vault in vaults.items():
        places[who] = {p: read_note(vault, p) for p in files_under(vault, folder)}
    return places


async def _wait_settled(
    api, vaults: dict, folder: str, edit: str
) -> tuple[dict[str, dict[str, str]], bool]:
    """Poll until server and devices hold the same files, with `edit` among
    them, unchanged for SETTLE_S. Returns the last state and whether that
    happened: the caller's checks say what is wrong with it."""
    deadline = time.monotonic() + DELIVERY_TIMEOUT
    places: dict = {}
    agreed: dict | None = None
    since = 0.0
    while time.monotonic() < deadline:
        whole = True
        try:
            places = _snapshot(api, vaults, folder)
        except FileNotFoundError:  # moved between listing and read
            whole = False
        same = whole and all(notes == places["server"] for notes in places.values())
        if not (same and any(edit in text for text in places["server"].values())):
            agreed = None
        elif places != agreed:
            agreed, since = places, time.monotonic()
        elif time.monotonic() - since >= SETTLE_S:
            return places, True
        await asyncio.sleep(1)
    return places, False


def _problems(places: dict, new: str, base: str, edit: str, peer: str | None) -> list[str]:
    found = []
    for who, notes in places.items():
        if notes != places["server"]:
            found.append(f"{who} differs from the server")
        if new not in notes:
            found.append(f"{who}: nothing at the new name")
        # Edits on two devices may leave one conflict copy; else nothing extra.
        extra = sorted(set(notes) - {new})
        if len(extra) > (1 if peer else 0) or any("(conflict" not in p for p in extra):
            found.append(f"{who}: unexpected files {extra}")
        for path, text in notes.items():
            if (n := text.count(base)) != 1:
                found.append(f"{who}: base text {n} times in {path}")
        if (n := sum(text.count(edit) for text in notes.values())) != 1:
            found.append(f"{who}: offline line {n} times")
        if peer and (n := notes.get(new, "").count(peer)) != 1:
            found.append(f"{who}: the other device's line {n} times in the note")
    return found


async def _rename_edit_restart(
    inst_a, inst_b, cdp_a, cdp_b, api, restart, peer_edits: bool
) -> None:
    run = uuid.uuid4().hex[:12]
    folder = f"E2E/RenameRestart113-{run}"
    old, new = f"{folder}/old.md", f"{folder}/new.md"
    base, edit = f"base text {run}", f"offline line {run}"
    peer = f"other device {run}" if peer_edits else None

    try:
        # B learns of the note from catch-up, never live.
        await cdp_b.refuse_socket()
        await cdp_b.disconnect_stream()
        write_note(inst_a.vault_path, old, f"# Note\n\n{base}\n")
        note_id = api.wait_for_note_id(old)
        # The note can be read before its live update is sent. B back online by
        # then gets it live, and its document has a history (#3367).
        await wait_fanout_sent(cdp_a, api, note_id)
        await cdp_b.allow_socket()
        await cdp_b.reconnect_stream()
        await cdp_b.wait_for_stream_connected()
        wait_for_content(inst_b.vault_path, old, base)
        await _wait_saved_row(inst_b, cdp_b, old, "crdtHead")
        history = await cdp_b.evaluate(
            f"{PLUGIN_PATH}.crdtManager.hasAnyHistoryTransient('{note_id}')", await_promise=True
        )
        assert history is False, f"precondition: B's document must have no history: {history}"

        await cdp_b.refuse_socket()
        await cdp_b.disconnect_stream()
        await cdp_b.rename_file(old, new)
        edited = f"# Note\n\n{base}\n\n{edit}\n"
        await cdp_b.vault_write(new, edited)
        await _wait_saved_row(inst_b, cdp_b, new, "relocating")
        if peer:
            write_note(inst_a.vault_path, old, f"# Note\n\n{peer}\n\n{base}\n")
            api.wait_for_note_content(old, peer)

        await restart()
        assert await cdp_b.evaluate(f"!!{PLUGIN_PATH}.settings.apiKey") is True, (
            "precondition: B lost its login in the restart"
        )
        await _wait_startup_pass(cdp_b, note_id, edited)
        await _stop_watching(cdp_b)
        assert not await cdp_b.check_stream_connected(), "precondition: B must start offline"
        assert api.get_note(old) and not api.get_note(new), (
            "precondition: the server must not have the rename before B reconnects"
        )
    except BaseException:
        # The reload cases run on the suite's shared B: never leave it offline,
        # hooked or without its plugin.
        await run_cleanup(
            True,
            ("stop watching B", lambda: _stop_watching(cdp_b)),
            ("allow B's socket", cdp_b.allow_socket),
            ("load B's plugin", lambda: _load_if_missing(cdp_b)),
            ("reconnect B", cdp_b.reconnect_stream),
        )
        raise

    await cdp_b.allow_socket()
    await cdp_b.reconnect_stream()
    await cdp_b.wait_for_stream_connected()
    await cdp_b.wait_for_crdt_queue_drain(timeout=60)
    vaults = {"A": inst_a.vault_path, "B": inst_b.vault_path}
    places, settled = await _wait_settled(api, vaults, folder, edit)
    problems = _problems(places, new, base, edit, peer)
    if not settled:
        problems.append(f"server and devices never agreed for {SETTLE_S} s")
    assert not problems, f"{problems}\nstate: {places}"
    assert api.wait_for_note_id(new) == note_id, "the rename made a second note"


@pytest.mark.asyncio
@pytest.mark.parametrize("peer_edits", [False, True], ids=["alone", "peer_edit"])
async def test_plugin_reload_keeps_the_text_once(
    peer_edits, obsidian_a, obsidian_b, cdp_a, cdp_b, api_sync
):
    await cdp_a.wait_for_stream_connected()
    await cdp_b.wait_for_stream_connected()

    async def restart() -> None:
        await cdp_b.reload_plugin(before_load=lambda: _start_offline_and_watched(cdp_b))

    await _rename_edit_restart(obsidian_a, obsidian_b, cdp_a, cdp_b, api_sync, restart, peer_edits)


@pytest.mark.asyncio
@pytest.mark.parametrize("kill", [False, True], ids=["quit", "kill"])
async def test_obsidian_restart_keeps_the_text_once(kill, fresh_instance_pair, resumed_api):
    inst_a, inst_b, cdp_a, cdp_b = fresh_instance_pair
    await cdp_a.wait_for_stream_connected()
    await cdp_b.wait_for_stream_connected()

    if kill:
        # The login is in the profile's localStorage, which Chromium writes to
        # disk lazily: killed seconds after its first start, B comes back signed
        # out. A clean quit first saves it, like a login from an earlier day.
        inst_b.stop(keep_config=True)
        await inst_b.async_start(restart=True)
        await cdp_b.wait_for_stream_connected()

    async def restart() -> None:
        inst_b.stop(keep_config=True, kill=kill)
        await inst_b.async_start(
            restart=True, before_plugin=lambda: _start_offline_and_watched(cdp_b)
        )

    await _rename_edit_restart(
        inst_a, inst_b, cdp_a, cdp_b, resumed_api, restart, peer_edits=False
    )
