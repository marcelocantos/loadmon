#!/bin/sh
# Sign one loadmon program with Canticode's Developer ID under a fixed identifier.
#
#   scripts/sign.sh <identifier> <path>
#
# An ad hoc signature is a hash of the build, so macOS took every rebuild for a new program
# and asked again for each privacy grant. While a removable-volume prompt waited, access to
# /Volumes/Storage stalled (🎯T28). A Developer ID signature gives a designated requirement on
# identifier and team, which a rebuild keeps, so the grants survive a deploy.
#
# If the identity is missing or signing fails, this exits 1 and says why: a deploy or a build of
# the app must not go out ad hoc without anyone noticing, since every ad hoc rebuild makes macOS
# ask for each privacy grant again (🎯T27, 🎯T28). A caller that wants an ad hoc build anyway (a
# machine without the identity) sets LOADMON_ALLOW_ADHOC=1; this then warns and exits 0.
set -eu

SIGN_IDENTITY="Developer ID Application: Canticode Pty Ltd (N29CRQ669R)"
SIGN_TEAM="N29CRQ669R"

if [ "$#" -ne 2 ]; then
  echo "usage: scripts/sign.sh <identifier> <path>" >&2
  exit 2
fi
identifier="$1"
target="$2"
runtime="$(dirname "$0")/check-runtime.sh"

sig="$(codesign --display --verbose=2 "$target" 2>&1 || true)"
if codesign --verify --strict "$target" >/dev/null 2>&1 &&
  printf '%s\n' "$sig" | grep -qx "Identifier=$identifier" &&
  printf '%s\n' "$sig" | grep -qx "TeamIdentifier=$SIGN_TEAM" &&
  "$runtime" "$target" >/dev/null 2>&1; then
  exit 0
fi
fail() {
  echo "scripts/sign.sh: cannot sign $target as $identifier: $1" >&2
  if [ "${LOADMON_ALLOW_ADHOC:-}" = 1 ] && [ "$identifier" != com.marcelocantos.loadmon-api ]; then
    echo "scripts/sign.sh: LOADMON_ALLOW_ADHOC=1: continuing ad hoc; macOS will ask for the" \
      "privacy grants again after this build" >&2
    exit 0
  fi
  exit 1
}

if ! security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$SIGN_IDENTITY\""; then
  fail "the identity \"$SIGN_IDENTITY\" is not in the keychain"
fi
set -- --sign "$SIGN_IDENTITY" --identifier "$identifier"
if [ "$identifier" = com.marcelocantos.loadmon-api ] && [ -d "$target" ]; then
  set -- "$@" --entitlements "$(dirname "$0")/../launchd/Router.entitlements"
fi
if out="$("$(dirname "$0")/sign-runtime.sh" "$target" "$@" 2>&1)"; then
  echo "signed $target as $identifier (team $SIGN_TEAM)"
else
  fail "$out"
fi
