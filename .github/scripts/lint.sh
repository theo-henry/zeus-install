#!/bin/bash
# Lint: shellcheck on every tracked shell script, swift-format lint on the Swift app, and the file-length ratchet.
# CI runs this script, and so does the pre-commit hook in .githooks (with --fast).
# --fast skips swift-format, which takes about 40 s on the whole app, and checks only the staged shell scripts.
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1
fast=0
[ "${1:-}" = "--fast" ] && fast=1
status=0

if ! command -v shellcheck >/dev/null; then
  echo "lint: shellcheck is not installed (use release 0.10.0 from github.com/koalaman/shellcheck, the version CI uses)" >&2
  exit 1
fi

# Tracked files with a .sh name or a shell shebang; with --fast only the staged ones, so a commit stays quick.
# Run them in parallel: install.sh alone is slow.
if [ "$fast" -eq 1 ]; then
  list_files() { git diff --cached --name-only --diff-filter=ACMR; }
else
  list_files() { git ls-files; }
fi
is_shell() {
  case "$1" in
    *.sh) return 0 ;;
  esac
  head -n 1 "$1" 2>/dev/null | grep -aEq '^#!.*(sh|bash|zsh)( |$)'
}
shell_files=""
while IFS= read -r f; do
  [ -f "$f" ] && is_shell "$f" && shell_files+="$f"$'\n'
done < <(list_files)
if [ -n "$shell_files" ] && ! printf '%s' "$shell_files" | tr '\n' '\0' | xargs -0 -n 1 -P 4 shellcheck; then
  echo "lint: shellcheck found problems" >&2
  status=1
fi

if [ "$fast" -eq 0 ]; then
  if ! swift format --version >/dev/null 2>&1; then
    echo "lint: the swift format command needs the Swift 6 toolchain (Xcode 16 or later)" >&2
    exit 1
  fi
  # swift-format cannot switch off its layout findings (Indentation, Spacing, TrailingWhitespace, ...), so keep only
  # the findings of the rules that .swift-format turns on, and every line that names no rule (a parse error, an unknown rule).
  rules=$(sed -n 's/^ *"\([A-Za-z]*\)" *: *true,\{0,1\} *$/\1/p' .swift-format | paste -sd'|' -)
  if [ -z "$rules" ]; then
    echo "lint: no enabled rule found in .swift-format" >&2
    exit 1
  fi
  # awk reads the rule list from the environment: a backslash in a -v value would be interpreted twice.
  swift_out=$(swift format lint --configuration .swift-format -r -p app/Sources app/test 2>&1 |
    RULES="$rules" awk '$0 ~ "\\[(" ENVIRON["RULES"] ")\\]" { print; next } NF && $0 !~ /\[[A-Za-z]+\]/ { print }' |
    awk '!seen[$0]++')
  if [ -n "$swift_out" ]; then
    echo "$swift_out" >&2
    echo "lint: swift-format found problems" >&2
    status=1
  fi
fi

.github/scripts/check-file-length.sh || status=1

[ "$status" -eq 0 ] && echo "lint: ok"
exit "$status"
