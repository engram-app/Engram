#!/usr/bin/env python3
"""Fail if a workflow job can read release credentials outside the `release` env.

Usage:
    check_workflow_secret_env.py .github/workflows/*.yml

The release credentials (the infra GitHub App key, Cloudflare, Sentry, Grafana
annotation and LobeHub tokens) live in the `release` GitHub environment, whose
deployment policy only admits `main` and `release-v*` tags. A job only receives
them if it declares `environment: release`. This check keeps it that way:

  1. secret-without-env: a job references one of RELEASE_SECRETS but does not
     declare `environment: release` (string or `{name: release}` form).
  2. workflow-level-secret: a workflow-level `env:` references one of
     RELEASE_SECRETS (that would hand it to every job).
  3. unpinned-action: a job that holds release secrets, or mints an OIDC token
     (`id-token: write`), uses a third-party action (owner other than
     `actions/`) that is not pinned to a full 40-char commit SHA.
  4. inherit-secrets: a reusable-workflow call passes `secrets: inherit`.

Exit 0 when clean, 1 on any finding.
"""
from __future__ import annotations

import json
import re
import sys

import yaml

RELEASE_ENV = "release"
RELEASE_SECRETS = (
    "GH_APP_PRIVATE_KEY",
    "CLOUDFLARE_API_TOKEN",
    "CLOUDFLARE_ACCOUNT_ID",
    "SENTRY_AUTH_TOKEN",
    "GRAFANA_ANNOTATION_TOKEN",
    "LOBEHUB_CREDENTIALS",
)
SECRET_RE = re.compile(r"secrets\.(" + "|".join(RELEASE_SECRETS) + r")\b")
SHA_RE = re.compile(r"@[0-9a-f]{40}$")


def _text(node) -> str:
    return json.dumps(node, default=str)


def _env_name(job: dict):
    env = job.get("environment")
    if isinstance(env, dict):
        return env.get("name")
    return env


def _has_oidc(perms) -> bool:
    if isinstance(perms, dict):
        return perms.get("id-token") == "write"
    return perms == "write-all"


def _third_party_unpinned(job: dict):
    for step in job.get("steps") or []:
        uses = step.get("uses") if isinstance(step, dict) else None
        if not uses or uses.startswith(("./", "docker://", "actions/")):
            continue
        if not SHA_RE.search(uses):
            yield uses


def check_file(path: str) -> list[str]:
    with open(path, encoding="utf-8") as fh:
        wf = yaml.safe_load(fh) or {}
    problems: list[str] = []
    for m in sorted(set(SECRET_RE.findall(_text(wf.get("env") or {})))):
        problems.append(f"{path}: workflow-level-secret: env references secrets.{m}")
    wf_oidc = _has_oidc(wf.get("permissions"))
    for name, job in (wf.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        if job.get("secrets") == "inherit":
            problems.append(f"{path}: job {name}: inherit-secrets: use explicit secrets")
        used = sorted(set(SECRET_RE.findall(_text(job))))
        if used and _env_name(job) != RELEASE_ENV:
            problems.append(
                f"{path}: job {name}: secret-without-env: uses "
                f"{', '.join(used)} without `environment: {RELEASE_ENV}`"
            )
        oidc = _has_oidc(job["permissions"]) if "permissions" in job else wf_oidc
        if used or oidc:
            for uses in _third_party_unpinned(job):
                problems.append(
                    f"{path}: job {name}: unpinned-action: {uses} (pin to a full commit SHA)"
                )
    return problems


def main(argv: list[str]) -> int:
    if not argv:
        print("usage: check_workflow_secret_env.py <workflow.yml>...", file=sys.stderr)
        return 2
    problems = [p for path in argv for p in check_file(path)]
    for p in problems:
        print(f"::error::{p}")
    if problems:
        print(f"{len(problems)} release-credential finding(s).", file=sys.stderr)
        return 1
    print(f"OK: release credentials gated in {len(argv)} workflow file(s).")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
