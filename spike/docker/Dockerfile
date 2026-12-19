# Image nexus-spike:heavy of the build-pool spike. It holds the Rust 1.97 toolchain that rust-toolchain.toml pins and
# the tools that the workload builds need. Dockerfile.make copies the toolchain out of it, and Plan 04 reuses it.
#
#   docker build -f spike/docker/Dockerfile -t nexus-spike:heavy spike/docker
FROM rust:1.97-bookworm

# The same toolchain name as rust-toolchain.toml, so cargo downloads nothing at run time.
RUN rustup toolchain install 1.97 --profile minimal --component rustfmt,clippy

RUN apt-get update \
    && apt-get install -y --no-install-recommends cmake clang python3 procps util-linux \
    && rm -rf /var/lib/apt/lists/*
