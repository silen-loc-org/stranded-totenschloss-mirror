# syntax=docker/dockerfile:1

# Build stage: Zig compiler, then the vendored DuckDB static archives. Everything
# C and C++ is linked into the binary, so the runtime image needs neither
# libduckdb.so nor a C++ toolchain.
FROM debian:bookworm-slim AS build

ARG ZIG_VERSION=0.14.1
ARG DUCKDB_VERSION=2.0.0

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
 && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" \
  | tar -xJ -C /opt \
 && ln -s "/opt/zig-x86_64-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY scripts ./scripts
COPY src ./src
RUN DUCKDB_VERSION="${DUCKDB_VERSION}" ./scripts/fetch-duckdb.sh \
 && zig build -Doptimize=ReleaseSafe --prefix /out

# Runtime stage: the single binary and a CA bundle, nothing else.
FROM debian:bookworm-slim

LABEL remote="silenloc/totenschloss" \
      ino.deploy.server="https://ino.silenlocatelli.ch" \
      ino.deploy.host="totenschloss.silenlocatelli.ch"

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates libcap2-bin \
 && rm -rf /var/lib/apt/lists/*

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
