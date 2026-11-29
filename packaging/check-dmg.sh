#!/bin/bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "Usage: bash packaging/check-dmg.sh disk-image.dmg" >&2
  exit 64
fi
disk_image="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$project_dir"
mount_dir="$(mktemp -d)"
mounted=false
cleanup() {
  if $mounted; then
    diskutil eject "$mount_dir" >/dev/null
  fi
  rmdir "$mount_dir"
}
trap cleanup EXIT

hdiutil verify "$disk_image"
diskutil image attach --mountOptions nobrowse --readOnly --mountPoint "$mount_dir" "$disk_image"
mounted=true
app="$mount_dir/Установщик AirPlay Volume Bridge.app"
python_bin="$(uv python find --no-project --managed-python 3.14.10)"
/usr/bin/codesign --verify --deep --strict "$app"
env -i PATH=/usr/bin:/bin HOME="$HOME" "$app/Contents/MacOS/AirPlayVolumeBridgeInstaller" --verify-payload
env -i PATH=/usr/bin:/bin HOME="$HOME" PYTHONPATH="$project_dir/scripts:$project_dir/tests" \
  "$python_bin" -W error packaging/check_installer.py "$app/Contents/Resources/Payload"
