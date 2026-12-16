#!/bin/bash
# The gate uses an ad hoc identity (-), which needs no certificate or keychain.
set -euo pipefail
target="$1"
shift
codesign --force --timestamp=none --options runtime "$@" "$target"
"$(dirname "$0")/check-runtime.sh" "$target"
