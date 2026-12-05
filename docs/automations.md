# Zeus automations, version 1

This document is the contract between the Zeus app (`app/Sources/Zeus/Automations.swift` and `AutomationSchedule.swift`), Zeus Editor (Settings > Automations, the results page, `zeus run`) and Zeus (the read-only guard of automation sessions, `zeus.py changes`).
The three repositories ship separately: each side must work with an older version of the others (section 7 says how a page detects the app).

Consultants set up automations in Settings > Automations: a Celonis change digest, data job health, a KPI watch, or a free prompt, on a schedule, in a project.
Runs happen on the consultant's Mac, with their own Claude usage, in the mode of the project, with the same privacy rules as a chat.
Laptops are often off: a planned time that passes while the Mac is off or asleep, or while Zeus is closed, runs once as soon as the Mac is on again (at login, after a wake, or at the next app start), with the count of the times it missed.
Nothing runs in the cloud in this version.

All paths below are under `~/Library/Application Support/Zeus/` unless they start with `~` or `/`.
This folder is called `<support>` below.
All times are ISO 8601 with offset or `Z`.
All JSON files are written atomically (write to a temporary file in the same folder, then rename).

## 1. Who owns what

| Part | Owner repo | Notes |
|---|---|---|
| `<support>/automations.json` (the rules) | zeus-editor writes; the app only reads | Settings > Automations is the only editor. |
| `<support>/automation-seen.json` (read marks) | zeus-editor writes; nobody else | The results page. |
| `<support>/automation-state.json` (scheduler state) | zeus-install writes and reads | Nobody else reads it. |
| `<support>/automation-runs/<automation-id>/<run-id>/run.json` | zeus-install writes | One record per run. |
| `<support>/automation-runs/<automation-id>/<run-id>/result.json` and `result.md` | zeus-editor (`zeus run`) writes | The run's output. |
| Scheduler, catch-up, LaunchAgent, run lock, timeouts, retention | zeus-install | |
| macOS banners for results, "Continue in a new chat", banner clicks | zeus-install | |
| `zeus run` (headless run) and its prompts for the four types | zeus-editor | Same launcher env as a chat: privacy proxy, EU env, project binding. |
| `zeus --project <id>` (open a chat in a project) | zeus-editor | The app starts it in a new tab and fills the draft. |
| Settings > Automations section, results page, "Automations" entry in the project picker | zeus-editor | |
| Read-only guard for automation sessions | zeus | Keyed on `ZEUS_AUTOMATION=1`. |
| `python3 scripts/zeus.py changes --since <iso>` | zeus | Used by the change digest prompt. |

## 2. The rules: `<support>/automations.json`

```json
{
  "version": 1,
  "automations": [
    {
      "id": "a-3f2c9e1b",
      "name": "Morning job health",
      "type": "job-health",
      "project": "<project-id as in ~/Code/zeus/clients/<project-id>/project.json>",
      "mode": "standard",
      "enabled": true,
      "revision": 3,
      "createdAt": "2026-12-05T08:00:00+01:00",
      "schedule": { "kind": "daily", "times": ["07:30"], "weekdays": [1, 2, 3, 4, 5], "timeZone": "Europe/Madrid" },
      "notify": "problems",
      "settings": {}
    }
  ]
}
```

- `id`: `a-` plus 8 or more lowercase hex characters; never reused.
- `type`: one of `change-digest`, `job-health`, `kpi-watch`, `prompt`.
- `mode`: `standard` or `eu`.
  The Settings page sets it from the project's mode and the consultant's choice; the app starts the run in that mode.
- `enabled`: only `true` rules run.
- `revision`: zeus-editor adds 1 on each save that changes `schedule`, `type`, `project`, `mode` or `settings`.
  A save that changes only `name`, `notify` or `enabled` keeps it.
- `schedule`:
  - `{"kind": "daily", "times": ["HH:MM", ...], "weekdays": [0-6, ...], "timeZone": "<IANA>"}`: 0 is Sunday; `weekdays` empty or absent means every day; at least one time; times at least 60 minutes apart.
  - `{"kind": "interval", "hours": N}`: N is an integer from 1 to 168, counted from the rule's last planned time, or from `createdAt` for the first one.
- `notify`: `always` (a banner for every finished run), `problems` (a banner only when `result.json` `status` is `attention` or the run failed or was skipped), `never`.
- `settings` per type:
  - `change-digest`: `{"scope": "all" | "packages" | "knowledge-models" | "data-pools"}`, default `all`.
  - `job-health`: `{"pools": ["<pool id>", ...]}`, empty means every pool in the project.
  - `kpi-watch`: `{"knowledgeModel": "<key>", "kpis": ["<kpi id>", ...], "thresholds": {"<kpi id>": {"below": number|null, "above": number|null}}}`.
  - `prompt`: `{"prompt": "<text, at most 4000 characters>"}`.
- Unknown fields are kept by zeus-editor and ignored by the app.
- The app treats a file that does not parse, or a `version` other than 1, as unreadable: no run starts, and the scheduler state, the runs and the LaunchAgent stay as they are (a planned time that passes meanwhile runs as `catch-up` once the file can be read again); it never rewrites the file.
- A single rule that is not valid is left out (it does not run), and its runs are kept.

## 3. Scheduler (zeus-install)

- The app and the LaunchAgent both run the same tick: `Zeus.app/Contents/MacOS/Zeus --automations-tick`.
  Inside the running app, the tick also runs every 60 seconds, at app start, and on `NSWorkspace.didWakeNotification`.
- One tick at a time on the Mac: an exclusive `flock` on `<support>/automations.lock`.
  A tick that cannot take the lock exits 0 at once.
- Before any automation is saved (no `automations.json`, no `automation-state.json`, no LaunchAgent), a tick does nothing and makes no file, so the app leaves `<support>` as it is.
- The LaunchAgent tick does nothing while the Zeus app runs (the app ticks itself and sends the page events).
- No run starts while an app update installs, or without a network: before each run the tick waits up to 60 seconds for a network path; without one, the runs left are due again at the next tick and nothing is recorded.
- One run at a time: a tick runs due rules one after the other.
  Before each run, the tick reads `automations.json` again: a rule that is gone, paused, or at a new `revision` since the tick planned it does not run ("Run now" runs while the rule is in the file).
- Due: a rule is due when its next planned time is at or before now.
  After a run starts, the next planned time moves to the first planned time after now.
  The planned times that passed between the first missed one and now are counted in `missed` (0 when on time).
  So a rule missed while the laptop was off runs once at the next tick, never once per missed time.
- A rule whose `revision` changed, or that went from `enabled: false` to `true`, gets its next planned time computed from now; paused time is never replayed.
- A local time that happens twice runs once (the earlier); a local time that does not exist runs at the first valid minute after it.
- Timeout: a run that takes longer than 30 minutes of awake time is stopped (SIGTERM to its process tree, then SIGKILL after 10 seconds) and recorded as `failed` with reason `timeout`.
- A run that the app quit during, or that a crash or a power loss cut, is recorded as `failed` (reason `the Zeus app quit during the run` or `interrupted`), and its planned time is due again: the next tick (the LaunchAgent, or the next app start) runs it again as `catch-up`.
- An isolated-EU rule (section 10) waits while the EU vault is locked: nothing is recorded, and it runs at the first tick after the consultant opens an EU chat ("Run now" too).
- Retention: the app keeps the newest 50 runs per rule and deletes the folders of older runs and of rules that are no longer in `automations.json`.
- LaunchAgent `~/Library/LaunchAgents/io.github.theo-henry.zeus.automations.plist`, label `io.github.theo-henry.zeus.automations`:
  `ProgramArguments` = the app binary and `--automations-tick`, `RunAtLoad` true (runs at login), `StartInterval` 300 (launchd runs a missed interval once after wake), `ProcessType` `Background`, `LowPriorityIO` true.
  The app installs it while at least one rule has `enabled: true`, and removes it when none has.
  Each tick writes it again when the app binary path in it is not this app's.
- The tick reads the rule's `mode` and starts:
  `~/.local/bin/zeus run --automation <id> --run <run-id> --planned <iso> --missed <n> --since <iso>` (plus `--eu` for `mode: "eu"`),
  in `~/Code/zeus`, with the same environment as a chat tab (`Environment.swift`), and for Standard inside the same `sandbox-exec` read block as a Standard chat (`StandardJail.swift`).
- `stdout` and `stderr` of `zeus run` go to `output.log` and `error.log` in the run folder (owner only).
- `--since`: the `started` time of the newest run of that rule with `state: "done"`, else the rule's `createdAt`.
- `<run-id>`: `r-` plus UTC `YYYYMMDDTHHMMSSZ` of the start plus `-` plus 4 lowercase hex characters, for example `r-20261205T063000Z-9a1c`.

## 4. Run record: `run.json` (zeus-install)

```json
{
  "version": 1,
  "id": "r-20261205T063000Z-9a1c",
  "automation": "a-3f2c9e1b",
  "revision": 3,
  "trigger": "schedule",
  "planned": "2026-12-05T07:30:00+01:00",
  "started": "2026-12-05T08:12:04+01:00",
  "ended": null,
  "missed": 0,
  "state": "running",
  "exitCode": null,
  "reason": null
}
```

- `trigger`: `schedule` (`started` within 10 minutes of `planned`), `catch-up` (later than that, such as after the laptop was off or after a long run of another rule) or `manual` ("Run now", whose `planned` is its `started`).
- `state`: `running`, then one of `done`, `failed`, `skipped`.
  `skipped` means the run needs the consultant first (exit code 11) or Claude usage is used up (exit code 12).
- `reason`: one line in plain English for `failed` and `skipped`, from the last non-empty stderr line of `zeus run`, or `timeout`, `interrupted`, `the Zeus app quit during the run`, or `Zeus wrote no result.` (exit 0 without a valid `result.json`).
- A record left `running` by a crash or a power loss is set to `failed` with reason `interrupted` at the next tick.
- Banners: `notify` decides (section 2), and the app's notification settings must have notifications and banners on; the banner title is the rule `name`, the body is `summary` for a done run, `Skipped: <reason>` or `Failed: <reason>`.
  For an isolated-EU rule and for a rule whose project is protected (section 10), the body is a fixed text with no `summary` and no `reason`: `Run finished - needs attention`, `Run finished`, `Run skipped - open Zeus for details` or `Run failed - open Zeus for details`.
  A newer banner of a rule replaces its older one.

## 5. Headless run: `zeus run` (zeus-editor)

```
zeus run --automation <id> --run <run-id> --planned <iso> --missed <n> --since <iso> [--eu]
```

- Reads the rule from `<support>/automations.json`.
- Starts Claude Code with the same environment, privacy proxy and EU setup as `zeus [--eu]`, non-interactive (`claude -p`), in `~/Code/zeus`, with the session bound to the rule's `project` the same way the chat page binds it.
- Sets `ZEUS_AUTOMATION=1`, `ZEUS_AUTOMATION_ID=<id>` and `ZEUS_AUTOMATION_RUN=<run-id>` for the Claude Code process and its hooks.
- Builds the prompt from the rule's `type` and `settings` and from `--since` and `--missed`.
  The prompts use only read-only Zeus commands:
  - `job-health`: `ocpm health --days <days since --since, at least 1>` and `ocpm freshness`.
  - `kpi-watch`: `view-context --knowledge-model <key> --kpi <id> --refresh`, compared with the previous run's `result.json` `values`.
  - `change-digest`: `changes --since <iso>`.
  - `prompt`: the consultant's text, after a fixed preface that says the run is scheduled, read-only and unattended.
- Writes into `<support>/automation-runs/<automation-id>/<run-id>/` (the folder exists; the app made it):
  - `result.md`: the result for the consultant, Markdown, at most 20 000 characters.
  - `result.json`:
    ```json
    { "version": 1, "status": "ok", "summary": "All 6 data jobs ran; last load 06:58.", "sessionId": "<claude session id>", "values": {} }
    ```
    `status`: `ok` (nothing needs the consultant) or `attention` (a failure, a threshold crossed, or changes found).
    `summary`: one line, at most 140 characters; the app shows it in the banner.
    `values`: for `kpi-watch`, `{"<kpi id>": number}`, so the next run can compare; else `{}`.
- Exit codes:
  - `0`: done; `result.json` and `result.md` are written.
  - `10`: the rule or its project is missing or not valid (no retry until the rule changes).
  - `11`: needs the consultant first: Celonis sign-in, Google sign-in for EU, EU vault locked, EU data access off, or a protected project whose privacy file cannot be read.
  - `12`: Claude usage limit reached.
  - `1`: any other error.
  - For every code other than 0, the last non-empty line on stderr is one plain sentence for the consultant.
- Never asks a question and never waits for input.
- The run's Claude session is not shown in the chat History list and its feedback is not sent.

## 6. Open a chat from a result: `zeus --project` (zeus-editor)

```
zeus [--eu] --no-open --project <project-id>
```

- Starts an interactive chat as today, with that project already chosen (no project picker).
- zeus-editor lists `--project` in `zeus --help`; the app sends it only after the page asked for it (section 7), so an older Zeus Editor never gets it.
- The app fills the composer of the new tab with the draft itself, with the same code that puts a tab's unsent text back after an app update (`ChatWindow.restoreDraft`): a first line `Automation "<name>", run of <local date and time>:`, an empty line, then `result.md`.
  The draft is not sent until the consultant sends it.
- The app starts the tab in the rule's mode.

## 7. Bridge between the page and the app

Same transport as `docs/notification-bridge.md` in zeus-install: only the main frame of a page on `127.0.0.1` or `localhost` can post.

- Detection: at document start the app sets `window.zeusApp.automations = { version: 1 }` (frozen).
  A page shows the Settings section and the results page controls only when `window.zeusApp?.automations?.version >= 1`.
  Outside the app (browser), the Settings section shows "Automations need the Zeus app" and edits nothing.
- Page to app: `window.webkit.messageHandlers.zeusApp.postMessage(message)`, a plain object with a `type` that starts with `automation`:

| Message | Fields | What the app does |
| --- | --- | --- |
| `automations-changed` | none | Reads `automations.json` again now (it also watches the file), updates the LaunchAgent, and answers with `automations-status` |
| `automation-run-now` | `automation` | Starts a run with trigger `manual` (after any run in progress), then sends `automation-run-started` |
| `automation-open-chat` | `automation`, `run` | Opens a new chat tab as in section 6 |
| `automations-status` | none | Answers with `automations-status` at once, also during a run |

- App to page: the app calls `window.zeusAutomations?.onEvent?.(event)` in the main frame of every chat page:

| Event | Fields |
| --- | --- |
| `automations-status` | `agent` (`true` when the LaunchAgent is installed), `running` (`{automation, run}` or `null`), `error` (string or absent: the last read error of `automations.json`) |
| `automation-run-started` | `automation`, `run` |
| `automation-run-ended` | `automation`, `run`, `state` (`done`, `failed`, `skipped`) |
| `automation-show` | `automation`, `run`: the consultant clicked a banner; the page opens the results page at that run; for an isolated-EU rule only an EU chat page gets it |

- For `automation-show`, the app brings the front chat tab forward and sends the event to it; with no chat tab open, it opens a new Standard chat tab and sends the event after the page sent `chat-ready`.
  For a run of an isolated-EU rule (or of a rule that is no longer in `automations.json` while the EU profile isolates), the app sends it only to an EU chat tab: the front one, else an open EU tab, else a new EU chat (Touch ID opens the vault first); never to a Standard tab, and it never opens a Standard chat for it.
- Pages ignore event types and fields that they do not know.

## 8. Read marks: `<support>/automation-seen.json` (zeus-editor)

```json
{ "version": 1, "seen": ["r-20261205T063000Z-9a1c"] }
```

- The results page marks a run seen when it shows it.
- The project picker's "Automations" entry shows the count of runs that are not seen and whose `state` is not `running`.

## 9. Read-only guard (zeus)

When `ZEUS_AUTOMATION=1`:
- The PreToolUse guard refuses every Celonis write: `execute --approval`, `push-view`, deletes, `project …`, `eu-access …`, and any command that the capabilities list marks as a write.
- It refuses `AskUserQuestion` and Zeus Editor questions, with the message "Scheduled runs cannot ask; say what you need in the result."
- The session record carries `"automation": "<id>"`, so feedback, notices and History skip it.
- `python3 scripts/zeus.py changes --since <iso>` reads only; it saves a metadata snapshot under `clients/<project>/.zeus/snapshots/` (git-ignored) and prints what changed since the newest snapshot at or before `--since` (packages, Knowledge Models by `changeDate`, data pool jobs and schedules), or says that no older snapshot exists yet.

## 10. Privacy rules that apply to all three sides

- Results, run records and snapshots stay on the Mac; nothing is sent to email, Slack or any cloud in this version.
- A protected project (Client names) runs through the same privacy proxy as a chat; a run never starts without it.
- macOS banners are stored outside the EU vault and can show on the lock screen: the banner of an isolated-EU rule or of a protected project has a fixed body with no result text (section 4).
  The app reads protection from the Zeus Editor privacy store, `~/.zeus-privacy/` (or `ZEUS_PRIVACY_HOME`), one `<workspace hash>.json` per workspace: a project is protected when a file has `projects.<project-id>.enabled` set to `true`.
  When that folder exists and a `.json` file in it cannot be read or parsed, every project counts as protected.
  The app reads only that field and never logs, keeps or sends any other content of these files.
- An `eu` rule runs only in EU mode; an isolated-EU rule (`isolation: true` in the EU profile) writes its results under `~/.zeus/eu/automation-runs/` in place of `<support>/automation-runs/`, and waits while the vault is locked (section 3).
