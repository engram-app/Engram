#!/usr/bin/env python3
"""REST driver for the rollback-compat workflow (.github/workflows/rollback-compat.yml).

The workflow boots OLD, then NEW, then OLD again on one database (a real
upgrade followed by a rollback). This script is the client side of each phase:

  seed-old    On OLD, before the upgrade: a self-host user, a vault and two
              marker-era explicit folders ("Legacy", "Legacy/Child"). NEW's
              boot stamps them (`explicit_seq = 0`); the workflow checks that.
  seed-new    On NEW, every writer that makes or keeps a row explicit: create,
              move, nested rename, a root-only rename that leaves a child's
              path hash stale ("Legacy" -> "Renamed"), a folder a note
              implied first, a batch create, a revive, a trash restore, a
              merge restore and a rename onto an occupied folder (a merge). Snapshots the tree's (id, parent_id) per folder.
              `--fault unstamped-row` also creates "Unstamped", which the
              workflow then unstamps in SQL (what a missing stamp leaves).
  verify-old  On OLD after the rollback: /folders/explicit and the vault
              tree list exactly the seeded set with NEW's ids and parents,
              then a rename and a delete through OLD and both again.
  seed-read-switch, view-read-switch, verify-read-switch
              The notes-read-switch pair: NEW's write paths (nested creates,
              rename, move, folder rename, deletes by path, batch, id and
              folder, refused writes onto a taken path), NEW's view of every
              note per read surface, then OLD's view judged against it.
              The path-write-stop pair reuses all three; `--old-deletes`
              adds OLD's deletes of the notes NEW left keyless.

State (API key, vault id, expected folders) lives in a 0600 JSON file the
workflow keeps in $RUNNER_TEMP; nothing secret is printed.
"""

from __future__ import annotations

import argparse
import json
import os
import posixpath
import sys
import time
import uuid
from urllib.parse import quote

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from helpers.api import ApiClient  # noqa: E402
from helpers.auth_provider import LocalAuthProvider  # noqa: E402

LEGACY = ["Legacy", "Legacy/Child"]


def _load(state: str) -> dict:
    with open(state) as f:
        return json.load(f)


def _save(state: str, data: dict) -> None:
    fd = os.open(state, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f)


def _client(api_url: str, data: dict) -> ApiClient:
    return ApiClient(api_url, data["api_key"]).with_vault(data["vault_id"])


def _expect(what: str, status: int, ok: tuple[int, ...]) -> None:
    if status not in ok:
        raise SystemExit(f"{what}: HTTP {status}, want one of {ok}")


def seed_old(api_url: str, state: str, notes: bool = False) -> None:
    email = f"rollback-compat-{uuid.uuid4().hex[:12]}@example.com"
    _, api_key = LocalAuthProvider(api_url).provision_user(email, uuid.uuid4().hex)
    vault, status = ApiClient(api_url, api_key).register_vault("rollback-compat", uuid.uuid4().hex)
    _expect("register vault", status, (200, 201))
    data = {"api_key": api_key, "vault_id": str(vault["id"])}
    client = _client(api_url, data)
    for folder in LEGACY:
        _expect(f"create {folder}", client.create_folder(folder), (200, 201))
    if notes:
        # Notes at the root, in an explicit folder, and deep under one.
        seeded = ("root-note.md", "Legacy/note.md", "Legacy/Child/deep/note.md")
        for path in seeded:
            client.create_note(path, f"seeded on OLD: {path}")  # raises on any non-2xx
        listed = {n["path"] for n in client.get_vault_tree().get("notes") or []}
        if not set(seeded) <= listed:
            raise SystemExit(f"seed-old: OLD does not list its own notes {sorted(set(seeded) - listed)}")
    data["expected"] = sorted(LEGACY)
    _save(state, data)
    print(f"seed-old: created {LEGACY}")


def _mcp(client: ApiClient, data: dict, tool: str, args: dict) -> dict:
    return client.mcp_tool(tool, {"vault_id": data["vault_id"], **args})["structuredContent"]


def _delete_op(client: ApiClient, data: dict, folder: str) -> str:
    op = _mcp(client, data, "delete_folder", {"folder": folder}).get("delete_op_id")
    if not op:
        raise SystemExit(f"MCP delete_folder {folder}: no delete_op_id")
    return op


def seed_new(api_url: str, state: str, fault: str) -> None:
    """Every NEW writer that makes or keeps a row explicit, once each."""
    data = _load(state)
    client = _client(api_url, data)
    # create: a root, a nested folder, one to move.
    for folder in ("Root", "Root/Nested", "Mover"):
        _expect(f"create {folder}", client.create_folder(folder), (200, 201))
    # move, nested rename, root-only rename (leaves Legacy/Child's path hash stale).
    _expect("move Mover -> Root/Moved", client.rename_folder("Mover", "Root/Moved"), (200,))
    _expect("rename Root/Nested -> Root/Inner", client.rename_folder("Root/Nested", "Root/Inner"), (200,))
    _expect("rename Legacy -> Renamed", client.rename_folder("Legacy", "Renamed"), (200,))
    # A folder a note implied first, then made explicit (an existing implicit row).
    client.create_note("Implied/note.md", "implied by a note")
    _expect("create Implied", client.create_folder("Implied"), (200, 201))
    # Batch create (the plugin's push path): two leaves, their parent stays implicit.
    resp = client.session.post(
        f"{client.base_url}/folders/batch", json={"folders": ["Batch/One", "Batch/Two"]}, timeout=10
    )
    _expect("batch create Batch/One, Batch/Two", resp.status_code, (200, 201))
    # Revive: delete, then create at the same path.
    _expect("create Revived", client.create_folder("Revived"), (200, 201))
    _expect("delete Revived", client.delete_folder("Revived"), (200, 204))
    _expect("re-create Revived", client.create_folder("Revived"), (200, 201))
    # Trash restore.
    _expect("create Trashed", client.create_folder("Trashed"), (200, 201))
    _mcp(client, data, "restore_deleted", {"op_id": _delete_op(client, data, "Trashed")})
    # Merge restore: restore a deleted folder onto a live one at its path (the keeper).
    _expect("create Merged", client.create_folder("Merged"), (200, 201))
    merged_orig = _id(client, "Merged")
    op = _delete_op(client, data, "Merged")
    _expect("re-create Merged", client.create_folder("Merged"), (200, 201))
    merged_new = _id(client, "Merged")
    _mcp(client, data, "restore_deleted", {"op_id": op})
    merged = _id(client, "Merged")
    if merged_orig == merged_new or merged not in (merged_orig, merged_new):
        raise SystemExit(f"merge restore: Merged ids orig={merged_orig} new={merged_new} after={merged}")
    # Rename merge (Rows.retire/2): an explicit folder holding a note renamed
    # onto a path only a NESTED note occupies (a note directly in Dup makes
    # the rename gate answer 409): Rows.rename/4 merges the subtree, its note
    # moves under Dup, and the implicit Dup row takes the explicit flag.
    client.create_note("Dup/inner/x.md", "occupies Dup only below it")
    _expect("create Src", client.create_folder("Src"), (200, 201))
    client.create_note("Src/a.md", "moves into Dup with the merge")
    src = _id(client, "Src")
    _expect("rename Src -> Dup (merge)", client.rename_folder("Src", "Dup"), (200,))
    dup = _id(client, "Dup")
    if dup == src:
        raise SystemExit(f"rename merge: Dup kept Src's id {src}, so nothing merged")
    paths = {r["path"] for r in client.get_vault_tree().get("notes") or []}
    if "Dup/a.md" not in paths or "Src/a.md" in paths:
        raise SystemExit(f"rename merge: Src/a.md did not move under Dup ({sorted(p for p in paths if 'a.md' in p)})")
    # The workflow checks these rows in SQL: the survivor stamped, the other retired.
    data["merges"] = {
        "merge_restore": {"live": merged, "retired": merged_new if merged == merged_orig else merged_orig},
        "rename_merge": {"live": dup, "retired": src},
    }
    expected = {
        "Renamed", "Renamed/Child", "Root", "Root/Inner", "Root/Moved", "Implied",
        "Batch/One", "Batch/Two", "Revived", "Trashed", "Merged", "Dup",
    }
    if fault in ("unstamped-row", "vault-lock"):
        # Created LAST: the workflow unstamps the newest explicit row by id (uuidv7).
        _expect("create Unstamped", client.create_folder("Unstamped"), (200, 201))
        expected.add("Unstamped")
    data["expected"] = sorted(expected)
    tree = client.get_vault_tree()
    data["tree"] = _tree_rows(tree)
    # Every live note NEW serves, by id: verify-old's read-back must find
    # exactly these (a short or empty listing is a failure, not "0 of 0").
    data["notes"] = {str(n["id"]): n["path"] for n in tree.get("notes") or []}
    if not data["notes"]:
        raise SystemExit("seed-new: NEW's tree lists no notes, so the read-back would prove nothing")
    errors = _check(client, expected, "NEW after seeding", data["tree"])
    if errors:
        raise SystemExit("NEW's own listings do not match its seed: " + "; ".join(errors))
    _save(state, data)
    print(f"seed-new: expected explicit folders {data['expected']}")


def _id(client: ApiClient, name: str) -> str:
    ident = _tree_rows(client.get_vault_tree()).get(name, [None])[0]
    if not ident:
        raise SystemExit(f"{name}: no id in the vault tree")
    return ident


def _ancestors(path: str) -> set[str]:
    out = set()
    d = posixpath.dirname(path)
    while d:
        out.add(d)
        d = posixpath.dirname(d)
    return out


def _tree_rows(tree: dict) -> dict[str, list]:
    """Tree folders by name: [id, parent_id], what a client keys on."""
    return {f["name"]: [f.get("id"), f.get("parent_id")] for f in tree.get("folders") or [] if f["name"]}


def _check(client: ApiClient, expected: set[str], label: str, rows: dict | None = None) -> list[str]:
    """Explicit names equal `expected`; tree folders are those plus every
    file's folders; with `rows`, each tree folder keeps the id and parent
    id NEW served."""
    errors = []
    explicit = client.get_explicit_folders()
    if explicit != expected:
        errors.append(
            f"{label}: /folders/explicit missing {sorted(expected - explicit)}, "
            f"extra {sorted(explicit - expected)}"
        )
    tree = client.get_vault_tree()
    got = _tree_rows(tree)
    # The tree lists explicit folders and every folder holding a file (an
    # empty implicit parent, like Batch, is not listed).
    want = set(expected)
    for r in (tree.get("notes") or []) + (tree.get("attachments") or []):
        want |= _ancestors(r["path"])
    if set(got) != want:
        errors.append(
            f"{label}: /vault/tree folders missing {sorted(want - set(got))}, "
            f"extra {sorted(set(got) - want)}"
        )
    for name, ids in sorted((rows or {}).items()):
        if name in got and got[name] != ids:
            errors.append(f"{label}: {name} is {got[name]} (id, parent_id), NEW served {ids}")
    print(f"{label}: explicit={sorted(explicit)} tree={sorted(got)}")
    return errors


def _smoke_writes(client: ApiClient, data: dict) -> list[str]:
    """OLD's write and read paths on NEW's schema: folder create, note
    write and read, MCP list_folder and a (recent-mode) MCP search."""
    errors = []
    path, body = "PostRollback/n.md", "written by OLD after the rollback"
    if client.create_folder("PostRollback") not in (200, 201):
        errors.append("create PostRollback on OLD failed")
    try:
        client.create_note(path, body)
        note = client.get_note(path) or {}
        if body not in (note.get("content") or ""):
            errors.append(f"read back {path} on OLD: content {str(note.get('content'))[:80]!r}")
        listed = json.dumps(_mcp(client, data, "list_folder", {"folder": "PostRollback"}))
        if path not in listed and "n.md" not in listed:
            errors.append(f"MCP list_folder PostRollback on OLD does not list {path}: {listed[:200]}")
        found = json.dumps(_mcp(client, data, "search_notes", {"folder": "PostRollback", "limit": 5}))
        if path not in found:
            errors.append(f"MCP search_notes on OLD does not find {path}: {found[:200]}")
        moved = "PostRollback/m.md"
        status = client.rename_note(path, moved)
        got = client.get_note(moved) or {}
        if status != 200 or body not in (got.get("content") or ""):
            errors.append(f"rename {path} -> {moved} on OLD: HTTP {status}, not readable at the new path")
        # The workflow checks this row's name_key in SQL (OLD's write under NEW's trigger).
        data["post_rollback_id"] = str(got.get("id") or "")
    except Exception as e:  # any failure is a finding, reported with the rest (not swallowed)
        errors.append(f"OLD note/MCP smoke raised {type(e).__name__}: {str(e)[:200]}")
    print(f"OLD write smoke: {len(errors)} errors")
    return errors


def _read_every_note(client: ApiClient, want: dict[str, str], fault: str = "none") -> list[str]:
    """OLD's tree must list exactly the notes NEW served (`want`, id -> path),
    and each must read back by its path as the same id: a path lookup goes
    through path_hmac, which a later release may leave NULL."""
    errors = []
    notes = client.get_vault_tree().get("notes") or []
    if fault == "zero-notes":
        # Red proof of the floor: OLD's tree as if it listed no note.
        print(f"fault zero-notes: dropped {len(notes)} listed notes")
        notes = []
    listed = {str(n["id"]): n["path"] for n in notes}
    if not want or listed != want:
        errors.append(
            f"OLD's tree lists {len(listed)} notes, NEW served {len(want)}: "
            f"missing {sorted(set(want) - set(listed))}, extra {sorted(set(listed) - set(want))}, "
            f"moved {sorted(i for i in set(want) & set(listed) if want[i] != listed[i])}"
        )
    read = 0
    for ident, path in sorted(listed.items()):
        got = client.get_note(path)
        if got and str(got.get("id")) == ident:
            read += 1
        else:
            errors.append(f"note {ident} listed at {path} but OLD does not read it there (got {got and got.get('id')})")
    print(f"OLD read {read} of {len(want)} notes NEW served back by path ({len(listed)} listed)")
    return errors


def verify_old(api_url: str, state: str, writes: bool = False, read_notes: bool = False, fault: str = "none") -> None:
    data = _load(state)
    client = _client(api_url, data)
    expected = set(data["expected"])
    rows = data["tree"]
    errors = _check(client, expected, "after rollback", rows)

    status = client.rename_folder("Root/Inner", "Root/Inner2")
    if status != 200:
        errors.append(f"rename Root/Inner -> Root/Inner2 on OLD: HTTP {status}")
    status = client.delete_folder("Root/Moved")
    if status not in (200, 204):
        errors.append(f"delete Root/Moved on OLD: HTTP {status}")
    expected = (expected - {"Root/Inner", "Root/Moved"}) | {"Root/Inner2"}
    # The renamed folder keeps its id and parent; the rest are untouched.
    rows = {k: v for k, v in rows.items() if k not in ("Root/Inner", "Root/Moved")}
    rows["Root/Inner2"] = data["tree"].get("Root/Inner")
    errors += _check(client, expected, "after OLD rename + delete", rows)
    if read_notes:
        errors += _read_every_note(client, data.get("notes") or {}, fault)
    if writes:
        errors += _smoke_writes(client, data)
        errors += _check(client, expected | {"PostRollback"}, "after OLD writes", rows)

    _save(state, data)
    for e in errors:
        print(f"::error::{e}")
    if errors:
        raise SystemExit(1)
    print("verify-old: listings match")


# --- notes-read-switch pair: NEW (release M) writes, OLD (L) reads them back ---

RS_CHECKS = (
    "nested-creates", "rename-move", "folder-rename", "deletes-tombstones",
    "conflict-refusals", "dek-rotation-decrypt", "view-tree", "view-listing",
    "view-manifest", "view-get-by-path", "view-get-by-id", "view-catchup",
    "read-every-note",
)


def _live(client: ApiClient) -> dict[str, str]:
    """The vault tree's live notes, id -> path."""
    return {str(n["id"]): n["path"] for n in client.get_vault_tree().get("notes") or []}


def seed_read_switch(api_url: str, state: str) -> None:
    """Every write path release M changed, through REST: nested creates, a
    rename and a move, a folder rename, deletes (by path, batch, by id,
    folder), a re-create at a just-deleted path, and refused writes onto a
    taken path. Records what each should leave for the judge."""
    data = _load(state)
    c = _client(api_url, data)
    # OLD's live notes before any NEW write (its seeds and the vault's welcome note).
    before = set(_live(c))
    created = (
        "N1/shallow.md", "N1/N2/N3/deep.md", "A/one.md", "A/B/two.md", "A/B/C/three.md",
        "A/B/C/four.md", "Del/x.md", "Del/y.md", "Bulk/p.md", "Bulk/q.md", "Gone/r.md",
        "Gone/s.md", "Gone/deep/t.md", "ById/n.md", "Taken/t.md", "Taken/u.md",
    )
    for path in created:
        c.create_note(path, f"written by NEW: {path}")  # raises on any non-2xx
    # An edit: a content write onto an existing row.
    c.create_note("N1/shallow.md", "edited by NEW", overwrite=True)
    start = _live(c)
    idof = {p: i for i, p in start.items()}
    missing = sorted(set(created) - set(idof))
    if missing:
        raise SystemExit(f"seed-read-switch: NEW does not list its own creates {missing}")
    expect: dict[str, dict[str, str]] = {
        # Nested creates left alone, and OLD's own deep note.
        "nested-creates": {idof[p]: p for p in ("N1/shallow.md", "N1/N2/N3/deep.md", "Legacy/Child/deep/note.md")},
    }
    # (2) a rename in place, a move across folders, and a move of OLD's note.
    moves = {"A/one.md": "A/one-renamed.md", "A/B/two.md": "Moved/two.md", "Legacy/note.md": "Moved/legacy.md"}
    for old, new in moves.items():
        _expect(f"rename {old} -> {new}", c.rename_note(old, new), (200,))
    expect["rename-move"] = {idof[o]: n for o, n in moves.items()}
    # (3) a folder rename through REST (folder_ops gates only the plugin wire echo).
    _expect("rename folder A/B/C -> A/C2", c.rename_folder("A/B/C", "A/C2"), (200,))
    expect["folder-rename"] = {idof["A/B/C/three.md"]: "A/C2/three.md", idof["A/B/C/four.md"]: "A/C2/four.md"}
    # Name reads after the rotation (hooks.sh rotates before these writes).
    # Legacy/Child/deep/note.md is the one that proves the re-key: OLD seeded
    # it before the rotation, which rewrapped its name and path, and nothing
    # writes it after. The other two exercise reads of rows written after it:
    # OLD's seeded note moved by NEW, and a note moved by the folder rename.
    reads = (
        ("Legacy/Child/deep/note.md", idof["Legacy/Child/deep/note.md"]),
        ("Moved/legacy.md", idof["Legacy/note.md"]),
        ("A/C2/three.md", idof["A/B/C/three.md"]),
    )
    for path, ident in reads:
        got = c.get_note(path)
        if not got or str(got.get("id")) != ident:
            raise SystemExit(f"seed-read-switch: NEW reads {path} as {got and got.get('id')}, want {ident}")
    # (4) deletes: by path (one of NEW's, one of OLD's), batch, by id, a folder.
    deleted = {}
    for path in ("Del/x.md", "root-note.md"):
        _expect(f"delete {path}", c.delete_note(path), (200, 204))
        deleted[idof[path]] = path
    _expect("batch delete Bulk/p.md Bulk/q.md", c.batch_delete_notes([idof["Bulk/p.md"], idof["Bulk/q.md"]]), (200,))
    deleted |= {idof[p]: p for p in ("Bulk/p.md", "Bulk/q.md")}
    r = c.session.delete(f"{c.base_url}/notes/by-id/{idof['ById/n.md']}", timeout=10)
    _expect("delete ById/n.md by id", r.status_code, (200,))
    deleted[idof["ById/n.md"]] = "ById/n.md"
    r = c.session.delete(f"{c.base_url}/folders/Gone", params={"recursive": "true"}, timeout=10)
    _expect("delete folder Gone (recursive)", r.status_code, (200, 204))
    deleted |= {idof[p]: p for p in ("Gone/r.md", "Gone/s.md", "Gone/deep/t.md")}
    # A re-create at a just-deleted path (the resurrect fence decides revive or new row).
    _expect("delete Del/y.md", c.delete_note("Del/y.md"), (200, 204))
    r = c.session.post(
        f"{c.base_url}/notes", json={"path": "Del/y.md", "content": "re-created by NEW", "mtime": time.time()}, timeout=10
    )
    _expect("re-create Del/y.md", r.status_code, (200, 201, 409, 422))
    revived = {i: p for i, p in _live(c).items() if p == "Del/y.md"}
    if idof["Del/y.md"] not in revived:
        deleted[idof["Del/y.md"]] = "Del/y.md"
    print(f"re-create Del/y.md: HTTP {r.status_code}, live ids there {sorted(revived)}, first id {idof['Del/y.md']}")
    # (5) refused writes onto a taken path: no row may appear or move.
    before = _live(c)
    r = c.session.post(f"{c.base_url}/notes", json={"path": "Taken/t.md", "content": "rival", "mtime": time.time()}, timeout=10)
    conflicts = {"create onto Taken/t.md": [r.status_code, r.text[:200]]}
    status = c.rename_note("Taken/u.md", "Taken/t.md")
    conflicts["rename Taken/u.md onto Taken/t.md"] = [status, ""]
    after = _live(c)
    print(f"conflict replies on NEW: {json.dumps(conflicts)}")
    if any(s not in (409, 422) for s, _ in conflicts.values()) or after != before:
        raise SystemExit(f"seed-read-switch: NEW did not refuse a write onto a taken path {conflicts}, or rows changed")
    expect["conflict-refusals"] = {idof["Taken/t.md"]: "Taken/t.md", idof["Taken/u.md"]: "Taken/u.md"}
    # Every live row the writes should leave, id -> path.
    renamed = {**expect["rename-move"], **expect["folder-rename"]}
    live = {i: renamed.get(i, p) for i, p in start.items() if i not in deleted} | revived
    if after != live:
        raise SystemExit(f"seed-read-switch: NEW's tree {after} is not the expected live set {live}")
    # OLD's live rows no NEW write touched (its untouched seed and the vault's welcome
    # note, re-keyed only by a rotation): not renamed, moved, deleted or re-created by NEW.
    untouched = sorted(i for i in before if i in live and i not in renamed and i not in revived)
    if idof["Legacy/Child/deep/note.md"] not in untouched:
        raise SystemExit("seed-read-switch: OLD's Legacy/Child/deep/note.md is not in the untouched set")
    data["rs"] = {"expect": expect, "deleted": deleted, "live": live, "conflicts": conflicts, "untouched": untouched}
    _save(state, data)
    print(f"seed-read-switch: {len(live)} live notes, {len(deleted)} tombstones expected")


def _catchup(path: str) -> dict[str, list]:
    """The node's catch-up feed since 0 (view.exs CHANGE lines), id -> [path, deleted, hash]."""
    with open(path) as f:
        rows = [json.loads(line) for line in f if line.strip()]
    return {str(r["id"]): [r["path"], r["deleted"], r.get("content_hash")] for r in rows}


def _view(client: ApiClient, catchup: str) -> dict:
    """What a node serves for every note, per read surface, id-keyed."""
    tree = client.get_vault_tree()
    notes = {str(n["id"]): n["path"] for n in tree.get("notes") or []}
    folders = {f["name"] for f in tree.get("folders") or [] if f["name"]}
    for p in notes.values():
        folders |= _ancestors(p)
    # Keyed by (folder, id): a note listed under the wrong folder, or twice,
    # must show (_expectations checks each entry against its folder).
    listing = {}
    for folder in sorted(folders | {""}):
        for n in client.list_folder_notes(folder):
            key = f"{folder}\t{n['id']}"
            listing[key] = f"DUPLICATE {n['path']}" if key in listing else n["path"]
    manifest = {str(n["id"]): [n["path"], n.get("content_hash")] for n in client.get_manifest().get("notes") or []}
    by_path, by_id = {}, {}
    for ident, path in sorted(notes.items()):
        got = client.get_note(path)
        by_path[path] = got and [str(got.get("id")), got.get("content_hash")]
        r = client.session.get(f"{client.base_url}/notes/by-id/{ident}", timeout=10)
        by_id[ident] = [r.json().get("path"), r.json().get("content_hash")] if r.status_code == 200 else r.status_code
    return {
        "tree": notes, "folders": sorted(folders), "listing": listing, "manifest": manifest,
        "by_path": by_path, "by_id": by_id, "catchup": _catchup(catchup),
    }


def view_read_switch(api_url: str, state: str, catchup: str, out: str) -> None:
    v = _view(_client(api_url, _load(state)), catchup)
    with open(out, "w") as f:
        json.dump(v, f)
    print(f"view: {len(v['tree'])} live notes, {len(v['catchup'])} catch-up rows")


def _diff(new: dict, old: dict) -> list[str]:
    return [
        f"{k}: NEW {new.get(k)!r}, OLD {old.get(k)!r}"
        for k in sorted(set(new) | set(old), key=str)
        if new.get(k) != old.get(k)
    ]


def _expectations(side: str, v: dict, rs: dict) -> dict[str, list[str]]:
    """The writes' own expectations, on one side's view."""
    errs: dict[str, list[str]] = {c: [] for c in RS_CHECKS}
    for check, want in rs["expect"].items():
        errs[check] += [f"{side}: note {i} at {v['tree'].get(i)!r}, want {p!r}" for i, p in want.items() if v["tree"].get(i) != p]
    taken = [i for i, p in v["tree"].items() if p == "Taken/t.md"]
    if len(taken) != 1:
        errs["conflict-refusals"].append(f"{side}: {len(taken)} live notes at Taken/t.md, want 1")
    tomb = errs["deletes-tombstones"]
    if not rs["deleted"]:
        tomb.append(f"{side}: no delete recorded, so no tombstone is compared")
    for i, p in rs["deleted"].items():
        row = v["catchup"].get(i)
        if not row or row[0] != p or row[1] is not True:
            tomb.append(f"{side}: catch-up row of deleted note {i} is {row}, want a tombstone at {p!r}")
    feed_live = {i: r[0] for i, r in v["catchup"].items() if r[1] is False}
    for label, got in (("tree", v["tree"]), ("catch-up live rows", feed_live)):
        if got != rs["live"]:
            tomb.append(
                f"{side}: {label} missing {sorted(set(rs['live']) - set(got))}, extra {sorted(set(got) - set(rs['live']))}, "
                f"moved {sorted(i for i in set(got) & set(rs['live']) if got[i] != rs['live'][i])}"
            )
    listed = errs["view-listing"]
    for key, path in v["listing"].items():
        folder, ident = key.split("\t")
        if path.startswith("DUPLICATE ") or posixpath.dirname(path) != folder:
            listed.append(f"{side}: note {ident} listed under {folder!r} as {path!r}")
    unlisted = set(v["tree"]) - {k.split("\t")[1] for k in v["listing"]}
    if unlisted:
        listed.append(f"{side}: tree notes no folder listing shows: {sorted(unlisted)}")
    rot = errs["dek-rotation-decrypt"]
    rot += [f"{side}: GET by id {i} answered {r}" for i, r in v["by_id"].items() if not isinstance(r, list) or r[0] != v["tree"][i]]
    rot += [f"{side}: catch-up row {i} has no path" for i, r in v["catchup"].items() if not r[0]]
    return errs


def _old_deletes(client: ApiClient, keyless: list[str], live: dict[str, str]) -> list[str]:
    """OLD deletes four notes NEW left keyless (by path, by id, a batch of
    two); each must leave the manifest and the tree, and GET by path and by
    id must find nothing."""
    targets = [i for i in keyless if i in live][:4]
    if len(targets) < 4:
        return [f"{len(targets)} keyless live notes to delete, want 4"]
    errors = []
    status = client.delete_note(live[targets[0]])
    if status not in (200, 204):
        errors.append(f"OLD delete by path {live[targets[0]]}: HTTP {status}")
    r = client.session.delete(f"{client.base_url}/notes/by-id/{targets[1]}", timeout=10)
    if r.status_code != 200:
        errors.append(f"OLD delete by id {targets[1]}: HTTP {r.status_code}")
    status = client.batch_delete_notes(targets[2:])
    if status != 200:
        errors.append(f"OLD batch delete {targets[2:]}: HTTP {status}")
    manifest = {str(n["id"]) for n in client.get_manifest().get("notes") or []}
    tree = _live(client)
    for i in targets:
        if i in manifest or i in tree:
            errors.append(f"note {i} ({live[i]}) still in OLD's {'manifest' if i in manifest else 'tree'} after its delete")
        r = client.session.get(f"{client.base_url}/notes/{quote(live[i], safe='')}", timeout=10)
        if r.status_code != 404:
            errors.append(f"OLD GET {live[i]} after its delete: HTTP {r.status_code}, want 404")
        r = client.session.get(f"{client.base_url}/notes/by-id/{i}", timeout=10)
        if r.status_code not in (404, 410):
            errors.append(f"OLD GET by id {i} after its delete: HTTP {r.status_code}, want 404 or 410")
    print(f"OLD deleted keyless notes {targets}: {len(errors)} errors")
    return errors


def verify_read_switch(
    api_url: str, state: str, catchup: str, new_view: str, out: str, fault: str = "none", old_deletes: str | None = None
) -> None:
    """OLD's view of NEW's writes, path by path, against NEW's own (recorded
    before the rollback). One VERDICT line per check in RS_CHECKS, plus
    old-deletes-keyless with `old_deletes` (a file of keyless note ids)."""
    data = _load(state)
    client = _client(api_url, data)
    rs = data["rs"]
    with open(new_view) as f:
        new = json.load(f)
    old = _view(client, catchup)
    with open(out, "w") as f:
        json.dump(old, f)
    errs = _expectations("NEW", new, rs)
    for check, e in _expectations("OLD", old, rs).items():
        errs[check] += e
    for src in ("tree", "listing", "manifest", "by_path", "by_id", "catchup"):
        if not new[src]:
            errs[f"view-{src.replace('by_', 'get-by-')}"].append(f"NEW served no {src} rows, so nothing is compared")
        errs[f"view-{src.replace('by_', 'get-by-')}"] += _diff(new[src], old[src])
    if new["folders"] != old["folders"]:
        errs["view-tree"].append(
            f"folders: NEW only {sorted(set(new['folders']) - set(old['folders']))}, "
            f"OLD only {sorted(set(old['folders']) - set(new['folders']))}"
        )
    # The zero-notes guard: OLD reads every note NEW served back by path.
    errs["read-every-note"] += _read_every_note(client, new["tree"], fault)
    checks = RS_CHECKS
    if old_deletes:
        # Last: it changes what OLD serves.
        with open(old_deletes) as f:
            keyless = f.read().split()
        checks += ("old-deletes-keyless",)
        errs["old-deletes-keyless"] = _old_deletes(client, keyless, new["tree"])
    for check in checks:
        for e in errs[check][:20]:
            print(f"::error::{check}: {e}")
        print(f"VERDICT {check} {'FAIL' if errs[check] else 'PASS'}")
    if any(errs.values()):
        raise SystemExit(1)
    print(f"verify-read-switch: {len(checks)} checks pass")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("phase", choices=["seed-old", "seed-new", "verify-old", "seed-read-switch", "view-read-switch", "verify-read-switch"])
    p.add_argument("--api-url", required=True, help="e.g. http://localhost:8110/api")
    p.add_argument("--state", required=True, help="0600 JSON state file")
    p.add_argument("--fault", choices=["none", "unstamped-row", "vault-lock", "hash-read", "path-hash-null", "verdict-count", "zero-notes", "m-path-mismatch", "m-keyless-row", "n-stale-stamp"], default="none")
    p.add_argument("--with-notes", action="store_true", help="seed-old: notes too, nested")
    p.add_argument("--writes", action="store_true", help="verify-old: also folder create, note write/read/rename, MCP list_folder and search")
    p.add_argument("--read-notes", action="store_true", help="verify-old: read every listed note back by path")
    p.add_argument("--catchup", help="view/verify-read-switch: the node's catch-up rows (view.exs CHANGE lines)")
    p.add_argument("--new-view", help="verify-read-switch: NEW's view, recorded before the rollback")
    p.add_argument("--out", help="view/verify-read-switch: where this node's view is written")
    p.add_argument("--old-deletes", help="verify-read-switch: file of keyless note ids OLD deletes after the judge")
    a = p.parse_args()
    if a.phase == "seed-old":
        seed_old(a.api_url, a.state, a.with_notes)
    elif a.phase == "seed-new":
        seed_new(a.api_url, a.state, a.fault)
    elif a.phase == "seed-read-switch":
        seed_read_switch(a.api_url, a.state)
    elif a.phase == "view-read-switch":
        view_read_switch(a.api_url, a.state, a.catchup, a.out)
    elif a.phase == "verify-read-switch":
        verify_read_switch(a.api_url, a.state, a.catchup, a.new_view, a.out, a.fault, a.old_deletes)
    else:
        verify_old(a.api_url, a.state, a.writes, a.read_notes, a.fault)


if __name__ == "__main__":
    main()
