"""Shared parsing of .github/workflows/verify.yml for the CI self-check scripts
(check_gates_test.sh, merge_group_test.sh). One source of truth for how the
`ci` job's check-gates call is read, so the two checks cannot drift apart.
"""
import re

GATE_ARG = re.compile(r'"([\w-]+):\$\{\{ needs\.[\w-]+\.result \}\}:\$\{\{ (.*?) \}\}"')


def gate_args(jobs):
    """[(gate, SKIP_INTENDED expression)] from `ci`'s check-gates call."""
    run = next(s["run"] for s in jobs["ci"]["steps"] if s.get("name") == "Check required jobs")
    return GATE_ARG.findall(run)
