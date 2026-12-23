"""Test 112: an attachment row at a note's path never harms the note.

Old servers stored `.md` and `.canvas` uploads as attachments. Plugin 1.45.1
and older then wrote the attachment's bytes over the local note at that path,
and trashed the note when the attachment was deleted (Engram-obsidian#802).
These tests run against real Obsidian and must FAIL on plugin 1.45.1.

The server now refuses such uploads and moves (Engram#3174), so the legacy row
is staged: a normal upload under a folder devices never sync, then a
repoint of that row to the note's path on the running backend node, followed by
the event an upload announced. The feed and the manifest read the row from the
database, so they need no staging. Deletes go through the normal REST route.
"""

import asyncio
import json
import time
from datetime import UTC, datetime
from pathlib import Path

import pytest

from helpers.backend_rpc import backend_rpc, vault_user_expr
from helpers.cdp import ENGINE_PATH, PLUGIN_PATH
from helpers.latency import DELIVERY_TIMEOUT
from helpers.sql import psql_one
from helpers.vault import (
    TINY_PNG,
    files_under,
    wait_for_file_gone,
    write_binary,
)

ROOT = "E2E/NoteGuard112"
KINDS = ["md", "canvas"]


@pytest.fixture(autouse=True)
async def _spies_off(cdp_a, cdp_b):
    """The devices outlive this file, so the spies come off even when a test
    fails halfway."""
    yield
    for cdp in (cdp_a, cdp_b):
        await cdp.disarm_vault_spy()
        await cdp.disarm_change_spy()


def _body(kind: str, text: str) -> str:
    if kind == "md":
        return f"# Guarded note\n{text}\n"
    node = {"id": "n1", "type": "text", "text": text,
            "x": 0, "y": 0, "width": 250, "height": 60}
    return json.dumps({"nodes": [node], "edges": []})


def _holds(kind: str, got: str | bytes, want: str) -> bool:
    """Markdown must match exactly. A canvas may be re-serialized by sync, so
    it must hold the same nodes and edges."""
    try:
        text = got.decode() if isinstance(got, bytes) else got
        if kind == "md":
            return text == want
        return json.loads(text) == json.loads(want)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return False


def _wait_for_body(vault: Path, path: str, kind: str, want: str) -> None:
    deadline = time.monotonic() + DELIVERY_TIMEOUT
    last = None
    while time.monotonic() < deadline:
        full = vault / path
        if full.exists():
            last = full.read_bytes()
            if _holds(kind, last, want):
                return
        time.sleep(0.3)
    raise TimeoutError(f"{path} never held {want!r}; last bytes: {last!r}")


def _wait_for_server_body(api, path: str, kind: str, want: str) -> None:
    deadline = time.monotonic() + DELIVERY_TIMEOUT
    note = None
    while time.monotonic() < deadline:
        note = api.get_note(path)
        if note is not None and _holds(kind, note.get("content", ""), want):
            return
        time.sleep(0.5)
    raise TimeoutError(f"server note {path} never held {want!r}; last: {note}")


def _assert_intact(vaults, api, path: str, kind: str, want: str, when: str) -> None:
    for name, vault in vaults:
        full = vault / path
        assert full.exists(), f"{when}: the note is gone from {name}"
        got = full.read_bytes()
        assert _holds(kind, got, want), f"{when}: {name}'s note was overwritten: {got!r}"
        folder = str(Path(path).parent)
        assert files_under(vault, folder) == {path}, (
            f"{when}: unexpected files on {name}: {files_under(vault, folder)}"
        )
    note = api.get_note(path)
    assert note is not None, f"{when}: the note is gone from the server"
    assert _holds(kind, note.get("content", ""), want), (
        f"{when}: the server note changed: {note.get('content')!r}"
    )


async def _assert_no_vault_harm(cdps, path: str) -> None:
    """No trash, rename or re-create of the note since the vault spies were
    armed. A trash followed by a re-download leaves nothing to see on disk."""
    for name, cdp in cdps:
        events = await cdp.disarm_vault_spy()
        hits = [e for e in events if path in (e["path"], e["old"])]
        assert not hits, f"{name} removed, moved or re-created the note: {hits}"
        await cdp.arm_vault_spy()


async def _synced_note(api, vault_a, vault_b, cdp_a, cdp_b, path, kind) -> str:
    """A note on A, B and the server, with both devices settled and spied on."""
    want = _body(kind, "written by the user")
    for cdp in (cdp_a, cdp_b):
        await cdp.wait_for_stream_connected()
    write_binary(vault_a, path, want.encode())
    _wait_for_server_body(api, path, kind, want)
    _wait_for_body(vault_b, path, kind, want)
    for cdp in (cdp_a, cdp_b):
        await cdp.trigger_full_sync()
        await cdp.arm_vault_spy()
        await cdp.arm_change_spy()
    return want


async def _upload_staging_row(api, cdp, path: str) -> tuple[str, str]:
    """Upload bytes that differ from the note under a root dot folder, which
    every device refuses, and return `(staging_path, vault_id)`."""
    staging = f".e2e-note-guard/{path.replace('/', '-')}.png"
    assert api.upload_attachment(staging, TINY_PNG, "image/png") == 200
    api.wait_for_attachment(staging)
    vault_id = await cdp.evaluate(f"{PLUGIN_PATH}.settings.vaultId")
    assert vault_id, "device has no vault id"
    return staging, vault_id


def _repoint_to_note_path(vault_id: str, staging: str, path: str, announce: bool) -> int:
    """Move the staged row onto `path` with the backend's own encryption, folder
    and sequence functions, and (if `announce`) broadcast the upload event.
    Returns the row's sequence number."""
    old, new, vid = (json.dumps(v) for v in (staging, path, vault_id))
    event = (
        'Engram.Sync.Broadcast.emit("sync:#{u.id}:" <> ' + vid + ', "note_changed", '
        '%{"event_type" => "upsert", "kind" => "attachment", "path" => ' + new + ", "
        '"vault_id" => ' + vid + ', "seq" => row.seq, "mime_type" => row.mime_type, '
        '"size_bytes" => row.size_bytes, "mtime" => Engram.FileTime.mtime(row), '
        '"content_hash" => row.content_hash, "id" => row.id, '
        '"updated_at" => row.updated_at}); '
    ) if announce else ""
    expr = (
        vault_user_expr(vault_id)
        + "{:ok, dek} = Engram.Crypto.get_dek(u); "
        "{:ok, fk} = Engram.Crypto.dek_filter_key(u); "
        "hmac = &Engram.Crypto.hmac_field(fk, &1); "
        f"{{:ok, row}} = Engram.Vaults.SeqGate.with_tenant(u.id, {vid}, fn -> "
        f"att = Engram.Attachments.fetch_existing(u, {vid}, hmac.({old})); "
        f"seq = Engram.Vaults.next_seq!({vid}); "
        f"{{:ok, ref}} = Engram.Folders.Rows.ensure(u, {vid}, "
        f"Engram.Notes.Helpers.extract_folder({new})); "
        f"cols = Engram.Attachments.path_attrs(dek, Engram.Crypto.RowFormat.fresh(att.id), {new}, "
        f"{{hmac.({new}), hmac.(Engram.Links.basename_key({new}))}}); "
        "ref_cols = Map.new(Engram.Folders.Rows.attachment_ref(ref, cols.path_nonce)); "
        "changes = cols |> Map.merge(ref_cols) |> Map.put(:seq, seq); "
        "att |> Ecto.Changeset.change(changes) |> Engram.Repo.update!() end); "
        + event
        + 'IO.puts("row_seq=#{row.seq}")'
    )
    out = backend_rpc(expr)
    assert "row_seq=" in out, f"staging the attachment row failed: {out}"
    return int(out.rsplit("row_seq=", 1)[1].split()[0])


def _delete_note_without_a_trace(api, path: str) -> None:
    """Delete the note, then drop its tombstone as the server's purge does in
    time: the change feed has nothing to replay, so a device that was away can
    only learn of it from the manifest."""
    note_id = api.wait_for_note_id(path)
    assert api.delete_note(path) == 200
    api.wait_for_note_gone(path)
    # Every child table cascades.
    gone = psql_one(
        f"DELETE FROM notes WHERE id = '{note_id}' RETURNING id",
        "drop tombstone",
    )
    assert note_id in gone, f"no tombstone row dropped for {path}: {gone!r}"


def _assert_row_listed(api, path: str) -> None:
    assert api.get_attachment(path, raw=True).content == TINY_PNG, (
        "staging: the server does not serve the attachment row at the note's path"
    )
    listed = [a["path"] for a in api.get_manifest()["attachments"]]
    assert path in listed, f"staging: manifest does not list the row: {listed}"


async def _delete_row_and_see_it(api, cdps, path: str) -> None:
    """Delete the attachment row over REST; every device gets the live event."""
    for _, cdp in cdps:
        await cdp.wait_for_stream_connected()
    assert api.delete_attachment(path) == 200
    api.wait_for_attachment_gone(path)
    for _, cdp in cdps:
        await cdp.wait_for_change(
            "handleStreamEvent", path=path, kind="attachment", deleted=True
        )


@pytest.mark.asyncio
@pytest.mark.parametrize("kind", KINDS)
async def test_attachment_row_never_overwrites_or_trashes_note(
    kind, vault_a, vault_b, cdp_a, cdp_b, api_sync
):
    """A gets the row as a live event, B (offline for it) from the catch-up
    feed. Then the row is deleted, the plugins restart, and the note is edited."""
    path = f"{ROOT}/row-{kind}/Guarded.{kind}"
    vaults = (("A", vault_a), ("B", vault_b))
    cdps = (("A", cdp_a), ("B", cdp_b))
    want = await _synced_note(api_sync, vault_a, vault_b, cdp_a, cdp_b, path, kind)
    staging, vault_id = await _upload_staging_row(api_sync, cdp_a, path)

    # The row appears while B is offline.
    await cdp_b.disconnect_stream()
    try:
        seq = _repoint_to_note_path(vault_id, staging, path, announce=True)
        _assert_row_listed(api_sync, path)
        await cdp_a.wait_for_change(
            "handleStreamEvent", path=path, kind="attachment", deleted=False, seq=seq
        )
    finally:
        await cdp_b.reconnect_stream()
    await cdp_b.trigger_catch_up()
    await cdp_b.wait_for_change(
        "applySyncChange", path=path, kind="attachment", deleted=False, seq=seq
    )
    _assert_intact(vaults, api_sync, path, kind, want, "after the row appeared")
    await _assert_no_vault_harm(cdps, path)

    await _delete_row_and_see_it(api_sync, cdps, path)
    for _, cdp in cdps:
        await cdp.trigger_catch_up()
    _assert_intact(vaults, api_sync, path, kind, want, "after the row was deleted")
    await _assert_no_vault_harm(cdps, path)

    # Plugin restart (persisted state reloaded) and a full sync.
    for _, cdp in cdps:
        await cdp.persist_plugin_data()
        await cdp.reload_plugin()
        await cdp.wait_for_stream_connected()
        await cdp.trigger_full_sync()
    _assert_intact(vaults, api_sync, path, kind, want, "after restart and full sync")
    await _assert_no_vault_harm(cdps, path)

    edited = _body(kind, "edited after it all")
    write_binary(vault_a, path, edited.encode())
    _wait_for_server_body(api_sync, path, kind, edited)
    _wait_for_body(vault_b, path, kind, edited)


@pytest.mark.asyncio
@pytest.mark.parametrize("kind", KINDS)
async def test_attachment_delete_alone_keeps_the_note(
    kind, vault_a, vault_b, cdp_a, cdp_b, api_sync
):
    """A device that never took the row in still gets its delete event, which
    names only the path. Separate from the test above so the delete is proven
    on its own, not behind the overwrite."""
    path = f"{ROOT}/delete-{kind}/Guarded.{kind}"
    vaults = (("A", vault_a), ("B", vault_b))
    cdps = (("A", cdp_a), ("B", cdp_b))
    want = await _synced_note(api_sync, vault_a, vault_b, cdp_a, cdp_b, path, kind)
    staging, vault_id = await _upload_staging_row(api_sync, cdp_a, path)
    _repoint_to_note_path(vault_id, staging, path, announce=False)
    _assert_row_listed(api_sync, path)

    await _delete_row_and_see_it(api_sync, cdps, path)
    _assert_intact(vaults, api_sync, path, kind, want, "after the row was deleted")
    await _assert_no_vault_harm(cdps, path)


@pytest.mark.asyncio
@pytest.mark.parametrize("kind", KINDS)
async def test_leftover_attachment_record_survives_restart(
    kind, obsidian_b, vault_a, vault_b, cdp_a, cdp_b, api_sync
):
    """The manifest delete pass after an upgrade. An old plugin recorded the
    attachment's sync row on the note; the server holds no note there and no
    delete event is left to replay. The note must be kept and uploaded.

    The second note is the control: same server state, but its record proves
    the server once held it as a note, so the pass must trash it. That shows
    the pass really ran over both.

    `lastSync` is staged too. The socket-era plugin never advances it, so it is
    empty on a fresh test device and every startup sweep then re-uploads every
    file. On 1.45.1 that upload raced the pass: the note was back on the server
    in time, or was trashed and downloaded again, and the test saw no loss. A
    device upgraded from an older plugin has a `lastSync`, and its sweep skips
    a recorded note that did not change since, so the pass trashed the only copy.
    """
    folder = f"{ROOT}/restart-{kind}"
    path = f"{folder}/Guarded.{kind}"
    control = f"{folder}/Control.{kind}"
    want = await _synced_note(api_sync, vault_a, vault_b, cdp_a, cdp_b, path, kind)
    write_binary(vault_a, control, _body(kind, "control").encode())
    _wait_for_body(vault_b, control, kind, _body(kind, "control"))
    await cdp_b.trigger_full_sync()
    await cdp_b.persist_plugin_data()
    last_sync = await cdp_b.get_last_sync()

    obsidian_b.stop(keep_config=True)
    try:
        for doomed in (path, control):
            _delete_note_without_a_trace(api_sync, doomed)
            # Else A's old copy would pass for the upload checked at the end.
            wait_for_file_gone(vault_a, doomed)

        def as_old_plugin_left_it(data):
            rows = data["syncState"]
            assert path in rows and control in rows, f"no sync rows: {sorted(rows)}"
            rows[path] = {"hash": 7, "serverHash": "left-by-an-attachment-row"}
            rows[control]["serverNote"] = True
            data["lastSync"] = datetime.now(UTC).isoformat()

        obsidian_b.mutate_data_json(as_old_plugin_left_it)
    finally:
        await obsidian_b.async_start(restart=True)

    try:
        await cdp_b.wait_for_stream_connected()
        await cdp_b.trigger_full_sync()
        wait_for_file_gone(vault_b, control)
        assert (vault_b / path).exists(), "B trashed the note after the restart"

        # The kept note is uploaded by a sweep after the pass that kept it.
        deadline = time.monotonic() + DELIVERY_TIMEOUT
        while api_sync.get_note(path) is None and time.monotonic() < deadline:
            await cdp_b.trigger_full_sync()
            await asyncio.sleep(1)
        _wait_for_server_body(api_sync, path, kind, want)
        _wait_for_body(vault_b, path, kind, want)
        _wait_for_body(vault_a, path, kind, want)
    finally:
        await cdp_b.evaluate(f"{ENGINE_PATH}.setLastSync({json.dumps(last_sync or '')})")
