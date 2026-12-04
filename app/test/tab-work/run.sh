#!/bin/bash
# Unit test of the tasks of a tab (app/Sources/Zeus/TabWork.swift), without app copies: which launcher states are a
# Claude task or a terminal task, and the words of the close and quit questions (main.swift).
# app/test/sim/run.sh tests the same questions in the real app.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-tab-work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if ! swiftc "$APP_DIR/Sources/Zeus/TabWork.swift" "$TEST_DIR/main.swift" -o "$WORK/work" 2>"$WORK/build.log"; then
  cat "$WORK/build.log"
  exit 1
fi
"$WORK/work"
