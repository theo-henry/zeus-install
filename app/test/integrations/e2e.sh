#!/bin/bash
# End-to-end test of the integrations broker in the debug app (app/test/integrations/run.sh e2e): builds the development
# app, then runs e2e.py with a temporary home folder, a test keychain, the Atlassian stand-in, and the stub launcher.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
# A short folder: the broker socket path must stay under the 104-byte limit of a Unix socket, as in a real home folder.
WORK="$(mktemp -d /tmp/zint.XXXXXX)"
export ZEUS_APP_TEST_ID="integrations-$$"
export ZEUS_APP_DEFAULTS_SUITE="io.github.theo-henry.zeus.test-$ZEUS_APP_TEST_ID"
# The simulated Mac uses its own Claude Code folder; a CLAUDE_CONFIG_DIR of the shell that runs the test does not apply.
unset CLAUDE_CONFIG_DIR

cleanup() {
  pkill -f "$WORK/" 2>/dev/null || true
  pkill -f "$TEST_DIR/stubs/launcher.mjs" -U "$(id -u)" 2>/dev/null || true
  security delete-keychain "$WORK/test.keychain-db" >/dev/null 2>&1 || true
  defaults delete "$ZEUS_APP_DEFAULTS_SUITE" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$ZEUS_APP_DEFAULTS_SUITE.plist"
  # E2E_KEEP=1 keeps the work folder (traces, page events, the launcher log) to find a failure.
  if [ -n "${E2E_KEEP:-}" ]; then echo "kept: $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT
trap 'exit 1' INT TERM

cat >"$WORK/act.swift" <<'SWIFT'
import Foundation
let testID = ProcessInfo.processInfo.environment["ZEUS_APP_TEST_ID"].map { "." + $0 } ?? ""
DistributedNotificationCenter.default().postNotificationName(Notification.Name("io.github.theo-henry.zeus.test" + testID),
    object: CommandLine.arguments[1], userInfo: nil, deliverImmediately: true)
SWIFT
swiftc -O -o "$WORK/act" "$WORK/act.swift" 2>/dev/null || { echo "act did not build"; exit 1; }

echo "Building the development app"
APP="$("$APP_DIR/dev-bundle.sh" 2>"$WORK/build.log" | tail -1)"
if [ ! -x "$APP/Contents/MacOS/Zeus" ]; then
  tail -30 "$WORK/build.log"
  exit 1
fi

E2E_APP="$APP" E2E_ACT="$WORK/act" E2E_WORK="$WORK" python3 "$TEST_DIR/e2e.py"
