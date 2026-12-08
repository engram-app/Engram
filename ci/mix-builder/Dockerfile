# Mix builder for CI: the release builder image plus a C toolchain, Rust and
# hex/rebar. Every CI job that runs `mix` runs it in this image, bind-mounted
# at /app, so the _build that prebuild-mix caches is valid in every consumer.
# See docs/context/ci-mix-compile-cache-runner-path.md.
ARG BASE
FROM ${BASE}
ARG HEX_MIRROR=""
ENV HEX_MIRROR=${HEX_MIRROR}
RUN apt-get update -y && apt-get install -y --no-install-recommends build-essential git \
    && rm -rf /var/lib/apt/lists/*
# Rust for native/ (in-house NIFs): same digest-pinned image as the release
# Dockerfile's builder stage.
COPY --from=rust:1.95.0-slim-bookworm@sha256:d7482085ff5b415f84dba5647ae71606650bdef00db7aeb69f4b3d170c3e4082 /usr/local/rustup /usr/local/rustup
COPY --from=rust:1.95.0-slim-bookworm@sha256:d7482085ff5b415f84dba5647ae71606650bdef00db7aeb69f4b3d170c3e4082 /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH
RUN mix local.hex --force && mix local.rebar --force
