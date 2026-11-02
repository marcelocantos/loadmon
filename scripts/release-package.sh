#!/bin/sh
# Build the macOS arm64 release tree and write dist/loadmon-<version>-darwin-arm64.tar.gz.
# Loadmon is a menu-bar app. There is no Linux build.
set -eu

if [ "${1:-}" = "" ]; then
  echo "usage: scripts/release-package.sh <version-without-v>" >&2
  exit 1
fi
version="$1"
case "$version" in
  v*)
    echo "pass the version without a leading v" >&2
    exit 1
    ;;
esac

root="$(CDPATH='' cd "$(dirname "$0")/.." && pwd)"
cd "$root"
make app

bin="$(swift build -c release --show-bin-path)"
name="loadmon-${version}-darwin-arm64"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT HUP INT TERM
mkdir -p "$stage/$name"
cp "$bin/loadmon-api" "$bin/loadmond" "$stage/$name/"
cp -R .build/Loadmon.app "$stage/$name/Loadmon.app"
mkdir -p dist
tar -C "$stage" -czf "dist/${name}.tar.gz" "$name"
echo "dist/${name}.tar.gz"
