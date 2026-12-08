"""Retry policy for e2e HTTP clients that never replays a mutation.

urllib3 retries a read timeout by default, and a read timeout means the server
got the request and may have finished it. Replaying a DELETE or POST then
asserts on the post-success state: #2182, where `DELETE /api/me` took 10 s,
was re-sent, and the replay got 410.

`retry()` keeps connect retries for every method (the request never reached
the server) and status retries only for idempotent methods, and never retries
a read error.
"""

from __future__ import annotations

import time

import requests
from requests.adapters import HTTPAdapter
from urllib3.exceptions import MaxRetryError
from urllib3.util.retry import Retry

IDEMPOTENT_METHODS = frozenset({"GET", "HEAD", "PUT", "OPTIONS"})


def retry(**overrides) -> Retry:
    """A `Retry` with read retries off. Overrides may widen `allowed_methods`
    for a server that rejects before processing (Clerk's 429), not `read`."""
    if "read" in overrides:
        raise ValueError("read retries replay requests the server already got")
    opts = {
        "total": 3,
        "backoff_factor": 0.2,
        "status_forcelist": (502, 503, 504),
        "allowed_methods": IDEMPOTENT_METHODS,
        "raise_on_status": False,
    }
    opts.update(overrides)
    return Retry(read=0, **opts)


RESET_BACKOFFS = (0.5, 1.0)  # 3 attempts total


def _connect_already_retried(e: requests.ConnectionError) -> bool:
    """urllib3's own connect retries are exhausted (MaxRetryError) or timed
    out; looping again would multiply a 10 s connect timeout by 4 x 3 = 120 s
    and blow the wall-clock budgets in clerk.py."""
    return isinstance(e, requests.ConnectTimeout) or isinstance(
        e.args[0] if e.args else None, MaxRetryError
    )


class ResetRetryAdapter(HTTPAdapter):
    """HTTPAdapter that re-sends once the server dropped a reused connection.

    urllib3 files RemoteDisconnected / connection reset under "read", which
    `retry()` keeps off, so an idle keep-alive connection the server closed
    fails the call. Only for clients whose mutations are idempotent (Clerk:
    create_user reuses an existing user, delete_user accepts 404). A read
    timeout is `requests.ReadTimeout`, not a `ConnectionError`, and is never
    retried here.
    """

    def send(self, request, **kw):
        for delay in RESET_BACKOFFS:
            try:
                return super().send(request, **kw)
            except requests.ConnectionError as e:
                if _connect_already_retried(e):
                    raise
                time.sleep(delay)
        return super().send(request, **kw)


class RetryClient:
    """Fresh `requests.Session` per call, with `retry()` mounted.

    A shared Session persists cookies across calls, which breaks the refresh
    tests: a rotated cookie from the session jar would override the per-call
    ``cookies=`` kwarg. New Session per call = empty jar, so the test's
    explicit cookies (or absence of them) reach the server verbatim.
    """

    def _session(self) -> requests.Session:
        s = requests.Session()
        adapter = HTTPAdapter(max_retries=retry())
        s.mount("http://", adapter)
        s.mount("https://", adapter)
        return s

    def get(self, url, **kw):
        return self._session().get(url, **kw)

    def post(self, url, **kw):
        return self._session().post(url, **kw)

    def put(self, url, **kw):
        return self._session().put(url, **kw)

    def patch(self, url, **kw):
        return self._session().patch(url, **kw)

    def delete(self, url, **kw):
        return self._session().delete(url, **kw)
