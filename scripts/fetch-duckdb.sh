#!/usr/bin/env bash
# Vendors the C and C++ libraries the server links into its own binary:
#   - DuckDB's static archives (engine, built-in extensions, httplib, extension loader)
#   - the libstdc++ static archive DuckDB's C++ needs
#
# They land in vendor/duckdb/<version>/. Nothing is expected from the host: no
# libduckdb.so, no libstdc++-dev, no g++. The script is idempotent and exits early
# when every file is already present.
set -euo pipefail

version="${DUCKDB_VERSION:-2.0.0}"
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="$root/vendor/duckdb/v$version"

case "$(uname -m)" in
  x86_64)  arch=amd64 ;;
  aarch64) arch=arm64 ;;
  *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

# Checksums pin the exact bytes so a build cannot silently pick up a different
# library. DuckDB publishes no checksum file, so these are recorded here.
case "$version" in
  2.0.0)
    duckdb_url="https://github.com/duckdb/duckdb/releases/download/v$version/duckdb-static-libs-linux-$arch.tar.gz"
    case "$arch" in
      amd64) duckdb_sha=112d62c980f5447cd303a70b3dacbc09acd41ccb4ef6d154e8629f543a0f8568 ;;
      arm64) duckdb_sha=8171b4842e68a85b2e82b342d3bf7b542a88fd6666e0c18438d7b459012494ee ;;
    esac
    libstdcxx_url="https://deb.debian.org/debian/pool/main/g/gcc-12/libstdc++-12-dev_12.2.0-14+deb12u1_$arch.deb"
    case "$arch" in
      amd64) libstdcxx_sha=d28def6c23630432b57cb38a4c2fd67a79d4e0484027386ca6e8d6005c3d7a73 ;;
      arm64) libstdcxx_sha=b74b18927037498c10c8c5dd7a0abe132b4d90188ca5d6e899a4f777c6d52a74 ;;
    esac
    ;;
  *)
    echo "no pinned checksums for DuckDB $version; add them to scripts/fetch-duckdb.sh" >&2
    exit 1
    ;;
esac

required=(
  libduckdb_static.a
  libduckdb_httplib.a
  libduckdb_loadable_extensions.a
  libcore_functions_extension.a
  libjson_extension.a
  libparquet_extension.a
  libicu_extension.a
  libstdc++.a
  duckdb.h
  duckdb_static_extension.h
)

missing=0
for file in "${required[@]}"; do
  [[ -f "$dest/$file" ]] || missing=1
done
if [[ "$missing" -eq 0 ]]; then
  echo "DuckDB $version is already vendored in $dest"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

download() { # url, sha256, output
  local url="$1" sha="$2" out="$3" got
  echo "Fetching $url"
  curl -fsSL --retry 3 -o "$out" "$url"
  got="$(sha256sum "$out" | cut -d' ' -f1)"
  if [[ "$got" != "$sha" ]]; then
    echo "checksum mismatch for $url: expected $sha, got $got" >&2
    exit 1
  fi
}

extract_deb() { # deb, output directory
  local deb="$1" out="$2"
  mkdir -p "$out"
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -x "$deb" "$out"
  else
    local unpack="$work/deb"
    mkdir -p "$unpack"
    (cd "$unpack" && ar x "$deb")
    tar -xf "$unpack"/data.tar.* -C "$out"
  fi
}

mkdir -p "$dest"

download "$duckdb_url" "$duckdb_sha" "$work/duckdb.tar.gz"
tar -xzf "$work/duckdb.tar.gz" -C "$dest"

download "$libstdcxx_url" "$libstdcxx_sha" "$work/libstdc++.deb"
extract_deb "$work/libstdc++.deb" "$work/libstdcxx"
libstdcxx_archive="$(find "$work/libstdcxx" -name libstdc++.a -print -quit)"
if [[ -z "$libstdcxx_archive" ]]; then
  echo "libstdc++.a is missing from $libstdcxx_url" >&2
  exit 1
fi
cp "$libstdcxx_archive" "$dest/libstdc++.a"

for file in "${required[@]}"; do
  [[ -f "$dest/$file" ]] || { echo "missing $dest/$file after extraction" >&2; exit 1; }
done

echo "Vendored DuckDB $version and libstdc++ into $dest"
