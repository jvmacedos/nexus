# Images nexus-spike:make43 and nexus-spike:make44 of the build-pool spike: the Rust 1.97 toolchain on a base image
# with a known GNU make (D-17). The base decides the make version:
#
#   docker build -f spike/docker/Dockerfile.make --build-arg BASE=ubuntu:24.04 -t nexus-spike:make43 spike/docker
#   docker build -f spike/docker/Dockerfile.make --build-arg BASE=debian:trixie -t nexus-spike:make44 spike/docker
#
# ubuntu:24.04 ships make 4.3. debian:trixie is expected to ship make 4.4 or later: the make_version column of
# protocol.csv is the evidence, and this file does not claim it.
ARG BASE=ubuntu:24.04
FROM nexus-spike:heavy AS tool

FROM ${BASE}

RUN apt-get update \
    && apt-get install -y --no-install-recommends make gcc libc6-dev python3 procps util-linux ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# The toolchain was built on bookworm (glibc 2.36). Both bases have glibc 2.36 or later.
COPY --from=tool /usr/local/cargo /usr/local/cargo
COPY --from=tool /usr/local/rustup /usr/local/rustup
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH
