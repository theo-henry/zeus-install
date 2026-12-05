import AppKit

/// The app update while Zeus runs: the checks in the background and the update button of the title bar.
///
/// After the launch check, the app reads its releases again in the background (`UpdateSchedule`): every 4 hours while it
/// runs, after each wake of the Mac, and soon after a launch check that got no answer. It installs nothing by itself.
/// When a newer release exists, each chat window shows the update button (`UpdateButton`) in its title bar; its pop-up
/// says what is new, and "Update and Restart" runs the update of the settings (`AppUpdate`), which waits until no tab
/// works, keeps the tabs, swaps the app, and starts the new copy with the same tabs. Zeus > Check for Updates… reads
/// the releases at once and shows the result, also an error, in the same pop-up.
///
/// The result of the last check is in `update-check.json` (`UpdateCheckRecord`), which the settings of the Zeus pages
/// also get. A failed check never says "up to date", and it keeps the release on offer.
final class UpdateCenter {
    static let shared = UpdateCenter()
    /// Every update button shows the new state.
    static let changed = Notification.Name("io.github.theo-henry.zeus.update-center.changed")

    /// The app delegate, for the phase of the app and the front chat window.
    weak var app: AppDelegate?

    /// What the update button shows besides the release on offer.
    enum State: Equatable {
        case idle
        /// Check for Updates… reads the releases.
        case checking
        /// Check for Updates… ended: its result shows in the pop-up until the pop-up closes. `failure`: why the check got
        /// no answer; `message`: why this copy cannot update itself.
        case checked(failure: UpdateCheckFailure?, message: String?)
        /// The update runs (`AppUpdate`). `busy`: the number of tabs that the update waits for.
        case updating(UpdateStep, version: String?, busy: Int)
        /// The update after a click did not finish.
        case failed(message: String)
    }

    private(set) var state = State.idle {
        didSet { if state != oldValue { notify() } }
    }
    private(set) var record: UpdateCheckRecord?
    private let recordURL = URL(fileURLWithPath: Paths.appSupport + "/update-check.json")
    private var backgroundRunning = false
    private var timer: Timer?
    private var started = false

    private init() {
        record = UpdateCheckRecord.read(from: recordURL)
    }

    var installed: String { Updater.currentVersion }
    /// The newer release that the last answer of GitHub named.
    var offer: String? { record?.offer(installed: installed) }
    /// The update button shows: a release is on offer, or an update or a check from the menu runs or ended.
    var buttonVisible: Bool { offer != nil || state != .idle }
    /// "Last checked: <time>, result: <result>", or nil before the first check.
    var lastCheckText: String? { record?.summary(installed: installed, now: Date()) }

    /// The release notes of the releases newer than the installed version, from the last check that got them.
    private(set) var notes: [String] = []

    // MARK: Results

    /// Keeps the result of a release read. `source`: launch, tick, wake, after-launch, menu, page, or update.
    func record(_ outcome: UpdateCheckOutcome, source: String) {
        let next = UpdateCheckRecord.after(record, outcome: outcome, now: Date())
        record = next
        do { try next.write(to: recordURL) } catch { Trace.log("update check: record not written: \(error.localizedDescription)") }
        Trace.log("update check: \(source) result=\(next.result) latest=\(next.latest ?? "-") offer=\(offer ?? "-")")
        notify()
    }

    /// Keeps a release list: its result and the notes of the newer releases.
    func record(_ list: Updater.ReleaseList, source: String) {
        if case .releases(let releases) = list, let current = Version(installed) {
            notes = releases.filter { $0.version > current }.map { release in
                let text = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? "Zeus \(release.version)" : "Zeus \(release.version)\n\n\(text)"
            }
        }
        if let outcome = Updater.outcome(list) { record(outcome, source: source) }
    }

    // MARK: Background checks

    /// After Zeus started. `launchOutcome`: the result of the launch check (nil when there was none, or it failed
    /// before it read the releases): without an answer at launch, the app checks again soon in the background.
    func start(launchChecked: Bool, launchOutcome: UpdateCheckOutcome?) {
        guard !started else { return }
        started = true
        if let reason = Updater.skipReason() {
            Trace.log("update check: no background checks (\(reason))")
            return
        }
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in self?.checkInBackground(.tick) }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            Trace.log("update check: the Mac woke")
            self?.checkInBackground(.wake)
        }
        let answered: Bool
        switch launchOutcome {
        case .current?, .available?: answered = true
        case .failed?, nil: answered = false
        }
        if launchChecked, !answered {
            Trace.log("update check: no answer at launch; checking again in \(Int(Self.afterLaunchDelay)) s")
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.afterLaunchDelay) { [weak self] in
                self?.checkInBackground(.afterLaunch)
            }
        } else {
            // A start without a launch check (the new copy of an update): a check only when one is due.
            checkInBackground(.tick)
        }
        notify()
    }

    /// The timer interval; debug builds: ZEUS_APP_UPDATE_TICK_SECONDS.
    private static var tickInterval: TimeInterval {
        DebugEnvironment.value("ZEUS_APP_UPDATE_TICK_SECONDS").flatMap(TimeInterval.init) ?? UpdateSchedule.tick
    }

    /// The time between two answers of GitHub; debug builds: ZEUS_APP_UPDATE_INTERVAL_SECONDS.
    private static var interval: TimeInterval {
        DebugEnvironment.value("ZEUS_APP_UPDATE_INTERVAL_SECONDS").flatMap(TimeInterval.init) ?? UpdateSchedule.interval
    }

    /// The wait after a launch check without an answer; debug builds: ZEUS_APP_UPDATE_RETRY_SECONDS.
    private static var afterLaunchDelay: TimeInterval {
        DebugEnvironment.value("ZEUS_APP_UPDATE_RETRY_SECONDS").flatMap(TimeInterval.init) ?? 30
    }

    /// Reads the releases off the main queue when a check is due, while no update runs. It changes only the record and
    /// the button: it never downloads or installs.
    func checkInBackground(_ reason: UpdateSchedule.Reason) {
        guard started, Updater.skipReason() == nil, !backgroundRunning else { return }
        guard app?.lifecycle.app == .running(update: nil) else { return }
        guard UpdateSchedule.isDue(record, reason: reason, now: Date(), every: Self.interval) else { return }
        backgroundRunning = true
        Trace.log("update check: \(reason.rawValue) starts")
        DispatchQueue.global(qos: .utility).async {
            let list = Updater.listReleases(timeout: Updater.backgroundCheckTimeout)
            DispatchQueue.main.async {
                self.backgroundRunning = false
                if case .failed(_, let why) = list { Trace.log("update check: \(reason.rawValue) got no list (\(why))") }
                self.record(list, source: reason.rawValue)
            }
        }
    }

    // MARK: Check for Updates…

    /// Zeus > Check for Updates…: reads the releases at once and shows the result in the pop-up of the front chat window
    /// (in a message without a chat window), also when the check failed.
    func checkNow() {
        switch state {
        case .checking, .updating:
            showResult()
            return
        case .idle, .checked, .failed:
            break
        }
        Trace.log("update check: menu starts")
        state = .checking
        showResult()
        DispatchQueue.global(qos: .userInitiated).async {
            let list = Updater.listReleases(timeout: Updater.pageCheckTimeout)
            DispatchQueue.main.async {
                self.record(list, source: "menu")
                var failure: UpdateCheckFailure?
                var message: String?
                if case .failed(let why, _) = list {
                    failure = why
                } else if case .failed(let why)? = Updater.outcome(list) {
                    failure = why
                } else if Version(self.installed) == nil {
                    message = AppUpdate.message(for: "development")
                } else if self.offer != nil, Updater.skipReason() != nil {
                    message = AppUpdate.message(for: "cannot-update")
                }
                self.state = .checked(failure: failure, message: message)
                self.showResult()
            }
        }
    }

    /// The pop-up of the front chat window, or a message when no chat window shows.
    private func showResult() {
        if let window = app?.frontChatWindow {
            window.showUpdatePopover()
            return
        }
        guard case .checked = state else { return }
        let alert = NSAlert()
        alert.messageText = UpdatePopoverContent(center: self).title
        alert.informativeText = UpdatePopoverContent(center: self).details.joined(separator: "\n\n")
        alert.addButton(withTitle: "OK")
        Trace.log("update button: message \(alert.messageText)")
        alert.runModal()
        state = .idle
    }

    // MARK: The update

    /// "Update and Restart" in the pop-up: the update of the settings (`AppUpdate`).
    func startUpdate() {
        Trace.log("update button: update \(offer ?? "-")")
        state = .updating(.checking, version: offer, busy: 0)
        AppUpdate.shared.startUpdate()
    }

    /// A step of the update (`AppUpdate`). `nil`: no update runs any more.
    func updateStep(_ step: UpdateStep?, version: String?, busy: Int) {
        if let step {
            state = .updating(step, version: version, busy: busy)
        } else if case .updating = state {
            state = .idle
        }
    }

    /// The update ended without a new copy. The pop-up says why.
    func updateFailed(message: String) {
        Trace.log("update button: the update did not finish (\(message))")
        state = .failed(message: message)
        app?.frontChatWindow?.showUpdatePopover()
    }

    /// The pop-up closed: a result of the menu or of an update that did not finish has been seen.
    func popoverClosed() {
        switch state {
        case .checked, .failed: state = .idle
        case .idle, .checking, .updating: break
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}

/// The words of the update pop-up for the state of `UpdateCenter`.
struct UpdatePopoverContent {
    enum Action: Equatable {
        case update, checkAgain, close
    }

    let title: String
    let details: [String]
    /// The release notes, shown in a box under the title.
    let notes: String?
    let actions: [Action]
    /// A check or an update runs.
    let busy: Bool

    init(center: UpdateCenter) {
        let installed = center.installed
        let lastCheck = center.lastCheckText
        var details: [String] = []
        var notes: String?
        var actions: [Action] = [.close]
        var busy = false
        let title: String
        switch center.state {
        case .checking:
            title = "Checking for updates…"
            busy = true
            actions = []
        case let .updating(step, version, count):
            let name = version.map { "Zeus \($0)" } ?? "the new version"
            busy = true
            actions = []
            switch step {
            case .checking: title = "Looking for \(name)…"
            case .downloading: title = "Downloading \(name)…"
            case .waiting:
                title = "Waiting for your chats"
                details.append(count == 1 ? "Zeus installs \(name) when the chat that works now finishes its turn."
                               : "Zeus installs \(name) when the \(count) chats that work now finish their turn.")
            case .installing: title = "Installing \(name)…"
            }
            details.append("Zeus restarts and opens your tabs again.")
        case .failed(let message):
            title = "The update did not finish"
            details.append(message)
            if center.offer != nil { actions = [.update, .close] }
        case let .checked(failure, message):
            if let failure {
                let sentence = failure.words.prefix(1).uppercased() + failure.words.dropFirst() + ". " + failure.advice
                if let offer = center.offer {
                    title = "Zeus \(offer) is available"
                    details.append("Zeus could not check for updates: \(failure.words). \(failure.advice)")
                    actions = Updater.skipReason() == nil ? [.update, .close] : [.checkAgain, .close]
                } else {
                    title = "Zeus could not check for updates"
                    details.append(sentence)
                    actions = [.checkAgain, .close]
                }
            } else if let message {
                title = center.offer.map { "Zeus \($0) is available" } ?? "Zeus \(installed)"
                details.append(message)
                actions = [.close]
            } else if let offer = center.offer {
                title = "Zeus \(offer) is available"
                actions = [.update, .close]
            } else {
                title = "Zeus is up to date"
                details.append("You have Zeus \(installed), the newest version.")
            }
        case .idle:
            if let offer = center.offer {
                title = "Zeus \(offer) is available"
                actions = Updater.skipReason() == nil ? [.update, .close] : [.close]
            } else {
                title = "Zeus \(installed)"
                actions = [.checkAgain, .close]
            }
        }
        if let offer = center.offer, actions.contains(.update) {
            details.insert("You have Zeus \(installed). Zeus downloads \(offer), waits until no chat works, then restarts and opens your tabs again.", at: 0)
            let text = center.notes.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            notes = text.isEmpty ? nil : text
        }
        if let lastCheck, !busy { details.append(lastCheck + ".") }
        self.title = title
        self.details = details
        self.notes = notes
        self.actions = actions
        self.busy = busy
    }
}
