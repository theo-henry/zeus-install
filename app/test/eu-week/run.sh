#!/bin/bash
# Unit test of the EU cost and the EU week (app/Sources/Zeus/EUCost.swift), without app copies: the cost message with
# and without its week, the bar levels, the pop-up lines, the week end, and the last good euro rate (main.swift).
# app/test/sim/simple.sh tests the bar and the pop-up in the real app.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-eu-week.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if ! swiftc "$APP_DIR/Sources/Zeus/EUCost.swift" "$TEST_DIR/stubs.swift" "$TEST_DIR/main.swift" -o "$WORK/eu-week" 2>"$WORK/build.log"; then
  cat "$WORK/build.log"
  exit 1
fi
# The week runs in the local time of the Mac: the test fixes it, with a summer time change in the week of 2026-10-26.
TZ=Europe/Amsterdam ZEUS_TEST_APP_SUPPORT="$WORK" "$WORK/eu-week"
