# syntax=docker/dockerfile:1

# The broker (Server/src, Rust). Web pages and SQL are compiled into the binary, so the runtime
# image holds the binary and the licences of what is in it.
# Base images are pinned by digest; to update: `docker buildx imagetools inspect <image>`, then replace it.
FROM rust:1.101-bookworm@sha256:2c873f08f668851095c2df73442a1a3097ba696d5a3ad46b05b52b69cf6b2e19 AS build

WORKDIR /src/Server

# Dependencies first, in their own layer: a source change rebuilds only the crate.
COPY Server/Cargo.toml Server/Cargo.lock ./
RUN mkdir src \
    && echo 'fn main() {}' > src/main.rs \
    && touch src/lib.rs \
    && cargo build --release --locked \
    && rm -rf src

COPY Server/src ./src
COPY Server/sql ./sql
COPY Server/web ./web
RUN touch src/main.rs src/lib.rs \
    && cargo build --release --locked \
    && strip target/release/tao-silence-server

COPY Server/licences.sh ./
RUN sh licences.sh > /THIRD-PARTY-LICENCES.txt

FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 1000 --create-home --shell /usr/sbin/nologin tao \
    && mkdir -p /data \
    && chown 1000:1000 /data

COPY --from=build /src/Server/target/release/tao-silence-server /usr/local/bin/tao-silence-server
COPY --from=build /THIRD-PARTY-LICENCES.txt /usr/share/doc/tao-silence-server/THIRD-PARTY-LICENCES.txt

USER 1000:1000

ENV TAO_BIND=0.0.0.0:1033
ENV TAO_DB=/data/tao-silence.sqlite3

EXPOSE 1033

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD ["tao-silence-server", "healthcheck"]

ENTRYPOINT ["tao-silence-server"]
