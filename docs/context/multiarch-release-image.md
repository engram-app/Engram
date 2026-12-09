# Multi-arch release image (amd64 + arm64)

The release image on GHCR (`latest`, `<version>`, `<sha7>`) and in ECR
(`sha-<sha7>`) is an image index with linux/amd64 and linux/arm64. Prod
Fargate can run arm64 (Graviton, 20% cheaper); self-hosters on either
architecture pull the same tag.

## How it is built (verify.yml)

- `build-and-publish-image` (self-hosted x86, unchanged) pushes the amd64
  manifest to GHCR under the tags and bumps staging (FastRaid is x86).
- `image-arm64` (PR, branch push, merge queue; a `ci` gate) and
  `publish-image-arm64` (main push, after `ci`, in parallel with the x86
  build) share `.github/actions/arm64-image`. They run on GitHub's free
  `ubuntu-24.04-arm` runner (free only because this repo is public; a private
  repo would pay per minute), build the arm64 image and run
  `ci/bin/image-nif-smoke`, which loads every NIF (`Engram.Native`, mjml,
  y_ex, bcrypt) inside the image. The publish job also pushes the arm64
  manifest by digest. Layer cache: GitHub cache (`type=gha`), written by main
  only.
- `mirror-image-to-ecr` joins the two digests into one index, re-points the
  GHCR tags at it, copies it to ECR and checks both sides with
  `ci/bin/require-multiarch`.
- `native-arm64` runs the Rust NIF tests on arm64 (skipped on the main push,
  like `image-arm64`: the merge-queue run already proved that tree).

No QEMU: emulating arm64 on the x86 pools costs 5-10x the CPU on shared boxes.

## Gotchas

- A failed `publish-image-arm64` on main means `mirror-image-to-ecr` is skipped and
  ECR gets nothing for that commit. `deploy-prod.yml` waits on
  `ci/bin/image-publish-verdict`, which treats that as a failure, not as "image
  already existed". Recover with `gh run rerun <id>`: the build step skips
  (attempt 1 pushed amd64) but the mirror still runs, because
  `ci/bin/assemble-release-index` reads the amd64 digest back from the GHCR
  sha tag. The mirror keys on the `publish` output (decision `build` or
  `reuse`), not `deployable` or `image_exists`. A rerun that cannot read
  GHCR fails instead of rebuilding.
- GHCR `latest` and `<version>` only move forward: an older commit whose arm64
  leg finishes after a newer one's gets its sha tag but leaves those two on the
  newer commit (compared via the image's baked `RELEASE_SHA`).
  `build-and-publish-image` pushes the sha tag only, so `latest` and `<version>`
  are never single-arch.
- A full rerun of a run whose sha tag is already a complete index reuses that
  index: the rebuilt arm64 digest is dropped, so the sha tag (and the digest
  prod pinned) never moves. That holds only because a rerun never rebuilds a
  sha tag attempt 1 pushed (`ci/bin/image-build-decision`); the decision is not
  keyed on the `<version>` tag, which now exists only after the join.
- ECR lifecycle does not expire the untagged per-arch children while a tagged
  index references them (ECR user guide, lifecycle policies). Never move or
  delete a `sha-` tag that prod may roll back to.
- Rolling prod back to an image built before multi-arch publishing needs the
  infra `engram_cpu_architecture` set back to `X86_64` in the same change;
  the infra CI guard fails the plan otherwise.
- Adding a NIF dependency: add its module to `ci/bin/image-nif-smoke`, and
  check it publishes an `aarch64-unknown-linux-gnu` build if it is
  rustler_precompiled.
