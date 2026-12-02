import Foundation

/// The tab notifications without AppKit: what a page reports (`TabActivityEvent`), the mark of a tab (`TabMark`) and its
/// changes (`TabNotice.receive`), and the settings (`NotifySettings`). `TabNotifier` plays the sound and shows the
/// banner; `TabMarkView` draws the mark. docs/notification-bridge.md is the page contract of the settings.

/// What the activity script of a page (`TabActivity`) reports: a chat or wireframe reply is done, a question waits for
/// an answer, or the background shell of a done chat ended.
enum TabActivityEvent: Equatable {
    /// `background`: Claude Code still runs a background shell or task after the turn.
    case done(background: Bool)
    case question
    case backgroundEnded

    /// The type of the message of the activity script.
    static let messageType = "tab-activity"

    /// `{type: "tab-activity", kind: "done" | "question" | "background-ended", background?: true}`.
    init?(message: [String: Any]) {
        guard message["type"] as? String == Self.messageType else { return nil }
        switch message["kind"] as? String {
        case "done": self = .done(background: NotifySettings.bool(message["background"]) == true)
        case "question": self = .question
        case "background-ended": self = .backgroundEnded
        default: return nil
        }
    }
}

/// The mark of a tab that the person did not see yet.
enum TabMark: String {
    case none
    /// A still pink dot: the chat is done.
    case done
    /// A pink dot with a slow glow pulse: a question waits for an answer.
    case question
    /// A hollow pink ring: the chat is done, a background shell or task still runs.
    case background
}

/// How the mark comes in: it pops in, or the ring fills into the dot.
enum TabMarkAnimation: String {
    case popIn
    case fill
}

/// The sound and the banner of a new mark.
enum TabAlert: String {
    case done
    case question
    case background

    /// The body text of the macOS banner; its title is the tab name.
    var body: String {
        switch self {
        case .done: return "Zeus finished"
        case .question: return "Zeus has a question"
        case .background: return "Zeus finished - a background task is still running"
        }
    }
}

enum TabNotice {
    struct Outcome: Equatable {
        var mark: TabMark
        var animation: TabMarkAnimation?
        var alert: TabAlert?
    }

    /// The new mark of a tab after an event, and the alert (sound and banner) that it gets.
    /// - `inFront`: the person looks at this tab now (the selected tab of the main window of the active app).
    ///   A tab in front gets no mark; with `when == .always` it still gets the alert.
    /// - A tab that has a mark gets no second alert for more of the same: one sound per thing to look at.
    ///   A question after a done reply alerts again, because it waits for the person.
    static func receive(_ event: TabActivityEvent, mark: TabMark, inFront: Bool, when: NotifyWhen) -> Outcome {
        if inFront {
            let fresh = change(.none, event)
            return Outcome(mark: .none, animation: nil, alert: when == .always ? fresh.alert : nil)
        }
        return change(mark, event)
    }

    private static func change(_ mark: TabMark, _ event: TabActivityEvent) -> Outcome {
        switch (mark, event) {
        case (.none, .done(let background)):
            return Outcome(mark: background ? .background : .done, animation: .popIn, alert: background ? .background : .done)
        case (.none, .question):
            return Outcome(mark: .question, animation: .popIn, alert: .question)
        case (.done, .question), (.background, .question):
            return Outcome(mark: .question, animation: .popIn, alert: .question)
        // The status of the background shell came after the end of the turn: the dot becomes the ring, without an alert.
        case (.done, .done(background: true)):
            return Outcome(mark: .background, animation: nil, alert: nil)
        // The background shell ended (or a later turn ended without one): the ring fills into the dot, without an alert.
        case (.background, .backgroundEnded), (.background, .done(background: false)):
            return Outcome(mark: .done, animation: .fill, alert: nil)
        default:
            return Outcome(mark: mark, animation: nil, alert: nil)
        }
    }
}

/// When the dot, the sound, and the banner come.
enum NotifyWhen: String, CaseIterable {
    /// "Only when I'm not looking": the dot on a tab that does not show; the sound and the banner only when the tab is not
    /// the one in front, or Zeus is in the background.
    case unseen
    /// "Always": also the sound and the banner of the tab in front.
    case always
}

/// The notification settings of the app, kept in the user defaults (`Preferences.notifySettings`).
struct NotifySettings: Equatable {
    static let defaultSoundID = "zeus-chime"

    var enabled = true
    var when = NotifyWhen.unseen
    var sound = true
    var soundID = NotifySettings.defaultSoundID
    /// 0 to 100.
    var volume = 50
    var banners = true

    private enum Key {
        static let enabled = "notifyEnabled"
        static let when = "notifyWhen"
        static let sound = "notifySound"
        static let soundID = "notifySoundID"
        static let volume = "notifyVolume"
        static let banners = "notifyBanners"
    }

    /// The saved settings; a missing or damaged value has its default.
    /// `soundIDs`: the sounds of this Mac; a saved sound that is not one of them has the default sound.
    static func load(from defaults: UserDefaults, soundIDs: [String]) -> NotifySettings {
        var settings = NotifySettings()
        if let value = bool(defaults.object(forKey: Key.enabled)) { settings.enabled = value }
        if let value = defaults.string(forKey: Key.when).flatMap(NotifyWhen.init(rawValue:)) { settings.when = value }
        if let value = bool(defaults.object(forKey: Key.sound)) { settings.sound = value }
        if let value = defaults.string(forKey: Key.soundID), soundIDs.contains(value) { settings.soundID = value }
        if let value = volume(defaults.object(forKey: Key.volume)) { settings.volume = value }
        if let value = bool(defaults.object(forKey: Key.banners)) { settings.banners = value }
        return settings
    }

    func save(to defaults: UserDefaults) {
        defaults.set(enabled, forKey: Key.enabled)
        defaults.set(when.rawValue, forKey: Key.when)
        defaults.set(sound, forKey: Key.sound)
        defaults.set(soundID, forKey: Key.soundID)
        defaults.set(volume, forKey: Key.volume)
        defaults.set(banners, forKey: Key.banners)
    }

    /// Applies the fields of a `notify-settings-set` message: any of `enabled`, `when`, `sound`, `soundId`, `volume`,
    /// `banners`. A field with a value that is not valid does not change; its name is in the result.
    mutating func apply(_ message: [String: Any], soundIDs: [String]) -> [String] {
        var invalid: [String] = []
        func take<T>(_ name: String, _ parse: (Any?) -> T?, _ assign: (T) -> Void) {
            guard message.keys.contains(name) else { return }
            if let value = parse(message[name]) { assign(value) } else { invalid.append(name) }
        }
        take("enabled", Self.bool) { enabled = $0 }
        take("when", { ($0 as? String).flatMap(NotifyWhen.init(rawValue:)) }) { when = $0 }
        take("sound", Self.bool) { sound = $0 }
        take("soundId", { ($0 as? String).flatMap { soundIDs.contains($0) ? $0 : nil } }) { soundID = $0 }
        take("volume", Self.volume) { volume = $0 }
        take("banners", Self.bool) { banners = $0 }
        return invalid
    }

    /// The settings object of the `notify-settings` event.
    var page: [String: Any] {
        ["enabled": enabled, "when": when.rawValue, "sound": sound, "soundId": soundID, "volume": volume, "banners": banners]
    }

    /// A JSON or property list boolean; a number is not a boolean.
    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// An integer from 0 to 100; a boolean, a fraction, or a number out of that range is not a volume.
    static func volume(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), (0...100).contains(double) else { return nil }
        return Int(double)
    }
}
