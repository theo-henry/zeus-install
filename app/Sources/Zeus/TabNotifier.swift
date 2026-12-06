import AppKit
import UserNotifications
import WebKit

/// The sound and the macOS banner of a new tab mark (`TabNotice`), and the notification settings of the pages.
///
/// The bridge is docs/notification-bridge.md:
/// - At document start, `window.zeusApp.notify = {version: 1}` (see `WebViewHandler.pageBridgeScript`).
/// - A page posts `{type: "notify-settings" | "notify-settings-set" | "notify-sound-preview" |
///   "notify-banner-permission-request", ...}` to `window.webkit.messageHandlers.zeusApp`.
/// - The app answers each message with `window.zeusNotify?.onEvent?.({type: "notify-settings", settings, sounds,
///   bannerPermission})` in that page, and sends the same event to every chat page and every page that asked before
///   after each change.
final class TabNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TabNotifier()

    /// The page bridge: `window.zeusApp.notify`.
    static let pageInfo: [String: Any] = ["version": 1]

    struct Sound: Equatable {
        let id: String
        let label: String
        let url: URL
    }

    /// "Play sound for notification" in System Settings > Notifications > Zeus. `none`: the banner permission is not
    /// granted, or macOS shows no sound setting for Zeus.
    enum MacSound: String {
        case on
        case off
        case none
    }

    enum BannerPermission: String {
        case granted
        case denied
        case notDetermined = "not-determined"
    }

    /// The soft sounds of macOS that the settings offer after the Zeus chime, when this Mac has them.
    private static let systemSounds = ["Glass", "Tink", "Pop", "Purr", "Ping"]
    /// Tabs that end at the same moment play one sound.
    private static let soundGap: TimeInterval = 1

    /// The Zeus chime (app/Resources/zeus-chime.wav, made by app/make-chime.py), then the soft sounds of macOS.
    static let sounds: [Sound] = {
        var sounds: [Sound] = []
        if let chime = Bundle.main.url(forResource: "zeus-chime", withExtension: "wav") {
            sounds.append(Sound(id: NotifySettings.defaultSoundID, label: "Zeus chime", url: chime))
        }
        for name in systemSounds {
            let url = URL(fileURLWithPath: "/System/Library/Sounds/\(name).aiff")
            if FileManager.default.fileExists(atPath: url.path) { sounds.append(Sound(id: name.lowercased(), label: name, url: url)) }
        }
        return sounds
    }()
    var sounds: [Sound] { Self.sounds }

    private(set) var settings: NotifySettings
    private(set) var permission = BannerPermission.notDetermined
    /// Opens the tab of a banner that the person clicked: its `ChatTab.id`.
    var openTab: ((String) -> Void)?
    /// The chat pages, which get each change of the settings.
    var chatPages: (() -> [WKWebView])?
    /// The other pages that asked for the settings (Zeus Editor pages).
    private let pages = NSHashTable<WKWebView>.weakObjects()
    private var playing: NSSound?
    private var lastSound: Date?
    private var waitingForPermission: [(Bool) -> Void]?
    /// The app asks again for the sound permission at most once per start.
    private var askedForSound = false
    /// Off turns off the sound of the alerts (not of the preview), as in other Mac apps.
    private(set) var macSound = MacSound.none

    /// Debug builds: with ZEUS_APP_TEST_NOTIFY=trace, the app writes the sounds and the banners to the trace and does not
    /// play or show them; ZEUS_APP_TEST_BANNER_PERMISSION gives the banner permission ("granted", "denied", or
    /// "not-determined", which a request makes "granted").
    private let simulated: Bool = {
        #if DEBUG
        return DebugEnvironment.value("ZEUS_APP_TEST_NOTIFY") == "trace"
        #else
        return false
        #endif
    }()

    private override init() {
        settings = Preferences.notifySettings(soundIDs: Self.sounds.map(\.id))
        super.init()
        #if DEBUG
        if simulated, let value = DebugEnvironment.value("ZEUS_APP_TEST_BANNER_PERMISSION").flatMap(BannerPermission.init(rawValue:)) {
            permission = value
        }
        #endif
    }

    /// The notification center of macOS. A binary outside an app bundle has none.
    private var center: UNUserNotificationCenter? {
        guard !simulated, Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return UNUserNotificationCenter.current()
    }

    /// At the app start, before a banner click can come in.
    func start() {
        center?.delegate = self
        refreshPermission()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) {
            [weak self] _ in self?.refreshPermission()
        }
    }

    /// What the app asks macOS for: banners, and the sound, so that System Settings > Notifications > Zeus has
    /// "Play sound for notification". Zeus shows no badge.
    static let authorizationOptions: UNAuthorizationOptions = [.alert, .sound]

    /// The person can change the permission in System Settings: the app reads it again when it comes to the front.
    private func refreshPermission() {
        if simulated {
            let sound = askedForSound ? "off" : DebugEnvironment.value("ZEUS_APP_TEST_MAC_SOUND") ?? "on"
            setMacSound(permission == .granted ? MacSound(rawValue: sound) ?? .none : .none)
            if permission == .granted { addSound(sound) }
            return
        }
        guard let center else { return }
        center.getNotificationSettings { [weak self] settings in
            let permission: BannerPermission
            switch settings.authorizationStatus {
            case .denied: permission = .denied
            case .notDetermined: permission = .notDetermined
            default: permission = .granted
            }
            let sound = settings.soundSetting == .notSupported ? "not-supported" : settings.soundSetting == .enabled ? "on" : "off"
            DispatchQueue.main.async {
                guard let self else { return }
                self.setPermission(permission)
                self.setMacSound(permission == .granted ? MacSound(rawValue: sound) ?? .none : .none)
                if permission == .granted { self.addSound(sound) }
            }
        }
    }

    /// Zeus 0.1.17 and earlier asked for banners only, so System Settings shows no sound setting for a person who allowed
    /// them then. The app asks again with the sound: macOS shows no question for a permission that the person already
    /// gave, and adds "Play sound for notification" (off). `sound` is that setting: "on", "off", or "not-supported".
    private func addSound(_ sound: String) {
        guard sound == "not-supported", !askedForSound else { return }
        askedForSound = true
        Trace.log("notify: sound permission asked")
        if simulated {
            refreshPermission()
            return
        }
        center?.requestAuthorization(options: Self.authorizationOptions) { [weak self] _, error in
            if let error { Trace.log("notify: sound permission failed: \(error.localizedDescription)") }
            DispatchQueue.main.async { self?.refreshPermission() }
        }
    }

    private func setMacSound(_ value: MacSound) {
        guard value != macSound else { return }
        Trace.log("notify: mac sound \(value.rawValue)")
        macSound = value
        broadcast()
    }

    private func setPermission(_ value: BannerPermission) {
        guard value != permission else { return }
        Trace.log("notify: banner permission \(value.rawValue)")
        permission = value
        broadcast()
    }

    /// Asks macOS once for the banner permission. macOS shows its question only while the permission is not determined.
    private func requestPermission(then done: ((Bool) -> Void)? = nil) {
        guard permission == .notDetermined else { done?(permission == .granted); return }
        if simulated {
            Trace.log("notify: banner permission asked")
            setPermission(.granted)
            refreshPermission()
            done?(true)
            return
        }
        guard let center else { done?(false); return }
        if waitingForPermission != nil {
            if let done { waitingForPermission?.append(done) }
            return
        }
        waitingForPermission = done.map { [$0] } ?? []
        Trace.log("notify: banner permission asked")
        center.requestAuthorization(options: Self.authorizationOptions) { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let waiting = self.waitingForPermission ?? []
                self.waitingForPermission = nil
                self.setPermission(granted ? .granted : .denied)
                self.refreshPermission()
                waiting.forEach { $0(granted) }
            }
        }
    }

    // MARK: Alerts

    /// A tab has a new mark: the sound and the banner, as the settings say.
    func alert(_ alert: TabAlert, tabID: String, tabName: String) {
        guard settings.enabled else { return }
        // The sound plays when both the Zeus setting and "Play sound for notification" of macOS are on. Notifications
        // off in macOS (a denied permission) also turn the sound off; before the first permission question, it plays.
        let sound = settings.sound && macSound != .off && permission != .denied
        let soundText = sound ? "\(settings.soundID)@\(settings.volume)" : settings.sound ? "off-in-mac" : "off"
        Trace.log("notify: alert \(alert.rawValue) tab=\(tabName) sound=\(soundText) banner=\(settings.banners ? "on" : "off")")
        if sound {
            let now = Date()
            if lastSound.map({ now.timeIntervalSince($0) >= Self.soundGap }) ?? true {
                lastSound = now
                play(settings.soundID, volume: settings.volume)
            }
        }
        if settings.banners { showBanner(alert, tabID: tabID, tabName: tabName) }
    }

    private func play(_ id: String, volume: Int) {
        guard volume > 0, let sound = sounds.first(where: { $0.id == id }) ?? sounds.first else { return }
        if simulated {
            Trace.log("notify: sound \(sound.id) volume=\(volume)")
            return
        }
        playing?.stop()
        guard let player = NSSound(contentsOf: sound.url, byReference: true) else { return }
        player.volume = Float(volume) / 100
        playing = player
        // Not in the message of Trace.log: Trace.log makes its message only when there is a trace file (debug builds).
        let played = player.play()
        Trace.log("notify: sound \(sound.id) volume=\(volume) played=\(played)")
    }

    /// One banner per tab: a new banner of a tab replaces its earlier banner.
    private static func bannerID(_ tabID: String) -> String { "zeus-tab-" + tabID }

    private func showBanner(_ alert: TabAlert, tabID: String, tabName: String) {
        requestPermission { [weak self] granted in
            guard let self, granted, self.settings.enabled, self.settings.banners else { return }
            if self.simulated {
                Trace.log("notify: banner \(tabName) | \(alert.body)")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = tabName
            content.body = alert.body
            content.userInfo = ["tab": tabID]
            // The app plays its own sound at the volume of the settings, also without banners: the banner has none, so
            // that one alert never plays two sounds.
            content.sound = nil
            let request = UNNotificationRequest(identifier: Self.bannerID(tabID), content: content, trigger: nil)
            self.center?.add(request) { error in
                if let error { Trace.log("notify: banner failed: \(error.localizedDescription)") } else { Trace.log("notify: banner \(tabName) | \(alert.body)") }
            }
        }
    }

    /// The person saw the tab, or it closed: its banner leaves Notification Center.
    func removeBanner(tabID: String) {
        center?.removeDeliveredNotifications(withIdentifiers: [Self.bannerID(tabID)])
    }

    /// A banner shows also while Zeus is in front (the setting "Always").
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    /// A click on a banner brings Zeus to the front with the tab of the banner.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let tabID = info["tab"] as? String
        let automation = info["automation"] as? String, run = info["run"] as? String
        DispatchQueue.main.async {
            if let automation, let run {
                Trace.log("notify: automation banner clicked")
                AutomationCenter.shared.bannerClicked(automation: automation, run: run)
            } else {
                self.bannerClicked(tabID: tabID)
            }
            completionHandler()
        }
    }

    func bannerClicked(tabID: String?) {
        Trace.log("notify: banner clicked")
        guard let tabID else { return }
        openTab?(tabID)
    }

    // MARK: Page bridge

    /// Handles a `notify-…` message of a page. Returns false for every other message.
    func handle(_ body: Any, from webView: WKWebView?) -> Bool {
        guard let message = body as? [String: Any], let type = message["type"] as? String, type.hasPrefix("notify-") else { return false }
        // Only Zeus pages on this Mac can change the settings.
        guard let webView, let url = webView.url, ["http", "https"].contains(url.scheme ?? ""), WebViewHandler.isLocal(url) else { return true }
        pages.add(webView)
        switch type {
        case "notify-settings":
            send(to: webView)
        case "notify-settings-set":
            var next = settings
            let invalid = next.apply(message, soundIDs: sounds.map(\.id))
            if !invalid.isEmpty { Trace.log("notify: settings not valid: \(invalid.joined(separator: ","))") }
            if next != settings {
                update(next)
            }
            send(to: webView, error: invalid.isEmpty ? nil : "Not a valid value: \(invalid.joined(separator: ", ")).")
        case "notify-sound-preview":
            let id = message["soundId"] as? String ?? settings.soundID
            let volume = NotifySettings.volume(message["volume"]) ?? settings.volume
            Trace.log("notify: preview \(id) volume=\(volume)")
            play(sounds.contains(where: { $0.id == id }) ? id : settings.soundID, volume: volume)
            send(to: webView)
        case "notify-banner-permission-request":
            if settings.banners {
                requestPermission { [weak self, weak webView] _ in
                    guard let self, let webView else { return }
                    self.send(to: webView)
                }
            } else {
                send(to: webView)
            }
        default:
            send(to: webView, error: "Unknown message.")
        }
        return true
    }

    func update(_ next: NotifySettings) {
        settings = next
        Preferences.setNotifySettings(next)
        Trace.log("notify: settings \(next)")
        NotificationCenter.default.post(name: .zeusNotifySettingsChanged, object: nil)
        broadcast()
    }

    private func event(error: String?) -> [String: Any] {
        var event: [String: Any] = [
            "type": "notify-settings",
            "settings": settings.page,
            "sounds": sounds.map { ["id": $0.id, "label": $0.label] },
            "bannerPermission": permission.rawValue,
            "macSound": macSound.rawValue,
        ]
        if let error { event["error"] = error }
        return event
    }

    private func send(to webView: WKWebView, error: String? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: event(error: error)),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.zeusNotify?.onEvent?.(\(json)); void 0")
    }

    /// To every chat page and every page that asked before.
    private func broadcast() {
        var targets = chatPages?() ?? []
        for page in pages.allObjects where !targets.contains(where: { $0 === page }) { targets.append(page) }
        targets.forEach { send(to: $0) }
    }
}

extension Notification.Name {
    /// The notification settings changed.
    static let zeusNotifySettingsChanged = Notification.Name("ZeusNotifySettingsChanged")
}
