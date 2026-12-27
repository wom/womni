#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_XDG="$(mktemp -d)"
trap 'rm -rf "$TMP_XDG"' EXIT

export XDG_STATE_HOME="$TMP_XDG/state"
export XDG_DATA_HOME="$TMP_XDG/data"
export XDG_CONFIG_HOME="$TMP_XDG/config"
export XDG_CACHE_HOME="$TMP_XDG/cache"
mkdir -p "$XDG_STATE_HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME"

FAIL=0
shopt -s nullglob
for test_file in "$ROOT"/tests/test_*.lua; do
  echo "==> Running $(basename "$test_file")"
  if ! nvim --headless -u NONE \
    --cmd "set rtp^=$ROOT" \
    -l "$test_file"; then
    FAIL=1
  fi
done

if [ "$FAIL" -ne 0 ]; then
  echo "TEST SUITE FAILED"
  exit 1
fi
echo "ALL TEST SUITES PASSED"
