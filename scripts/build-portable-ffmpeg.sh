#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
work_dir="$project_dir/work/portable-ffmpeg"
prefix="$work_dir/prefix"
version=9.1
archive="ffmpeg-$version.tar.xz"
sha256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433

mkdir -p "$work_dir"
build_dir="$(mktemp -d "$work_dir/.build.XXXXXXXX")"
trap 'rm -rf -- "$build_dir"' EXIT

if [ ! -f "$work_dir/$archive" ]; then
  curl --fail --location --retry 3 --connect-timeout 10 --max-time 120 \
    --output "$build_dir/$archive" "https://ffmpeg.org/releases/$archive"
  printf '%s  %s\n' "$sha256" "$build_dir/$archive" | shasum -a 256 -c -
  mv "$build_dir/$archive" "$work_dir/$archive"
fi
printf '%s  %s\n' "$sha256" "$work_dir/$archive" | shasum -a 256 -c -

tar -xJf "$work_dir/$archive" -C "$build_dir"
cd "$build_dir/ffmpeg-$version"

# Keep the classic receiver's ALAC, PCM and AAC decoders and audio resampling.
# Disable external autodetection and leave the GPL and nonfree options off.
./configure --prefix="$prefix" \
  --arch=aarch64 --target-os=darwin --cc=/usr/bin/clang \
  --disable-autodetect --disable-static --enable-shared \
  --disable-programs --disable-everything --disable-doc --disable-iconv \
  --disable-avdevice --disable-avfilter --disable-swscale --disable-network \
  --disable-iamf --disable-pixelutils \
  --enable-avutil --enable-avcodec --enable-avformat --enable-swresample \
  --enable-decoder=alac,pcm_s16be,aac --enable-small --extra-cflags=-Os

grep -qx '#define CONFIG_GPL 0' config.h
grep -qx '#define CONFIG_NONFREE 0' config.h
grep -qx '#define CONFIG_VERSION3 0' config.h
grep -qx '#define CONFIG_ALAC_DECODER 1' config_components.h
grep -qx '#define CONFIG_PCM_S16BE_DECODER 1' config_components.h
grep -qx '#define CONFIG_AAC_DECODER 1' config_components.h
make -j"$(sysctl -n hw.logicalcpu)"
make install DESTDIR="$build_dir/install"

if [ -e "$prefix" ]; then
  mv "$prefix" "$build_dir/previous-prefix"
fi
if ! mv "$build_dir/install$prefix" "$prefix"; then
  if [ -d "$build_dir/previous-prefix" ]; then
    mv "$build_dir/previous-prefix" "$prefix"
  fi
  exit 1
fi

printf 'FFmpeg libraries: %s\nFFmpeg source: %s\n' "$prefix/lib" "$work_dir/$archive"
