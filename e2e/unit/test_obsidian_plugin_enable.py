"""Unit tests for _enable_plugin_async's single-load rule, no CI stack needed.

A restart that keeps the profile (stop(keep_config=True)) boots with the
community-plugin flag already set, so Obsidian loads engram-vault-sync itself.
A second loadPlugin from the harness races that load: both see no plugin yet,
two instances run onload, and the later registerView throws "existing view
type" before onLayoutReady is wired. If that instance is the one in
app.plugins.plugins, syncEngine.ready never turns true (test_82's "Plugin not
ready after 30s"). The harness must load the plugin only when Obsidian won't.
"""

from __future__ import annotations

import asyncio

import pytest

from helpers import obsidian
from helpers.obsidian import ObsidianInstance


class _FakeCdp:
    def __init__(self, auto_loads: bool) -> None:
        self.auto_loads = auto_loads
        self.calls: list[str] = []
        self.ready_waited = False
        self.gate_accepted = False

    async def evaluate(self, expr: str, await_promise: bool = False):
        self.calls.append(expr)
        if expr == "typeof app":
            return "object"
        if "manifests" in expr:
            return '["engram-vault-sync"]'
        if "enabledPlugins" in expr:
            return self.auto_loads
        return "ok"

    async def wait_for_plugin_ready(self, timeout: float = 30) -> None:
        self.ready_waited = True

    async def accept_sync_gate(self) -> None:
        self.gate_accepted = True


def _enable(monkeypatch, auto_loads: bool, hook: bool = False) -> _FakeCdp:
    fake = _FakeCdp(auto_loads)
    monkeypatch.setattr(obsidian, "CdpClient", lambda _port: fake)
    inst = ObsidianInstance.__new__(ObsidianInstance)
    inst.name = "B"
    inst.cdp_port = 1
    inst.api_key = "key"

    async def before_plugin() -> None:
        fake.calls.append("hook")

    asyncio.run(inst._enable_plugin_async(before_plugin if hook else None))
    return fake


def _loads(fake: _FakeCdp) -> list[str]:
    return [c for c in fake.calls if "loadPlugin" in c]


def test_kept_profile_restart_leaves_the_load_to_obsidian(monkeypatch) -> None:
    fake = _enable(monkeypatch, auto_loads=True)
    assert _loads(fake) == []
    assert fake.ready_waited and fake.gate_accepted


@pytest.mark.parametrize("auto_loads", [False, None])
def test_fresh_profile_loads_the_plugin_once(monkeypatch, auto_loads) -> None:
    fake = _enable(monkeypatch, auto_loads=auto_loads)
    assert len(_loads(fake)) == 1
    assert any("enable-plugin-" in c and "setItem" in c for c in fake.calls)
    assert fake.ready_waited and fake.gate_accepted


def test_the_hook_runs_before_the_plugin_loads(monkeypatch) -> None:
    fake = _enable(monkeypatch, auto_loads=False, hook=True)
    assert fake.calls.index("hook") < fake.calls.index(_loads(fake)[0])


def test_a_hook_that_comes_too_late_is_an_error(monkeypatch) -> None:
    with pytest.raises(AssertionError, match="too late"):
        _enable(monkeypatch, auto_loads=True, hook=True)
