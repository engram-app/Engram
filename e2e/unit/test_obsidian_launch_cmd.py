"""Unit tests for ObsidianInstance's launch command, no CI stack needed.

`open_external_file` starts a second process that must reach the RUNNING
instance through Electron's single-instance lock: same profile, no debug port
of its own (a second --remote-debugging-port would race the first for it).
"""

from __future__ import annotations

from pathlib import Path

from helpers import obsidian
from helpers.obsidian import ObsidianInstance


def _inst(tmp_path: Path) -> ObsidianInstance:
    return ObsidianInstance(
        name="U",
        vault_path=tmp_path / "vault",
        display=":250",
        api_url="http://127.0.0.1:1",
        api_key="k",
        plugin_src=tmp_path,
        obsidian_bin=tmp_path / "Obsidian.AppImage",
        config_dir=tmp_path / "cfg",
    )


def test_primary_launch_opens_a_debug_port(tmp_path, monkeypatch):
    monkeypatch.setattr(obsidian, "DEFAULT_OBSIDIAN_EXTRACTED", tmp_path / "none")
    cmd = _inst(tmp_path)._launch_cmd()
    assert "--remote-debugging-port=0" in cmd
    assert f"--user-data-dir={tmp_path / 'cfg'}" in cmd
    assert cmd[:2] == [str(tmp_path / "Obsidian.AppImage"), "--appimage-extract-and-run"]


def test_second_instance_shares_the_profile_without_a_debug_port(tmp_path, monkeypatch):
    extracted = tmp_path / "extracted"
    extracted.mkdir()
    (extracted / "obsidian").write_text("")
    monkeypatch.setattr(obsidian, "DEFAULT_OBSIDIAN_EXTRACTED", extracted)

    inst = _inst(tmp_path)
    second = inst._launch_cmd(debug_port=False)

    assert second[0] == str(extracted / "obsidian")
    assert not any(a.startswith("--remote-") for a in second)
    assert f"--user-data-dir={tmp_path / 'cfg'}" in second
    assert inst._launch_cmd()[0] == second[0]


def test_each_instance_hands_off_over_its_own_cli_socket(tmp_path):
    """Obsidian binds its CLI socket under XDG_RUNTIME_DIR (else HOME, shared
    by every e2e instance), so the dir must be per instance and survive a
    restart's config wipe."""
    a = _inst(tmp_path)
    b = ObsidianInstance(
        name="V",
        vault_path=tmp_path / "vault-v",
        display=":251",
        api_url="http://127.0.0.1:1",
        api_key="k",
        plugin_src=tmp_path,
        config_dir=tmp_path / "cfg-v",
    )
    env_a, env_b = a._launch_env(), b._launch_env()
    assert env_a["XDG_RUNTIME_DIR"] != env_b["XDG_RUNTIME_DIR"]
    run = Path(env_a["XDG_RUNTIME_DIR"])
    assert run.is_dir() and (run.stat().st_mode & 0o777) == 0o700
    assert not run.is_relative_to(a.config_dir)
