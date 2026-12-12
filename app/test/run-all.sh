#!/bin/bash
# Runs every test of the repo, one after the other, with a hard time bound on each test.
# .github/workflows/ci.yml (fast on pull requests, full on main) and commands.test in .no-mistakes.yaml (fast) run this script.
#
# Each test starts in its own process group. It gets one start line and one end line with its duration.
# When a test runs longer than its bound, the group gets TERM (the test cleans up and stops its Zeus copies),
# and 10 s later KILL. The script then fails with the name of the test, and no later test runs.
# macOS has no GNU timeout, so a bash watchdog does this.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"

# Usage: run-all.sh [fast|full]. The default is full. fast runs only the script-level suites; full adds the suites that
# start real app copies. The row check below covers both tiers, so every suite is in one.
TIER="${1:-full}"
if [ "$TIER" != fast ] && [ "$TIER" != full ]; then
  echo "usage: app/test/run-all.sh [fast|full]" >&2
  exit 2
fi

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

# Each row: name|limit in seconds|tier|test folder|optional argument. The tier is fast (script-level suites, about 90 s)
# or full (suites that start real app copies, about 18 min more). A pull request runs the fast tier. Each test folder with a run.sh must have a row here,
# so that no test is left out.
SUITES=(
  "pty|300|fast|pty"
  "eu sign-in|120|fast|eu-sign-in"
  "google sign-in flow|240|fast|signin-flow"
  "gcloud python|120|fast|gcloud-python"
  "update handoff|120|fast|update-handoff"
  "update check|120|fast|update-check"
  "tab lifecycle|120|fast|tab-lifecycle"
  "tab work|120|fast|tab-work"
  "tab notify|120|fast|tab-notify"
  # The integrations broker without the app: the registry, the caller rules, the binding, the sign-in checks.
  "integrations unit|300|fast|integrations|unit"
  # Builds the debug app (swift build), then runs the automation ticks against a temporary home folder.
  "automations|600|full|automations"
  "eu week|120|fast|eu-week"
  # The scripts of the release check (.github/scripts), with a fake gh, and the starts of its workflow.
  "release reconcile|120|fast|release-reconcile"
  # The scripts that move green and open the main-red issue (.github/scripts/green.sh), with a local remote and a fake gh.
  "green|120|fast|green"
  "app lifecycle|120|fast|lifecycle"
  "setup steps|120|fast|setup-steps"
  "install steps|120|fast|install-steps"
  # A release build and a debug build of the app. On a busy Mac (load average 20 to 30), the release build alone
  # took 767 s.
  "release env|1500|full|release-env"
  "plugin-scope|300|fast|plugin-scope"
  "env-failures|300|fast|env-failures"
  "claude update|300|fast|claude-update"
  # Each update part builds the development app first (swift build): on a busy Mac that alone can take minutes.
  "update install|600|full|update|install"
  "update app|600|full|update|app"
  "update upgrade|600|full|update|upgrade"
  # The update button of the title bar: background checks, its pop-up, and an update from it (three app cases).
  "update button|600|full|update|button"
  # The integrations broker in the debug app, with the Atlassian stand-in and the stub launcher (builds the development app).
  "integrations e2e|900|full|integrations|e2e"
  # The main sim part took 8 to 11 minutes on a busy Mac (load average 45 to 50).
  "sim|900|full|sim"
  "sim eu|600|full|sim|--eu"
  "sim eu simple|600|full|sim|--eu-simple"
  "sim vault|600|full|sim|--vault"
  "sim sign-in|600|full|sim|--signin"
  "sim quit|300|full|sim|--quit"
  # Settings > Integrations: the page bridge and the native sheets in the real app, with the Atlassian stand-in.
  "sim integrations|600|full|sim|--integrations"
)

suite_dirs=" "
for row in "${SUITES[@]}"; do
  IFS='|' read -r _ _ tier dir _ <<<"$row"
  if [ "$tier" != fast ] && [ "$tier" != full ]; then
    echo "=== FAIL app/test/run-all.sh: the row for app/test/$dir/run.sh has tier '$tier', which is not fast or full"
    exit 1
  fi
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
  IFS='|' read -r name limit tier dir arg <<<"$row"
  [ "$TIER" = fast ] && [ "$tier" != fast ] && continue
  run_test "$name" "$limit" "$TEST_DIR/$dir/run.sh" ${arg:+"$arg"}
done
