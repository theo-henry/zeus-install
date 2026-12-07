#!/bin/bash
# The checks are strings that check() evaluates later, so they are in single quotes.
# shellcheck disable=SC2016
# Tests the scripts of the release check: .github/scripts/app-release-state.sh and .github/scripts/release-reconcile.sh
# (decide and report), and the starts of .github/workflows/release-reconcile.yml. A fake gh answers from files and records
# the commands that change something (rerun, dispatch, issues). A temporary git repo holds the commits. Nothing goes to
# GitHub.
#
# Usage: app/test/release-reconcile/run.sh
set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$TEST_DIR/../../.." && pwd)"
SCRIPTS="$REPO_DIR/.github/scripts"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-release-reconcile.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
check() {
  if eval "$2"; then pass "$1"; else fail "$1"; fi
}

command -v jq >/dev/null 2>&1 || { echo "jq is not installed." >&2; exit 1; }

# The fake gh. "gh api <path> --jq <filter>" runs jq on the file $FAKE/api/<path with each other character as _>.json
# (missing file: error). Other commands are written to $FAKE/calls, with their stdin.
FAKE="$WORK/fake"
mkdir -p "$FAKE/bin" "$FAKE/api"
cat >"$FAKE/bin/gh" <<'EOF'
#!/bin/bash
if [ "$1" = api ]; then
  file="$FAKE/api/$(printf '%s' "$2" | tr -c 'A-Za-z0-9' '_').json"
  [ -f "$file" ] || { echo "fake gh: no answer for $2" >&2; exit 1; }
  if [ "${3:-}" = --jq ]; then jq -r "$4" "$file"; else cat "$file"; fi
  exit
fi
printf 'gh %s\n' "$*" >>"$FAKE/calls"
case " $* " in *" --body-file - "*) sed 's/^/| /' >>"$FAKE/calls" ;; esac
EOF
chmod +x "$FAKE/bin/gh"
export FAKE PATH="$FAKE/bin:$PATH"
export GITHUB_REPOSITORY="owner/zeus-install" ZEUS_RELEASE_REPO="owner/zeus"
unset GITHUB_OUTPUT ZEUS_RELEASE_TOKEN GH_TOKEN GITHUB_EVENT_NAME

answer() { printf '%s\n' "$2" >"$FAKE/api/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_').json"; }
reset_fake() { rm -f "$FAKE/api/"*.json "$FAKE/calls"; touch "$FAKE/calls"; }

# A repo with: c1 (app), c2 (app, the newest release), c3 (docs only), c4 (app), c5 (docs only).
GIT="$WORK/repo"
git init -q "$GIT"
git -C "$GIT" config user.email test@example.com
git -C "$GIT" config user.name test
commit() { # commit <file> <Unix time>
  mkdir -p "$GIT/$(dirname "$1")"
  echo "$2" >>"$GIT/$1"
  git -C "$GIT" add -A
  GIT_COMMITTER_DATE="@$2 +0000" GIT_AUTHOR_DATE="@$2 +0000" git -C "$GIT" commit -q -m "change $1"
  git -C "$GIT" rev-parse HEAD
}
C1="$(commit app/a.swift 1000000)"
C2="$(commit app/b.swift 1001000)"
C3="$(commit docs/x.md 1002000)"
commit install.sh 1003000 >/dev/null
C5="$(commit README.md 1004000)"

releases_from() { # releases_from <commit>: the newest release (and an older one, a draft, and a pre-release)
  answer "repos/owner/zeus/releases?per_page=100" "[
    {\"tag_name\":\"app-v0.1.9\",\"draft\":false,\"prerelease\":false,\"body\":\"The Zeus app 0.1.9, built from theo-henry/zeus-install commit $C1.\"},
    {\"tag_name\":\"app-v0.1.10\",\"draft\":false,\"prerelease\":false,\"body\":\"The Zeus app 0.1.10, built from theo-henry/zeus-install commit $1.\"},
    {\"tag_name\":\"app-v0.1.11\",\"draft\":true,\"prerelease\":false,\"body\":\"draft, zeus-install commit $C5.\"},
    {\"tag_name\":\"app-v0.2.0\",\"draft\":false,\"prerelease\":true,\"body\":\"pre-release, zeus-install commit $C5.\"}
  ]"
}

at() { git -C "$GIT" checkout -q "$1"; }
state() { (cd "$GIT" && "$SCRIPTS/app-release-state.sh" 2>/dev/null); }
decide() { # decide [event]: the event that started the workflow (default schedule)
  (cd "$GIT" && GITHUB_EVENT_NAME="${1:-schedule}" ZEUS_RECONCILE_NOW=1010000 "$SCRIPTS/release-reconcile.sh" decide 2>&1)
}
value() { printf '%s\n' "$OUT" | sed -n "s/^$1=//p"; }

runs_of() { # runs_of <commit> <runs JSON array>
  answer "repos/owner/zeus-install/actions/workflows/ci.yml/runs?head_sha=$1&per_page=100" "{\"workflow_runs\":$2}"
}
run() { # run <id> <status> <conclusion> <attempt> <event> <created> [branch]
  printf '{"id":%s,"status":"%s","conclusion":%s,"run_attempt":%s,"event":"%s","created_at":"%s","head_branch":"%s","html_url":"https://example.test/runs/%s"}' \
    "$1" "$2" "$3" "$4" "$5" "$6" "${7:-main}" "$1"
}
tests_job_of() { # tests_job_of <run id> <job id> <conclusion> <runner>
  answer "repos/owner/zeus-install/actions/runs/$1/jobs?per_page=100" "{\"jobs\":[
    {\"id\":$2,\"name\":\"Tests\",\"conclusion\":\"$3\",\"runner_name\":\"$4\"},
    {\"id\":$(($2 + 1)),\"name\":\"Release the app / Release\",\"conclusion\":\"skipped\",\"runner_name\":\"\"}]}"
}

echo "app-release-state.sh"
reset_fake
releases_from "$C2"
at "$C3"
OUT="$(state)"
check "only docs changed since the release: app=false" '[ "$(value app)" = false ] && [ "$(value released)" = "$C2" ] && [ -z "$(value since)" ]'
at "$C5"
OUT="$(state)"
check "install.sh changed since the release: app=true" '[ "$(value app)" = true ] && [ "$(value released)" = "$C2" ]'
check "since is the time of the oldest app change after the release, not of HEAD" '[ "$(value since)" = 1003000 ]'
check "drafts and pre-releases are not used" '[ "$(value released)" != "$C5" ]'
answer "repos/owner/zeus/releases?per_page=100" '[]'
OUT="$(state)"
check "no app release: app=true, since is the time of HEAD" '[ "$(value app)" = true ] && [ -z "$(value released)" ] && [ "$(value since)" = 1004000 ]'
rm -f "$FAKE/api/"*releases*
check "releases cannot be read: the script fails" '! state >/dev/null'

echo "decide"
reset_fake
releases_from "$C5"
OUT="$(decide)"
check "app released: action none, no command" '[ "$(value action)" = none ] && [ "$(value behind_minutes)" = 0 ] && [ ! -s "$FAKE/calls" ]'

reset_fake
releases_from "$C2"
runs_of "$C5" '[]'
OUT="$(decide)"
check "no CI run of HEAD on main: CI is started on main by hand" '[ "$(value action)" = dispatch ] && grep -qx "gh workflow run ci.yml --ref main -R owner/zeus-install" "$FAKE/calls"'
check "behind_minutes counts from the oldest unreleased app change" '[ "$(value behind_minutes)" = 116 ] && [ "$(value sha)" = "$C5" ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"success"' 1 pull_request 2026-01-01T00:00:00Z feature)]"
OUT="$(decide)"
check "a pull request run is not a CI run of main" '[ "$(value action)" = dispatch ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 in_progress null 1 push 2026-01-01T00:00:00Z)]"
OUT="$(decide)"
check "the CI run of HEAD is in progress: wait, no command" '[ "$(value action)" = wait ] && [ ! -s "$FAKE/calls" ] && [ "$(value run_url)" = https://example.test/runs/7 ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 1 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 success "GitHub Actions 1"
OUT="$(decide)"
check "tests passed, the release job had no runner: release, no command" '[ "$(value action)" = release ] && [ ! -s "$FAKE/calls" ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"failure"' 1 push 2026-01-01T00:00:00Z),$(run 8 completed '"success"' 1 workflow_dispatch 2026-01-01T02:00:00Z)]"
tests_job_of 7 70 failure "GitHub Actions 1"
tests_job_of 8 80 success "GitHub Actions 2"
OUT="$(decide)"
check "the newest run of HEAD counts (a manual run after a failed push run): release" '[ "$(value action)" = release ] && [ "$(value run_url)" = https://example.test/runs/8 ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 1 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 cancelled ""
OUT="$(decide)"
check "tests had no runner (attempt 1): the run is started again" '[ "$(value action)" = rerun ] && grep -qx "gh run rerun 7 --failed -R owner/zeus-install" "$FAKE/calls"'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 2 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 cancelled "GitHub Actions 3"
answer "repos/owner/zeus-install/check-runs/70/annotations" '[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]'
OUT="$(decide)"
check "the no-runner annotation also counts (attempt 2): the run is started again" '[ "$(value action)" = rerun ] && grep -q "gh run rerun 7" "$FAKE/calls"'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 1 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 cancelled ""
OUT="$(decide workflow_run)"
check "no runner, started by workflow_run: wait, the run is not started again" '[ "$(value action)" = wait ] && [ ! -s "$FAKE/calls" ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 1 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 cancelled ""
OUT="$(decide workflow_dispatch)"
check "no runner, started by hand: the run is started again" '[ "$(value action)" = rerun ] && grep -qx "gh run rerun 7 --failed -R owner/zeus-install" "$FAKE/calls"'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 3 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 cancelled ""
OUT="$(decide)"
check "no runner in 3 attempts: blocked, not started again" '[ "$(value action)" = blocked ] && [ ! -s "$FAKE/calls" ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"failure"' 1 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 failure "GitHub Actions 1"
OUT="$(decide)"
check "a failed test: blocked, never started again" '[ "$(value action)" = blocked ] && [ ! -s "$FAKE/calls" ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 1 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 cancelled "GitHub Actions 1"
answer "repos/owner/zeus-install/check-runs/70/annotations" '[{"message":"The job running on runner GitHub Actions 1 has exceeded the maximum execution time of 40 minutes."}]'
OUT="$(decide)"
check "tests cancelled on a runner (time limit): blocked, not started again" '[ "$(value action)" = blocked ] && [ ! -s "$FAKE/calls" ]'

reset_fake
releases_from "$C2"
runs_of "$C5" "[$(run 7 completed '"cancelled"' 1 push 2026-01-01T00:00:00Z)]"
tests_job_of 7 70 success "GitHub Actions 1"
OUT="$(cd "$GIT" && GITHUB_OUTPUT="$WORK/output" ZEUS_RECONCILE_NOW=1010000 "$SCRIPTS/release-reconcile.sh" decide 2>&1)"
check "with GITHUB_OUTPUT, the outputs go to that file" 'grep -qx "action=release" "$WORK/output" && ! printf "%s\n" "$OUT" | grep -q "^action="'

echo "report"
report() { # report <action> <behind minutes> [released]
  (cd "$GIT" && ACTION="$1" BEHIND_MINUTES="$2" RELEASED="${3:-}" REASON="The tests of main did not pass (failure)." \
    SHA="$C5" RUN_URL=https://example.test/runs/7 SINCE=1003000 ZEUS_RECONCILE_NOW=1010000 \
    ZEUS_RECONCILE_RUN_URL=https://example.test/runs/99 "$SCRIPTS/release-reconcile.sh" report >"$WORK/report.out" 2>&1)
}
issues() { answer "repos/owner/zeus-install/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100" "$1"; }
ALERT_ISSUE='{"number":12,"title":"The Zeus app release is behind main","user":{"login":"github-actions[bot]"},"body":"<!-- zeus-release-reconcile -->\ntext"}'
OTHER_ISSUE='{"number":5,"title":"Other","user":{"login":"github-actions[bot]"},"body":"no mark"}'
PULL='{"number":6,"title":"A PR","user":{"login":"github-actions[bot]"},"body":"<!-- zeus-release-reconcile -->","pull_request":{}}'
SPOOF='{"number":7,"title":"Spoof","user":{"login":"someone"},"body":"<!-- zeus-release-reconcile -->"}'

reset_fake
issues "[$OTHER_ISSUE]"
check "behind 120 minutes (not more): no alert, success" 'report blocked 120 && [ ! -s "$FAKE/calls" ]'

reset_fake
issues "[$OTHER_ISSUE,$PULL]"
check "behind 121 minutes, no alert issue: the run fails" '! report blocked 121'
check "it opens the alert issue with the state" 'grep -qx "gh issue create -R owner/zeus-install --title The Zeus app release is behind main --body-file -" "$FAKE/calls" &&
  grep -qF "| <!-- zeus-release-reconcile -->" "$FAKE/calls" && grep -qF "| - Main: $C5" "$FAKE/calls" &&
  grep -qF "(2 h 1 min)" "$FAKE/calls" && grep -qF "The tests of main did not pass (failure)." "$FAKE/calls" &&
  grep -qF "by https://example.test/runs/99" "$FAKE/calls"'
check "it shows an error in the run" 'grep -q "^::error title=The app release is behind main::" "$WORK/report.out"'

reset_fake
issues "[$OTHER_ISSUE,$ALERT_ISSUE]"
check "behind, the alert issue is open: the run fails" '! report wait 500'
check "it updates that issue and opens no second one" 'grep -qx "gh issue edit 12 -R owner/zeus-install --body-file -" "$FAKE/calls" && ! grep -q "^gh issue create" "$FAKE/calls"'

reset_fake
issues "[$OTHER_ISSUE,$ALERT_ISSUE]"
check "app released (action none): the alert issue is closed, success" 'report none 0 && grep -q "^gh issue close 12 -R owner/zeus-install" "$FAKE/calls" && ! grep -q "issue close 5" "$FAKE/calls"'

reset_fake
issues "[$SPOOF]"
check "behind, only an issue with the mark from another author: a new alert issue is opened, that issue is not edited" '! report wait 500 && grep -q "^gh issue create" "$FAKE/calls" && ! grep -q "^gh issue edit" "$FAKE/calls"'

reset_fake
issues "[$SPOOF,$ALERT_ISSUE]"
check "app released: an issue with the mark from another author is not closed" 'report none 0 && grep -q "^gh issue close 12" "$FAKE/calls" && ! grep -q "^gh issue close 7" "$FAKE/calls"'

reset_fake
issues "[$ALERT_ISSUE]"
check "the release job released: the alert issue is closed, success" 'report release 500 true && grep -q "^gh issue close 12" "$FAKE/calls"'

reset_fake
issues "[$ALERT_ISSUE]"
check "the release job did not release: the alert issue stays open and is updated" '! report release 500 false && grep -q "^gh issue edit 12" "$FAKE/calls" && ! grep -q "^gh issue close" "$FAKE/calls"'

echo "release-reconcile.yml"
# The starts of the workflow, read with the YAML parser of Ruby (part of macOS). YAML 1.1 reads the key "on" as true.
WORKFLOWS="$REPO_DIR/.github/workflows"
workflow() { # workflow <file> <Ruby expression on w, the parsed workflow, and on, its starts>
  /usr/bin/ruby -ryaml -e 'w = YAML.load_file(ARGV[0]); on = w["on"] || w[true]; exit(eval(ARGV[1]) ? 0 : 1)' \
    "$WORKFLOWS/$1" "$2"
}
check "a CI run on main that ends starts the check (workflow_run)" \
  'workflow release-reconcile.yml "on[\"workflow_run\"] == {\"workflows\" => [\"CI\"], \"types\" => [\"completed\"], \"branches\" => [\"main\"]}"'
check "workflow_run names the workflow of ci.yml by its name" 'workflow ci.yml "w[\"name\"] == \"CI\""'
check "the schedule stays as a second path, and the start by hand stays" \
  'workflow release-reconcile.yml "on[\"schedule\"] == [{\"cron\" => \"13,43 * * * *\"}] && on.key?(\"workflow_dispatch\")"'
# A workflow_run start runs on the default branch, so the decide job runs for it as for the schedule.
check "the decide job runs only on main" \
  'workflow release-reconcile.yml "w[\"jobs\"][\"decide\"][\"if\"] == \"github.ref == '"'"'refs/heads/main'"'"'\""'

if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES checks failed."
  exit 1
fi
echo "All checks passed."
