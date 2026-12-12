#!/bin/bash
# check runs its test, in single quotes, with eval: shellcheck does not see the variables and commands in it.
# shellcheck disable=SC2016,SC2034
# Test of the Google sign-in step of install.sh in a terminal, with every cause of a failed sign-in: what the step asks,
# and where it brings the user (the Google Cloud console or the sign-in again). It uses the simulated gcloud, curl, and open
# of app/test/sim: no Google account is used, no window opens, and the home folder is a temporary one.
# The Zeus app shows the same questions as pop-ups: app/test/sim/run.sh --signin tests that part.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$TEST_DIR/../../.." && pwd)"
SIM_DIR="$TEST_DIR/../sim"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-signin-flow.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
failures=0
check() {
  if eval "$2"; then echo "  PASS $1"; else echo "  FAIL $1"; failures=$((failures + 1)); fi
}

# run_case <name> <answers> [<state file> <content>]...: a new home folder, then the step with these answers.
# With SIGNED_IN=1, the home folder has a Google sign-in (application default credentials) before the step.
# LOGIN_TIMEOUT, when set, is the seconds of the sign-in timeout.
# Sets OUT (the transcript), STATUS, and the folders HOME_DIR and STATE.
run_case() {
  local name="$1" answers="$2"
  shift 2
  HOME_DIR="$WORK/$name/home"
  STATE="$WORK/$name/state"
  mkdir -p "$HOME_DIR/google-cloud-sdk/bin" "$HOME_DIR/Library/Logs/zeus-install" "$STATE"
  cp "$SIM_DIR/payload/gcloud" "$HOME_DIR/google-cloud-sdk/bin/gcloud"
  if [ -n "${SIGNED_IN:-}" ]; then
    mkdir -p "$HOME_DIR/.config/gcloud"
    printf '{"type": "authorized_user", "quota_project_id": "project-4bf0bacd-fec4-406b-a99"}\n' \
      >"$HOME_DIR/.config/gcloud/application_default_credentials.json"
  fi
  while [ $# -ge 2 ]; do printf '%s\n' "$2" >"$STATE/$1"; shift 2; done
  OUT="$(env HOME="$HOME_DIR" PATH="$SIM_DIR/stubs:/usr/bin:/bin" ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" \
    ${LOGIN_TIMEOUT:+ZEUS_TEST_LOGIN_TIMEOUT="$LOGIN_TIMEOUT"} \
    python3 -I "$TEST_DIR/driver.py" "$REPO_DIR/install.sh" "$answers" 2>&1)"
  STATUS=$?
  echo "--- $name"
  printf '%s\n' "$OUT" | sed 's/^/    | /' | tail -n 30
}
# count <pattern> <file>: the number of matching lines, 0 without the file.
count() { if [ -f "$2" ]; then grep -c "$1" "$2" || true; else echo 0; fi; }
logins() { count '^auth application-default login$' "$STATE/gcloud.log"; }
console_opens() { count 'console.cloud.google.com' "$STATE/open.log"; }
has() { printf '%s' "$OUT" | grep -qF "$1"; }
asked() { printf '%s' "$OUT" | grep -cF "$1" || true; }

Q_WANTED="Sign in to Google for EU mode now?"
Q_HAS="Did you already set up Google Cloud with your Apolix email?"
Q_DONE="Did you sign in at console.cloud.google.com and accept the terms?"
Q_RETRY="Try the Google sign-in again?"
Q_OTHER="Sign in with another Google account?"

echo "Questions: the Zeus app knows each question of install.sh"
prompts=()
while IFS= read -r line; do prompts+=("$line"); done < <(ZEUS_INSTALL_SOURCED=1 bash -c 'source "$1"; printf "%s\n" "$EU_Q_WANTED" "$EU_Q_HAS_CLOUD" "$EU_Q_CONSOLE_DONE" "$EU_Q_RETRY" "$EU_Q_OTHER_ACCOUNT"' _ "$REPO_DIR/install.sh")
swiftc "$REPO_DIR/app/Sources/Zeus/GoogleSignInQuestion.swift" "$TEST_DIR/main.swift" -o "$WORK/question-test" &&
  "$WORK/question-test" "${prompts[@]}" || failures=$((failures + 1))

echo "Case: has Google Cloud (yes), the sign-in works"
run_case yes "y,y"
check "asks if the user has set up Google Cloud, with the Apolix email" 'has "$Q_HAS"'
check "the user who has it goes to the sign-in, with a note to tick every access box" '[ "$(logins)" = 1 ] && has "tick every access box"'
check "the console does not open" '[ "$(console_opens)" = 0 ]'
check "the step is done and EU mode is ready" 'has "done      Google sign-in (EU mode, sim@example.com)" && has "EU mode is ready"'

echo "Case: no Google Cloud account yet (no), the console opens first"
run_case no "y,n,y" google-access no-terms
check "the console opens in the browser" '[ "$(console_opens)" = 1 ] && grep -qx "https://console.cloud.google.com/" "$STATE/open.log"'
check "it tells to sign in with the Apolix email and accept the terms" 'has "Sign in there with your Apolix email, and accept the terms"'
check "after the confirmation, the sign-in runs and the step is done" 'has "$Q_DONE" && [ "$(logins)" = 1 ] && has "done      Google sign-in (EU mode, sim@example.com)"'

echo "Case: no, and the user does not confirm: skipped"
run_case no-skip "y,n,n"
check "the Terminal text says that n skips EU mode" 'has "Answer n to skip EU mode for now."'
check "the step is skipped without a sign-in, and the setup goes on" '[ "$(logins)" = 0 ] && has "skipped   Google sign-in (EU mode, skipped)" && has "after-eu"'

echo "Case (b): the scope was not consented, one retry works"
run_case consent "y,y,y" google-login-fail consent
check "gcloud was run twice" '[ "$(logins)" = 2 ]'
check "the step says the access boxes were not all ticked" 'has "did not get every access box ticked"'
check "the step asks to try again, and is then done" 'has "$Q_RETRY" && has "done      Google sign-in (EU mode, sim@example.com)"'
check "the Terminal text says that n skips EU mode" 'has "Answer n to skip EU mode for now. The setup goes on."'

echo "Case (b): the user does not try again: EU mode is skipped, the setup goes on"
run_case consent-no "y,y,n" google-login-fail consent
check "one sign-in only" '[ "$(logins)" = 1 ]'
check "the step is skipped, without a failure warning" 'has "skipped   Google sign-in (EU mode, skipped)" && ! has "Warning:" && ! has "warning   Google sign-in"'
check "the setup goes on" 'has "after-eu" && ! has "Stopped:"'

echo "Case (b): a sign-in without the cloud-platform scope is not accepted"
run_case scope "y,y,y" google-scope-missing 1
check "the retry is offered, with the access words" 'has "no Cloud access" && has "$Q_RETRY"'
rm -f "$STATE/google-scope-missing"

echo "Case: Google's page never gets the Cloud scope: no loop, the step ends after 3 tries"
run_case tries "y,y,y,y,y,y" google-scope-missing 1
check "3 sign-ins and then the step ends" '[ "$(logins)" = 3 ] && has "Zeus tried the sign-in 3 times." && has "after-eu"'
check "no retry question after the 3rd sign-in" '[ "$(asked "$Q_RETRY")" = 2 ]'

echo "Case (a): the account never accepted the Google Cloud terms (gcloud output)"
run_case terms "y,y,y" google-login-fail terms google-access no-terms
check "the step names the terms and opens the console" 'has "has not accepted the Google Cloud terms" && [ "$(console_opens)" = 1 ]'
check "after the console, the sign-in works" 'has "$Q_DONE" && has "done      Google sign-in (EU mode, sim@example.com)"'

echo "Case (a): signed in, but the Google Cloud terms are not accepted (access check, no login first)"
SIGNED_IN=1 run_case terms-check "y,y" google-access no-terms
check "the step names the terms and opens the console, without the Google Cloud question" 'has "has not accepted the Google Cloud terms yet" && [ "$(console_opens)" = 1 ] && ! has "$Q_HAS"'
check "after the console, the step is done without a login" '[ "$(logins)" = 0 ] && has "done      Google sign-in (EU mode, sim@example.com)"'

echo "Case (c) and (d): an account without the two roles"
run_case no-access "y,y,n" google-access none
check "it names the account and says that the Zeus maintainer gives the roles" 'has "sim@example.com" && has "Zeus maintainer must give your account"'
check "it offers a sign-in with another account, and the user says no" 'has "$Q_OTHER" && has "has no access to the EU project of Zeus"'
check "the setup goes on, EU mode is not ready" 'has "after-eu" && has "warning   Google sign-in of EU mode (not set up; EU mode only)"'
run_case other-account "y,y,y" google-access none
check "the user who signs in again with another account gets a second login" '[ "$(logins)" = 2 ]'
check "the questions end: no loop" '[ "$STATUS" != 99 ]'

echo "Case: Google's page is closed (no answer before the timeout), one retry works"
LOGIN_TIMEOUT=3 run_case timeout "y,y,y" google-login-fail timeout
check "the step says the page did not finish, and asks to try again" 'has "did not finish in 10 minutes" && has "$Q_RETRY"'
check "the retry is done" '[ "$(logins)" = 2 ] && has "done      Google sign-in (EU mode, sim@example.com)"'

echo "Case: unknown gcloud error"
run_case unknown "y,y,y" google-login-fail other
check "the retry is offered and works" '[ "$(logins)" = 2 ] && has "$Q_RETRY" && has "done      Google sign-in (EU mode, sim@example.com)"'

echo "Case: a user who is signed in with access gets no question"
SIGNED_IN=1 run_case signed-in ""
check "no question, step skipped as already signed in" '! has "(y/n)" && has "skipped   Google sign-in (EU mode, sim@example.com)"'

if [ "$failures" -ne 0 ]; then echo "$failures check(s) failed"; exit 1; fi
echo "All checks passed"
