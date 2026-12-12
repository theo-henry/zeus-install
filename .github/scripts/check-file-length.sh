#!/bin/bash
# Length ratchet for code files. A new file may have at most 1000 lines. A file listed in
# .github/file-length-ratchet.txt may have at most the lines listed there, and the list only goes down:
# when a listed file gets shorter, the check asks to lower its limit, and a file at or under 1000 lines leaves the list.
# Use --update to lower the limits to the files as they are now. It never adds a file or raises a limit, and it fails while a file is over its limit.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1
CAP=1000
LIST=.github/file-length-ratchet.txt

update=0
[ "${1:-}" = "--update" ] && update=1

status=0
grown=0
fail() { echo "file-length: $*" >&2; status=1; }

# A code file is a tracked file with a code extension or a shell shebang.
code_files() {
  git ls-files -z | while IFS= read -r -d '' f; do
    [ -f "$f" ] || continue
    case "$f" in
      *.sh|*.swift|*.py|*.js|*.mjs|*.cjs|*.ts) echo "$f" ;;
      *) head -c 64 "$f" 2>/dev/null | head -n 1 | grep -Eq '^#!.*(sh|bash|zsh)( |$)' && echo "$f" ;;
    esac
  done
}

declare -a listed_paths=() listed_limits=()
if [ -f "$LIST" ]; then
  while read -r path limit; do
    case "$path" in ''|'#'*) continue ;; esac
    listed_paths+=("$path")
    listed_limits+=("$limit")
  done < "$LIST"
fi

limit_of() {
  local i
  for i in "${!listed_paths[@]}"; do
    if [ "${listed_paths[$i]}" = "$1" ]; then echo "${listed_limits[$i]}"; return; fi
  done
}

new_list=""
while IFS= read -r f; do
  lines=$(wc -l < "$f" | tr -d ' ')
  limit=$(limit_of "$f")
  if [ -z "$limit" ]; then
    if [ "$lines" -gt "$CAP" ]; then
      grown=1
      fail "$f has $lines lines; a new or unlisted file may have at most $CAP. Split it."
    fi
  elif [ "$lines" -gt "$limit" ]; then
    grown=1
    fail "$f has $lines lines; its limit is $limit, and the limit only goes down. Make it shorter."
  elif [ "$lines" -le "$CAP" ]; then
    fail "$f has $lines lines, now within $CAP: remove it from $LIST."
  elif [ "$lines" -lt "$limit" ]; then
    fail "$f has $lines lines, under its limit of $limit: lower the limit to $lines in $LIST (or run $0 --update)."
  fi
  if [ -n "$limit" ] && [ "$lines" -gt "$CAP" ]; then
    keep=$(( lines < limit ? lines : limit ))
    new_list+="$f $keep"$'\n'
  fi
done < <(code_files)

for i in "${!listed_paths[@]}"; do
  [ -f "${listed_paths[$i]}" ] || fail "${listed_paths[$i]} is listed in $LIST but is not a tracked file: remove it from the list."
done

if [ "$update" -eq 1 ]; then
  {
    echo "# File, then its line limit. The limits only go down. New files may have at most $CAP lines."
    echo "# Lower a limit with .github/scripts/check-file-length.sh --update after you shorten a file."
    printf '%s' "$new_list" | sort
  } > "$LIST"
  echo "file-length: rewrote $LIST"
  exit "$grown"
fi

[ "$status" -eq 0 ] && echo "file-length: ok"
exit "$status"
