# syntax=docker/dockerfile:1

# Devcontainer image for karta. Matches the bookworm lineage used by the
# root Dockerfile's build stage, but adds the dev tooling the packaging
# image omits (sqlite3 CLI, cargo-nextest).
FROM mcr.microsoft.com/devcontainers/rust:1-bookworm

# System deps:
#   - pkg-config + libssl-dev: reqwest's native-tls/OpenSSL backend.
#   - sqlite3: inspect karta.db stores by hand during development.
# gcc/binutils for the vendored sqlite-vec C compilation ship in the rust
# image. No protoc: lance-encoding left the tree in the sqlite-vec
# migration, so nothing in the workspace invokes protoc.
RUN apt-get update \
    && apt-get install -y --no-install-recommends pkg-config libssl-dev sqlite3 \
    && rm -rf /var/lib/apt/lists/*

# cargo-nextest so the local loop matches CI's `cargo nextest run`.
# Prebuilt binary from the official installer; pinned to the latest release.
RUN curl -LsSf https://get.nexte.st/latest/linux \
        | tar xz -C /usr/local/cargo/bin
