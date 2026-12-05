import Foundation

// Unit test of the update checks while the app runs (app/Sources/Zeus/UpdateCheck.swift) and of the update log
// (UpdateLog in app/Sources/Zeus/Trace.swift).

// The parts of Environment.swift that Trace.swift uses: no trace file, and a log folder of this test.
enum DebugEnvironment { static func value(_ name: String) -> String? { nil } }
enum Paths { static let logDir = NSTemporaryDirectory() + "zeus-update-check-\(getpid())/unused" }

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)")
    if !ok { failures += 1 }
}

let start = Date(timeIntervalSince1970: 1_800_000_000)
func later(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

print("Results of a check")
check("a newer release is available", UpdateCheckOutcome.from(newest: Version("1.2.0"), installed: Version("1.1.0")!) == .available(latest: "1.2.0"))
check("the same release is current", UpdateCheckOutcome.from(newest: Version("1.1.0"), installed: Version("1.1.0")!) == .current(latest: "1.1.0"))
check("an older release is current", UpdateCheckOutcome.from(newest: Version("1.0.9"), installed: Version("1.1.0")!) == .current(latest: "1.0.9"))
check("no release is a failure", UpdateCheckOutcome.from(newest: nil, installed: Version("1.1.0")!) == .failed(.noRelease))
check("versions compare by number (1.10.0 > 1.9.0)", Version("1.10.0")! > Version("1.9.0")!)
check("a development version is not a version", Version("0.0.0-dev") == nil)

print("Why gh gave no release list")
check("the time limit: GitHub did not answer", UpdateCheckFailure.of(status: -2, errors: "") == .timedOut)
check("HTTP 404 (a private repo without access): no access", UpdateCheckFailure.of(status: 1, errors: "gh: Not Found (HTTP 404)") == .noAccess)
check("HTTP 401: no access", UpdateCheckFailure.of(status: 1, errors: "HTTP 401: Bad credentials") == .noAccess)
check("no gh login: no access", UpdateCheckFailure.of(status: 4, errors: "To get started with GitHub CLI, please run:  gh auth login") == .noAccess)
check("offline: GitHub did not answer", UpdateCheckFailure.of(status: 1, errors: "error connecting to api.github.com") == .unreachable)
check("no access says it in words", UpdateCheckFailure.noAccess.words == "no access to the Zeus releases")
check("a time out says that GitHub did not answer", UpdateCheckFailure.timedOut.words == "GitHub did not answer")
check("offline says that GitHub did not answer", UpdateCheckFailure.unreachable.words == "GitHub did not answer")

print("The record")
let current = UpdateCheckRecord.after(nil, outcome: .current(latest: "1.1.0"), now: start)
check("an answer keeps its time and the newest release", current.result == "current" && current.latest == "1.1.0" && current.answeredAt == start)
check("an answer that is up to date offers nothing", current.offer(installed: "1.1.0") == nil)
check("it says up to date after an answer", current.summary(installed: "1.1.0", now: later(30)) == "Last checked: just now, result: up to date")
let available = UpdateCheckRecord.after(current, outcome: .available(latest: "1.2.0"), now: later(3600))
check("a newer release is on offer", available.offer(installed: "1.1.0") == "1.2.0")
check("it says which release is available",
      available.summary(installed: "1.1.0", now: later(3 * 3600 + 120)) == "Last checked: 2 h ago, result: Zeus 1.2.0 is available")
let failedAfterOffer = UpdateCheckRecord.after(available, outcome: .failed(.timedOut), now: later(7200))
check("a failed check keeps the offer", failedAfterOffer.offer(installed: "1.1.0") == "1.2.0")
check("a failed check keeps the time of the last answer", failedAfterOffer.answeredAt == later(3600) && failedAfterOffer.checkedAt == later(7200))
check("a failed check says why, not the offer and not up to date",
      failedAfterOffer.summary(installed: "1.1.0", now: later(7300)) == "Last checked: 1 min ago, result: GitHub did not answer")
let failedAfterCurrent = UpdateCheckRecord.after(current, outcome: .failed(.noAccess), now: later(600))
check("a failed check after an up to date answer never says up to date",
      !failedAfterCurrent.summary(installed: "1.1.0", now: later(700)).contains("up to date") &&
      failedAfterCurrent.summary(installed: "1.1.0", now: later(700)).hasSuffix("result: no access to the Zeus releases"))
let neverAnswered = UpdateCheckRecord.after(nil, outcome: .failed(.unreachable), now: start)
check("a copy that never got an answer never says up to date and offers nothing",
      !neverAnswered.summary(installed: "1.1.0", now: later(10)).contains("up to date") && neverAnswered.offer(installed: "1.1.0") == nil &&
      neverAnswered.answeredAt == nil)
check("after the update, the new version offers nothing", available.offer(installed: "1.2.0") == nil)
check("a development build offers nothing", available.offer(installed: "0.0.0-dev") == nil)
check("the time words", UpdateCheckRecord.ago(start, now: later(59)) == "just now" && UpdateCheckRecord.ago(start, now: later(300)) == "5 min ago"
      && UpdateCheckRecord.ago(start, now: later(3 * 3600)) == "3 h ago" && UpdateCheckRecord.ago(start, now: later(3 * 86400)) == "3 days ago"
      && UpdateCheckRecord.ago(later(600), now: start) == "just now")

let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("zeus-update-check-\(getpid())")
defer { try? FileManager.default.removeItem(at: folder) }
let file = folder.appendingPathComponent("Zeus/update-check.json")
do {
    try failedAfterOffer.write(to: file)
    check("the record reads back from its file", UpdateCheckRecord.read(from: file) == failedAfterOffer)
} catch {
    check("the record is written (\(error))", false)
}
try? Data("{not json".utf8).write(to: file)
check("a damaged file is no record", UpdateCheckRecord.read(from: file) == nil)
let info = failedAfterOffer.pageInfo(installed: "1.1.0", now: later(7300))
check("the page gets the time, the result, the newest release, and the words",
      info["result"] as? String == "timed-out" && info["latest"] as? String == "1.2.0" && (info["at"] as? String)?.hasPrefix("20") == true
      && info["text"] as? String == "Last checked: 1 min ago, result: GitHub did not answer")

print("When a background check is due")
check("without a record, a check is due", UpdateSchedule.isDue(nil, reason: .tick, now: start))
check("after an answer, no check for 4 hours", !UpdateSchedule.isDue(current, reason: .tick, now: later(4 * 3600 - 1)))
check("4 hours after an answer, a check is due", UpdateSchedule.isDue(current, reason: .tick, now: later(4 * 3600)))
check("a wake soon after an answer does not ask GitHub", !UpdateSchedule.isDue(current, reason: .wake, now: later(600)))
check("a wake after days off asks GitHub (the Mac was off: the clock counts, not a timer)",
      UpdateSchedule.isDue(current, reason: .wake, now: later(3 * 86400)))
check("a failed check is tried again after 30 min", !UpdateSchedule.isDue(failedAfterCurrent, reason: .tick, now: later(600 + 29 * 60))
      && UpdateSchedule.isDue(failedAfterCurrent, reason: .tick, now: later(600 + 30 * 60)))
check("a copy that never got an answer checks again 30 min after a failure", !UpdateSchedule.isDue(neverAnswered, reason: .tick, now: later(10 * 60))
      && UpdateSchedule.isDue(neverAnswered, reason: .tick, now: later(30 * 60)))
let failedAfterOldAnswer = UpdateCheckRecord.after(current, outcome: .failed(.unreachable), now: later(5 * 3600))
check("a failed check after an answer older than 4 hours waits 30 min",
      !UpdateSchedule.isDue(failedAfterOldAnswer, reason: .tick, now: later(5 * 3600 + 10 * 60))
      && !UpdateSchedule.isDue(failedAfterOldAnswer, reason: .wake, now: later(5 * 3600 + 10 * 60))
      && UpdateSchedule.isDue(failedAfterOldAnswer, reason: .tick, now: later(5 * 3600 + 30 * 60)))
check("the check after a launch without an answer always runs", UpdateSchedule.isDue(current, reason: .afterLaunch, now: later(1)))
check("a clock that went back makes a check due", UpdateSchedule.isDue(current, reason: .tick, now: later(-60)))

print("The update log")
check("update lines go to the log", UpdateLog.isUpdateLine("update: current=1.0.0 newest=1.1.0") && UpdateLog.isUpdateLine("app update: check")
      && UpdateLog.isUpdateLine("update window: checking") && UpdateLog.isUpdateLine("update check: tick result=current latest=1.0.0 offer=-")
      && UpdateLog.isUpdateLine("update button: pop-up Zeus 1.1.0 is available"))
check("other lines do not", !UpdateLog.isUpdateLine("state: running") && !UpdateLog.isUpdateLine("test action: quit")
      && !UpdateLog.isUpdateLine("updates: x") && !UpdateLog.isUpdateLine("tab name: update: x"))
let logURL = folder.appendingPathComponent("Logs/zeus-install/zeus-app.log")
let log = UpdateLog(url: logURL, limit: 1000)
let line = String(repeating: "x", count: 99) + "\n"
for _ in 0..<25 { log.append(line) }
log.flush()
let size = { (url: URL) -> Int in ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int) ?? -1 }
check("the log makes its folder and stays under its limit", size(logURL) > 0 && size(logURL) <= 1000)
check("a full log becomes zeus-app.log.1, also under the limit",
      size(logURL.appendingPathExtension("1")) > 0 && size(logURL.appendingPathExtension("1")) <= 1000)
check("no third file", !FileManager.default.fileExists(atPath: logURL.path + ".2") && !FileManager.default.fileExists(atPath: logURL.path + ".1.1"))
// 10 lines fill 1000 bytes: line 11 and line 21 start a new log, so the log has the last 5 lines and the old log 10.
check("the newest 15 lines are kept in order", size(logURL) == 500 && size(logURL.appendingPathExtension("1")) == 1000)

print(failures == 0 ? "All checks passed." : "\(failures) checks failed.")
exit(failures == 0 ? 0 : 1)
