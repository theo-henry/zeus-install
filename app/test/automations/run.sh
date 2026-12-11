#!/bin/bash
# check runs its test, in single quotes, with eval: shellcheck does not see the variables and commands in it.
# shellcheck disable=SC2016,SC2034
# Test of the automations (docs/automations.md).
# Part 1, unit: the rules file and the plan of the runs (app/Sources/Zeus/AutomationSchedule.swift, main.swift).
# Part 2, end to end without windows: the debug app binary runs the tick of the LaunchAgent (`Zeus --automations-tick`)
# against a temporary home folder, with a fake `zeus` that answers as `zeus run` does. It checks the catch-up of times
# missed while the Mac was off, the run records, the exit codes, the timeout, an interrupted run, no network, the
# lock, the retention, the banners, and the LaunchAgent (in trace mode: no real launchctl, no real banner).
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-automations.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
failures=0
pass() { echo "  PASS $1"; }
fail() { echo "  FAIL $1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

echo "part 1: schedule"
if ! swiftc "$APP_DIR/Sources/Zeus/AutomationSchedule.swift" "$TEST_DIR/main.swift" -o "$WORK/schedule" 2>"$WORK/build.log"; then
  cat "$WORK/build.log"
  exit 1
fi
"$WORK/schedule" || failures=$((failures + 1))

echo "part 2: ticks"
if ! (cd "$APP_DIR" && swift build >"$WORK/swift-build.log" 2>&1); then
  tail -30 "$WORK/swift-build.log"
  exit 1
fi
ZEUS_BIN="$(cd "$APP_DIR" && swift build --show-bin-path)/Zeus"

HOME_DIR="$WORK/home"
SUPPORT="$HOME_DIR/Library/Application Support/Zeus"
mkdir -p "$SUPPORT" "$HOME_DIR/Code/zeus" "$HOME_DIR/.local/bin"
TRACE="$WORK/trace.log"
CALLS="$WORK/calls.log"
: >"$TRACE"
: >"$CALLS"

# The fake `zeus run`: records its arguments and the folder it runs in, then acts as $WORK/fake-mode says:
# ok | attention | exit:<code>:<words on stderr> | sleep | noresult | pause-others (ok, and pauses every other rule)
cat >"$WORK/zeus" <<'FAKE'
#!/bin/bash
work="$(dirname "$0")"
echo "$PWD | $*" >>"$work/calls.log"
while [ $# -gt 0 ]; do
  case "$1" in
    --automation) automation="$2"; shift 2 ;;
    --run) run="$2"; shift 2 ;;
    *) shift ;;
  esac
done
folder="$HOME/Library/Application Support/Zeus/automation-runs/$automation/$run"
mode="$(cat "$work/fake-mode" 2>/dev/null || echo ok)"
case "$mode" in
  ok|attention|pause-others)
    printf '# Result\nAll good.\n' >"$folder/result.md"
    status=ok
    [ "$mode" = attention ] && status=attention
    printf '{"version":1,"status":"%s","summary":"Summary of %s","sessionId":"s","values":{}}\n' "$status" "$run" >"$folder/result.json"
    if [ "$mode" = pause-others ]; then
      rules="$HOME/Library/Application Support/Zeus/automations.json"
      sed "/\"id\":\"$automation\"/!s/\"enabled\":true/\"enabled\":false/" "$rules" >"$rules.new" && mv "$rules.new" "$rules"
    fi
    exit 0 ;;
  noresult) exit 0 ;;
  sleep) sleep 30; exit 0 ;;
  exit:*)
    code="$(echo "$mode" | cut -d: -f2)"
    echo "$mode" | cut -d: -f3- >&2
    exit "$code" ;;
esac
FAKE
chmod +x "$WORK/zeus"

# One rule: weekdays at 07:30 in Madrid, banners only for problems.
write_rules() { # enabled revision [notify] [extra rule json]
  cat >"$SUPPORT/automations.json" <<JSON
{"version":1,"automations":[
 {"id":"a-0123abcd","name":"Morning job health","type":"job-health","project":"demo-o2c","mode":"standard","enabled":$1,
  "revision":$2,"createdAt":"2026-12-01T09:00:00+01:00","notify":"${3:-problems}","settings":{},
  "schedule":{"kind":"daily","times":["07:30"],"weekdays":[1,2,3,4,5],"timeZone":"Europe/Madrid"}}${4:-}
]}
JSON
}

tick() { # now [extra env...]
  local now="$1"
  shift
  env -i TZ=Europe/Madrid HOME="$HOME_DIR" PATH="/usr/bin:/bin:/usr/sbin:/sbin" SHELL=/bin/bash TMPDIR="$WORK" \
    ZEUS_APP_ZEUS_COMMAND="$WORK/zeus" ZEUS_APP_TRACE="$TRACE" ZEUS_APP_TEST_NOTIFY=trace ZEUS_APP_TEST_LAUNCHCTL=trace \
    ZEUS_APP_DEFAULTS_SUITE="zeus-automations-test-$$" ZEUS_APP_TEST_NOW="$now" "$@" \
    "$ZEUS_BIN" --automations-tick
}

runs_of() { { cd "$SUPPORT/automation-runs/a-0123abcd" 2>/dev/null && ls -d r-* 2>/dev/null; } | wc -l | tr -d ' '; }
newest() { find "$SUPPORT/automation-runs/a-0123abcd" -mindepth 1 -maxdepth 1 -name 'r-*' | sed 's|.*/||' | sort | tail -1; }
field() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print("null" if v is None else v)' "$SUPPORT/automation-runs/a-0123abcd/$1/run.json" "$2"; }
calls() { wc -l <"$CALLS" | tr -d ' '; }

# No automation was ever saved: a tick makes no file (an app update must keep the Zeus folder unchanged).
echo "user state" >"$SUPPORT/user-state"
tick 2026-12-04T06:00:00+01:00
check "without automations a tick makes no file and no LaunchAgent" \
  '[ "$(ls -A "$SUPPORT")" = user-state ] && [ ! -e "$HOME_DIR/Library/LaunchAgents" ] && ! grep -q launchctl "$TRACE"'
rm "$SUPPORT/user-state"

write_rules true 1
echo ok >"$WORK/fake-mode"
# Friday 2026-12-04 07:00 Madrid: a new rule runs at its next planned time, not now.
tick 2026-12-04T07:00:00+01:00
check "a new rule does not run at once" '[ "$(calls)" = 0 ]'
check "the LaunchAgent is installed while a rule is on" 'grep -q "launchctl bootstrap" "$TRACE" && [ -f "$HOME_DIR/Library/LaunchAgents/io.github.theo-henry.zeus.automations.plist" ]'
check "the LaunchAgent starts this binary with --automations-tick" 'plutil -extract ProgramArguments.1 raw "$HOME_DIR/Library/LaunchAgents/io.github.theo-henry.zeus.automations.plist" | grep -qx -- --automations-tick && plutil -extract RunAtLoad raw "$HOME_DIR/Library/LaunchAgents/io.github.theo-henry.zeus.automations.plist" | grep -qx true'

# The laptop is off from Friday 07:00 to Wednesday 10:00: Friday, Monday, Tuesday and Wednesday 07:30 passed.
tick 2026-12-09T10:00:00+01:00
check "missed while off: one run at the next tick" '[ "$(calls)" = 1 ]'
run="$(newest)"
check "the run is done" '[ "$(field "$run" state)" = done ]'
check "the run is a catch-up of Friday 07:30 with 3 missed times" '[ "$(field "$run" trigger)" = catch-up ] && [ "$(field "$run" missed)" = 3 ] && [ "$(field "$run" planned)" = 2026-12-04T07:30:00+01:00 ]'
check "zeus run gets the rule, the run, the times, in the workspace" 'tail -1 "$CALLS" | grep -q "^$(cd "$HOME_DIR/Code/zeus" && pwd -P) | run --automation a-0123abcd --run $run --planned .* --missed 3 --since .*" && ! tail -1 "$CALLS" | grep -q -- "--eu"'
check "--since is the rule creation before any done run" 'tail -1 "$CALLS" | grep -q -- "--since 2026-12-01T"'
check "an ok result with notify=problems shows no banner" '! grep -q "automation banner" "$TRACE"'
check "run folders are owner only" '[ "$(stat -f %Lp "$SUPPORT/automation-runs/a-0123abcd/$run")" = 700 ]'

tick 2026-12-09T10:05:00+01:00
check "a second tick does not run it again" '[ "$(calls)" = 1 ]'

# Thursday 07:30: on time, attention: a banner.
echo attention >"$WORK/fake-mode"
tick 2026-12-10T07:30:30+01:00
run="$(newest)"
check "on time: trigger schedule, nothing missed" '[ "$(field "$run" trigger)" = schedule ] && [ "$(field "$run" missed)" = 0 ]'
check "--since is the start of the last done run" 'tail -1 "$CALLS" | grep -q -- "--since 2026-12-09T"'
check "attention shows a banner with the summary" 'grep -q "automation banner Morning job health | Summary of $run" "$TRACE"'

# Friday 07:30: zeus needs the consultant (exit 11): skipped with its words.
echo "exit:11:Sign in to Celonis again." >"$WORK/fake-mode"
tick 2026-12-11T07:31:00+01:00
run="$(newest)"
check "exit 11 is skipped with the last stderr line" '[ "$(field "$run" state)" = skipped ] && [ "$(field "$run" reason)" = "Sign in to Celonis again." ] && [ "$(field "$run" exitCode)" = 11 ]'
check "a skipped run shows a banner" 'grep -q "automation banner Morning job health | Skipped: Sign in to Celonis again." "$TRACE"'

# Monday: no result file is a failure.
echo noresult >"$WORK/fake-mode"
tick 2026-12-14T07:31:00+01:00
check "exit 0 without a result is failed" '[ "$(field "$(newest)" state)" = failed ] && [ "$(field "$(newest)" reason)" = "Zeus wrote no result." ]'

# Tuesday: a run that takes too long stops.
echo sleep >"$WORK/fake-mode"
tick 2026-12-15T07:31:00+01:00 ZEUS_APP_TEST_RUN_LIMIT=2
check "a run over its time limit is failed with timeout" '[ "$(field "$(newest)" state)" = failed ] && [ "$(field "$(newest)" reason)" = timeout ]'
check "the timed-out zeus is stopped" '! pgrep -f "$WORK/zeus" >/dev/null'

# Wednesday: no network: nothing runs and nothing is recorded; the next tick with a network runs it.
echo ok >"$WORK/fake-mode"
before="$(calls)"
tick 2026-12-16T07:31:00+01:00 ZEUS_APP_TEST_OFFLINE=1
check "no network: no run" '[ "$(calls)" = "$before" ]'
tick 2026-12-16T07:40:00+01:00
check "network back: the run starts" '[ "$(calls)" = $((before + 1)) ] && [ "$(field "$(newest)" planned)" = 2026-12-16T07:30:00+01:00 ]'

# A run left running (power loss): failed as interrupted, and its planned time runs again.
run="$(newest)"
python3 - "$SUPPORT/automation-runs/a-0123abcd/$run/run.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["state"] = "running"; d["ended"] = None; d["exitCode"] = None
json.dump(d, open(p, "w"))
PY
before="$(calls)"
tick 2026-12-16T08:00:00+01:00
check "an interrupted run is marked failed" '[ "$(field "$run" state)" = failed ] && [ "$(field "$run" reason)" = interrupted ]'
check "and runs again" '[ "$(calls)" = $((before + 1)) ]'

# Another tick holds the lock: this tick does nothing.
before="$(calls)"
python3 - "$SUPPORT/automations.lock" "$WORK/locked" <<'PY' &
import fcntl, os, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(20)
PY
locker=$!
for _ in $(seq 50); do [ -f "$WORK/locked" ] && break; sleep 0.1; done
tick 2026-12-17T07:31:00+01:00
check "a tick while another one runs does nothing" '[ "$(calls)" = "$before" ] && grep -q "another tick runs" "$TRACE"'
kill "$locker" 2>/dev/null
wait "$locker" 2>/dev/null

# Retention: 60 old runs, the newest 50 stay.
for i in $(seq -w 1 60); do
  d="$SUPPORT/automation-runs/a-0123abcd/r-20200101T0000${i}Z-0000"
  mkdir -p "$d"
  echo '{"version":1,"id":"x","automation":"a-0123abcd","planned":"2020-01-01T00:00:00Z","started":"2020-01-01T00:00:00Z","state":"done"}' >"$d/run.json"
done
tick 2026-12-17T07:40:00+01:00
check "each rule keeps its newest 50 runs" '[ "$(runs_of)" = 50 ]'

# A broken rules file removes nothing and runs nothing.
echo "{" >"$SUPPORT/automations.json"
before="$(calls)"
tick 2026-12-18T07:40:00+01:00
check "a broken rules file runs nothing and removes no run" '[ "$(calls)" = "$before" ] && [ "$(runs_of)" = 50 ]'
check "a broken rules file keeps the LaunchAgent" '[ -f "$HOME_DIR/Library/LaunchAgents/io.github.theo-henry.zeus.automations.plist" ]'
write_rules true 1
before="$(calls)"
tick 2026-12-18T08:00:00+01:00
check "readable again: the time missed while it was broken runs as catch-up" '[ "$(calls)" = $((before + 1)) ] && [ "$(field "$(newest)" trigger)" = catch-up ] && [ "$(field "$(newest)" planned)" = 2026-12-18T07:30:00+01:00 ]'

# The rule paused: the LaunchAgent goes, and the paused time never runs later.
write_rules false 1
tick 2026-12-21T07:40:00+01:00
check "no rule on: the LaunchAgent is removed" 'grep -q "launchctl bootout" "$TRACE" && [ ! -f "$HOME_DIR/Library/LaunchAgents/io.github.theo-henry.zeus.automations.plist" ]'
write_rules true 1
before="$(calls)"
tick 2026-12-22T10:00:00+01:00
check "turned on again: the paused times do not run" '[ "$(calls)" = "$before" ]'

# The rule deleted: its runs are removed.
echo '{"version":1,"automations":[]}' >"$SUPPORT/automations.json"
tick 2026-12-22T10:05:00+01:00
check "a deleted rule's runs are removed" '[ ! -d "$SUPPORT/automation-runs/a-0123abcd" ]'

# An EU rule gets --eu; Standard on a Mac without an EU vault runs without the read block.
write_rules true 1 always ',{"id":"a-0e0beef1","name":"EU KPI","type":"kpi-watch","project":"demo-eu","mode":"eu","enabled":true,"revision":1,"createdAt":"2026-12-22T10:00:00+01:00","notify":"never","settings":{},"schedule":{"kind":"interval","hours":1}}'
tick 2026-12-22T10:10:00+01:00
tick 2026-12-22T11:01:00+01:00
check "an EU rule runs with --eu" 'grep -q "run --automation a-0e0beef1 .* --eu$" "$CALLS"'
check "notify=never shows no banner" '! grep -q "automation banner EU KPI" "$TRACE"'

# Two rules due at 07:30; the first run pauses the other rule in Settings: the paused rule does not run in that tick.
second=',{"id":"a-0222beef","name":"Second","type":"job-health","project":"demo-o2c","mode":"standard","enabled":true,"revision":1,"createdAt":"2026-12-22T12:00:00+01:00","notify":"never","settings":{},"schedule":{"kind":"daily","times":["07:30"],"timeZone":"Europe/Madrid"}}'
write_rules true 2 problems "$second"
tick 2026-12-23T07:00:00+01:00
echo pause-others >"$WORK/fake-mode"
before="$(calls)"
tick 2026-12-23T07:31:00+01:00
check "a rule paused during an earlier run of the tick does not run" '[ "$(calls)" = $((before + 1)) ] && grep -q "changed during the tick: its run does not start" "$TRACE"'

# Banners of a protected project (Client names) have no result text; a privacy file that can not be read protects all.
write_rules true 3 always
echo attention >"$WORK/fake-mode"
tick 2026-12-23T08:00:00+01:00
mkdir -p "$HOME_DIR/.zeus-privacy"
echo '{"version":2,"projects":{"demo-o2c":{"enabled":true,"names":["Client A"]}}}' >"$HOME_DIR/.zeus-privacy/w1.json"
tick 2026-12-24T07:31:00+01:00
check "a protected project: the banner has a fixed body" 'grep -q "automation banner Morning job health | Run finished - needs attention$" "$TRACE" && ! grep -q "Client A" "$TRACE"'
echo '{"version":2,"projects":{"demo-o2c":{"enabled":false}}}' >"$HOME_DIR/.zeus-privacy/w1.json"
echo '{}' >"$HOME_DIR/.zeus-privacy/w2.json"
chmod 000 "$HOME_DIR/.zeus-privacy/w2.json"
echo "exit:1:Celonis said no for Client A." >"$WORK/fake-mode"
tick 2026-12-25T07:31:00+01:00
check "a privacy file that can not be read: the banner has a fixed body" 'grep -q "automation banner Morning job health | Run failed - open Zeus for details$" "$TRACE" && ! grep -q "automation banner .*Client A" "$TRACE"'
rm -rf "$HOME_DIR/.zeus-privacy"
echo ok >"$WORK/fake-mode"
tick 2026-12-28T07:31:00+01:00
check "an unprotected Standard project keeps the summary in the banner" 'grep -q "automation banner Morning job health | Summary of $(newest)$" "$TRACE"'

# The LaunchAgent's own tick ends at its bootout (launchd stops it): the plist is already gone then.
write_rules false 3
tick 2026-12-28T08:00:00+01:00 ZEUS_APP_TEST_LAUNCHCTL=self-kill
check "no rule on: the LaunchAgent's own tick removes the plist before it ends" '[ ! -f "$HOME_DIR/Library/LaunchAgents/io.github.theo-henry.zeus.automations.plist" ]'

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  echo "--- trace"
  tail -40 "$TRACE"
  exit 1
fi
echo "all passed"
