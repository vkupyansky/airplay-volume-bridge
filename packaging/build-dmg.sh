#!/bin/bash
set -euo pipefail

if [[ $# != 3 ]]; then
  echo "Usage: bash packaging/build-dmg.sh FFmpeg-prefix OpenSSL-prefix notices-directory" >&2
  exit 64
fi
ffmpeg_prefix="$(cd "$1" && pwd -P)"
openssl_prefix="$(cd "$2" && pwd -P)"
notices_dir="$(cd "$3" && pwd -P)"
if [[ "$(PKG_CONFIG_LIBDIR="$openssl_prefix/lib/pkgconfig" pkg-config --modversion openssl)" != 3.5.10 ]]; then
  echo "A built OpenSSL 3.5.10 prefix is required" >&2
  exit 64
fi
if [[ ! -f "$ffmpeg_prefix/lib/pkgconfig/libavcodec.pc" || -z "$(ls -A "$notices_dir")" ]]; then
  echo "A built minimal FFmpeg prefix and nonempty notices directory are required" >&2
  exit 64
fi
if [[ -n "$(find "$notices_dir" ! -type d ! -type f -print -quit)" ]]; then
  echo "Notices must contain only ordinary files and directories" >&2
  exit 64
fi
if [[ "$(uname -m)" != arm64 ]]; then
  echo "The DMG must be built on Apple Silicon" >&2
  exit 64
fi

project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$project_dir"
work="$project_dir/work/dmg"
mkdir -p "$work"
managed_python="$(uv python find --no-project --managed-python 3.14.10)"
stage="$(mktemp -d "$work/.image.XXXXXXXX")"
cleanup() {
  "$managed_python" - "$stage" "$work" <<'PY'
from pathlib import Path
from shutil import rmtree
import sys

stage = Path(sys.argv[1]).resolve()
work = Path(sys.argv[2]).resolve()
if stage.parent != work or not stage.name.startswith(".image."):
    raise ValueError("Refusing to delete an unexpected staging directory")
rmtree(stage)
PY
}
trap cleanup EXIT
uv venv --no-project --python "$managed_python" --cache-dir "$work/uv-cache" "$stage/freeze"
python_bin="$stage/freeze/bin/python"
uv pip install --python "$python_bin" --cache-dir "$work/uv-cache" \
  'pyinstaller==6.22.1' 'altgraph==0.17.5' 'macholib==1.16.4' 'packaging==26.4' \
  'pyinstaller-hooks-contrib==2026.10' 'setuptools==84.2.1'

AIRPLAY_BRIDGE_FFMPEG_PREFIX="$ffmpeg_prefix" \
  AIRPLAY_BRIDGE_OPENSSL_PREFIX="$openssl_prefix" bash scripts/build.sh
version="$("$python_bin" -c 'import pathlib, tomllib; print(tomllib.loads(pathlib.Path("pyproject.toml").read_text())["project"]["version"])')"

image="$stage/image"
app="$image/Установщик AirPlay Volume Bridge.app"
payload="$app/Contents/Resources/Payload"
licenses="$app/Contents/Resources/Licenses"
mkdir -p "$app/Contents/MacOS" "$payload/config" "$licenses"
cp packaging/Info.plist "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
xcrun swiftc -swift-version 6 -warnings-as-errors -O -target arm64-apple-macosx27.2 \
  -o "$app/Contents/MacOS/AirPlayVolumeBridgeInstaller" packaging/Installer.swift
"$python_bin" packaging/bundle_native.py --receiver work/bin/shairport-sync --helper work/bin/mac-volume \
  --ffmpeg-prefix "$ffmpeg_prefix" --openssl-prefix "$openssl_prefix" --output "$payload/bin"
cp config/receiver.conf "$payload/config/"

"$python_bin" -m PyInstaller --log-level WARN --onefile --target-arch arm64 --name controller \
  --paths scripts --workpath "$stage/pyinstaller" --specpath "$stage" --distpath "$payload" \
  packaging/portable_controller.py

cp NOTICE "$licenses/AirPlay-Volume-Bridge-NOTICE.txt"
cp -R "$notices_dir/." "$licenses/"
python_license="$("$python_bin" -c 'import pathlib, sysconfig; print(pathlib.Path(sysconfig.get_path("stdlib")) / "LICENSE.txt")')"
cp "$python_license" "$licenses/CPython-LICENSE.txt"
pyinstaller_license="$("$python_bin" -c 'import importlib.metadata as metadata; package = metadata.distribution("PyInstaller"); print(package.locate_file(next(path for path in package.files if path.name == "COPYING.txt" and "licenses" in path.parts)))')"
cp "$pyinstaller_license" "$licenses/PyInstaller-COPYING.txt"
cp -R "$licenses" "$image/"

/usr/bin/codesign --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/AirPlayVolumeBridgeInstaller" --verify-payload
filename="AirPlay-Volume-Bridge-$version-arm64.dmg"
diskutil image create from --format UDZO --volumeName 'AirPlay Volume Bridge' \
  "$image" "$stage/$filename"
mv "$stage/$filename" "$work/$filename"
printf 'DMG: %s\n' "$work/$filename"
