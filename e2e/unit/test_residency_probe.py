"""PeakRoomSampler's own checks, with the rpc stubbed (no backend needed)."""

from __future__ import annotations

import pytest

from helpers import residency_probe as probe


def _stop_with(monkeypatch, reply):
    replies = ["started", reply]
    monkeypatch.setattr(probe, "backend_rpc", lambda _expr, timeout: replies.pop(0))
    return probe.PeakRoomSampler().start().stop()


def test_returns_the_peak(monkeypatch):
    assert _stop_with(monkeypatch, "4 260") == 4


def test_a_loaded_runner_still_passes(monkeypatch):
    assert _stop_with(monkeypatch, "4 5000") == 4


def test_a_stalled_sampler_is_not_a_pass(monkeypatch):
    with pytest.raises(AssertionError, match="not trustworthy"):
        _stop_with(monkeypatch, "4 5001")


def test_a_sampler_that_did_not_start_fails(monkeypatch):
    monkeypatch.setattr(probe, "backend_rpc", lambda _expr, timeout: "")
    with pytest.raises(AssertionError, match="room sampler"):
        probe.PeakRoomSampler().start()
