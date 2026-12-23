"""Unit tests for stop(keep_config=True)'s graceful quit, no CI stack needed.

A SIGKILL right after sign-in loses SecretStorage (Chromium flushes
localStorage lazily), so the kept profile restarts signed out. These lock the
CDP reply handling: only an 'ok' from the main window counts as a quit, a JS
exception reply does not, and a slow reply still waits for the exit.
"""

from __future__ import annotations

import json

import pytest

from helpers import obsidian
from helpers.obsidian import ObsidianInstance, ObsidianQuitPath


class _FakeWs:
    def __init__(self, reply):
        self._reply = reply
        self.sent: list[dict] = []

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def send(self, data: str) -> None:
        self.sent.append(json.loads(data))

    def recv(self, timeout: float | None = None) -> str:
        if self._reply is None:
            raise TimeoutError
        return json.dumps(self._reply)


class _FakeCdp:
    def __init__(self, n: int) -> None:
        self._targets = [{"webSocketDebuggerUrl": f"ws://t{i}"} for i in range(n)]

    def _list_page_targets(self) -> list[dict]:
        return self._targets


def _ok(value: str) -> dict:
    return {"id": 1, "result": {"result": {"type": "string", "value": value}}}


EXCEPTION_REPLY = {
    "id": 1,
    "result": {
        "result": {"type": "object", "subtype": "error"},
        "exceptionDetails": {"text": "Uncaught ReferenceError: require is not defined"},
    },
}


def _instance(monkeypatch, replies: list, exits_after_polls: int | None) -> ObsidianInstance:
    """`replies` is one CDP reply per target (None = no reply in time)."""
    inst = ObsidianInstance.__new__(ObsidianInstance)
    inst.name = "B"
    inst.cdp = _FakeCdp(len(replies))
    sockets = {f"ws://t{i}": _FakeWs(r) for i, r in enumerate(replies)}
    inst.sockets = sockets
    monkeypatch.setattr(obsidian, "ws_connect", lambda url, **_: sockets[url])
    polls = {"n": 0}

    def exited() -> bool:
        polls["n"] += 1
        return exits_after_polls is not None and polls["n"] >= exits_after_polls

    inst.polls = polls
    monkeypatch.setattr(inst, "_obsidian_exited", exited)
    monkeypatch.setattr(obsidian.time, "sleep", lambda _s: None)
    return inst


def test_ok_reply_then_exit_is_graceful(monkeypatch) -> None:
    inst = _instance(monkeypatch, [_ok("ok")], exits_after_polls=2)
    with pytest.warns(ObsidianQuitPath, match="graceful app.quit"):
        assert inst._graceful_quit(timeout=5) is True
    assert "app.quit()" in inst.sockets["ws://t0"].sent[0]["params"]["expression"]


def test_settings_window_first_moves_on_to_main(monkeypatch) -> None:
    """Obsidian 1.13 can list the settings window first: it answers not-main."""
    inst = _instance(monkeypatch, [_ok("not-main-window"), _ok("ok")], exits_after_polls=1)
    with pytest.warns(ObsidianQuitPath, match="graceful"):
        assert inst._graceful_quit(timeout=5) is True
    assert inst.sockets["ws://t1"].sent, "main window never asked to quit"


def test_exception_reply_is_not_a_quit(monkeypatch) -> None:
    """A JS error comes back as a normal reply; it must not start the exit wait."""
    inst = _instance(monkeypatch, [EXCEPTION_REPLY], exits_after_polls=None)
    with pytest.warns(ObsidianQuitPath, match="not accepted"):
        assert inst._graceful_quit(timeout=5) is False
    assert inst.polls["n"] == 0


def test_no_reply_still_waits_for_exit(monkeypatch) -> None:
    """A slow reply may mean it is already quitting: wait, don't pkill early."""
    inst = _instance(monkeypatch, [None], exits_after_polls=3)
    with pytest.warns(ObsidianQuitPath, match="graceful"):
        assert inst._graceful_quit(timeout=5) is True
    assert inst.polls["n"] == 3


def test_never_exits_falls_back_to_pkill(monkeypatch) -> None:
    inst = _instance(monkeypatch, [_ok("ok")], exits_after_polls=None)
    monotonic = iter(range(0, 100))
    monkeypatch.setattr(obsidian.time, "monotonic", lambda: next(monotonic))
    with pytest.warns(ObsidianQuitPath, match="pkill -9 .still running"):
        assert inst._graceful_quit(timeout=5) is False


@pytest.mark.parametrize("kill", [False, True])
def test_a_kill_keeps_the_profile_and_skips_the_quit(monkeypatch, tmp_path, kill) -> None:
    inst = ObsidianInstance.__new__(ObsidianInstance)
    inst.name = "B"
    inst.config_dir = tmp_path
    inst._obsidian_proc = inst._xvfb_proc = None
    quits: list[bool] = []
    monkeypatch.setattr(inst, "_graceful_quit", lambda: quits.append(True))
    monkeypatch.setattr(obsidian.subprocess, "run", lambda *_a, **_k: None)
    monkeypatch.setattr(obsidian.time, "sleep", lambda _s: None)
    inst.stop(keep_config=True, kill=kill)
    assert quits == ([] if kill else [True])
    assert tmp_path.exists() and inst._config_kept
