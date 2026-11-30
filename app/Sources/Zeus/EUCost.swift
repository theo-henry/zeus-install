import Foundation

/// The EU session cost that an EU chat page sends after each reply (zeus-editor src/eu/cost.js, the bridge message
/// `cost:<JSON>`). It is an estimate in USD from the transcripts and the Vertex EU prices; USD stays the source of truth.
/// The title bar shows it in euros at the ECB rate (`EuroRate`), or in USD with a note when the app never loaded a rate.
/// A Zeus Editor with the local usage ledger also sends the EU spend of this week on this Mac (`week`, `EUWeek`).
/// Standard sends none.
struct EUCost: Equatable {
    var sessionTotal: Double
    var chatTotal: Double
    var calls: Int
    var unpricedCalls: Int
    var pricesAsOf: String
    /// The EU spend of this week on this Mac, or nil from a Zeus Editor without the ledger.
    var week: EUWeek?

    init?(json: String) {
        guard let data = json.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["mode"] as? String == "eu", object["currency"] as? String == "USD",
              let session = Self.money(object["session_total"])
        else { return nil }
        sessionTotal = session
        chatTotal = Self.money(object["chat_total"]) ?? 0
        calls = Self.count(object["calls"])
        unpricedCalls = Self.count(object["unpriced_calls"])
        pricesAsOf = object["prices_as_of"] as? String ?? ""
        week = (object["week"] as? [String: Any]).flatMap(EUWeek.init(object:))
    }

    /// A USD amount: a finite number of zero or more.
    static func money(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let amount = number.doubleValue
        return amount.isFinite && amount >= 0 ? amount : nil
    }

    static func count(_ value: Any?) -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return 0 }
        let value = number.doubleValue
        return value.isFinite && value >= 0 && value < Double(Int.max) ? Int(value) : 0
    }

    static func amount(_ value: Double, _ currency: String) -> String {
        value > 0 && value < 0.01 ? "< 0.01 \(currency)" : String(format: "%.2f \(currency)", value)
    }

    static func usd(_ value: Double) -> String { amount(value, "USD") }

    /// The amount in euros at the rate, or in USD without a rate.
    static func shown(_ usd: Double, rate: EuroRate.Rate?) -> String {
        guard let rate else { return amount(usd, "USD") }
        return amount(usd / rate.usdPerEUR, "EUR")
    }

    func label(rate: EuroRate.Rate?) -> String {
        "EU session cost (estimate): \(Self.shown(sessionTotal, rate: rate))" + (rate == nil ? " (no euro rate)" : "")
    }

    func detail(rate: EuroRate.Rate?) -> String {
        var text = "This chat: \(Self.shown(chatTotal, rate: rate)). \(calls) model call\(calls == 1 ? "" : "s")"
        if unpricedCalls > 0 { text += ", \(unpricedCalls) not priced (not in the total)" }
        text += "."
        if let rate {
            text += " The estimate is \(Self.usd(sessionTotal)) (this chat: \(Self.usd(chatTotal))), in euros at the ECB rate of \(rate.date): "
                + String(format: "1 EUR = %.4f USD.", rate.usdPerEUR)
        } else {
            text += " The ECB euro rate could not be loaded, so the estimate shows in USD."
        }
        if !pricesAsOf.isEmpty { text += " Vertex EU prices of \(pricesAsOf)." }
        return text
    }
}

/// The EU spend of this week on this Mac, from the local usage ledger of Zeus Editor (the optional `week` object of the
/// cost message, zeus-editor src/eu/ledger.js). Amounts are USD estimates, like the session cost. A week runs from Monday
/// 00:00 to Sunday 24:00 in the local time of the Mac; `resetsAt` is its end. The week total is the same for every EU
/// tab, so the app keeps the newest week of all tabs (`EUWeekStore`).
struct EUWeek: Equatable {
    struct Day: Equatable {
        /// The local day, `yyyy-MM-dd`.
        let day: String
        let usd: Double
        let calls: Int
        let chats: Int
    }

    struct Chat: Equatable {
        let sessionID: String
        let project: String?
        let usd: Double
    }

    struct Model: Equatable {
        let model: String
        let label: String
        let usd: Double
    }

    /// The Monday that starts the week, `yyyy-MM-dd`.
    let starts: String
    let resetsAt: Date
    /// The weekly limit in euros (not enforced), from the EU profile of Zeus Editor.
    let limitEUR: Double
    let usdTotal: Double
    let calls: Int
    let unpricedCalls: Int
    let days: [Day]
    let topChats: [Chat]
    let models: [Model]
    let computedAt: Date

    init?(object: [String: Any]) {
        guard let starts = object["starts"] as? String, Self.dayFormatter.date(from: starts) != nil,
              let resetsAt = Self.date(object["resets_at"]), let computedAt = Self.date(object["computed_at"]),
              let limit = EUCost.money(object["limit_eur"]), limit > 0,
              let total = EUCost.money(object["usd_total"])
        else { return nil }
        self.starts = starts
        self.resetsAt = resetsAt
        self.computedAt = computedAt
        limitEUR = limit
        usdTotal = total
        calls = EUCost.count(object["calls"])
        unpricedCalls = EUCost.count(object["unpriced_calls"])
        days = (object["days"] as? [[String: Any]] ?? []).compactMap { item in
            guard let day = item["day"] as? String, Self.dayFormatter.date(from: day) != nil,
                  let usd = EUCost.money(item["usd"]) else { return nil }
            return Day(day: day, usd: usd, calls: EUCost.count(item["calls"]), chats: EUCost.count(item["chats"]))
        }
        topChats = (object["top_chats"] as? [[String: Any]] ?? []).compactMap { item in
            guard let usd = EUCost.money(item["usd"]) else { return nil }
            let project = (item["project"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
            return Chat(sessionID: item["session_id"] as? String ?? "", project: project, usd: usd)
        }
        models = (object["models"] as? [[String: Any]] ?? []).compactMap { item in
            guard let model = item["model"] as? String, let usd = EUCost.money(item["usd"]) else { return nil }
            let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? model
            return Model(model: model, label: String(label.prefix(40)), usd: usd)
        }
    }

    /// `yyyy-MM-dd` in the local time zone of the Mac.
    static var dayFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    /// An ISO 8601 time, with or without fractions of a second.
    static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

/// The newest EU week of all EU tabs (by `computed_at`): each EU chat page sends the week after its replies, and the title
/// bar of every window shows the newest. The app keeps it only while it runs.
final class EUWeekStore {
    static let shared = EUWeekStore()
    static let changed = Notification.Name("ZeusEUWeekChanged")

    private(set) var week: EUWeek?

    /// Keeps the week when it is newer than the one that the app has.
    func offer(_ week: EUWeek) {
        if let current = self.week, current.computedAt >= week.computedAt { return }
        self.week = week
        Trace.log("eu week: \(week.starts) usd=\(String(format: "%.4f", week.usdTotal)) limit=\(week.limitEUR) days=\(week.days.count) computed=\(ISO8601DateFormatter().string(from: week.computedAt))")
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    #if DEBUG
    /// Test action: forget the week, as after an app start.
    func reset() {
        week = nil
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
    #endif
}

/// What the title bar and its pop-up show for an EU week: the week in euros at one rate, at one time.
struct EUWeekReport {
    enum Level: String { case normal, warning, over }

    let week: EUWeek
    let rate: EuroRate.Rate
    let now: Date
    /// The cost of the selected tab, for its session and chat amounts.
    let cost: EUCost?

    /// The bar turns amber from this part of the limit.
    static let warningFrom = 0.8

    /// The week of the data ended: a new week started, and no EU reply since has sent its total.
    var ended: Bool { now >= week.resetsAt }

    /// The week total in euro cents, rounded as it shows, so the bar and the text agree.
    var cents: Int { ended ? 0 : Int((week.usdTotal / rate.usdPerEUR * 100).rounded()) }
    var limitCents: Int { Int((week.limitEUR * 100).rounded()) }
    var fraction: Double { limitCents > 0 ? Double(cents) / Double(limitCents) : 0 }
    var fill: Double { min(max(fraction, 0), 1) }
    var percent: Int { Int((fraction * 100).rounded(.down)) }

    var level: Level {
        if cents >= limitCents { return .over }
        return fraction >= Self.warningFrom ? .warning : .normal
    }

    static func euros(cents: Int) -> String { String(format: "%d.%02d EUR", cents / 100, cents % 100) }
    static func euros(_ usd: Double, rate: EuroRate.Rate) -> String { EUCost.amount(usd / rate.usdPerEUR, "EUR") }

    var total: String { Self.euros(cents: cents) }
    var limit: String {
        limitCents % 100 == 0 ? "\(limitCents / 100) EUR" : Self.euros(cents: limitCents)
    }

    /// The end of the week that runs now: the end of the data's week, or a later Sunday 24:00 after it ended.
    var resetsAt: Date {
        var end = week.resetsAt
        let calendar = Calendar.current
        while end <= now, let next = calendar.date(byAdding: .day, value: 7, to: end) { end = next }
        return end
    }

    /// The session amount of the selected tab next to the bar.
    var session: String? { cost.map { EUCost.shown($0.sessionTotal, rate: rate) } }

    var accessibility: String {
        "EU this week: \(total) of \(limit)." + (level == .over ? " Over the weekly limit." : "")
            + (session.map { " This session: \($0)." } ?? "")
    }

    var tooltip: String { "This week \(total) of \(limit). Resets Sunday at 24:00. Click for details." }

    // MARK: The pop-up

    var title: String { "This week: \(total) of \(limit)" }

    var overLine: String? {
        guard level == .over else { return nil }
        return "Over the weekly limit by \(Self.euros(cents: cents - limitCents)). The limit is not enforced yet."
    }

    var endedLine: String? {
        ended ? "A new week started. The total updates at the next EU reply." : nil
    }

    /// "Resets Sunday at 24:00 (3 days left, today included)."
    var resetLine: String {
        let calendar = Calendar.current
        let lastDay = calendar.startOfDay(for: resetsAt.addingTimeInterval(-1))
        let days = (calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: lastDay).day ?? 0) + 1
        if days <= 1 { return "Resets tonight at 24:00 (the last day of this week)." }
        return "Resets Sunday at 24:00 (\(days) days left, today included)."
    }

    struct DayLine: Equatable {
        let label: String
        let amount: String
        let chats: String
    }

    /// The days with EU use, oldest first. A day without use does not show.
    var dayLines: [DayLine] {
        guard !ended else { return [] }
        let parser = EUWeek.dayFormatter
        let printer = DateFormatter()
        printer.locale = Locale(identifier: "en_GB")
        printer.timeZone = .current
        printer.dateFormat = "EEE d MMM"
        let today = EUWeek.dayFormatter.string(from: now)
        return week.days.filter { $0.usd > 0 || $0.calls > 0 }.sorted { $0.day < $1.day }.map { day in
            let label = parser.date(from: day.day).map(printer.string(from:)) ?? day.day
            return DayLine(label: label + (day.day == today ? " (today)" : ""), amount: Self.euros(day.usd, rate: rate),
                           chats: "\(day.chats) chat\(day.chats == 1 ? "" : "s")")
        }
    }

    var sessionLine: String? {
        guard let cost else { return nil }
        return "This session: \(EUCost.shown(cost.sessionTotal, rate: rate)). This chat: \(EUCost.shown(cost.chatTotal, rate: rate))."
    }

    struct AmountLine: Equatable {
        let label: String
        let amount: String
    }

    /// The three chats of the week that cost most: their project, not their text.
    var topChats: [AmountLine] {
        guard !ended else { return [] }
        return week.topChats.filter { $0.usd > 0 }.sorted { $0.usd > $1.usd }.prefix(3).map {
            AmountLine(label: $0.project ?? "No project", amount: Self.euros($0.usd, rate: rate))
        }
    }

    /// The spend per model, with its part of the week: the model is the main lever on the cost.
    var models: [AmountLine] {
        guard !ended else { return [] }
        let used = week.models.filter { $0.usd > 0 }.sorted { $0.usd > $1.usd }
        let sum = used.reduce(0) { $0 + $1.usd }
        return used.map { model in
            AmountLine(label: model.label, amount: Self.euros(model.usd, rate: rate) + " (\(Int((model.usd / sum * 100).rounded())) %)")
        }
    }

    var footer: String {
        var text = "Estimate"
        if let prices = cost?.pricesAsOf, !prices.isEmpty { text += " from Vertex EU prices of \(prices)" }
        text += " and the ECB rate of \(rate.date) (" + String(format: "1 EUR = %.4f USD", rate.usdPerEUR) + ")."
        if rate.loadedOn != EuroRate.today(now) { text += " The rate of today could not be loaded, so the app uses the last one." }
        text += " EU use on this Mac only."
        let unpriced = ended ? 0 : week.unpricedCalls
        if unpriced > 0 { text += " \(unpriced) model call\(unpriced == 1 ? " is" : "s are") not priced and not in the total." }
        return text
    }

    /// The pop-up as text, one part per line, for the trace of the app tests.
    var lines: [String] {
        var lines = [title]
        lines += [overLine, endedLine].compactMap { $0 }
        lines.append(resetLine)
        lines += dayLines.map { "\($0.label) \($0.amount) \($0.chats)" }
        if let sessionLine { lines.append(sessionLine) }
        lines += topChats.map { "Chat \($0.label) \($0.amount)" }
        lines += models.map { "Model \($0.label) \($0.amount)" }
        lines.append(footer)
        return lines
    }
}

/// The daily euro reference rate of the European Central Bank (USD per EUR), for the EU cost. The app loads it for EU
/// tabs only, once a day, and keeps the last good rate in `~/Library/Application Support/Zeus/euro-rate.json` (no user
/// data). Without a rate of today the cost uses the last good rate with its date (`latest`); without any rate, it shows
/// USD with a note.
final class EuroRate {
    struct Rate: Codable, Equatable {
        let usdPerEUR: Double
        /// The ECB date of the rate.
        let date: String
        /// The local day on which the app loaded it.
        let loadedOn: String
    }

    static let shared = EuroRate()
    static let changed = Notification.Name("ZeusEuroRateChanged")
    private static let address = "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml"
    /// A failed load is tried again after this time, at the next cost.
    private static let retryAfter: TimeInterval = 10 * 60

    private var rate: Rate?
    private var loading = false
    private var failedAt: Date?

    private var file: String { Paths.appSupport + "/euro-rate.json" }

    static func today(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// The rate of today, or nil.
    var current: Rate? {
        if let rate, rate.loadedOn == Self.today() { return rate }
        if let data = FileManager.default.contents(atPath: file), let saved = try? JSONDecoder().decode(Rate.self, from: data),
           saved.loadedOn == Self.today(), Self.plausible(saved.usdPerEUR) {
            rate = saved
            return saved
        }
        return nil
    }

    /// The rate of today, else the last good rate that the app loaded on an earlier day, or nil when it never loaded one.
    var latest: Rate? {
        if let today = current { return today }
        if let rate { return rate }
        if let data = FileManager.default.contents(atPath: file), let saved = try? JSONDecoder().decode(Rate.self, from: data),
           Self.plausible(saved.usdPerEUR) {
            rate = saved
            return saved
        }
        return nil
    }

    /// Loads the rate of today when the app has none (main queue). EU tabs only: the caller is an EU cost.
    func load() {
        guard current == nil, !loading else { return }
        if let failedAt, Date().timeIntervalSince(failedAt) < Self.retryAfter { return }
        var address = Self.address
        if let override = DebugEnvironment.value("ZEUS_APP_EURO_RATE_URL"), !override.isEmpty { address = override }
        guard let url = URL(string: address) else { return }
        loading = true
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Zeus app", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            let ok = (response as? HTTPURLResponse).map { (200 ..< 300).contains($0.statusCode) } ?? (url.isFileURL && data != nil)
            let parsed = ok ? data.flatMap { Self.parse(String(decoding: $0, as: UTF8.self)) } : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                guard let parsed else {
                    self.failedAt = Date()
                    Trace.log("euro rate: not loaded")
                    NotificationCenter.default.post(name: Self.changed, object: nil)
                    return
                }
                let rate = Rate(usdPerEUR: parsed.usdPerEUR, date: parsed.date, loadedOn: Self.today())
                self.rate = rate
                self.failedAt = nil
                if let data = try? JSONEncoder().encode(rate) { try? data.write(to: URL(fileURLWithPath: self.file), options: .atomic) }
                Trace.log("euro rate: \(rate.usdPerEUR) of \(rate.date)")
                NotificationCenter.default.post(name: Self.changed, object: nil)
            }
        }.resume()
    }

    /// The USD rate and the date of the ECB daily file (`<Cube time='…'>` and `<Cube currency='USD' rate='…'/>`).
    static func parse(_ xml: String) -> (usdPerEUR: Double, date: String)? {
        guard let rateMatch = xml.range(of: #"currency=['"]USD['"]\s+rate=['"]([0-9]+\.[0-9]+)['"]"#, options: .regularExpression),
              let dateMatch = xml.range(of: #"time=['"]([0-9]{4}-[0-9]{2}-[0-9]{2})['"]"#, options: .regularExpression)
        else { return nil }
        let rateText = String(xml[rateMatch]).components(separatedBy: CharacterSet(charactersIn: "'\"")).dropLast().last ?? ""
        let dateText = String(xml[dateMatch]).components(separatedBy: CharacterSet(charactersIn: "'\"")).dropLast().last ?? ""
        guard let value = Double(rateText), plausible(value), dateText.count == 10 else { return nil }
        return (value, dateText)
    }

    /// A USD rate that can be true: no file of another kind or a broken number changes the cost by a large factor.
    static func plausible(_ value: Double) -> Bool { value.isFinite && value > 0.5 && value < 2.5 }

    #if DEBUG
    /// Test action: forget the rate, so that the next cost loads it again.
    func reset() {
        rate = nil
        failedAt = nil
        try? FileManager.default.removeItem(atPath: file)
    }
    #endif
}
