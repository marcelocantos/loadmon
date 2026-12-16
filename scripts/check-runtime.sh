#!/bin/bash
set -euo pipefail
target="$1"
sig="$(codesign --display --verbose=2 "$target" 2>&1)"
if ! grep -Eq '^CodeDirectory .*flags=.*[(,]runtime[,)]' <<<"$sig"; then
    echo "$target lacks the hardened runtime" >&2
    exit 1
fi
codesign --verify --strict "$target"
