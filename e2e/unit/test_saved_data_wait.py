"""Unit tests for ObsidianInstance.wait_for_saved_data, no CI stack needed."""

from __future__ import annotations

import asyncio

import pytest

from helpers.obsidian import ObsidianInstance


def _wait(states: list[dict], **kwargs) -> tuple[dict | None, list[str]]:
    """Run the wait against a data.json that changes with every save."""
    calls: list[str] = []
    saved: dict = {}

    class FakeCdp:
        async def persist_plugin_data(self) -> None:
            calls.append("save")
            saved.clear()
            saved.update(states.pop(0) if len(states) > 1 else states[0])

    async def before_each() -> None:
        calls.append("before")

    inst = ObsidianInstance.__new__(ObsidianInstance)
    inst.read_data_json = lambda: dict(saved)
    data = asyncio.run(
        inst.wait_for_saved_data(
            FakeCdp(),
            lambda d: d.get("seq"),
            "a seq",
            before_each=before_each,
            interval=0,
            **kwargs,
        )
    )
    return data, calls


def test_polls_until_ready_and_returns_that_state():
    data, calls = _wait([{}, {"seq": 0}, {"seq": 7}])
    assert data == {"seq": 7}
    assert calls == ["before", "save"] * 3


def test_a_state_that_never_comes_fails_with_its_name_and_no_values():
    with pytest.raises(TimeoutError, match="precondition: .*a seq") as err:
        _wait([{"syncState": {"private/path.md": {}}}], timeout=0.05)
    assert "syncState" in str(err.value)
    assert "private/path.md" not in str(err.value)
