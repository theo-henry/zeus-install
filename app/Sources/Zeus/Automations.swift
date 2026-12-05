import AppKit
import Darwin
import Network
import UserNotifications
import WebKit

/// Settings > Automations: the scheduler of the rules that Zeus Editor saves, and their runs. Contract: docs/automations.md.
///
/// One tick plans the due rules (`AutomationPlanner`) and runs them one after the other with `zeus run`, in the mode of
/// each rule, with the environment and the read block of a chat (`ShellEnvironment`, `StandardJail`). The running app
/// ticks every minute, at its start, and after the Mac wakes. While the app is closed, a LaunchAgent starts the same tick
/// (`Zeus --automations-tick`) at login and every 5 minutes, which launchd runs once after the Mac wakes. So a rule that
/// was due while the laptop was off or asleep runs as soon as it is on again, also without the app.
///
/// Only one tick runs at a time on the Mac (a `flock`), and the LaunchAgent leaves the ticks to the app while it runs.
/// The LaunchAgent is installed only while a rule is turned on: a Mac without automations has no process of Zeus outside
/// the app.
final class AutomationCenter {
    static let shared = AutomationCenter()

    /// A run takes at most this long (wall time while the Mac is awake), then it stops. Debug builds:
    /// ZEUS_APP_TEST_RUN_LIMIT in seconds, for the tests.
    static let runLimit: TimeInterval = DebugEnvironment.value("ZEUS_APP_TEST_RUN_LIMIT").flatMap(TimeInterval.init) ?? 30 * 60
    /// The newest runs that each rule keeps.
    static let keptRuns = 50
    /// A run waits at most this long for a network (after a wake, Wi-Fi comes back late).
    static let networkWait: TimeInterval = 60

    enum Folder {
        static var rules: String { Paths.appSupport + "/automations.json" }
        static var state: String { Paths.appSupport + "/automation-state.json" }
        static var lock: String { Paths.appSupport + "/automations.lock" }
        static var runs: String { Paths.appSupport + "/automation-runs" }
        /// Isolated EU keeps EU data in the EU vault, also the results of EU rules.
        static var euRuns: String { EUVault.mountPoint + "/automation-runs" }

        static func runs(for rule: AutomationRule) -> String {
            rule.isolatedEU ? euRuns : runs
        }
    }

    /// The chat pages, which get every event (`window.zeusAutomations.onEvent`), with the pages that posted a message.
    var chatPages: (() -> [WKWebView])?
    /// Main queue: a new chat in a project, filled with a result (`automation-open-chat`).
    var openChat: ((AutomationRule, String, String) -> Void)?
    /// Main queue: a banner click (`automation-show`); true when only an EU tab may show the run.
    var showRun: ((String, String, Bool) -> Void)?

    private let queue = DispatchQueue(label: "zeus.automations", qos: .utility)
    private let stateLock = NSLock()
    private var blocked = true
    private var manual: [String] = []
    private var current: (rule: String, run: String, process: Process)?
    private var stopping = false
    private var started = false
    private var timer: Timer?
    private var watcher: DispatchSourceFileSystemObject?
    private var lastError: String?
    private let pages = NSHashTable<WKWebView>.weakObjects()
    /// Debug builds: ZEUS_APP_TEST_NOW is the time of the ticks (ISO 8601), for the tests.
    private let fixedNow: Date? = DebugEnvironment.value("ZEUS_APP_TEST_NOW").flatMap(AutomationTime.parse)

    private var now: Date { fixedNow ?? Date() }

    // MARK: In the app

    /// At the start of Zeus (after the update check at launch): from now on the app ticks.
    func startInApp() {
        stateLock.lock()
        started = true
        blocked = false
        stateLock.unlock()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in
            Trace.log("automations: the Mac woke")
            self?.tick()
        }
        watchRules()
        tick()
    }

    /// True while an update installs: no run starts then, and the runs that are due wait for the next tick.
    func setSessionsBlocked(_ value: Bool) {
        stateLock.lock()
        let changed = blocked != value
        blocked = value
        stateLock.unlock()
        if changed, !value { tick() }
    }

    private var sessionsBlocked: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return blocked
    }

    func tick() {
        stateLock.lock()
        let ready = started && !stopping
        stateLock.unlock()
        guard ready else { return }
        queue.async { [weak self] in self?.runTick(inApp: true) }
    }

    /// The app quits: the run in progress stops, and the next tick (the LaunchAgent, or the next app start) runs it again.
    func stopForQuit() {
        stateLock.lock()
        stopping = true
        let running = current
        stateLock.unlock()
        timer?.invalidate()
        guard let running else { return }
        Trace.log("automations: app quits during run \(running.run)")
        stopProcess(running.process)
    }

    /// The rules file changes (Zeus Editor saved it): a tick reads it again and updates the LaunchAgent.
    private func watchRules() {
        watcher?.cancel()
        let folder = Paths.appSupport
        let descriptor = open(folder, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
        var last = Self.modified(Folder.rules)
        source.setEventHandler { [weak self] in
            let changed = Self.modified(Folder.rules)
            guard changed != last else { return }
            last = changed
            Trace.log("automations: rules changed")
            self?.tick()
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
    }

    private static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    // MARK: Without the app (LaunchAgent)

    /// `Zeus --automations-tick`: one tick when the app does not run, then the process ends.
    static func headlessTick() -> Int32 {
        let me = getpid()
        if let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { $0.processIdentifier != me }) {
            Trace.log("automations: headless tick: the app runs, it ticks itself")
            return 0
        }
        let center = AutomationCenter.shared
        center.stateLock.lock()
        center.started = true
        center.blocked = false
        center.stateLock.unlock()
        center.runTick(inApp: false)
        return 0
    }

    // MARK: Tick

    private func runTick(inApp: Bool) {
        // No automations yet (no rules file, no state, no LaunchAgent): the tick has nothing to do and makes no file,
        // so that a Mac without automations keeps the Zeus folder as it is. Run now needs a rule, so it has none either.
        if Self.noAutomations {
            stateLock.lock()
            lastError = nil
            manual = []
            stateLock.unlock()
            if inApp { sendStatus() }
            return
        }
        let lockFile = open(Folder.lock, O_RDWR | O_CREAT, 0o600)
        guard lockFile >= 0 else { Trace.log("automations: no lock file"); return }
        defer { close(lockFile) }
        guard flock(lockFile, LOCK_EX | LOCK_NB) == 0 else {
            Trace.log("automations: another tick runs")
            return
        }
        defer { flock(lockFile, LOCK_UN) }

        let parsed = Self.readRules()
        let error = parsed.errors.first
        stateLock.lock()
        let errorChanged = error != lastError
        lastError = error
        stateLock.unlock()
        if errorChanged, error != nil { Trace.log("automations: \(parsed.errors.joined(separator: "; "))") }
        // A file that can not be read keeps the state, Run now, the runs and the LaunchAgent as they are.
        guard !parsed.unreadable else {
            if inApp { sendStatus() }
            return
        }
        var state = loadState()
        recoverInterrupted(rules: parsed.rules, state: &state)
        let (due, next) = AutomationPlanner.plan(rules: parsed.rules, state: state, now: now)
        state = next
        saveState(state)

        stateLock.lock()
        let wanted = manual
        manual = []
        stateLock.unlock()
        var runs = due.map { (item: $0, manual: false) }
        for id in wanted {
            guard let rule = parsed.rules.first(where: { $0.id == id }) else { continue }
            runs.append((AutomationDue(rule: rule, planned: now, missed: 0), true))
        }

        var latest = parsed
        for (index, entry) in runs.enumerated() {
            stateLock.lock()
            let halt = stopping || blocked
            stateLock.unlock()
            var wait: String? = halt ? "app busy" : waitForNetwork() ? nil : "no network"
            if wait == nil {
                // A run of an earlier rule can take long: the rule must still be as it was planned.
                latest = Self.readRules()
                if latest.unreadable { wait = "rules file not readable" }
            }
            if let wait {
                // Not now: each run left is due again at the next tick (Run now too), and nothing is recorded.
                for left in runs[index...] { requeue(left.item, manual: left.manual, state: &state) }
                saveState(state)
                Trace.log("automations: \(runs.count - index) runs wait for the next tick (\(wait))")
                break
            }
            guard let rule = latest.rules.first(where: { $0.id == entry.item.rule.id }),
                  entry.manual || (rule.enabled && rule.revision == entry.item.rule.revision) else {
                Trace.log("automations: \(entry.item.rule.id) changed during the tick: its run does not start")
                continue
            }
            let item = AutomationDue(rule: rule, planned: entry.item.planned, missed: entry.item.missed)
            run(item, manual: entry.manual, state: &state)
            saveState(state)
        }
        // A file that can not be read keeps the runs and the LaunchAgent as they are.
        if !latest.unreadable {
            prune(latest)
            AutomationAgent.sync(needed: latest.rules.contains(where: \.enabled))
        }
        if inApp { sendStatus() }
    }

    /// True when no automation was ever saved on this Mac: no rules file, no state file, and no LaunchAgent.
    private static var noAutomations: Bool {
        let manager = FileManager.default
        return !manager.fileExists(atPath: Folder.rules) && !manager.fileExists(atPath: Folder.state) && !AutomationAgent.installed
    }

    private static func readRules() -> AutomationRules {
        AutomationRules.parse(FileManager.default.contents(atPath: Folder.rules))
    }

    /// A run that does not start now starts at the next tick: Run now goes back into its queue, a planned time is due again.
    private func requeue(_ item: AutomationDue, manual isManual: Bool, state: inout AutomationState) {
        if isManual {
            stateLock.lock()
            if !manual.contains(item.rule.id) { manual.append(item.rule.id) }
            stateLock.unlock()
        } else {
            AutomationPlanner.again(item.planned, rule: item.rule.id, in: &state)
        }
    }

    /// Runs one rule and records it. A run that waits for the EU vault, or that the app quit during, is due again in `state`.
    private func run(_ item: AutomationDue, manual isManual: Bool, state: inout AutomationState) {
        let rule = item.rule
        if rule.isolatedEU, !EUVault.isOpen {
            // The data and the results of an isolated EU rule are in the EU vault, which only the app opens (Touch ID).
            // The run waits, and starts at the first tick after the consultant opens an EU chat.
            Trace.log("automations: \(rule.id) waits for the EU vault")
            requeue(item, manual: isManual, state: &state)
            return
        }
        let started = now
        let planned = isManual ? started : item.planned
        let trigger = isManual ? "manual" : AutomationPlanner.trigger(planned: planned, started: started)
        let runID = AutomationPlanner.runID(started: started)
        let folder = Folder.runs(for: rule) + "/" + rule.id + "/" + runID
        var record = AutomationRunRecord(id: runID, automation: rule.id, revision: rule.revision, trigger: trigger,
                                         planned: planned, started: started, missed: item.missed)
        do {
            try Self.makeFolder(folder)
        } catch {
            Trace.log("automations: \(rule.id) no run folder: \(error.localizedDescription)")
            return
        }
        record.write(to: folder)
        stateLock.lock()
        let quitting = stopping
        stateLock.unlock()
        if quitting { return }
        send(["type": "automation-run-started", "automation": rule.id, "run": runID])
        Trace.log("automations: run \(runID) of \(rule.id) (\(trigger), missed \(item.missed))")

        var arguments = ["run", "--automation", rule.id, "--run", runID, "--planned", AutomationTime.text(planned),
                         "--missed", String(item.missed), "--since", AutomationTime.text(since(rule))]
        if rule.mode == .eu { arguments.append("--eu") }
        var executable = Paths.zeusCommand
        if rule.mode == .standard {
            do {
                let launch = try StandardJail.launch(command: Paths.zeusCommand, arguments: arguments)
                executable = launch.executable
                arguments = launch.arguments
            } catch {
                record.finish(state: "failed", exitCode: nil, reason: error.localizedDescription, at: now)
                record.write(to: folder)
                notifyEnded(rule, record: record, summary: nil, attention: true)
                return
            }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: Paths.workspace)
        process.environment = ShellEnvironment.make()
        process.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: folder + "/output.log", contents: nil, attributes: [.posixPermissions: 0o600])
        FileManager.default.createFile(atPath: folder + "/error.log", contents: nil, attributes: [.posixPermissions: 0o600])
        process.standardOutput = FileHandle(forWritingAtPath: folder + "/output.log")
        process.standardError = FileHandle(forWritingAtPath: folder + "/error.log")
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do {
            try process.run()
        } catch {
            record.finish(state: "failed", exitCode: nil, reason: "Zeus did not start: \(error.localizedDescription)", at: now)
            record.write(to: folder)
            notifyEnded(rule, record: record, summary: nil, attention: true)
            return
        }
        stateLock.lock()
        current = (rule.id, runID, process)
        stateLock.unlock()
        // DispatchTime does not count while the Mac sleeps: a sleep during a run does not use up its time.
        var timedOut = false
        if ended.wait(timeout: .now() + Self.runLimit) == .timedOut {
            timedOut = true
            Trace.log("automations: run \(runID) took too long")
            stopProcess(process)
            ended.wait()
        }
        stateLock.lock()
        current = nil
        let quit = stopping
        stateLock.unlock()

        let code = process.terminationStatus
        let reason = Self.lastLine(folder + "/error.log")
        let result = AutomationResult.read(folder)
        if quit, !timedOut {
            record.finish(state: "failed", exitCode: code, reason: "the Zeus app quit during the run", at: now)
            record.write(to: folder)
            requeue(item, manual: isManual, state: &state)
            return
        }
        if timedOut {
            record.finish(state: "failed", exitCode: code, reason: "timeout", at: now)
        } else if code == 0, result != nil {
            record.finish(state: "done", exitCode: code, reason: nil, at: now)
        } else if code == 0 {
            record.finish(state: "failed", exitCode: code, reason: "Zeus wrote no result.", at: now)
        } else if code == 11 || code == 12 {
            record.finish(state: "skipped", exitCode: code, reason: reason ?? (code == 12 ? "Claude usage limit reached." : "Zeus needs you first."), at: now)
        } else {
            record.finish(state: "failed", exitCode: code, reason: reason ?? "Zeus stopped with exit code \(code).", at: now)
        }
        record.write(to: folder)
        Trace.log("automations: run \(runID) \(record.state) exit=\(code)")
        notifyEnded(rule, record: record, summary: result?.summary, attention: result?.attention ?? true)
        return
    }

    /// The start of the newest done run of the rule, else its creation: what `--since` covers.
    private func since(_ rule: AutomationRule) -> Date {
        let folder = Folder.runs(for: rule) + "/" + rule.id
        let runs = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter(AutomationPlanner.validRunID).sorted(by: >)
        for run in runs {
            if let record = AutomationRunRecord.read(folder + "/" + run), record.state == "done" { return record.started }
        }
        return rule.createdAt
    }

    /// A run record left `running` by a crash, a power loss, or a quit: failed, and its planned time is due again.
    private func recoverInterrupted(rules: [AutomationRule], state: inout AutomationState) {
        for rule in rules {
            let folder = Folder.runs(for: rule) + "/" + rule.id
            guard let newest = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
                .filter(AutomationPlanner.validRunID).max(),
                var record = AutomationRunRecord.read(folder + "/" + newest), record.state == "running" else { continue }
            record.finish(state: "failed", exitCode: nil, reason: "interrupted", at: now)
            record.write(to: folder + "/" + newest)
            if record.trigger != "manual" { AutomationPlanner.again(record.planned, rule: rule.id, in: &state) }
            Trace.log("automations: run \(newest) of \(rule.id) was interrupted")
        }
    }

    private func stopProcess(_ process: Process) {
        let tree = ProcessTree.now().subtree(of: process.processIdentifier)
        ProcessTree.signal(tree, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            let left = ProcessTree.alive(tree)
            if !left.isEmpty { ProcessTree.signal(left, SIGKILL) }
        }
    }

    /// Waits up to `networkWait` for a network path; true when there is one.
    private func waitForNetwork() -> Bool {
        #if DEBUG
        if DebugEnvironment.value("ZEUS_APP_TEST_OFFLINE") == "1" { return false }
        #endif
        let monitor = NWPathMonitor()
        let ready = DispatchSemaphore(value: 0)
        let found = NSLock()
        var online = false
        monitor.pathUpdateHandler = { path in
            found.lock()
            defer { found.unlock() }
            if path.status == .satisfied, !online {
                online = true
                ready.signal()
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        _ = ready.wait(timeout: .now() + Self.networkWait)
        monitor.cancel()
        found.lock()
        defer { found.unlock() }
        return online
    }

    // MARK: Files

    private func loadState() -> AutomationState {
        guard let data = FileManager.default.contents(atPath: Folder.state) else { return AutomationState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(AutomationState.self, from: data)) ?? AutomationState()
    }

    private func saveState(_ state: AutomationState) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: URL(fileURLWithPath: Folder.state), options: .atomic)
    }

    static func makeFolder(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    static func lastLine(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let text = String(decoding: data.suffix(4000), as: UTF8.self)
        guard let line = text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { !$0.isEmpty }) else {
            return nil
        }
        return String(line.prefix(300))
    }

    /// Keeps the newest `keptRuns` runs of each rule, and removes the runs of rules that are gone. A rules file that can
    /// not be read removes nothing.
    private func prune(_ parsed: AutomationRules) {
        let manager = FileManager.default
        let fileExists = manager.fileExists(atPath: Folder.rules)
        var roots = [Folder.runs]
        if EUVault.isOpen { roots.append(Folder.euRuns) }
        for root in roots {
            for ruleID in (try? manager.contentsOfDirectory(atPath: root)) ?? [] where AutomationRule.validID(ruleID) {
                let folder = root + "/" + ruleID
                // A rule that is in the file but not valid (an error) keeps its runs.
                let gone = fileExists && parsed.errors.isEmpty && !parsed.rules.contains(where: { $0.id == ruleID })
                let runs = ((try? manager.contentsOfDirectory(atPath: folder)) ?? []).filter(AutomationPlanner.validRunID).sorted(by: >)
                let removed = gone ? runs : Array(runs.dropFirst(Self.keptRuns))
                for run in removed {
                    if AutomationRunRecord.read(folder + "/" + run)?.state == "running" { continue }
                    try? manager.removeItem(atPath: folder + "/" + run)
                }
                if gone, ((try? manager.contentsOfDirectory(atPath: folder)) ?? []).isEmpty { try? manager.removeItem(atPath: folder) }
            }
        }
    }

    // MARK: Pages and banners

    private func notifyEnded(_ rule: AutomationRule, record: AutomationRunRecord, summary: String?, attention: Bool) {
        send(["type": "automation-run-ended", "automation": rule.id, "run": record.id, "state": record.state])
        let problem = record.state != "done" || attention
        switch rule.notify {
        case .never: return
        case .problems where !problem: return
        default: break
        }
        // macOS keeps banners outside the EU vault and shows them on the lock screen: no result text of an isolated EU
        // rule or of a protected project goes into one.
        let generic = rule.isolatedEU || PrivacyStore.isProtected(project: rule.project)
        let body: String
        switch (record.state, generic) {
        case ("done", true): body = attention ? "Run finished - needs attention" : "Run finished"
        case ("done", false): body = summary ?? "Done."
        case ("skipped", true): body = "Run skipped - open Zeus for details"
        case ("skipped", false): body = "Skipped: " + (record.reason ?? "Zeus needs you first.")
        case (_, true): body = "Run failed - open Zeus for details"
        default: body = "Failed: " + (record.reason ?? "unknown error")
        }
        AutomationBanner.post(title: rule.name.isEmpty ? "Zeus automation" : rule.name, body: body, automation: rule.id, run: record.id)
    }

    private func send(_ event: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let data = try? JSONSerialization.data(withJSONObject: event),
                  let json = String(data: data, encoding: .utf8) else { return }
            var targets = self.chatPages?() ?? []
            for page in self.pages.allObjects where !targets.contains(where: { $0 === page }) { targets.append(page) }
            for page in targets { page.evaluateJavaScript("window.zeusAutomations?.onEvent?.(\(json)); void 0") }
        }
    }

    private func sendStatus() {
        stateLock.lock()
        let running: Any = current.map { ["automation": $0.rule, "run": $0.run] } ?? NSNull()
        let error = lastError
        stateLock.unlock()
        var event: [String: Any] = ["type": "automations-status", "agent": AutomationAgent.installed, "running": running]
        if let error { event["error"] = error }
        send(event)
    }

    /// The page bridge (docs/automations.md). Returns false for every other message.
    func handle(_ body: Any, from webView: WKWebView?) -> Bool {
        guard let message = body as? [String: Any], let type = message["type"] as? String, type.hasPrefix("automation") else { return false }
        guard let webView, let url = webView.url, ["http", "https"].contains(url.scheme ?? ""), WebViewHandler.isLocal(url) else { return true }
        pages.add(webView)
        switch type {
        case "automations-changed":
            tick()
        case "automations-status":
            sendStatus()
        case "automation-run-now":
            guard let id = message["automation"] as? String, AutomationRule.validID(id) else { return true }
            stateLock.lock()
            if !manual.contains(id) { manual.append(id) }
            stateLock.unlock()
            Trace.log("automations: run now \(id)")
            tick()
        case "automation-open-chat":
            guard let id = message["automation"] as? String, AutomationRule.validID(id),
                  let run = message["run"] as? String, AutomationPlanner.validRunID(run) else { return true }
            openChat(automation: id, run: run)
        default:
            break
        }
        return true
    }

    /// A new chat in the rule's project and mode, with the run's result in its message box (not sent).
    private func openChat(automation id: String, run: String) {
        guard let rule = Self.readRules().rules.first(where: { $0.id == id }) else {
            Trace.log("automations: open chat: no rule \(id)")
            return
        }
        let folder = Folder.runs(for: rule) + "/" + id + "/" + run
        let result = FileManager.default.contents(atPath: folder + "/result.md").map { String(decoding: $0.prefix(20000), as: UTF8.self) } ?? ""
        let started = AutomationRunRecord.read(folder)?.started ?? now
        let when = DateFormatter.localizedString(from: started, dateStyle: .medium, timeStyle: .short)
        let draft = "Automation \"\(rule.name)\", run of \(when):\n\n" + result
        openChat?(rule, rule.project, draft)
    }

    func bannerClicked(automation: String, run: String) {
        guard AutomationRule.validID(automation), AutomationPlanner.validRunID(run) else { return }
        // A rule that is gone may have been an isolated EU rule: then too only an EU tab shows the run.
        let rule = Self.readRules().rules.first(where: { $0.id == automation })
        showRun?(automation, run, EUProfile.isolated && (rule?.mode ?? .eu) == .eu)
    }
}

extension AutomationRule {
    /// An EU rule while the EU profile isolates EU data: its data and results stay in the EU vault.
    var isolatedEU: Bool { mode == .eu && EUProfile.isolated }
}

/// The privacy store of Zeus Editor (Client names): `~/.zeus-privacy/` or ZEUS_PRIVACY_HOME, one JSON file per workspace.
/// Only `projects.<id>.enabled` is read; nothing else of these files (they hold client names) is kept or logged.
enum PrivacyStore {
    static var folder: String {
        ProcessInfo.processInfo.environment["ZEUS_PRIVACY_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? Paths.home + "/.zeus-privacy"
    }

    /// True when a file names the project as protected, or when the store exists but a file of it can not be read.
    static func isProtected(project: String) -> Bool {
        let manager = FileManager.default
        var isFolder: ObjCBool = false
        guard manager.fileExists(atPath: folder, isDirectory: &isFolder) else { return false }
        guard isFolder.boolValue, let names = try? manager.contentsOfDirectory(atPath: folder) else { return true }
        var found = false
        for name in names where name.hasSuffix(".json") {
            guard let data = manager.contents(atPath: folder + "/" + name),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return true }
            let projects = object["projects"] as? [String: Any]
            if (projects?[project] as? [String: Any])?["enabled"] as? Bool == true { found = true }
        }
        return found
    }
}

/// `run.json` of a run (docs/automations.md); only the app writes it.
struct AutomationRunRecord {
    var id: String
    var automation: String
    var revision: Int
    var trigger: String
    var planned: Date
    var started: Date
    var ended: Date?
    var missed: Int
    var state = "running"
    var exitCode: Int32?
    var reason: String?

    init(id: String, automation: String, revision: Int, trigger: String, planned: Date, started: Date, missed: Int) {
        self.id = id
        self.automation = automation
        self.revision = revision
        self.trigger = trigger
        self.planned = planned
        self.started = started
        self.missed = missed
    }

    mutating func finish(state: String, exitCode: Int32?, reason: String?, at time: Date) {
        self.state = state
        self.exitCode = exitCode
        self.reason = reason
        ended = time
    }

    var object: [String: Any] {
        ["version": 1, "id": id, "automation": automation, "revision": revision, "trigger": trigger,
         "planned": AutomationTime.text(planned), "started": AutomationTime.text(started),
         "ended": ended.map { AutomationTime.text($0) } ?? NSNull(), "missed": missed, "state": state,
         "exitCode": exitCode.map { Int($0) } ?? NSNull(), "reason": reason ?? NSNull()]
    }

    func write(to folder: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
        let url = URL(fileURLWithPath: folder + "/run.json")
        try? data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    static func read(_ folder: String) -> AutomationRunRecord? {
        guard let data = FileManager.default.contents(atPath: folder + "/run.json"),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = object["id"] as? String, let automation = object["automation"] as? String,
              let planned = (object["planned"] as? String).flatMap(AutomationTime.parse),
              let started = (object["started"] as? String).flatMap(AutomationTime.parse) else { return nil }
        var record = AutomationRunRecord(id: id, automation: automation, revision: (object["revision"] as? NSNumber)?.intValue ?? 0,
                                         trigger: object["trigger"] as? String ?? "schedule", planned: planned, started: started,
                                         missed: (object["missed"] as? NSNumber)?.intValue ?? 0)
        record.state = object["state"] as? String ?? "running"
        record.ended = (object["ended"] as? String).flatMap(AutomationTime.parse)
        record.exitCode = (object["exitCode"] as? NSNumber).map { Int32(truncating: $0) }
        record.reason = object["reason"] as? String
        return record
    }
}

/// `result.json` that `zeus run` writes.
struct AutomationResult {
    let attention: Bool
    let summary: String?

    static func read(_ folder: String) -> AutomationResult? {
        guard let data = FileManager.default.contents(atPath: folder + "/result.json"),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let status = object["status"] as? String, ["ok", "attention"].contains(status) else { return nil }
        let summary = (object["summary"] as? String).map { String($0.prefix(140)) }.flatMap { $0.isEmpty ? nil : $0 }
        return AutomationResult(attention: status == "attention", summary: summary)
    }
}

/// The macOS banner of a finished run: as the notification settings say (on, banners on), never a question for the
/// banner permission (a tab asks for it). A newer banner of the same rule replaces the older one. A click opens the
/// results page at that run (`TabNotifier` gets the click).
enum AutomationBanner {
    static func post(title: String, body: String, automation: String, run: String) {
        let settings = Preferences.notifySettings(soundIDs: TabNotifier.sounds.map(\.id))
        guard settings.enabled, settings.banners else { return }
        #if DEBUG
        if DebugEnvironment.value("ZEUS_APP_TEST_NOTIFY") == "trace" {
            Trace.log("notify: automation banner \(title) | \(body)")
            return
        }
        #endif
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        let done = DispatchSemaphore(value: 0)
        center.getNotificationSettings { current in
            guard current.authorizationStatus == .authorized || current.authorizationStatus == .provisional else {
                done.signal()
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.userInfo = ["automation": automation, "run": run]
            let request = UNNotificationRequest(identifier: "zeus-automation-" + automation, content: content, trigger: nil)
            center.add(request) { error in
                Trace.log(error.map { "notify: automation banner failed: \($0.localizedDescription)" } ?? "notify: automation banner \(title) | \(body)")
                done.signal()
            }
        }
        // The LaunchAgent process ends after its tick: the banner must be handed to macOS first.
        _ = done.wait(timeout: .now() + 5)
    }
}

/// The LaunchAgent that runs the ticks while the app is closed (docs/automations.md): installed while a rule is turned
/// on, removed when none is.
enum AutomationAgent {
    static let label = "io.github.theo-henry.zeus.automations"
    static var plistPath: String { Paths.home + "/Library/LaunchAgents/" + label + ".plist" }

    static var installed: Bool { FileManager.default.fileExists(atPath: plistPath) }

    /// The agent's file for this app copy.
    static func plist(executable: String) -> Data? {
        let object: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "--automations-tick"],
            "RunAtLoad": true,
            "StartInterval": 300,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
        return try? PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    }

    private static var traceOnly: Bool {
        #if DEBUG
        return ["trace", "self-kill"].contains(DebugEnvironment.value("ZEUS_APP_TEST_LAUNCHCTL"))
        #else
        return false
        #endif
    }

    static func sync(needed: Bool) {
        let manager = FileManager.default
        // The LaunchAgent's own tick ends at its bootout: each file change comes before the bootout.
        if !needed {
            guard installed else { return }
            try? manager.removeItem(atPath: plistPath)
            Trace.log("automations: LaunchAgent removed")
            launchctl(["bootout", "gui/\(getuid())/\(label)"])
            return
        }
        // Only an app in a bundle: a binary of `swift build` is not what the agent should start.
        guard let executable = Bundle.main.executablePath, Bundle.main.bundleURL.pathExtension == "app" || traceOnly,
              let data = plist(executable: executable) else { return }
        if manager.contents(atPath: plistPath) == data { return }
        try? manager.createDirectory(atPath: (plistPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let replaced = installed
        do {
            try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)
        } catch {
            Trace.log("automations: LaunchAgent not written: \(error.localizedDescription)")
            return
        }
        if replaced { launchctl(["bootout", "gui/\(getuid())/\(label)"]) }
        launchctl(["bootstrap", "gui/\(getuid())", plistPath])
        Trace.log("automations: LaunchAgent installed for \(executable)")
    }

    private static func launchctl(_ arguments: [String]) {
        if traceOnly {
            Trace.log("launchctl \(arguments.joined(separator: " "))")
            #if DEBUG
            // As launchd does with the LaunchAgent's own tick: its bootout ends it.
            if arguments.first == "bootout", DebugEnvironment.value("ZEUS_APP_TEST_LAUNCHCTL") == "self-kill" { kill(getpid(), SIGTERM) }
            #endif
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            Trace.log("automations: launchctl failed: \(error.localizedDescription)")
        }
    }
}
