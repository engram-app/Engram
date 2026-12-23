# Multi-arch release image (amd64 + arm64)

The release image on GHCR (`latest`, `<version>`, `<sha7>`) and in ECR
(`sha-<sha7>`) is an image index with linux/amd64 and linux/arm64. Prod
Fargate can run arm64 (Graviton, 20% cheaper); self-hosters on either
architecture pull the same tag.

## How it is built (verify.yml)

- **One writer per tag.** `build-and-publish-image` (GitHub-hosted x86) and
  `publish-image-arm64` push their halves to GHCR BY DIGEST, untagged. Only
  `ci/bin/assemble-release-index` (in `mirror-image-to-ecr`) writes the GHCR
  tags `<sha7>`, `<version>` and `latest`. Two writers of the sha tag cost
  three review rounds of rerun bugs on Engram#2867; do not add a second one.
- `image-arm64` (PR, branch push, merge queue; a `ci` gate) and
  `publish-image-arm64` (main push, after `ci`, in parallel with the x86
  build) share `.github/actions/arm64-image`. They run on GitHub's free
  `ubuntu-24.04-arm` runner (free only because this repo is public; a private
  repo would pay per minute), build the arm64 image and run
  `ci/bin/image-nif-smoke`, which loads every NIF (`Engram.Native`, mjml,
  y_ex, bcrypt) inside the image. The publish job also pushes the arm64
  manifest by digest. Layer caches: the GHCR tags `buildcache-arm64` and
  `buildcache-amd64`, written on main by `export-image-cache`, a second build
  that no job waits for. They are not images: never deploy one.
- `mirror-image-to-ecr` joins the two digests into one index under `<sha7>`
  (written once, never moved), moves `<version>` + `latest` forward only,
  copies it to ECR and checks both sides with `ci/bin/require-multiarch`.
- `bump-staging` then pins FastRaid to `<sha7>`. About 2 minutes later than
  when the amd64 build tagged it directly; FastRaid is x86 and pulls the
  amd64 child, the same bytes as before. Self-host pulls are unaffected:
  `latest`/`<version>` already moved only at the join.
- `native-arm64` runs the Rust NIF tests on arm64 (skipped on the main push,
  like `image-arm64`: the merge-queue run already proved that tree).

No QEMU: emulating arm64 on the x86 pools costs 5-10x the CPU on shared boxes.

## Gotchas

- A failed `publish-image-arm64` on main means `mirror-image-to-ecr` is skipped and
  ECR gets nothing for that commit. `deploy-prod.yml` waits on
  `ci/bin/image-publish-verdict`, which treats that as a failure, not as "image
  already existed". Recover with `gh run rerun <id>`: since no tag was
  written, the rerun simply builds and joins again.
- Rerun after the join (ECR copy or staging bump failed): the sha tag exists,
  so `ci/bin/image-build-decision` says `reuse` (no build) and the join
  reuses the published index. A rerun that did rebuild only pushes untagged
  digests; the join never re-tags an existing sha tag (prod pins its index
  by digest), refuses one that is not amd64+arm64, and fails rather than
  guess when GHCR is unreadable.
- GHCR `latest` and `<version>` only move forward: an older commit whose join
  finishes after a newer one's gets its sha tag but leaves those two on the
  newer commit (compared via the image's baked `RELEASE_SHA`). That join
  also reports `is_latest=false`, so `bump-staging` skips: the bump PR is one
  bot branch, and the older commit bumping last would pin staging backwards
  (out-of-order arm64 legs, or a rerun of an old run).
- `bump-staging` re-reads GHCR `latest` (`ci/bin/owns-latest`) right before
  it opens the PR and bumps only if `latest` still carries this commit's
  `RELEASE_SHA`. The join's `is_latest` is stale on "Re-run failed jobs" of
  `bump-staging` alone, and an older join that won can bump after a newer one.
- `scripts/deployable_paths.sh` finds the nearest ancestor with a sha tag,
  which now means "fully published", not "amd64 pushed".
- ECR lifecycle does not expire the untagged per-arch children while a tagged
  index references them (ECR user guide, lifecycle policies). Never move or
  delete a `sha-` tag that prod may roll back to.
- Rolling prod back to an image built before multi-arch publishing needs the
  infra `engram_cpu_architecture` set back to `X86_64` in the same change;
  the infra CI guard fails the plan otherwise.
- Adding a NIF dependency: add its module to `ci/bin/image-nif-smoke`, and
  check it publishes an `aarch64-unknown-linux-gnu` build if it is
  rustler_precompiled.
