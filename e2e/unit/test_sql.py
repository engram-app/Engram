"""SQL against the CI Postgres goes through one helper (helpers/sql.py).

`docker exec` alone can outlast a short limit on a busy runner, so the limit
is shared and generous (run 50992939141 failed at 10 s on a primary-key read).
"""

import subprocess

import pytest

from helpers import billing, sql


@pytest.fixture
def calls(monkeypatch):
    """Replace subprocess.run; `calls.result` is what the next call returns."""

    class Calls(list):
        result = (0, "user-id\n", "")

    seen = Calls()

    def fake_run(argv, **kwargs):
        seen.append((argv, kwargs))
        rc, out, err = seen.result
        return subprocess.CompletedProcess(argv, rc, out, err)

    monkeypatch.setattr(subprocess, "run", fake_run)
    return seen


def test_grant_test_plan_outlasts_a_busy_runner(calls):
    assert billing.grant_test_plan("a@example.com") == "user-id"
    assert calls[0][1]["timeout"] == 60


def test_failure_surfaces_stderr(calls):
    calls.result = (1, "", "ERROR:  relation does not exist\n")
    with pytest.raises(RuntimeError, match="probe failed: ERROR:  relation does not exist"):
        sql.psql_one("SELECT 1;", "probe")


def test_flags_are_kept_and_timeout_is_passed(calls):
    calls.result = (0, "a\tb\n", "")
    assert sql.psql_checked("SELECT 1;", "probe", "-tA", "-F", "\t") == "a\tb\n"
    argv, kwargs = calls[0]
    assert argv == [
        "docker", "exec", "-i", sql.CI_POSTGRES_CONTAINER,
        "psql", "-U", "engram", "-d", "engram",
        "-tA", "-F", "\t", "-c", "SELECT 1;",
    ]
    assert kwargs["timeout"] == sql.SQL_TIMEOUT_SECONDS
    assert kwargs.get("input") is None


def test_stdin_script_is_fed_to_psql_unchecked(calls):
    """cleanup.py needs psql's \\set, which -c does not expand, and reads
    the return code itself."""
    calls.result = (1, "", "No such container")
    result = sql.psql("\\set pat 'x'\n", stdin=True)
    assert result.returncode == 1
    argv, kwargs = calls[0]
    assert "-c" not in argv
    assert kwargs["input"] == "\\set pat 'x'\n"
