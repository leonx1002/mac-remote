#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_BIN="$ROOT_DIR/dist/MacRemote.app/Contents/MacOS/MacRemoteHost"

if [ ! -x "$APP_BIN" ] || [ "${1:-}" = "--rebuild" ]; then
  if [ "${1:-}" = "--rebuild" ]; then
    shift
  fi
  "$ROOT_DIR/scripts/build-app.sh"
fi

exec "$APP_BIN" "$@"
