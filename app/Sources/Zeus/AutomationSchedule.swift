import Foundation

/// The rules of Settings > Automations and the plan of their runs, without the app: Foundation only, so that
/// app/test/automations compiles this file alone. The contract with Zeus Editor and Zeus is docs/automations.md.
///
/// A rule runs at its planned times. A planned time that passes while the Mac is off or asleep, or while Zeus is closed,
/// runs once at the next tick, with the count of the other planned times that passed (`missed`); the next planned time is
/// then the first one after that tick. A rule that is new, edited (a new `revision`), or turned on again plans from now,
/// so a paused time never runs later.
struct AutomationRule: Equatable {
    enum Kind: String, CaseIterable {
        case changeDigest = "change-digest"
        case jobHealth = "job-health"
        case kpiWatch = "kpi-watch"
        case prompt
    }

    enum Mode: String {
        case standard
        case eu
    }

    enum Notify: String {
        case always
        case problems
        case never
    }

    let id: String
    let name: String
    let kind: Kind
    let project: String
    let mode: Mode
    let enabled: Bool
    let revision: Int
    let createdAt: Date
    let schedule: AutomationScheduleSpec
    let notify: Notify

    /// `a-` and at least 8 lowercase hexadecimal characters: the ID is also a folder name.
    static func validID(_ id: String) -> Bool {
        guard id.hasPrefix("a-"), id.count >= 10, id.count <= 64 else { return false }
        return id.dropFirst(2).allSatisfy { ("0" ... "9").contains($0) || ("a" ... "f").contains($0) }
    }

    /// A rule from its JSON object, or the reason why it is not valid.
    static func parse(_ object: Any) -> Result<AutomationRule, AutomationRuleError> {
        guard let object = object as? [String: Any] else { return .failure(.init("a rule is not an object")) }
        guard let id = object["id"] as? String, validID(id) else { return .failure(.init("a rule has no valid id")) }
        func fail(_ why: String) -> Result<AutomationRule, AutomationRuleError> { .failure(.init("rule \(id): \(why)")) }
        guard let name = object["name"] as? String else { return fail("no name") }
        guard let kind = (object["type"] as? String).flatMap(Kind.init(rawValue:)) else { return fail("unknown type") }
        guard let project = object["project"] as? String, !project.isEmpty, !project.contains("/") else { return fail("no project") }
        guard let mode = (object["mode"] as? String).flatMap(Mode.init(rawValue:)) else { return fail("unknown mode") }
        guard let enabled = object["enabled"] as? Bool else { return fail("no enabled") }
        guard let revisionNumber = object["revision"] as? NSNumber, CFGetTypeID(revisionNumber) != CFBooleanGetTypeID(),
              revisionNumber.doubleValue == revisionNumber.doubleValue.rounded() else { return fail("no revision") }
        guard let createdText = object["createdAt"] as? String, let createdAt = AutomationTime.parse(createdText) else {
            return fail("no createdAt")
        }
        let schedule: AutomationScheduleSpec
        switch AutomationScheduleSpec.parse(object["schedule"]) {
        case let .success(value): schedule = value
        case let .failure(error): return fail(error.message)
        }
        let notify = (object["notify"] as? String).flatMap(Notify.init(rawValue:)) ?? .problems
        return .success(AutomationRule(id: id, name: name, kind: kind, project: project, mode: mode, enabled: enabled,
                                       revision: revisionNumber.intValue, createdAt: createdAt, schedule: schedule, notify: notify))
    }
}

struct AutomationRuleError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// The rules file (`automations.json`), as Zeus Editor writes it. A file that does not parse, or of another version,
/// gives no rules and an error; a single rule that is not valid is left out with its own error.
struct AutomationRules: Equatable {
    var rules: [AutomationRule] = []
    var errors: [String] = []
    /// The file exists but can not be read as rules: the app changes nothing that depends on the rules.
    var unreadable = false

    static func parse(_ data: Data?) -> AutomationRules {
        guard let data else { return AutomationRules() }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return AutomationRules(errors: ["automations.json is not a JSON object"], unreadable: true)
        }
        guard (object["version"] as? NSNumber)?.intValue == 1 else {
            return AutomationRules(errors: ["automations.json has a version that this app does not know"], unreadable: true)
        }
        var result = AutomationRules()
        var seen = Set<String>()
        for item in object["automations"] as? [Any] ?? [] {
            switch AutomationRule.parse(item) {
            case let .success(rule):
                if seen.insert(rule.id).inserted { result.rules.append(rule) } else { result.errors.append("rule \(rule.id): a second rule with this id") }
            case let .failure(error):
                result.errors.append(error.message)
            }
        }
        return result
    }
}

/// When a rule runs: on days at local times in a time zone, or every N hours.
enum AutomationScheduleSpec: Equatable {
    /// `weekdays`: 0 is Sunday; empty is every day.
    case daily(times: [AutomationClock], weekdays: Set<Int>, timeZone: TimeZone)
    case interval(hours: Int)

    static func parse(_ value: Any?) -> Result<AutomationScheduleSpec, AutomationRuleError> {
        guard let object = value as? [String: Any], let kind = object["kind"] as? String else {
            return .failure(.init("no schedule"))
        }
        switch kind {
        case "daily":
            let texts = object["times"] as? [String] ?? []
            let times = texts.compactMap(AutomationClock.init)
            guard !times.isEmpty, times.count == texts.count else { return .failure(.init("schedule times are not valid")) }
            let minutes = times.map(\.minuteOfDay).sorted()
            for (a, b) in zip(minutes, minutes.dropFirst()) where b - a < 60 {
                return .failure(.init("schedule times are less than 60 minutes apart"))
            }
            if let first = minutes.first, let last = minutes.last, minutes.count > 1, first + 24 * 60 - last < 60 {
                return .failure(.init("schedule times are less than 60 minutes apart"))
            }
            let days = object["weekdays"] as? [NSNumber] ?? []
            guard days.allSatisfy({ (0 ... 6).contains($0.intValue) && $0.doubleValue == Double($0.intValue) }) else {
                return .failure(.init("schedule weekdays are not valid"))
            }
            guard let zoneName = object["timeZone"] as? String, let zone = TimeZone(identifier: zoneName) else {
                return .failure(.init("schedule time zone is not valid"))
            }
            return .success(.daily(times: times, weekdays: Set(days.map(\.intValue)), timeZone: zone))
        case "interval":
            guard let hours = object["hours"] as? NSNumber, hours.doubleValue == Double(hours.intValue), (1 ... 168).contains(hours.intValue) else {
                return .failure(.init("schedule hours are not valid"))
            }
            return .success(.interval(hours: hours.intValue))
        default:
            return .failure(.init("unknown schedule kind"))
        }
    }

    /// The first planned time after `date`. `anchor`: the time that an interval counts from.
    /// A local time that happens twice runs once (the earlier); a local time that does not exist runs at the first valid
    /// minute after it.
    func next(after date: Date, anchor: Date) -> Date {
        switch self {
        case let .interval(hours):
            let step = TimeInterval(hours * 3600)
            guard date >= anchor else { return anchor }
            let steps = floor(date.timeIntervalSince(anchor) / step) + 1
            return anchor.addingTimeInterval(steps * step)
        case let .daily(times, weekdays, zone):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            var best: Date?
            for time in times {
                var parts = DateComponents()
                parts.hour = time.hour
                parts.minute = time.minute
                parts.second = 0
                let days: [Int?] = weekdays.isEmpty ? [nil] : weekdays.sorted().map { $0 + 1 }
                for day in days {
                    parts.weekday = day
                    if let found = calendar.nextDate(after: date, matching: parts, matchingPolicy: .nextTime,
                                                     repeatedTimePolicy: .first, direction: .forward),
                       best.map({ found < $0 }) ?? true {
                        best = found
                    }
                }
            }
            // Every schedule has a time; this is only a guard.
            return best ?? date.addingTimeInterval(24 * 3600)
        }
    }
}

/// A local time of day, `HH:MM`.
struct AutomationClock: Equatable {
    let hour: Int
    let minute: Int

    init?(_ text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 2, parts[1].count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]), (0 ... 23).contains(hour), (0 ... 59).contains(minute) else { return nil }
        self.hour = hour
        self.minute = minute
    }

    var minuteOfDay: Int { hour * 60 + minute }
}

enum AutomationTime {
    static func parse(_ text: String) -> Date? {
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text) ?? full.date(from: text)
    }

    /// ISO 8601 in the time zone of this Mac, with its offset.
    static func text(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }
}

/// What the scheduler keeps for each rule (`automation-state.json`, only the app reads it).
struct AutomationRuleState: Codable, Equatable {
    var revision: Int
    var enabled: Bool
    /// The next planned time of the rule.
    var nextDue: Date
    /// The time that an interval counts from: the rule's creation, or when it was last edited or turned on.
    var anchor: Date
}

struct AutomationState: Codable, Equatable {
    var version = 1
    var rules: [String: AutomationRuleState] = [:]
}

/// A run that a tick starts.
struct AutomationDue: Equatable {
    let rule: AutomationRule
    let planned: Date
    let missed: Int
}

enum AutomationPlanner {
    /// The most planned times that `missed` counts; a longer gap counts as this many.
    static let missedLimit = 1000

    /// The runs due at `now` (in the order of their planned times) and the new state. Rules that are gone leave the state.
    static func plan(rules: [AutomationRule], state: AutomationState, now: Date) -> (due: [AutomationDue], state: AutomationState) {
        var next = AutomationState()
        var due: [AutomationDue] = []
        for rule in rules {
            let old = state.rules[rule.id]
            guard rule.enabled else {
                // A paused rule keeps nothing to catch up: turning it on plans from then.
                next.rules[rule.id] = AutomationRuleState(revision: rule.revision, enabled: false, nextDue: old?.nextDue ?? now,
                                                          anchor: old?.anchor ?? rule.createdAt)
                continue
            }
            guard let old, old.enabled, old.revision == rule.revision else {
                // New, edited, or turned on again: the first planned time after now. An interval counts from its creation
                // when it is new, else from now.
                let anchor = old == nil ? rule.createdAt : now
                next.rules[rule.id] = AutomationRuleState(revision: rule.revision, enabled: true,
                                                          nextDue: rule.schedule.next(after: now, anchor: anchor), anchor: anchor)
                continue
            }
            var entry = old
            if entry.nextDue <= now {
                let anchor = entry.anchor
                let planned = entry.nextDue
                var missed = 0
                var cursor = rule.schedule.next(after: planned, anchor: anchor)
                while cursor <= now, missed < missedLimit {
                    missed += 1
                    cursor = rule.schedule.next(after: cursor, anchor: anchor)
                }
                if cursor <= now { cursor = rule.schedule.next(after: now, anchor: anchor) }
                due.append(AutomationDue(rule: rule, planned: planned, missed: missed))
                entry.nextDue = cursor
            }
            next.rules[rule.id] = entry
        }
        due.sort { $0.planned < $1.planned }
        return (due, next)
    }

    /// A run that did not end (the app quit, or the Mac lost power) runs again at the next tick: its planned time is due again.
    static func again(_ planned: Date, rule: String, in state: inout AutomationState) {
        guard var entry = state.rules[rule], entry.enabled else { return }
        if planned < entry.nextDue { entry.nextDue = planned }
        state.rules[rule] = entry
    }

    /// `schedule` when the run starts within 10 minutes of its planned time, else `catch-up`.
    static func trigger(planned: Date, started: Date) -> String {
        started.timeIntervalSince(planned) <= 600 ? "schedule" : "catch-up"
    }

    /// `r-` + UTC start time + 4 hexadecimal characters: sorts by time, unique on one Mac.
    static func runID(started: Date, random: UInt16 = UInt16.random(in: 0 ... .max)) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return "r-" + formatter.string(from: started) + "-" + String(format: "%04x", random)
    }

    static func validRunID(_ id: String) -> Bool {
        id.count == 23 && id.hasPrefix("r-") && id.allSatisfy { $0.isNumber || ("a" ... "f").contains($0) || "rTZ-".contains($0) }
    }
}
