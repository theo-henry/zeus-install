#!/bin/bash
# Tests of the private Zeus app releases: app/release.sh, install-app.sh (install.sh --app-only), the
# app's self-update at launch, and the app update from the settings of a Zeus page. GitHub is simulated
# (app/test/sim/payload/gh): no repo, release, or tag is made, and nothing is downloaded. Each part uses its own
# temporary home folder; the real one is not used.
#
# Usage: app/test/update/run.sh [release] [globe] [install] [app] [upgrade] [settings] [button]   (default: the first six)
#   release   app/release.sh in a temporary copy of this repo. It builds the app for both architectures (slow).
#   globe     app/check-globe-sync.sh (the release check of the globe and the loader colour) with a stubbed gh.
#   install   install-app.sh on a simulated new Mac: the access check first, then the newest app release.
#   app       the app updates itself, starts its current version without access, and rolls back a failed update.
#   upgrade   install-app.sh on a Mac with an older app and user data: it updates the app (also an open app),
#             keeps every user data file, opens an app that is up to date, and puts the old app back when the
#             new app does not start.
#   settings  "Check for updates" and "Update now" of a chat page: the app updates while tabs are open and opens
#             the same tabs again (sessions resumed, project, name, unsent text), also after a roll back. The update
#             button of the title bar: background checks (wake, timer, after a launch without an answer), its pop-up,
#             Check for Updates…, "Update and Restart", and the update log.
#   button    only the cases of the update button (button, button-timer, button-failed) of the settings part.
#
# Time limits: each app case stops all its app copies after ZEUS_UPDATE_TEST_CASE_LIMIT seconds (default 300) and fails,
# and the whole test stops after ZEUS_UPDATE_TEST_LIMIT seconds (default 3600). ZEUS_UPDATE_TEST_TRACES=<folder>
# keeps the trace and the session records of each app case there.
# ZEUS_UPDATE_TEST_CASES="<case>..." runs only those cases of the settings part (settings, settings-current,
# settings-noaccess, settings-starting, settings-rollback, button, button-timer, button-failed).

# check runs its test, in single quotes, with eval; ShellCheck does not see the variables and calls in it.
# shellcheck disable=SC2016,SC2034,SC2119,SC2120
set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
REPO_DIR="$(dirname "$APP_DIR")"
SIM_DIR="$APP_DIR/test/sim"
BUNDLE_ID="io.github.theo-henry.zeus"
PARTS="${*:-release globe install app upgrade settings}"

# The real path (/private/var, not /var): the app copies that macOS starts run from it, and pgrep sees that path.
WORK="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/zeus-update-test.XXXXXX")" && pwd -P)"
# Test actions reach only the app copies that this test starts.
export ZEUS_APP_TEST_ID="update-$$"
# The app copies of this run keep their settings in a domain of their own, not in the settings of the user.
export ZEUS_APP_DEFAULTS_SUITE="io.github.theo-henry.zeus.test-$ZEUS_APP_TEST_ID"
PREFS_DOMAIN="$ZEUS_APP_DEFAULTS_SUITE"
# The app stays behind the windows of other apps and does not take the keyboard (debug builds).
export ZEUS_APP_TEST_BACKGROUND=1
# The app copies download no dictation model (a test that needs one serves its own and sets this to 0).
export ZEUS_APP_NO_MODEL_DOWNLOAD=1

FAILURES=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
# A failed check shows the end of the app's trace, so that a CI log tells what the app did.
fail() {
  printf '  \033[31mFAIL\033[0m %s\n' "$1"
  FAILURES=$((FAILURES + 1))
  if [ -n "${TRACE:-}" ] && [ -f "$TRACE" ]; then tail -n 25 "$TRACE" | sed 's/^/    | /'; fi
}
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

CASE_LIMIT="${ZEUS_UPDATE_TEST_CASE_LIMIT:-300}"
TOTAL_LIMIT="${ZEUS_UPDATE_TEST_LIMIT:-3600}"
TRACES="${ZEUS_UPDATE_TEST_TRACES:-}"
[ -n "$TRACES" ] && mkdir -p "$TRACES"
CASE_WATCHDOG=""
# stop_watchdog <pid>: stops a time limit and its sleep. A left sleep keeps the output of the test open, so a pipe
# after the test (run.sh | tee) would wait until the sleep ends.
# The time limit stops first, so that it does not go on to its action when its sleep ends.
stop_watchdog() {
  [ -n "$1" ] || return 0
  local sleeps
  sleeps="$(pgrep -P "$1" 2>/dev/null || true)"
  kill "$1" 2>/dev/null || true
  # shellcheck disable=SC2086
  [ -z "$sleeps" ] || kill $sleeps 2>/dev/null || true
}
# stop_copies <folder pattern>: stops the app copies there, also an app copy that does not quit.
stop_copies() {
  pkill -f "$1/Zeus.app/Contents/MacOS/Zeus" 2>/dev/null || true
  sleep 1
  pkill -9 -f "$1/Zeus.app/Contents/MacOS/Zeus" 2>/dev/null || true
}
cleanup() {
  stop_watchdog "$CASE_WATCHDOG"
  stop_watchdog "${TOTAL_WATCHDOG:-}"
  stop_copies "$WORK/.*"
  defaults delete "$PREFS_DOMAIN" >/dev/null 2>&1 || true
  # defaults delete can leave the empty settings file of the domain.
  rm -f "$HOME/Library/Preferences/$PREFS_DOMAIN.plist"
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
# The whole test never runs longer than TOTAL_LIMIT.
( sleep "$TOTAL_LIMIT" >/dev/null 2>&1; echo "  (the test took longer than ${TOTAL_LIMIT}s and stops)" >&2; kill -TERM $$ ) &
TOTAL_WATCHDOG=$!

wants() { case " $PARTS " in *" $1 "*) return 0 ;; esac; return 1; }

# Simulated releases: releases <state folder> <tag:draft:prerelease>... writes the answer of the releases API.
releases() {
  local state="$1" entry tag draft prerelease first=1
  shift
  mkdir -p "$state"
  {
    printf '['
    for entry in "$@"; do
      IFS=: read -r tag draft prerelease <<<"$entry"
      [ "$first" = 1 ] || printf ','
      first=0
      printf '{"tag_name":"%s","draft":%s,"prerelease":%s,"body":"notes"}' "$tag" "$draft" "$prerelease"
    done
    printf ']\n'
  } >"$state/releases.json"
}

DEV_APP=""
# make_app <version> <folder> [bundle id]: a copy of the development app with another version, signed again.
make_app() {
  rm -rf "$2/Zeus.app"
  mkdir -p "$2"
  ditto "$DEV_APP" "$2/Zeus.app"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $1" "$2/Zeus.app/Contents/Info.plist"
  if [ -n "${3:-}" ]; then /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $3" "$2/Zeus.app/Contents/Info.plist"; fi
  codesign --force --sign - "$2/Zeus.app" 2>/dev/null
}

# publish <state folder> <tag> <version of the app in the zip> [bundle id]: Zeus.zip and its checksum, as release.sh makes them.
publish() {
  local dir="$1/releases/$2" build="$WORK/build-$2-$3"
  make_app "$3" "$build" "${4:-}"
  mkdir -p "$dir"
  ditto -c -k --keepParent "$build/Zeus.app" "$dir/Zeus.zip"
  (cd "$dir" && shasum -a 256 Zeus.zip >Zeus.zip.sha256)
}

app_version() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Info.plist" 2>/dev/null; }

if wants install || wants app || wants upgrade || wants settings || wants button; then
  echo "Building the development app"
  DEV_APP="$("$APP_DIR/dev-bundle.sh" 2>/dev/null | tail -1)"
fi

# ---------------------------------------------------------------------------------------------------------
if wants release; then
  echo
  echo "Part 1: app/release.sh with a simulated GitHub"
  CLONE="$WORK/release/zeus-install"
  STATE="$WORK/release/state"
  BIN="$WORK/release/bin"
  mkdir -p "$CLONE" "$STATE" "$BIN"
  cp "$SIM_DIR/payload/gh" "$BIN/gh"
  touch "$STATE/gh-login"
  # A copy of this working tree, committed as main and pushed to a local origin.
  (cd "$REPO_DIR" && git ls-files -co --exclude-standard -z | xargs -0 tar -cf -) | tar -xf - -C "$CLONE"
  git -C "$CLONE" init -q -b main
  git -C "$CLONE" add -A
  git -C "$CLONE" -c user.name=test -c user.email=test@example.invalid commit -q -m "test release"
  git init -q --bare "$WORK/release/origin.git"
  git -C "$CLONE" remote add origin "$WORK/release/origin.git"
  git -C "$CLONE" push -q origin main
  releases "$STATE" "v4.0.0:false:false" "app-v1.9.0:false:false" "app-v1.10.0:false:false" "app-v1.11.0:true:false"
  release() { env PATH="$BIN:$PATH" ZEUS_SIM_STATE="$STATE" ZEUS_SKIP_GLOBE_CHECK=1 "$CLONE/app/release.sh" "$@" >"$WORK/release/out" 2>&1; }
  created() { grep -c '^release create' "$STATE/gh.log" 2>/dev/null || true; }

  touch "$CLONE/untracked-file"
  check "a working tree with changes is refused" '! release && grep -q "working tree has changes" "$WORK/release/out" && [ "$(created)" = 0 ]'
  rm "$CLONE/untracked-file"
  git -C "$CLONE" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m "not pushed"
  check "a commit that is not the newest main commit is refused" '! release && grep -q "not the newest commit of main" "$WORK/release/out" && [ "$(created)" = 0 ]'
  git -C "$CLONE" reset -q --hard origin/main
  check "a version that is not X.Y.Z is refused" '! release 1.2 && grep -q "must be X.Y.Z" "$WORK/release/out"'
  check "a version that is not higher than the newest app release is refused" '! release 1.9.5 && grep -q "not higher" "$WORK/release/out"'
  check "an existing release is refused (also a draft)" '! release 1.11.0 && grep -q "already exists" "$WORK/release/out"'
  check "a release is refused when zeus-editor cannot be checked (the simulated gh returns nothing for it)" \
    '! env PATH="$BIN:$PATH" ZEUS_SIM_STATE="$STATE" "$CLONE/app/release.sh" >"$WORK/release/out" 2>&1 && grep -q "from theo-henry/zeus-editor is empty" "$WORK/release/out"'
  check "nothing was released for the refused runs" '[ "$(created)" = 0 ]'

  echo "  (building the release app; this takes some minutes)"
  if release; then pass "release.sh builds and publishes"; else fail "release.sh builds and publishes"; sed 's/^/    /' "$WORK/release/out"; fi
  # app-v1.11.0 is a draft but its tag exists; the next free version after the newest one is 1.11.1.
  TAG="app-v1.11.1"
  check "the version is the newest app release plus 1 in the last number ($TAG)" 'grep -q "^release create $TAG " "$STATE/gh.log"'
  check "the release goes to the private zeus repo and is not marked as its latest release" \
    'grep "^release create" "$STATE/gh.log" | grep -q -- "-R theo-henry/zeus --title Zeus app 1.11.1 --latest=false"'
  check "the release has Zeus.zip and its SHA-256 checksum" \
    '(cd "$STATE/created/$TAG" && shasum -a 256 -c Zeus.zip.sha256 >/dev/null)'
  ditto -x -k "$STATE/created/$TAG/Zeus.zip" "$WORK/release/unpacked" 2>/dev/null || true
  check "the released app has the version, the bundle identifier, and a valid signature" \
    '[ "$(app_version "$WORK/release/unpacked/Zeus.app")" = 1.11.1 ] && codesign --verify --strict "$WORK/release/unpacked/Zeus.app" &&
     [ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$WORK/release/unpacked/Zeus.app/Contents/Info.plist")" = "$BUNDLE_ID" ]'
  check "the released app is for Apple silicon and Intel" \
    'lipo -archs "$WORK/release/unpacked/Zeus.app/Contents/MacOS/Zeus" | grep -q arm64 && lipo -archs "$WORK/release/unpacked/Zeus.app/Contents/MacOS/Zeus" | grep -q x86_64'
fi

# ---------------------------------------------------------------------------------------------------------
if wants globe; then
  echo
  echo "Part 1b: app/check-globe-sync.sh and release.sh with a stubbed gh"
  G="$WORK/globe"
  mkdir -p "$G/bin" "$G/editor" "$G/app/Resources" "$G/app/Sources/Zeus"
  # The stub answers "gh api ... repos/<repo>/contents/<path>?ref=main" with the file in $G/editor (a missing file fails).
  cat >"$G/bin/gh" <<'STUB'
#!/bin/bash
for a in "$@"; do last="$a"; done
file="$GLOBE_STUB_DIR/$(basename "${last%%\?*}")"
[ -f "$GLOBE_STUB_DIR/.unreadable" ] && exit 1
[ -f "$file" ] && cat "$file"
STUB
  chmod +x "$G/bin/gh"
  cp "$APP_DIR/check-globe-sync.sh" "$G/app/"
  cp "$APP_DIR/Resources/globe.js" "$G/app/Resources/"
  cp "$APP_DIR/Sources/Zeus/Loader.swift" "$APP_DIR/Sources/Zeus/StatusPage.swift" "$G/app/Sources/Zeus/"
  # The editor copy: another header comment and "export" before the function.
  { echo "// Another header comment."; echo "//"; awk 'body || !/^\/\// { body = 1; sub(/^function createZeusGlobe/, "export function createZeusGlobe"); print }' "$APP_DIR/Resources/globe.js"; } >"$G/editor/globe.js"
  printf ':root {\n  --ink-900: #0B2545;\n}\n' >"$G/editor/chat.css"
  guard() { env PATH="$G/bin:$PATH" GLOBE_STUB_DIR="$G/editor" "$G/app/check-globe-sync.sh" >"$G/out" 2>&1; }

  check "the editor copy has export and the app copy does not (the test data is valid)" \
    'grep -q "^export function createZeusGlobe" "$G/editor/globe.js" && ! grep -q "^export" "$G/app/Resources/globe.js"'
  check "the same globe and colour pass (another header comment, export, and a capital letter in the colour are ignored)" 'guard'
  cp "$G/editor/globe.js" "$G/editor/globe.ok"
  sed -i '' 's/createZeusGlobe/createZeusGlobeX/' "$G/editor/globe.js"
  check "a different globe is refused and the difference is shown" '! guard && grep -q "is not the same as" "$G/out" && grep -q "createZeusGlobeX" "$G/out"'
  cp "$G/editor/globe.ok" "$G/editor/globe.js"
  printf ':root {\n  --ink-900: #0b2546;\n}\n' >"$G/editor/chat.css"
  check "a different --ink-900 is refused for the loader and the status page" \
    '! guard && grep -q "Loader.swift (#0b2545)" "$G/out"'
  printf ':root {\n  --ink-900: #0b2545;\n}\n' >"$G/editor/chat.css"
  sed -i '' 's/--bg:#0b2545/--bg:#0b2546/' "$G/app/Sources/Zeus/StatusPage.swift"
  check "a different status page colour is refused" '! guard && grep -q "StatusPage.swift (#0b2546)" "$G/out"'
  cp "$APP_DIR/Sources/Zeus/StatusPage.swift" "$G/app/Sources/Zeus/"
  sed -i '' 's/0x45 \/ 255/0x46 \/ 255/' "$G/app/Sources/Zeus/Loader.swift"
  check "a different LoaderPage.background is refused" '! guard && grep -q "LoaderPage.background" "$G/out"'
  cp "$APP_DIR/Sources/Zeus/Loader.swift" "$G/app/Sources/Zeus/"
  touch "$G/editor/.unreadable"
  check "a zeus-editor that gh cannot read is refused" '! guard && grep -q "cannot read" "$G/out"'
  rm "$G/editor/.unreadable"
  check "the same files pass again" 'guard'
fi

# ---------------------------------------------------------------------------------------------------------
if wants install; then
  echo
  echo "Part 2: install-app.sh on a simulated new Mac"
  # new_mac <name>: Git and the GitHub login are there; Anaconda and the GitHub CLI install (simulated).
  new_mac() {
    SANDBOX="$WORK/$1/home"
    STATE="$WORK/$1/state"
    APPS="$WORK/$1/Applications"
    OUT="$WORK/$1/out"
    mkdir -p "$SANDBOX" "$STATE/clt-dir/usr/bin" "$APPS"
    ln -sf /usr/bin/git "$STATE/clt-dir/usr/bin/git"
    touch "$STATE/clt" "$STATE/gh-login"
  }
  install_app() {
    env HOME="$SANDBOX" PATH="$SIM_DIR/stubs:/usr/bin:/bin:/usr/sbin:/sbin" \
      ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" ZEUS_SIM_INSTALLER="$REPO_DIR/install.sh" \
      ZEUS_INSTALL_SYSTEM_CONDA_DIRS="" ZEUS_INSTALL_ACCEPT_ANACONDA_LICENSE=yes \
      ZEUS_INSTALL_URL="file://$REPO_DIR/install.sh" ZEUS_APP_DIR="$APPS" ZEUS_APP_NO_OPEN=1 "$@" \
      bash "$REPO_DIR/install-app.sh" >"$OUT" 2>&1
  }
  downloads() { grep -c 'releases\|release download' "$STATE/gh.log" 2>/dev/null || true; }
  ALL_RELEASES=("v5.0.0:false:false" "app-v1.0.0:false:false" "app-v1.9.0:false:false" "app-v1.10.0:false:false"
    "app-v1.11.0:false:true" "app-v1.12.0:true:false" "app-v2.0.0-beta:false:false")

  new_mac install-noaccess
  releases "$STATE" "${ALL_RELEASES[@]}"
  publish "$STATE" app-v1.10.0 1.10.0
  check "without access to one private repo, install-app.sh stops" '! install_app ZEUS_SIM_NO_ACCESS=theo-henry/celonis-pql'
  check "it names the missing repo" 'grep -q "has no access to all the private Zeus repos" "$OUT" && grep -q "theo-henry/celonis-pql" "$OUT"'
  check "it does not look for or download the app" '[ "$(downloads)" = 0 ] && [ ! -e "$APPS/Zeus.app" ]'

  new_mac install-ok
  releases "$STATE" "${ALL_RELEASES[@]}"
  publish "$STATE" app-v1.10.0 1.10.0
  check "with access, install-app.sh installs the Zeus app" 'install_app'
  check "it runs the GitHub login and the access check first" \
    'grep -n "4/6 GitHub login\|5/6 Access to the Zeus repos\|6/6 Zeus app" "$OUT" | cut -d: -f2- | tr "\n" "|" | grep -q "4/6.*5/6.*6/6"'
  check "it downloads the newest app release from the private zeus repo (not drafts, pre-releases, or other tags)" \
    'grep -q "^release download app-v1.10.0 -R theo-henry/zeus" "$STATE/gh.log"'
  check "the installed app is version 1.10.0 with a valid signature" \
    '[ "$(app_version "$APPS/Zeus.app")" = 1.10.0 ] && codesign --verify --strict "$APPS/Zeus.app"'
  check "it tells the user that the app opens and updates itself" 'grep -q "The Zeus app is installed." "$OUT" && grep -q "updates itself" "$OUT"'
  check "it installs nothing after step 5 that the app does in its setup window" '[ ! -d "$SANDBOX/.local/node" ] && [ ! -d "$SANDBOX/Code/zeus" ]'

  new_mac install-badsum
  releases "$STATE" "app-v1.10.0:false:false"
  publish "$STATE" app-v1.10.0 1.10.0
  echo "0000  Zeus.zip" >"$STATE/releases/app-v1.10.0/Zeus.zip.sha256"
  check "a download with a wrong checksum stops the install" '! install_app && grep -q "checksum mismatch" "$OUT" && [ ! -e "$APPS/Zeus.app" ]'

  new_mac install-badversion
  releases "$STATE" "app-v1.10.0:false:false"
  publish "$STATE" app-v1.10.0 1.9.0
  check "a download with another version than its tag stops the install" '! install_app && grep -q "is not Zeus 1.10.0" "$OUT" && [ ! -e "$APPS/Zeus.app" ]'

  new_mac install-norelease
  releases "$STATE" "v5.0.0:false:false"
  check "without an app release, the install stops with a clear message" '! install_app && grep -q "No Zeus app release was found" "$OUT"'
fi

# ---------------------------------------------------------------------------------------------------------
if wants app || wants upgrade || wants settings || wants button; then
  BIN="$WORK/bin"
  mkdir -p "$BIN"
  cat >"$WORK/act.swift" <<'SWIFT'
import Foundation
let testID = ProcessInfo.processInfo.environment["ZEUS_APP_TEST_ID"].map { "." + $0 } ?? ""
DistributedNotificationCenter.default().postNotificationName(Notification.Name("io.github.theo-henry.zeus.test" + testID),
    object: CommandLine.arguments[1], userInfo: nil, deliverImmediately: true)
SWIFT
  swiftc -O -o "$BIN/act" "$WORK/act.swift" 2>/dev/null
  # The windows of a process, on all levels (a pop-up has its own window): "<id> <layer>".
  cat >"$WORK/windows.swift" <<'SWIFT'
import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
let pid = Int(CommandLine.arguments[1]) ?? -1
for w in list where (w[kCGWindowOwnerPID as String] as? Int) == pid {
    print(w[kCGWindowNumber as String] ?? 0, w[kCGWindowLayer as String] ?? 0)
}
SWIFT
  swiftc -O -o "$BIN/windows" "$WORK/windows.swift" 2>/dev/null
  # shot <name>: with ZEUS_UPDATE_TEST_SHOTS=<folder>, a screenshot of each window of the app (the chat window, and a
  # pop-up that shows) as <name>-<n>.png. It needs Screen Recording permission; a failed capture is not a failed check.
  shot() {
    [ -n "${ZEUS_UPDATE_TEST_SHOTS:-}" ] || return 0
    mkdir -p "$ZEUS_UPDATE_TEST_SHOTS"
    sleep 0.8
    local n=0 id layer
    while read -r id layer; do
      n=$((n + 1))
      screencapture -x -o -l "$id" "$ZEUS_UPDATE_TEST_SHOTS/$1-$n-layer$layer.png" 2>/dev/null || echo "    (screenshot $1 not saved)"
    done < <("$BIN/windows" "$APP_PID")
    return 0
  }

  # app_case <name> <installed version>: the app in a simulated Applications folder, with a simulated GitHub CLI.
  app_case() {
    NAME="$1"
    SANDBOX="$WORK/$1/home"
    STATE="$WORK/$1/state"
    APPS="$WORK/$1/Applications"
    TRACE="$WORK/$1/trace.log"
    SUPPORT="$SANDBOX/Library/Application Support/Zeus"
    mkdir -p "$SANDBOX/.local/bin" "$STATE" "$SUPPORT"
    # Each case stops all its app copies after CASE_LIMIT seconds; quit_all then reports the case as failed.
    stop_watchdog "$CASE_WATCHDOG"
    ( sleep "$CASE_LIMIT" >/dev/null 2>&1; touch "$WORK/$1/timed-out"; stop_copies "$APPS" ) &
    CASE_WATCHDOG=$!
    printf 'export PATH="%s:/usr/bin:/bin:/usr/sbin:/sbin"\n' "$SIM_DIR/stubs" >"$SANDBOX/.zprofile"
    cp "$SIM_DIR/payload/gh" "$SANDBOX/.local/bin/gh"
    touch "$STATE/gh-login"
    echo "user state" >"$SUPPORT/user-state"
    make_app "$2" "$APPS"
    defaults delete "$PREFS_DOMAIN" >/dev/null 2>&1 || true
    defaults write "$PREFS_DOMAIN" showMenuBar -bool false
  }
  launch() {
    env HOME="$SANDBOX" SHELL=/bin/zsh ZEUS_APP_TRACE="$TRACE" ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" \
      ZEUS_SIM_INSTALLER="$REPO_DIR/install.sh" ZEUS_INSTALL_SYSTEM_CONDA_DIRS="" "$@" \
      "$APPS/Zeus.app/Contents/MacOS/Zeus" >"$WORK/$NAME/app.out" 2>&1 &
    APP_PID=$!
  }
  wait_for() {
    local pattern="$1" limit="${2:-60}" waited=0
    until grep -q -- "$pattern" "$TRACE" 2>/dev/null; do
      sleep 0.5
      waited=$((waited + 1))
      if [ "$waited" -ge $((limit * 2)) ]; then echo "    (timed out waiting for: $pattern)"; return 1; fi
    done
  }
  copies() { pgrep -f "$APPS/Zeus.app/Contents/MacOS/Zeus" | wc -l | tr -d ' '; }
  # Quits every copy of this case's app.
  quit_all() {
    "$BIN/act" quit
    local waited=0
    while [ "$(copies)" != 0 ] && [ "$waited" -lt 120 ]; do sleep 0.5; waited=$((waited + 1)); done
    if [ "$(copies)" = 0 ]; then pass "the app quits"; else fail "the app quits"; stop_copies "$APPS"; fi
    if [ -e "$WORK/$NAME/timed-out" ]; then fail "the case $NAME ends within ${CASE_LIMIT}s"; fi
    stop_watchdog "$CASE_WATCHDOG"
    CASE_WATCHDOG=""
    if [ -n "$TRACES" ]; then
      cp "$TRACE" "$TRACES/$NAME.trace" 2>/dev/null || true
      cp "$STATE/sessions" "$TRACES/$NAME.sessions" 2>/dev/null || true
    fi
  }
  work_folder() { sed -n 's/.*update: downloading [^ ]* to //p' "$TRACE" | head -1; }
  # The old copy stops the new copy and removes the update files; under load this takes some time.
  # After a roll back, update.json only marks the roll back while the old copy runs (stage rolledBack of UpdateHandoff).
  rollback_cleaned() {
    [ "$(copies)" = 1 ] && [ ! -e "$(work_folder)" ] &&
      { [ ! -e "$SUPPORT/update.json" ] || grep -q '"rolledBack":true' "$SUPPORT/update.json"; }
  }
  # A late start of the new copy after the roll back (macOS can start it late under load): it quits at once and
  # does not update again. The old copy keeps the roll back mark for UpdateHandoff.lateStartWindow (120 s) only, so the
  # check starts the late copy as soon as the mark is written, and gives it 90 s to start and quit under load.
  rollback_marked() { grep -q '"rolledBack":true' "$SUPPORT/update.json" 2>/dev/null; }
  late_copy_quits() {
    local before late_pid waited=0
    wait_until rollback_marked 60 || return 1
    before="$(grep -c "update: current=" "$TRACE" || true)"
    env HOME="$SANDBOX" SHELL=/bin/zsh ZEUS_APP_TRACE="$TRACE" ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" \
      ZEUS_APP_TEST_NO_CONFIRM=1 "$APPS/Zeus.app/Contents/MacOS/Zeus" >"$WORK/$NAME/late.out" 2>&1 &
    late_pid=$!
    while kill -0 "$late_pid" 2>/dev/null && [ "$waited" -lt 180 ]; do sleep 0.5; waited=$((waited + 1)); done
    if kill -0 "$late_pid" 2>/dev/null; then kill -9 "$late_pid"; return 1; fi
    grep -q "update: a late copy of the rolled back update to 1.1.0 quits" "$TRACE" &&
      [ "$(grep -c "update: current=" "$TRACE" || true)" = "$before" ] && [ "$(copies)" = 1 ]
  }
  # wait_until <command> [seconds]: waits until the command succeeds.
  wait_until() {
    local waited=0 limit="${2:-60}"
    until "$1"; do
      sleep 0.5
      waited=$((waited + 1))
      if [ "$waited" -ge $((limit * 2)) ]; then echo "    (timed out waiting for: $1)"; return 1; fi
    done
  }
fi

if wants app; then
  echo
  echo "Part 3: the app updates itself at launch"

  app_case update 1.0.0
  releases "$STATE" "v5.0.0:false:false" "app-v1.0.0:false:false" "app-v1.1.0:false:false" "app-v1.2.0:true:false"
  publish "$STATE" app-v1.1.0 1.1.0
  launch
  check "the app finds the newer release at launch" 'wait_for "update: current=1.0.0 newest=1.1.0" 60'
  check "it shows the loading screen during the check" 'wait_for "update window: checking" 60'
  check "the loading screen shows the download" 'wait_for "update window: downloading 1.1.0" 120'
  check "the new copy starts and confirms the update" 'wait_for "update: confirmed 1.0.0 -> 1.1.0" 120'
  check "the old copy finishes the update and quits" 'wait_for "update: done 1.0.0 -> 1.1.0" 120 && sleep 1 && ! kill -0 "$APP_PID" 2>/dev/null'
  check "the app in Applications is now version 1.1.0 with a valid signature" \
    '[ "$(app_version "$APPS/Zeus.app")" = 1.1.0 ] && codesign --verify --strict "$APPS/Zeus.app"'
  check "the new copy runs version 1.1.0 and opens the setup window" 'grep -q "launched: version=1.1.0" "$TRACE" && wait_for "setup ended: check=true" 60'
  check "the new copy does not check again" '[ "$(grep -c "update: current=" "$TRACE")" = 1 ]'
  check "the old copy and the update files are removed" \
    '[ -n "$(work_folder)" ] && [ ! -e "$(work_folder)" ] && [ ! -e "$SUPPORT/update.json" ]'
  check "the user state is unchanged" \
    '[ "$(cat "$SUPPORT/user-state")" = "user state" ] && [ "$(defaults read "$PREFS_DOMAIN" showMenuBar)" = 0 ]'
  check "one copy of the app runs" '[ "$(copies)" = 1 ]'
  quit_all

  app_case current 1.1.0
  releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
  launch
  check "an app that is up to date starts at once" 'wait_for "update: none (up to date)" 60 && wait_for "setup ended: check=true" 60'
  check "it downloads nothing" '! grep -q "release download" "$STATE/gh.log" && ! grep -q "update window: downloading" "$TRACE"'
  quit_all

  app_case noaccess 1.0.0
  releases "$STATE" "app-v1.1.0:false:false"
  publish "$STATE" app-v1.1.0 1.1.0
  launch ZEUS_SIM_NO_ACCESS=theo-henry/zeus
  check "without access (or offline), the app starts its current version" \
    'wait_for "update: none (no release list" 60 && wait_for "setup ended: check=true" 60 && [ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ]'
  check "it shows no download and no message" '! grep -q "update window: downloading" "$TRACE" && ! grep -qi "alert\|failed" "$TRACE"'
  quit_all

  app_case badsum 1.0.0
  releases "$STATE" "app-v1.1.0:false:false"
  publish "$STATE" app-v1.1.0 1.1.0
  echo "0000  Zeus.zip" >"$STATE/releases/app-v1.1.0/Zeus.zip.sha256"
  launch
  check "a download with a wrong checksum is not installed" \
    'wait_for "update: none (failed: checksum mismatch)" 60 && [ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ]'
  check "the app then starts its current version" 'wait_for "setup ended: check=true" 60'
  check "the update files are removed" '[ -n "$(work_folder)" ] && [ ! -e "$(work_folder)" ]'
  quit_all

  app_case badid 1.0.0
  releases "$STATE" "app-v1.1.0:false:false"
  publish "$STATE" app-v1.1.0 1.1.0 com.example.other
  launch
  check "a download with another bundle identifier is not installed" \
    'wait_for "update: none (failed: not Zeus 1.1.0)" 60 && [ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ]'
  quit_all

  app_case rollback 1.0.0
  releases "$STATE" "app-v1.1.0:false:false"
  publish "$STATE" app-v1.1.0 1.1.0
  launch ZEUS_APP_TEST_NO_CONFIRM=1
  check "when the new copy does not confirm, the old copy is put back" 'wait_for "update: rolled back to 1.0.0" 120'
  check "the app in Applications is version 1.0.0 again" \
    '[ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ] && codesign --verify --strict "$APPS/Zeus.app"'
  check "a late start of the new copy quits at once and does not update again" 'late_copy_quits'
  check "the old copy continues and opens the setup window" 'wait_for "setup ended: check=true" 60 && kill -0 "$APP_PID" 2>/dev/null'
  check "the new copy was stopped and the update files are removed" \
    'wait_until rollback_cleaned 90'
  quit_all

  # The old copy stopped before its timer removed the roll back mark, and another process got its process ID later.
  app_case stale-mark 1.0.0
  releases "$STATE" "app-v1.0.0:false:false"
  sleep 600 &
  REUSED_PID=$!
  printf '{"from":"1.0.0","to":"1.1.0","appPath":"%s","backupPath":"%s","workPath":"%s","waitingPID":%s,"confirmed":false,"rolledBack":true}' \
    "$APPS/Zeus.app" "$WORK/stale-mark/gone/Zeus.app" "$WORK/stale-mark/gone" "$REUSED_PID" >"$SUPPORT/update.json"
  touch -t "$(date -v-10M +%Y%m%d%H%M.%S)" "$SUPPORT/update.json"
  launch
  check "an ended roll back mark with a reused process ID does not stop the app" \
    'wait_for "setup ended: check=true" 60 && ! grep -q "update: a late copy" "$TRACE" && kill -0 "$APP_PID" 2>/dev/null'
  check "the ended mark is removed" '[ ! -e "$SUPPORT/update.json" ]'
  kill "$REUSED_PID" 2>/dev/null || true
  quit_all
fi

# ---------------------------------------------------------------------------------------------------------
if wants upgrade; then
  echo
  echo "Part 4: install-app.sh on a Mac with an older Zeus app and user data"
  # upgrade_case <name> <installed version>: the app in a simulated Applications folder, a home folder with
  # user data, and a simulated GitHub CLI. Git and the GitHub login are there; Anaconda installs (simulated).
  upgrade_case() {
    NAME="$1"
    SANDBOX="$WORK/$1/home"
    STATE="$WORK/$1/state"
    APPS="$WORK/$1/Applications"
    TRACE="$WORK/$1/trace.log"
    OUT="$WORK/$1/out"
    TEMP="$WORK/$1/tmp"
    SUPPORT="$SANDBOX/Library/Application Support/Zeus"
    mkdir -p "$SANDBOX/.local/bin" "$STATE/clt-dir/usr/bin" "$APPS" "$TEMP"
    ln -sf /usr/bin/git "$STATE/clt-dir/usr/bin/git"
    touch "$STATE/clt" "$STATE/gh-login"
    printf 'export PATH="%s:/usr/bin:/bin:/usr/sbin:/sbin"\n' "$SIM_DIR/stubs" >"$SANDBOX/.zprofile"
    cp "$SIM_DIR/payload/gh" "$SANDBOX/.local/bin/gh"
    # The user data: the Zeus folder and its client projects, the Zeus settings and app state, the Claude chats
    # and plugin data, and the saved window state.
    local zeus="$SANDBOX/Code/zeus" claude="$SANDBOX/.claude" saved="$SANDBOX/Library/Saved Application State/$BUNDLE_ID.savedState"
    mkdir -p "$zeus/.git" "$zeus/clients/acme/inbox" "$SUPPORT" "$claude/projects/-Users-sim-Code-zeus" \
      "$claude/plugins/data/zeus-editor" "$saved"
    echo "ref: refs/heads/main" >"$zeus/.git/HEAD"
    printf '# Acme\nOpen points for the next workshop.\n' >"$zeus/clients/acme/notes.md"
    head -c 4096 /dev/urandom >"$zeus/clients/acme/inbox/export.bin"
    printf '{"version": 1, "shortcuts": {"app.toggleTerminal": "Shift+Cmd+J"}}\n' >"$SUPPORT/settings.json"
    echo "user state" >"$SUPPORT/user-state"
    printf '{"type":"user","message":"Unsent idea: compare the Q3 throughput"}\n' >"$claude/projects/-Users-sim-Code-zeus/chat.jsonl"
    printf '{"enabledPlugins": {"zeus-editor@zeus-editor": true}}\n' >"$claude/settings.json"
    printf '{"tabs": 3}\n' >"$claude/plugins/data/zeus-editor/state.json"
    head -c 1024 /dev/urandom >"$saved/windows.plist"
    make_app "$2" "$APPS"
    defaults delete "$PREFS_DOMAIN" >/dev/null 2>&1 || true
    defaults write "$PREFS_DOMAIN" showMenuBar -bool false
    # Each case stops all its app copies after CASE_LIMIT seconds; quit_opened then reports the case as failed.
    stop_watchdog "$CASE_WATCHDOG"
    ( sleep "$CASE_LIMIT" >/dev/null 2>&1; touch "$WORK/$1/timed-out"; stop_copies "$APPS" ) &
    CASE_WATCHDOG=$!
  }
  # A checksum of every user data file, with its path. The files that the app itself writes at each start are not user
  # data: the update files (also the record of the last update check), and the automation tick's state and lock (written at each tick, also with no rules).
  user_data() {
    (cd "$SANDBOX" && find Code .claude "Library/Application Support/Zeus" "Library/Saved Application State" -type f \
      ! -name update.json ! -name update.lock ! -name update-check.json ! -name automation-state.json ! -name automations.lock -print0 |
      sort -z | xargs -0 shasum -a 256)
  }
  # same_user_data: the user data is the same as $BEFORE; else it shows the files that changed.
  same_user_data() {
    local now
    now="$(user_data)"
    [ -n "$BEFORE" ] && [ "$now" = "$BEFORE" ] && return 0
    echo "    the user data files that changed (- before, + now):"
    diff <(printf '%s\n' "$BEFORE") <(printf '%s\n' "$now") | grep '^[<>]' | sed 's/^</    -/; s/^>/    +/' || true
    return 1
  }
  # The one-line install, stopped after 5 minutes. The app that it opens gets the test environment.
  install_line() {
    env HOME="$SANDBOX" SHELL=/bin/zsh TMPDIR="$TEMP" PATH="$SIM_DIR/stubs:/usr/bin:/bin:/usr/sbin:/sbin" \
      ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" ZEUS_SIM_INSTALLER="$REPO_DIR/install.sh" \
      ZEUS_INSTALL_SYSTEM_CONDA_DIRS="" ZEUS_INSTALL_ACCEPT_ANACONDA_LICENSE=yes ZEUS_APP_TRACE="$TRACE" \
      ZEUS_INSTALL_URL="file://$REPO_DIR/install.sh" ZEUS_APP_DIR="$APPS" \
      ZEUS_APP_OPEN_ENV="HOME SHELL ZEUS_APP_TRACE ZEUS_APP_TEST_ID ZEUS_APP_DEFAULTS_SUITE ZEUS_APP_TEST_BACKGROUND ZEUS_SIM_STATE ZEUS_SIM_PAYLOAD ZEUS_SIM_INSTALLER ZEUS_INSTALL_SYSTEM_CONDA_DIRS ZEUS_APP_NO_UPDATE ZEUS_APP_TEST_NO_CONFIRM ZEUS_APP_NO_MODEL_DOWNLOAD" \
      "$@" bash "$REPO_DIR/install-app.sh" >"$OUT" 2>&1 &
    local pid=$! status=0 waited=0
    while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 600 ]; do sleep 0.5; waited=$((waited + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      echo "    (the install line did not end in 5 minutes)"
      pkill -P "$pid" 2>/dev/null || true
      kill "$pid" 2>/dev/null || true
    fi
    wait "$pid" || status=$?
    return "$status"
  }
  # ended <pid> [seconds]: waits until the process has ended (a process that ended but was not waited for counts).
  ended() {
    local waited=0 limit="${2:-10}"
    while ps -o stat= -p "$1" 2>/dev/null | grep -qv Z; do
      [ "$waited" -lt $((limit * 2)) ] || return 1
      sleep 0.5
      waited=$((waited + 1))
    done
  }
  # The inode of the app binary: a move keeps it, so the same inode is the same app bundle.
  app_inode() { stat -f %i "$APPS/Zeus.app/Contents/MacOS/Zeus" 2>/dev/null; }
  # Quits every copy of this case's app with the quit of the install line (quit_zeus_app in install.sh).
  # The test actions (act) do not reach every copy that macOS opens with "open".
  quit_opened() {
    # shellcheck source=install.sh
    if (export ZEUS_INSTALL_SOURCED=1 && source "$REPO_DIR/install.sh" && quit_zeus_app "$APPS") >/dev/null; then
      pass "the app quits"
    else
      fail "the app quits"
      stop_copies "$APPS"
    fi
    if [ -e "$WORK/$NAME/timed-out" ]; then fail "the case $NAME ends within ${CASE_LIMIT}s"; fi
    stop_watchdog "$CASE_WATCHDOG"
    CASE_WATCHDOG=""
  }
  # No old copy and no update.json are left.
  # The removal ends a little after the app's own confirmation or the end of the install line; under load this can
  # take much longer, so wait up to 90 s.
  settled() { local waited=0; until "$@"; do sleep 0.5; waited=$((waited + 1)); [ "$waited" -lt 180 ] || return 1; done; }
  no_update_files() { settled no_update_files_now; }
  no_update_files_now() { [ ! -e "$SUPPORT/update.json" ] && [ -z "$(ls -A "$TEMP" 2>/dev/null)" ]; }
  # After a roll back, the old app keeps update.json with "rolledBack" for 120 s on purpose (UpdateHandoff.lateStartWindow).
  # No old copy is left, and update.json is absent or only that mark.
  no_update_files_after_rollback() { settled no_update_files_after_rollback_now; }
  no_update_files_after_rollback_now() {
    [ -z "$(ls -A "$TEMP" 2>/dev/null)" ] && { [ ! -e "$SUPPORT/update.json" ] || grep -q '"rolledBack":true' "$SUPPORT/update.json"; }
  }

  upgrade_case upgrade 1.0.0
  releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
  publish "$STATE" app-v1.1.0 1.1.0
  # The installed app is open. Like versions 0.1.0 to 0.1.2, it does not update itself.
  launch ZEUS_APP_NO_UPDATE=1
  OLD_PID="$APP_PID"
  wait_for "setup ended: check=true" 60 || true
  BEFORE="$(user_data)"
  check "with an older app installed and open, the install line ends without an error" 'install_line'
  check "it shows the installed and the newest version" \
    'grep -q "is version 1.0.0; the newest version is 1.1.0" "$OUT" && grep -q "The Zeus app is updated from 1.0.0 to 1.1.0." "$OUT"'
  check "it says that the projects, chats, and settings did not change" 'grep -q "Your projects, chats, and settings did not change." "$OUT"'
  check "the open app closes with its own quit (not killed)" \
    'ended "$OLD_PID" 10 && old_status=0 && { wait "$OLD_PID" || old_status=$?; } && [ "$old_status" = 0 ]'
  check "the new app starts and confirms its start" 'wait_for "update: confirmed 1.0.0 -> 1.1.0" 10 && grep -q "launched: version=1.1.0" "$TRACE"'
  check "the app in Applications is version 1.1.0 with a valid signature" \
    '[ "$(app_version "$APPS/Zeus.app")" = 1.1.0 ] && codesign --verify --strict "$APPS/Zeus.app"'
  check "the old app and update.json are removed after the confirmation" 'no_update_files'
  check "every user data file is unchanged" 'same_user_data'
  check "the app preferences are unchanged" '[ "$(defaults read "$PREFS_DOMAIN" showMenuBar)" = 0 ]'
  check "one copy of the app runs" '[ "$(copies)" = 1 ]'
  quit_opened

  upgrade_case current 1.1.0
  releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
  publish "$STATE" app-v1.1.0 1.1.0
  BEFORE="$(user_data)"
  INODE="$(app_inode)"
  check "with the newest app installed, the install line ends without an error" 'install_line'
  check "it says that the app is already the newest version" 'grep -q "The Zeus app is already the newest version (1.1.0)." "$OUT"'
  check "it downloads nothing and keeps the installed app" '! grep -q "release download" "$STATE/gh.log" && [ "$(app_inode)" = "$INODE" ]'
  check "it opens the app" 'wait_for "launched: version=1.1.0" 60'
  check "every user data file is unchanged" 'same_user_data'
  quit_opened

  upgrade_case rollback 1.0.0
  releases "$STATE" "app-v1.1.0:false:false"
  # A new app that stops at once.
  make_app 1.1.0 "$WORK/rollback/build"
  printf 'int main(void) { return 1; }\n' | xcrun clang -x c -o "$WORK/rollback/build/Zeus.app/Contents/MacOS/Zeus" -
  codesign --force --sign - "$WORK/rollback/build/Zeus.app" 2>/dev/null
  mkdir -p "$STATE/releases/app-v1.1.0"
  ditto -c -k --keepParent "$WORK/rollback/build/Zeus.app" "$STATE/releases/app-v1.1.0/Zeus.zip"
  (cd "$STATE/releases/app-v1.1.0" && shasum -a 256 Zeus.zip >Zeus.zip.sha256)
  BEFORE="$(user_data)"
  INODE="$(app_inode)"
  check "when the new app does not start, the install line stops with an error" '! install_line ZEUS_APP_NO_UPDATE=1'
  check "it says that the old app is back" 'grep -q "The Zeus app 1.1.0 did not start, so your Zeus app 1.0.0 is back." "$OUT"'
  check "the app in Applications is the old app again (version 1.0.0, same bundle, valid signature)" \
    '[ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ] && [ "$(app_inode)" = "$INODE" ] && codesign --verify --strict "$APPS/Zeus.app"'
  check "no old copy is left, and update.json is absent or only the roll back mark" 'no_update_files_after_rollback'
  check "it opens the old app" 'wait_for "launched: version=1.0.0" 60'
  check "every user data file is unchanged" 'same_user_data'
  quit_opened

  upgrade_case noconfirm 1.0.0
  releases "$STATE" "app-v1.1.0:false:false"
  publish "$STATE" app-v1.1.0 1.1.0
  BEFORE="$(user_data)"
  INODE="$(app_inode)"
  echo "  (the new app starts but does not confirm; the install line waits 60 s)"
  check "when the new app runs but does not confirm its start, the install line stops with an error" \
    '! install_line ZEUS_APP_NO_UPDATE=1 ZEUS_APP_TEST_NO_CONFIRM=1'
  check "the new app started without a confirmation" 'grep -q "launched: version=1.1.0" "$TRACE" && grep -q "update: not confirmed (test)" "$TRACE"'
  check "it says that the old app is back" 'grep -q "The Zeus app 1.1.0 did not start, so your Zeus app 1.0.0 is back." "$OUT"'
  check "the app in Applications is the old app again (version 1.0.0, same bundle, valid signature)" \
    '[ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ] && [ "$(app_inode)" = "$INODE" ] && codesign --verify --strict "$APPS/Zeus.app"'
  check "no old copy is left, and update.json is absent or only the roll back mark" 'no_update_files_after_rollback'
  check "the new app is stopped and the old app opens" 'wait_for "launched: version=1.0.0" 60 && [ "$(copies)" = 1 ]'
  check "every user data file is unchanged" 'same_user_data'
  quit_opened
fi

# ---------------------------------------------------------------------------------------------------------
if wants settings || wants button; then
  echo
  echo "Part 5: the update from the settings of a Zeus page and from the update button"
  REAL_NODE="$(command -v node)"
  # wanted_case <name>: ZEUS_UPDATE_TEST_CASES (case names, separated by spaces) runs only those cases of this part.
  # The part "button" alone runs only the cases of the update button.
  wanted_case() {
    if ! wants settings; then case "$1" in button*) ;; *) return 1 ;; esac; fi
    [ -z "${ZEUS_UPDATE_TEST_CASES:-}" ] || case " $ZEUS_UPDATE_TEST_CASES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
  }
  # chat_case <name> <installed version>: an app case after the Zeus setup, with a simulated zeus that serves a chat page.
  chat_case() {
    app_case "$1" "$2"
    mkdir -p "$SANDBOX/Code/zeus"
    printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$REAL_NODE" "$SIM_DIR/payload/zeus.mjs" >"$SANDBOX/.local/bin/zeus"
    chmod +x "$SANDBOX/.local/bin/zeus"
    defaults write "$PREFS_DOMAIN" setupDone -bool true
  }
  act() { "$BIN/act" "$1"; }
  # wait_count <trace pattern> <count> [seconds]
  wait_count() {
    local pattern="$1" count="$2" limit="${3:-60}" waited=0 found
    while found="$(grep -c -- "$pattern" "$TRACE" 2>/dev/null || true)"; [ "${found:-0}" -lt "$count" ]; do
      sleep 0.5
      waited=$((waited + 1))
      if [ "$waited" -ge $((limit * 2)) ]; then echo "    (timed out waiting for $count x: $pattern)"; return 1; fi
    done
  }
  # update_page_has <text>...: the chat page of the last tab writes its last update event into the trace, and it has each text.
  # page_has <text>: the page has window.zeusApp.update with this text.
  page_has() {
    local before
    before="$(grep -c "update page: " "$TRACE" || true)"
    act test-update-page
    wait_count "update page: " $((before + 1)) 10 >/dev/null && grep "update page: " "$TRACE" | tail -1 | grep -qF -- "$1"
  }
  update_page_has() {
    local before line text
    before="$(grep -c "update page: " "$TRACE" || true)"
    act test-update-page
    wait_count "update page: " $((before + 1)) 10 >/dev/null || return 1
    line="$(grep "update page: " "$TRACE" | tail -1 | sed 's/.*"events":\[//; s/.*},{//')"
    for text in "$@"; do printf '%s' "$line" | grep -qF -- "$text" || { echo "    (no $text in: $line)"; return 1; }; done
  }
  # Like update_page_has, but the texts may be in any event that the page got (not only the last one).
  update_events_have() {
    local before line text
    before="$(grep -c "update page: " "$TRACE" || true)"
    act test-update-page
    wait_count "update page: " $((before + 1)) 10 >/dev/null || return 1
    line="$(grep "update page: " "$TRACE" | tail -1)"
    for text in "$@"; do printf '%s' "$line" | grep -qF -- "$text" || { echo "    (no $text in: $line)"; return 1; }; done
  }
  # Tabs with unsent text make the quit ask first; a quit of macOS (log out) asks nothing.
  quit_chats() {
    local waited=0
    act quit
    while [ "$(copies)" != 0 ] && ! grep -q "quit deferred" "$TRACE" && [ "$waited" -lt 40 ]; do sleep 0.5; waited=$((waited + 1)); done
    if grep -q "quit deferred" "$TRACE"; then act test-power-off; fi
    quit_all
  }
  sessions_with() { grep -c " $1 " "$STATE/sessions" 2>/dev/null || true; }
  # The session ids that the first copy's sessions had, in the order they started.
  first_ids() { grep " session " "$STATE/sessions" | head -"$1" | awk '{print $3}' | sort | tr '\n' ' '; }
  resumed_ids() { grep " resume " "$STATE/sessions" | awk '{print $3}' | sort | tr '\n' ' '; }
  three_stopped() { [ "$(sessions_with stop)" = 3 ]; }
  # The text came in as terminal input of a resumed session, without Enter.
  resumed_terminal_has() {
    local pid
    while read -r pid; do
      grep -q "^$pid input $(printf %s "$1" | xxd -p)$" "$STATE/sessions" && return 0
    done < <(awk '/ resume /{print $1}' "$STATE/sessions")
    return 1
  }
  # Three tabs: Solvias with the tab name "Solvias QA"; unsent text in the message box; a busy turn, an open
  # terminal, and unsent text in the terminal.
  three_tabs() {
    wait_count "state: running" 1 60 && wait_count "hand-over" 1 30 || return 1
    act test-pick-project:Solvias
    act test-rename-open
    act "test-rename-save:Solvias QA"
    act new-chat
    wait_count "state: running" 2 60 && wait_count "hand-over" 2 30 || return 1
    act test-draft
    act new-chat
    wait_count "state: running" 3 60 && wait_count "hand-over" 3 30 || return 1
    act toggle-terminal
    sleep 1
    act "test-terminal-type:ls -la"
    act test-draft
    act test-send
    sleep 0.5
    act test-draft
  }

  if wanted_case settings; then
    chat_case settings 1.0.0
    releases "$STATE" "app-v1.0.0:false:false"
    launch ZEUS_SIM_TURN_MS=8000
    check "the app is up to date at launch and opens the chat" 'wait_for "update: none (up to date)" 60 && wait_count "state: running" 1 60'
    check "every Zeus page has window.zeusApp.update" 'wait_count "hand-over" 1 30 && page_has "{\"version\":1,"'
    act 'test-post:{"type":"app-update-check"}'
    check "Check for updates: the page gets the newest app release and no update" \
      'wait_for "app update: answer current 1.0.0 available=false" 30 && update_page_has "\"type\":\"app-update-check\"" "\"status\":\"current\"" "\"version\":\"1.0.0\"" "\"latest\":\"1.0.0\"" "\"notes\":[]" "\"available\":false"'
    releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false" "app-v1.2.0:true:false"
    publish "$STATE" app-v1.1.0 1.1.0
    act 'test-post:{"type":"app-update-check"}'
    check "after a new release, the page gets its version and its notes (not drafts)" \
      'wait_for "app update: answer available 1.1.0 available=true" 30 && update_page_has "\"type\":\"app-update-check\"" "\"status\":\"available\"" "\"version\":\"1.0.0\"" "\"latest\":\"1.1.0\"" "\"notes\":[\"Zeus 1.1.0\\n\\nnotes\"]" "\"available\":true"'
    check "the check downloads nothing" '! grep -q "release download" "$STATE/gh.log"'
    check "three tabs open: a project with a tab name, unsent text, and a busy turn with unsent terminal text" 'three_tabs'
    act 'test-post:{"type":"app-update-apply"}'
    check "Update now downloads and checks the new version" 'wait_for "app update: progress downloading" 60 && wait_for "update: downloading app-v1.1.0" 60'
    check "the update waits for the busy tab" 'wait_for "app update: waiting for 1 busy tabs" 60 && ! grep -q "update: ending" "$TRACE"'
    check "Update now answers the page that asked with the status started" 'update_events_have "\"type\":\"app-update-apply\"" "\"status\":\"started\""'
    check "the pages get the progress" 'update_page_has "\"type\":\"app-update-progress\"" "\"state\":\"waiting\"" "\"version\":\"1.1.0\"" "\"busy\":1"'
    check "the turn ends before the update goes on" 'wait_for "update: ending 3 tabs for 1.1.0" 60 && [ "$(sessions_with reply)" = 1 ]'
    check "it keeps each tab's session, project, name, and unsent text" \
      'grep -q "snapshot: .* project=Solvias draft=0 terminal-draft=0" "$TRACE" && grep -q "snapshot: .* draft=14 terminal-draft=0" "$TRACE" &&
       grep -q "snapshot: .* draft=14 terminal-draft=6" "$TRACE" && [ "$(grep -c "snapshot: .* session=[0-9a-f-]\{36\}" "$TRACE")" = 3 ]'
    check "it shows the loading screen while it installs" 'grep -q "update window: Installing Zeus 1.1.0…" "$TRACE"'
    check "it ends every session of the old copy" 'wait_until three_stopped 30'
    check "the new copy starts and confirms the update" 'wait_for "update: confirmed 1.0.0 -> 1.1.0" 120 && wait_for "update: done 1.0.0 -> 1.1.0" 120'
    check "the app is now version 1.1.0 and the old copy has quit" \
      '[ "$(app_version "$APPS/Zeus.app")" = 1.1.0 ] && sleep 1 && ! kill -0 "$APP_PID" 2>/dev/null && grep -q "launched: version=1.1.0" "$TRACE"'
    check "the new copy opens the same three tabs" 'wait_for "restore: 3 tabs in 1 windows" 60 && wait_count "state: running" 6 60'
    check "each tab resumes its own Claude Code session" 'wait_count "resume=.* ok" 3 60 && [ "$(resumed_ids)" = "$(first_ids 3)" ]'
    check "the tab keeps its project and its name" 'wait_for "tab name: Solvias QA project=Solvias custom=Solvias QA" 30 && [ "$(grep -c "tab name: Solvias QA project=Solvias custom=Solvias QA" "$TRACE")" -ge 2 ]'
    check "the unsent text goes back into the message boxes" 'wait_count "message box text back=true" 2 60'
    check "the unsent terminal text goes back into the terminal, without Enter" \
      'wait_for "terminal text back" 60 && sleep 1 && resumed_terminal_has "ls -la"'
    check "the restore file is removed" '[ ! -e "$SUPPORT/restore.json" ] && [ ! -e "$SUPPORT/update.json" ]'
    check "one copy of the app runs" '[ "$(copies)" = 1 ]'
    quit_chats
  fi

  if wanted_case settings-current; then
    chat_case settings-current 1.1.0
    releases "$STATE" "app-v1.1.0:false:false"
    launch
    check "an app that is up to date opens the chat" 'wait_for "update: none (up to date)" 60 && wait_count "state: running" 1 60 && wait_count "hand-over" 1 30'
    act 'test-post:{"type":"app-update-apply"}'
    check "Update now says that the app is on the latest version and changes nothing" \
      'wait_for "app update: none (up to date)" 30 && update_page_has "\"type\":\"app-update-failed\"" "\"error\":\"up-to-date\"" &&
       [ "$(sessions_with stop)" = 0 ] && [ "$(app_version "$APPS/Zeus.app")" = 1.1.0 ]'
    quit_chats
  fi

  if wanted_case settings-noaccess; then
    chat_case settings-noaccess 1.0.0
    releases "$STATE" "app-v1.0.0:false:false"
    launch
    check "without access, the app opens the chat" 'wait_count "state: running" 1 60 && wait_count "hand-over" 1 30'
    rm "$STATE/releases.json"
    act 'test-post:{"type":"app-update-check"}'
    check "Check for updates without access to the releases says so" \
      'wait_for "app update: answer error - available=false error=unreachable" 30 && update_page_has "\"type\":\"app-update-check\"" "\"status\":\"error\"" "\"error\":\"unreachable\"" "GitHub gave no access to the Zeus releases"'
    check "the page gets the last check, which is not up to date" \
      'update_page_has "\"lastCheck\":{" "\"result\":\"no-access\"" "result: no access to the Zeus releases" && ! update_page_has "up to date"'
    touch "$STATE/releases-offline"
    act 'test-post:{"type":"app-update-check"}'
    check "Check for updates offline says that GitHub did not answer" \
      'wait_count "app update: answer error - available=false error=unreachable" 2 30 && update_page_has "GitHub did not answer" "\"result\":\"unreachable\""'
    quit_chats
  fi

  # The update button of the title bar: a background check (after a wake, or on the timer) finds a new release, the button
  # shows, and its "Update and Restart" updates the app and opens the same tabs again.
  if wanted_case button; then
    chat_case button 1.0.0
    releases "$STATE" "app-v1.0.0:false:false"
    launch ZEUS_APP_UPDATE_INTERVAL_SECONDS=4 ZEUS_APP_UPDATE_TICK_SECONDS=3600
    check "the app is up to date at launch and opens the chat" \
      'wait_for "update: none (up to date)" 60 && wait_for "update check: launch result=current latest=1.0.0 offer=-" 5 && wait_count "state: running" 1 60 && wait_count "hand-over" 1 30'
    act test-update-button
    check "without a newer release, the title bar shows no update button" 'wait_for "update button: state hidden" 10'
    check "the app does not ask GitHub again soon after the launch answer" '! grep -q "update check: after-launch" "$TRACE"'
    releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
    publish "$STATE" app-v1.1.0 1.1.0
    sleep 5
    act test-wake
    check "after a wake, the app checks in the background and finds the new release" \
      'wait_for "update check: wake starts" 10 && wait_for "update check: wake result=available latest=1.1.0 offer=1.1.0" 30'
    check "it downloads and installs nothing by itself" '! grep -q "release download" "$STATE/gh.log" && [ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ]'
    act test-update-button
    check "the title bar shows the update button with the new version" 'wait_for "update button: state Update offer=1.1.0 pop-up=-" 10'
    shot button
    check "a second tab opens, with unsent text" 'act new-chat && wait_count "state: running" 2 60 && wait_count "hand-over" 2 30 && act test-draft'
    act test-update-click
    check "a click opens the pop-up with the new version" 'wait_for "update button: pop-up Zeus 1.1.0 is available" 10'
    shot button-pop-up
    act test-update-text
    check "the pop-up says what the update does and when Zeus checked" \
      'wait_for "update button: text Zeus 1.1.0 is available | You have Zeus 1.0.0. Zeus downloads 1.1.0" 10 &&
       grep "update button: text" "$TRACE" | tail -1 | grep -q "Last checked: just now, result: Zeus 1.1.0 is available."'
    act test-update-press:update
    check "Update and Restart runs the update of the settings" \
      'wait_for "update button: update 1.1.0" 10 && wait_for "app update: apply" 10 && wait_for "update: downloading app-v1.1.0" 60'
    check "the new copy starts and confirms the update" 'wait_for "update: confirmed 1.0.0 -> 1.1.0" 120 && wait_for "update: done 1.0.0 -> 1.1.0" 120'
    check "the app is now version 1.1.0 and the old copy has quit" \
      '[ "$(app_version "$APPS/Zeus.app")" = 1.1.0 ] && sleep 1 && ! kill -0 "$APP_PID" 2>/dev/null && grep -q "launched: version=1.1.0" "$TRACE"'
    check "the new copy opens the same two tabs, with their sessions and unsent text" \
      'wait_for "restore: 2 tabs in 1 windows" 60 && wait_count "resume=.* ok" 2 60 && [ "$(resumed_ids)" = "$(first_ids 2)" ] &&
       wait_count "message box text back=true" 1 60'
    act test-update-button
    check "the new copy shows no update button" 'wait_count "update button: state hidden" 2 10'
    check "the update log of the sandbox home has the update lines of both copies, and only those" \
      'LOG="$SANDBOX/Library/Logs/zeus-install/zeus-app.log" && grep -q "update check: wake result=available" "$LOG" &&
       grep -q "update: confirmed 1.0.0 -> 1.1.0" "$LOG" && grep -q "update: done 1.0.0 -> 1.1.0" "$LOG" &&
       ! grep -v " update: \| update window: \| app update: \| update check: \| update button: " "$LOG" | grep -q .'
    quit_chats
  fi

  # The timer: a running app finds a new release without a wake.
  if wanted_case button-timer; then
    chat_case button-timer 1.0.0
    releases "$STATE" "app-v1.0.0:false:false"
    launch ZEUS_APP_UPDATE_INTERVAL_SECONDS=2 ZEUS_APP_UPDATE_TICK_SECONDS=2
    check "the app opens the chat" 'wait_for "update: none (up to date)" 60 && wait_count "state: running" 1 60 && wait_count "hand-over" 1 30'
    releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
    check "the timer finds the new release" 'wait_for "update check: tick result=available latest=1.1.0 offer=1.1.0" 30'
    act test-update-button
    check "the title bar shows the update button" 'wait_for "update button: state Update offer=1.1.0" 10'
    quit_chats
  fi

  # A launch check without an answer in 10 s: the app starts its current version, checks again in the background, and shows
  # the update button. A failed check never says "up to date", and it keeps the release on offer.
  if wanted_case button-failed; then
    chat_case button-failed 1.0.0
    releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
    publish "$STATE" app-v1.1.0 1.1.0
    echo 15 >"$STATE/releases-slow"
    launch ZEUS_APP_UPDATE_RETRY_SECONDS=2
    check "a launch check without an answer in 10 s starts the current version" \
      'wait_for "update: none (no release list: status -2)" 30 && wait_for "update check: launch result=timed-out latest=- offer=-" 5 &&
       wait_count "state: running" 1 60 && [ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ]'
    LAUNCH_TOOK="$(awk '/update window: checking/ {a=$1} /update: none \(no release list: status -2\)/ {b=$1} END {print a" "b}' "$TRACE")"
    check "the launch check waited about 10 s" \
      'python3 -c "import sys,datetime as d; a,b=[d.datetime.fromisoformat(x.replace(\"Z\",\"+00:00\")) for x in sys.argv[1:3]]; t=(b-a).total_seconds(); sys.exit(0 if 9 <= t <= 14 else 1)" $LAUNCH_TOOK'
    act test-update-button
    check "no update button and no up to date after a check without an answer" 'wait_for "update button: state hidden" 10'
    rm "$STATE/releases-slow"
    check "the app checks again in the background soon after the start" \
      'wait_for "update check: no answer at launch; checking again in 2 s" 5 && wait_for "update check: after-launch result=available latest=1.1.0 offer=1.1.0" 30'
    act test-update-button
    check "the title bar then shows the update button" 'wait_for "update button: state Update offer=1.1.0" 10'
    touch "$STATE/releases-offline"
    act test-update-menu
    check "Check for Updates… offline shows the error, and the release stays on offer" \
      'wait_for "update check: menu result=unreachable latest=1.1.0 offer=1.1.0" 30 && act test-update-text &&
       wait_for "update button: text Zeus 1.1.0 is available" 10 && grep "update button: text" "$TRACE" | tail -1 | grep -q "Zeus could not check for updates: GitHub did not answer." &&
       ! grep "update button: text" "$TRACE" | tail -1 | grep -q "up to date"'
    shot failed-offer-pop-up
    act test-update-press:close
    releases "$STATE" "app-v1.0.0:false:false"
    rm "$STATE/releases-offline"
    act test-update-menu
    check "Check for Updates… with an answer and no newer release says up to date" \
      'wait_for "update check: menu result=current latest=1.0.0 offer=-" 30 && act test-update-text &&
       wait_for "update button: text Zeus is up to date" 10'
    act test-update-press:close
    touch "$STATE/releases-offline"
    act test-update-menu
    check "Check for Updates… offline after an up to date answer shows the error and never up to date" \
      'wait_count "update check: menu result=unreachable" 2 30 && act test-update-text && wait_for "update button: text Zeus could not check for updates" 10 && shot failed-pop-up &&
       grep "update button: text" "$TRACE" | tail -1 | grep -q "result: GitHub did not answer" && ! grep "update button: text" "$TRACE" | tail -1 | grep -q "up to date"'
    act test-update-press:close
    sleep 1
    act test-update-button
    check "after the pop-up closes, no update button shows" 'wait_count "update button: state hidden" 2 10'
    releases "$STATE"
    rm "$STATE/releases-offline"
    act test-update-menu
    check "Check for Updates… with an answer but no app release shows the error and never up to date" \
      'wait_for "update check: menu result=no-release" 30 && act test-update-text && wait_count "update button: text Zeus could not check for updates" 2 10 &&
       grep "update button: text" "$TRACE" | tail -1 | grep -q "result: no Zeus app release was found" && ! grep "update button: text" "$TRACE" | tail -1 | grep -q "up to date"'
    act test-update-press:close
    quit_chats
  fi

  # A tab that still starts (its chat page is not shown yet) counts as busy: the update waits until it shows its chat,
  # so the snapshot has its session and the new copy resumes it.
  if wanted_case settings-starting; then
    chat_case settings-starting 1.0.0
    releases "$STATE" "app-v1.0.0:false:false"
    launch ZEUS_SIM_START_DELAY=10000
    check "the app opens the chat" 'wait_for "update: none (up to date)" 60 && wait_count "state: running" 1 60 && wait_count "hand-over" 1 60'
    releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
    publish "$STATE" app-v1.1.0 1.1.0
    act new-chat
    check "a second tab starts" 'wait_count "tab selected: " 2 30 && [ "$(grep -c "state: running" "$TRACE")" = 1 ]'
    act 'test-post:{"type":"app-update-apply"}'
    check "the update waits for the tab that still starts" \
      'wait_for "app update: waiting for 1 busy tabs" 60 && ! grep -q "update: ending" "$TRACE"'
    check "the update goes on only after the tab shows its chat" \
      'wait_for "update: ending 2 tabs for 1.1.0" 60 && [ "$(grep -c "hand-over" "$TRACE")" -ge 2 ] &&
       [ "$(grep -c "snapshot: .* session=[0-9a-f-]\{36\}" "$TRACE")" = 2 ]'
    check "the new copy resumes the sessions of both tabs" \
      'wait_for "update: confirmed 1.0.0 -> 1.1.0" 120 && wait_for "restore: 2 tabs in 1 windows" 60 &&
       wait_count "resume=.* ok" 2 90 && [ "$(resumed_ids)" = "$(first_ids 2)" ]'
    quit_chats
  fi

  if wanted_case settings-rollback; then
    chat_case settings-rollback 1.0.0
    releases "$STATE" "app-v1.0.0:false:false"
    launch ZEUS_APP_TEST_NO_CONFIRM=1
    check "the app opens the chat" 'wait_for "update: none (up to date)" 60 && wait_count "state: running" 1 60'
    releases "$STATE" "app-v1.0.0:false:false" "app-v1.1.0:false:false"
    publish "$STATE" app-v1.1.0 1.1.0
    check "two tabs open, one with unsent text" 'wait_count "hand-over" 1 30 && act new-chat && wait_count "state: running" 2 60 && wait_count "hand-over" 2 30 && act test-draft'
    act 'test-post:{"type":"app-update-apply"}'
    check "when the new copy does not confirm, the old copy is put back" 'wait_for "update: rolled back to 1.0.0" 120'
    check "the old copy opens the same tabs again, with their sessions and unsent text" \
      'wait_for "update: tabs open again after the failed update to 1.1.0" 30 && wait_count "resume=.* ok" 2 60 && [ "$(resumed_ids)" = "$(first_ids 2)" ] &&
       wait_count "message box text back=true" 1 60'
    check "the app in Applications is version 1.0.0 again, and the old copy runs" \
      '[ "$(app_version "$APPS/Zeus.app")" = 1.0.0 ] && kill -0 "$APP_PID" 2>/dev/null'
    check "the new copy was stopped and the update files are removed" 'wait_until rollback_cleaned 30 && [ ! -e "$SUPPORT/restore.json" ]'
    check "a late start of the new copy quits at once and does not update again" 'late_copy_quits'
    quit_chats
  fi
fi

echo
if [ "$FAILURES" -eq 0 ]; then
  printf '\033[32mAll checks passed.\033[0m\n'
else
  printf '\033[31m%s checks failed.\033[0m\n' "$FAILURES"
  exit 1
fi
