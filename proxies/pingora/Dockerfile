# Minimal reverse proxy built on Pingora (src/main.rs): HTTP/1.1, or h2 on TLS.
# Build deps cover both TLS backends; main.rs builds `TlsSettings`, so a missing
# backend fails here at build time rather than at the first TLS ramp.
FROM rust:1.100-bookworm AS build
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       cmake clang libclang-dev libssl-dev pkg-config perl \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Cargo.toml ./
COPY src ./src
# compose passes PINGORA_TARGET_CPU: native locally (how it ships), x86-64-v3
# in the cloud (compose.cloud.yaml: built on the CI runner, whose CPU is not
# the fleet's); this default is for bare `docker build`. Not CPU-matched with
# stock haproxy: recorded in build-info -> profile.json. Part of the CI image
# cache key (nightly.yml).
ARG PINGORA_TARGET_CPU=x86-64
# Recorded so the build target is checkable from run artifacts.
RUN RUSTFLAGS="-C target-cpu=${PINGORA_TARGET_CPU}" cargo build --release \
    && strip target/release/pingora-http \
    && echo "release target-cpu=${PINGORA_TARGET_CPU}" > /pingora-build

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends libssl3 ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/target/release/pingora-http /usr/local/bin/pingora-http
COPY --from=build /pingora-build /etc/pingora/build-info
# LISTEN / UPSTREAM come from compose env; worker threads are hardcoded to 1.
ENTRYPOINT ["/usr/local/bin/pingora-http"]
