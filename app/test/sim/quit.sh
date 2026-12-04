# Quit scenario of the app on a simulated Mac (app/test/sim/run.sh --quit). Sourced by run.sh: it uses its helpers
# (act, check, need, wait_for, launch_app, ...) and eu_sandbox of eu.sh for an installed Mac.
# The quit question is a sheet on the window of the first tab where Zeus runs a task. When that window closes while the question shows
# (the tab's Zeus session ended, for example with Stop in the menu bar item), AppKit does not call the sheet's
# completion handler: the quit must end there, so that a later quit asks again or quits.
# check runs its test, in single quotes, with eval; ShellCheck does not see the variables in it.
# shellcheck disable=SC2016,SC2034,SC2154

# zeus_pid <n>: the process of the n-th simulated zeus session that started.
zeus_pid() { awk '$2 == "start" { print $1 }' "$STATE/sessions" | sed -n "${1}p"; }

quit_scenario() {
  echo
  echo "Scenario quit: the window of the quit question closes, then a later quit"
  eu_sandbox
  # A long turn: it still runs while the question shows.
  touch "$STATE/long-turn"
  launch_app quit
  need "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" 30 && sleep 1'
  rm -f "$STATE/long-turn"
  act test-draft
  sleep 0.3
  act test-send
  sleep 0.5
  act quit
  need "a quit asks about the running turn" 'wait_for "quit asks: [0-9]*=claude$" 10'
  shot quit-1-question
  # The session of the tab ends while the question shows: the tab closes, and its window with it.
  kill -TERM "$(zeus_pid 1)"
  need "the tab's session ends and its window closes with the question" 'wait_for "state: ended" 10 && sleep 1'
  act new-chat
  need "a new chat opens" 'wait_starts 2 && wait_count "page loaded: http://127.0.0.1" 2 20 && sleep 1'
  act quit
  local waited=0
  while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 30 ]; do sleep 0.5; waited=$((waited + 1)); done
  check "a later quit stops the new session and the app quits" '! kill -0 "$APP_PID" 2>/dev/null && wait_stops 2'
  kill -0 "$APP_PID" 2>/dev/null && kill "$APP_PID"
  APP_PID=""
  check "the quit ended with the window of its question" 'grep -q "quit cancelled: the window of the question closed" "$TRACE"'
  if [ -n "$SHOTS" ]; then cp "$TRACE" "$SHOTS/trace-quit.log"; fi
  red_button_scenario
}

# The red close button of a chat window: Cancel on the quit question keeps the app and the running turn; with no task
# in any tab (unsent text is not a task), the red close button quits the app at once, without a question, and no
# zeus session or Claude Code process is left.
red_button_scenario() {
  echo
  echo "Scenario quit: the red close button, Cancel, then a quit without tasks"
  touch "$STATE/long-turn"
  launch_app red-button
  local before
  before="$(stops)"
  need "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" 30 && sleep 1'
  act new-chat
  need "a second tab opens" 'wait_count "page loaded: http://127.0.0.1" 2 20 && sleep 1'
  rm -f "$STATE/long-turn"
  # The second tab (the last tab) runs a long turn; the first tab is idle.
  act test-draft
  sleep 0.3
  act test-send
  sleep 0.5
  act test-window-close-button
  need "the red close button asks to quit, for the Claude task of one tab only" 'wait_for "quit asks: [0-9]*=claude$" 10'
  shot red-1-quit-question
  sleep 0.5
  act test-alert:1
  check "Cancel keeps the app and every session" 'wait_for "quit cancelled" 10 && sleep 2 && kill -0 "$APP_PID" && [ "$(stops)" = "$before" ]'
  # Wait for the long turn to end (60 s), so that no tab runs a task; then leave unsent text in a tab.
  check "the long turn of the kept tab completes" 'waited=0; until grep -q " reply " "$STATE/sessions" || [ "$waited" -ge 140 ]; do sleep 0.5; waited=$((waited + 1)); done; grep -q " reply " "$STATE/sessions"'
  act test-draft
  sleep 0.5
  local asks claudes
  asks="$(grep -c "quit asks" "$TRACE")"
  claudes="$(sim_claude_pids)"
  act test-window-close-button
  local waited=0
  while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 20 ]; do sleep 0.5; waited=$((waited + 1)); done
  check "with no task, the red close button quits the app at once (took $((waited / 2)) s)" '! kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 10 ]'
  check "with no task, the red close button asks nothing" '[ "$(grep -c "quit asks" "$TRACE")" = "$asks" ]'
  kill -0 "$APP_PID" 2>/dev/null && kill "$APP_PID"
  APP_PID=""
  check "both tabs stop their zeus sessions" '[ "$(stops)" = "$((before + 2))" ]'
  check "no simulated Claude Code is left" 'wait_gone "$claudes" 3'
  if [ -n "$SHOTS" ]; then cp "$TRACE" "$SHOTS/trace-red-button.log"; fi
}
