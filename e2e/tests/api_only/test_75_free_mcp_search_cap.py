"""E2E test 75: the Free AI search budget binds every transport.

`ai_searches_per_day` is charged inside `Engram.Search.search/4` — the single
funnel every retrieval passes through — rather than at each transport. The
predecessor design charged in a plug guarded on `request_path: "/api/search"`,
so MCP tool calls, which arrive as a JSON-RPC body at `POST /api/mcp`, went
unmetered for the whole life of that plug. See
docs/context/mcp-bypasses-path-shaped-plugs.md.

Unit tests for a charge site can prove the rule and never the routing. This
proves the routing against a real server:

  - a Free user's `search_notes` MCP call succeeds while budget remains,
  - the next one comes back as an MCP tool error naming the limit key,
  - `POST /api/search` for the SAME user is refused too — one budget, two
    transports, so a client cannot launder searches by switching protocol,
  - a non-search MCP tool still works, i.e. we capped searches and not the
    whole server.

Auth is the OAuth device flow (internal JWT), the most common Free MCP path.
An API key would reach the same cap: the meter is charged at the search cost
site whatever the credential (#1974).
"""

from __future__ import annotations

import asyncio
import logging
import os
import subprocess

import pytest

from helpers.api import ApiClient
from helpers.clerk import ClerkClient
from helpers.oauth import provision_oauth_tokens

logger = logging.getLogger(__name__)

API_URL = os.environ.get("ENGRAM_API_URL", "http://localhost:8100/api")
CLERK_SECRET = os.environ.get("E2E_CLERK_SECRET_KEY", "")
CI_POSTGRES_CONTAINER = os.environ.get("CI_POSTGRES_CONTAINER", "engram-postgres-1")

pytestmark = pytest.mark.skipif(
    not CLERK_SECRET,
    reason="E2E_CLERK_SECRET_KEY not set — Clerk auth required for Free MCP search cap test",
)

# Pinned to 1 so the boundary is tight and the test spends one token, not 15.
# DailyCap refills at capacity/86_400 per second, so a capacity of 1 regenerates
# in ~24h — nothing leaks back inside a test run.
SEARCH_BUDGET = 1


def _set_search_cap(clerk_user_id: str, value: int) -> None:
    """Pin ai_searches_per_day for one user via an operator override.

    Keyed on `users.external_id` (the Clerk user id) rather than email:
    provision_oauth_tokens mints the email internally and does not return it.
    A DB trigger pg_notifies on user_limit_overrides writes, so OverrideCache
    picks this up without a restart.
    """
    sql = (
        "INSERT INTO user_limit_overrides (user_id, key, value, reason, set_by) "
        f"VALUES ((SELECT id FROM users WHERE external_id = '{clerk_user_id}'), "
        f"'ai_searches_per_day', '{{\"v\": {value}}}'::jsonb, 'e2e-test', 'e2e') "
        "ON CONFLICT (user_id, key) DO UPDATE "
        "SET value = EXCLUDED.value, set_at = NOW()"
    )
    result = subprocess.run(
        [
            "docker",
            "exec",
            "-i",
            CI_POSTGRES_CONTAINER,
            "psql",
            "-U",
            "engram",
            "-d",
            "engram",
            "-c",
            sql,
        ],
        capture_output=True,
        text=True,
        timeout=10,
    )
    if result.returncode != 0:
        raise RuntimeError(f"_set_search_cap failed: {result.stderr.strip()}")
    assert "INSERT 0 1" in result.stdout, (
        f"override did not apply (user not found?): {result.stdout.strip()}"
    )


def test_free_mcp_search_cap_binds_and_is_shared_with_rest():
    clerk = ClerkClient(CLERK_SECRET)
    clerk_user_id, tokens = asyncio.run(
        provision_oauth_tokens(clerk, API_URL, label="mcpcap")
    )
    token = tokens["access_token"]
    vault_id = tokens["vault_id"]
    api = ApiClient(API_URL, token)
    api.session.headers["X-Vault-ID"] = vault_id

    # Stays Free on purpose — provision_oauth_tokens does not call
    # grant_test_plan, so §G defaults hold and the cap under test is real.
    _set_search_cap(clerk_user_id, SEARCH_BUDGET)

    # Seed one note so a successful search has something to match and an empty
    # result cannot be mistaken for a refusal.
    api.create_note("Health/Supplements.md", "# Supplements\n\nOmega 3 and vitamin D.")

    # 1. Budget remains → the tool answers normally.
    first, status = api.mcp_call("search_notes", {"query": "supplements"})
    assert status == 200, f"MCP transport should answer 200; got {status}"
    assert "result" in first, f"first MCP search should succeed; got {first}"
    assert "error" not in first, f"first MCP search should not error; got {first}"

    # 2. Budget spent → MCP tool error naming the limit key. Before the fix this
    #    returned a normal result forever: the plug never saw /api/mcp. The key
    #    rides in `_meta` (the MCP twin of the REST 402's `limit_key`), not in
    #    the text: the model relays the text to the user in plain words.
    second, _ = api.mcp_call("search_notes", {"query": "supplements"})
    result = second.get("result", {})
    assert result.get("isError"), (
        f"second MCP search must be refused — the Free budget does not bind "
        f"the MCP transport; got {second}"
    )
    meta = result.get("_meta", {})
    assert meta.get("engram.page/limit_key") == "ai_searches_per_day", (
        f"the refusal must carry the limit key so clients can route the upgrade "
        f"prompt, and must be distinguishable from an outage; got {result}"
    )
    assert meta.get("engram.page/error_code") == "rate_limited", result

    # 3. Same bucket over REST. Switching transport must not buy more searches.
    rest = api.search_response("supplements")
    assert rest.status_code == 402, (
        f"POST /api/search must share the MCP bucket; got {rest.status_code}: "
        f"{rest.text[:300]}"
    )
    body = rest.json()
    assert body["reason"] == "ai_searches_per_day_exceeded", body
    assert body["limit_key"] == "ai_searches_per_day", body

    # 4. We capped searches, not the server. A non-search tool still answers.
    folders, _ = api.mcp_call("list_folder", {"folder": "", "recursive": True, "vault_id": vault_id})
    assert "result" in folders, (
        f"list_folder must not be charged to the search bucket; got {folders}"
    )
