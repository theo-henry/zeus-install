import Foundation

// Unit test of the EU cost and the EU week (app/Sources/Zeus/EUCost.swift): the cost message with and without its week,
// the bar levels, the pop-up lines, the week end, and the last good euro rate. run.sh sets TZ=Europe/Amsterdam.

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)\(detail().isEmpty ? "" : ": \(detail())")")
    if !ok { failures += 1 }
}

func date(_ text: String) -> Date { EUWeek.date(text)! }

let rate = EuroRate.Rate(usdPerEUR: 1.085, date: "2026-11-27", loadedOn: "2026-11-27")
let friday = date("2026-11-27T12:00:00+01:00")

/// A cost message of the editor, as JSON text. `week` nil leaves the week out (a Zeus Editor without the ledger).
func message(session: Double = 1.345, chat: Double = 0.9765, week: [String: Any]? = nil) -> String {
    var object: [String: Any] = ["mode": "eu", "currency": "USD", "session_total": session, "chat_total": chat, "calls": 12,
                                 "unpriced_calls": 0, "prices_as_of": "2026-11-16"]
    if let week { object["week"] = week }
    return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

func weekObject(usd: Double, starts: String = "2026-11-23", resets: String = "2026-11-30T00:00:00+01:00",
                computed: String = "2026-11-27T10:02:00Z", unpriced: Int = 0, days: [[String: Any]]? = nil) -> [String: Any] {
    ["starts": starts, "resets_at": resets, "limit_eur": 50, "usd_total": usd, "calls": 812, "unpriced_calls": unpriced,
     "days": days ?? [["day": "2026-11-24", "usd": 3.1, "calls": 120, "chats": 2],
                      ["day": "2026-11-25", "usd": 0, "calls": 0, "chats": 0],
                      ["day": "2026-11-23", "usd": 1.085, "calls": 40, "chats": 1]],
     "top_chats": [["session_id": "a", "project": "acme-o2c", "usd": 7.4, "last_at": "2026-11-26T10:00:00Z"],
                   ["session_id": "b", "project": NSNull(), "usd": 2.17],
                   ["session_id": "c", "project": "beta", "usd": 9.0],
                   ["session_id": "d", "project": "gamma", "usd": 1.0]],
     "models": [["model": "claude-opus-5-5", "label": "Opus 5.5", "usd": 15.19], ["model": "claude-sonnet-5-5", "usd": 7.91]],
     "computed_at": computed]
}

func report(usd: Double, now: Date = friday, rate: EuroRate.Rate = rate, week: [String: Any]? = nil) -> EUWeekReport {
    let cost = EUCost(json: message(week: week ?? weekObject(usd: usd)))!
    return EUWeekReport(week: cost.week!, rate: rate, now: now, cost: cost)
}

print("The cost message")
let old = EUCost(json: message())
check("a message without week parses, with no week", old != nil && old?.week == nil)
let full = EUCost(json: message(week: weekObject(usd: 23.1)))
check("a message with week parses it", full?.week?.usdTotal == 23.1 && full?.week?.limitEUR == 50 && full?.week?.days.count == 3
      && full?.week?.topChats.count == 4 && full?.week?.models.count == 2)
check("a model without label shows its id", full?.week?.models.last?.label == "claude-sonnet-5-5")
check("resets_at with an offset is read", full?.week?.resetsAt == date("2026-11-29T23:00:00Z"))
var broken = weekObject(usd: 1)
broken["limit_eur"] = 0
check("a week with no valid limit is left out, and the cost stays", EUCost(json: message(week: broken))?.week == nil
      && EUCost(json: message(week: broken))?.sessionTotal == 1.345)
broken = weekObject(usd: 1)
broken["resets_at"] = "Sunday"
check("a week with no valid end is left out", EUCost(json: message(week: broken))?.week == nil)
check("a negative session cost is refused", EUCost(json: message(session: -1)) == nil)

print("The bar")
// 1 EUR = 1.085 USD: 27.125 USD is 25.00 EUR, 50 % of 50 EUR.
let levels: [(usd: Double, percent: Int, fill: Double, level: EUWeekReport.Level, total: String)] = [
    (0, 0, 0, .normal, "0.00 EUR"),
    (27.125, 50, 0.5, .normal, "25.00 EUR"),
    (43.3892, 79, 0.7998, .normal, "39.99 EUR"),
    (43.4, 80, 0.8, .warning, "40.00 EUR"),
    (54.2392, 99, 0.9998, .warning, "49.99 EUR"),
    (54.25, 100, 1, .over, "50.00 EUR"),
    (70.525, 130, 1, .over, "65.00 EUR"),
]
for item in levels {
    let r = report(usd: item.usd)
    check("\(item.total): \(item.percent) %, \(item.level)", r.percent == item.percent && abs(r.fill - item.fill) < 0.0001
          && r.level == item.level && r.total == item.total, "\(r.percent) \(r.fill) \(r.level) \(r.total)")
}
let over = report(usd: 70.525)
check("over the limit: the over line", over.overLine == "Over the weekly limit by 15.00 EUR. The limit is not enforced yet.")
check("under the limit: no over line", report(usd: 27.125).overLine == nil)
check("the session amount next to the bar", over.session == "1.24 EUR")
check("the limit shows without cents", over.limit == "50 EUR")
check("the accessibility label", over.accessibility == "EU this week: 65.00 EUR of 50 EUR. Over the weekly limit. This session: 1.24 EUR.")

print("The pop-up")
let r = report(usd: 23.1)
check("the title", r.title == "This week: 21.29 EUR of 50 EUR", r.title)
check("only the used days show, oldest first", r.dayLines.map(\.label) == ["Mon 23 Nov", "Tue 24 Nov"], "\(r.dayLines)")
check("a day line has its amount and chats", r.dayLines.last == .init(label: "Tue 24 Nov", amount: "2.86 EUR", chats: "2 chats")
      && r.dayLines.first?.chats == "1 chat", "\(r.dayLines)")
check("today is marked", report(usd: 1, now: date("2026-11-24T09:00:00+01:00")).dayLines.last?.label == "Tue 24 Nov (today)")
check("on Friday: three days left", r.resetLine == "Resets Sunday at 24:00 (3 days left, today included).", r.resetLine)
check("on Sunday: tonight", report(usd: 1, now: date("2026-11-29T23:30:00+01:00")).resetLine
      == "Resets tonight at 24:00 (the last day of this week).")
check("on Monday: seven days left", report(usd: 1, now: date("2026-11-23T00:00:00+01:00")).resetLine
      == "Resets Sunday at 24:00 (7 days left, today included).")
// The summer time ends on Sunday 2026-10-25: the week has 7 local days and 169 hours.
let dst = report(usd: 1, now: date("2026-10-19T08:00:00+02:00"),
                 week: weekObject(usd: 1, starts: "2026-10-19", resets: "2026-10-26T00:00:00+01:00", days: []))
check("a week with a time change: seven days left on Monday", dst.resetLine == "Resets Sunday at 24:00 (7 days left, today included).", dst.resetLine)
check("this session and this chat", r.sessionLine == "This session: 1.24 EUR. This chat: 0.90 EUR.", r.sessionLine ?? "-")
check("the top three chats, most first, with No project", r.topChats.map(\.label) == ["beta", "acme-o2c", "No project"]
      && r.topChats.first?.amount == "8.29 EUR", "\(r.topChats)")
check("the model split with parts", r.models == [.init(label: "Opus 5.5", amount: "14.00 EUR (66 %)"),
                                                .init(label: "claude-sonnet-5-5", amount: "7.29 EUR (34 %)")], "\(r.models)")
check("the footer", r.footer == "Estimate from Vertex EU prices of 2026-11-16 and the ECB rate of 2026-11-27 (1 EUR = 1.0850 USD). EU use on this Mac only.", r.footer)
let stale = report(usd: 23.1, rate: .init(usdPerEUR: 1.085, date: "2026-11-20", loadedOn: "2026-11-21"),
                   week: weekObject(usd: 23.1, unpriced: 2))
check("the footer says when the rate is not of today, and the calls not priced",
      stale.footer.contains("The rate of today could not be loaded, so the app uses the last one.")
      && stale.footer.hasSuffix("2 model calls are not priced and not in the total."), stale.footer)
check("the lines for the trace", r.lines.count == 1 + 1 + 2 + 1 + 3 + 2 + 1 && r.lines.first == r.title, "\(r.lines)")

print("The end of the week")
let ended = report(usd: 70.525, now: date("2026-11-30T08:00:00+01:00"))
check("after Sunday 24:00 the old week counts as zero", ended.ended && ended.cents == 0 && ended.level == .normal && ended.fill == 0)
check("the pop-up says that a new week started, with no days", ended.endedLine != nil && ended.dayLines.isEmpty
      && ended.topChats.isEmpty && ended.models.isEmpty)
check("the next end is the Sunday after", ended.resetsAt == date("2026-12-06T23:00:00Z")
      && ended.resetLine == "Resets Sunday at 24:00 (7 days left, today included).", ended.resetLine)

print("The newest week of all tabs")
let store = EUWeekStore()
store.offer(EUWeek(object: weekObject(usd: 2, computed: "2026-11-27T10:00:00Z"))!)
store.offer(EUWeek(object: weekObject(usd: 1, computed: "2026-11-27T09:00:00.500Z"))!)
check("an older week does not replace a newer one", store.week?.usdTotal == 2)
store.offer(EUWeek(object: weekObject(usd: 3, computed: "2026-11-27T10:00:01.250Z"))!)
check("a newer week replaces it", store.week?.usdTotal == 3)

print("The euro rate")
let file = Paths.appSupport + "/euro-rate.json"
try? FileManager.default.removeItem(atPath: file)
check("no rate ever: none", EuroRate().latest == nil && EuroRate().current == nil)
let yesterday = EuroRate.today(Date().addingTimeInterval(-86400))
try! JSONEncoder().encode(EuroRate.Rate(usdPerEUR: 1.09, date: "2026-11-26", loadedOn: yesterday)).write(to: URL(fileURLWithPath: file))
let euro = EuroRate()
check("a rate of an earlier day is not the rate of today", euro.current == nil)
check("it is the last good rate, with its date", euro.latest?.usdPerEUR == 1.09 && euro.latest?.date == "2026-11-26")
try! JSONEncoder().encode(EuroRate.Rate(usdPerEUR: 99, date: "2026-11-26", loadedOn: yesterday)).write(to: URL(fileURLWithPath: file))
check("a rate that cannot be true is not used", EuroRate().latest == nil)

print(failures == 0 ? "All EU week checks passed." : "\(failures) EU week checks failed.")
exit(failures == 0 ? 0 : 1)
