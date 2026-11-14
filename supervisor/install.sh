#!/bin/sh
# Build the release API, render the Supervisor program, and start it.
set -eu

REPO="$(CDPATH='' cd "$(dirname "$0")/.." && pwd)"
CONF_DIR="${SUPERVISOR_CONF_DIR:-/opt/homebrew/etc/supervisor.d}"
DEST="$CONF_DIR/loadmon.ini"
PORT=18746

if [ -z "${HOME:-}" ]; then
  HOME="$(eval echo ~"$(id -un)")"
  export HOME
fi
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:${HOME}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

if [ "${SUPERVISOR_SKIP_CTL:-}" != 1 ]; then
  if ! command -v supervisorctl >/dev/null 2>&1; then
    echo "supervisorctl is required to activate $DEST" >&2
    exit 1
  fi
  supervisorctl pid >/dev/null
fi

( cd "$REPO" && swift build -c release )

BIN_DIR="$HOME/.local/bin"
BIN="$BIN_DIR/loadmon-api"
mkdir -p "$BIN_DIR" "$CONF_DIR" "$HOME/.local/var/log"
new_bin="$(mktemp "$BIN_DIR/.loadmon-api.XXXXXX")"
trap 'rm -f "$new_bin"' EXIT HUP INT TERM
cp "$REPO/.build/release/loadmon-api" "$new_bin"
chmod 755 "$new_bin"
if [ -f "$BIN" ]; then
  cp -p "$BIN" "$BIN.previous"
fi
mv "$new_bin" "$BIN"

# loadmonctl: the agents' client of the API (docs/design.md section 14).
CTL="$BIN_DIR/loadmonctl"
new_ctl="$(mktemp "$BIN_DIR/.loadmonctl.XXXXXX")"
trap 'rm -f "$new_bin" "$new_ctl"' EXIT HUP INT TERM
cp "$REPO/.build/release/loadmonctl" "$new_ctl"
chmod 755 "$new_ctl"
mv "$new_ctl" "$CTL"

tmp="$(mktemp "$CONF_DIR/.loadmon.XXXXXX")"
trap 'rm -f "$tmp"' EXIT HUP INT TERM
sed "s|@REPO@|$REPO|g" "$REPO/supervisor/loadmon.ini" > "$tmp"
chmod 644 "$tmp"
mv "$tmp" "$DEST"
echo "rendered $DEST"

if [ "${SUPERVISOR_SKIP_CTL:-}" = 1 ]; then
  exit 0
fi

if command -v lsof >/dev/null 2>&1; then
  holder="$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null || true)"
  if [ -n "$holder" ]; then
    cmd="$(ps -p "$holder" -o command= 2>/dev/null || true)"
    case "$cmd" in
      *loadmon-api*) ;;
      *)
        echo "loadmon: port $PORT is held by PID $holder ($cmd)" >&2
        exit 1
        ;;
    esac
  fi
fi

supervisorctl reread
supervisorctl update loadmon
supervisorctl restart loadmon
supervisorctl status loadmon
