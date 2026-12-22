"""Test 81: suite-wide remote logging is on by default.

Regression guard for the harness seed in helpers/obsidian.py
(``diagnosticsEnabled: True``). Unlike test_16, this test NEVER calls
``enable_remote_logging`` — the whole point is that every device already
ships client logs without a per-test opt-in, so a delivery flake's first
failing run carries client-side evidence (consumed by
helpers/log_oracle.py). If someone drops the seed, this fails loudly.
"""

import pytest

from helpers.plugin_logs import wait_for_own_log_line


@pytest.mark.asyncio
async def test_client_logs_ship_without_opt_in(cdp_a, api_sync):
    # NOTE: no cdp_a.enable_remote_logging() — capture must be on from the seed
    # (diagnosticsEnabled in helpers/obsidian.py).
    row = await wait_for_own_log_line(cdp_a, api_sync, "E2E/Rlog81")
    assert row.get("plugin_version"), f"Not a plugin line: {row}"
