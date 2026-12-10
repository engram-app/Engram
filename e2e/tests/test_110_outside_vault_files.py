"""Test 110: files outside the vault are never imported, copied, moved or trashed.

Obsidian 1.14+ opens a .md that lives OUTSIDE the vault in place when the user
opens it from the OS ("Open with", Finder double-click). Its TFile path is a
URL (`file:///...`). Plugins up to 1.41.4 uploaded it, the server cleaned
`file:/Users/a/n.md` into the vault path `file/Users/a/n.md`, that note synced
back into every vault, and the plugin's rename follower then MOVED the user's
real outside file into the vault.

Layers, so a regression in either still fails here:
- backend: every note write refuses a non-vault path (422 `invalid_path`,
  channel reason `bad_doc_id`), so nothing is stored or synced back;
- plugin (Engram-obsidian PR 762): never mints, pushes or moves such a file.

Each test records what it observed as junit properties (Obsidian version, the
TFile path Obsidian gave the outside file).
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import os
import secrets
import shutil
import tempfile
import time
from pathlib import Path

import pytest

from helpers.quiescence import await_quiescent

# Every leaf's file, the renderer's view of what Obsidian opened.
LEAVES_PROBE = """(() => {
  const leaves = [];
  app.workspace.iterateAllLeaves((l) => {
    const f = l.view && l.view.file;
    if (!f) return;
    leaves.push({
      path: f.path,
      real: typeof f.getRealPath === "function" ? f.getRealPath() : null,
      inVault: !!app.vault.getAbstractFileByPath(f.path),
    });
  });
  return JSON.stringify({ ua: navigator.userAgent, leaves });
})()"""


def _detach_leaves_js(token: str) -> str:
    return (
        "(() => { let n = 0; app.workspace.iterateAllLeaves((l) => {"
        " const f = l.view && l.view.file;"
        f" if (f && String(f.path).includes({json.dumps(token)})) {{ l.detach(); n++; }}"
        " }); return n; })()"
    )


def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _vault_hits(vault: Path, token: str) -> list[str]:
    """Every vault entry whose relative path mentions `token`, plus any
    top-level `file` folder (where the old server put `file:/...` notes)."""
    hits = []
    for root, dirs, files in os.walk(vault):
        dirs[:] = [d for d in dirs if d not in (".obsidian", ".trash")]
        for name in dirs + files:
            rel = os.path.relpath(os.path.join(root, name), vault)
            if token in rel:
                hits.append(rel)
    if (vault / "file").exists():
        hits.append("file/")
    return hits


def _server_hits(api, token: str) -> list[str]:
    notes = api.get_manifest().get("notes") or []
    return [n["path"] for n in notes if token in (n.get("path") or "")]


async def _wait_for_leaf(cdp, token: str, timeout: float = 30) -> tuple[dict, str]:
    deadline = time.monotonic() + timeout
    probe: dict = {}
    while time.monotonic() < deadline:
        probe = json.loads(await cdp.evaluate(LEAVES_PROBE))
        for leaf in probe["leaves"]:
            if token in (leaf["path"] or "") or token in (leaf["real"] or ""):
                return leaf, probe["ua"]
        await asyncio.sleep(0.5)
    raise AssertionError(
        "Obsidian never opened the outside file through a second-instance launch "
        f"(ua={probe.get('ua')!r}, leaves={probe.get('leaves')!r}). See the "
        "second-instance log line in pytest-e2e.log; Obsidian before 1.14 cannot "
        "open files outside a vault."
    )


@pytest.fixture
def outside_dir():
    """A directory outside every e2e vault (vaults live at /tmp/e2e-vault-*)."""
    path = Path(tempfile.mkdtemp(prefix="e2e-outside-"))
    yield path
    shutil.rmtree(path, ignore_errors=True)


@pytest.mark.asyncio
async def test_open_outside_file_is_never_imported_or_moved(
    obsidian_a, vault_a, vault_b, cdp_a, cdp_b, api_sync, outside_dir, record_property
):
    """Open a .md from outside the vault the way the OS does; nothing syncs."""
    token = f"outside-{secrets.token_hex(4)}"
    outside = outside_dir / f"{token}.md"
    outside.write_bytes(f"# {token}\n\nLives outside the vault.\n".encode())
    before = _sha(outside)

    obsidian_a.open_external_file(outside)
    try:
        leaf, ua = await _wait_for_leaf(cdp_a, token)
        record_property("obsidian_user_agent", ua)
        record_property("outside_tfile_path", leaf["path"])
        record_property("outside_tfile_real_path", leaf["real"])
        record_property("outside_tfile_in_vault_index", leaf["inVault"])
        # Pinned, so a pass MEASURES the form both vault-path rules are built
        # around (plugin isVaultPath, server PathSanitizer.validate/1). Obsidian
        # 1.15 resolves an opened outside file with
        # `vault.getFileByPath("file:" + absolutePath)`. If this changes,
        # re-check both rules before relaxing the assertion.
        assert leaf["path"] == f"file:{outside}", (
            f"Obsidian ({ua}) named the outside file {leaf['path']!r}, "
            f"not 'file:{outside}': re-check the vault-path rules"
        )

        # Long enough for the active-leaf enroll, a push and the server's echo
        # to come back and be materialized (the old failure), then settle.
        await asyncio.sleep(10)
        await await_quiescent(cdp_a, api_sync)
        await await_quiescent(cdp_b, api_sync)

        assert outside.exists(), (
            f"outside file moved away (TFile path {leaf['path']!r})"
        )
        assert _sha(outside) == before, "outside file bytes changed"
        assert sorted(p.name for p in outside_dir.iterdir()) == [outside.name]
        assert _vault_hits(vault_a, token) == [], "outside file was copied into vault A"
        assert _vault_hits(vault_b, token) == [], "outside file synced into vault B"
        assert _server_hits(api_sync, token) == [], "server stored a note for it"
    finally:
        await cdp_a.evaluate(_detach_leaves_js(token))


@pytest.mark.asyncio
async def test_inbound_non_vault_paths_never_land(
    vault_a, cdp_a, api_sync, record_property
):
    """MCP and REST writes naming a path outside the vault are refused, and no
    file appears in, beside or above the vault. A bare absolute path is the one
    MCP exception: MCP paths are vault-relative by contract, so MCP strips the
    leading `/` and stores it inside the vault (REST still refuses it)."""
    token = f"escape-{secrets.token_hex(4)}"
    absolute = f"{vault_a.parent}/{token}.md"
    bad = [
        f"../{token}.md",
        f"a/../../{token}.md",
        absolute,
        f"file://{vault_a.parent}/{token}.md",
        f"C:\\{token}.md",
    ]

    refusals = []
    for path in bad:
        resp, status = api_sync.mcp_call("write_note", {"path": path, "content": "x"})
        result = resp.get("result") or {}
        if path == absolute:
            stored = (result.get("structuredContent") or {}).get("path")
            assert status == 200 and not result.get("isError"), (
                f"MCP write_note {path!r}: {resp}"
            )
            assert stored == absolute.lstrip("/"), f"MCP stored {path!r} as {stored!r}"
            resp, status = api_sync.mcp_call("delete_note", {"path": stored})
            assert status == 200 and not (resp.get("result") or {}).get("isError"), resp
        else:
            assert status == 200 and result.get("isError"), (
                f"MCP write_note {path!r}: {resp}"
            )
            refusals.append(result.get("structuredContent") or result.get("content"))

        rest = api_sync.session.post(
            f"{api_sync.base_url}/notes",
            json={"path": path, "content": "x", "mtime": time.time()},
            timeout=10,
        )
        assert rest.status_code == 422, f"POST /notes {path!r}: {rest.status_code}"
        assert rest.json() == {"error": "invalid_path"}
    record_property("mcp_refusals", json.dumps(refusals)[:2000])

    await await_quiescent(cdp_a, api_sync)

    assert _server_hits(api_sync, token) == []
    assert _vault_hits(vault_a, token) == []
    assert not (vault_a.parent / f"{token}.md").exists()
    assert not any(token in p.name for p in vault_a.parent.iterdir())


@pytest.mark.asyncio
async def test_symlink_to_outside_dir_keeps_paths_relative_and_target_intact(
    vault_a, vault_b, cdp_a, cdp_b, api_sync, outside_dir, record_property
):
    """A vault symlink to an outside folder: whatever Obsidian indexes through
    it syncs under the vault-relative link path only, the target's bytes never
    change, and removing the link from the vault never deletes the target."""
    token = f"symlink-{secrets.token_hex(4)}"
    target = outside_dir / "linked.md"
    target.write_bytes(f"# {token}\n\nOutside, reached through a symlink.\n".encode())
    before = _sha(target)
    link = vault_a / f"E2E-{token}"
    os.symlink(outside_dir, link, target_is_directory=True)

    try:
        await asyncio.sleep(5)
        await await_quiescent(cdp_a, api_sync)
        await await_quiescent(cdp_b, api_sync)

        hits = _server_hits(api_sync, token)
        record_property("symlinked_note_synced", json.dumps(hits))
        assert all(p == f"E2E-{token}/linked.md" for p in hits), (
            f"a symlinked note synced under a non-vault-relative path: {hits}"
        )
        assert _sha(target) == before, "symlink target bytes changed"
        assert str(outside_dir) not in json.dumps(_vault_hits(vault_b, token))
    finally:
        link.unlink()

    await asyncio.sleep(5)
    await await_quiescent(cdp_a, api_sync)
    await await_quiescent(cdp_b, api_sync)
    assert target.exists(), "removing the vault symlink deleted the outside target"
    assert _sha(target) == before
