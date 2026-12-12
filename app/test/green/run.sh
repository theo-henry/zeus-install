#!/bin/bash
# The checks are strings that check() evaluates later, so they are in single quotes.
# shellcheck disable=SC2016,SC2034
# Tests .github/scripts/green.sh: advance (a local bare repo stands in for the SSH remote), red and clear (a fake
# gh answers from files and records the commands that change something). Nothing goes to GitHub.
#
# Usage: app/test/green/run.sh
set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$TEST_DIR/../../.." && pwd)"
GREEN="$REPO_DIR/.github/scripts/green.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-green.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
check() {
  if eval "$2"; then pass "$1"; else fail "$1"; fi
}

command -v jq >/dev/null 2>&1 || { echo "jq is not installed." >&2; exit 1; }

# The fake gh answers a read only for the exact request: "gh api <path> --jq ..." from $FAKE/api/<path>.json, and
# "gh issue list -R <repo> --label <label> --state <state> --json ..." from $FAKE/api/issues_<repo>_<label>_<state>.json.
# Any other read fails, so a wrong repo, label, state or endpoint cannot get an answer. Other commands are written to
# $FAKE/calls, with their stdin.
FAKE="$WORK/fake"
mkdir -p "$FAKE/bin" "$FAKE/api"
cat >"$FAKE/bin/gh" <<'GH_END'
#!/bin/bash
safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }
file=""
if [ "$1" = api ]; then
  file="$FAKE/api/$(safe "$2").json"
elif [ "$1" = issue ] && [ "$2" = list ]; then
  repo="" label="" state=""
  args=("$@")
  for ((i = 0; i < ${#args[@]}; i++)); do
    case "${args[$i]}" in -R) repo="${args[$((i + 1))]}" ;; --label) label="${args[$((i + 1))]}" ;; --state) state="${args[$((i + 1))]}" ;; esac
  done
  file="$FAKE/api/issues_$(safe "$repo")_$(safe "$label")_$(safe "$state").json"
fi
if [ -n "$file" ]; then
  [ -f "$file" ] || { echo "fake gh: no answer for $*" >&2; exit 1; }
  while [ "$#" -gt 0 ]; do
    if [ "$1" = --jq ]; then jq -r "$2" "$file"; exit; fi
    shift
  done
  cat "$file"
  exit
fi
printf 'gh %s\n' "$*" >>"$FAKE/calls"
case " $* " in *" --body-file - "*) sed 's/^/| /' >>"$FAKE/calls" ;; esac
GH_END
chmod +x "$FAKE/bin/gh"
export FAKE PATH="$FAKE/bin:$PATH"
export GITHUB_REPOSITORY="owner/zeus-install"
unset GH_TOKEN ZEUS_RUN_URL GREEN_DEPLOY_KEY

# main: c1 .. c4, where c3 changes a workflow file. Another history gives a commit that is not in main's.
GIT="$WORK/work"
REMOTE="$WORK/remote.git"
git init -q --bare "$REMOTE"
git init -q "$GIT"
git -C "$GIT" config user.email test@example.com
git -C "$GIT" config user.name test
commit() { # commit <file>
  mkdir -p "$GIT/$(dirname "$1")"
  echo "$RANDOM" >>"$GIT/$1"
  git -C "$GIT" add -A
  git -C "$GIT" commit -q -m "change $1"
  git -C "$GIT" rev-parse HEAD
}
C1="$(commit a.txt)"
C2="$(commit b.txt)"
C3="$(commit .github/workflows/ci.yml)"
C4="$(commit c.txt)"
git -C "$GIT" checkout -q -b other "$C1"
OTHER="$(commit other.txt)"
git -C "$GIT" checkout -q -
export ZEUS_GREEN_REMOTE="$REMOTE"
green_ref() { git -C "$REMOTE" rev-parse --verify -q refs/heads/green || echo none; }
advance() { (cd "$GIT" && GITHUB_SHA="$1" RUNNER_TEMP="$WORK/temp" "$GREEN" advance 2>&1); }
mkdir -p "$WORK/temp"

echo "advance"
OUT="$(advance "$C1")"
check "no green yet: green is created at the tested commit" '[ "$(green_ref)" = "$C1" ]'
OUT="$(advance "$C2")"
check "green behind: it moves forward to the tested commit" '[ "$(green_ref)" = "$C2" ]'
OUT="$(advance "$C3")"
check "a commit that changes a workflow file moves green too" '[ "$(green_ref)" = "$C3" ]'
OUT="$(advance "$C3")"
check "green equals the tested commit: skipped" '[ "$(green_ref)" = "$C3" ] && [[ "$OUT" == *"nothing to do"* ]]'
OUT="$(advance "$C4")"
OUT="$(advance "$C2")"
check "green is past the tested commit: it does not move back" '[ "$(green_ref)" = "$C4" ] && [[ "$OUT" == *"nothing to do"* ]]'
rc=0
OUT="$(advance "$OTHER")" || rc=$?
check "green and the tested commit have diverged: it fails and green stays (never forced)" '[ "$rc" -ne 0 ] && [ "$(green_ref)" = "$C4" ] && [[ "$OUT" == *"never forces"* ]]'
rc=0
OUT="$(cd "$GIT" && GITHUB_SHA="$C4" RUNNER_TEMP="$WORK/temp" ZEUS_GREEN_REMOTE="" "$GREEN" advance 2>&1)" || rc=$?
check "no deploy key and no test remote: it fails with a message" '[ "$rc" -ne 0 ] && [[ "$OUT" == *GREEN_DEPLOY_KEY* ]]'

# With a key, git is run with ssh -i <key file> from RUNNER_TEMP; a fake ssh records the file and its mode.
cat >"$FAKE/bin/ssh" <<'SSH_END'
#!/bin/bash
key=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = -i ]; then key="$2"; fi
  shift
done
printf '%s %s\n' "$key" "$(stat -f %Lp "$key")" >"$FAKE/ssh-key"
exit 1
SSH_END
chmod +x "$FAKE/bin/ssh"
rm -f "$FAKE/ssh-key"
(cd "$GIT" && GITHUB_SHA="$C4" RUNNER_TEMP="$WORK/temp" GREEN_DEPLOY_KEY="not a real key" ZEUS_GREEN_REMOTE="ssh://git@example.invalid/x.git" GIT_SSH="$FAKE/bin/ssh" "$GREEN" advance >/dev/null 2>&1) || true
check "the key file is under RUNNER_TEMP, mode 600, and is removed afterwards" \
  '[ -f "$FAKE/ssh-key" ] && read -r path mode <"$FAKE/ssh-key" && [[ "$path" == "$WORK/temp/"* ]] && [ "$mode" = 600 ] && [ ! -e "$path" ]'

echo "main-red issue"
export GITHUB_SHA="$C4" ZEUS_RUN_URL="https://example.test/runs/1"
issues() { printf '%s\n' "$1" >"$FAKE/api/issues_owner_zeus_install_main_red_open.json"; }
runs() { # runs <id> <head sha>...: the completed CI runs of main, newest first, a push each
  local id="$1" head json=""
  shift
  for head in "$@"; do
    json+="{\"id\":$id,\"event\":\"push\",\"head_sha\":\"$head\"},"
    id=$((id - 1))
  done
  printf '{"workflow_runs":[%s]}\n' "${json%,}" >"$FAKE/api/repos_owner_zeus_install_actions_workflows_ci_yml_runs_branch_main_status_completed_per_page_100.json"
}
compare() { printf '{"status":"%s"}\n' "$2" >"$FAKE/api/repos_owner_zeus_install_compare_$1___$3.json"; }
tests_job() { # tests_job <run id> <conclusion of the Tests job>
  printf '{"jobs":[{"name":"Tests","conclusion":"%s"},{"name":"Move green","conclusion":"failure"}]}\n' "$2" >"$FAKE/api/repos_owner_zeus_install_actions_runs_$1_jobs_per_page_100.json"
}
tip() { printf '{"sha":"%s"}\n' "$1" >"$FAKE/api/repos_owner_zeus_install_commits_main.json"; }
NEWER=1111111111111111111111111111111111111111
issues '[]'
tip "$C4"
: >"$FAKE/calls"
"$GREEN" red
check "no open issue: one main-red issue is created with the commit and run link" \
  'grep -q "^gh issue create .*--label main-red" "$FAKE/calls" && grep -q "| .*$C4" "$FAKE/calls" && grep -q "| https://example.test/runs/1" "$FAKE/calls" && ! grep -q "issue comment" "$FAKE/calls"'
old=()
for ((n = 0; n < 100; n++)); do old+=("3333333333333333333333333333333333333333"); done
runs 500 "${old[@]}"
issues '[]'
: >"$FAKE/calls"
"$GREEN" red
check "a first failure at the tip of main, with 100 older completed runs: reported, not a lookup error" 'grep -q "^gh issue create" "$FAKE/calls"'
rm -f "$FAKE/api/repos_owner_zeus_install_actions_"*
issues '[{"number":7}]'
: >"$FAKE/calls"
"$GREEN" red
check "an issue is open: it gets a comment, no second issue" 'grep -q "^gh issue comment 7 " "$FAKE/calls" && ! grep -q "issue create" "$FAKE/calls"'
tip "$NEWER"
runs 20 "$NEWER" "$C4"
compare "$C4" ahead "$NEWER"
tests_job 20 success
: >"$FAKE/calls"
"$GREEN" red
check "a later commit has a passing Tests job, though its Move green job failed: no issue, no comment" '[ ! -s "$FAKE/calls" ]'
tests_job 20 failure
"$GREEN" red
check "the later commit's Tests job failed: the failure is still reported" 'grep -q "^gh issue comment 7 " "$FAKE/calls"'
tests_job 20 success
compare "$C4" diverged "$NEWER"
: >"$FAKE/calls"
"$GREEN" red
check "the passing run is not of a later commit: the failure is reported" 'grep -q "^gh issue comment 7 " "$FAKE/calls"'
runs 20 "$C4"
compare "$C4" ahead "$NEWER"
: >"$FAKE/calls"
"$GREEN" red
check "the only run is the failed commit itself: the failure is reported" 'grep -q "^gh issue comment 7 " "$FAKE/calls"'
runs 500 "$NEWER" "$C3" "${old[@]:0:98}"
compare "$C4" ahead "$NEWER"
compare "$C4" behind "$C3"
tests_job 500 failure
: >"$FAKE/calls"
"$GREEN" red
check "the history reaches an older commit than the failed one: no later pass, the failure is reported without scanning on" 'grep -q "^gh issue comment 7 " "$FAKE/calls"'

# Green ahead of the failed commit is evidence of its own, with no run lookup at all.
rm -f "$FAKE/api/repos_owner_zeus_install_actions_"*
compare "$C4" ahead green
: >"$FAKE/calls"
"$GREEN" red
check "green is ahead of the failed commit: ignored, even when the run list cannot be read" '[ ! -s "$FAKE/calls" ]'
rm -f "$FAKE/api/repos_owner_zeus_install_compare_"*

# An incomplete lookup is not "no recovery": the issue is left alone and the job fails.
runs 20 "$NEWER" "$C4"
compare "$C4" ahead "$NEWER"
rm -f "$FAKE/api/repos_owner_zeus_install_actions_runs_"*
: >"$FAKE/calls"
rc=0
"$GREEN" red >/dev/null 2>&1 || rc=$?
check "the Tests job of a later run cannot be read: the job fails and the issue is not changed" '[ "$rc" -ne 0 ] && [ ! -s "$FAKE/calls" ]'
rm -f "$FAKE/api/repos_owner_zeus_install_actions_"* "$FAKE/api/repos_owner_zeus_install_compare_"*
rc=0
: >"$FAKE/calls"
"$GREEN" red >/dev/null 2>&1 || rc=$?
check "the run list cannot be read: the job fails and the issue is not changed" '[ "$rc" -ne 0 ] && [ ! -s "$FAKE/calls" ]'
many=()
for ((n = 0; n < 100; n++)); do many+=("2222222222222222222222222222222222222222"); done
runs 500 "${many[@]}"
compare "$C4" diverged "${many[0]}"
: >"$FAKE/calls"
rc=0
"$GREEN" red >/dev/null 2>&1 || rc=$?
check "100 later runs and none of the failed commit: the lookup is incomplete, the job fails" '[ "$rc" -ne 0 ] && [ ! -s "$FAKE/calls" ]'
rm -f "$FAKE/api/repos_owner_zeus_install_compare_"* "$FAKE/api/repos_owner_zeus_install_actions_"*

issues '[{"number":7}]'
tip "$C4"
: >"$FAKE/calls"
GITHUB_SHA="$C4" "$GREEN" clear
check "tests pass at the tip of main: the open issue is closed" 'grep -q "^gh issue close 7 " "$FAKE/calls"'
: >"$FAKE/calls"
GITHUB_SHA="$C3" "$GREEN" clear
check "tests pass at an older commit than the tip: the issue stays open" '[ ! -s "$FAKE/calls" ]'
issues '[]'
: >"$FAKE/calls"
GITHUB_SHA="$C4" "$GREEN" clear
check "no open issue: nothing is closed" '[ ! -s "$FAKE/calls" ]'

if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES checks failed."
  exit 1
fi
echo "All checks passed."
