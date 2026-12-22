"""Prove that one Obsidian instance ships its log lines to the server."""

import asyncio
import time
from datetime import UTC, datetime


async def wait_for_own_log_line(cdp, api, folder: str, timeout: float = 30) -> dict:
    """Push fresh notes until the server holds the plugin's line for one.

    Waiting for "any plugin line" is not enough, for two reasons:

    - The server keeps the first 1000 lines of a batch and drops the rest
      (Engram.Logs). The suite lifts the plugin's 200-line buffer cap, so after
      test_77 one flush sent 3562 lines and this test's own were cut (run
      50997882141). So the backlog goes out before anything is written.
    - The plugin holds back a repeated line for 60 s ("FullSync started").
      `Push start: n12 ...` names the note, so a fresh path is never a repeat.

    One new path per attempt: a line cut from a batch is never sent again.
    """
    device = await cdp.evaluate("app.plugins.plugins['engram-vault-sync'].deviceId")
    assert device, "Instance has no deviceId; its log rows cannot be told apart."
    await cdp.flush_remote_logs()

    since = datetime.now(UTC).isoformat()
    deadline = time.monotonic() + timeout
    attempt = 0
    rows: list[dict] = []
    while time.monotonic() < deadline:
        attempt += 1
        await cdp.push_file_now(f"{folder}/line-{attempt}.md", f"# Log line {attempt}")
        await cdp.flush_remote_logs()
        rows = api.list_logs(since=since, limit=1000, device_id=device)
        for row in rows:
            if row.get("category") == "push" and row.get("message", "").startswith("Push start: "):
                return row
        await asyncio.sleep(1)

    raise AssertionError(
        f"No 'Push start' line from device {device} reached the server after "
        f"{attempt} pushes in {timeout:.0f} s: remote logging is off or not "
        f"delivering. Lines it did ship: {[r.get('message', '')[:80] for r in rows[:10]]}"
    )
