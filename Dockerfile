# syntax=docker/dockerfile:1

# Build stage: Zig compiler plus the DuckDB C library, then a release binary.
FROM debian:bookworm-slim AS build

ARG ZIG_VERSION=0.14.1
ARG DUCKDB_VERSION=2.0.0

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
 && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" \
  | tar -xJ -C /opt \
 && ln -s "/opt/zig-x86_64-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig

RUN mkdir -p /opt/duckdb \
 && curl -fsSL "https://github.com/duckdb/duckdb/releases/download/v${DUCKDB_VERSION}/duckdb-shared-libs-linux-amd64.tar.gz" \
  | tar -xz -C /opt/duckdb

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
RUN zig build -Doptimize=ReleaseSafe -Dduckdb-dir=/opt/duckdb --prefix /out

# Runtime stage: the binary, libduckdb.so, and nothing else.
FROM debian:bookworm-slim

LABEL remote="silenloc/totenschloss" \
      ino.deploy.server="https://ino.silenlocatelli.ch" \
      ino.deploy.host="totenschloss.silenlocatelli.ch"

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates libcap2-bin \
 && rm -rf /var/lib/apt/lists/*

COPY --from=build /opt/duckdb/libduckdb.so /usr/local/lib/libduckdb.so
RUN ldconfig
COPY --from=build /out/bin/totenschloss /usr/local/bin/totenschloss

# Listen on port 80 without root. Persistent data (DuckDB extension cache, spill files) lives in /storage.
RUN setcap 'cap_net_bind_service=+ep' /usr/local/bin/totenschloss \
 && useradd --system --home-dir /storage --shell /usr/sbin/nologin totenschloss \
 && mkdir -p /storage \
 && chown totenschloss:totenschloss /storage

USER totenschloss
ENV PORT=80 \
    STORAGE_PATH=/storage
VOLUME ["/storage"]
EXPOSE 80

CMD ["totenschloss"]
