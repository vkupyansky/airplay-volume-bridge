#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
work_dir="$project_dir/work/portable-openssl"
prefix="$work_dir/prefix"
version=3.5.10
archive="openssl-$version.tar.gz"
sha256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03

mkdir -p "$work_dir"
build_dir="$(mktemp -d "$work_dir/.build.XXXXXXXX")"
trap 'rm -rf -- "$build_dir"' EXIT

if [[ ! -f "$work_dir/$archive" ]]; then
  curl --fail --location --retry 3 --connect-timeout 10 --max-time 120 \
    --output "$build_dir/$archive" "https://www.openssl.org/source/$archive"
  printf '%s  %s\n' "$sha256" "$build_dir/$archive" | shasum -a 256 -c -
  mv "$build_dir/$archive" "$work_dir/$archive"
fi
printf '%s  %s\n' "$sha256" "$work_dir/$archive" | shasum -a 256 -c -

tar -xzf "$work_dir/$archive" -C "$build_dir"
cd "$build_dir/openssl-$version"
./Configure darwin64-arm64-cc shared no-tests --prefix="$prefix" \
  --openssldir=/etc/ssl --libdir=lib
make -j"$(sysctl -n hw.logicalcpu)"
make install_sw DESTDIR="$build_dir/install"
if [[ -e "$prefix" ]]; then
  mv "$prefix" "$build_dir/previous-prefix"
fi
if ! mv "$build_dir/install$prefix" "$prefix"; then
  if [[ -d "$build_dir/previous-prefix" ]]; then
    mv "$build_dir/previous-prefix" "$prefix"
  fi
  exit 1
fi

printf 'OpenSSL libraries: %s\nOpenSSL source: %s\n' "$prefix/lib" "$work_dir/$archive"
