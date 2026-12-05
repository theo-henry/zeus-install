#!/bin/bash
# Finds out if the app changed since the newest app release. The release job (.github/workflows/release-app.yml) and
# the scheduled release check (.github/scripts/release-reconcile.sh) use it, so both decide in the same way.
#
# Usage: .github/scripts/app-release-state.sh   (in a checkout with the full history, at the commit to release)
#
# It reads the newest app release (tag app-vX.Y.Z, not a draft, not a pre-release) of the private zeus repo, and the
# zeus-install commit in its notes (app/release.sh writes it there). It writes these lines to stdout, in the format of
# $GITHUB_OUTPUT, and an explanation to stderr:
#   released=<commit of the newest app release, or empty when it is not known>
#   app=true|false     true when app/, install.sh, or install-app.sh changed since that commit, or the commit is not known
#   since=<Unix time>  when app=true: the commit time of the oldest app change after that commit (of HEAD when the
#                      commit is not known); empty when app=false
#
# Environment:
#   ZEUS_RELEASE_REPO="owner/name"   replaces the repo of the releases (for tests).
#   ZEUS_RELEASE_TOKEN               a token that can read that repo. When it is not set, gh uses GH_TOKEN or its login.
set -euo pipefail

RELEASE_REPO="${ZEUS_RELEASE_REPO:-theo-henry/zeus}"
APP_PATHS=(app install.sh install-app.sh)

newest_release_body() {
  local jq='[.[] | select(.draft == false and .prerelease == false and (.tag_name | test("^app-v[0-9]+\\.[0-9]+\\.[0-9]+$")))]
    | sort_by(.tag_name | ltrimstr("app-v") | split(".") | map(tonumber)) | last | .body // ""'
  if [ -n "${ZEUS_RELEASE_TOKEN:-}" ]; then
    GH_TOKEN="$ZEUS_RELEASE_TOKEN" gh api "repos/$RELEASE_REPO/releases?per_page=100" --jq "$jq"
  else
    gh api "repos/$RELEASE_REPO/releases?per_page=100" --jq "$jq"
  fi
}

body="$(newest_release_body)" || {
  echo "gh cannot read the releases of $RELEASE_REPO." >&2
  exit 1
}
released="$(printf '%s\n' "$body" | sed -nE 's/.*zeus-install commit ([0-9a-f]{40}).*/\1/p' | head -n 1)"
echo "released=$released"
if [ -z "$released" ] || ! git cat-file -e "$released^{commit}" 2>/dev/null; then
  echo "app=true"
  echo "since=$(git log -1 --format=%ct HEAD)"
  echo "The commit of the newest app release is not known. Release." >&2
elif git diff --quiet "$released" HEAD -- "${APP_PATHS[@]}"; then
  echo "app=false"
  echo "since="
  echo "The app did not change since the newest app release ($released). No release." >&2
else
  # When the release commit is not an ancestor of HEAD, the log can be empty: then use the time of HEAD.
  since="$(git log --reverse --format=%ct "$released..HEAD" -- "${APP_PATHS[@]}" | head -n 1)"
  echo "app=true"
  echo "since=${since:-$(git log -1 --format=%ct HEAD)}"
  echo "The app changed since the newest app release ($released). Release." >&2
fi
