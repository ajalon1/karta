# syntax=docker/dockerfile:1

# ---------------------------------------------------------------------------
# Build stage: compile the karta-mcp binary. The Rust toolchain lives only in
# this stage, so nothing Rust-related ends up in the final image or on the host.
# ---------------------------------------------------------------------------
FROM rust:1-bookworm AS build
WORKDIR /src

# System deps:
#   - pkg-config + libssl-dev: reqwest's default (native-tls/OpenSSL) backend.
# gcc/binutils for the vendored sqlite-vec C compilation ship in the rust image.
RUN apt-get update \
    && apt-get install -y --no-install-recommends pkg-config libssl-dev \
    && rm -rf /var/lib/apt/lists/*

# Copy the whole workspace. The root Cargo.toml patches `sqlite-vec` to the
# vendored copy under vendor/, so the full tree must be present to build.
COPY . .

RUN cargo build --release -p karta-mcp \
    && strip target/release/karta-mcp

# ---------------------------------------------------------------------------
# Runtime stage: slim Debian image with only the compiled binary + shared libs.
# SQLite is statically bundled via rusqlite; only OpenSSL + CA certs are needed
# at runtime (for reqwest TLS to the LLM/embedding endpoints in live mode).
# ---------------------------------------------------------------------------
FROM debian:bookworm-slim AS runtime
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libssl3 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build /src/target/release/karta-mcp /usr/local/bin/karta-mcp

# Persist the store under /data (mount a volume here). Bind the capture
# endpoint to 0.0.0.0 so published ports are reachable from the host.
ENV KARTA_STORE_DIR=/data \
    KARTA_CAPTURE_HOST=0.0.0.0 \
    KARTA_CAPTURE_PORT=3137
RUN mkdir -p /data
VOLUME ["/data"]
EXPOSE 3137

ENTRYPOINT ["karta-mcp"]
# Default to mock mode (no LLM/keys). Override to `serve` for live mode.
CMD ["serve", "--mock"]
