"""Pytest fixtures for Engram E2E tests.

Three Obsidian instances:
- A + B: same user (sync pair — proves two-machine sync)
- C: different user (proves multi-tenant isolation)

Auth is provider-agnostic: AuthProvider abstracts Clerk vs local
registration. All downstream fixtures receive an API key regardless
of which provider bootstrapped the user.

All fixtures are session-scoped because Obsidian startup takes ~30s (AppImage
extraction + plugin load). Each test uses unique file paths to avoid
cross-test interference. Per-test vault cleanup is avoided because deleting
files triggers the plugin's file watcher, causing unexpected sync events.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import secrets
from datetime import datetime
from pathlib import Path

import pytest

from helpers.api import ApiClient
from helpers.clerk import ClerkQuotaError, e2e_email
from helpers.auth_provider import get_auth_provider, ClerkAuthProvider
from helpers.cdp import SIMULATED_SWITCH_VAULT_ID
from helpers.billing import grant_test_plan
from helpers.cleanup import cleanup_test_data, cleanup_vaults
from helpers.obsidian import ObsidianInstance
from helpers.oauth import provision_oauth_tokens, swap_to_oauth, restore_auth, wait_for_stream


logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")

API_URL = os.environ.get("ENGRAM_API_URL") or "http://localhost:8100/api"
# The SPA is served by the backend at the API host root (strip the `/api`
# suffix). A browser-SPA peer (helpers/web_spa.py) loads this.
SPA_URL = os.environ.get("ENGRAM_SPA_URL") or (
    API_URL[:-4] if API_URL.endswith("/api") else API_URL
)
PLUGIN_SRC = Path(os.environ.get("ENGRAM_PLUGIN_SRC", Path(__file__).parent.parent / "plugin"))
OBSIDIAN_BIN = Path.home() / "Applications" / "Obsidian.AppImage"


def pytest_configure(config):
    """Fail fast when a Clerk-shaped run is missing its secret.

    The Clerk-gated test files skip themselves when E2E_CLERK_SECRET_KEY is
    empty, so a misconfigured secret would otherwise turn ~9 files into green
    skips instead of a loud failure.
    """
    if os.environ.get("AUTH_PROVIDER") == "clerk" and not os.environ.get(
        "E2E_CLERK_SECRET_KEY"
    ):
        pytest.exit(
            "AUTH_PROVIDER=clerk but E2E_CLERK_SECRET_KEY is empty — "
            "Clerk-gated tests would silently skip. Fix the secret wiring.",
            returncode=1,
        )

# ---------------------------------------------------------------------------
# Plugin surface contract — what the harness is allowed to reach for
# ---------------------------------------------------------------------------
# A helper that names a plugin symbol which has since been RENAMED does not
# fail. It silently does nothing, and every test built on it goes green while
# proving nothing. That is not hypothetical; it has happened twice:
#
#   * `suppress_fanout_backstops` stubbed three cold-apply method names that had
#     ALL been retired from the plugin. Its `typeof` guard skipped each missing
#     one, so it stubbed NOTHING and four "TRUE fan-out proof" tests ran green
#     with the fan-out dead, for an unknown number of runs (#1503, #1559).
#   * `accelerate_echo_expiry` reached for `syncEngine.recentlyPushed` after that
#     path-keyed Map was consolidated into the private `files` TTL store. Dead on
#     arrival; survivable only because nothing called it (deleted in this change).
#
# Asserting the surface once per session is cheaper than debugging a 120s
# timeout that looks like a product bug. When you add a CDP call touching a new
# syncEngine member, add it HERE — that is the whole contract, and
# `e2e/unit/test_plugin_surface_contract.py` fails if the harness drifts from
# these lists.
#
# Hard failure, not a warning, and deliberately so: pairing e2e against a plugin
# branch missing one of these makes the whole run meaningless, and failing at
# session start with the symbol named beats a TypeError forty tests deep.
REQUIRED_ENGINE_METHODS = [
    "applyPushedNoteUpdate",
    "catchUp",
    "flushQueue",
    "fullSync",
    "getCatchupSeq",
    "getLastSync",
    "getStatus",
    "goOffline",
    "goOnline",
    "handleDelete",
    "handleModify",
    "handleRename",
    "handleStreamEvent",
    "isRecentlyPushed",
    "isSyncBlocked",
    "pullAll",
    "pushAll",
    "pushFile",
    "setSyncBlocked",
]

REQUIRED_ENGINE_PROPS = [
    "api",
    "crdt",
    "crdtEnrollment",
    "debounceTimers",
    "issues",
    "lastError",
    "lastSync",
    "noteIdMap",
    "offline",
    "queue",
    "ready",
]

# ---------------------------------------------------------------------------
# Infra circuit breaker — stop the suite when the stack is provably dead
# ---------------------------------------------------------------------------
# 2026-07-21 triage: in 3 of 24 failed runs, 245 of 311 failure lines were
# ConnectionError noise — the backend (or an Obsidian instance) died and every
# remaining test still burned its full retry/timeout budget against a dead
# endpoint. A refused connection is terminal, not a flake: probe the backend
# once and stop the run instead of grinding out dozens of guaranteed failures.
# Under xdist each worker trips independently (globals are per-process); with
# the backend down, every worker trips on its next test.

_CONN_REFUSED_MARKERS = ("Connection refused", "ConnectionRefusedError", "NewConnectionError")
_OBSIDIAN_DEAD_THRESHOLD = 3
_consecutive_conn_failures = 0

# Set when the circuit breaker below trips. A run that ends this way proved
# nothing about the product: the stack died under it. Reported distinctly so it
# reads as infra rather than as N broken features — measured 2026-09-01/02, two
# such runs contributed 20 of the ~38 e2e-crdt failure lines in the window, and
# every frontmatter and index-crdt "failure" in it was this and nothing else.
_infra_dead_reason: str | None = None
INFRA_DEAD_EXIT_CODE = 42


def _backend_alive() -> bool:
    import requests

    try:
        # Bypass any HTTP(S)_PROXY: a reachable proxy fronting a dead backend
        # would answer 502 and score "alive", masking the immediate abort.
        requests.get(
            f"{API_URL}/health", timeout=3, proxies={"http": None, "https": None}
        )
        return True
    except requests.exceptions.ConnectionError:
        return False
    except Exception:
        # Any HTTP-level answer (or timeout) means the socket is accepting;
        # only a refused/unreachable connection counts as dead.
        return True


# Hook lives in helpers.scenario so a stack-free unit test can load it as a plugin.
from helpers.scenario import pytest_collection_modifyitems  # noqa: E402,F401


@pytest.fixture
def scenario_steps(request):
    """Step list for helpers.scenario.timed_step; lands in junit properties."""
    from helpers.scenario import bind_steps, unbind_steps

    steps = bind_steps(request.node.user_properties)
    yield steps
    unbind_steps()


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item, call):
    outcome = yield
    rep = outcome.get_result()
    global _consecutive_conn_failures, _infra_dead_reason
    if rep.when == "call" and rep.passed:
        _consecutive_conn_failures = 0
        return
    if not rep.failed:
        return
    text = repr(call.excinfo.value) if call.excinfo else str(rep.longrepr)
    if not any(m in text for m in _CONN_REFUSED_MARKERS):
        _consecutive_conn_failures = 0
        return
    if not _backend_alive():
        item.session.shouldstop = (
            f"INFRA DEAD: backend {API_URL} refuses connections "
            f"(first seen in {item.nodeid}) — aborting the suite; every "
            "remaining test would fail the same way. Check stack/compose logs."
        )
        _infra_dead_reason = item.session.shouldstop
        logging.getLogger("conftest").error(item.session.shouldstop)
        return
    if rep.when == "teardown":
        # A refused teardown after a refused call is the SAME event — counting
        # both would trip the threshold after ~1.5 tests instead of 3 (review).
        # The backend-dead probe above still runs for teardown failures.
        return
    _consecutive_conn_failures += 1
    if _consecutive_conn_failures >= _OBSIDIAN_DEAD_THRESHOLD:
        item.session.shouldstop = (
            f"INFRA DEAD: {_consecutive_conn_failures} consecutive "
            f"connection-refused failures while the backend is healthy — an "
            f"Obsidian/CDP instance is gone (last: {item.nodeid}). Aborting."
        )
        _infra_dead_reason = item.session.shouldstop
        logging.getLogger("conftest").error(item.session.shouldstop)


def pytest_sessionfinish(session, exitstatus):
    """Report an infra death as infra, not as a pile of test failures.

    When the breaker above trips, the tests that already failed are recorded as
    ordinary failures and the run exits 1 — indistinguishable in CI from real
    product breakage. Two such runs on 2026-09-01/02 produced 20 red entries
    across the frontmatter, index-crdt and live-bound suites, none of which had
    anything wrong with them.

    So: emit a workflow annotation naming the cause, and exit with a dedicated
    code. The job still fails (a dead stack proved nothing and must not read as
    green), but it now says WHY, and a caller that wants to retry-on-infra has a
    signal to branch on instead of grepping logs.
    """
    if _infra_dead_reason is None:
        return
    # GitHub renders ::error at the top of the run; harmless noise locally.
    print(f"\n::error title=E2E infra died::{_infra_dead_reason}", flush=True)
    print(
        "\nThis run proved nothing about the product. Every failure above is "
        "downstream of the dead instance, not a broken feature.",
        flush=True,
    )
    session.exitstatus = INFRA_DEAD_EXIT_CODE


def _worker_index() -> int:
    """xdist worker number (0 for master / serial runs)."""
    worker = os.environ.get("PYTEST_XDIST_WORKER", "gw0")
    return int(worker[2:]) if worker.startswith("gw") else 0


_WORKER = _worker_index()

# --------------------------------------------------------------------------
# Worker-stride constants (single source of truth)
#
# Each worker runs INSTANCES_PER_WORKER Obsidian instances (A, B, C).
# Each instance needs its own Xvfb display; workers stride displays by the
# number of instances per worker. CDP ports need no planning: Chromium binds
# its own (`--remote-debugging-port=0`, see helpers/obsidian.py).
# --------------------------------------------------------------------------
INSTANCES_PER_WORKER = 3
_DISPLAY_STRIDE = INSTANCES_PER_WORKER


# Dynamic paths for parallel CI runs (defaults match legacy hardcoded values)
VAULT_PREFIX = os.environ.get("E2E_VAULT_PREFIX", "/tmp/e2e-vault")
CONFIG_PREFIX = os.environ.get("E2E_CONFIG_PREFIX", "/tmp/e2e-obsidian-config")
DISPLAY_BASE = int(os.environ.get("E2E_DISPLAY_BASE") or "99") - _WORKER * _DISPLAY_STRIDE

# Lowest display this worker will use (B=base-1, C=base-2 → base - (INSTANCES_PER_WORKER - 1)).
# Must stay ≥ 1 (Xvfb display :0 is reserved for the host X server if any).
_min_display = DISPLAY_BASE - (INSTANCES_PER_WORKER - 1)
assert _min_display >= 1, (
    f"DISPLAY_BASE={DISPLAY_BASE} too low for worker {_WORKER}: "
    f"would use display :{_min_display}. "
    f"Raise E2E_DISPLAY_BASE in CI (currently the floor is worker*_DISPLAY_STRIDE + INSTANCES_PER_WORKER)."
)

if _WORKER > 0:
    VAULT_PREFIX = f"{VAULT_PREFIX}-w{_WORKER}"
    CONFIG_PREFIX = f"{CONFIG_PREFIX}-w{_WORKER}"


# Per-run namespace. GITHUB_RUN_ID is unique per CI run; "local" outside CI.
# Embedded in every e2e-* email so cleanup can scope its sweep to just this
# run instead of nuking sibling runs' users mid-flight (issue #160).
_RUN_ID = os.environ.get("GITHUB_RUN_ID", "local")

# Per-JOB namespace. GITHUB_RUN_ID alone is NOT enough: all parallel jobs of
# one workflow run share it, and the worker-0 setup sweep scoped to run-only
# deleted sibling jobs' live Clerk users mid-suite (issue #869 — e2e-api's
# sweep killed e2e-clerk's users; only test_49 noticed because it is the one
# mid-suite Clerk session minter). "localjob" outside CI.
# E2E_SHARD: matrix shards of one job share GITHUB_JOB too.
_JOB_ID = os.environ.get("GITHUB_JOB", "localjob") + os.environ.get("E2E_SHARD", "")

# Age floor for worker-0's in-suite Clerk sweep. A concurrently-starting
# sibling xdist worker's just-provisioned user is age ~0s and must survive;
# a prior attempt's leftover (only reaped on a re-run) is minutes old. 120s
# sits comfortably between the two. See cleanup_all_e2e_clerk_users (#160/#869
# lineage + the worker-level race in run 29670308705).
_SWEEP_MIN_AGE_SECONDS = 120


# ---------------------------------------------------------------------------
# Unique timestamp for this test run
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session")
def ts():
    """Per-worker, per-run unique suffix for e2e-* emails.

    Format: ``{YYYYMMDDHHMMSSffffff}r{RUN_ID}j{JOB_ID}w{WORKER}`` — the
    ``r{RUN_ID}j{JOB_ID}`` segment scopes cleanup to this CI run AND job
    (issues #160 + #869: parallel jobs share GITHUB_RUN_ID, so run-only
    scoping let one job's sweep delete a sibling job's live users).
    """
    return f"{datetime.now().strftime('%Y%m%d%H%M%S%f')}r{_RUN_ID}j{_JOB_ID}w{_WORKER}"


# ---------------------------------------------------------------------------
# Auth provider (unified — works with both Clerk and local)
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session")
def auth_provider():
    """Unified auth provider based on AUTH_PROVIDER env var.

    The nuclear `cleanup_all_e2e_users()` sweep only runs on worker 0.
    Under xdist, a non-zero worker racing this against worker 0 would
    delete the other worker's freshly provisioned users. Orphan cleanup
    across runs still happens via the standalone
    `e2e/scripts/cleanup_clerk_users.py` tool.
    """
    provider = get_auth_provider(API_URL)
    clerk_client = getattr(provider, "clerk_client", None)
    if clerk_client is not None:
        try:
            clerk_client.assert_quota_headroom()
        except ClerkQuotaError as e:
            # Under pytest-xdist (verified 3.8) a worker exit surfaces as an
            # INTERNALERROR traceback, but the run still exits non-zero (3).
            pytest.exit(str(e), returncode=3)
    if _WORKER == 0:
        # Scope sweep to THIS run+job namespace — never touch sibling runs'
        # OR sibling jobs' users (issues #160, #869). Orphans from crashed
        # runs are reaped out-of-band by the daily e2e-orphans job in .github/workflows/cron.yml.
        #
        # min_age_seconds guards the worker-level race (run 29670308705): the
        # run+job marker matches every worker, so without an age floor worker
        # 0's session-start sweep deletes worker 1's just-provisioned live
        # user. 120s >> worker-start skew (seconds) yet << job duration, so a
        # prior attempt's leftovers (reaped on a re-run) are always older.
        provider.cleanup_all_e2e_users(
            run_id=_RUN_ID, job_id=_JOB_ID, min_age_seconds=_SWEEP_MIN_AGE_SECONDS
        )
    return provider


@pytest.fixture(scope="session")
def clerk_client(auth_provider):
    """Clerk Backend API client — only available when AUTH_PROVIDER=clerk.

    Used by Clerk-specific tests (OAuth device flow, cross-auth sync).
    Returns None when running with local auth.
    """
    if isinstance(auth_provider, ClerkAuthProvider):
        return auth_provider.clerk_client
    return None


# ---------------------------------------------------------------------------
# Users (provider-agnostic)
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session")
def sync_password():
    """Password for `sync_user`, exposed so a browser SPA peer can sign in.

    The Obsidian/API clients authenticate with the API key, but the SPA's
    local-auth login needs the email+password — which `sync_user` otherwise
    generated inline and discarded. Sourcing it here lets both share one user.
    """
    return secrets.token_urlsafe(32)


@pytest.fixture(scope="session")
def sync_user(ts, auth_provider, sync_password):
    """Shared user for Obsidian A + B (and the browser SPA peer).

    Returns: (email, provider_user_id, api_key)
    """
    email = e2e_email("sync", ts)
    provider_user_id, api_key = auth_provider.provision_user(email, sync_password)
    # Lift api_rps_cap (30/s on every tier, #1974) and the Free caps before
    # any api-key-authed request hits the user — mirrors
    # EngramWeb.ConnCase.lift_api_rps_cap!/1 for the e2e layer.
    grant_test_plan(email)
    return email, provider_user_id, api_key


@pytest.fixture(scope="session")
def isolation_user(ts, auth_provider):
    """Separate user for Obsidian C (multi-tenant isolation).

    Returns: (email, provider_user_id, api_key)
    """
    email = e2e_email("iso", ts)
    password = secrets.token_urlsafe(32)
    provider_user_id, api_key = auth_provider.provision_user(email, password)
    grant_test_plan(email)
    return email, provider_user_id, api_key


@pytest.fixture(scope="session")
def resumed_user(ts, auth_provider):
    """Dedicated user for the resumed-device pair (fresh_instance_pair).

    Kept OFF sync_user's shared vault on purpose: that vault accumulates
    every note the suite creates (~1000 by the end of a full run), and
    joining it late floods the resumed devices with a full-vault genesis
    fan-out that starves the seed-note delivery inside the 30s Phase-1
    budget (the test_82 timeout flake, Engram#977/#945). A private user +
    vault keeps the resumed pair's genesis pull near-empty, so what the
    test measures is resumed-device sync, not suite churn.

    Returns: (email, provider_user_id, api_key)
    """
    # Short prefix on purpose: `ts` already runs ~44 chars, and the email
    # local part must stay <= 64 (RFC 5321) or Clerk create_user 422s. With
    # "+clerk_test" that budgets ~9 chars for the prefix (e2e-sync-/e2e-iso-
    # sit right at the ceiling); "e2e-rsm-" keeps us at 63.
    email = e2e_email("rsm", ts)
    password = secrets.token_urlsafe(32)
    provider_user_id, api_key = auth_provider.provision_user(email, password)
    grant_test_plan(email)
    return email, provider_user_id, api_key


# ---------------------------------------------------------------------------
# Obsidian instances
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session")
def sync_client_id(ts):
    """Shared client_id so A and B register the same server vault."""
    return f"e2e-sync-pair-{ts}"


@pytest.fixture(scope="session")
def iso_client_id(ts):
    """Stable client_id for the isolation user's single vault.

    Giving Obsidian C a deterministic client_id lets api_iso idempotently
    upsert the same vault via /vaults/register without tripping the
    max_vaults limit (which would fire if we created two distinct vaults).
    """
    return f"e2e-iso-pair-{ts}"


@pytest.fixture(scope="session")
def resumed_client_id(ts):
    """Shared client_id for the resumed-device pair's single private vault.

    ResumedA + ResumedB share it so /vaults/register upserts ONE vault
    (idempotent by client_id) — the two-device shape under test — while
    staying isolated from sync_user's accumulator vault.
    """
    return f"e2e-resumed-pair-{ts}"


@pytest.fixture(scope="session")
def obsidian_a(sync_user, sync_client_id):

    inst = ObsidianInstance(
        name="A",
        vault_path=Path(f"{VAULT_PREFIX}-a"),
        display=f":{DISPLAY_BASE}",
        api_url=API_URL,
        api_key=sync_user[2],
        plugin_src=PLUGIN_SRC,
        obsidian_bin=OBSIDIAN_BIN,
        client_id=sync_client_id,
        config_dir=Path(f"{CONFIG_PREFIX}-a"),
    )
    inst.start()
    yield inst
    inst.stop()


@pytest.fixture(scope="session")
def obsidian_b(sync_user, sync_client_id):
    """Same user as A — proves two-machine sync."""

    inst = ObsidianInstance(
        name="B",
        vault_path=Path(f"{VAULT_PREFIX}-b"),
        display=f":{DISPLAY_BASE - 1}",
        api_url=API_URL,
        api_key=sync_user[2],
        plugin_src=PLUGIN_SRC,
        obsidian_bin=OBSIDIAN_BIN,
        client_id=sync_client_id,
        config_dir=Path(f"{CONFIG_PREFIX}-b"),
    )
    inst.start()
    yield inst
    inst.stop()


@pytest.fixture(scope="session")
def obsidian_c(isolation_user, iso_client_id):
    """Different user — proves multi-tenant isolation."""

    inst = ObsidianInstance(
        name="C",
        vault_path=Path(f"{VAULT_PREFIX}-c"),
        display=f":{DISPLAY_BASE - 2}",
        api_url=API_URL,
        api_key=isolation_user[2],
        plugin_src=PLUGIN_SRC,
        obsidian_bin=OBSIDIAN_BIN,
        client_id=iso_client_id,
        config_dir=Path(f"{CONFIG_PREFIX}-c"),
    )
    inst.start()
    yield inst
    inst.stop()


# ---------------------------------------------------------------------------
# CDP clients
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session")
def cdp_a(obsidian_a):
    return obsidian_a.cdp


@pytest.fixture(scope="session")
def cdp_b(obsidian_b):
    return obsidian_b.cdp


@pytest.fixture(scope="session")
def cdp_c(obsidian_c):
    return obsidian_c.cdp


@pytest.fixture(scope="session")
def _oauth_ws_warm(cdp_a, clerk_client):
    """Absorb the OAuth WebSocket cold-boot cost once, out of any test's
    timed connect gate.

    Evidence (CI, e2e-clerk, full suite): test_47's first OAuth test alone
    ate the whole >60s cold-boot (token refresh + getMe backoff + WS
    phx_join, under 2-worker xdist load + a second Obsidian instance
    booting) inside its own RT_TIMEOUT-bounded assertion; the very next
    OAuth test then passed in ~2s once the path was warm. Doing one
    throwaway swap/wait/restore cycle here, in fixture setup with a
    generous 120s boot budget, moves that cost out of the timed window.
    Session-scoped: runs once total, whichever of test_47/48/49 executes
    first (all three swap cdp_a to OAuth and gate on wait_for_stream).
    """
    if clerk_client is None:
        return  # local-auth run: no OAuth test will request this fixture either

    async def _warm():
        clerk_user_id, tokens = await provision_oauth_tokens(clerk_client, API_URL, label="warm")
        try:
            original = await swap_to_oauth(cdp_a, tokens)
            # From here on cdp_a wears the throwaway OAuth identity, whose Clerk
            # user the outer finally deletes. restore_auth MUST run and MUST
            # rebind cdp_a back to its original identity on every exit path, or
            # the session-scoped cdp_a serves the rest of the suite cross-bound
            # (or as a deleted user) and one warm-up hiccup cascades into dozens
            # of misleading "Stream not connected" failures downstream.
            warm_err: TimeoutError | None = None
            try:
                await wait_for_stream(cdp_a, timeout=120)
            except TimeoutError as e:
                warm_err = e
                # Log now: if the restore below ALSO raises, it propagates as
                # primary and the re-raise at line ~374 never runs, so this
                # would otherwise be the only trace of the warm-up timeout.
                logging.getLogger(__name__).warning(
                    "OAuth WS warm-up timed out (restoring anyway): %s", e
                )

            # Always restore, warm-up success or not. restore_auth now VERIFIES
            # the rebind and raises on a cross-bind. We do NOT swallow that: a
            # cross-bound session-scoped device poisons every later test, which
            # is strictly worse than losing the warm-up error — so a restore
            # failure is surfaced as primary (it names the real, session-level
            # problem). A generous timeout covers the cold reconnect.
            await restore_auth(cdp_a, original, verify_timeout=120)

            if warm_err is not None:
                raise TimeoutError(
                    "OAuth WS cold-boot warm-up (fixture _oauth_ws_warm) timed "
                    f"out: {warm_err}. This is one-time suite setup absorbing the "
                    "first-connect cost, not the behavior under test -- check "
                    "backend/Clerk health before assuming a real regression."
                ) from warm_err
        finally:
            clerk_client.delete_user(clerk_user_id)

    # NOTE: a temporary event loop on purpose (session fixture, sync context).
    # It leaves CdpClient._ws bound to the closed loop; the first real test's
    # _ensure_connected ping fails and reconnects -- relied-upon self-healing,
    # not an accident. Don't "fix" the first-ping failure you see in logs.
    asyncio.run(_warm())


# ---------------------------------------------------------------------------
# Resumed-device fixture (dedicated instance pair, function-scoped)
#
# A stop/mutate-data.json/restart cycle must never touch the session-scoped
# A/B/C fixtures the rest of the suite depends on, so this is its own pair on
# its own displays. It runs on a PRIVATE user+vault (resumed_user /
# resumed_client_id), NOT sync_user's shared vault: that vault accumulates
# ~1000 notes over a full run, and joining it late floods the resumed devices
# with a full-vault genesis fan-out that starves the seed delivery inside the
# 30s Phase-1 budget (Engram#977/#945). ResumedA + ResumedB still share one
# client_id, so they land on ONE (near-empty) vault — the two-device shape
# under test, minus the suite churn.
# ---------------------------------------------------------------------------

RESUMED_DISPLAY_BASE = int(os.environ.get("E2E_DISPLAY_BASE_RESUMED") or "150") - _WORKER * 2
assert RESUMED_DISPLAY_BASE - 1 >= 1, (
    f"RESUMED_DISPLAY_BASE={RESUMED_DISPLAY_BASE} too low for worker {_WORKER}"
)


def _display_overlap(workers: int) -> set[int]:
    """Displays both an A/B/C instance and a resumed instance would use."""
    base = int(os.environ.get("E2E_DISPLAY_BASE") or "99")
    resumed = int(os.environ.get("E2E_DISPLAY_BASE_RESUMED") or "150")
    abc = {base - w * _DISPLAY_STRIDE - i for w in range(workers) for i in range(INSTANCES_PER_WORKER)}
    pair = {resumed - w * 2 - i for w in range(workers) for i in range(2)}
    return abc & pair


def _assert_resumed_slots_safe() -> None:
    """Fail before an Xvfb pre-flight pkill can hit another job's display."""
    if os.environ.get("E2E_DISPLAY_BASE") and not os.environ.get("E2E_DISPLAY_BASE_RESUMED"):
        # The :150 default sits inside another CI job's display window, and
        # ObsidianInstance's Xvfb pre-flight `pkill -9` kills whatever owns it.
        pytest.fail(
            "E2E_DISPLAY_BASE is set (CI) but E2E_DISPLAY_BASE_RESUMED is not: "
            "the default :150/:149 would kill a concurrent job's Xvfb"
        )
    workers = int(os.environ.get("PYTEST_XDIST_WORKER_COUNT") or "1")
    if overlap := _display_overlap(workers):
        # Xvfb's pre-flight pkill would take down a session A/B/C instance.
        pytest.fail(f"resumed pair displays {sorted(overlap)} overlap A/B/C ({workers} workers)")


@pytest.fixture
def fresh_instance_pair(resumed_user, resumed_client_id, resumed_api):
    """Dedicated A/B-shaped instance pair for tests that stop/restart a device.

    Function-scoped so a mid-test restart can't poison the session fixtures.
    Runs on resumed_user's private vault (resumed_api pre-registers it) to
    stay off the suite's shared accumulator vault — see the block comment
    above and Engram#977/#945.
    """
    _assert_resumed_slots_safe()
    inst_a = ObsidianInstance(
        name="ResumedA",
        vault_path=Path(f"{VAULT_PREFIX}-resumed-a"),
        display=f":{RESUMED_DISPLAY_BASE}",
        api_url=API_URL,
        api_key=resumed_user[2],
        plugin_src=PLUGIN_SRC,
        obsidian_bin=OBSIDIAN_BIN,
        client_id=resumed_client_id,
        config_dir=Path(f"{CONFIG_PREFIX}-resumed-a"),
    )
    inst_b = ObsidianInstance(
        name="ResumedB",
        vault_path=Path(f"{VAULT_PREFIX}-resumed-b"),
        display=f":{RESUMED_DISPLAY_BASE - 1}",
        api_url=API_URL,
        api_key=resumed_user[2],
        plugin_src=PLUGIN_SRC,
        obsidian_bin=OBSIDIAN_BIN,
        client_id=resumed_client_id,
        config_dir=Path(f"{CONFIG_PREFIX}-resumed-b"),
    )
    inst_a.start()
    inst_b.start()
    try:
        yield inst_a, inst_b, inst_a.cdp, inst_b.cdp
    finally:
        inst_a.stop()
        inst_b.stop()


@pytest.fixture
def fresh_unlinked_instance():
    """An Obsidian with the plugin installed and NO credentials, not yet launched.

    The vault dir is prepared (plugin files, empty apiKey) so a test can put a
    user's existing notes on disk first, then `await inst.async_start(restart=True)`
    (restart keeps the seeded vault). Borrows the resumed-A slot: function-scoped,
    and never alive at the same time as fresh_instance_pair.
    """
    _assert_resumed_slots_safe()
    inst = ObsidianInstance(
        name="Unlinked",
        vault_path=Path(f"{VAULT_PREFIX}-plugin-first"),
        display=f":{RESUMED_DISPLAY_BASE}",
        api_url=API_URL,
        api_key="",
        plugin_src=PLUGIN_SRC,
        obsidian_bin=OBSIDIAN_BIN,
        config_dir=Path(f"{CONFIG_PREFIX}-plugin-first"),
    )
    inst._prepare_vault()
    try:
        yield inst
    finally:
        inst.stop()


# ---------------------------------------------------------------------------
# API clients (always use API key — works with any auth provider)
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session")
def api_sync(sync_user, sync_client_id):
    """API client for sync user. Uses API key (provider-agnostic).

    Upserts a vault via /vaults/register (idempotent by client_id) so
    tests that hit vault-scoped endpoints don't 404 on workers whose
    bucket never boots Obsidian A/B. Sharing sync_client_id with those
    instances means the plugin's own register later is a no-op.
    """
    api = ApiClient(API_URL, sync_user[2])
    try:
        api.register_vault(f"e2e-sync-vault-w{_WORKER}", sync_client_id)
    except Exception:
        pass
    return api


@pytest.fixture(scope="session")
def sync_vault_id(api_sync, sync_client_id):
    """Server vault id the browser SPA peer targets (seeds `activeVaultId`).

    `api_sync` already registered this vault (idempotent by client_id); a
    re-register returns the same row, so we read its id here. Shape-robust:
    the response may nest the vault under `vault` or return it flat.
    """
    return _registered_vault_id(api_sync, f"e2e-sync-vault-w{_WORKER}", sync_client_id)


def _registered_vault_id(api, name: str, client_id: str) -> str:
    resp, status = api.register_vault(name, client_id)
    vault = resp.get("vault", resp) if isinstance(resp, dict) else {}
    vid = vault.get("id") or vault.get("vault_id") or vault.get("uuid")
    assert vid, f"no vault id in /vaults/register response (status={status}): {resp}"
    return vid


@pytest.fixture
async def web(sync_user, sync_password):
    """A real headless-Chromium peer on the SPA, signed in as `sync_user`
    (same server vault as Obsidian A/B). Function-scoped: fresh tab per test."""
    from helpers.web_spa import WebSpaPeer

    peer = WebSpaPeer(SPA_URL, sync_user[0], sync_password)
    await peer.start()
    yield peer
    await peer.stop()


@pytest.fixture(scope="session")
def api_iso(isolation_user, iso_client_id):
    """API client for isolation user. Uses API key (provider-agnostic).

    Pre-registers the same client_id Obsidian C will use so max_vaults=1
    doesn't trip when both code paths touch the same vault.
    """
    api = ApiClient(API_URL, isolation_user[2])
    try:
        api.register_vault(f"e2e-iso-vault-w{_WORKER}", iso_client_id)
    except Exception:
        pass
    return api


@pytest.fixture(scope="session")
def resumed_api(resumed_user, resumed_client_id):
    """API client for the resumed-device user's private vault.

    test_82 verifies resumed B's PUSH landed server-side via this client,
    so it must target the SAME (private) vault the resumed pair joins —
    not sync_user's shared accumulator vault. Pre-registers the vault so
    the plugin's own register is a no-op and vault-scoped polls don't 404.
    """
    api = ApiClient(API_URL, resumed_user[2])
    try:
        api.register_vault(f"e2e-resumed-vault-w{_WORKER}", resumed_client_id)
    except Exception:
        pass
    return api


@pytest.fixture
def resumed_vault_id(resumed_api, resumed_client_id):
    """Server vault id of the resumed pair's private vault (see sync_vault_id)."""
    return _registered_vault_id(resumed_api, f"e2e-resumed-vault-w{_WORKER}", resumed_client_id)


# ---------------------------------------------------------------------------
# Vault paths (convenience)
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session")
def vault_a(obsidian_a):
    return obsidian_a.vault_path


@pytest.fixture(scope="session")
def vault_b(obsidian_b):
    return obsidian_b.vault_path


@pytest.fixture(scope="session")
def vault_c(obsidian_c):
    return obsidian_c.vault_path


# ---------------------------------------------------------------------------
# Plugin-surface assertion (replaces per-test has_* skip guards)
# ---------------------------------------------------------------------------

@pytest.fixture(autouse=True)
async def _track_apikey_wipe(request):
    """After each test, log if apiKey on cdp_a went empty in mem or disk.

    PR #162 surfaced a flake where test_66/69/70 hit `apiKeyLen: 0` on
    both memory AND disk — meaning a PRIOR test wrote ``apiKey: ""`` via
    saveSettings. Memory-only diagnostic can't identify the wiper.
    This hook probes apiKey at teardown and logs WHICH test transitioned
    it from non-empty → empty. Adds ~30 ms / test that uses cdp_a.

    Skips tests that don't use cdp_a (api_only, etc.).
    """
    yield
    if "cdp_a" not in request.fixturenames:
        return
    try:
        cdp_a_val = request.getfixturevalue("cdp_a")
    except (pytest.FixtureLookupError, Exception):
        return
    try:
        state = await cdp_a_val.evaluate(
            """
            (async () => {
                const p = app.plugins.plugins['engram-vault-sync'];
                const memK = (p.settings?.apiKey || '');
                const memR = (p.settings?.refreshToken || '');
                let diskK = '', diskR = '';
                try {
                    const data = await p.loadData() || {};
                    const ds = data.settings || {};
                    diskK = ds.apiKey || '';
                    diskR = ds.refreshToken || '';
                } catch (_) {}
                return {
                    memApiKeyLen: memK.length,
                    memRefreshTokenLen: memR.length,
                    diskApiKeyLen: diskK.length,
                    diskRefreshTokenLen: diskR.length,
                };
            })()
            """,
            await_promise=True,
        )
    except Exception as e:
        logging.getLogger(__name__).warning(
            "apikey-wipe probe failed for %s: %s", request.node.nodeid, e
        )
        return
    if not isinstance(state, dict):
        return
    mem_k = state.get("memApiKeyLen", 0)
    disk_k = state.get("diskApiKeyLen", 0)
    mem_r = state.get("memRefreshTokenLen", 0)
    if mem_k == 0 and disk_k == 0 and mem_r == 0:
        logging.getLogger(__name__).error(
            "APIKEY-WIPE detected after %s — mem=%d/%d disk=%d/%d",
            request.node.nodeid, mem_k, mem_r, disk_k,
            state.get("diskRefreshTokenLen", 0),
        )


@pytest.fixture(autouse=True)
async def _assert_no_vault_binding_leak(request):
    """Fail the test that leaves a plugin bound to a fake or mismatched vault.

    A test that fakes settings.vaultId and does not rebind the channel leaves
    the sync gate closed for every later test on that instance; the victims
    then time out with "not on server after 120s" and a clean server log
    (run 39596495602: test_51 leaked into test_38/58/86). Check at teardown so
    the culprit fails, not the victims. Cost: one CDP evaluate per instance.
    """
    yield
    for name in ("cdp_a", "cdp_b", "cdp_c"):
        if name not in request.fixturenames:
            continue
        try:
            state = await request.getfixturevalue(name).vault_binding_state()
        except Exception as e:  # noqa: BLE001 — probe must not mask the test result
            logging.getLogger(__name__).debug("vault-binding probe skipped %s: %s", name, e)
            continue
        # Sentinel only: a settings/channel mismatch can be legitimate mid-churn
        # (re-register, sign-out), so it would add false reds.
        if SIMULATED_SWITCH_VAULT_ID in {state.get("settings"), state.get("channel")}:
            pytest.fail(
                f"{request.node.nodeid} left {name} on the simulated-switch vault id: {state}. "
                "Restore via cdp.restore_vault_identity() in a finally."
            )


@pytest.fixture(autouse=True)
async def _isolate_offline_queue(request):
    """Reset each used instance's offline queue + issues BEFORE every test.

    Obsidian instances are session-scoped (one process per worker for the
    whole suite), but every test re-registers its vault, so settings.vaultId
    churns across tests. The offline queue keys entries by `{vaultId}:{path}`
    and flushQueue dequeues by the CURRENT settings.vaultId — so an entry
    enqueued under a prior test's vaultId can never be dequeued and lingers
    in the queue forever (`queue.size` counts entries across ALL vaultIds).

    Any offline test that doesn't fully drain leaks those orphaned entries
    into every later test; drain-to-zero tests (test_24/test_29) then fail
    with "Queue not drained" against foreign-vaultId entries they never
    created. engram#635 misdiagnosed this as an offline-flag load race and
    only stabilized the flag timing, so the failure kept recurring.

    Clearing per-test guarantees each test starts from an empty queue. Skips
    tests that don't use a CDP instance (api_only, etc.). Best-effort: an
    instance not yet booted on this worker must not fail the test, so a reset
    error is logged at debug and swallowed (no real state to corrupt).
    """
    for name in ("cdp_a", "cdp_b", "cdp_c"):
        if name not in request.fixturenames:
            continue
        try:
            cdp = request.getfixturevalue(name)
            await cdp.reset_sync_state()
        except Exception as e:  # noqa: BLE001 — best-effort pre-test isolation
            logging.getLogger(__name__).debug(
                "offline-queue reset skipped for %s/%s: %s",
                name, request.node.nodeid, e,
            )
    yield


@pytest.fixture(scope="session", autouse=True)
async def _assert_plugin_surfaces(cdp_a):
    """Hard-fail once if the plugin under test lacks required surfaces.

    Previously every Sync-Center / SyncPreview / search / command-palette /
    echo-suppression test carried its own ``pytest.skip`` autouse guard that
    asked CDP for a single ``typeof`` or ``has_command`` check.  Those guards
    were written for the era when CI shipped multiple plugin SHAs side-by-side
    and tests had to tolerate older builds. The plugin has been stable for
    months — every checked surface now ships in every build — so the guards
    became dead code that silently skipped tests when something WAS broken
    (e.g. a build that failed to expose a command would just disappear from
    the suite instead of failing).

    Single bulk probe runs once per session. If anything is missing the suite
    fails loudly with the offending names listed, which is the signal we
    actually want.  Add new entries here, not in individual test files.
    """
    await cdp_a.wait_for_plugin_ready(timeout=30)
    missing = await cdp_a.evaluate(
        """
        (() => {
            const p = app.plugins.plugins['engram-vault-sync'];
            const cmds = [
                'sync-now', 'push-all', 'pull-all', 'show-sync-log',
                'search', 'open-search-sidebar', 'open-sync-center',
            ];
            const missing = [];
            if (typeof p.markSyncGateAccepted !== 'function') missing.push('markSyncGateAccepted');
            if (typeof p.registerVault !== 'function') missing.push('plugin.registerVault');
            if (typeof p.api?.registerVault !== 'function') missing.push('api.registerVault');
            if (!(p.syncEngine?.syncState instanceof Map)) missing.push('syncState:Map');

            // Lists come from REQUIRED_ENGINE_METHODS / _PROPS in this module —
            // see their docstrings for why this check exists.
            for (const m of """ + json.dumps(REQUIRED_ENGINE_METHODS) + """) {
                if (typeof p.syncEngine?.[m] !== 'function') missing.push(`syncEngine.${m}()`);
            }
            // Presence only, and STRICTLY `=== undefined`: `lastSync` is "",
            // `ready` is false and `noteIdMap` is null in a freshly constructed
            // engine, so anything looser (falsy, == null) would fail every suite
            // at session start. Undefined is the failure that matters — a
            // renamed field reads as undefined and every access downstream
            // silently no-ops or throws mid-suite.
            for (const f of """ + json.dumps(REQUIRED_ENGINE_PROPS) + """) {
                if (p.syncEngine?.[f] === undefined) missing.push(`syncEngine.${f}`);
            }
            for (const id of cmds) {
                if (!app.commands.findCommand(`engram-vault-sync:${id}`)) {
                    missing.push(`command:${id}`);
                }
            }
            const ribbon = Array.from(document.querySelectorAll('.side-dock-ribbon-action'))
                .some(el => el.getAttribute('aria-label')?.includes('Engram'));
            if (!ribbon) missing.push('ribbon');
            return missing;
        })()
        """
    )
    if missing:
        pytest.fail(
            "Plugin under test is missing required surfaces: "
            + ", ".join(missing)
            + ". Either the build is broken or the plugin lost a feature these "
              "tests rely on. Update src/, not the test."
        )


# ---------------------------------------------------------------------------
# Session-wide cleanup (runs AFTER all tests)
# ---------------------------------------------------------------------------

@pytest.fixture(scope="session", autouse=True)
def session_cleanup(request, auth_provider):
    """Cleanup runs after the entire session, regardless of pass/fail.

    Captures provider user IDs during setup (before fixtures are torn down)
    so cleanup can run safely during teardown.
    """
    provider_user_ids = []
    for fixture_name in ("sync_user", "isolation_user"):
        try:
            user_tuple = request.getfixturevalue(fixture_name)
            if user_tuple and user_tuple[1]:
                provider_user_ids.append(user_tuple[1])
        except (pytest.FixtureLookupError, pytest.skip.Exception):
            pass

    yield

    # Provider-specific cleanup (e.g., delete Clerk users)
    for uid in provider_user_ids:
        auth_provider.cleanup_user(uid)
    # Per-run safety net: delete EVERY Clerk user this session created, not
    # just the shared sync_user/isolation_user fixtures. Individual tests
    # (billing, oauth, connections) provision their own users; without this
    # they leaked every run and only the hourly orphan reaper caught them —
    # which a heavy-CI burst outpaces, exhausting the 100-user quota and
    # 403'ing all Clerk-auth e2e. Scoped to THIS client's creations, so it
    # never races a sibling run. See helpers/clerk.py ClerkClient.cleanup_tracked.
    clerk = getattr(auth_provider, "clerk_client", None)
    if clerk is not None:
        try:
            n = clerk.cleanup_tracked()
            if n:
                logging.getLogger(__name__).info("Reaped %d tracked Clerk users", n)
        except Exception as e:
            logging.getLogger(__name__).error("Tracked Clerk cleanup failed: %s", e)
    # DB cleanup: scoped to THIS worker's users via the w{N} ts suffix
    # so a worker finishing early doesn't delete another worker's users
    # mid-run. Emails look like e2e-sync-20260416...w{N}+clerk_test@example.com
    # (the `+clerk_test` plus-tag tells Clerk dev to skip outbound email
    # delivery — see docs/context/clerk-instance-swap-gaps.md), so
    # `%w{N}+clerk_test@example.com` matches only this worker's rows.
    for domain in ("example.com", "test.local", "test.com"):
        pattern = f"e2e-%w{_WORKER}+clerk_test@{domain}"
        try:
            cleanup_test_data(pattern)
        except Exception as e:
            logging.getLogger(__name__).error("DB cleanup failed for %s: %s", pattern, e)
    # No blob cleanup step. Attachments go to one permanent bucket on the
    # central FastRaid MinIO whose objects expire via a server-side ILM rule
    # (7 days) — see ci/compose.yml. Deleting them from here is what created
    # the leak this replaces: teardown that must be remembered gets skipped on
    # cancel, and `mc rb` from one pytest session removed the bucket out from
    # under the next session in the same job.
    # Vault cleanup
    cleanup_vaults()
