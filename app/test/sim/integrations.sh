# Integrations scenario of the app on a simulated Mac (app/test/sim/run.sh --integrations). Sourced by run.sh: it uses its
# helpers (act, check, need, wait_for, launch_app, stop_app, shot, ...).
# Settings > Integrations (docs/integrations.md): the page bridge and the native sheets, with the real app, the Atlassian
# stand-in, and the stub launcher of app/test/integrations (its chat page writes each event that it gets to a file).
# check runs its test, in single quotes, with eval; ShellCheck does not see the variables in it.
# shellcheck disable=SC2016,SC2034,SC2154

INT_TEST_DIR="$APP_DIR/test/integrations"

# Called by the cleanup of run.sh.
integrations_cleanup() {
  { [ -n "${INT_STANDIN_PID:-}" ] && kill "$INT_STANDIN_PID" 2>/dev/null; } || true
  { [ -n "${INT_KEYCHAIN:-}" ] && security delete-keychain "$INT_KEYCHAIN" >/dev/null 2>&1; } || true
  [ -n "${INT_ROOT:-}" ] && rm -rf "$INT_ROOT"
  return 0
}

# int_event <launcher pid> <python condition on e>: the chat page of that launcher got an event that matches.
int_event() {
  local file="$STATE/page-events-$1.jsonl" waited=0
  until [ -f "$file" ] && python3 -c "import json,sys
events=[json.loads(line) for line in open(sys.argv[1]) if line.strip()]
sys.exit(0 if any(($2) for e in events) else 1)" "$file" 2>/dev/null; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt 40 ] || return 1
  done
}

# int_registry <python condition on r (the registry body)>
int_registry() {
  python3 -c "import json,sys
r=json.load(open(sys.argv[1]))['body']
sys.exit(0 if ($1) else 1)" "$SANDBOX/Library/Application Support/Zeus/Integrations/registry.json" 2>/dev/null
}

# int_standin_started <seconds>: the stand-in wrote its URL. When it stops first or the time runs out, this prints its
# exit status or the wait, and its error output, so that a CI log tells why it did not start.
int_standin_started() {
  local waited=0
  until [ -s "$INT_ROOT/standin.out" ]; do
    if ! kill -0 "$INT_STANDIN_PID" 2>/dev/null; then
      wait "$INT_STANDIN_PID"
      echo "    the stand-in stopped with exit status $?"
      sed 's/^/    | /' "$INT_ROOT/standin.err"
      return 1
    fi
    sleep 0.5
    waited=$((waited + 1))
    if [ "$waited" -ge $(($1 * 2)) ]; then
      echo "    the stand-in wrote no URL in $1 s"
      sed 's/^/    | /' "$INT_ROOT/standin.err"
      return 1
    fi
  done
}

# int_post <json>: the chat page of the last tab posts the message.
int_post() { act "test-post:$1"; }

# int_ignored_count: how many integration messages the app ignored.
int_ignored_count() { grep -c "integrations: message ignored" "$TRACE" || true; }

# wait_for_stop <launcher pid>: the launcher stopped, and its Claude Code process ended.
wait_for_stop() {
  local waited=0
  until grep -q "^$1 stop" "$STATE/launcher.log" && ! kill -0 "$(cat "$STATE/claude-$1")" 2>/dev/null; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt 40 ] || return 1
  done
}

# int_launch <name> [env...]: the app with the integrations test setup.
int_launch() {
  local name="$1"
  shift
  launch_app "$name" ZEUS_APP_ZEUS_COMMAND="$INT_TEST_DIR/stubs/zeus" ZEUS_APP_TEST_PROVIDERS=atlassian \
    ZEUS_APP_TEST_ATLASSIAN_URL="$INT_URL" ZEUS_APP_TEST_INTEGRATIONS_BROWSER=follow ZEUS_APP_TEST_KEYCHAIN="$INT_KEYCHAIN" \
    ZEUS_STUB_STATE="$STATE" ZEUS_EDITOR_STATE_DIR="$INT_ROOT/editor" ZEUS_PRIVACY_HOME="$INT_ROOT/privacy" ZEUS_APP_NO_UPDATE=1 "$@"
}

integrations_scenario() {
  echo
  echo "Scenario integrations: the page bridge and the native sheets of Settings > Integrations"
  # A short home folder: the broker socket path must stay under the 104-byte limit of a Unix socket, as in a real home.
  INT_ROOT="$(mktemp -d /tmp/zsim-int.XXXXXX)"
  SANDBOX="$INT_ROOT/home"
  STATE="$INT_ROOT/state"
  local workspace="$SANDBOX/Code/zeus"
  mkdir -p "$STATE" "$workspace/scripts" "$SANDBOX/Library/Keychains" "$INT_ROOT/privacy" "$INT_ROOT/editor"
  cp "$INT_TEST_DIR/stubs/zeus.py" "$workspace/scripts/zeus.py"
  echo '{}' >"$workspace/.zeus-workspace.json"
  for project in acme beta; do
    mkdir -p "$workspace/clients/$project"
    printf '{"name": "%s", "policy": {"data_rows": true}}\n' "$project" >"$workspace/clients/$project/project.json"
  done
  echo acme >"$STATE/project"
  printf 'export PATH="%s:/usr/bin:/bin:/usr/sbin:/sbin"\n' "$(dirname "$REAL_NODE")" >"$SANDBOX/.zprofile"
  defaults write "$PREFS_DOMAIN" setupDone -bool true
  INT_KEYCHAIN="$INT_ROOT/test.keychain-db"
  security create-keychain -p test "$INT_KEYCHAIN"
  security set-keychain-settings "$INT_KEYCHAIN"
  security unlock-keychain -p test "$INT_KEYCHAIN"
  python3 "$INT_TEST_DIR/atlassian-standin.py" --port 0 >"$INT_ROOT/standin.out" 2>"$INT_ROOT/standin.err" &
  INT_STANDIN_PID=$!
  need "the Atlassian stand-in starts" 'int_standin_started 30'
  INT_URL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["url"])' "$INT_ROOT/standin.out")"

  int_launch integrations
  need "the app opens a Standard tab" 'wait_for "session [0-9]* started (standard)" 30'
  local tab
  tab="$(grep -o "session [0-9]* started" "$TRACE" | tail -1 | awk '{print $2}')"
  need "the adapter of the tab connects to the broker" 'wait_for "adapter of session $tab connected" 30 && wait_for "page loaded: http://127.0.0.1:[0-9]*/chat/$tab" 30'
  int_post '{"type":"integrations-status","requestId":"s-1"}'
  check "the page gets the status: this tab is on" 'int_event "$tab" "e[\"type\"]==\"integrations-status\" and e.get(\"requestId\")==\"s-1\" and e[\"thisTab\"][\"state\"]==\"on\""'

  # Cancel is the default button: Return on the sheet cancels it.
  int_post '{"type":"integration-connect","requestId":"c-1","provider":"atlassian"}'
  check "the connect sheet shows with Cancel as its default button and no key for its action" \
    'wait_for "integrations: sheet connect default=Cancel action-key=none" 10'
  shot integrations-1-connect-sheet
  act test-integration-sheet-key
  check "Return on the sheet presses Cancel" \
    'wait_for "return-key buttons=\[\"Cancel\"\]" 10 && wait_for "integrations: sheet connect cancelled" 10 && int_event "$tab" "e.get(\"requestId\")==\"c-1\" and e[\"error\"][\"code\"]==\"cancelled\""'
  check "a cancelled connect signs in nowhere" '[ ! -f "$SANDBOX/Library/Application Support/Zeus/Integrations/registry.json" ] || int_registry "r[\"connections\"]==[]"'

  int_post '{"type":"integration-connect","requestId":"c-2","provider":"atlassian"}'
  wait_for "integrations: sheet connect default=" 10 && sleep 0.3
  act test-integration-sheet:1
  need "Open browser signs in to the stand-in" 'int_event "$tab" "e[\"type\"]==\"integration-connect-progress\" and e[\"phase\"]==\"done\""'
  local connection
  connection="$(python3 -c 'import json,sys
for line in open(sys.argv[1]):
    e=json.loads(line)
    if e.get("phase")=="done": print(e["connection"])' "$STATE/page-events-$tab.jsonl" | tail -1)"

  # An increase without Share changes nothing; Share applies it; a decrease applies before the answer.
  int_post "{\"type\":\"integration-grant\",\"requestId\":\"g-1\",\"connection\":\"$connection\",\"project\":\"acme\",\"jiraProjects\":[\"10001\",\"10002\"]}"
  check "the grant sheet shows" 'wait_for "integrations: sheet grant default=Cancel action-key=none" 20'
  shot integrations-2-grant-sheet
  act test-integration-sheet:0
  check "an increase without Share changes nothing" \
    'int_event "$tab" "e.get(\"requestId\")==\"g-1\" and e[\"error\"][\"code\"]==\"cancelled\"" && int_registry "r[\"connections\"][0][\"grants\"]==[]"'
  int_post "{\"type\":\"integration-grant\",\"requestId\":\"g-2\",\"connection\":\"$connection\",\"project\":\"acme\",\"jiraProjects\":[\"10001\",\"10002\"]}"
  wait_count "integrations: sheet grant default=" 2 20 && sleep 0.3
  act test-integration-sheet:1
  check "Share applies the increase" \
    'int_event "$tab" "e.get(\"requestId\")==\"g-2\" and e[\"ok\"]" && int_registry "[p[\"key\"] for p in r[\"connections\"][0][\"grants\"][0][\"jiraProjects\"]]==[\"ALPHA\",\"BRAVO\"]"'
  local sheets
  sheets="$(grep -c "integrations: sheet " "$TRACE")"
  int_post "{\"type\":\"integration-grant\",\"requestId\":\"g-3\",\"connection\":\"$connection\",\"project\":\"acme\",\"jiraProjects\":[\"10001\"]}"
  check "a decrease applies before the answer, with no sheet" \
    'int_event "$tab" "e.get(\"requestId\")==\"g-3\" and e[\"ok\"]" && int_registry "[p[\"key\"] for p in r[\"connections\"][0][\"grants\"][0][\"jiraProjects\"]]==[\"ALPHA\"]" && [ "$(grep -c "integrations: sheet " "$TRACE")" = "$sheets" ]'

  # Messages that do not come from the main frame of the chat tab's own page are ignored.
  local ignored pause
  pause="{\"type\":\"integration-pause\",\"requestId\":\"p-1\",\"connection\":\"$connection\",\"paused\":true}"
  ignored="$(int_ignored_count)"
  act "test-integration-frame-post:$pause"
  check "a message from an artifact frame is ignored" 'wait_count "integrations: message ignored" $((ignored + 1)) 10 && int_registry "not r[\"connections\"][0][\"paused\"]"'
  act test-integration-open-popup
  need "a Zeus Editor pop-up of the chat page opens" 'wait_for "page loaded: http://127.0.0.1:[0-9]*/review/integrations-test" 20'
  act "test-integration-popup-post:$pause"
  check "a message from a review pop-up is ignored" 'wait_count "integrations: message ignored" $((ignored + 2)) 10 && int_registry "not r[\"connections\"][0][\"paused\"]"'
  act "test-integration-navigate:$INT_URL/_standin/calls"
  need "the chat tab shows a page of another 127.0.0.1 port" 'wait_for "page loaded: $INT_URL/_standin/calls" 20'
  int_post "$pause"
  check "a message from a page of another 127.0.0.1 port in the chat tab is ignored" \
    'wait_count "integrations: message ignored" $((ignored + 3)) 10 && int_registry "not r[\"connections\"][0][\"paused\"]"'
  stop_app

  # "Open in a new tab": a tab without the adapter (its file is missing) continues in a new tab with its draft, and then the
  # old tab closes, so that one Claude Code process owns the session. A busy tab, and a tab whose launcher does not answer,
  # refuse. A new tab that can not resume the session, or that starts while the old tab becomes busy, closes, and the old
  # tab stays as it was.
  int_launch integrations-reopen ZEUS_STUB_ADAPTER_STATE=missing-file ZEUS_STUB_ADAPTER_DETAIL="The adapter file is missing."
  need "the app opens a tab" 'wait_for "session [0-9]* started (standard)" 30'
  tab="$(grep -o "session [0-9]* started" "$TRACE" | tail -1 | awk '{print $2}')"
  need "its chat page loads" 'wait_for "page loaded: http://127.0.0.1:[0-9]*/chat/$tab" 30 && sleep 1'
  int_post '{"type":"integrations-status","requestId":"s-2"}'
  check "a tab without the adapter file can open in a new tab" \
    'int_event "$tab" "e.get(\"requestId\")==\"s-2\" and e[\"thisTab\"][\"state\"]==\"missing-file\" and e[\"thisTab\"][\"canReopen\"]"'
  shot integrations-3-missing-file
  touch "$STATE/busy-$tab"
  int_post '{"type":"integration-reopen-tab","requestId":"o-1"}'
  check "a busy tab does not continue in a new tab (tab-busy)" 'int_event "$tab" "e.get(\"requestId\")==\"o-1\" and e[\"error\"][\"code\"]==\"tab-busy\""'
  rm -f "$STATE/busy-$tab"
  touch "$STATE/silent-$tab"
  int_post '{"type":"integration-reopen-tab","requestId":"o-3"}'
  check "a tab whose launcher does not answer does not continue in a new tab (tab-busy)" \
    'int_event "$tab" "e.get(\"requestId\")==\"o-3\" and e[\"error\"][\"code\"]==\"tab-busy\""'
  rm -f "$STATE/silent-$tab"
  check "no new tab opened for a refusal" '[ "$(grep -c "session [0-9]* started" "$TRACE")" -eq 1 ]'
  touch "$STATE/resume-fails"
  int_post '{"type":"integration-reopen-tab","requestId":"o-4"}'
  check "a new tab that can not resume the session answers an error" \
    'int_event "$tab" "e.get(\"requestId\")==\"o-4\" and e[\"error\"][\"code\"]==\"try-again\"" && wait_for "integrations: new tab [0-9]* did not continue tab $tab" 30'
  local failed
  failed="$(grep -o "integrations: new tab [0-9]* did not continue tab $tab" "$TRACE" | tail -1 | awk '{print $4}')"
  rm -f "$STATE/resume-fails"
  check "the new tab that did not resume closes" 'wait_for "tab phase: $failed .* -> closed" 10 && grep -q "^$failed restart resume-failed" "$STATE/launcher.log"'
  check "after a failed resume, the old tab and its Claude Code stay" \
    '! grep -q "^$tab stop" "$STATE/launcher.log" && kill -0 "$tab" 2>/dev/null && kill -0 "$(cat "$STATE/claude-$tab")" 2>/dev/null && ! grep -q "tab phase: $tab .* -> closed" "$TRACE"'
  echo 6 >"$STATE/resume-delay"
  int_post '{"type":"integration-reopen-tab","requestId":"o-5"}'
  need "a new tab starts and resumes slowly" 'wait_count "session [0-9]* started" 3 30'
  touch "$STATE/busy-$tab"
  check "a tab that became busy while the new tab started stays, and the answer is tab-busy" \
    'int_event "$tab" "e.get(\"requestId\")==\"o-5\" and e[\"error\"][\"code\"]==\"tab-busy\"" && wait_for "integrations: tab $tab changed while the new tab [0-9]* started" 30'
  local slow
  slow="$(grep -o "integrations: tab $tab changed while the new tab [0-9]*" "$TRACE" | tail -1 | awk '{print $NF}')"
  rm -f "$STATE/busy-$tab" "$STATE/resume-delay"
  check "the new tab closes, and the busy tab and its Claude Code stay" \
    'wait_for_stop "$slow" && ! grep -q "^$tab stop" "$STATE/launcher.log" && kill -0 "$tab" 2>/dev/null && kill -0 "$(cat "$STATE/claude-$tab")" 2>/dev/null && ! grep -q "tab phase: $tab .* -> closed" "$TRACE"'
  act test-draft
  need "the message box has a draft" 'wait_for_file "$STATE/draft-$tab" 10'
  act "test-terminal-type:terminal-note"
  need "the terminal has unsent text" 'wait_for_file "$STATE/terminal-draft-$tab" 10 && grep -q "terminal-note" "$STATE/terminal-draft-$tab"'
  act "test-rename-open"
  act "test-rename-save:Renamed tab"
  need "the tab has a name of its own" 'wait_for "tab name: Renamed tab" 10'
  int_post '{"type":"integration-reopen-tab","requestId":"o-2"}'
  # The old page closes right after the answer, so the trace shows it.
  check "Open in a new tab answers ok" 'wait_for "integrations: result ok" 30'
  check "a new tab opens with a new zeus session" 'wait_for "integrations: tab $tab continues in the new tab [0-9]*" 20'
  local reopened
  reopened="$(grep -o "integrations: tab $tab continues in the new tab [0-9]*" "$TRACE" | tail -1 | awk '{print $NF}')"
  check "the new launcher resumed the Claude Code session of the tab" \
    'wait_for "restore: $reopened resume=[^ ]* ok" 20 && grep -q "^$reopened restart resume" "$STATE/launcher.log" && [ "$(cat "$STATE/session-$reopened")" = "$(cat "$STATE/session-$tab")" ]'
  check "the draft of the message box comes back in the new tab" 'wait_for_file "$STATE/draft-$reopened" 20 && grep -q "Test chat turn" "$STATE/draft-$reopened"'
  check "the unsent text of the terminal comes back in the new tab" \
    'wait_for_file "$STATE/terminal-draft-$reopened" 30 && wait_for "restore: $reopened terminal text back" 30 && grep -q "terminal-note" "$STATE/terminal-draft-$reopened"'
  check "the new tab keeps the name of the tab" 'wait_for "tab selected: $reopened Renamed tab" 10'
  shot integrations-4-new-tab
  check "the old tab closes and its session ends" 'wait_for "tab phase: $tab .* -> closed" 10 && wait_for_stop "$tab"'
  check "one Claude Code process owns the session: the new tab's" \
    '! kill -0 "$(cat "$STATE/claude-$tab")" 2>/dev/null && kill -0 "$(cat "$STATE/claude-$reopened")" 2>/dev/null'
  stop_app
}
