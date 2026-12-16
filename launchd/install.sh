#!/bin/sh
# Build the release API, install it to ~/.local/bin, render
# launchd/com.marcelocantos.loadmon.plist into ~/Library/LaunchAgents and
# (re)load it in the user's GUI domain (`make supervise`). launchd runs the
# program directly, so macOS privacy prompts (TCC) name it rather than a
# supervisor. If an old supervisord program of the same name exists, this
# stops it and removes its config first.
#
#   LAUNCHD_SKIP_LOAD=1  render only; do not build, install binaries, or
#                        touch launchd or supervisord
set -eu

NAME=loadmon
LABEL=com.marcelocantos.loadmon
PORT=18746
REPO="$(CDPATH='' cd "$(dirname "$0")/.." && pwd)"
: "${HOME:?HOME is not set}"
AGENTS="$HOME/Library/LaunchAgents"
DEST="$AGENTS/$LABEL.plist"
DOMAIN="gui/$(id -u)"

mkdir -p "$AGENTS" "$HOME/.local/var/log"
if [ "${LAUNCHD_SKIP_LOAD:-}" != 1 ]; then
  export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:${HOME}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

  ( cd "$REPO" && swift build -c release )

  # The agent runs the installed binary, outside SwiftPM's disposable .build.
  BIN_DIR="$HOME/.local/bin"
  BIN="$BIN_DIR/loadmon-api"
  mkdir -p "$BIN_DIR"
  new_bin="$(mktemp "$BIN_DIR/.loadmon-api.XXXXXX")"
  trap 'rm -f "$new_bin"' EXIT HUP INT TERM
  cp "$REPO/.build/release/loadmon-api" "$new_bin"
  chmod 755 "$new_bin"
  # A stable signature keeps loadmon-api's privacy grants across deploys (🎯T28).
  # Data Protection Keychain access requires a provisioned app-like bundle.
  # Stage alongside the old version so the executable link switches atomically.
  profile="${LOADMON_ROUTER_PROFILE:-}"
  if [ -z "$profile" ] && [ -L "$BIN" ]; then
    profile="$(dirname "$(readlink "$BIN")")/../embedded.provisionprofile"
  fi
  if [ -n "$profile" ]; then
    bundle="$(mktemp -d "$BIN_DIR/.loadmon-router.XXXXXX")/LoadmonAPI.app"
    mkdir -p "$bundle/Contents/MacOS"
    cp "$profile" "$bundle/Contents/embedded.provisionprofile"
    cp "$REPO/launchd/Router-Info.plist" "$bundle/Contents/Info.plist"
    mv "$new_bin" "$bundle/Contents/MacOS/loadmon-api"
    "$REPO/scripts/sign.sh" com.marcelocantos.loadmon-api "$bundle"
    ln -s "$bundle/Contents/MacOS/loadmon-api" "$new_bin"
  else
    "$REPO/scripts/sign.sh" com.marcelocantos.loadmon-api "$new_bin"
  fi
  if [ -f "$BIN" ]; then
    previous="$(mktemp "$BIN_DIR/.loadmon-previous.XXXXXX")"
    if [ -L "$BIN" ]; then
      ln -sf "$(readlink "$BIN")" "$previous"
    else
      cp -p "$BIN" "$previous"
    fi
    mv -f "$previous" "$BIN.previous"
  fi
  mv "$new_bin" "$BIN"

  # loadmonctl: the agents' client of the API (docs/design.md section 14).
  CTL="$BIN_DIR/loadmonctl"
  new_ctl="$(mktemp "$BIN_DIR/.loadmonctl.XXXXXX")"
  trap 'rm -f "$new_bin" "$new_ctl"' EXIT HUP INT TERM
  cp "$REPO/.build/release/loadmonctl" "$new_ctl"
  chmod 755 "$new_ctl"
  "$REPO/scripts/sign.sh" com.marcelocantos.loadmonctl "$new_ctl"
  mv "$new_ctl" "$CTL"
fi

tmp="$(mktemp "$AGENTS/.$LABEL.XXXXXX")"
trap 'rm -f "$tmp"' EXIT HUP INT TERM
sed -e "s|@REPO@|$REPO|g" -e "s|@HOME@|$HOME|g" -e "s|@USER@|$(id -un)|g" \
  "$REPO/launchd/$LABEL.plist" > "$tmp"
plutil -lint "$tmp" >/dev/null
chmod 644 "$tmp"
mv "$tmp" "$DEST"
echo "rendered $DEST"

if [ "${LAUNCHD_SKIP_LOAD:-}" = 1 ]; then
  exit 0
fi

if command -v lsof >/dev/null 2>&1; then
  # More than one PID can hold the port: a child the daemon is starting (a `t3` or `sen`
  # call) shares the listening socket until its exec completes. A holder that has already
  # gone, or whose parent is loadmon-api, is that child.
  for holder in $(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null || true); do
    cmd="$(ps -p "$holder" -o command= 2>/dev/null || true)"
    parent="$(ps -p "$holder" -o ppid= 2>/dev/null | tr -d ' ' || true)"
    parent_cmd=""
    if [ -n "$parent" ]; then
      parent_cmd="$(ps -p "$parent" -o command= 2>/dev/null || true)"
    fi
    case "$cmd|$parent_cmd" in
      *loadmon-api*|"|") ;;
      *)
        echo "loadmon: port $PORT is held by PID $holder ($cmd)" >&2
        exit 1
        ;;
    esac
  done
fi

old=/opt/homebrew/etc/supervisor.d/$NAME.ini
if [ -f "$old" ]; then
  if command -v supervisorctl >/dev/null 2>&1; then
    supervisorctl stop "$NAME" || true
  fi
  rm -f "$old"
  if command -v supervisorctl >/dev/null 2>&1; then
    supervisorctl update >/dev/null || true
  fi
  echo "removed supervisord program $NAME"
fi

# bootstrap fails (error 5) until the old instance has exited and launchd has dropped the
# label, so wait for exactly that rather than guessing a delay. loadmon flushes its batched
# rows on SIGTERM, which took over 10 s at a load average near 100 (2026-11-17); launchd
# sends SIGKILL after its exit timeout, so the wait is bounded.
old_pid="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null | awk '$1 == "pid" { print $3 }')"
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
n=0
while { [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; } || launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; do
  n=$((n + 1))
  if [ "$n" -ge 120 ]; then
    echo "loadmon: the old instance (pid ${old_pid:-unknown}) did not go within 60 s" >&2
    exit 1
  fi
  sleep 0.5
done
launchctl bootstrap "$DOMAIN" "$DEST"
launchctl print "$DOMAIN/$LABEL" | grep -E '^	(state|pid) = '
