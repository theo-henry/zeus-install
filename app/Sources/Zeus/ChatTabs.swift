import AppKit
import WebKit

extension Notification.Name {
    /// The name of a tab changed.
    static let zeusTabNameChanged = Notification.Name("ZeusTabNameChanged")
}

/// The name of one chat tab: a name that the user gave in the tab strip, else the project of the chat, else "Project".
/// The app does not keep the names after it quits.
final class TabName {
    static let noProject = "Project"
    private static let maxLength = 120

    /// The project that the chat page shows, or nil when the chat has no project.
    private(set) var project: String?
    /// The name that the user gave the tab, or nil for the automatic name.
    private(set) var custom: String?

    var title: String { custom ?? project ?? Self.noProject }

    func setProject(_ name: String?) {
        let name = Self.clean(name)
        guard name != project else { return }
        project = name
        changed()
    }

    /// An empty name gives the tab its automatic name again.
    func rename(_ name: String?) {
        let name = Self.clean(name)
        guard name != custom else { return }
        custom = name
        changed()
    }

    private func changed() {
        Trace.log("tab name: \(title) project=\(project ?? "-") custom=\(custom ?? "-")")
        NotificationCenter.default.post(name: .zeusTabNameChanged, object: self)
    }

    private static func clean(_ name: String?) -> String? {
        let text = (name ?? "").components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : String(text.prefix(maxLength))
    }

    /// The project message of the chat page: {type: "project", name: <project name or null>}.
    /// Returns nil when the message is not a project message.
    static func project(from message: [String: Any]) -> String?? {
        guard message["type"] as? String == "project" else { return nil }
        return .some(message["name"] as? String)
    }

    /// Sends the project message for chat pages that do not send it themselves: it reads the project
    /// button in the top bar of the chat (zeus-editor src/chat/client/main.js, renderHeader), where
    /// "No project" means no project.
    static let projectScript = WKUserScript(source: """
        (() => {
          const bridge = window.webkit?.messageHandlers?.zeusApp;
          if (!bridge || !location.pathname.startsWith("/chat/")) return;
          let last;
          const report = () => {
            const label = document.querySelector(".project-pill .pill-text");
            if (!label) return;
            const text = label.textContent.trim();
            const name = text === "No project" ? null : text;
            if (name === last) return;
            last = name;
            bridge.postMessage({ type: "project", name });
          };
          new MutationObserver(report).observe(document.documentElement, { subtree: true, childList: true, characterData: true });
          report();
        })();
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
}

/// A chat window with tabs. The app draws the tabs itself in the title bar, because the macOS tab bar
/// cannot take the Zeus theme or a Rename item, and macOS shows it whenever a window has two tabs.
final class ChatWindowController: NSWindowController, NSWindowDelegate {
    private(set) var tabs: [ChatTab] = []
    private(set) var selectedTab: ChatTab?
    private var strip: TabStripView!
    private let tabArea = NSView()
    var onClosed: ((ChatWindowController) -> Void)?

    init() {
        let window = ChatTabWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                   backing: .buffered, defer: false)
        window.title = TabName.noProject
        // The chat page draws its own header; the title bar keeps the window buttons and the tabs.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // An empty toolbar makes the title bar as high as the tabs and centres the window buttons in it.
        window.toolbar = NSToolbar(identifier: "ZeusChatTabs")
        window.toolbarStyle = .unifiedCompact
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 640, height: 480)
        window.tabbingMode = .disallowed
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = LoaderPage.background
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        strip = TabStripView(controller: self)
        let container = NSView()
        for view in [strip!, tabArea] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        window.contentView = container
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: container.topAnchor),
            strip.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            strip.heightAnchor.constraint(equalToConstant: TabStripView.height),
            tabArea.topAnchor.constraint(equalTo: strip.bottomAnchor),
            tabArea.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            tabArea.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tabArea.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        window.setFrameAutosaveName("ZeusChatWindow")
        if window.frame.origin == .zero { window.center() }
        NotificationCenter.default.addObserver(self, selector: #selector(tabNameChanged(_:)),
                                               name: .zeusTabNameChanged, object: nil)
        // The person looks at the selected tab again: it has nothing unseen.
        NotificationCenter.default.addObserver(self, selector: #selector(selectedTabSeen),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(selectedTabSeen),
                                               name: NSWindow.didBecomeMainNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(selectedTabSeen),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(selectedTabSeen),
                                               name: NSWindow.didDeminiaturizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(notifySettingsChanged),
                                               name: .zeusNotifySettingsChanged, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func add(_ tab: ChatTab) {
        tab.host = self
        tabs.append(tab)
        tab.view.translatesAutoresizingMaskIntoConstraints = false
        tabArea.addSubview(tab.view)
        NSLayoutConstraint.activate([
            tab.view.topAnchor.constraint(equalTo: tabArea.topAnchor),
            tab.view.bottomAnchor.constraint(equalTo: tabArea.bottomAnchor),
            tab.view.leadingAnchor.constraint(equalTo: tabArea.leadingAnchor),
            tab.view.trailingAnchor.constraint(equalTo: tabArea.trailingAnchor),
        ])
        select(tab)
    }

    func select(_ tab: ChatTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        let changed = selectedTab !== tab
        let previous = selectedTab
        // Speech to text stops in the tab that the user leaves; its page keeps the text.
        if changed, let previous = selectedTab {
            SpeechService.shared.stop(in: previous.webView, reason: "tab hidden")
            previous.rememberKeyboard()
        }
        selectedTab = tab
        // The person saw the tab that they leave, and sees the tab that they open.
        if changed, let previous { seen(previous) }
        seen(tab)
        for other in tabs { other.view.isHidden = other !== tab }
        window?.title = tab.tabName.title
        strip.reload()
        strip.modeBar.update(tab: tab)
        WebViewHandler.matchTitleBar(of: window, to: tab.webView)
        if changed {
            ZeusMode.lastUsed = tab.mode
            window?.makeFirstResponder(tab.focusView)
            Trace.log("tab selected: \(tab.session.pid) \(tab.tabName.title)")
        }
    }

    /// Shows the tab and its window in front of all other windows, with the keyboard in the chat page,
    /// also when Zeus Editor is in another app (the default browser).
    func bringToFront(_ tab: ChatTab) {
        guard tabs.contains(where: { $0 === tab }), let window else { return }
        select(tab)
        if window.isMiniaturized { window.deminiaturize(nil) }
        Front.activate()
        Front.show(window)
        window.makeFirstResponder(tab.webView)
        let inPage = (window.firstResponder as? NSView)?.isDescendant(of: tab.webView) ?? false
        Trace.log("chat focused: \(tab.session.pid) \(tab.tabName.title) page-has-keyboard=\(inPage)")
    }

    /// Shows the tab next to the selected tab: +1 is the tab to the right, -1 the tab to the left.
    func selectTab(offset: Int) {
        guard tabs.count > 1, let selectedTab, let index = tabs.firstIndex(where: { $0 === selectedTab }) else { return }
        select(tabs[(index + offset + tabs.count) % tabs.count])
    }

    /// The tab shows first, so that its close question is about the tab in view.
    func close(_ tab: ChatTab) {
        select(tab)
        tab.requestClose()
    }

    /// Called by a tab that has closed. The window closes with its last tab.
    func remove(_ tab: ChatTab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tabs.remove(at: index)
        tab.view.removeFromSuperview()
        TabNotifier.shared.removeBanner(tabID: tab.id)
        tab.host = nil
        if tabs.isEmpty {
            selectedTab = nil
            window?.close()
        } else if selectedTab === tab {
            selectedTab = nil
            select(tabs[min(index, tabs.count - 1)])
        } else {
            strip.reload()
        }
    }

    /// An EU tab has a new session cost. The title bar shows the cost of the selected tab.
    func tabCostChanged(_ tab: ChatTab) {
        guard tab === selectedTab else { return }
        strip.modeBar.update(tab: tab)
    }

    /// A page of the tab reports activity (`TabActivity`): the mark of the tab, its sound, and its banner (`TabNotice`).
    func recordActivity(_ event: TabActivityEvent, in tab: ChatTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        let settings = TabNotifier.shared.settings
        guard settings.enabled else { return }
        let outcome = TabNotice.receive(event, mark: tab.mark, inFront: isInFront(tab), when: settings.when)
        if outcome.mark != tab.mark {
            Trace.log("tab mark: \(tab.session.pid) \(tab.mark.rawValue) -> \(outcome.mark.rawValue)")
            tab.mark = outcome.mark
            strip.item(of: tab)?.showMark(animation: outcome.animation)
        }
        if let alert = outcome.alert { TabNotifier.shared.alert(alert, tabID: tab.id, tabName: tab.tabName.title) }
    }

    /// The person looks at this tab now: the selected tab of the main window, while Zeus is the active app.
    private func isInFront(_ tab: ChatTab) -> Bool {
        guard tab === selectedTab, let window, NSApp.isActive, window.isMainWindow, !window.isMiniaturized else { return false }
        return window.occlusionState.contains(.visible)
    }

    private func seen(_ tab: ChatTab) {
        TabNotifier.shared.removeBanner(tabID: tab.id)
        guard tab.mark != .none else { return }
        tab.mark = .none
        strip.item(of: tab)?.showMark(animation: nil)
    }

    @objc private func selectedTabSeen() {
        guard let selectedTab, isInFront(selectedTab) else { return }
        seen(selectedTab)
    }

    /// With the notifications off, no tab keeps a mark.
    @objc private func notifySettingsChanged() {
        guard !TabNotifier.shared.settings.enabled else { return }
        tabs.forEach(seen)
    }

    /// A tab switched its mode: its label shows its new mode, and the title bar the mode of the selected tab.
    func tabModeChanged(_ tab: ChatTab) {
        strip.reload()
        if tab === selectedTab {
            strip.modeBar.update(tab: tab)
            WebViewHandler.matchTitleBar(of: window, to: tab.webView)
        }
    }

    /// A tab switch started or ended, or the EU vault opened or locked.
    func modeChanged() { strip.modeBar.update(tab: selectedTab) }

    /// The update pop-up of this window, below its update button (`UpdateCenter`).
    func showUpdatePopover() { strip.updateButton.showPopover() }

    #if DEBUG
    /// Test action: what the mode bar of this window shows.
    var modeBarState: String { strip.modeBar.state }
    var weekCost: WeekCostView { strip.modeBar.weekCost }
    var updateButton: UpdateButton { strip.updateButton }
    /// The tabs that show a mark: "<index>:<mark>", with "~pulse" while the question glow pulses.
    var markedTabs: [String] {
        tabs.indices.compactMap { index in strip.item(of: tabs[index])?.markState.map { "\(index):\($0)" } }
    }
    /// Where the tabs start, and whether the toolbar bar of full screen hides until the pointer goes to the top of the screen.
    /// In full screen, macOS moves the title bar and its toolbar into a window of their own. When the bar hides, that window
    /// waits at the top of the screen and goes above the top edge of this window; when it always shows, it ends at the top
    /// edge of this window and covers the tabs. The test reads the place of that window, not `NSApp.presentationOptions`:
    /// the options of Zeus read empty while another app is active, and in the tests Zeus runs behind the active app
    /// (ZEUS_APP_TEST_BACKGROUND). The place of the bar stays when another app becomes active.
    var layoutState: String {
        guard let window else { return "none" }
        let fullScreen = window.styleMask.contains(.fullScreen)
        let toolbar: String
        if !fullScreen {
            toolbar = "-"
        } else if let bar = window.standardWindowButton(.closeButton)?.window, bar !== window {
            toolbar = bar.frame.maxY > window.frame.maxY + 1 ? "auto-hide" : "always"
        } else {
            toolbar = "unknown"
        }
        return "fullScreen=\(fullScreen) firstTab=\(strip.firstTabFrame.map { "\(Int($0.minX))" } ?? "-") toolbar=\(toolbar)"
    }
    #endif

    #if DEBUG
    /// Test actions: open the rename field of a tab, and save a name in it as Return does.
    func startRename(_ tab: ChatTab) { strip.item(of: tab)?.startRename() }
    func endRename(_ tab: ChatTab, name: String) { strip.item(of: tab)?.saveRename(name) }
    #endif

    @objc private func tabNameChanged(_ notification: Notification) {
        guard tabs.contains(where: { $0.tabName === notification.object as AnyObject }) else { return }
        if let selectedTab {
            window?.title = selectedTab.tabName.title
            strip.modeBar.update(tab: selectedTab)
        }
        strip.reload()
    }

    /// The red close button of the window quits Zeus: every tab of every window closes, and the app stops. The quit asks
    /// first only when Zeus still runs a task in a tab (`AppDelegate.applicationShouldTerminate`). Cmd+W and the close
    /// button of a tab close one tab (`closeSelectedTab`, `close`).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !tabs.isEmpty else { return true }
        Trace.log("window close button: quit")
        // Not from inside the close of the window: the quit can wait for callbacks on the main queue.
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        return false
    }

    /// Cmd+W: closes the selected tab, and the window with its last tab.
    func closeSelectedTab() {
        guard let selectedTab else { window?.close(); return }
        close(selectedTab)
    }

    /// In full screen, macOS shows the title bar and its toolbar in a bar of their own, above the top of the window,
    /// in the window colour (white under a light page). That bar covered the tabs all the time; now it shows only
    /// with the menu bar, when the pointer goes to the top of the screen, as the title bar of a window in full screen.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = [])
        -> NSApplication.PresentationOptions {
        proposedOptions.union(.autoHideToolbar)
    }

    /// The window buttons go in full screen and come back after it: the tabs move to the left edge and back.
    func windowDidEnterFullScreen(_ notification: Notification) { strip.needsLayout = true }
    func windowDidExitFullScreen(_ notification: Notification) {
        strip.needsLayout = true
        // Tests (ZEUS_APP_TEST_BACKGROUND): the window goes back behind the windows of other apps.
        if Front.background { Front.show(window) }
    }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        onClosed?(self)
    }
}

/// The window of the chat tabs: Control-Tab and Control-Shift-Tab show the next and the previous tab.
final class ChatTabWindow: NSWindow {
    private var tabs: ChatWindowController? { windowController as? ChatWindowController }

    override func selectNextTab(_ sender: Any?) { tabs?.selectTab(offset: 1) }
    override func selectPreviousTab(_ sender: Any?) { tabs?.selectTab(offset: -1) }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(selectNextTab(_:)) || menuItem.action == #selector(selectPreviousTab(_:)) {
            return (tabs?.tabs.count ?? 0) > 1
        }
        return super.validateMenuItem(menuItem)
    }

    /// A click in the chat page or in the terminal gives that part of the tab the keyboard before the click goes on.
    /// The click that only brings an inactive window to the front does not reach the page (WebKit does not take
    /// the first click), so without this the keyboard stays in the terminal, and Cmd+V in the chat box pastes there.
    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type),
           let hit = contentView?.superview?.hitTest(event.locationInWindow) {
            tabs?.selectedTab?.giveKeyboard(forClickOn: hit)
        }
        super.sendEvent(event)
    }

    /// The web page must not take the shortcuts of the app actions (such as Control-Tab) before the menu does.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        switch ShortcutSettings.shared.action(for: event) {
        case .nextTab?:
            tabs?.selectTab(offset: 1)
            return true
        case .prevTab?:
            tabs?.selectTab(offset: -1)
            return true
        case let action?:
            if (NSApp.delegate as? AppDelegate)?.perform(action) == true { return true }
        case nil:
            break
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The tabs of a chat window in the Zeus chat theme (zeus-editor src/chat/chat.css): a click shows a tab,
/// a right-click renames or closes it, and + opens a new tab.
final class TabStripView: NSView {
    static let height: CGFloat = 40
    private weak var controller: ChatWindowController?
    private let stack = NSStackView()
    private let addButton = HoverButton(symbol: "plus", label: "New Tab")
    /// The mode of the selected tab (`Standard | EU`), its EU data access and EU session cost, and the EU vault menu.
    let modeBar = ModeBarView()
    /// Shows when a newer Zeus release exists (`UpdateCenter`), left of the mode bar.
    let updateButton = UpdateButton()
    private var leadingConstraint: NSLayoutConstraint!

    init(controller: ChatWindowController) {
        self.controller = controller
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Tabs")

        stack.orientation = .horizontal
        stack.spacing = 4
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addButton.target = self
        addButton.action = #selector(newTab)
        addSubview(addButton)
        // The update button and the mode bar in one row: a hidden update button takes no room.
        let trailing = NSStackView(views: [updateButton, modeBar])
        trailing.orientation = .horizontal
        trailing.alignment = .centerY
        trailing.spacing = 12
        trailing.translatesAutoresizingMaskIntoConstraints = false
        addSubview(trailing)
        leadingConstraint = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 80)
        NSLayoutConstraint.activate([
            leadingConstraint,
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.leadingAnchor.constraint(equalTo: stack.trailingAnchor, constant: 4),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -12),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLeadingInset()
    }

    override func layout() {
        super.layout()
        updateLeadingInset()
    }

    /// Room for the window buttons, which macOS hides in full screen.
    private func updateLeadingInset() {
        guard let window else { return }
        var inset: CGFloat = 12
        if !window.styleMask.contains(.fullScreen), let zoom = window.standardWindowButton(.zoomButton), zoom.window != nil {
            inset = zoom.convert(zoom.bounds, to: nil).maxX + 14
        }
        if leadingConstraint.constant != inset { leadingConstraint.constant = inset }
    }

    #if DEBUG
    /// Test only: the frame of the first tab, in window points.
    var firstTabFrame: NSRect? { stack.arrangedSubviews.first.map { $0.convert($0.bounds, to: nil) } }
    #endif

    // MARK: Moving and zooming the window from the empty part of the strip

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
        } else {
            window.performDrag(with: event)
        }
    }

    // MARK: Tabs

    func reload() {
        guard let controller else { return }
        let old = stack.arrangedSubviews.compactMap { $0 as? TabItemView }
        // An item stays while its tab is open, so that an open rename field stays across updates.
        let items = controller.tabs.map { tab in old.first { $0.tab === tab } ?? TabItemView(tab: tab, strip: self) }
        for item in old where !items.contains(where: { $0 === item }) { item.removeFromSuperview() }
        for (index, item) in items.enumerated() where stack.arrangedSubviews.firstIndex(of: item) != index {
            item.removeFromSuperview()
            stack.insertArrangedSubview(item, at: index)
        }
        for item in items { item.update(selected: item.tab === controller.selectedTab) }
    }

    fileprivate func item(of tab: ChatTab) -> TabItemView? {
        stack.arrangedSubviews.lazy.compactMap { $0 as? TabItemView }.first { $0.tab === tab }
    }

    func select(_ tab: ChatTab) { controller?.select(tab) }
    func close(_ tab: ChatTab) { controller?.close(tab) }

    @objc private func newTab() {
        Front.show(window)
        NSApp.sendAction(#selector(AppDelegate.newChat(_:)), to: nil, from: self)
    }
}

/// The Zeus chat colours of the tab strip (zeus-editor src/chat/chat.css).
enum TabColors {
    static let selected = NSColor(srgbRed: 19/255, green: 53/255, blue: 97/255, alpha: 1)       // --ink-600
    static let selectedBorder = NSColor(srgbRed: 36/255, green: 71/255, blue: 122/255, alpha: 1) // --line-strong
    static let hover = NSColor(srgbRed: 13/255, green: 42/255, blue: 78/255, alpha: 1)          // --ink-800
    static let border = NSColor(srgbRed: 26/255, green: 58/255, blue: 100/255, alpha: 1)        // --line
    static let text = NSColor(srgbRed: 241/255, green: 246/255, blue: 249/255, alpha: 1)        // --fg
    static let dimText = NSColor(srgbRed: 169/255, green: 189/255, blue: 213/255, alpha: 1)     // --fg-dim
    static let focus = NSColor(srgbRed: 55/255, green: 114/255, blue: 1, alpha: 1)               // --venus
    static let field = NSColor(srgbRed: 11/255, green: 37/255, blue: 69/255, alpha: 1)          // --ink-900
}

/// A borderless icon button with the hover surface of the ghost buttons of the chat.
private final class HoverButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }

    init(symbol: String, label: String) {
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        imagePosition = .imageOnly
        isBordered = false
        toolTip = label
        setAccessibilityLabel(label)
        wantsLayer = true
        layer?.cornerRadius = 7
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = hovering ? TabColors.hover.cgColor : NSColor.clear.cgColor
        contentTintColor = hovering ? TabColors.text : TabColors.dimText
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}

/// One tab: the green EU badge of an EU tab, its name, and a close button on the selected tab and under the pointer.
private final class TabItemView: NSView, NSTextFieldDelegate {
    private static let font = NSFont(name: "ObjectSans-Regular", size: 13) ?? .systemFont(ofSize: 13)
    private static let selectedFont = NSFont(name: "PPObjectSans-Semibold", size: 13) ?? .boldSystemFont(ofSize: 13)
    private static let width: (min: CGFloat, max: CGFloat) = (96, 220)

    private(set) weak var tab: ChatTab?
    private weak var strip: TabStripView?
    private let label = NSTextField(labelWithString: "")
    private let badge = ModeBadge()
    private var labelAfterBadge: NSLayoutConstraint!
    private var labelAtStart: NSLayoutConstraint!
    private let closeButton = HoverButton(symbol: "xmark", label: "Close Tab")
    /// The mark of the tab, where its close button shows under the pointer.
    private let markView = TabMarkView()
    private var field: NSTextField?
    private var selected = false
    private var hovering = false { didSet { updateAppearance() } }

    init(tab: ChatTab, strip: TabStripView) {
        self.tab = tab
        self.strip = strip
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)

        label.font = Self.font
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        addSubview(badge)
        closeButton.target = self
        closeButton.action = #selector(closeTab)
        addSubview(closeButton)
        addSubview(markView)
        // As wide as the maximum while there is room, narrower when the window has many tabs.
        let preferred = widthAnchor.constraint(equalToConstant: Self.width.max)
        preferred.priority = .defaultLow
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            widthAnchor.constraint(greaterThanOrEqualToConstant: Self.width.min),
            widthAnchor.constraint(lessThanOrEqualToConstant: Self.width.max),
            preferred,
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 4),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            markView.centerXAnchor.constraint(equalTo: closeButton.centerXAnchor),
            markView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        labelAfterBadge = label.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 6)
        labelAtStart = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    private var name: String { tab?.tabName.title ?? "" }
    private var isEU: Bool { tab?.mode == .eu }

    func update(selected: Bool) {
        self.selected = selected
        label.stringValue = name
        let eu = isEU
        badge.isHidden = !eu
        labelAtStart.isActive = !eu
        labelAfterBadge.isActive = eu
        toolTip = eu ? "\(name) (EU chat)" : name
        setAccessibilityValue(selected)
        updateAppearance()
        updateAccessibility()
    }

    /// The name, "EU" for an EU tab, and what the mark says.
    private func updateAccessibility() {
        var text = isEU ? "\(name), EU" : name
        switch selected ? TabMark.none : tab?.mark ?? .none {
        case .done: text += ", finished"
        case .question: text += ", has a question"
        case .background: text += ", finished, a background task is still running"
        case .none: break
        }
        setAccessibilityLabel(text)
    }

    private func updateAppearance() {
        let renaming = field != nil
        layer?.backgroundColor = (selected ? TabColors.selected : hovering ? TabColors.hover : .clear).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = (selected ? TabColors.selectedBorder : TabColors.border).cgColor
        label.font = selected ? Self.selectedFont : Self.font
        label.textColor = selected ? TabColors.text : TabColors.dimText
        label.isHidden = renaming
        badge.isHidden = renaming || !isEU
        closeButton.isHidden = renaming || !(selected || hovering)
        // The close button takes the place of the mark under the pointer.
        markView.isHidden = renaming || !closeButton.isHidden
        // A new tab item (the strip reloads) shows the mark that the tab has, without the pop-in.
        let mark = selected ? TabMark.none : tab?.mark ?? .none
        if markView.mark != mark { markView.show(mark, animation: nil) }
    }

    /// The tab has a new mark: it comes in with its animation.
    func showMark(animation: TabMarkAnimation?) {
        let mark = selected ? TabMark.none : tab?.mark ?? .none
        markView.show(mark, animation: animation)
        updateAccessibility()
    }

    #if DEBUG
    var markState: String? { markView.isHidden || markView.mark == .none ? nil : markView.state }
    #endif

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        guard let tab else { return }
        strip?.select(tab)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Rename Tab…", action: #selector(startRename), keyEquivalent: "").target = self
        if let tab {
            let other: ZeusMode = tab.mode == .eu ? .standard : .eu
            let item = menu.addItem(withTitle: "Switch Tab to \(other.title)…", action: #selector(switchMode), keyEquivalent: "")
            item.target = self
            item.isEnabled = !tab.isSwitching
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Close Tab", action: #selector(closeTab), keyEquivalent: "").target = self
        return menu
    }

    override func accessibilityPerformPress() -> Bool {
        guard let tab else { return false }
        strip?.select(tab)
        return true
    }

    @objc private func closeTab() {
        guard let tab else { return }
        strip?.close(tab)
    }

    @objc private func switchMode() {
        guard let tab else { return }
        strip?.select(tab)
        (NSApp.delegate as? AppDelegate)?.switchTab(tab, to: tab.mode == .eu ? .standard : .eu)
    }

    // MARK: Rename

    @objc func startRename() {
        guard field == nil, let tab else { return }
        strip?.select(tab)
        let field = NSTextField(string: name)
        field.font = Self.selectedFont
        field.textColor = TabColors.text
        field.drawsBackground = false
        field.isBordered = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.placeholderString = tab.tabName.project ?? TabName.noProject
        field.delegate = self
        field.setAccessibilityLabel("Tab name")
        field.translatesAutoresizingMaskIntoConstraints = false
        // The frame of the field, in the focus colour of the chat's rename field.
        let frame = NSView()
        frame.wantsLayer = true
        frame.layer?.cornerRadius = 6
        frame.layer?.borderWidth = 1
        frame.layer?.borderColor = TabColors.focus.cgColor
        frame.layer?.backgroundColor = TabColors.field.cgColor
        frame.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(field)
        addSubview(frame)
        NSLayoutConstraint.activate([
            frame.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            frame.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            frame.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            frame.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            field.leadingAnchor.constraint(equalTo: frame.leadingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: frame.trailingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: frame.centerYAnchor),
        ])
        self.field = field
        updateAppearance()
        tab.rememberKeyboard()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Return saves the name, Escape keeps the old name. An empty name gives the tab its automatic name.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): endRename(save: true); return true
        case #selector(NSResponder.cancelOperation(_:)): endRename(save: false); return true
        default: return false
        }
    }

    #if DEBUG
    func saveRename(_ name: String) {
        field?.stringValue = name
        endRename(save: true)
    }
    #endif

    /// A click somewhere else saves the name, as in the Finder.
    func controlTextDidEndEditing(_ notification: Notification) { endRename(save: true) }

    private func endRename(save: Bool) {
        guard let field else { return }
        self.field = nil
        field.delegate = nil
        let editing = field.currentEditor() != nil
        field.superview?.removeFromSuperview()
        if save { tab?.tabName.rename(field.stringValue) }
        update(selected: selected)
        if editing, let tab { window?.makeFirstResponder(tab.focusView) }
    }
}

/// The small green "EU" badge of an EU tab in the tab strip.
final class ModeBadge: NSView {
    private let label = NSTextField(labelWithString: "EU")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = ModeBarView.euGreen.cgColor
        layer?.cornerRadius = 4
        label.font = NSFont(name: "PPObjectSans-Semibold", size: 10) ?? .boldSystemFont(ofSize: 10)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 15),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 0.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// The right side of the title bar of a chat window, for the selected tab: for an EU tab the EU data access switch of the
/// tab's project and the EU cost (an estimate): the bar of this week's EU spend against the weekly limit with the session
/// cost of the tab (`WeekCostView`), or the session cost label from a Zeus Editor without the week or without any euro
/// rate; the EU vault lock while the vault is open; then the `Standard | EU` control, which switches the selected tab only.
/// A Standard tab shows no cost and no data access switch.
final class ModeBarView: NSView {
    static let euGreen = NSColor(srgbRed: 31/255, green: 122/255, blue: 77/255, alpha: 1)
    private let costLabel = NSTextField(labelWithString: "")
    /// The EU spend of this week and the session cost, in place of `costLabel` when the week and a euro rate are known.
    let weekCost = WeekCostView()
    /// Shows the next week at the end of this one (Sunday 24:00).
    private var weekEndTimer: Timer?
    private var weekEndScheduled: Date?
    /// EU data access of the selected tab's project (zeus `eu-access`): only the user turns it on or off, here.
    private let accessSwitch = NSButton(checkboxWithTitle: "EU data access", target: nil, action: nil)
    /// The EU vault (with isolation): a lock that shows that the vault is open, with a menu.
    private let vaultButton = NSButton()
    private let control = NSSegmentedControl(labels: ZeusMode.allCases.map(\.title), trackingMode: .selectOne,
                                             target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        costLabel.font = NSFont(name: "ObjectSans-Regular", size: 12) ?? .systemFont(ofSize: 12)
        costLabel.textColor = TabColors.dimText
        costLabel.lineBreakMode = .byTruncatingTail
        costLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        accessSwitch.attributedTitle = NSAttributedString(string: "EU data access", attributes: [
            .font: NSFont(name: "ObjectSans-Regular", size: 12) ?? .systemFont(ofSize: 12), .foregroundColor: TabColors.dimText,
            .baselineOffset: 1,
        ])
        accessSwitch.contentTintColor = Self.euGreen
        accessSwitch.target = self
        accessSwitch.action = #selector(toggleAccess)
        accessSwitch.setAccessibilityLabel("EU data access")
        vaultButton.isBordered = false
        vaultButton.imagePosition = .imageOnly
        vaultButton.contentTintColor = Self.euGreen
        vaultButton.target = self
        vaultButton.action = #selector(showVaultMenu)
        vaultButton.translatesAutoresizingMaskIntoConstraints = false
        vaultButton.image = NSImage(systemSymbolName: "lock.open.fill", accessibilityDescription: "EU vault unlocked")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        vaultButton.setAccessibilityLabel("EU vault unlocked")
        vaultButton.toolTip = "EU vault unlocked. It locks when Zeus quits."
        for name in [EUDataAccess.changed, EuroRate.changed, EUWeekStore.changed] {
            NotificationCenter.default.addObserver(self, selector: #selector(accessChanged), name: name, object: nil)
        }
        control.segmentStyle = .rounded
        control.controlSize = .small
        control.target = self
        control.action = #selector(choose)
        control.setAccessibilityLabel("Mode of this tab")
        control.toolTip = "The mode of this tab. Standard: Claude on the Claude Team plan. EU: Claude on Google Vertex AI in the EU, "
            + "for client data work. A switch starts a new chat in this tab; your other tabs keep their mode."
        let stack = NSStackView(views: [accessSwitch, weekCost, costLabel, vaultButton, control])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            costLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
            vaultButton.widthAnchor.constraint(equalToConstant: 20),
            vaultButton.heightAnchor.constraint(equalToConstant: 20),
        ])
        update(tab: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    /// The selected tab, whose mode, cost, and project the bar shows.
    private weak var tab: ChatTab?
    /// The project of the selected tab.
    private var project: String?

    func update(tab: ChatTab?) {
        let changed = self.tab !== tab || self.project != tab?.tabName.project
        self.tab = tab
        project = tab?.tabName.project.flatMap { Handover.validProject($0) ? $0 : nil }
        if tab?.mode == .eu, let project, changed || EUDataAccess.shared.state[project] == nil {
            EUDataAccess.shared.load(project)
        }
        refresh()
    }

    @objc private func accessChanged() { refresh() }

    @objc private func toggleAccess() {
        let on = accessSwitch.state == .on
        refresh()
        guard let project else { return }
        (NSApp.delegate as? AppDelegate)?.setEUDataAccess(project: project, on: on)
    }

    func refresh() {
        let mode = tab?.mode ?? .standard
        let eu = mode == .eu
        let switching = tab?.isSwitching ?? false
        let cost = eu ? tab?.cost : nil
        control.selectedSegment = ZeusMode.allCases.firstIndex(of: mode) ?? 0
        control.isEnabled = tab != nil && !switching
        let rate = EuroRate.shared.latest
        // The week bar needs euros: without any euro rate, the label shows the session cost in USD.
        let week = eu ? EUWeekStore.shared.week : nil
        if let week, let rate {
            weekCost.show(EUWeekReport(week: week, rate: rate, now: Date(), cost: cost))
            weekCost.isHidden = false
            scheduleWeekEnd(week.resetsAt)
        } else {
            weekCost.closePopover()
            weekCost.isHidden = true
        }
        costLabel.isHidden = cost == nil || !weekCost.isHidden
        costLabel.stringValue = cost?.label(rate: rate) ?? ""
        costLabel.toolTip = cost?.detail(rate: rate)
        costLabel.setAccessibilityLabel(cost.map { "\($0.label(rate: rate)). \($0.detail(rate: rate))" })
        let isolated = EUProfile.isolated
        vaultButton.isHidden = !EUVault.shared.isMounted
        let access = project.flatMap { EUDataAccess.shared.state[$0] }
        // EU data access is a limit of EU with isolation only.
        accessSwitch.isHidden = !eu || project == nil || !isolated
        accessSwitch.state = access?.enabled == true ? .on : .off
        accessSwitch.isEnabled = access != nil && !switching
        accessSwitch.toolTip = project.map { project in
            access?.enabled == true
                ? "On: Zeus may read client data rows of \(project) in EU chats. Click to turn it off."
                : "Off: Zeus shows no client data rows of \(project). Only you can turn it on, here; Zeus can not."
        }
    }

    /// At the end of the week the bar shows the new week, empty until the next EU reply sends its total.
    private func scheduleWeekEnd(_ end: Date) {
        guard end > Date(), weekEndScheduled != end else { return }
        weekEndTimer?.invalidate()
        let timer = Timer(fire: end.addingTimeInterval(1), interval: 0, repeats: false) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        weekEndTimer = timer
        weekEndScheduled = end
    }

    /// The vault menu: the lock state.
    private var vaultMenu: NSMenu {
        let menu = NSMenu()
        let state = menu.addItem(withTitle: "EU vault unlocked: it locks when Zeus quits", action: nil, keyEquivalent: "")
        state.isEnabled = false
        return menu
    }

    @objc private func showVaultMenu() {
        let below = vaultButton.isFlipped ? vaultButton.bounds.height + 4 : -4
        vaultMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: below), in: vaultButton)
    }

    #if DEBUG
    var state: String {
        let vault = vaultButton.isHidden ? "-" : "open"
        return "mode=\(ZeusMode.allCases[max(0, control.selectedSegment)].rawValue) enabled=\(control.isEnabled) access=\(accessSwitch.isHidden ? "-" : (accessSwitch.state == .on ? "on" : "off") + (accessSwitch.isEnabled ? "" : "(loading)")) cost=\(weekState ?? (costLabel.isHidden ? "-" : costLabel.stringValue)) vault=\(vault)"
    }

    /// The week bar: "bar <percent>% fill=<percent>% <level> [warning] <week total>/<limit> session=<amount>", or nil when
    /// it does not show.
    private var weekState: String? {
        guard !weekCost.isHidden, let report = weekCost.report else { return nil }
        return "bar \(report.percent)% fill=\(Int((report.fill * 100).rounded()))% \(report.level.rawValue)\(report.level == .over ? " warning" : "") \(report.total)/\(report.limit) session=\(report.session ?? "-")"
    }
    #endif

    @objc private func choose() {
        let index = control.selectedSegment
        // The control shows the mode of the tab until its switch is done.
        refresh()
        guard ZeusMode.allCases.indices.contains(index), let tab else { return }
        (NSApp.delegate as? AppDelegate)?.switchTab(tab, to: ZeusMode.allCases[index])
    }
}
