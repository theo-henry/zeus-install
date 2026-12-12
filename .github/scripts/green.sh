#!/bin/bash
# The green branch and the main-red issue of .github/workflows/ci.yml.
# green is the newest commit of main whose full test tier passed. Consumers follow green, not main.
#
# Usage:
#   .github/scripts/green.sh advance     (in a checkout of the tested commit with the full history)
#   .github/scripts/green.sh red         (the tests of main failed)
#   .github/scripts/green.sh clear       (the tests of main passed)
#   .github/scripts/green.sh gate        (a pull request: fail while a main-red issue is open)
#
# advance fast-forwards refs/heads/green to GITHUB_SHA with a plain git push over SSH and the write deploy key in
# GREEN_DEPLOY_KEY. It never forces, and it does nothing when green is already at or past GITHUB_SHA. When green is
# neither behind nor ahead (it holds a commit that is not in main's history), it fails: a person must look.
# GITHUB_TOKEN is not used for the push because a token cannot write a commit that changes a workflow file.
#
# red opens the issue labelled main-red, or adds a comment when one is open. clear closes the open issue, but only when
# GITHUB_SHA is the tip of main: a pass of an older commit says nothing about the newer commit that failed.
# gate fails when the issue is open, unless the pull request has the label fix-forward (PR_LABELS, JSON array).
#
# Environment:
#   GITHUB_REPOSITORY   this repo (default theo-henry/zeus-install).
#   GITHUB_SHA          the commit that was tested.
#   RUNNER_TEMP         where the key file goes (the key never goes into the checkout).
#   GREEN_DEPLOY_KEY    the private key of the write deploy key (advance).
#   ZEUS_GREEN_REMOTE   the remote to push to (tests set it; default git@github.com:$GITHUB_REPOSITORY.git).
#   GH_TOKEN            a token with issues write (red, clear) or read (gate).
#   ZEUS_RUN_URL        the URL of this workflow run, for the issue text.
set -euo pipefail

REPO="${GITHUB_REPOSITORY:-theo-henry/zeus-install}"
SHA="${GITHUB_SHA:-}"
LABEL=main-red
FIX_LABEL=fix-forward

advance() {
  [ -n "$SHA" ] || { echo "green: GITHUB_SHA is not set" >&2; exit 1; }
  local remote="${ZEUS_GREEN_REMOTE:-git@github.com:$REPO.git}"
  local keydir key
  keydir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/green-key.XXXXXX")"
  key="$keydir/id"
  # Expanded now on purpose: keydir is local, and the EXIT trap runs after the function returns.
  # shellcheck disable=SC2064
  trap "rm -rf '$keydir'" EXIT
  if [ -n "${GREEN_DEPLOY_KEY:-}" ]; then
    printf '%s\n' "$GREEN_DEPLOY_KEY" >"$key"
    chmod 600 "$key"
    # GitHub's published ed25519 host key (api.github.com/meta), so the first connection cannot be intercepted.
    echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" >"$keydir/known_hosts"
    export GIT_SSH_COMMAND="ssh -i $key -o IdentitiesOnly=yes -o UserKnownHostsFile=$keydir/known_hosts -o StrictHostKeyChecking=yes"
  elif [ -z "${ZEUS_GREEN_REMOTE:-}" ]; then
    echo "green: the secret GREEN_DEPLOY_KEY is not set, so green cannot move." >&2
    exit 1
  fi

  local green
  green="$(git ls-remote "$remote" refs/heads/green | cut -f1)"
  if [ -n "$green" ]; then
    git fetch --quiet --no-tags "$remote" refs/heads/green:refs/remotes/green/green
    if git merge-base --is-ancestor "$SHA" "$green"; then
      echo "green is at or past $SHA: nothing to do."
      return 0
    fi
    if ! git merge-base --is-ancestor "$green" "$SHA"; then
      echo "green: $green is not in the history of $SHA, so a fast-forward is not possible. A person must look; this script never forces." >&2
      exit 1
    fi
  fi
  # No --force: git refuses a push that is not a fast-forward, and so does the ruleset on green.
  git push "$remote" "$SHA:refs/heads/green"
  echo "green is now $SHA."
}

open_issue() {
  gh issue list -R "$REPO" --label "$LABEL" --state open --json number --jq '.[0].number // empty'
}

red() {
  local run="${ZEUS_RUN_URL:-}" n
  n="$(open_issue)"
  if [ -n "$n" ]; then
    gh issue comment "$n" -R "$REPO" --body-file - <<BODY
The tests of main failed again at ${SHA}.
${run}
BODY
    return 0
  fi
  gh label create "$LABEL" -R "$REPO" --color B60205 --description "The tests of main fail" 2>/dev/null || true
  gh issue create -R "$REPO" --label "$LABEL" --title "The tests of main fail" --body-file - <<BODY
The tests of main failed at ${SHA}.
${run}

green stays at the last commit whose tests passed. This issue closes when the tests pass at the tip of main.
Pull requests fail the main-red check until it is closed, unless they have the label ${FIX_LABEL}: a fix goes in with that label.
BODY
}

clear_issue() {
  local n tip
  n="$(open_issue)"
  [ -n "$n" ] || return 0
  tip="$(gh api "repos/$REPO/commits/main" --jq .sha)"
  if [ "$tip" != "$SHA" ]; then
    echo "The tests passed at $SHA, but main is at $tip: the issue stays open."
    return 0
  fi
  gh issue close "$n" -R "$REPO" --comment "The tests of main pass at ${SHA}."
}

gate() {
  local n
  n="$(open_issue)"
  if [ -z "$n" ]; then
    echo "No main-red issue is open."
    return 0
  fi
  if printf '%s' "${PR_LABELS:-[]}" | jq -e --arg l "$FIX_LABEL" 'index($l) != null' >/dev/null; then
    echo "Issue #$n is open, and this pull request has the label $FIX_LABEL."
    return 0
  fi
  echo "::error title=Main is red::Issue #$n says the tests of main fail. Merge a fix with the label $FIX_LABEL first."
  exit 1
}

case "${1:-}" in
  advance) advance ;;
  red) red ;;
  clear) clear_issue ;;
  gate) gate ;;
  *)
    echo "usage: .github/scripts/green.sh advance|red|clear|gate" >&2
    exit 2
    ;;
esac
