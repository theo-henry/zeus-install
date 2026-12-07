#!/bin/bash
# ACTION, REASON, SHA, and SINCE come from the environment (report), not from the lower-case variables of decide.
# shellcheck disable=SC2153
# The release check of .github/workflows/release-reconcile.yml. It makes sure that an app change on main is
# released also when the CI run of the merge did not release it, and it tells the maintainer when main stays ahead of
# the newest app release.
#
# Usage:
#   .github/scripts/release-reconcile.sh decide   (in a checkout of main with the full history)
#   .github/scripts/release-reconcile.sh report
#
# decide reads .github/scripts/app-release-state.sh and the newest CI run (push or manual run) of HEAD on main, and does
# one of these actions:
#   none       The app did not change since the newest app release.
#   wait       The CI run of HEAD is not complete. Its release job releases when the tests pass.
#   release    The tests of HEAD passed, but the app is not released. The workflow then runs the release job.
#   rerun      GitHub found no runner for the tests of HEAD (the job is cancelled and has no runner). The script starts
#              the failed and cancelled jobs of the run again, until the run has MAX_ATTEMPTS (3) attempts. Only a
#              scheduled start or a start by hand does this, so that the attempts stay about 30 minutes apart. A start
#              by workflow_run gives wait.
#   dispatch   HEAD has no CI run on main (GitHub lost it). The script starts CI on main by hand.
#   blocked    The tests of HEAD failed, or GitHub found no runner in all attempts. A real test failure is never
#              started again by this script: a person must fix it or start CI by hand.
# It writes action, reason, sha, run_url, since, and behind_minutes to $GITHUB_OUTPUT (stdout when it is not set).
#
# report gets the result from the environment: ACTION, REASON, SHA, RUN_URL, SINCE, BEHIND_MINUTES (the outputs of
# decide), and RELEASED (true when the release job made a release). When the app is released, it closes the open
# alert issue. When main has had unreleased app changes for more than ALERT_MINUTES (120), it opens the alert
# issue, or updates it when it is open, and fails.
#
# Environment:
#   GITHUB_REPOSITORY                this repo (default theo-henry/zeus-install).
#   GH_TOKEN                         a token of this repo: actions write for decide, issues write for report.
#   GITHUB_EVENT_NAME                the event that started the workflow: only schedule and workflow_dispatch rerun.
#   ZEUS_RECONCILE_NOW               the current Unix time (for tests).
#   ZEUS_RECONCILE_RUN_URL           the URL of this workflow run, for the issue text (the workflow sets it).
set -euo pipefail

# The fields of one line are separated by "|", not by a tab: read joins tabs, so an empty field would be lost.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="${GITHUB_REPOSITORY:-theo-henry/zeus-install}"
MAX_ATTEMPTS=3
ALERT_MINUTES=120
NOW="${ZEUS_RECONCILE_NOW:-$(date +%s)}"
# The alert issue has this line in its text, so that report finds it again.
ISSUE_MARK="<!-- zeus-release-reconcile -->"
ISSUE_TITLE="The Zeus app release is behind main"

output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
  else
    printf '%s=%s\n' "$1" "$2"
  fi
}

# Writes the time $1 (Unix time) as UTC. GNU date (Linux) uses -d, BSD date (macOS) uses -r.
utc() {
  date -u -d "@$1" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || date -u -r "$1" '+%Y-%m-%d %H:%M UTC'
}

# Prints "id|status|conclusion|attempt|url" of the newest CI run of $1 on main, or nothing.
newest_ci_run() {
  gh api "repos/$REPO/actions/workflows/ci.yml/runs?head_sha=$1&per_page=100" --jq '
    [.workflow_runs[] | select(.head_branch == "main" and (.event == "push" or .event == "workflow_dispatch"))]
    | sort_by(.created_at) | last // empty
    | [.id, .status, (.conclusion // ""), .run_attempt, .html_url] | map(tostring) | join("|")'
}

# Prints "id|conclusion|runner" of the Tests job in the newest attempt of run $1, or nothing.
tests_job() {
  gh api "repos/$REPO/actions/runs/$1/jobs?per_page=100" --jq '
    [.jobs[] | select(.name == "Tests")] | last // empty
    | [.id, (.conclusion // ""), (.runner_name // "")] | map(tostring) | join("|")'
}

# Succeeds when GitHub cancelled job $1 because it found no runner for it.
no_runner_annotation() {
  gh api "repos/$REPO/check-runs/$1/annotations" --jq '.[].message' 2>/dev/null |
    grep -q 'not acquired by Runner'
}

decide() {
  local state released app since sha behind action reason run_url=""
  state="$("$SCRIPT_DIR/app-release-state.sh")"
  released="$(printf '%s\n' "$state" | sed -n 's/^released=//p')"
  app="$(printf '%s\n' "$state" | sed -n 's/^app=//p')"
  since="$(printf '%s\n' "$state" | sed -n 's/^since=//p')"
  sha="$(git rev-parse HEAD)"
  behind=0
  if [ "$app" = true ]; then
    behind=$(((NOW - since) / 60))
  fi

  if [ "$app" != true ]; then
    action="none"
    reason="The app did not change since the newest app release${released:+ (built from $released)}."
  else
    local run id status conclusion attempt
    run="$(newest_ci_run "$sha")"
    if [ -z "$run" ]; then
      gh workflow run ci.yml --ref main -R "$REPO"
      action="dispatch"
      reason="Main ($sha) has no CI run. CI was started on main by hand."
    else
      IFS='|' read -r id status conclusion attempt run_url <<<"$run"
      if [ "$status" != completed ]; then
        action="wait"
        reason="The CI run of main is $status. Its release job releases the app when the tests pass."
      else
        local job job_id job_conclusion runner
        job="$(tests_job "$id")"
        IFS='|' read -r job_id job_conclusion runner <<<"$job"
        if [ "$job_conclusion" = success ]; then
          action="release"
          reason="The tests of main passed, but the app is not released (the CI run is $conclusion)."
        elif [ -n "$job_id" ] && [ "$job_conclusion" = cancelled ] &&
          { [ -z "$runner" ] || no_runner_annotation "$job_id"; }; then
          if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
            action="blocked"
            reason="GitHub found no runner for the tests of main in $attempt attempts. Start CI on main by hand."
          elif [ "${GITHUB_EVENT_NAME:-}" != schedule ] && [ "${GITHUB_EVENT_NAME:-}" != workflow_dispatch ]; then
            action="wait"
            reason="GitHub found no runner for the tests of main (attempt $attempt). The next scheduled check starts the run again."
          else
            gh run rerun "$id" --failed -R "$REPO"
            action="rerun"
            reason="GitHub found no runner for the tests of main (attempt $attempt). The run was started again."
          fi
        else
          action="blocked"
          reason="The tests of main did not pass (${job_conclusion:-no Tests job}). A failed test is not started again by itself: fix it, or start CI on main by hand."
        fi
      fi
    fi
  fi

  echo "$reason"
  output action "$action"
  output reason "$reason"
  output sha "$sha"
  output run_url "$run_url"
  output since "$since"
  output behind_minutes "$behind"
}

# Prints the numbers of the open alert issues.
alert_issues() {
  gh api "repos/$REPO/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100" --jq \
    ".[] | select(.pull_request == null and .user.login == \"github-actions[bot]\" and ((.body // \"\") | contains(\"$ISSUE_MARK\"))) | .number"
}

issue_text() {
  cat <<EOF
$ISSUE_MARK
Main has had app changes that are not in an app release for more than $((ALERT_MINUTES / 60)) hours.
The installed Zeus apps do not get these changes until a release is made.

- Unreleased since: $(utc "$SINCE") ($((BEHIND_MINUTES / 60)) h $((BEHIND_MINUTES % 60)) min)
- Main: $SHA
- CI run of main: ${RUN_URL:-none}
- State: $REASON
- Checked: $(utc "$NOW")${ZEUS_RECONCILE_RUN_URL:+ by $ZEUS_RECONCILE_RUN_URL}

The workflow "Release reconcile" (.github/workflows/release-reconcile.yml) checks each time a CI run on main ends, and also on a schedule.
It releases when the tests of main passed, and starts the tests again when GitHub found no runner for them.
It does not start a failed test again: fix the test, or start CI on main by hand (Actions > CI > Run workflow).
This issue closes by itself when the app is released.
EOF
}

report() {
  local numbers number
  : "${ACTION:?}" "${REASON:?}" "${SHA:?}" "${SINCE?}" "${BEHIND_MINUTES:?}"
  numbers="$(alert_issues)"
  if [ "$ACTION" = none ] || [ "${RELEASED:-}" = true ]; then
    for number in $numbers; do
      gh issue close "$number" -R "$REPO" --comment "The app is released. Main has no unreleased app changes."
      echo "Closed the alert issue #$number."
    done
    return 0
  fi
  if [ "$BEHIND_MINUTES" -le "$ALERT_MINUTES" ]; then
    echo "Main has had unreleased app changes for $BEHIND_MINUTES minutes. The alert starts after $ALERT_MINUTES minutes."
    return 0
  fi
  number="$(printf '%s\n' "$numbers" | head -n 1)"
  if [ -n "$number" ]; then
    issue_text | gh issue edit "$number" -R "$REPO" --body-file -
    echo "Updated the alert issue #$number."
  else
    issue_text | gh issue create -R "$REPO" --title "$ISSUE_TITLE" --body-file -
  fi
  echo "::error title=The app release is behind main::Main has had unreleased app changes for $BEHIND_MINUTES minutes. $REASON"
  return 1
}

case "${1:-}" in
  decide) decide ;;
  report) report ;;
  *)
    echo "Usage: $0 decide|report" >&2
    exit 2
    ;;
esac
