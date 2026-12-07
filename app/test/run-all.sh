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

# Each row: name|limit in seconds|test folder|optional argument. Each test folder with a run.sh must have a row here,
# so that no test is left out.
SUITES=(
  "pty|300|pty"
  "eu sign-in|120|eu-sign-in"
  "google sign-in flow|240|signin-flow"
  "gcloud python|120|gcloud-python"
  "update handoff|120|update-handoff"
  "update check|120|update-check"
  "tab lifecycle|120|tab-lifecycle"
  "tab work|120|tab-work"
  "tab notify|120|tab-notify"
  # The integrations broker without the app: the registry, the caller rules, the binding, the sign-in checks.
  "integrations unit|300|integrations|unit"
  # Builds the debug app (swift build), then runs the automation ticks against a temporary home folder.
  "automations|600|automations"
  "eu week|120|eu-week"
  # The scripts of the release check (.github/scripts), with a fake gh, and the starts of its workflow.
  "release reconcile|120|release-reconcile"
  "app lifecycle|120|lifecycle"
  "setup steps|120|setup-steps"
  "install steps|120|install-steps"
  # A release build and a debug build of the app. On a busy Mac (load average 20 to 30), the release build alone
  # took 767 s.
  "release env|1500|release-env"
  "plugin-scope|300|plugin-scope"
  "env-failures|300|env-failures"
  "claude update|300|claude-update"
  # Each update part builds the development app first (swift build): on a busy Mac that alone can take minutes.
  "update install|600|update|install"
  "update app|600|update|app"
  "update upgrade|600|update|upgrade"
  # The update button of the title bar: background checks, its pop-up, and an update from it (three app cases).
  "update button|600|update|button"
  # The integrations broker in the debug app, with the Atlassian stand-in and the stub launcher (builds the development app).
  "integrations e2e|900|integrations|e2e"
  # The main sim part took 8 to 11 minutes on a busy Mac (load average 45 to 50).
  "sim|900|sim"
  "sim eu|600|sim|--eu"
  "sim eu simple|600|sim|--eu-simple"
  "sim vault|600|sim|--vault"
  "sim sign-in|600|sim|--signin"
  "sim quit|300|sim|--quit"
  # Settings > Integrations: the page bridge and the native sheets in the real app, with the Atlassian stand-in.
  "sim integrations|600|sim|--integrations"
)

suite_dirs=" "
for row in "${SUITES[@]}"; do
  IFS='|' read -r _ _ dir _ <<<"$row"
  if [ ! -f "$TEST_DIR/$dir/run.sh" ]; then
    echo "=== FAIL app/test/run-all.sh has a row for app/test/$dir/run.sh, which does not exist"
    exit 1
  fi
  suite_dirs+="$dir "
done
for suite in "$TEST_DIR"/*/run.sh; do
  dir="$(basename "$(dirname "$suite")")"
  if [[ "$suite_dirs" != *" $dir "* ]]; then
    echo "=== FAIL app/test/$dir/run.sh has no row in SUITES in app/test/run-all.sh"
    exit 1
  fi
done

for row in "${SUITES[@]}"; do
  IFS='|' read -r name limit dir arg <<<"$row"
  run_test "$name" "$limit" "$TEST_DIR/$dir/run.sh" ${arg:+"$arg"}
done
