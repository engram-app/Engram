"""finish_boot_migrations: start the runner only while folders cannot move."""

import pytest

from helpers import folder_ops


@pytest.mark.parametrize(("ready_after", "inserts"), [(0, 0), (1, 1)])
def test_starts_the_runner_only_when_needed(monkeypatch, ready_after, inserts):
    reads, sent = iter([False] * ready_after + [True] * 3), []
    monkeypatch.setattr(folder_ops, "write_stop_on", lambda: next(reads))
    monkeypatch.setattr(folder_ops, "backend_rpc", sent.append)
    folder_ops.finish_boot_migrations()
    assert len(sent) == inserts
    assert all("Oban.insert(Engram.Workers.DataMigrationsRunner.new" in s for s in sent)


def test_fails_loudly_when_never_ready(monkeypatch):
    monkeypatch.setattr(folder_ops, "write_stop_on", lambda: False)
    with pytest.raises(AssertionError, match="note_name ledger"):
        folder_ops.wait_write_stop_on(timeout=0)
