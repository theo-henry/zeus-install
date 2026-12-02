#!/bin/bash
# Unit test of the tab notifications (app/Sources/Zeus/TabNotice.swift and TabMarkView.swift), without app copies and
# without WebKit: the activity messages, the marks and their changes, "Only when I'm not looking" and "Always", the
# settings (defaults, saved values, the fields of notify-settings-set), and the layers of the pink dot and ring (main.swift).
# app/test/sim/run.sh tests the marks, the alerts, the banner click, and the page bridge in the real app.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-tab-notify.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if ! swiftc "$APP_DIR/Sources/Zeus/TabNotice.swift" "$APP_DIR/Sources/Zeus/TabMarkView.swift" "$TEST_DIR/main.swift" -D DEBUG \
  -o "$WORK/tab-notify" 2>"$WORK/build.log"; then
  cat "$WORK/build.log"
  exit 1
fi
"$WORK/tab-notify"
