"""PeakRoomSampler's own checks, with the rpc stubbed (no backend needed)."""

from __future__ import annotations

import pytest

from helpers import residency_probe as probe


@pytest.fixture
def sampler(monkeypatch):
    clock, replies = [0.0], ["started"]
    monkeypatch.setattr(probe.time, "monotonic", lambda: clock[0])
    monkeypatch.setattr(probe, "backend_rpc", lambda _expr, timeout: replies.pop(0))
    s = probe.PeakRoomSampler().start()

    def after(seconds, reply):
        clock[0] = seconds
        replies.append(reply)
        return s.stop()

    return after


def test_returns_the_peak(sampler):
    assert sampler(26, "4 104") == 4


def test_a_loaded_runner_still_passes(sampler):
    assert sampler(26, "4 13") == 4


def test_a_stalled_sampler_is_not_a_pass(sampler):
    with pytest.raises(AssertionError, match="not trustworthy"):
        sampler(26, "4 12")


def test_a_sampler_that_did_not_start_fails(monkeypatch):
    monkeypatch.setattr(probe, "backend_rpc", lambda _expr, timeout: "")
    with pytest.raises(AssertionError, match="room sampler"):
        probe.PeakRoomSampler().start()
