#!/data/data/com.termux/files/usr/bin/sh
set -eu
SCRIPT_DIR="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd -P)"
PROJECT_ROOT="$(CDPATH= cd -P -- "$SCRIPT_DIR/.." && pwd -P)"
WORK_DIR="$(pwd -P)"
TAILWIND_BIN="$PROJECT_ROOT/_build/tailwind-linux-arm64-musl-4.0.9"
ROOTFS="/data/data/com.termux/files/usr/var/lib/proot-distro/containers/alpine/rootfs"

if [ ! -x "$TAILWIND_BIN" ]; then
  echo "Missing $TAILWIND_BIN — run: MIX_ENV=test mix tailwind.install --if-missing" >&2
  exit 1
fi

exec env -i \
  LD_LIBRARY_PATH="/apex/com.android.tethering/lib64:/apex/com.android.i18n/lib64" \
  PATH="/usr/local/bin:/usr/bin:/bin" \
  TMPDIR="/tmp" \
  HOME="/root" \
  ${NODE_PATH:+NODE_PATH="$NODE_PATH"} \
  /data/data/com.termux/files/usr/bin/proot \
  -r "$ROOTFS" -0 -w "$WORK_DIR" \
  -b /dev -b /proc -b "$PROJECT_ROOT:$PROJECT_ROOT" \
  "$TAILWIND_BIN" "$@"
