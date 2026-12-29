"""wait_fanout_sent: the writer settles first, then the server's queue is empty."""

from __future__ import annotations

import asyncio

import pytest

from helpers import fanout


def _run(monkeypatch, replies: list[str], **kwargs) -> list[str]:
    calls: list[str] = []

    async def settled(cdp, api, **_kw) -> None:
        calls.append(f"settle {cdp}")

    def rpc(expr: str) -> str:
        assert '"note-1"' in expr
        calls.append("read")
        return replies.pop(0) if len(replies) > 1 else replies[0]

    monkeypatch.setattr(fanout, "await_quiescent", settled)
    monkeypatch.setattr(fanout, "backend_rpc", rpc)
    asyncio.run(fanout.wait_fanout_sent("A", None, "note-1", **kwargs))
    return calls


def test_waits_for_the_writer_then_for_the_queue(monkeypatch):
    calls = _run(monkeypatch, ["queued=true", "queued=true", "queued=false"])
    assert calls == ["settle A", "read", "read", "read"]


def test_an_update_that_never_leaves_fails(monkeypatch):
    with pytest.raises(AssertionError, match="not sent in 0s"):
        _run(monkeypatch, ["queued=true"], deadline_s=0)


def test_an_unreadable_queue_is_not_taken_for_sent(monkeypatch):
    with pytest.raises(AssertionError, match="could not read"):
        _run(monkeypatch, [""])
