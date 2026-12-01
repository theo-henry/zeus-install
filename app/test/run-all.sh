#!/bin/bash
# Runs every test of the repo, one after the other, with a hard time bound on each test.
# .github/workflows/ci.yml and commands.test in .no-mistakes.yaml both run this script.
#
# Each test starts in its own process group. It gets one start line and one end line with its duration.
# When a test runs longer than its bound, the group gets TERM (the test cleans up and stops its Zeus copies),
# and 10 s later KILL. The script then fails with the name of the test, and no later test runs.
# macOS has no GNU timeout, so a bash watchdog does this.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"

# run_test <name> <limit in seconds> <command> [argument...]
run_test() {
  local name="$1" limit="$2" start=$SECONDS pid watchdog status
  shift 2
  echo "=== START $name (limit ${limit}s)"
  # With job control, the background job is the leader of a new process group.
  set -m
  "$@" &
  pid=$!
  set +m
  (
    sleep "$limit"
    echo "=== TIMEOUT $name after ${limit}s: stopping it" >&2
    kill -TERM -- "-$pid" 2>/dev/null
    sleep 10
    kill -KILL -- "-$pid" 2>/dev/null
  ) &
  watchdog=$!
  wait "$pid"
  status=$?
  # Stop the watchdog first, then its sleep (a child of the watchdog), so that it does not report a timeout.
  kill "$watchdog" 2>/dev/null || true
  pkill -P "$watchdog" 2>/dev/null || true
  { wait "$watchdog"; } 2>/dev/null || true
  # Stop what the test left in its group.
  kill -KILL -- "-$pid" 2>/dev/null || true
  local took=$((SECONDS - start))
  if [ "$status" -ne 0 ]; then
    echo "=== FAIL $name after ${took}s (exit $status)"
    exit 1
  fi
  echo "=== END $name after ${took}s"
}

# Each test folder with a run.sh must have a run_test line with a time limit here, so that no test is left out.
for suite in "$TEST_DIR"/*/run.sh; do
  name="$(basename "$(dirname "$suite")")"
  if ! grep -Eq "^run_test \"[^\"]+\" [0-9]+ \"\\\$TEST_DIR/$name/run.sh\"" "$0"; then
    echo "=== FAIL app/test/$name/run.sh has no run_test line in app/test/run-all.sh"
    exit 1
  fi
done

run_test "pty" 300 "$TEST_DIR/pty/run.sh"
run_test "eu sign-in" 120 "$TEST_DIR/eu-sign-in/run.sh"
run_test "gcloud python" 120 "$TEST_DIR/gcloud-python/run.sh"
run_test "update handoff" 120 "$TEST_DIR/update-handoff/run.sh"
run_test "tab lifecycle" 120 "$TEST_DIR/tab-lifecycle/run.sh"
run_test "eu week" 120 "$TEST_DIR/eu-week/run.sh"
run_test "app lifecycle" 120 "$TEST_DIR/lifecycle/run.sh"
run_test "setup steps" 120 "$TEST_DIR/setup-steps/run.sh"
run_test "install steps" 120 "$TEST_DIR/install-steps/run.sh"
# A release build and a debug build of the app (swift build -c release takes minutes on a busy Mac).
run_test "release env" 900 "$TEST_DIR/release-env/run.sh"
run_test "plugin-scope" 300 "$TEST_DIR/plugin-scope/run.sh"
run_test "env-failures" 300 "$TEST_DIR/env-failures/run.sh"
run_test "claude update" 300 "$TEST_DIR/claude-update/run.sh"
# Each update part builds the development app first (swift build): on a busy Mac that alone can take minutes.
run_test "update install" 600 "$TEST_DIR/update/run.sh" install
run_test "update app" 600 "$TEST_DIR/update/run.sh" app
run_test "update upgrade" 600 "$TEST_DIR/update/run.sh" upgrade
run_test "sim" 600 "$TEST_DIR/sim/run.sh"
run_test "sim eu" 600 "$TEST_DIR/sim/run.sh" --eu
run_test "sim eu simple" 600 "$TEST_DIR/sim/run.sh" --eu-simple
run_test "sim vault" 600 "$TEST_DIR/sim/run.sh" --vault
run_test "sim sign-in" 600 "$TEST_DIR/sim/run.sh" --signin
run_test "sim quit" 300 "$TEST_DIR/sim/run.sh" --quit
