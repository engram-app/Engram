#!/usr/bin/env bash
# Rebuild frontend/src/wasm/engram_core.wasm from native/engram_wasm. The
# module is COMMITTED: the frontend builds (Vite, the Docker image, the saas
# deploy) run with bun only, so they must not need Rust. The verify.yml
# `native-cross` job reruns this and fails if the committed bytes differ.
#
# engram_core pulls in ring and zstd, which compile C; for wasm32 that needs a
# clang with the wasm backend, so CC/AR must point at the pinned wasi-sdk
# (verify.yml installs it into ~/.cache/engram-wasi-sdk-<version>, the default
# here). Byte-reproducible across machines: checkout and cargo-home paths are
# remapped, so no local path lands in the module.
set -euo pipefail

native="$(cd "$(dirname "$0")/.." && pwd)"
repo="$(dirname "$native")"
sdk="${WASI_SDK_DIR:-$HOME/.cache/engram-wasi-sdk-34.0}"
export CC_wasm32_unknown_unknown="${CC_wasm32_unknown_unknown:-$sdk/bin/clang}"
export AR_wasm32_unknown_unknown="${AR_wasm32_unknown_unknown:-$sdk/bin/llvm-ar}"
cargo_home="${CARGO_HOME:-$HOME/.cargo}"
export CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS="--remap-path-prefix=$cargo_home=/cargo --remap-path-prefix=$native=/src"
export CFLAGS_wasm32_unknown_unknown="-ffile-prefix-map=$cargo_home=/cargo -ffile-prefix-map=$native=/src"

cd "$native"
cargo build --release --locked -p engram_wasm --target wasm32-unknown-unknown
target="${CARGO_TARGET_DIR:-$native/target}"
out="$repo/frontend/src/wasm/engram_core.wasm"
mkdir -p "$(dirname "$out")"
cp "$target/wasm32-unknown-unknown/release/engram_wasm.wasm" "$out"
echo "frontend/src/wasm/engram_core.wasm: $(wc -c <"$out") bytes"
