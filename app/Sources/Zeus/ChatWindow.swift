import AppKit
import WebKit

/// The tab of one Zeus session in a chat window. It shows the loading screen (the Zeus globe) while `zeus` starts,
/// then hands over to the chat page. Closing the tab ends the session. The tab has the mode of its session; a switch to
/// the other mode ends the session and starts a new chat of the other mode in the same tab (`switchSession`).
final class ChatTab: NSObject {
    private(set) var session: ZeusSession
    /// The content of the tab: the page and the terminal.
    let view = NSStackView()
    /// The window that shows the tab.
    weak var host: ChatWindowController?
    /// The handler of the chat page. A mode switch gives the tab a new chat page with a new handler, so that the old
    /// page can not reach the tab.
    private var handler = WebViewHandler()
    private(set) var webView: WKWebView!
    /// The name of the tab: the project of the chat, or a name that the user gave it.
    let tabName = TabName()
    /// The tab in the banners of its notifications (`TabNotifier`).
    let id = UUID().uuidString
    /// What the tab has that the person did not see yet (`TabNotice`). The tab strip shows it on a tab that does not show.
    var mark = TabMark.none
    /// The phase of the tab, its close request, and its mode switch (`TabLifecycle`). Each change goes through it.
    private(set) var lifecycle = TabLifecycle()
    /// The loading screen, above the chat page until the hand-over.
    private var loader: LoaderOverlay?
    /// The globe hand-over plays once per app run, for the first chat. Later chats (Cmd+T, a retry)
    /// come in at once when their page is ready: the user does not wait for the animation again.
    private static var greeted = false

    private var terminal: TerminalPanel!
    /// The terminal had the keyboard when the tab last went out of view (or the rename field took the keyboard).
    private var keyboardWasInTerminal = false

    /// The tab as it was before an update from the settings, which this tab opens again (`TabRestore`). Its Claude Code
    /// session resumes before the chat page loads (the phase `resuming`); its unsent text of the message box goes back
    /// once, and then this copy no longer has it.
    private var restore: TabRestore.Tab?

    /// A tab that continues the Claude Code session of another tab ("Open in a new tab"): called once, with true when its
    /// launcher resumed the session and its chat page loaded, else with false (the start or the resume failed, or the tab closed).
    var onContinued: ((Bool) -> Void)?

    var onRunSetup: (() -> Void)?
    var onRetry: (() -> Void)?
    var onClosed: ((ChatTab) -> Void)?
    /// Shows a question of the tab (the close question) as a sheet on this window, or on another window of the app.
    var onAsk: ((NSAlert, NSWindow?, @escaping (NSApplication.ModalResponse) -> Void) -> Void)?
    /// The result of the last task check of the tab (`checkTasks`): a quit stops its Claude Code at once.
    private(set) var lastCheck = TabWork.Check.none
    /// The status page of an EU start asks to switch this tab to Standard ("Switch to Standard"): the app asks first.
    var onSwitchToStandard: (() -> Void)?
    /// The app switches the mode of this tab now: no other switch of the tab starts.
    var isSwitching: Bool { lifecycle.isSwitching }
    /// Starts a mode switch of the tab. Returns false when the tab closed or a switch already runs.
    func beginSwitch() -> Bool { lifecycle.beginSwitch() }
    func endSwitch() { lifecycle.endSwitch() }
    /// EU mode: the chat ended with a Vertex error that the user can act on; the words to show.
    var onEUError: ((ChatTab, String) -> Void)?

    /// EU tab: the session cost of this tab's launch, from its chat page after each reply. Nil in Standard.
    private(set) var cost: EUCost?
    /// EU mode: the Google sign-in that runs in the terminal panel after a failed EU start.
    private var signIn: GoogleSignIn?

    var mode: ZeusMode { session.mode }

    init(session: ZeusSession, restore: TabRestore.Tab? = nil) {
        self.session = session
        self.restore = restore
        super.init()

        webView = makeChatPage(mode: session.mode)
        terminal = TerminalPanel(session: session)
        terminal.webView.isHidden = !(restore?.terminalVisible ?? false)
        if let restore {
            tabName.setProject(restore.project)
            tabName.rename(restore.customName)
        }
        let content = self.view
        for part in [webView!, terminal.webView] { content.addArrangedSubview(part) }
        content.orientation = .vertical
        content.spacing = 0
        content.alignment = .leading
        for view in [webView!, terminal.webView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        terminal.webView.heightAnchor.constraint(equalToConstant: 260).isActive = true
        webView.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        listen(to: session)
        render()
    }

    private func listen(to session: ZeusSession) {
        session.onStateChange = { [weak self, weak session] _ in
            guard let self, session === self.session else { return }
            self.render()
        }
        session.onLog = { [weak self, weak session] in
            guard let self, session === self.session else { return }
            self.updateLoaderStatus()
        }
    }

    /// A new chat page with the web data of the mode (`ModeWebData`: fixed when the page is made) and its own handler.
    private func makeChatPage(mode: ZeusMode) -> WKWebView {
        let handler = WebViewHandler()
        self.handler = handler
        let page = handler.makeWebView(mode: mode)
        page.configuration.userContentController.addUserScript(TabName.projectScript)
        page.configuration.userContentController.addUserScript(TabActivity.script)
        // The window's Zeus background shows until the first page paints, not a gray frame.
        page.setValue(false, forKey: "drawsBackground")
        handler.openLocalWindow = { request, configuration in
            EditorWindowController.open(request: request, configuration: configuration)
        }
        handler.onScriptMessage = { [weak self] message in self?.handle(message) }
        handler.onPageLoaded = { [weak self] webView in
            guard let self, webView === self.webView else { return }
            if self.host?.selectedTab === self { WebViewHandler.matchTitleBar(of: webView.window, to: webView) }
            guard let url = webView.url, self.apply(.pageLoaded(url)) else { return }
            self.reportContinued(true)
            self.restoreDraft()
            self.sendPendingAutomationShow()
            if self.lifecycle.takeSettingsWish() { self.openSettings() }
            // After the first chat, the page comes in as soon as it is loaded.
            guard !Self.greeted else { self.handOver(); return }
            // A chat page without the globe (an older Zeus Editor) does not say "chat-ready": do not wait long.
            let epoch = self.lifecycle.epoch
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.pageLoadWait) { [weak self] in
                guard let self, self.isCurrent(epoch, "page-load timer") else { return }
                self.handOver()
            }
        }
        // A chat page that does not load must not stay behind the loading screen.
        handler.onPageFailed = { [weak self, weak page] in
            guard let self, page === self.webView else { return }
            self.handOver()
        }
        return page
    }

    /// How long the first chat waits for "chat-ready" after its page loaded: 2.5 s. Debug builds take
    /// `ZEUS_APP_TEST_PAGE_LOAD_WAIT` (seconds) instead, for the tests.
    private static let pageLoadWait: TimeInterval = {
        #if DEBUG
        if let value = DebugEnvironment.value("ZEUS_APP_TEST_PAGE_LOAD_WAIT").flatMap(TimeInterval.init) { return value }
        #endif
        return 2.5
    }()

    /// Applies a lifecycle event, and writes a phase change to the trace. Returns false when the event is refused.
    @discardableResult
    private func apply(_ event: TabLifecycle.Event) -> Bool {
        let before = lifecycle.phase.name
        guard lifecycle.apply(event) else { return false }
        if lifecycle.phase.name != before { Trace.log("tab phase: \(session.pid) \(before) -> \(lifecycle.phase.name)") }
        return true
    }

    /// An async callback made at `epoch` may act on the tab only while the phase is the same (`TabLifecycle`).
    private func isCurrent(_ epoch: Int, _ callback: String) -> Bool {
        guard lifecycle.isCurrent(epoch) else {
            Trace.log("tab callback ignored: \(session.pid) \(callback) of epoch \(epoch), now \(lifecycle.epoch) \(lifecycle.phase.name)")
            return false
        }
        return true
    }

    /// The tab has a kept session (`restore`) that resumes before the chat page loads.
    private var resumesFirst: Bool { restore.map { $0.sessionID != nil || $0.terminalDraft != nil } ?? false }

    /// Switches the tab to the mode of `newSession` in a new chat (zeus `eu-mode.md`; the consultant's answer Q5: a new
    /// chat first). The old session ends; its chat stays in the history of its mode. The tab keeps its name, its place,
    /// and its terminal panel; the chat page is made again, because the web data of a page is fixed when it is made.
    func switchSession(to newSession: ZeusSession) {
        let old = session
        // A new epoch: the callbacks of the old session and its page can not act on the tab. A close that checks or asks
        // about the old chat ends: the tab stays open with the new chat.
        guard apply(.restart) else { newSession.stop(); return }
        Trace.log("tab mode: \(old.pid) \(old.mode.rawValue) -> \(newSession.pid) \(newSession.mode.rawValue)")
        SpeechService.shared.cancel(in: webView, reason: "mode switch")
        signIn?.stop()
        signIn = nil
        signInNote = nil
        old.onStateChange = nil
        old.onLog = nil
        old.stop()
        if !old.isAlive { SessionManager.shared.remove(old) }

        let oldPage = webView!
        oldPage.stopLoading()
        oldPage.configuration.userContentController.removeScriptMessageHandler(forName: "zeusApp")
        let page = makeChatPage(mode: newSession.mode)
        let index = view.arrangedSubviews.firstIndex(of: oldPage) ?? 0
        view.removeArrangedSubview(oldPage)
        oldPage.removeFromSuperview()
        view.insertArrangedSubview(page, at: index)
        page.translatesAutoresizingMaskIntoConstraints = false
        page.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
        page.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        webView = page
        if let loader {
            loader.view.removeFromSuperview()
            self.loader = nil
        }
        restore = nil
        cost = nil

        session = newSession
        terminal.attach(newSession)
        listen(to: newSession)
        render()
        if host?.selectedTab === self { view.window?.makeFirstResponder(page) }
        host?.tabModeChanged(self)
    }

    private func render() {
        switch session.state {
        case .starting:
            guard lifecycle.phase == .starting else { return }
            showLoader()
        case let .running(url):
            // A tab that an update opens again first resumes its Claude Code session, then shows the chat.
            guard apply(.chatURL(url, resume: resumesFirst)) else { return }
            if case .resuming = lifecycle.phase {
                loader?.setStatus("Opening the chat again…")
                resumeSession(url: url)
            } else {
                loadChatPage(url)
            }
        case let .failed(message):
            // Also again after the start failed: the status page then shows the note of the sign-in.
            guard apply(.startFailed) || lifecycle.phase == .failed || lifecycle.phase == .signingIn else { return }
            reportContinued(false)
            if session.mode == .eu {
                let failure = EUStartFailure(log: session.log, exitCode: session.exitCode)
                Trace.log("eu start failed: \(session.pid) exit=\(session.exitCode.map(String.init) ?? "-") sign-in=\(failure.needsSignIn) \(failure.message)")
                webView.loadHTMLString(StatusPage.euFailed(failure, note: signInNote, log: session.log.text), baseURL: nil)
            } else {
                webView.loadHTMLString(StatusPage.failed(message: message, log: session.log.text), baseURL: nil)
            }
            if let loader { dismiss(loader, over: 0.25) }
            loader = nil
        case .ended:
            // Claude Code ended (for example /exit in the chat). The tab has nothing left to show.
            finishClose()
        }
    }

    // MARK: Loading screen

    /// The loading screen covers the chat page only: the terminal panel stays usable.
    /// It has the chat page's frame, so the globe's place in the chat page is also its place here.
    private func showLoader() {
        guard loader == nil else { return }
        let content = self.view
        let overlay = LoaderOverlay(frame: webView.frame)
        let view = overlay.view
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view, positioned: .above, relativeTo: webView)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            view.topAnchor.constraint(equalTo: webView.topAnchor),
            view.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
        loader = overlay
    }

    /// Loads the chat page behind the loading screen, until the hand-over.
    private func loadChatPage(_ url: URL) {
        loader?.setStatus("Opening the chat…")
        webView.load(URLRequest(url: url))
    }

    /// Removes the loading screen. When it had the keyboard focus, the chat page gets it.
    private func dismiss(_ loader: LoaderOverlay, over duration: TimeInterval) {
        loader.remove(over: duration) { [weak self] in
            guard let self, let window = self.view.window, window.firstResponder === window else { return }
            window.makeFirstResponder(self.webView)
        }
    }

    private func updateLoaderStatus() {
        guard lifecycle.showsStartStatus, let loader else { return }
        let updating = session.log.lines.suffix(30).contains { $0.range(of: "updat", options: .caseInsensitive) != nil }
        loader.setStatus(updating ? "Checking for updates…" : "Starting Zeus…")
    }

    /// The chat page is drawn. The loading globe moves to the place of the chat page's globe while the
    /// chat comes in behind it; then the chat page shows its own globe and the loading screen goes away.
    /// A chat page without a globe to hand over to (an older Zeus Editor, or a chat that is not empty)
    /// gets a plain cross-fade. After the first chat of the app run, the chat comes in at once.
    private func handOver() {
        guard let loader, apply(.handOverStarts) else { return }
        if Self.greeted {
            Trace.log("hand-over: at once")
            self.loader = nil
            apply(.handOverEnds)
            webView.evaluateJavaScript("window.zeusGlobe && (window.zeusGlobe.enter(), window.zeusGlobe.reveal())")
            dismiss(loader, over: 0.15)
            return
        }
        Self.greeted = true
        let epoch = lifecycle.epoch
        DispatchQueue.main.asyncAfter(deadline: .now() + loader.remainingTime) { [weak self] in
            guard let self, self.isCurrent(epoch, "globe timer") else { return }
            let question = "window.zeusGlobe ? JSON.stringify(window.zeusGlobe.rect()) : 'null'"
            self.webView.evaluateJavaScript(question) { [weak self] result, _ in
                guard let self, self.isCurrent(epoch, "globe place"), let loader = self.loader else { return }
                self.loader = nil
                self.apply(.handOverEnds)
                let shown = self.lifecycle.epoch
                let enter = "window.zeusGlobe && window.zeusGlobe.enter()"
                let reveal = "window.zeusGlobe && window.zeusGlobe.reveal()"
                if let rect = Self.rect(from: result) {
                    Trace.log("hand-over: globe moves to \(rect)")
                    loader.moveGlobe(to: rect)
                    self.webView.evaluateJavaScript(enter)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.68) { [weak self] in
                        // The loading screen of this hand-over always goes; the chat page shows its globe only when it
                        // is still the page of this hand-over.
                        guard let self else { return }
                        if self.isCurrent(shown, "globe reveal") { self.webView.evaluateJavaScript(reveal) }
                        self.dismiss(loader, over: 0.18)
                    }
                } else {
                    Trace.log("hand-over: cross-fade")
                    self.webView.evaluateJavaScript("\(enter); \(reveal)")
                    loader.dissolve()
                    self.dismiss(loader, over: 0.4)
                }
            }
        }
    }

    private static func rect(from result: Any?) -> CGRect? {
        guard let text = result as? String, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let x = object["x"] as? Double, let y = object["y"] as? Double,
              let width = object["width"] as? Double, let height = object["height"] as? Double,
              width > 0, height > 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func handle(_ body: Any) {
        if let message = body as? [String: Any] {
            if let project = TabName.project(from: message) { tabName.setProject(project) }
            if let event = TabActivityEvent(message: message) { host?.recordActivity(event, in: self) }
            return
        }
        guard let message = body as? String else { return }
        // EU mode (zeus-editor src/eu/meter.js): the session cost after each reply, and a Vertex error that the user can
        // act on. A Standard chat never shows a cost, also when a page sends one.
        if message.hasPrefix("cost:") {
            guard session.mode == .eu, let cost = EUCost(json: String(message.dropFirst(5))) else { return }
            self.cost = cost
            EuroRate.shared.load()
            Trace.log("eu cost: \(session.pid) session=\(String(format: "%.6f", cost.sessionTotal)) chat=\(String(format: "%.6f", cost.chatTotal)) calls=\(cost.calls) unpriced=\(cost.unpricedCalls) week=\(cost.week == nil ? "no" : "yes")")
            // The week is the same for all EU tabs: any tab, also one that does not show, gives the title bars the newest.
            if let week = cost.week { EUWeekStore.shared.offer(week) }
            host?.tabCostChanged(self)
            return
        }
        if message.hasPrefix("eu-error:") {
            guard session.mode == .eu, let data = message.dropFirst(9).data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let status = (object["status"] as? NSNumber)?.intValue else { return }
            let model = object["model"] as? String ?? "?"
            let words = VertexError.message(status: status, model: model)
            Trace.log("eu error: \(session.pid) \(status) \(model)")
            onEUError?(self, words)
            return
        }
        switch message {
        case "chat-ready":
            switch lifecycle.phase {
            case .loading: handOver()
            // After a reload of the page there is no loading screen: the page comes in at once.
            case .showing: webView.evaluateJavaScript("window.zeusGlobe && (window.zeusGlobe.enter(), window.zeusGlobe.reveal())")
            default: break
            }
        case "retry": onRetry?()
        case "setup": onRunSetup?()
        case "eu-sign-in": startSignIn()
        case "switch-standard": onSwitchToStandard?()
        case "copy-log":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.log.text, forType: .string)
        case "close": host?.close(self)
        // "Go to the chat" in Zeus Editor: the chat of this tab must come to the front with the keyboard in it.
        case "chat-focus": host?.bringToFront(self)
        // A first-start step of Claude Code that Zeus does not know: the page asks for the terminal of this tab.
        case "show-terminal": showTerminal()
        default: break
        }
    }

    func reload() {
        if lifecycle.page != nil { webView.reload() } else { render() }
    }

    // MARK: Update from the settings

    /// The composer of the Zeus chat (zeus-editor src/chat/client, `#zeus-message`).
    private static let draftScript = "document.getElementById('zeus-message')?.value ?? null"

    /// The tab as it is now, for the new copy of the app: the Claude Code session and the terminal's unsent text
    /// from the launcher, the unsent text of the message box from the page.
    func snapshot(completion: @escaping (TabRestore.Tab) -> Void) {
        capture { tab, _ in completion(tab) }
    }

    /// The snapshot of the tab, and the launcher state that it came from (nil when the launcher did not answer).
    private func capture(completion: @escaping (TabRestore.Tab, [String: Any]?) -> Void) {
        var tab = TabRestore.Tab(mode: session.mode, sessionID: nil, project: tabName.project, customName: tabName.custom, draft: nil,
                                 terminalDraft: nil, terminalVisible: !terminal.webView.isHidden,
                                 selected: host?.selectedTab === self)
        // A tab that has not shown its chat yet keeps what it was to open again.
        let hasPage = lifecycle.page != nil
        if !hasPage, let restore {
            tab.sessionID = restore.sessionID
            tab.draft = restore.draft
            tab.terminalDraft = restore.terminalDraft
        }
        let group = DispatchGroup()
        let launchID = session.launchID, chatURL = session.chatURL, mode = session.mode
        var launcherState: [String: Any]?
        if chatURL != nil {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                if let endpoint = LaunchControl.endpoint(launchID: launchID, chatURL: chatURL, mode: mode) {
                    launcherState = LaunchControl.request(endpoint, ["op": "state"], timeout: 3)
                }
                group.leave()
            }
        }
        var pageDraft: String?
        if hasPage {
            group.enter()
            webView.evaluateJavaScript(Self.draftScript) { result, _ in
                pageDraft = result as? String
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            if let state = launcherState {
                if let id = state["sessionId"] as? String, !id.isEmpty { tab.sessionID = id }
                let input = state["input"] as? [String: Any]
                tab.terminalDraft = (input?["draft"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            }
            if hasPage { tab.draft = pageDraft.flatMap { $0.isEmpty ? nil : $0 } }
            Trace.log("snapshot: \(self?.session.pid ?? 0) session=\(tab.sessionID ?? "-") project=\(tab.project ?? "-") draft=\(tab.draft?.count ?? 0) terminal-draft=\(tab.terminalDraft?.count ?? 0)")
            completion(tab, launcherState)
        }
    }

    /// Zeus works in the tab: a turn, a question or permission prompt in a turn, a message on its way, or a start.
    /// The chat answers the close check with the first reason only (unsent text before work), so the launcher
    /// state tells the rest. Calls back on the main queue.
    func isBusy(completion: @escaping (Bool) -> Void) {
        if lifecycle.activity == .starting {
            DispatchQueue.main.async { completion(true) }
            return
        }
        closeState { [weak self] reason in
            if let reason, ["busy", "pending-message", "starting"].contains(reason) {
                DispatchQueue.main.async { completion(true) }
                return
            }
            guard let self, reason != nil else { DispatchQueue.main.async { completion(false) }; return }
            let launchID = self.session.launchID, chatURL = self.session.chatURL, mode = self.session.mode
            DispatchQueue.global(qos: .userInitiated).async {
                var busy = false
                if let endpoint = LaunchControl.endpoint(launchID: launchID, chatURL: chatURL, mode: mode),
                   let state = LaunchControl.request(endpoint, ["op": "state"], timeout: 3) {
                    let status = state["status"] as? String
                    busy = status == "busy" || status == "waiting" || state["restarting"] as? Bool == true
                        || !((state["pending"] as? [Any])?.isEmpty ?? true)
                }
                DispatchQueue.main.async { completion(busy) }
            }
        }
    }

    /// "Open in a new tab" of Settings > Integrations: the tab as it is now, for a new tab that continues the same Claude
    /// Code session with the unsent text of the message box (`TabRestore`). Calls back on the main queue with nil when Zeus
    /// starts or works in the tab (its chat page or its launcher says so), or when the chat page or the launcher does not
    /// answer, or the launcher has no Claude Code session.
    func continuation(completion: @escaping (TabRestore.Tab?) -> Void) {
        guard lifecycle.activity == .chat else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        closeState { [weak self] reason in
            guard let self, !["busy", "pending-message", "starting", "unavailable"].contains(reason ?? "") else {
                completion(nil)
                return
            }
            self.launcherContinuation(completion: completion)
        }
    }

    private func launcherContinuation(completion: @escaping (TabRestore.Tab?) -> Void) {
        capture { [weak self] tab, state in
            guard let self, self.lifecycle.activity == .chat, let state, TabWork.tasks(launcherState: state).isEmpty,
                  state["restarting"] as? Bool != true, let id = state["sessionId"] as? String, !id.isEmpty else {
                completion(nil)
                return
            }
            completion(TabRestore.Tab(mode: tab.mode, sessionID: id, project: tab.project, customName: tab.customName,
                                      draft: tab.draft, terminalDraft: tab.terminalDraft, terminalVisible: false, selected: true))
        }
    }

    /// Ends the session and closes the tab without the close check: for an update, which waited for the turns (the new copy
    /// opens the tab again with its unsent text), and for a tab whose Claude Code session continues in a new tab.
    func closeWithoutCheck() { finishClose() }

    private func reportContinued(_ continued: Bool) {
        guard let report = onContinued else { return }
        onContinued = nil
        report(continued)
    }

    /// Restarts Claude Code in the new launch with `--resume` for the session of the tab, then types the terminal's
    /// unsent text back when Claude Code is ready for it.
    private func resumeSession(url: URL) {
        guard let restore else { return }
        let launchID = session.launchID, pid = session.pid, mode = session.mode, epoch = lifecycle.epoch
        let terminalDraft = restore.terminalDraft?.replacingOccurrences(of: "\r", with: "")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var resumed = false
            var ready = false
            if let endpoint = LaunchControl.endpoint(launchID: launchID, chatURL: url, mode: mode) {
                if let id = restore.sessionID {
                    resumed = LaunchControl.request(endpoint, ["op": "restart", "resume": id], timeout: 30) != nil
                }
                if let terminalDraft, !terminalDraft.isEmpty {
                    // Claude Code shows an empty input box when it is ready for typing.
                    let deadline = Date().addingTimeInterval(30)
                    while !ready, Date() < deadline {
                        let input = LaunchControl.request(endpoint, ["op": "state"], timeout: 3)?["input"] as? [String: Any]
                        ready = input?["present"] as? Bool == true && input?["empty"] as? Bool == true
                        if !ready { usleep(300_000) }
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                Trace.log("restore: \(pid) resume=\(restore.sessionID ?? "-") \(resumed ? "ok" : "not resumed")")
                // After a mode switch, the text of the old session must not go into the new session.
                guard let self, self.isCurrent(epoch, "resume") else { return }
                if !resumed { self.reportContinued(false) }
                if ready, let terminalDraft {
                    // A text of several lines goes in as a paste, so that its line ends do not send it.
                    self.session.write(terminalDraft.contains("\n") ? "\u{1b}[200~\(terminalDraft)\u{1b}[201~" : terminalDraft)
                    Trace.log("restore: \(pid) terminal text back")
                }
                if self.apply(.resumed) { self.loadChatPage(url) }
            }
        }
    }

    /// A run that the results page of Zeus Editor must show (a banner click), until the chat page has loaded.
    private var pendingAutomationShow: [String: Any]?

    /// Asks the chat page to open the results page at an automation run (`automation-show`, docs/automations.md).
    func showAutomationRun(automation: String, run: String) {
        pendingAutomationShow = ["type": "automation-show", "automation": automation, "run": run]
        if lifecycle.page != nil { sendPendingAutomationShow() }
    }

    /// The page defines `window.zeusAutomations` when its script has run: it waits for it up to 15 s.
    private func sendPendingAutomationShow() {
        guard let event = pendingAutomationShow else { return }
        pendingAutomationShow = nil
        let script = """
            for (let i = 0; i < 150; i++) {
              if (window.zeusAutomations?.onEvent) { window.zeusAutomations.onEvent(event); return true; }
              await new Promise((resolve) => setTimeout(resolve, 100));
            }
            return false;
            """
        let pid = session.pid
        webView.callAsyncJavaScript(script, arguments: ["event": event], in: nil, in: .page) { result in
            Trace.log("automations: \(pid) show run sent=\((try? result.get()) as? Bool ?? false)")
        }
    }

    /// Puts the unsent text back into the message box of the chat page, when the box is empty.
    private func restoreDraft() {
        guard let draft = restore?.draft, !draft.isEmpty else { return }
        restore?.draft = nil
        let script = """
            for (let i = 0; i < 150; i++) {
              const box = document.getElementById('zeus-message');
              if (box) {
                if (!box.value) {
                  box.value = draft;
                  box.dispatchEvent(new Event('input', { bubbles: true }));
                }
                return box.value === draft;
              }
              await new Promise((resolve) => setTimeout(resolve, 100));
            }
            return false;
            """
        let pid = session.pid
        webView.callAsyncJavaScript(script, arguments: ["draft": draft], in: nil, in: .page) { result in
            Trace.log("restore: \(pid) message box text back=\((try? result.get()) as? Bool ?? false)")
        }
    }

    // MARK: EU mode

    /// The sign-in of EU mode ended: the page says so after a failure.
    private var signInNote: String?

    /// Runs the one-time Google sign-in of EU mode in the terminal panel, after an EU start that needs it.
    /// When it completes, the tab starts EU mode again; it never starts Standard.
    private func startSignIn() {
        guard session.mode == .eu, lifecycle.phase == .failed else { return }
        let profile = EUProfile.load()
        guard let gcloud = GoogleCloud.gcloud() else {
            signInNote = "Zeus could not find the Google Cloud CLI (gcloud). Run the Zeus setup."
            render()
            return
        }
        do {
            let process = try GoogleSignIn(gcloud: gcloud, project: profile.vertexProject)
            signIn = process
            apply(.signInStarts)
            let epoch = lifecycle.epoch
            terminal.attach(process)
            if terminal.webView.isHidden { toggleTerminal() }
            Trace.log("eu sign-in: started \(process.terminalPID)")
            let output = process.log
            process.onExit = { [weak self] code in
                guard let self else { return }
                Trace.log("eu sign-in: ended code=\(code)")
                // A sign-in that a mode switch or the close stopped: the tab has moved on.
                guard self.isCurrent(epoch, "sign-in end") else { return }
                self.signIn = nil
                self.apply(.signInEnds)
                if code == 0 {
                    self.signInNote = nil
                    self.onRetry?()
                } else {
                    let note = GoogleSignIn.failureNote(code: code, output: output.text)
                    Trace.log("eu sign-in: note \(note)")
                    self.signInNote = note
                    self.render()
                }
            }
        } catch {
            signInNote = "The Google sign-in did not start: \(error.localizedDescription)"
            render()
        }
    }

    /// EU handover: asks Zeus in this chat to write the handover summary of the chat's project (zeus references/eu-mode.md,
    /// "Handover"), as a message that the user could also type. Calls back on the main queue with true when the
    /// launcher took the message.
    func askForHandoverSummary(completion: @escaping (Bool) -> Void) {
        guard session.mode == .eu else { completion(false); return }
        let launchID = session.launchID, chatURL = session.chatURL, mode = session.mode, pid = session.pid
        let text = Self.handoverPrompt(project: tabName.project)
        DispatchQueue.global(qos: .userInitiated).async {
            var sent = false
            if let endpoint = LaunchControl.endpoint(launchID: launchID, chatURL: chatURL, mode: mode) {
                sent = LaunchControl.request(endpoint, ["op": "send", "send_id": "zeus-app-handover-\(UUID().uuidString)", "text": text],
                                             timeout: 15) != nil
            }
            DispatchQueue.main.async {
                Trace.log("handover: summary asked in \(pid) sent=\(sent)")
                completion(sent)
            }
        }
    }

    /// The request names the project that the chat page shows: a project picked in the page is not yet the project of
    /// the Claude session until the next message, so "this chat's project" alone can be unknown to Zeus.
    static func handoverPrompt(project: String?) -> String {
        let named = project.flatMap { Handover.validProject($0) ? $0 : nil }
        return "The user hands over the EU work of " + (named.map { "the project \($0)" } ?? "this chat's project") + " to Standard mode. "
            + "Write the handover summary: run `python3 scripts/zeus.py handoff summary \(named ?? "<this chat's project>") --json`, "
            + "fill each section of the file that it names without client data values, then save it with the command that it prints. "
            + "Do nothing else. The user reviews and releases the handover in the Zeus app."
    }

    /// Settings… (Cmd+,): opens the settings pop-up of the chat page. A tab that still starts or loads its chat
    /// page opens it when the page has loaded, so that the shortcut is not lost behind the loading screen.
    func openSettings() {
        guard lifecycle.canOpenSettings, !webView.isLoading else {
            guard lifecycle.wantSettings() else { return }
            Trace.log("settings: waiting for the chat page of \(session.pid)")
            return
        }
        webView.evaluateJavaScript(Self.openSettingsScript)
    }

    static let openSettingsScript = "window.zeusApp?.openSettings?.(); void 0"

    @objc func toggleTerminal(_ sender: Any? = nil) {
        terminal.webView.isHidden.toggle()
        keyboardWasInTerminal = !terminal.webView.isHidden
        if !terminal.webView.isHidden { terminal.focus() }
        else { view.window?.makeFirstResponder(webView) }
        Trace.log("terminal visible: \(session.pid) \(!terminal.webView.isHidden)")
    }

    /// Shows the terminal of this tab with the keyboard in it. A terminal that is already open stays open.
    /// A tab that is not in view gets the keyboard in its terminal only when the user opens the tab.
    func showTerminal() {
        terminal.webView.isHidden = false
        keyboardWasInTerminal = true
        if host?.selectedTab === self { terminal.focus() }
        Trace.log("terminal shown: \(session.pid) visible=\(!terminal.webView.isHidden)")
    }

    func testTerminalInput(_ text: String = "terminal-test\r") {
        terminal.webView.callAsyncJavaScript("term.input(text, true)", arguments: ["text": text], in: nil, in: .page)
    }

    #if DEBUG
    /// Test actions: a mouse click in the message box of the chat page or in the terminal, as the user clicks,
    /// and the part of the tab that has the keyboard.
    func testClick(terminal inTerminal: Bool) {
        let target: WKWebView = inTerminal ? terminal.webView : webView
        let script = "JSON.stringify(document.querySelector(\(inTerminal ? "'#terminal'" : "'textarea'"))?.getBoundingClientRect() ?? null)"
        target.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self, let rect = Self.rect(from: result), let window = target.window else {
                Trace.log("test click: nothing to click")
                return
            }
            let zoom = target.pageZoom * target.magnification
            let local = NSPoint(x: rect.midX * zoom, y: target.isFlipped ? rect.midY * zoom : target.bounds.height - rect.midY * zoom)
            let point = target.convert(local, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { continue }
                window.sendEvent(event)
            }
            let hit = window.contentView?.superview?.hitTest(point)
            let hitName = hit.map { $0.isDescendant(of: self.terminal.webView) ? "terminal" : $0.isDescendant(of: self.webView) ? "chat" : String(describing: type(of: $0)) } ?? "none"
            Trace.log("test click: \(inTerminal ? "terminal" : "chat") hit=\(hitName) keyboard=\(self.keyboardOwner)")
        }
    }

    var keyboardOwner: String {
        guard let responder = view.window?.firstResponder as? NSView else { return "none" }
        if keyboardIsInTerminal { return "terminal" }
        if responder.isDescendant(of: webView) { return "chat" }
        return String(describing: type(of: responder))
    }
    #endif

    /// The view that gets the keyboard when the tab shows: the part of the tab that had it before.
    /// The terminal gets it only when the user opened it or clicked in it, never only because it is open.
    var focusView: NSView { terminal.webView.isHidden || !keyboardWasInTerminal ? webView : terminal.webView }

    /// The terminal has the keyboard: typing and pasting go to Claude Code's input box.
    var keyboardIsInTerminal: Bool {
        (view.window?.firstResponder as? NSView)?.isDescendant(of: terminal.webView) ?? false
    }

    /// Called before the tab goes out of view, or before another view takes the keyboard for a short time.
    func rememberKeyboard() { keyboardWasInTerminal = !terminal.webView.isHidden && keyboardIsInTerminal }

    /// A click in the chat page or in the terminal: that part gets the keyboard, also for a click that the page does not get.
    func giveKeyboard(forClickOn view: NSView) {
        guard let window = view.window else { return }
        let target: WKWebView
        if view.isDescendant(of: terminal.webView) {
            target = terminal.webView
        } else if view.isDescendant(of: webView) {
            target = webView
        } else {
            return
        }
        if (window.firstResponder as? NSView)?.isDescendant(of: target) == true { return }
        if target === terminal.webView { terminal.focus() } else { window.makeFirstResponder(webView) }
        Trace.log("keyboard: \(session.pid) \(target === webView ? "chat" : "terminal") (click)")
    }

    /// Cmd+W and the close button of the tab. The tab closes at once, unless Zeus still runs a task in it (`TabWork`):
    /// then a question asks first, Close or Cancel, as Terminal asks before it closes a window with a running process.
    /// Unsent text and a question of Claude Code outside a turn do not keep the tab open.
    func requestClose() {
        if lifecycle.activity == .noSession { finishClose(); return }
        guard let id = lifecycle.requestClose() else { return }
        checkTasks { [weak self] check in
            guard let self, self.lifecycle.closeRuns(id) else { return }
            guard !check.tasks.isEmpty else { self.finishClose(); return }
            self.lifecycle.closeAsks(id)
            Trace.log("close asks: \(self.session.pid) \(check.tasks.map(\.rawValue).joined(separator: ","))")
            let question = TabWork.closeQuestion(tab: self.tabName.title, tasks: check.tasks)
            let alert = NSAlert()
            alert.messageText = question.title
            alert.informativeText = question.text
            alert.addButton(withTitle: "Close")
            alert.addButton(withTitle: "Cancel")
            self.host?.select(self)
            self.onAsk?(alert, self.host?.window) { [weak self] response in
                guard let self, self.lifecycle.closeRuns(id) else { return }
                if response == .alertFirstButtonReturn {
                    Trace.log("close confirmed: \(self.session.pid)")
                    self.finishClose(claudePID: check.claudePID)
                } else {
                    self.lifecycle.cancelClose()
                    Trace.log("close cancelled: \(self.session.pid)")
                }
            }
        }
    }

    /// The tasks that run in the tab now, from the launcher state of its launch (`TabWork`). A tab without a chat URL
    /// (Zeus starts, the start failed) runs none. Calls back on the main queue.
    func checkTasks(completion: @escaping (TabWork.Check) -> Void) {
        guard lifecycle.activity != .noSession, session.chatURL != nil else {
            DispatchQueue.main.async { completion(.none) }
            return
        }
        let launchID = session.launchID, chatURL = session.chatURL, mode = session.mode, pid = session.pid
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let state = LaunchControl.endpoint(launchID: launchID, chatURL: chatURL, mode: mode)
                .flatMap { LaunchControl.request($0, ["op": "state"], timeout: TabWork.stateLimit) }
            let check = TabWork.check(launcherState: state)
            DispatchQueue.main.async {
                if state == nil { Trace.log("tasks: \(pid) the launcher did not answer") }
                self?.lastCheck = check
                completion(check)
            }
        }
    }

    /// Asks the chat once if the tab is safe to close, for a mode switch and an update (not for a close or a quit, which
    /// ask only about tasks: `checkTasks`). Calls back with nil when it is safe, else with the reason.
    /// A chat that cannot answer within `closeCheckLimit` seconds (no window.zeusApp, an error, no reply) is "unavailable".
    /// A tab where Zeus starts or resumes has no chat page to ask: it answers "starting" (`TabLifecycle.Activity`).
    func closeState(completion: @escaping (String?) -> Void) {
        switch lifecycle.activity {
        case .noSession: completion(nil); return
        case .starting: completion("starting"); return
        case .chat: break
        }
        var answered = false
        let answer = { (reason: String?) in
            guard !answered else { return }
            answered = true
            completion(reason)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeCheckLimit) { answer("unavailable") }
        webView.callAsyncJavaScript("return await window.zeusApp?.closeState()", arguments: [:],
                                   in: nil, in: .page) { result in
            guard case let .success(value) = result, let state = value as? [String: Any] else {
                answer("unavailable")
                return
            }
            answer(state["safe_to_close"] as? Bool == true ? nil : state["reason"] as? String ?? "unavailable")
        }
    }

    /// How long the app waits for a chat that cannot answer before its answer is "unavailable".
    static let closeCheckLimit = TabLifecycle.closeCheckLimit

    /// The reasons of window.zeusApp.closeState() (zeus-editor docs/chat.md), in words, for the question of a mode switch.
    static func closeSummary(for reason: String) -> String {
        switch reason {
        case "composer-draft": return "the message box has unsent text or files"
        case "pending-message": return "a message is still on its way to Zeus"
        case "busy": return "Zeus is working"
        case "starting": return "Zeus is starting"
        case "terminal-draft": return "the terminal has unsent text"
        default: return "Zeus cannot check if it is safe to close"
        }
    }

    /// `claudePID`: the Claude Code process of a task that the user chose to stop: it stops at once (`ZeusSession.stop`).
    private func finishClose(claudePID: pid_t? = nil) {
        guard apply(.close) else { return }
        reportContinued(false)
        SpeechService.shared.cancel(in: webView, reason: "tab closed")
        signIn?.stop()
        signIn = nil
        terminal.detach()
        session.stop(claudePID: claudePID)
        session.onStateChange = nil
        session.onLog = nil
        if !session.isAlive { SessionManager.shared.remove(session) }
        host?.remove(self)
        onClosed?(self)
    }
}

/// The window of a Zeus Editor page: the page must not take the shortcuts of the app actions, and they match as in
/// a chat window (a symbol key by its place on the keyboard), not only by the character as the menu does.
/// The next and previous tab actions show the window tabs of macOS.
final class EditorWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let action = ShortcutSettings.shared.action(for: event), (NSApp.delegate as? AppDelegate)?.perform(action) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// A Zeus Editor page that a chat page opened in a new window. It has no session of its own.
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    private static var open: [EditorWindowController] = []
    private let handler = WebViewHandler()
    private var webView: WKWebView!
    private var titleObservation: NSKeyValueObservation?

    static func open(request: URLRequest, configuration: WKWebViewConfiguration) -> WKWebView {
        let controller = EditorWindowController(configuration: configuration)
        open.append(controller)
        Front.show(controller.window)
        return controller.webView
    }

    private init(configuration: WKWebViewConfiguration) {
        let window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 780),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
        window.title = "Zeus Editor"
        window.tabbingMode = .preferred
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        handler.isPopup = true
        webView = handler.makeWebView(configuration: configuration)
        window.contentView = webView
        window.center()
        handler.openLocalWindow = { request, configuration in
            EditorWindowController.open(request: request, configuration: configuration)
        }
        titleObservation = webView.observe(\.title, options: [.new]) { [weak window] webView, _ in
            let title = webView.title ?? ""
            window?.title = title.isEmpty ? "Zeus Editor" : title
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        SpeechService.shared.cancel(in: webView, reason: "window closed")
        EditorWindowController.open.removeAll { $0 === self }
    }

    /// Speech to text stops when the page goes out of view: another tab of the window shows, or the window is minimized.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, Front.isOutOfView(window) else { return }
        SpeechService.shared.stop(in: webView, reason: "window hidden")
    }

    #if DEBUG
    /// The newest Zeus Editor page, for the test actions.
    static var newestWebView: WKWebView? { open.last?.webView }
    #endif
}
