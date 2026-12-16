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
cp "$bin/loadmon-api" "$bin/loadmonctl" "$bin/loadmond" "$stage/$name/"
scripts/sign.sh com.marcelocantos.loadmon-api "$stage/$name/loadmon-api"
scripts/sign.sh com.marcelocantos.loadmonctl "$stage/$name/loadmonctl"
scripts/sign.sh com.marcelocantos.loadmond "$stage/$name/loadmond"
cp -R .build/Loadmon.app "$stage/$name/Loadmon.app"
# A deploy may fall back to ad hoc; a release may not (🎯T28).
for f in loadmon-api loadmonctl loadmond Loadmon.app; do
  scripts/check-runtime.sh "$stage/$name/$f"
  if ! codesign --display --verbose=2 "$stage/$name/$f" 2>&1 | grep -qx "TeamIdentifier=N29CRQ669R"; then
    echo "$f is not signed with Canticode's Developer ID; not packaging it" >&2
    exit 1
  fi
done
mkdir -p dist
tar -C "$stage" -czf "dist/${name}.tar.gz" "$name"
echo "dist/${name}.tar.gz"
