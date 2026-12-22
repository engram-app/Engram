"""wait_for_own_log_line against a fake plugin and server with their real limits."""

import asyncio

import pytest

from helpers import plugin_logs


class FakeStack:
    """The plugin's unlimited buffer and 60 s repeat rule, the server's batch cap."""

    def __init__(self, backlog: int = 0, logging_on: bool = True):
        self.on = logging_on
        self.buffer = [f"old {i}" for i in range(backlog)]
        self.seen = {"FullSync started"}
        self.stored: list[dict] = []
        self.notes: list[str] = []

    async def evaluate(self, _js):
        return "device-a"

    async def push_file_now(self, path, _content):
        if path not in self.notes:
            self.notes.append(path)
        line = f"Push start: n{self.notes.index(path) + 1} | type=note"
        if self.on and line not in self.seen:
            self.seen.add(line)
            self.buffer.append(line)

    async def flush_remote_logs(self):
        batch, self.buffer = self.buffer, []
        self.stored += [
            {"category": "push", "message": m, "device_id": "device-a"} for m in batch[:1000]
        ]

    def list_logs(self, since, limit, device_id):
        return [r for r in self.stored if r["device_id"] == device_id][-limit:]


@pytest.fixture(autouse=True)
def no_sleep(monkeypatch):
    async def instant(_s):
        return None

    monkeypatch.setattr(plugin_logs.asyncio, "sleep", instant)


def wait(stack, timeout=30):
    return asyncio.run(plugin_logs.wait_for_own_log_line(stack, stack, "E2E/X", timeout))


def test_a_big_backlog_does_not_cut_the_line():
    stack = FakeStack(backlog=3562)
    assert wait(stack)["message"].startswith("Push start: n1 ")
    assert len(stack.notes) == 1, "the backlog must go out before the first push"


def test_a_cut_line_is_retried_on_a_fresh_note():
    stack = FakeStack()
    push = stack.push_file_now

    async def busy_first_push(path, content):
        if not stack.notes:
            stack.buffer += [f"late {i}" for i in range(1000)]
        await push(path, content)

    stack.push_file_now = busy_first_push
    assert wait(stack)["message"].startswith("Push start: n2 ")


def test_fails_when_logging_is_off():
    with pytest.raises(AssertionError, match="remote logging is off"):
        wait(FakeStack(backlog=50, logging_on=False), timeout=0.05)


def test_another_device_does_not_count():
    stack = FakeStack(logging_on=False)
    stack.stored.append({"category": "push", "message": "Push start: n9", "device_id": "b"})
    with pytest.raises(AssertionError):
        wait(stack, timeout=0.05)
