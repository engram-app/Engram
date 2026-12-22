"""Clerk Backend API client for E2E test user management.

Used to clean up test users created during Playwright browser tests.
Requires CLERK_SECRET_KEY (sk_test_...) from environment.

Clerk Backend API docs: https://clerk.com/docs/reference/backend-api
"""

from __future__ import annotations

import hashlib
import logging
import random
import re
import time

import requests

from helpers import http_retry

logger = logging.getLogger(__name__)

# Clerk's POST /sessions endpoint is eventually consistent vs POST /users:
# a user_id Clerk just returned can 404 from POST /sessions for a while.
# Observed window today (issue #193) is up to ~6s in degraded periods;
# in normal operation it's sub-second.
#
# Strategy (revised again for #869):
#   - create_user() blocks until POST /sessions stops 404'ing (readiness
#     probe). Concentrates the wait at one site instead of every caller
#     racing the propagation.
#   - _create_session_with_retry is the backstop — and it must be wall-clock
#     budgeted, not attempt-capped: propagation is NON-monotonic. One probe
#     success does not pin the user to every replica, so a later POST
#     /sessions can 404 again for seconds (#869 hit this 4x in one day with
#     the old ~3s / 5-attempt cap while the same commit passed on rerun).
_SESSION_READY_MAX_WAIT_SECONDS = 60.0
_SESSION_READY_INITIAL_BACKOFF = 0.5
_SESSION_READY_MAX_BACKOFF = 8.0

_SESSION_CREATE_MAX_WAIT_SECONDS = 30.0
_SESSION_CREATE_INITIAL_BACKOFF = 0.2
_SESSION_CREATE_MAX_BACKOFF = 4.0


class ClerkPropagationTimeout(RuntimeError):
    """Raised when Clerk's POST /sessions still 404s the user after the
    readiness probe's wall-clock budget."""


_CLERK_TEST_TAG = "+clerk_test"
_EMAIL_LOCAL_MAX = 64  # RFC 5321; Clerk 422s form_param_format_invalid beyond it


def job_scope(job: str, shard: str) -> str:
    """The job part of an e2e email. Matrix shards share GITHUB_JOB, so the
    shard number joins it, and the shared words go: ``e2e-clerk-shard`` + 1 is
    ``clerk1``. The full name would push `e2e_email` past 64 characters."""
    return job.removeprefix("e2e-").removesuffix("-shard") + shard if shard else job


def e2e_email(label: str, ts: str, domain: str = "example.com") -> str:
    """Build an e2e Clerk test email whose local part is <= 64 chars.

    Shape: ``e2e-{label}-{ts}+clerk_test@{domain}``. Keeps the ``e2e-`` prefix
    (reaper / is_e2e_clerk_email) and the ``ts`` suffix intact (the run/job/
    worker sweeps and age-gate parse it). Only the human label is shrunk to
    fit; ``ts`` supplies uniqueness. Raises if even a 1-char label won't fit.
    """
    budget = _EMAIL_LOCAL_MAX - len(_CLERK_TEST_TAG)
    over = len(f"e2e-{label}-{ts}") - budget
    if over > 0:
        label = label[: max(1, len(label) - over)]
    local = f"e2e-{label}-{ts}"
    if len(local) > budget:
        raise ValueError(f"e2e email local part too long ({len(local)} > {budget}): {local}")
    return f"{local}{_CLERK_TEST_TAG}@{domain}"


CLERK_USER_LIMIT = 100  # Clerk dev-instance user cap
CLERK_QUOTA_ABORT_AT = 90  # preflight aborts at/above this many users


class ClerkQuotaError(RuntimeError):
    """Clerk refused a request because the shared dev instance is out of
    quota or rate limit (infra, not a product bug)."""


class ClerkClient:
    """Clerk Backend API client for E2E test user lifecycle.

    Supports creating users, obtaining session tokens, and cleanup —
    all via the Backend API, no browser needed.
    """

    # Every user ANY ClerkClient in this process creates, tracked so session
    # teardown deletes the exact set — even ones whose id never reached the
    # caller's try/finally, whose test crashed before its own cleanup, or that
    # were made by a test's own ClerkClient (tests 32/72-75/89 build their own;
    # a per-instance set leaked every one of those and filled the 100-user
    # quota in an hour). Process-wide, so it never races a sibling run's users.
    # The orphan reaper stays as the backstop for hard crashes.
    created_user_ids: set[str] = set()

    def __init__(self, secret_key: str):
        # create_user reuses an existing user on "identifier taken" and tracks
        # it for deletion at teardown, so a live key could delete real users.
        if not secret_key.startswith("sk_test_"):
            raise ValueError("ClerkClient refuses a non-test Clerk key (must start sk_test_)")
        self.session = requests.Session()
        self.session.headers["Authorization"] = f"Bearer {secret_key}"
        self.session.headers["Content-Type"] = "application/json"
        self.base_url = "https://api.clerk.dev/v1"
        # Clerk rate-limits the Backend API (429). Without backoff, a burst of
        # e2e runs fails create/delete hard mid-suite — which then skips the
        # per-test cleanup and leaks users (compounding the quota problem).
        # Retry 429 + transient 5xx with exponential backoff, honoring the
        # Retry-After header. POST/DELETE are included: a 429'd request was
        # rejected (not processed), and create_user already handles the
        # idempotent "identifier taken" case, so retrying is safe. A read
        # timeout is NOT retried (`http_retry.retry`): Clerk may have done it.
        retry = http_retry.retry(
            total=5,
            backoff_factor=1.0,  # 1s, 2s, 4s, 8s, 16s
            status_forcelist=(429, 500, 502, 503, 504),
            allowed_methods=frozenset({"GET", "POST", "DELETE"}),
            respect_retry_after_header=True,
            raise_on_status=False,
        )
        adapter = http_retry.ResetRetryAdapter(max_retries=retry)
        self.session.mount("https://", adapter)

    def find_user_by_email(self, email: str) -> str | None:
        """Find a Clerk user ID by email address. Returns user_id or None."""
        resp = self.session.get(
            f"{self.base_url}/users",
            params={"email_address": email},
            timeout=10,
        )
        resp.raise_for_status()
        users = resp.json()
        if not users:
            return None
        return users[0]["id"]

    def create_user(self, email: str, password: str) -> str:
        """Create a Clerk user via Backend API. Returns user_id.

        Idempotent: if Clerk reports the email as already taken (422
        form_identifier_exists), returns the existing user's ID rather
        than raising. Handles the common case where a prior fixture
        created the user but a downstream step (API key creation,
        network hiccup) failed mid-setup, causing pytest-rerunfailures
        to re-invoke provision_user with the same email.
        """
        # Clerk usernames: [a-z0-9_-], <=64 chars. The sanitized local part is
        # a readable prefix; a hash of the FULL email makes it unique (emails
        # differing only after "+" used to collide: 400 username_exists) and
        # deterministic (retries hit the form_identifier_exists reuse path).
        base = re.sub(r"[^a-z0-9_-]", "", email.split("@")[0].split("+")[0].lower())
        digest = hashlib.sha256(email.lower().encode()).hexdigest()[:10]
        username = f"{base[:53]}-{digest}"
        resp = self.session.post(
            f"{self.base_url}/users",
            json={
                "email_address": [email],
                "username": username,
                "password": password,
                "skip_password_checks": True,
            },
            timeout=10,
        )
        if resp.status_code == 422 and self._is_identifier_taken(resp):
            existing_id = self.find_user_by_email(email)
            if existing_id:
                logger.warning(
                    "Clerk user %s already exists for %s — reusing", existing_id, email
                )
                self.created_user_ids.add(existing_id)
                return existing_id
            logger.error(
                "Clerk says %s is taken but lookup found nothing: %s",
                email, resp.text,
            )
        quota_code = self._quota_code(resp)
        if quota_code is not None:
            raise ClerkQuotaError(
                f"Clerk quota: POST /users for {email} refused with "
                f"{resp.status_code} {quota_code}: {resp.text}"
            )
        if not resp.ok:
            logger.error("Clerk create_user failed for %s: %s %s", email, resp.status_code, resp.text)
        resp.raise_for_status()
        user_id = resp.json()["id"]
        # Track BEFORE the readiness probe: if that raises, the id never reaches
        # the caller, but teardown must still be able to delete it.
        self.created_user_ids.add(user_id)
        logger.info("Created Clerk user %s (%s)", user_id, email)
        # Block until Clerk's session endpoint can see this user. Without
        # this, every downstream caller (create_session_token, JWT mint,
        # etc.) races Clerk's propagation lag — see #193.
        #
        # If readiness fails (timeout, rate-limit), the user already exists in
        # Clerk but the id never reaches the caller's try/finally — so it would
        # orphan and leak. Delete it best-effort before propagating the error.
        try:
            self._wait_until_session_ready(user_id)
        except Exception:
            logger.warning(
                "session-ready failed for %s (%s) — deleting to avoid orphan",
                user_id, email,
            )
            try:
                self.delete_user(user_id)
            except Exception as del_err:
                logger.error("orphan cleanup failed for %s: %s", user_id, del_err)
            raise
        return user_id

    def _wait_until_session_ready(self, user_id: str) -> None:
        """Block until Clerk's POST /sessions stops 404'ing the given user.

        Eventual consistency: a user just created via POST /users can be
        invisible to POST /sessions for seconds (up to ~6s observed; #193).
        This probe creates one Clerk session and discards it — once it
        succeeds, the user is queryable from the session endpoint and
        subsequent legitimate session creation will not race.

        Raises ClerkPropagationTimeout when Clerk doesn't propagate
        within _SESSION_READY_MAX_WAIT_SECONDS. Other errors (auth,
        rate-limit, etc.) raise immediately — we only loop on the
        specific 404 resource_not_found signal.
        """
        deadline = time.monotonic() + _SESSION_READY_MAX_WAIT_SECONDS
        backoff = _SESSION_READY_INITIAL_BACKOFF
        attempt = 0
        while True:
            attempt += 1
            resp = self.session.post(
                f"{self.base_url}/sessions",
                json={"user_id": user_id},
                timeout=10,
            )
            if resp.ok:
                session_id = resp.json()["id"]
                logger.info(
                    "Clerk session-ready probe succeeded for %s on attempt %d (session %s discarded)",
                    user_id, attempt, session_id,
                )
                return
            if not (resp.status_code == 404 and self._is_resource_not_found(resp)):
                logger.error(
                    "Clerk session-ready probe failed (non-404): %s %s",
                    resp.status_code, resp.text,
                )
                resp.raise_for_status()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ClerkPropagationTimeout(
                    f"Clerk POST /sessions still 404 for user {user_id} after "
                    f"{_SESSION_READY_MAX_WAIT_SECONDS}s ({attempt} attempts)"
                )
            # ±20% jitter avoids thundering-herd on Clerk when many tests
            # provision users in parallel during a degraded window.
            sleep_for = min(
                backoff + random.uniform(-0.2 * backoff, 0.2 * backoff),
                remaining,
            )
            logger.warning(
                "Clerk session-ready probe 404 for %s (attempt %d, sleeping %.2fs, %.1fs remaining)",
                user_id, attempt, sleep_for, remaining,
            )
            time.sleep(sleep_for)
            backoff = min(backoff * 2, _SESSION_READY_MAX_BACKOFF)

    @staticmethod
    def _quota_code(resp: requests.Response) -> str | None:
        """Error code if resp is a quota/rate-limit refusal, else None.

        429 (after urllib3 retries are spent) always counts. 400/422 count
        when an errors[].code mentions quota or limit (conservative match:
        no real Clerk quota code has been captured in logs yet).
        """
        try:
            codes = [e.get("code", "") for e in resp.json().get("errors", [])]
        except ValueError:
            codes = []
        if resp.status_code == 429:
            return codes[0] if codes else "rate_limited"
        if resp.status_code in (400, 422):
            for code in codes:
                if "quota" in code or "limit" in code:
                    return code
        return None

    @staticmethod
    def _is_identifier_taken(resp: requests.Response) -> bool:
        try:
            errors = resp.json().get("errors", [])
        except ValueError:
            return False
        return any(e.get("code") == "form_identifier_exists" for e in errors)

    def create_session_token(self, user_id: str) -> str:
        """Create a session for a user and return a short-lived JWT.

        Uses Clerk's Backend API to create a session, then mints a
        session token (valid ~60s). This JWT can be used as a Bearer
        token or injected as Clerk's __session cookie.

        Retries POST /sessions on transient 404 resource_not_found
        (Clerk eventual-consistency lag between user create/lookup and
        session endpoint visibility). See `_create_session_with_retry`.

        Also retries the token mint ONCE on a 404 that Clerk explicitly
        attributes to the session (`resource_not_found`): a just-created
        session id can expire/vanish (or lag a replica) before the tokens
        call lands (#978, main run 28987167162). That 404 is definitively
        "session gone", so recreating the session and re-minting cannot
        mask a product bug. Any OTHER 404 (path/config regression, Clerk
        endpoint change) still fails fast on the first attempt — same
        `_is_resource_not_found` discipline as every other retry in this
        module, and no wasted session mints against the rate-limited
        e2e Clerk app.
        """
        for attempt in (1, 2):
            session_id = self._create_session_with_retry(user_id)
            resp = self.session.post(
                f"{self.base_url}/sessions/{session_id}/tokens",
                timeout=10,
            )
            if resp.status_code == 404 and self._is_resource_not_found(resp) and attempt == 1:
                logger.warning(
                    "Clerk token mint 404 for session %s (user %s) — "
                    "recreating session and retrying once",
                    session_id, user_id,
                )
                continue
            break
        if not resp.ok:
            logger.error("Clerk create_token failed: %s %s", resp.status_code, resp.text)
        resp.raise_for_status()
        token = resp.json()["jwt"]
        logger.info("Created session token for user %s (session %s)", user_id, session_id)
        return token

    def _create_session_with_retry(self, user_id: str) -> str:
        """POST /sessions with capped-backoff retry on 404 resource_not_found.

        Wall-clock budgeted (_SESSION_CREATE_MAX_WAIT_SECONDS): Clerk's
        propagation is non-monotonic, so the readiness probe in create_user
        does not guarantee this call's replica has the user yet (#869).
        Returns the session_id. Raises on non-404 errors immediately, or
        once the budget is exhausted on persistent 404.
        """
        deadline = time.monotonic() + _SESSION_CREATE_MAX_WAIT_SECONDS
        backoff = _SESSION_CREATE_INITIAL_BACKOFF
        attempt = 0
        while True:
            attempt += 1
            resp = self.session.post(
                f"{self.base_url}/sessions",
                json={"user_id": user_id},
                timeout=10,
            )
            if resp.ok:
                return resp.json()["id"]
            if resp.status_code == 404 and self._is_resource_not_found(resp):
                if time.monotonic() + backoff <= deadline:
                    logger.warning(
                        "Clerk create_session 404 for user %s (attempt %d, sleeping %.2fs, budget %.0fs)",
                        user_id, attempt, backoff, _SESSION_CREATE_MAX_WAIT_SECONDS,
                    )
                    time.sleep(backoff)
                    backoff = min(backoff * 2, _SESSION_CREATE_MAX_BACKOFF)
                    continue
                logger.error(
                    "Clerk create_session 404 for user %s exhausted %.0fs budget (%d attempts): %s",
                    user_id, _SESSION_CREATE_MAX_WAIT_SECONDS, attempt, resp.text,
                )
            else:
                logger.error("Clerk create_session failed: %s %s", resp.status_code, resp.text)
            resp.raise_for_status()
            raise RuntimeError("unreachable")  # pragma: no cover

    @staticmethod
    def _is_resource_not_found(resp: requests.Response) -> bool:
        try:
            errors = resp.json().get("errors", [])
        except ValueError:
            return False
        return any(e.get("code") == "resource_not_found" for e in errors)

    def get_testing_token(self) -> str:
        """Get a Testing Token to bypass bot detection in Clerk's Frontend API."""
        resp = self.session.post(
            f"{self.base_url}/testing_tokens",
            timeout=10,
        )
        resp.raise_for_status()
        return resp.json()["token"]

    def delete_user(self, user_id: str) -> None:
        """Delete a Clerk user by ID."""
        resp = self.session.delete(
            f"{self.base_url}/users/{user_id}",
            timeout=10,
        )
        if resp.status_code == 404:
            logger.warning("Clerk user %s already deleted", user_id)
            self.created_user_ids.discard(user_id)
            return
        resp.raise_for_status()
        self.created_user_ids.discard(user_id)
        logger.info("Deleted Clerk user %s", user_id)

    def cleanup_tracked(self) -> int:
        """Delete every user this client created that's still alive — the
        per-run safety net. Catches users a test crashed before cleaning, or
        whose id never reached the caller (readiness-probe timeout). Best-
        effort: a failed delete is logged, not raised, so teardown never
        crashes. Returns the count deleted."""
        deleted = 0
        for user_id in list(self.created_user_ids):
            try:
                self.delete_user(user_id)
                deleted += 1
            except Exception as e:
                logger.warning("Tracked-user cleanup failed for %s: %s", user_id, e)
        return deleted

    def count_users(self) -> int:
        """Total users in the Clerk instance (cheap; no pagination)."""
        resp = self.session.get(f"{self.base_url}/users/count", timeout=15)
        resp.raise_for_status()
        n = resp.json().get("total_count")
        if not isinstance(n, int) or isinstance(n, bool):
            raise ValueError(f"unexpected /users/count body: total_count={n!r}")
        return n

    def assert_quota_headroom(
        self, limit: int = CLERK_USER_LIMIT, threshold: int = CLERK_QUOTA_ABORT_AT
    ) -> None:
        """Fail fast with a clear message when the instance is nearly full,
        instead of an opaque 403 ``user_quota_exceeded`` mid-suite.

        Advisory only: any error or malformed body from the count endpoint
        (429, 5xx, missing field) warns and continues; only a valid int
        >= ``threshold`` aborts. GET /users/count returns
        ``{"object": "total_count", "total_count": <int>}``."""
        try:
            n = self.count_users()
        except Exception as e:
            logger.warning("Clerk quota preflight skipped: %s", e)
            return
        if n >= threshold:
            raise ClerkQuotaError(
                f"Clerk e2e instance has {n}/{limit} users; "
                "run e2e/scripts/cleanup_clerk_users.py"
            )

    def list_users(self, limit: int = 100, offset: int = 0) -> list[dict]:
        """List Clerk users with pagination."""
        resp = self.session.get(
            f"{self.base_url}/users",
            params={"limit": limit, "offset": offset, "order_by": "created_at"},
            timeout=15,
        )
        resp.raise_for_status()
        return resp.json()

    def cleanup_user(self, email: str) -> None:
        """Find and delete a user by email. No-op if not found."""
        user_id = self.find_user_by_email(email)
        if user_id:
            self.delete_user(user_id)
        else:
            logger.info("No Clerk user found for %s — skipping cleanup", email)
