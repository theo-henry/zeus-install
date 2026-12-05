#!/bin/bash
# Unit test of the update checks while the app runs (app/Sources/Zeus/UpdateCheck.swift): the results, the record of the
# last check and its words (never "up to date" after a failed check), when a background check is due, and the update
# log of every build (UpdateLog in app/Sources/Zeus/Trace.swift) with its size limit. The update test
# (app/test/update/run.sh) tests the update button and the background checks with real app copies.
set -euo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-update-check.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
swiftc "$APP_DIR/Sources/Zeus/UpdateCheck.swift" "$APP_DIR/Sources/Zeus/Trace.swift" \
  "$TEST_DIR/main.swift" -o "$WORK/test-update-check"
"$WORK/test-update-check"
