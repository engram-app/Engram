# CI pipeline & gating (post testing-architecture migration)

Canonical reference for what runs in `verify.yml` / `deploy-prod.yml`, on which
trigger, and — crucially — what **gates** (blocks a merge/deploy) versus what
merely **runs and reports**. Written after the 2026-07 testing-architecture
migration that moved the merge gate off the flaky real-Obsidian e2e suite and
onto deterministic proofs.

## The one idea

The migration did **not** stop e2e from running on PRs. It stopped e2e from
**gating** PRs. The real-Obsidian suites still execute on a PR and post their
own red/green check — they just no longer count toward "can this merge." The
merge gate is now the **deterministic** layer:

- backend `unit-tests` (includes the CRDT head-consistency **property test**),
- the plugin **sim tier** (seeded convergence sim, differential gate for #282),
- and the new **headless-protocol** tier (real engine vs real backend, event
  barriers, no Obsidian) — currently report-only, baking toward required.

Flaky is no longer blocking, but flaky is still **visible** (warnings on every
ref, the nightly flake ledger) and still blocks every release.

The three e2e suites (`e2e-clerk`, `e2e-crdt`, `e2e-browser`) do not run on
a push to main at all (2026-12-10): they gate nothing there.
`test/scripts/main_push_e2e_test.sh` (static checks) pins that they still run on
branch pushes, the nightly, plugin dispatches and the release gate's dispatch.
The release gate never reads the main-push run: it only reuses or starts a
`workflow_dispatch` run. `headless-protocol` is unchanged.

main does not re-execute suites from scratch. It replays the branch's proof via
the content-addressed marker store when the tree hash matches and executes only
what **missed**. The genuine re-execution before ship is the release gate, which
dispatches with `force_full=true` against the tagged commit. See
[ci-fingerprint-markers.md](ci-fingerprint-markers.md) for the invariant that
makes replaying safe.

## Triggers

| Trigger | Meaning | `is-full`? |
|---|---|---|
| push to a branch (PR) | Normal PR validation | ❌ fingerprint decides what to skip |
| push to `main` (post-merge) | Replays branch markers, runs only what missed; never e2e | ❌ (marker store decides) |
| `schedule` (06:00 UTC) | Nightly full run + flake measurement | ✅ forced |
| `workflow_dispatch` `force_full=true` | Manual "run everything" | ✅ forced |
| `repository_dispatch` | Backend runs e2e for a **plugin** PR, posts a `backend/e2e` status back | — |
| push to `release-please--**` | Release-PR validation. **Must** be push-triggered, see "Why a dispatched check does not count" below. All e2e-* suites self-skip on this ref (the guard is on `github.ref_name`, not the event), main already ran identical content, so only the deterministic gate runs | ❌ |
| `release-v*` tag | `deploy-prod.yml` → release e2e gate → deploy | ✅ (force_full) |

`is-full` (computed by the `fingerprint` job) forces the full suite to actually
execute instead of cache-skipping. It is true only on `schedule`, `[ci-full]` in
the commit message, and `force_full` dispatch. main is tracked separately
(`IS_MAIN`) and only to stop a squash-merge's `[e2e: ...]` tag narrowing main's
e2e matrix.

## Jobs (verify.yml) — what each does and whether it gates

### Deterministic gate — these BLOCK a PR merge (aggregated by `ci`)

| Job | What it does |
|---|---|
| `version-check` | mix.exs is valid semver (branches only; skipped on main / dependabot) |
| `unit-tests` | `mix test` — includes the CRDT head-consistency property test (deterministic convergence proof) |
| `native` | Collects `native-tests` (rustfmt, two release clippy passes, cargo tests + benches) and `native-cross` (wasm32 no-import guard, committed wasm rebuild, kwsearch arm64 binary). Own fingerprint group `native` (native/ + test/support/fixtures), so an Elixir-only PR skips it. Split out of `unit-tests` 2026-12-06; `mix test` never depended on it (the NIF loads from the prebuild-mix cache) |
| `lint` | format + credo + compile-warnings-as-errors |
| `frontend-shard` / `frontend-lint` | SPA build/lint + legal-manifest hash, vitest in 2 shards; `frontend-lint` collects them (skipped on cross-repo dispatch) |
| `e2e-lint` | lint of the e2e harness |
| `storage-database` | storage + DB-layer tests |
| `static-checks` | dialyzer / static analysis |
| `migration-gates` | migration immutability + contract-references and N-1 compat gates (deploy guardrail) |

### Report-only — RUN on PRs but do NOT block merge

| Job | What it does | Where it DOES gate |
|---|---|---|
| `e2e-clerk` | Real Obsidian + Clerk auth E2E | release only |
| `e2e-crdt` | Real Obsidian CRDT sync E2E | release only |
| `e2e-browser` | Real browser / SPA E2E | release only |
| `headless-protocol` | Real SyncEngine vs real backend over WS, event barriers, no Obsidian/Xvfb | (baking — report-only everywhere until it graduates) |

### Infra / orchestration — not gates, they make the above work

| Job | What it does |
|---|---|
| `fingerprint` | Hashes inputs → emits cache-hit signals + `is-full`; decides which jobs skip |
| `prebuild-ci-image` | Builds/loads the shared engram CI docker image |
| `prebuild-mix` | Builds/caches mix deps + `_build` for the LAN mix jobs. Runs only when the branch changed a migration (`ci/bin/changed-migrations`), nightly, or for `huge-notes`/`pg-repack`. Without a migration it skips and `migration-gates` runs on a GitHub VM |
| `ci` | **The single required aggregate** — normalizes skipped jobs, fails on any deterministic red, downgrades e2e to `::warning::` |
| `record-pass` / each job's "Record pass marker" step | Persist green fingerprints so an identical/no-op push short-circuits next time |
| `report-e2e-to-plugin` | Posts the `backend/e2e` cross-repo status to a plugin PR (see "two-repo entanglement") |
| `build-and-publish-image` / `deploy-frontend` / `submit-dep-graph` | Post-merge / main artifact + dep-graph work |

### Measurement only — nightly

| Job | What it does |
|---|---|
| `ledger-append` | On the nightly `schedule`, appends one JSONL line per suite (`e2e-clerk/crdt/browser` **+ `headless-protocol`**) to the `ci-ledger` orphan branch and prints a trailing-14-night flake rate. Never gates. This is the evidence that decides when `headless-protocol` graduates to required. |

### Shards and runner placement (2026-12-21, goal: gate in 7 min)

Before: a branch run took 15-22 min. The arm64 ExUnit job (one 15 min job) or
an e2e suite that waited for lint finished last.

- **`exunit`**: the whole suite on x86 and arm64, 8 shards each, 3 partitions
  per shard (`ci/bin/exunit-shard`). `ci/bin/exunit-plan` balances the
  partitions by the times in `ci/exunit-timings.tsv`; a file with no time still
  runs. When the slowest and fastest partition drift apart, refresh it:
  download the logs of one run's x86 `exunit` jobs and run
  `ci/bin/exunit-plan --refresh <logs>`. `unit-tests` is the required check: it
  collects the shards and `db-gates` (OpenAPI drift, splinter, squawk,
  rollback, the self-host vector-store pin).
- **GitHub-hosted**: `fingerprint`, the e2e collectors, the marker recorders, `exunit`, `db-gates`, `lint`, `frontend-shard`, `frontend-lint`, the release image build, `kwsearch-arm64-main`, and the
  `native` jobs, the small `unit-tests`, `version-check`, `e2e-lint`, `static-checks`, `ci`. Free while
  this repo is public; if it goes private these minutes are billed. The Elixir ones share
  `.github/actions/hosted-mix` (GitHub cache, not the LAN one) and do not wait
  for `prebuild-mix`. `record-gates` saves their markers on GHCR
  (`ci/fingerprint/store.sh`); `ci` waits for it, so a merge finds them. After
  a `mix.lock` change, new branches compile cold until main saves a cache
  (the nightly, at the latest).
- **`e2e-clerk-shard` (3) and `e2e-crdt-shard` (2)**: whole files, split by
  `e2e/scripts/shard_tests.py`. Every shard has its own stack, vaults and Clerk
  users (`E2E_SHARD`). The `e2e-clerk` and `e2e-crdt` jobs collect them; the
  release gate (`deploy-prod.yml`) reads those two names.
- **`e2e-browser-shard` (3, GitHub-hosted)**: the Playwright `local` project in
  two parts, then `ios`, `lighthouse` and `clerk`. One worker per machine: two
  specs on one machine starve each other. `e2e-browser` collects them.
- **e2e does not wait for `lint`.** It did from 2026-12-06, to save the
  ~1 in 8 runs where lint is red, at 3-9 min on every other run.
- **`heavy`** is for e2e. One run's e2e fills 6 heavy runners; with several runs
  active, e2e queues. `gamingpc-*` is off while the PC is in use, which leaves 4.
- **The `native` jobs left `heavy` on 2026-12-22**: they run under 2 min but
  waited 4-5 min for a slot and finished the gate last. `native-tests` and
  `native-arm64` restore crates.io builds that `warm-native` saves on main
  (`.github/actions/native-rust`); `native-cross` restores the cache of
  `kwsearch-arm64-main`, which runs only while `KWSEARCH_S3_BUCKET` is set
  (unset, the cross build is always cold).
- **Any LAN runner** (no weight label): `storage-database`,
  `headless-protocol`. They need the LAN registry or stack,
  not a host. `fingerprint` left the LAN: it waited 14-22 min there on
  2026-12-22, and every other job waits for it.
- **`light`**: only `prebuild-mix`, when its cache is warm. FastRaid is 3-5x
  slower than the other hosts on CPU work.
- `prebuild-mix` follows fingerprint's `mix-pool` output (`ci/bin/mix-pool`):
  `light` only when `skip-native == 'true'` and `mix.lock` plus
  `ci/mix-builder` match main, else `heavy`.

`test/scripts/ci_shards_test.sh` and `runner_pool_test.sh` (static checks) pin
the shard sets, collectors, markers and runner placement. The slowest test modules are in each shard's job summary
(`SLOWMOD` lines, `Engram.Test.SlowModules`).

## Why `ci` is the only required check

Branch protection requires just `ci` (plus `unit-tests`, `lint`) — not the
individual e2e jobs. That is deliberate: `ci` encodes the policy in **logic**,
not in branch protection. The ruleset says "`ci` must pass"; the `ci` job
internally decides a flaky e2e is a `::warning::` while a red unit-test is
`::error::`. So the de-gate was a workflow edit, never a ruleset edit.

`ci`'s `needs` (verified 2026-12-21): `[fingerprint, prebuild-ci-image,
version-check, unit-tests, native, native-arm64, image-arm64, exunit, db-gates,
lint, frontend-shard, frontend-lint, e2e-lint, storage-database, migration-gates,
static-checks, record-gates]` (the last for its timing, not its result). It exits non-zero if a
**deterministic** need failed, if `fingerprint` itself did not succeed (every
gate skipped, nothing verified), or if `e2e-target-suite` is set (a targeted
`[e2e: ...]` run is never mergeable).

**`ci` does NOT wait for the e2e suites.** `e2e-clerk`, `e2e-crdt` and
`e2e-browser` are not in its `needs`, and main's ruleset requires only `lint`,
`ci` and `unit-tests`. So `ci` can be green, and the PR mergeable, while an e2e
suite is still running or has not started. Evidence: PR #2580, run 43133017758:
`ci` 01:25:37Z to 01:25:54Z, `e2e-browser` started 01:28:49Z (e2e-clerk ended
01:33:19Z). Before merging, read the e2e checks themselves (or `record-pass`),
not just `ci`.

## Main re-runs no tests after a merge (fingerprint skip)

A squash-merge has the same tree as the PR head, and the fingerprint store is
content-addressed, so main's `verify` run after a merge **skips every test
job** whose tree already passed on the PR (the e2e suites skip on main whatever
the store says): `frontend lint+types+unit`
(`skip-frontend-lint`, the `if:` at verify.yml ~line 4444), `unit-tests`,
`lint` and migration gates. Only fingerprint, a few cheap
checks and the deploy/publish jobs run (rationale: the `IS_MAIN` comment near
verify.yml lines 480-490). Verified on main runs for f5da04262, 92cfaa6be,
c0874308c, 5d4881b63 and 1c496267a (run 43135948547: fingerprint, static
checks, e2e harness lint, prebuild-mix, `ci`, `record-pass` and the
image/deploy jobs; every test job skipped).

Consequence: only the 06:00 UTC nightly (`schedule`, a full run) re-runs
everything. A load- or timing-dependent test that passed once on the PR is not
run again until that nightly, which is how a #2564 timing bug (an
`attachment-embed.test.ts` assertion made before the mount parse covered the
code) reached main green and only failed on the next PR that touched the
frontend. A test that can fail by timing must be made deterministic, not
trusted from one pass.

A **skipped** required check counts as passing to GitHub rulesets, which is why
a workflow-only or cache-skipped PR shows `ci: skipped` yet is mergeable.

## Why a dispatched check does not count

A `workflow_dispatch` check suite attaches its check runs to the head SHA, is
associated with the PR, and is visible via
`GET /commits/{sha}/check-runs` — but it **never enters the PR's status-check
rollup**. Only `push` and `pull_request` suites do. Branch protection reads the
rollup, so a dispatch-only required check is green everywhere except where it
matters.

This silently broke every release PR. `release-please--**` had been cut from
verify.yml's push trigger, leaving `workflow_dispatch` as its only CI source, so
each release PR sat at `mergeStateStatus: BLOCKED` with `lint`/`ci`/`unit-tests`
green-but-invisible. The releases still shipped because `protect-main` grants
`OrganizationAdmin` `bypass_mode: pull_request` — the bypass masked the defect
for several releases (#1103, then #1119, which is where it was finally caught).
Fixed by restoring the push trigger.

Diagnosing this class: compare `gh pr checks <n>` (rollup — what protection
sees) against `gh api repos/{o}/{r}/commits/{sha}/check-runs` (everything on the
SHA). If the second list is much longer, look at the `event` of the runs that
are missing:

```bash
gh api "repos/{owner}/{repo}/actions/runs?head_sha=$SHA" \
  -q '.workflow_runs[] | "\(.name) | event=\(.event) | \(.conclusion)"'
```

A green required check whose run shows `event=workflow_dispatch` is the tell.
Contrast with any normal `feat/**` PR, whose CI shows `event=push` and merges
fine — that control comparison is what isolates it.

## Gate summary by context

| Check | PR | merge queue (`merge_group`) | main (post-merge) | nightly | release (`release-v*`) |
|---|---|---|---|---|---|
| Deterministic (unit/lint/migration/…) | 🔒 gate | 🔒 gate ♻️ | 🔒 gate ♻️ | runs | 🔒 gate |
| Real-Obsidian e2e | 👁 report | skip | skip | 👁 logged | 🔒 **blocks deploy** |
| `headless-protocol` | 👁 report | skip | 👁 report | 👁 logged | — |
| Flake ledger | — | skip | — | ✍️ writes | — |

🔒 blocks · 👁 runs but informational · ✍️ measures · ♻️ replays the branch's
proof when the content hash matches, executes on a miss

Only the nightly and the release gate are guaranteed **re-executions**. main is
a content-equality check, not a re-run — which is the point, since re-deriving a
result the branch already established cost ~1039 runner-min/week.

## Merge queue (`merge_group`)

`verify.yml` fires on `merge_group` so the GitHub merge queue can gate on
`lint`, `unit-tests` and `ci`. The trigger is inert until the `protect-main`
ruleset in engram-infra turns the queue on. Under the queue:

- The queue commit is the PR squashed onto main plus every PR ahead of it,
  on `gh-readonly-queue/main/pr-<N>-<sha>`. Gates run on that tree and reuse
  content markers like main does. `record-pass` writes the marker, and main
  fast-forwards to the same commit, so the main push replays it.
- `migration gates` runs in the queue too. The queue drops "branch must be up
  to date", so this is where a column drop meets main code merged after the
  branch was cut. The open-PR migration-version scan is skipped there (the
  queue branch matches no PR); the whole-tree duplicate check still runs.
- The immutable-migrations check (static checks) diffs only the PR's own
  squash commit (`HEAD~1..HEAD`) in the queue, because its
  `[allow-migration-edit]` bypass is read from that commit's message. A
  diff from main would blame every PR queued behind a bypassing PR.
- e2e, `version-check` and every publish/deploy/alert job skip. Each queue
  run gets its own concurrency group, because a cancelled queue run ejects
  the PR.
- `test/scripts/merge_group_test.sh` (in static checks) evaluates the
  workflow's real expressions against a merge_group context. Change a gate's
  `if:` and it tells you whether the queue still verifies it.

## The release gate (deploy-prod.yml)

Pushing a `release-v*` tag triggers `deploy-prod.yml`. Its `release-e2e-gate`
job dispatches `verify.yml` with `force_full=true` against the **exact tagged
commit** and **blocks the deploy if any real e2e suite fails** — the "real-app
proof before ship" that replaces PR-time e2e gating.

- Override (emergency ship): put `[skip-release-e2e]` in the **annotated** tag
  message.
- Note: `verify.yml` ignores `release-v*` tags itself; the gate dispatches it
  explicitly with `force_full` so the fingerprint is bypassed.

## Two-repo entanglement (plugin PRs)

A **plugin** PR dispatches the backend e2e suite cross-repo; the backend's
`report-e2e-to-plugin` job posts a `backend/e2e` commit status onto the plugin
commit. As of **#1081** that status is **no longer required** on plugin PRs — it
still runs and posts (visible), but the plugin merge gate is `build-and-test`,
which runs the unit suite **and** the sim differential gate (deterministic
convergence proof). This mirrors the backend policy (e2e report-only-but-visible).

Plugin required checks live in `engram-infra/main/github/repos.tf`
(`Engram-obsidian.required_checks`), rendered into the ruleset by `rulesets.tf`
and applied by engram-infra `ci.yml` on merge to main. To re-impose a
cross-repo e2e gate later, point it at the deterministic **headless tier** once
that graduates, not at the flaky Obsidian suites.

## Related

- Backend de-gate + sim tier + fence fix: see the testing-migration memory and
  `docs/context/testing-architecture-migration.md`.
- Sim fidelity gaps: plugin repo `docs/context/crdt-convergence-sim-fidelity-gaps.md`.
- Runner infrastructure: `../engram-workspace/docs/context/runner-vm-setup.md`.
