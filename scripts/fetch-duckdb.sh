#!/usr/bin/env bash
# Downloads the DuckDB C library (libduckdb.so + duckdb.h) into vendor/duckdb/<version>/.
# Override the version with DUCKDB_VERSION=... (must read storage version 69+ for the deadlock catalog).
set -euo pipefail

version="${DUCKDB_VERSION:-2.0.0}"
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="$root/vendor/duckdb/v$version"

if [[ -f "$dest/libduckdb.so" && -f "$dest/duckdb.h" ]]; then
  echo "DuckDB $version already present in $dest"
  exit 0
fi

mkdir -p "$dest"
url="https://github.com/duckdb/duckdb/releases/download/v$version/duckdb-shared-libs-linux-amd64.tar.gz"
echo "Fetching $url"
curl -fsSL "$url" | tar -xz -C "$dest"
echo "Installed DuckDB $version into $dest"
