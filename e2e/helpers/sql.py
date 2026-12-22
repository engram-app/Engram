"""SQL against the CI Postgres, via `docker exec ... psql`.

Every harness caller goes through here, so the container name, the flags and
the time limit live in one place. No retries: statements may not be
idempotent.
"""

from __future__ import annotations

import os
import subprocess

CI_POSTGRES_CONTAINER = os.environ.get("CI_POSTGRES_CONTAINER", "engram-postgres-1")

# Covers `docker exec` start-up on a busy runner, not just the statement:
# 10 s failed unrelated PRs on a one-row primary-key read.
SQL_TIMEOUT_SECONDS = 60


def psql(sql: str, *flags: str, stdin: bool = False) -> subprocess.CompletedProcess[str]:
    """Run `sql` and return the finished process without checking it.

    `flags` are extra psql options (`-tA`, `-F`, ...). `stdin=True` feeds the
    text to psql as a script, which meta-commands such as `\\set` need.
    """
    argv = ["docker", "exec", "-i", CI_POSTGRES_CONTAINER,
            "psql", "-U", "engram", "-d", "engram", *flags]
    if not stdin:
        argv += ["-c", sql]
    return subprocess.run(
        argv,
        input=sql if stdin else None,
        capture_output=True,
        text=True,
        timeout=SQL_TIMEOUT_SECONDS,
    )


def psql_checked(sql: str, what: str, *flags: str) -> str:
    """Stdout of `sql`; raises RuntimeError naming `what`, with psql's stderr."""
    result = psql(sql, *flags)
    if result.returncode != 0:
        raise RuntimeError(f"{what} failed: {result.stderr.strip()}")
    return result.stdout


def psql_one(sql: str, what: str) -> str:
    """Bare (`-tA`) stripped output, for reading one value or one column."""
    return psql_checked(sql, what, "-tA").strip()
