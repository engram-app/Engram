"""Clerk calls survive a server-dropped reused connection (flake #2762).

urllib3 treats RemoteDisconnected as a read error (read=0), so it was never
retried. `ResetRetryAdapter` re-sends on ConnectionError only. No network.
"""

from __future__ import annotations

import json
from http.client import RemoteDisconnected

import pytest
import requests
from requests.adapters import HTTPAdapter

import helpers.http_retry as hr
from helpers.clerk import ClerkClient


def _resp(status: int, body: dict) -> requests.Response:
    r = requests.Response()
    r.status_code = status
    r._content = json.dumps(body).encode()
    return r


@pytest.fixture()
def sleeps(monkeypatch: pytest.MonkeyPatch) -> list[float]:
    slept: list[float] = []
    monkeypatch.setattr(hr.time, "sleep", slept.append)
    return slept


def _script(monkeypatch, outcomes):
    calls: list[str] = []

    def fake_send(self, request, **kw):
        calls.append(request.method)
        out = outcomes[min(len(calls), len(outcomes)) - 1]
        if isinstance(out, Exception):
            raise out
        return out

    monkeypatch.setattr(HTTPAdapter, "send", fake_send)
    return calls


def test_create_user_retries_remote_disconnected_once(monkeypatch, sleeps):
    dropped = requests.ConnectionError(RemoteDisconnected("closed"))
    calls = _script(monkeypatch, [dropped, _resp(200, {"id": "user_1"})])
    client = ClerkClient("sk_test_fake")
    monkeypatch.setattr(client, "_wait_until_session_ready", lambda uid: None)
    assert client.create_user("a+clerk_test@example.com", "pw") == "user_1"
    assert calls == ["POST", "POST"]
    assert sleeps == [0.5]


def test_retried_create_after_half_applied_first_attempt_reuses_user(monkeypatch, sleeps):
    dropped = requests.ConnectionError(RemoteDisconnected("closed"))
    taken = _resp(422, {"errors": [{"code": "form_identifier_exists"}]})
    _script(monkeypatch, [dropped, taken])
    client = ClerkClient("sk_test_fake")
    monkeypatch.setattr(client, "find_user_by_email", lambda e: "user_existing")
    assert client.create_user("b+clerk_test@example.com", "pw") == "user_existing"


def test_gives_up_after_three_attempts(monkeypatch, sleeps):
    calls = _script(monkeypatch, [requests.ConnectionError("reset")])
    with pytest.raises(requests.ConnectionError):
        ClerkClient("sk_test_fake").find_user_by_email("c@example.com")
    assert len(calls) == 3
    assert sleeps == [0.5, 1.0]


def test_http_4xx_is_not_retried(monkeypatch, sleeps):
    calls = _script(monkeypatch, [_resp(400, {"errors": []})])
    with pytest.raises(requests.HTTPError):
        ClerkClient("sk_test_fake").find_user_by_email("d@example.com")
    assert len(calls) == 1
    assert sleeps == []


def test_read_timeout_is_not_retried(monkeypatch, sleeps):
    calls = _script(monkeypatch, [requests.ReadTimeout("slow")])
    with pytest.raises(requests.ReadTimeout):
        ClerkClient("sk_test_fake").delete_user("user_x")
    assert len(calls) == 1


def test_connect_failure_after_urllib3_retries_is_not_retried_again(monkeypatch, sleeps):
    from urllib3.exceptions import MaxRetryError

    calls = _script(monkeypatch, [requests.ConnectionError(MaxRetryError(None, "/", "refused"))])
    with pytest.raises(requests.ConnectionError):
        ClerkClient("sk_test_fake").find_user_by_email("e@example.com")
    assert len(calls) == 1


def test_connect_timeout_is_not_retried_again(monkeypatch, sleeps):
    calls = _script(monkeypatch, [requests.ConnectTimeout("slow connect")])
    with pytest.raises(requests.ConnectTimeout):
        ClerkClient("sk_test_fake").find_user_by_email("f@example.com")
    assert len(calls) == 1
