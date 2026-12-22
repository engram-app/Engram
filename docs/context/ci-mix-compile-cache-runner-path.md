# Context Doc: `prebuild-mix` full recompile despite a `_build` cache hit

_Last verified: 2026-10-18_

## The trap
The `prebuild-mix` job in `.github/workflows/verify.yml` restores `deps/`,
`_build/dev` and `_build/test` (via `runs-on/cache` to LAN MinIO). Before this
fix, every run still recompiled essentially all of `lib/` + `test/support`, even
on an exact cache hit.

## Root cause
The Mix compile manifest stores the **absolute project root**. Decoded
`_build/dev/lib/engram/.mix/compile.elixir`: element 6 of the tuple is the
literal path. CI runners check out at different absolute `_work` paths, and a
job rarely lands on the runner that saved the cache. Mix sees a different
project root, invalidates the whole manifest, and recompiles everything.

## The fix
Run every `mix` command inside a container bind-mounted at a fixed `/app`
(`docker run -v "$PWD:/app" -w /app`). A bind mount is a real mountpoint, so
`getcwd()` returns `/app` on every runner. A symlink does not work: `getcwd()`
resolves through it to the unstable real path.

Details that matter:
- **Builder image.** `MIX_BUILDER_IMAGE` is the same `hexpm/elixir` tag the
  release Dockerfile pins. The bare image has no C toolchain (`bcrypt_elixir`
  fails with `"make" not found`), so the job builds a derived
  `engram-mix-builder:ci-<hash>` with `build-essential`, `git`, hex and rebar
  baked in. The tag hashes the base image and Dockerfile
  (`ci/mix-builder/setup.sh`, exported as `MIX_BUILDER_TAG`): runners on one VM
  share its dockerd, and a single `:ci` tag let a branch on another Elixir
  retag it mid-job (2026-12-04: lint compiled with Elixir 1.20 on a 1.17 PR).
- **Use the bare Docker Hub tag, not `:5001`.** The `:5001` registry only holds
  the `engram-ci` images CI pushes itself. Docker Hub pulls already go through
  the `:5000` pull-through cache.
- **Resolve the OTP/Elixir tag inside the container.** The cache key must match
  what compiles. The host toolchain is a different OTP patch.

Scope: `prebuild-mix`, `unit-tests`, `lint` and `e2e-browser` run mix in the builder image.
The consumers get it from `ci/mix-builder/setup.sh`, which builds the image
from `ci/mix-builder/Dockerfile` and puts `ci/bin/mix` first on PATH. That
wrapper runs `docker run --network host -v $REPO:/app` with the caller's env,
so every later `mix ...` in the job (and scripts that call mix) hit the
prebuilt `_build`. Before this, both consumers ran bare-metal and logged
`Compiling 455-480 files (.ex)` plus `Compiling crate engram_native` on every
run (about 60-75s each), despite an exact cache hit.

GitHub-hosted runners have no layer cache, so `.github/actions/hosted-mix`
sets `MIX_BUILDER_REPO` and `setup.sh` pulls
`ghcr.io/<owner>/engram:mix-builder-<cpu>-<hash>` (public package, no login).
The image is made only when that pull fails (missing tag, private package, GHCR
outage, or a PR that edits the Dockerfile), with 3 tries. Only
`publish-mix-builder` (main push and nightly) pushes it, and only for a missing
tag, so the apt packages in a tag stay as first published. Our own runners do
not set `MIX_BUILDER_REPO`.

`e2e-browser` uses the same wrapper with one twist. Under rootless docker a
host-network container reaches published ports on localhost but cannot
accept inbound connections from the host (verified on the runner VM
2026-10-18). So the job puts postgres on a private network (alias `pg`) and
exports `MIXW_NETWORK` + `MIXW_DATABASE_URL`; the wrapper then joins that
network, publishes `$PORT` on 127.0.0.1 for Playwright and Vite, and points
`DATABASE_URL` at `pg:5432`.

### Source mtimes decide whether a same-size edit is seen
On Elixir 1.17 Mix recompiles a source when its size changed, or when its
mtime is newer than the mtime in the manifest AND its digest changed. A
same-size edit with an older mtime is skipped silently (reproduced on 1.17.3:
`:forget_copied` -> `:forget_points` at an older mtime kept the old .beam).
`prebuild-mix` used to set every source to its last-commit time, so a _build
restored from a newer commit hid such edits (#2827). `ci/bin/source-mtimes` now
sets `lib/` and `test/support/` to "now" (the digest decides; recompiles 0
unchanged files, re-measured 2026-10-03) and keeps `mix.exs`, `mix.lock` and
`config/` at last-commit time, which is why the job checks out with
`fetch-depth: 0`.

### The NIF library must match the _build it was compiled with
`Engram.Native` records the digest of `priv/native/engram_native.so`. A missing
or different file recompiles it, the crate and the ~40 modules behind it. Two
caches got this wrong (found 2026-12-21, 48 runs of `prebuild-mix`):
- `prebuild-mix` saved `:dev`'s library in the `:test` cache too. 29 of 48 runs
  rebuilt the crate: 2-6 min against 17-24 s. `ci/bin/test-nif` now keeps
  `:test`'s own library in `_build/test/.nif`; a job that restores that cache
  runs `test-nif restore priv`.
- The old arm64 ExUnit cache left `priv/native` out, so a hit still rebuilt the
  crate (75 s). `.github/actions/hosted-mix` includes it.

Checked locally: with the right library, a fresh checkout over a restored
`_build` compiles 0 files.

## Gotchas
- `Cache hit` / `Cache restored successfully` only proves the bytes
  round-tripped. Mix's manifest-validity check is separate and silent.
- Decode the manifest before trusting a summary of Mix internals:
  `elixir -e 'IO.inspect(:erlang.binary_to_term(File.read!("_build/dev/lib/<app>/.mix/compile.elixir")), limit: :infinity)'`
- The manifest also invalidates on an Elixir/OTP version change. Check that
  first after a toolchain bump.
- Do not touch `_build` mtimes forward to "now" to dodge staleness. Mix would
  then treat changed files as up to date.
- Keying the cache by `runner.name` defeats same-run sharing: consumers land on
  different runners than the producer.

## References
- `.github/workflows/verify.yml`, `prebuild-mix` job
- [docker-build-cache-pitfalls.md](docker-build-cache-pitfalls.md): a different
  cache pitfall in the Docker image build (`WORKDIR /app` is host-invariant there)
- `../engram-workspace/docs/context/runner-vm-setup.md`: runner pool topology
