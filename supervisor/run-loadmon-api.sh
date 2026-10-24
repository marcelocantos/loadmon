#!/bin/sh
# Run this checkout's release API on the shared loopback port.
set -eu

if [ -z "${HOME:-}" ]; then
  HOME="$(eval echo ~"$(id -un)")"
  export HOME
fi
export USER="${USER:-$(id -un)}"
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:${HOME}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

REPO="$(CDPATH='' cd "$(dirname "$0")/.." && pwd)"
BIN="$REPO/.build/release/loadmon-api"
if [ ! -x "$BIN" ]; then
  echo "loadmon-api: $BIN is not executable; run make build" >&2
  exit 1
fi

echo "loadmon-api: running $BIN" >&2
exec "$BIN" --addr 127.0.0.1:18746
