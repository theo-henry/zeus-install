import Foundation

/// The lifecycle of one chat tab (`ChatTab`): the phase of the tab's chat, the close that the user asked for, and the
/// mode switch that the app runs on the tab. The tab owns the only value of it, and each reader asks it: the loading
/// screen, the hand-over, Settings…, the close check, the quit and update checks, the mode switch, and the tab snapshot.
///
/// Phases and transitions (each other transition is refused):
///
///     starting ──chatURL──▶ loading(page) ──handOverStarts──▶ handingOver(page) ──handOverEnds──▶ showing(page)
///        │  └──chatURL, a kept session to resume──▶ resuming(url) ──resumed──▶ loading(page)
///        └──startFailed──▶ failed ──signInStarts──▶ signingIn ──signInEnds──▶ failed
///     each phase except closed ──restart (a mode switch: a new session in the tab)──▶ starting
///     each phase except closed ──close──▶ closed
///     loading, handingOver, showing ──pageLoaded(url of the page)──▶ the same phase, with the page loaded
///
/// `epoch` increases with each phase change, and with each restart and close (also a restart from starting). An async callback (a timer, a script answer, the end of a resume or of a
/// sign-in) keeps the epoch of the moment it was made and acts only while the epoch is the same. So a callback of an
/// earlier phase, or of the session before a mode switch, can not act on the tab.
///
/// The close request has its own number: its task check and its question go on across a phase change, such as the end of
/// a hand-over, and end only with a cancel, a restart, or the close.
///
/// It is pure Foundation code (no AppKit, no WebKit), so that a unit test compiles it alone (app/test/tab-lifecycle).
struct TabLifecycle: Equatable {
    /// The chat page of the session, and whether it has loaded.
    struct Page: Equatable {
        var url: URL
        var loaded = false

        /// `url` is the address of this page. The chat page of zeus-editor keeps the key of the fragment (`#k=…`) and then
        /// removes the fragment from its address (`history.replaceState`) before it has loaded, so the address that
        /// loads differs from the session's chat URL only in the fragment.
        func isPage(_ url: URL) -> Bool { Self.withoutFragment(url) == Self.withoutFragment(self.url) }

        private static func withoutFragment(_ url: URL) -> URL {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
            components.fragment = nil
            return components.url ?? url
        }
    }

    enum Phase: Equatable {
        /// `zeus` starts. The loading screen shows.
        case starting
        /// The session runs, and Claude Code resumes the kept session of the tab (an update from the settings) before
        /// the chat page loads. The loading screen shows.
        case resuming(URL)
        /// The chat page loads behind the loading screen.
        case loading(Page)
        /// The loading screen goes away: at once, or with the globe that moves to the chat page.
        case handingOver(Page)
        /// The chat page shows.
        case showing(Page)
        /// `zeus` stopped before the chat page opened. The tab shows the status page.
        case failed
        /// EU mode: the Google sign-in runs in the terminal panel after a failed start. The status page stays.
        case signingIn
        /// The tab closed and its session ended.
        case closed

        var name: String {
            switch self {
            case .starting: return "starting"
            case .resuming: return "resuming"
            case .loading: return "loading"
            case .handingOver: return "handingOver"
            case .showing: return "showing"
            case .failed: return "failed"
            case .signingIn: return "signingIn"
            case .closed: return "closed"
            }
        }

        /// The chat page, in the phases that have one.
        var page: Page? {
            switch self {
            case let .loading(page), let .handingOver(page), let .showing(page): return page
            default: return nil
            }
        }
    }

    enum Event: Equatable {
        /// The session gave its chat page. `resume`: the tab has a kept session to resume first.
        case chatURL(URL, resume: Bool)
        /// The kept session resumed (or could not): the chat page loads.
        case resumed
        /// The chat page with this URL has loaded.
        case pageLoaded(URL)
        case handOverStarts
        case handOverEnds
        case startFailed
        case signInStarts
        case signInEnds
        /// A mode switch gives the tab a new session.
        case restart
        case close
    }

    /// What the phase alone tells a mode switch and an update, before they ask the chat page: a tab where Zeus starts
    /// is not safe to close ("starting", the reason that the chat page itself gives while Claude Code starts). A start can
    /// update the Zeus checkout or resume a kept session, and a resuming tab still has the unsent text that the update
    /// kept; ending it then can leave that work half done. A close and a quit ask only about tasks (`TabWork`): a tab
    /// without a session closes at once, and a tab where Zeus starts runs no task yet.
    enum Activity: Equatable {
        /// No session runs: the start failed, or the tab closed. Safe to close.
        case noSession
        /// `zeus` starts, resumes the kept session, or its chat page has not loaded yet: there is no chat page to ask.
        /// Not safe to close: "starting".
        case starting
        /// The chat page knows if Zeus works or has unsent text: ask it.
        case chat
    }

    /// A close that the user asked for (Cmd+W, the close button of the tab).
    enum CloseRequest: Equatable {
        case none
        /// The app reads the tasks of the tab (`TabWork`).
        case checking(id: Int)
        /// A task runs: the close question shows (Close or Cancel).
        case asking(id: Int)

        var id: Int? {
            switch self {
            case .none: return nil
            case let .checking(id), let .asking(id): return id
            }
        }
    }

    /// How long the app waits for a chat that cannot answer the close check of a mode switch or an update.
    static let closeCheckLimit: TimeInterval = 3

    private(set) var phase: Phase = .starting
    private(set) var epoch = 0
    private(set) var close = CloseRequest.none
    /// Settings… came before the chat page had loaded: the settings open when it has loaded.
    private(set) var settingsWanted = false
    /// The app switches the mode of the tab now (from the question to the new session): no other switch starts.
    private(set) var isSwitching = false
    private var lastCloseID = 0

    // MARK: Transitions

    /// The phase after `event`, or nil when the transition is not legal.
    static func next(_ phase: Phase, _ event: Event) -> Phase? {
        switch (phase, event) {
        case let (.starting, .chatURL(url, resume)):
            return resume ? .resuming(url) : .loading(Page(url: url))
        case let (.resuming(url), .resumed):
            return .loading(Page(url: url))
        case let (.loading(page), .pageLoaded(url)) where page.isPage(url):
            return .loading(Page(url: page.url, loaded: true))
        case let (.handingOver(page), .pageLoaded(url)) where page.isPage(url):
            return .handingOver(Page(url: page.url, loaded: true))
        case let (.showing(page), .pageLoaded(url)) where page.isPage(url):
            return .showing(Page(url: page.url, loaded: true))
        case let (.loading(page), .handOverStarts):
            return .handingOver(page)
        case let (.handingOver(page), .handOverEnds):
            return .showing(page)
        case (.starting, .startFailed):
            return .failed
        case (.failed, .signInStarts):
            return .signingIn
        case (.signingIn, .signInEnds):
            return .failed
        case (.closed, .restart), (.closed, .close):
            return nil
        case (_, .restart):
            return .starting
        case (_, .close):
            return .closed
        default:
            return nil
        }
    }

    /// Applies `event`. Returns false, and changes nothing, when the transition is not legal.
    @discardableResult
    mutating func apply(_ event: Event) -> Bool {
        guard let next = Self.next(phase, event) else { return false }
        if next.name != phase.name || event == .restart || event == .close { epoch += 1 }
        phase = next
        switch event {
        case .restart, .close:
            // A close request of the old session ends: the tab stays open with the new session, or it closed.
            close = .none
            settingsWanted = false
        case .startFailed:
            // No chat page comes. A close request goes on: the tab has no task, so it closes.
            settingsWanted = false
        default:
            break
        }
        return true
    }

    /// A callback made at `epoch` may act on the tab.
    func isCurrent(_ epoch: Int) -> Bool { epoch == self.epoch && phase != .closed }

    // MARK: Readers

    var page: Page? { phase.page }

    var activity: Activity {
        switch phase {
        case .starting, .resuming: return .starting
        case let .loading(page): return page.loaded ? .chat : .starting
        case .handingOver, .showing: return .chat
        case .failed, .signingIn, .closed: return .noSession
        }
    }

    /// The loading screen shows the start status ("Starting Zeus…", "Checking for updates…").
    var showsStartStatus: Bool { phase == .starting }

    /// The chat page can open its settings now (it has loaded once; a reload in progress is the caller's check).
    var canOpenSettings: Bool { page?.loaded == true }

    // MARK: Settings…

    /// Settings… came before the chat page could open them. Returns false for a closed tab.
    @discardableResult
    mutating func wantSettings() -> Bool {
        guard phase != .closed else { return false }
        settingsWanted = true
        return true
    }

    /// The chat page has loaded: true once when Settings… waited for it.
    mutating func takeSettingsWish() -> Bool {
        guard settingsWanted, canOpenSettings else { return false }
        settingsWanted = false
        return true
    }

    // MARK: Mode switch

    /// Returns false when the tab closed or a switch already runs.
    mutating func beginSwitch() -> Bool {
        guard phase != .closed, !isSwitching else { return false }
        isSwitching = true
        return true
    }

    mutating func endSwitch() { isSwitching = false }

    // MARK: Close request

    /// Starts a close request. Returns its number, or nil when the tab closed or a close request already runs.
    mutating func requestClose() -> Int? {
        guard phase != .closed, close == .none else { return nil }
        lastCloseID += 1
        close = .checking(id: lastCloseID)
        return lastCloseID
    }

    /// The close request with this number still runs.
    func closeRuns(_ id: Int) -> Bool { phase != .closed && close.id == id }

    /// A task runs in the tab: close request `id` shows the close question. Returns false when the request ended.
    @discardableResult
    mutating func closeAsks(_ id: Int) -> Bool {
        guard closeRuns(id) else { return false }
        close = .asking(id: id)
        return true
    }

    /// Ends the close request. Returns false when none ran.
    @discardableResult
    mutating func cancelClose() -> Bool {
        guard close != .none else { return false }
        close = .none
        return true
    }
}
