import AppKit
import CryptoKit
import Darwin
import Foundation

/// Updates the app from the Zeus app releases in the private zeus repo (tags "app-v<version>", made by
/// app/release.sh). It runs at launch, before any Zeus session starts, and when the user asks for it: the update button
/// in the title bar (`UpdateCenter`) or the settings of a Zeus page (`AppUpdate`), which first ends the sessions; the new
/// copy opens the same tabs again. While the app runs, `UpdateCenter` checks for a new release in the background.
///
/// It uses the user's own GitHub CLI login, so the app holds no token and only an account with access
/// gets an update. Offline, without gh, without access, or with any error at launch, the app starts its current
/// version; the update panel and the update button tell the result of the last check. An update is downloaded,
/// checked (checksum, zip, bundle identifier, version, signature), and swapped in place of the app in one rename.
/// The old copy stays until the new copy has started and confirmed it; when the new copy does not start, the old copy
/// is put back and runs.
/// The user's state (settings, workspace, sessions) is outside the app bundle and does not change.
enum Updater {
    static let tagPrefix = "app-v"
    /// Debug builds: ZEUS_APP_REPO replaces the repo (for tests), as in install.sh. A release build always updates from
    /// the Zeus repo.
    static var repo: String {
        #if DEBUG
        if let repo = DebugEnvironment.value("ZEUS_APP_REPO"), !repo.isEmpty { return repo }
        #endif
        return "theo-henry/zeus"
    }
    /// The check at launch, while the loading screen shows. Without an answer in this time, the app starts its current
    /// version and checks again in the background (`UpdateCenter`).
    static let checkTimeout: TimeInterval = 10
    /// A check in the background, while Zeus runs: nobody waits for it.
    static let backgroundCheckTimeout: TimeInterval = 30
    /// The page of the settings gives up on the app after 15 s (zeus-editor, src/update-panel.js), so the checks that a
    /// page starts (Check for updates, Update now) end sooner.
    static let pageCheckTimeout: TimeInterval = 12
    static let downloadTimeout: TimeInterval = 300
    /// The time that the new copy has to start and confirm the update.
    static let confirmTimeout: TimeInterval = 20

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// The update in progress, in a file that the old and the new copy of the app both read (`UpdateHandoff`).
    /// install.sh writes the same file when it updates an installed app; it is then the waiting process.
    private static var handoffFile: UpdateHandoffFile {
        UpdateHandoffFile(url: URL(fileURLWithPath: Paths.appSupport + "/update.json"))
    }

    private static func processRuns(_ pid: Int32) -> Bool { pid > 0 && kill(pid, 0) == 0 }

    // MARK: The new copy

    enum LaunchRole {
        /// A normal launch.
        case normal
        /// The new version of an update: it confirmed the update to the old copy, which then removes the old app and quits.
        case newCopy
        /// The new version of an update that does not confirm (ZEUS_APP_TEST_NO_CONFIRM, debug builds):
        /// it starts nothing and waits until the old copy stops it.
        case unconfirmed
        /// A late start of the new copy after a roll back: it quits at once.
        case late
    }

    /// Called first at launch.
    static func confirmPendingUpdate() -> LaunchRole {
        let file = handoffFile
        guard let handoff = file.read() else { return .normal }
        let pid = getpid()
        let role = UpdateHandoff.role(handoff, version: currentVersion, bundlePath: Bundle.main.bundleURL.standardizedFileURL.path,
                                      pid: pid, now: Date(), isAlive: processRuns,
                                      exists: { FileManager.default.fileExists(atPath: $0) })
        switch role {
        case .normal:
            return .normal
        case .removeMark:
            file.remove(ifStill: handoff)
            return .normal
        case .removeStopped:
            Trace.log("update: removed the files of a stopped update to \(handoff.to)")
            removeUpdateFiles(handoff)
            return .normal
        case .late:
            Trace.log("update: a late copy of the rolled back update to \(handoff.to) quits")
            return .late
        case .newCopyAlone:
            // The old copy stopped before it could finish the update. This copy finishes it.
            Trace.log("update: finished \(handoff.from) -> \(handoff.to) without the old copy")
            removeUpdateFiles(handoff)
            return .newCopy
        case .newCopy:
            guard case .applied = file.apply(.newCopyStarts(pid: pid)) else { return lateAfterRollBack(handoff) }
            #if DEBUG
            if DebugEnvironment.value("ZEUS_APP_TEST_NO_CONFIRM") == "1" {
                Trace.log("update: not confirmed (test)")
                return .unconfirmed
            }
            #endif
            // The old copy can roll back at the same moment (its time ran out): the transition that comes first wins.
            guard case .applied = file.apply(.newCopyConfirms(pid: pid)) else { return lateAfterRollBack(handoff) }
            Trace.log("update: confirmed \(handoff.from) -> \(handoff.to)")
            return .newCopy
        }
    }

    /// The handoff moved on before this copy could start or confirm (the old copy rolled back the update at the same
    /// moment): this copy quits, and the old copy runs on.
    private static func lateAfterRollBack(_ handoff: UpdateHandoff) -> LaunchRole {
        Trace.log("update: the update to \(handoff.to) ended before this copy confirmed; this copy quits")
        return .late
    }

    private static func removeUpdateFiles(_ handoff: UpdateHandoff) {
        try? FileManager.default.removeItem(atPath: handoff.backupPath)
        try? FileManager.default.removeItem(atPath: handoff.workPath)
        handoffFile.remove()
    }

    // MARK: The old copy

    /// Checks for a newer app release and installs it. Calls `done(false)` on the main queue when the app
    /// continues with this version, or `done(true)` when a new copy runs and this copy quits.
    /// `onChecked` gets the result of the release read on the main queue, before `done`.
    static func checkAtLaunch(onChecked: @escaping (UpdateCheckOutcome) -> Void, done: @escaping (Bool) -> Void) {
        guard let reason = skipReason() else {
            UpdateWindow.shared.show()
            DispatchQueue.global(qos: .userInitiated).async {
                let result = checkAndDownload(timeout: checkTimeout, onChecked: { outcome in
                    DispatchQueue.main.async { onChecked(outcome) }
                }) { version in
                    DispatchQueue.main.async { UpdateWindow.shared.showDownload(version: version) }
                }
                DispatchQueue.main.async {
                    switch result {
                    case .none(let why):
                        Trace.log("update: none (\(why))")
                        done(false)
                        UpdateWindow.shared.close()
                    case .ready(let update):
                        install(update, done: done)
                    }
                }
            }
            return
        }
        Trace.log("update: not checked (\(reason))")
        done(false)
    }

    /// Why this copy does not update itself, or nil when it does.
    static func skipReason() -> String? {
        if DebugEnvironment.value("ZEUS_APP_NO_UPDATE") == "1" { return "ZEUS_APP_NO_UPDATE" }
        guard Version(currentVersion) != nil else { return "development version \(currentVersion)" }
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        guard bundle.pathExtension == "app" else { return "not an app bundle" }
        guard FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path) else {
            return "the app folder is read-only"
        }
        return nil
    }

    struct Update {
        let version: String
        let work: URL
        /// The new Zeus.app, checked, in a folder on the same volume as the app.
        let app: URL
    }

    enum CheckResult {
        case none(String)
        case ready(Update)
    }

    /// One app release: its version and its release notes.
    struct Release {
        let version: Version
        let notes: String
    }

    enum ReleaseList {
        /// `why`: the words of the trace.
        case failed(UpdateCheckFailure, why: String)
        case releases([Release])
    }

    /// Off the main queue: the app releases (not drafts or pre-releases) of the zeus repo, newest first.
    static func listReleases(timeout: TimeInterval) -> ReleaseList {
        guard let gh = findGH() else { return .failed(.noGH, why: "no gh") }
        let list = run(gh, ["api", "repos/\(repo)/releases?per_page=100",
                            "--jq", "[.[] | select((.draft or .prerelease) | not) | {tag: .tag_name, notes: (.body // \"\")}]"],
                       timeout: timeout, errors: true)
        guard list.status == 0 else {
            return .failed(.of(status: list.status, errors: list.errors), why: "no release list: status \(list.status)")
        }
        guard let entries = (try? JSONSerialization.jsonObject(with: Data(list.output.utf8))) as? [[String: Any]] else {
            return .failed(.unreachable, why: "no release list: not JSON")
        }
        let releases = entries.compactMap { entry -> Release? in
            guard let tag = entry["tag"] as? String, tag.hasPrefix(tagPrefix),
                  let version = Version(String(tag.dropFirst(tagPrefix.count))) else { return nil }
            return Release(version: version, notes: entry["notes"] as? String ?? "")
        }
        return .releases(releases.sorted { $0.version > $1.version })
    }

    /// The result of a release list for the installed version.
    static func outcome(_ list: ReleaseList) -> UpdateCheckOutcome? {
        guard let installed = Version(currentVersion) else { return nil }
        switch list {
        case .failed(let failure, _): return .failed(failure)
        case .releases(let releases): return .from(newest: releases.first?.version, installed: installed)
        }
    }

    /// Off the main queue: finds the newest release, then downloads and checks it. `onChecked` gets the result of the
    /// release read, and `onDownload` the version before the download starts.
    static func checkAndDownload(timeout: TimeInterval, onChecked: (UpdateCheckOutcome) -> Void = { _ in },
                                 onDownload: (String) -> Void) -> CheckResult {
        guard let current = Version(currentVersion) else { return .none("version \(currentVersion)") }
        let list = listReleases(timeout: timeout)
        if let outcome = outcome(list) { onChecked(outcome) }
        let releases: [Release]
        switch list {
        case .failed(_, let why): return .none(why)
        case .releases(let list): releases = list
        }
        guard let newest = releases.first?.version else { return .none("no app release") }
        Trace.log("update: current=\(currentVersion) newest=\(newest)")
        guard newest > current else { return .none("up to date") }

        onDownload(newest.description)
        let fileManager = FileManager.default
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        // A folder on the same volume as the app, so that the swap is one rename.
        guard let work = try? fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                              appropriateFor: bundle, create: true) else {
            return .none("no work folder")
        }
        let failed: (String) -> CheckResult = { why in
            try? fileManager.removeItem(at: work)
            return .none("failed: \(why)")
        }
        guard let gh = findGH() else { return failed("no gh") }
        let tag = tagPrefix + newest.description
        Trace.log("update: downloading \(tag) to \(work.path)")
        let download = run(gh, ["release", "download", tag, "-R", repo, "-p", "Zeus.zip", "-p", "Zeus.zip.sha256",
                                "-D", work.path, "--clobber"], timeout: downloadTimeout)
        guard download.status == 0 else { return failed("download status \(download.status)") }

        let zip = work.appendingPathComponent("Zeus.zip")
        guard let data = try? Data(contentsOf: zip),
              let expected = (try? String(contentsOf: work.appendingPathComponent("Zeus.zip.sha256")))?
                  .split(whereSeparator: \.isWhitespace).first.map(String.init),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected.lowercased()
        else { return failed("checksum mismatch") }
        let unpacked = work.appendingPathComponent("unpacked")
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], timeout: 120).status == 0 else {
            return failed("the zip cannot be unpacked")
        }
        let app = unpacked.appendingPathComponent("Zeus.app")
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == newest.description
        else { return failed("not Zeus \(newest)") }
        guard run("/usr/bin/codesign", ["--verify", "--strict", app.path], timeout: 60).status == 0 else {
            return failed("signature check")
        }
        try? fileManager.removeItem(at: zip)
        return .ready(Update(version: newest.description, work: work, app: app))
    }

    /// On the main queue: swaps the new app in, starts it, and waits for its confirmation.
    /// Calls `done(true)` before this copy quits, or `done(false)` after a roll back.
    static func install(_ update: Update, done: @escaping (Bool) -> Void) {
        let fileManager = FileManager.default
        let file = handoffFile
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        let backup = update.work.appendingPathComponent("previous")
        // The update ends without the new app. `keepMark`: the roll back mark stays in the file.
        let finish: (String, Bool) -> Void = { why, keepMark in
            Trace.log("update: failed: \(why)")
            try? fileManager.removeItem(at: update.work)
            if !keepMark { file.remove() }
            done(false)
            UpdateWindow.shared.close()
        }
        let handoff = UpdateHandoff(from: currentVersion, to: update.version, appPath: bundle.path,
                                    backupPath: backup.appendingPathComponent("Zeus.app").path, workPath: update.work.path,
                                    waitingPID: getpid(), stage: .swapped)
        do {
            try fileManager.createDirectory(at: backup, withIntermediateDirectories: true)
            try file.write(handoff)
        } catch {
            return finish("cannot prepare: \(error.localizedDescription)", false)
        }
        // After the swap, the app path holds the new app and the update folder holds the old app.
        guard swap(update.app, bundle) else { return finish("cannot replace the app (errno \(errno))", false) }
        do {
            try fileManager.moveItem(at: update.app, to: URL(fileURLWithPath: handoff.backupPath))
        } catch {
            _ = swap(update.app, bundle)
            return finish("cannot keep the old app: \(error.localizedDescription)", false)
        }
        Trace.log("update: installed \(update.version), starting it")

        let finishConfirmed = {
            Trace.log("update: done \(currentVersion) -> \(update.version)")
            removeUpdateFiles(handoff)
            UpdateWindow.shared.close()
            done(true)
            NSApp.terminate(nil)
        }

        // Puts the old app back when the new app does not start.
        // The roll back first becomes the stage of the handoff, under its lock: when the new copy confirmed first, the
        // update is done instead, and a new copy that comes later sees the roll back and quits.
        // The handle that `openApplication` gives is not reliable (it can say "terminated" while the new copy runs),
        // so the new copy is stopped by its process ID and by its path: every other copy of the app at this path.
        let rollBack: (String, NSRunningApplication?) -> Void = { why, newApp in
            let until = UpdateHandoff.rollBackEnd(now: Date())
            var mark = handoff
            mark.stage = .rolledBack(until: until)
            var newPID: Int32?
            switch file.apply(.waiterRollsBack(until: until)) {
            case .applied(let previous, let next):
                if case .newCopyStarted(let pid) = previous.stage { newPID = pid }
                mark = next
            case .refused(let current?) where current.stage == .confirmed:
                Trace.log("update: the new app confirmed before the roll back (\(why))")
                return finishConfirmed()
            case .refused:
                // The file is gone or holds no stage that rolls back: the mark is written again for a late new copy.
                try? file.write(mark)
            }
            var copies = Set(NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                .filter { $0.bundleURL?.standardizedFileURL.path == bundle.path }
                .map(\.processIdentifier))
            if let newPID { copies.insert(newPID) }
            if let pid = newApp?.processIdentifier, pid > 0 { copies.insert(pid) }
            copies.remove(getpid())
            for pid in copies where pid > 0 { kill(pid, SIGKILL) }
            // The new app goes to the update folder, which `finish` removes.
            if swap(URL(fileURLWithPath: handoff.backupPath), bundle) {
                Trace.log("update: rolled back to \(currentVersion)")
            } else {
                Trace.log("update: roll back failed (errno \(errno)); the new app stays")
            }
            finish(why, true)
            DispatchQueue.main.asyncAfter(deadline: .now() + UpdateHandoff.lateStartWindow) { file.remove(ifStill: mark) }
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        // The new copy gets the same environment (HOME, test settings) as this copy.
        configuration.environment = ProcessInfo.processInfo.environment
        configuration.activates = !Front.background
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { newApp, error in
            DispatchQueue.main.async {
                if let error { return rollBack("the new app does not open: \(error.localizedDescription)", newApp) }
                let deadline = Date().addingTimeInterval(confirmTimeout)
                Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
                    switch UpdateHandoff.waiterStep(file.read(), now: Date(), deadline: deadline, isAlive: processRuns) {
                    case .wait:
                        return
                    case .finish:
                        timer.invalidate()
                        finishConfirmed()
                    case .rollBack(let why):
                        timer.invalidate()
                        rollBack(why, newApp)
                    }
                }
            }
        }
    }

    /// Swaps two folders on the same volume in one step. Without APFS, two renames.
    private static func swap(_ first: URL, _ second: URL) -> Bool {
        if renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 { return true }
        guard errno == ENOTSUP || errno == EINVAL else { return false }
        let temporary = first.deletingLastPathComponent().appendingPathComponent("swap-\(getpid())")
        guard rename(second.path, temporary.path) == 0 else { return false }
        guard rename(first.path, second.path) == 0 else {
            rename(temporary.path, second.path)
            return false
        }
        return rename(temporary.path, first.path) == 0
    }

    // MARK: Helpers

    private static func findGH() -> String? {
        ShellEnvironment.loginPath().split(separator: ":").map { $0 + "/gh" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs a tool without input and with a time limit. The output goes to a file, so a large output cannot block it.
    /// `errors`: the error output is kept too (else it is dropped). Status -2: the time limit ended the tool.
    private static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval,
                            errors keepErrors: Bool = false) -> (status: Int32, output: String, errors: String) {
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("zeus-update-\(UUID().uuidString)")
        let errorsURL = outputURL.appendingPathExtension("err")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        if keepErrors { FileManager.default.createFile(atPath: errorsURL.path, contents: nil) }
        defer {
            try? FileManager.default.removeItem(at: outputURL)
            try? FileManager.default.removeItem(at: errorsURL)
        }
        guard let output = try? FileHandle(forWritingTo: outputURL) else { return (-1, "", "") }
        let errorOutput = keepErrors ? try? FileHandle(forWritingTo: errorsURL) : nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ShellEnvironment.make(extra: ["GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1"])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errorOutput ?? FileHandle.nullDevice
        do { try process.run() } catch { return (-1, "", "") }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(50000) }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            return (-2, "", "")
        }
        try? output.close()
        try? errorOutput?.close()
        // At most 4 KB of the error output: enough to see why gh failed.
        let errors = keepErrors ? String(((try? String(contentsOf: errorsURL)) ?? "").prefix(4096)) : ""
        return (process.terminationStatus, (try? String(contentsOf: outputURL)) ?? "", errors)
    }
}

/// The window that shows the loading screen (the Zeus globe) while the app checks for an update and
/// downloads it, before Zeus starts, and while an update from the settings installs.
/// It has the place and size of the chat window.
final class UpdateWindow {
    static let shared = UpdateWindow()
    private var window: NSWindow?
    private var loader: LoaderOverlay?

    /// `frame`: the place of the chat window that the loading screen replaces.
    func show(status: String = "Checking for updates…", frame: NSRect? = nil) {
        guard window == nil else {
            setStatus(status)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
                              styleMask: [.titled, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Zeus"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = LoaderPage.background
        window.isReleasedWhenClosed = false
        // The globe has the same place as in the chat window, below the space of the tabs.
        let content = NSView()
        let loader = LoaderOverlay(frame: .zero, status: status)
        loader.view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(loader.view)
        window.contentView = content
        NSLayoutConstraint.activate([
            loader.view.topAnchor.constraint(equalTo: content.topAnchor, constant: TabStripView.height),
            loader.view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            loader.view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            loader.view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        if let frame {
            window.setFrame(frame, display: false)
        } else if !window.setFrameUsingName("ZeusChatWindow") {
            window.center()
        }
        self.window = window
        self.loader = loader
        bringForward()
        Trace.log(status == "Checking for updates…" ? "update window: checking" : "update window: \(status)")
    }

    func showDownload(version: String) {
        loader?.setStatus("Downloading Zeus \(version)…")
        Trace.log("update window: downloading \(version)")
    }

    func setStatus(_ status: String) {
        loader?.setStatus(status)
        Trace.log("update window: \(status)")
    }

    func bringForward() {
        Front.show(window)
        Front.activate()
    }

    func close() {
        window?.close()
        window = nil
        loader = nil
    }
}
