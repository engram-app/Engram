"""`copy_reasons` turns what the plugin recorded into an assertion message."""

import asyncio
import json

import pytest

from helpers.copy_reasons import copy_reasons, watch_copy_reasons


class FakeCdp:
    def __init__(self, answer):
        self.answer = answer

    async def evaluate(self, _js, **_kw):
        return self.answer


@pytest.mark.parametrize(
    ("recorded", "says"),
    [
        (None, "not recorded"),
        ("null", "not recorded"),
        ("[]", "none asked"),
        (
            json.dumps([{"asked": "a.md"}, {"wrote": "a.md"}]),
            '{"asked": "a.md"}\n{"wrote"',
        ),
    ],
)
def test_message(recorded, says):
    assert says in asyncio.run(copy_reasons(FakeCdp(recorded)))


@pytest.mark.parametrize(
    ("answer", "watching"), [(True, True), (False, False), (None, False)]
)
def test_watch_says_whether_it_records(answer, watching):
    assert asyncio.run(watch_copy_reasons(FakeCdp(answer))) is watching
