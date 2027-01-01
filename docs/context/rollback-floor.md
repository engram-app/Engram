# Rollback floor

_Last verified: 2026-12-29_

When to read this: shipping a change an older release cannot read (a write stop, a contract migration), rolling prod back, or raising the floor.

## What it is

The rollback floor is the oldest release prod may run. It is one line in `priv/release_floor` (`release-vX.Y.Z`; read the file for today's value), the single source of truth for `Engram.Release.Floor` and for both deploy checks below.

- **Raising the floor** is a PR changing that line, the one source of truth (tests read the file). It is Todd's decision, because it removes rollback targets. The tag must exist first: the floor names a released tag, never a commit on main. `scripts/check_floor_tag_on_main.sh` (verify.yml static checks) fails a floor whose tag does not exist or is not on main, because such a floor refuses every deploy and the override cannot pass a missing tag.
- **Code that needs a floor** states it with a test, `assert Floor.at_least?("release-vX.Y.Z")`. That test is red while the file says less, so the code cannot merge before the floor is raised. Example: R9 release E's note folder hash write stop needs the floor at the release that ships C, because 0.76 matches folder search by the hash and 0.78.1 matches folder deletes by it.
- **A floor can require commits.** `priv/release_floor_contains` lists `<sha> <why>` lines; `scripts/check_floor_tag_on_main.sh` fails unless the floor tag contains each one. The S5 write stop (Engram#2523) lists 2609's merge commit, so a floor raised to a tag cut before the moved-folder feed merged cannot pass. The S6 release D floor lists the D readers its stops need: 2641 (root writes) on main, and 2639, 2640, 2642 for the release E write stops. The S6 release E floor lists 2649 (the marker write stop) and 2652 (the marker delete): it makes `FolderMarkerDelete` runnable, though its `folder_marker_delete` kill switch stays default off. The S6 release J floor (raised by release K) lets K drop `folders.full_path_hmac` and `folders_full_path`, which release I still reads; it lists J's merge commit (Engram#2707), and `floor_test.exs` is red until that line is there. The release N floor (release-v0.99.0, Engram#2733) lists M's merge commit (Engram#2729): N's path write stop (`Notes.PathWrites`) writes keyless notes only M and later read, so once one exists prod can never roll back below 0.99.0, even with the override; the `path_write_stop` flip-back stops new keyless rows but does not convert old ones. The release O floor (release-v0.101.0) lists O's merge commit (Engram#2739): release P drops notes path_ci_hmac, path_ci_id, path_length and path_len, which every release before O still reads, so prod can never roll back below 0.101.1 once P runs. It is raised to release-v0.101.1 and also lists 2741 (the `note_name_key` backfill and names-only gate) and 2745 (keyless batch reads): 0.101.0 still reads by name only before the backfill finishes and misses keyless notes in MCP get_notes, so it is not a safe rollback target. The release-v0.107.1 raise for retiring `chunks` (lists 2806 and 2826) is archived in `docs/context/archive/rollback-floor-chunks-raise.md`. The release-v0.131.2 floor lists 3346 (`dense4_512`) and 3403 (the daily re-index never charges users): the delete of the 16-bit search vectors (`qdrant-4bit-vectors.md`) has no undo, and a release without 3346 refuses the collection after it. A raise merges as a `fix(release):` commit so release-please cuts that release (a `chore:` commit alone cuts none).
- **Nothing reads the floor at runtime.** Once the floor passes a gate's release, the gate is deleted, not kept as a check (T1e removed the `floors?`/`root_writes?` compile-time checks and the fleet reader-level checks); `floor_test.exs` then pins the floor at or above that release with a literal tag, so lowering it goes red. The floor only limits where prod may be rolled back to. Self-host is supported on the latest release only; an older install upgrades through each floor release in turn (README). Skipping a floor release, or downgrading below the floor, is unsupported.
- **The raise and the code that needs it may share a release, even a PR** (R5, Engram#2911, did). What must come first is the floor release itself: tagged, and running in prod. No check proves it ever ran in prod (they compare tags and commits only), so confirm that by hand, and wait out the watch (48 h unless Todd says less). The raise takes effect when it merges to main, not when it deploys: from then on every rollback below the new floor is refused.

## The checks

1. **engram-infra `engram-rollback-floor.yml` (the real gate, LIVE).** engram-infra#1806 merged 2026-11-11 09:26Z, and `engram-rollback-floor` is a required check on engram-infra main (`main/github/repos.tf:43`, `required_checks = ["ci", "engram-rollback-floor"]`). It runs on every engram-infra PR, including the ones that move an Engram image pin (the prod bump PR, rollbacks included, and the staging bump PR). It fails unless each pinned commit descends from the floor tag in this repo's main, so a red check blocks the merge. Details and the image-path table are in engram-infra `docs/context/engram-rollback-floor.md`.
2. **`deploy-prod.yml` `release-floor-gate` (defense in depth).** It reads the floor from `origin/main:priv/release_floor`, never from the tagged commit (an old commit carries an older floor), and runs `scripts/check_release_floor.sh`, which fails closed. A refusal posts `DEPLOY BLOCKED` to the Discord alerts channel. **It cannot stop a rollback to a commit from before this job existed:** a tag push runs the deploy-prod.yml OF THE TAGGED COMMIT, and that file has no floor step. That is why the engram-infra check exists.

## Accepted risk: the floor tag can be moved

Engram has no tag ruleset on `release-v*` yet, so anyone with write access can force-push the floor tag to an older commit, and both checks follow it (deleting it fails closed). This is accepted pending a `release-v*` tag ruleset, a Todd decision taken when R3a first raises the floor. Rulesets are TF-managed in engram-infra `main/github/rulesets.tf`.

## Incident override

- deploy-prod: an annotated tag whose message contains `[allow-below-floor]`, the `[skip-release-e2e]` pattern:
  `git tag -a release-vX.Y.Z -m "[allow-below-floor] incident: <reason>" <sha>`
- engram-infra: the `allow-below-floor` label on the bump PR.

Both pass with a `::warning::` and a step-summary line. Below the floor, the old code may misread data newer releases wrote (that is what the floor records), so the incident notes must say why.

## Tests

`test/scripts/check_release_floor_test.sh` (verify.yml static checks): a descendant passes; a pre-floor commit and a commit off a pre-floor branch fail; a missing, empty or malformed floor and an unknown commit fail; the override passes loudly. `test/engram/release/floor_test.exs` pins the file and `at_least?/1`. `test/scripts/check_floor_tag_on_main_test.sh` covers the merge-time tag check, and `test/scripts/deploy_prod_floor_wiring_test.sh` pins how the workflows call these scripts.
