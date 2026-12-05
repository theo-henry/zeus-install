import Foundation

/// A release version X.Y.Z. Development versions such as "0.0.0-dev" are not versions here.
struct Version: Comparable, CustomStringConvertible {
    let parts: [Int]

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        self.parts = parts.map { $0! }
    }

    static func < (lhs: Version, rhs: Version) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    var description: String { parts.map(String.init).joined(separator: ".") }
}

/// Why one read of the app releases gave no answer.
enum UpdateCheckFailure: String, Codable, Equatable {
    /// The GitHub CLI is not installed.
    case noGH = "no-gh"
    /// GitHub answered, but this GitHub login has no access to the zeus repo (or no login).
    case noAccess = "no-access"
    /// GitHub did not answer in time.
    case timedOut = "timed-out"
    /// No answer from GitHub (offline), or an answer that is not a release list.
    case unreachable
    /// The zeus repo has no app release.
    case noRelease = "no-release"

    /// Why `gh api` gave no release list, from its exit status and error output: no answer in time (status -2: the time
    /// limit ended it), no access (GitHub answered 401, 403, or 404, also for a private repo without access, or gh has
    /// no login), or no answer.
    static func of(status: Int32, errors: String) -> UpdateCheckFailure {
        if status == -2 { return .timedOut }
        let noAccess = ["HTTP 401", "HTTP 403", "HTTP 404", "gh auth login", "not logged in", "authentication"]
        if noAccess.contains(where: { errors.localizedCaseInsensitiveContains($0) }) { return .noAccess }
        return .unreachable
    }

    /// The result in the words of the update panel: "Last checked: <time>, result: <this>".
    var words: String {
        switch self {
        case .noGH: return "the GitHub CLI (gh) is not installed"
        case .noAccess: return "no access to the Zeus releases"
        case .timedOut, .unreachable: return "GitHub did not answer"
        case .noRelease: return "no Zeus app release was found"
        }
    }

    /// What the user can do, in one sentence.
    var advice: String {
        switch self {
        case .noGH: return "Run the Zeus Setup to install it."
        case .noAccess: return "Check your GitHub login (gh auth status) and your access to the Zeus repos."
        case .timedOut, .unreachable: return "Check the internet connection and try again."
        case .noRelease: return "Try again later."
        }
    }
}

/// The result of one read of the app releases.
enum UpdateCheckOutcome: Equatable {
    /// The installed version is the newest release (or newer).
    case current(latest: String)
    /// A newer release exists.
    case available(latest: String)
    case failed(UpdateCheckFailure)

    /// From the newest release and the installed version.
    static func from(newest: Version?, installed: Version) -> UpdateCheckOutcome {
        guard let newest else { return .failed(.noRelease) }
        return newest > installed ? .available(latest: newest.description) : .current(latest: newest.description)
    }
}

/// The last check of the app releases, kept across app starts in `~/Library/Application Support/Zeus/update-check.json`,
/// so that the update panel can say when Zeus checked and what it found, and the newest release that Zeus found stays
/// on offer when a later check fails.
struct UpdateCheckRecord: Codable, Equatable {
    var version = 1
    /// The last check: when it ended and its result.
    var checkedAt: Date
    /// "current", "available", or the raw value of an `UpdateCheckFailure`.
    var result: String
    /// The newest app release of the last check that GitHub answered.
    var latest: String?
    /// When GitHub last answered.
    var answeredAt: Date?

    init(checkedAt: Date, result: String, latest: String? = nil, answeredAt: Date? = nil) {
        self.checkedAt = checkedAt
        self.result = result
        self.latest = latest
        self.answeredAt = answeredAt
    }

    /// The failure of the last check, or nil when GitHub answered.
    var failure: UpdateCheckFailure? { UpdateCheckFailure(rawValue: result) }

    /// The record after a check that ended at `now`. A failed check keeps the last answer (`latest`, `answeredAt`).
    static func after(_ previous: UpdateCheckRecord?, outcome: UpdateCheckOutcome, now: Date) -> UpdateCheckRecord {
        switch outcome {
        case .current(let latest):
            return UpdateCheckRecord(checkedAt: now, result: "current", latest: latest, answeredAt: now)
        case .available(let latest):
            return UpdateCheckRecord(checkedAt: now, result: "available", latest: latest, answeredAt: now)
        case .failed(let failure):
            return UpdateCheckRecord(checkedAt: now, result: failure.rawValue, latest: previous?.latest,
                                     answeredAt: previous?.answeredAt)
        }
    }

    /// The release on offer: the newest release that GitHub named, when it is newer than the installed version.
    /// A failed check does not take back an offer, as long as the installed version is older.
    func offer(installed: String) -> String? {
        guard let latest, let newest = Version(latest), let current = Version(installed), newest > current else { return nil }
        return newest.description
    }

    /// The last check in the words of the update panel. It says "up to date" only when GitHub answered at the last check.
    func summary(installed: String, now: Date) -> String {
        let when = Self.ago(checkedAt, now: now)
        if let failure { return "Last checked: \(when), result: \(failure.words)" }
        if let offer = offer(installed: installed) { return "Last checked: \(when), result: Zeus \(offer) is available" }
        return "Last checked: \(when), result: up to date"
    }

    /// "just now", "5 min ago", "3 h ago", "2 days ago". A time in the future (the clock changed) is "just now".
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        if seconds < 2 * 86400 { return "\(seconds / 3600) h ago" }
        return "\(seconds / 86400) days ago"
    }

    // MARK: File

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// The record in a file, or nil when the file is missing or damaged.
    static func read(from url: URL) -> UpdateCheckRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(UpdateCheckRecord.self, from: data)
    }

    func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(self).write(to: url, options: .atomic)
    }

    /// The record as the `lastCheck` object of the `app-update-check` page event.
    func pageInfo(installed: String, now: Date) -> [String: Any] {
        var info: [String: Any] = ["at": ISO8601DateFormatter().string(from: checkedAt), "result": result,
                                   "text": summary(installed: installed, now: now)]
        if let latest { info["latest"] = latest }
        return info
    }
}

/// When the app reads the app releases in the background (`UpdateCenter`). The app checks at launch, then every
/// `interval` while it runs, after each wake, and soon after a launch check that failed. It reads the network only when
/// the last answer of GitHub is older than `interval`, or after a failed check that is older than `retryAfterFailure`, so
/// a Mac that sleeps often does not ask GitHub at each wake. It works with the time of the clock, not with a timer
/// that runs while the Mac is off: a Mac that was off for days checks at its first tick or wake.
enum UpdateSchedule {
    static let interval: TimeInterval = 4 * 3600
    static let retryAfterFailure: TimeInterval = 30 * 60
    /// The timer that looks whether a check is due. It does not count while the Mac sleeps; the wake check does.
    static let tick: TimeInterval = 15 * 60

    enum Reason: String {
        /// The timer.
        case tick
        /// The Mac woke from sleep.
        case wake
        /// The launch check did not get an answer: one more check, soon after the start.
        case afterLaunch = "after-launch"
    }

    /// Whether a background check is due now. `every`: the interval (tests make it shorter).
    static func isDue(_ record: UpdateCheckRecord?, reason: Reason, now: Date, every: TimeInterval = interval) -> Bool {
        if reason == .afterLaunch { return true }
        guard let record else { return true }
        // A clock that went back: the next check fixes the times.
        if record.checkedAt > now { return true }
        if record.failure != nil, now.timeIntervalSince(record.checkedAt) >= retryAfterFailure { return true }
        guard let answered = record.answeredAt, answered <= now else { return true }
        return now.timeIntervalSince(answered) >= every
    }
}
