import Foundation

// Unit test of the automation rules and their plan (app/Sources/Zeus/AutomationSchedule.swift): the rules file, the
// planned times with time zones and summer time, the catch-up of times missed while the Mac was off, edits, pauses,
// intervals, and the run IDs. run.sh compiles it with that file alone.

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)\(detail().isEmpty ? "" : ": \(detail())")")
    if !ok { failures += 1 }
}

func date(_ text: String) -> Date { AutomationTime.parse(text)! }

func ruleObject(id: String = "a-0123abcd", enabled: Bool = true, revision: Int = 1, created: String = "2026-12-01T09:00:00+01:00",
                schedule: [String: Any] = ["kind": "daily", "times": ["07:30"], "weekdays": [1, 2, 3, 4, 5], "timeZone": "Europe/Madrid"],
                type: String = "job-health", mode: String = "standard") -> [String: Any] {
    ["id": id, "name": "Morning job health", "type": type, "project": "demo-o2c", "mode": mode, "enabled": enabled,
     "revision": revision, "createdAt": created, "schedule": schedule, "notify": "problems", "settings": [String: Any]()]
}

func rules(_ objects: [[String: Any]]) -> AutomationRules {
    AutomationRules.parse(try! JSONSerialization.data(withJSONObject: ["version": 1, "automations": objects]))
}

func rule(_ object: [String: Any]) -> AutomationRule { rules([object]).rules[0] }

print("rules file")
do {
    let parsed = rules([ruleObject(), ruleObject(id: "bad"), ruleObject(id: "a-0123abce", type: "nope"),
                        ruleObject(id: "a-0123abcd")])
    check("a valid rule is read", parsed.rules.count == 1 && parsed.rules[0].kind == .jobHealth && parsed.rules[0].notify == .problems)
    check("rules that are not valid are left out with a reason", parsed.errors.count == 3, "\(parsed.errors)")
    check("a file that is not JSON gives no rules", AutomationRules.parse(Data("{".utf8)).rules.isEmpty && !AutomationRules.parse(Data("{".utf8)).errors.isEmpty)
    check("another version gives no rules", AutomationRules.parse(Data(#"{"version":2,"automations":[]}"#.utf8)).errors.count == 1)
    check("no file gives no rules and no error", AutomationRules.parse(nil) == AutomationRules())
    let close = rules([ruleObject(schedule: ["kind": "daily", "times": ["07:30", "08:00"], "timeZone": "Europe/Madrid"])])
    check("times less than 60 minutes apart are refused", close.rules.isEmpty)
    let midnight = rules([ruleObject(schedule: ["kind": "daily", "times": ["23:30", "00:10"], "timeZone": "Europe/Madrid"])])
    check("times less than 60 minutes apart over midnight are refused", midnight.rules.isEmpty)
    check("a bad time zone is refused", rules([ruleObject(schedule: ["kind": "daily", "times": ["07:30"], "timeZone": "Mars/Base"])]).rules.isEmpty)
    check("an interval under 1 hour is refused", rules([ruleObject(schedule: ["kind": "interval", "hours": 0])]).rules.isEmpty)
    check("an interval over a week is refused", rules([ruleObject(schedule: ["kind": "interval", "hours": 169])]).rules.isEmpty)
    check("a project with a slash is refused", rules([ruleObject().merging(["project": "../x"]) { $1 }]).rules.isEmpty)
    check("a boolean revision is refused", rules([ruleObject().merging(["revision": true]) { $1 }]).rules.isEmpty)
}

print("planned times")
do {
    let weekdays = rule(ruleObject()).schedule
    // 2026-12-04 is a Friday.
    check("weekday rule: Friday 07:00 -> Friday 07:30", weekdays.next(after: date("2026-12-04T07:00:00+01:00"), anchor: .distantPast) == date("2026-12-04T07:30:00+01:00"))
    check("weekday rule: Friday 08:00 -> Monday 07:30", weekdays.next(after: date("2026-12-04T08:00:00+01:00"), anchor: .distantPast) == date("2026-12-07T07:30:00+01:00"))
    check("at the planned time exactly -> the next one", weekdays.next(after: date("2026-12-07T07:30:00+01:00"), anchor: .distantPast) == date("2026-12-08T07:30:00+01:00"))
    let twice = rule(ruleObject(schedule: ["kind": "daily", "times": ["18:00", "07:30"], "timeZone": "America/New_York"])).schedule
    check("two times, another zone", twice.next(after: date("2026-12-04T13:00:00Z"), anchor: .distantPast) == date("2026-12-04T18:00:00-05:00"))
    // Europe/Madrid: 2026-03-29 02:00 -> 03:00 (no 02:30), 2026-10-25 03:00 -> 02:00 (02:30 twice).
    let night = rule(ruleObject(schedule: ["kind": "daily", "times": ["02:30"], "timeZone": "Europe/Madrid"])).schedule
    check("a time that does not exist runs at the first valid minute after it",
          night.next(after: date("2026-03-28T12:00:00+01:00"), anchor: .distantPast) == date("2026-03-29T03:00:00+02:00"),
          "\(night.next(after: date("2026-03-28T12:00:00+01:00"), anchor: .distantPast))")
    let first = night.next(after: date("2026-10-24T12:00:00+02:00"), anchor: .distantPast)
    check("a time that happens twice runs at the earlier one", first == date("2026-10-25T02:30:00+02:00"), "\(first)")
    check("and only once", night.next(after: first, anchor: .distantPast) == date("2026-10-26T02:30:00+01:00"))
    let hourly = AutomationScheduleSpec.interval(hours: 3)
    let anchor = date("2026-12-04T09:00:00Z")
    check("interval counts from its anchor", hourly.next(after: date("2026-12-04T13:00:00Z"), anchor: anchor) == date("2026-12-04T15:00:00Z"))
    check("interval before its anchor -> the anchor", hourly.next(after: date("2026-12-04T08:00:00Z"), anchor: anchor) == anchor)
}

print("plan")
do {
    let r = rule(ruleObject())
    let friday = date("2026-12-04T07:00:00+01:00")
    var (due, state) = AutomationPlanner.plan(rules: [r], state: AutomationState(), now: friday)
    check("a new rule runs at its next planned time, not now", due.isEmpty && state.rules[r.id]?.nextDue == date("2026-12-04T07:30:00+01:00"))
    (due, state) = AutomationPlanner.plan(rules: [r], state: state, now: date("2026-12-04T07:29:00+01:00"))
    check("not due before its time", due.isEmpty)
    (due, state) = AutomationPlanner.plan(rules: [r], state: state, now: date("2026-12-04T07:30:20+01:00"))
    check("due at its time, nothing missed", due.count == 1 && due[0].missed == 0 && due[0].planned == date("2026-12-04T07:30:00+01:00"))
    check("then the next weekday", state.rules[r.id]?.nextDue == date("2026-12-07T07:30:00+01:00"))
    (due, _) = AutomationPlanner.plan(rules: [r], state: state, now: date("2026-12-04T07:31:00+01:00"))
    check("a second tick does not run it again", due.isEmpty)

    // The laptop is off from Friday evening to Wednesday 10:00: Monday, Tuesday and Wednesday 07:30 passed.
    let wednesday = date("2026-12-09T10:00:00+01:00")
    let caught = AutomationPlanner.plan(rules: [r], state: state, now: wednesday)
    check("missed while off: runs once at the next tick", caught.due.count == 1)
    check("with the first missed planned time", caught.due.first?.planned == date("2026-12-07T07:30:00+01:00"))
    check("and the 2 other missed times counted", caught.due.first?.missed == 2, "\(caught.due.first?.missed ?? -1)")
    check("next is Thursday 07:30", caught.state.rules[r.id]?.nextDue == date("2026-12-10T07:30:00+01:00"))
    check("catch-up trigger", AutomationPlanner.trigger(planned: caught.due[0].planned, started: wednesday) == "catch-up")
    check("on-time trigger", AutomationPlanner.trigger(planned: wednesday, started: wednesday.addingTimeInterval(599)) == "schedule")

    // Edit: a new revision plans from now and does not catch up.
    let edited = rule(ruleObject(revision: 2))
    let afterEdit = AutomationPlanner.plan(rules: [edited], state: state, now: wednesday)
    check("an edited rule does not catch up", afterEdit.due.isEmpty && afterEdit.state.rules[r.id]?.nextDue == date("2026-12-10T07:30:00+01:00"))

    // Pause, time passes, resume: the paused time never runs.
    let paused = rule(ruleObject(enabled: false))
    let p1 = AutomationPlanner.plan(rules: [paused], state: state, now: date("2026-12-07T08:00:00+01:00"))
    check("a paused rule does not run", p1.due.isEmpty)
    let p2 = AutomationPlanner.plan(rules: [r], state: p1.state, now: wednesday)
    check("turned on again: no catch-up of the paused time", p2.due.isEmpty && p2.state.rules[r.id]?.nextDue == date("2026-12-10T07:30:00+01:00"))

    let gone = AutomationPlanner.plan(rules: [], state: state, now: wednesday)
    check("a deleted rule leaves the state", gone.state.rules.isEmpty)

    // A run that the app quit during runs again at the next tick.
    var again = caught.state
    AutomationPlanner.again(caught.due[0].planned, rule: r.id, in: &again)
    let rerun = AutomationPlanner.plan(rules: [r], state: again, now: wednesday.addingTimeInterval(300))
    check("an interrupted run runs again", rerun.due.count == 1 && rerun.due[0].planned == caught.due[0].planned)

    // Interval: a year off counts at most missedLimit.
    let interval = rule(ruleObject(id: "a-1111aaaa", schedule: ["kind": "interval", "hours": 1]))
    var s = AutomationPlanner.plan(rules: [interval], state: AutomationState(), now: date("2026-12-01T09:10:00+01:00")).state
    check("interval: first at created + 1 h", s.rules[interval.id]?.nextDue == date("2026-12-01T10:00:00+01:00"))
    let long = AutomationPlanner.plan(rules: [interval], state: s, now: date("2027-12-01T09:00:00+01:00"))
    check("interval: a long gap is counted at most \(AutomationPlanner.missedLimit)", long.due.first?.missed == AutomationPlanner.missedLimit)
    check("interval: next is after now", (long.state.rules[interval.id]?.nextDue ?? .distantPast) > date("2027-12-01T09:00:00+01:00"))
    s = long.state

    // Two rules due: in the order of their planned times.
    let both = AutomationPlanner.plan(rules: [interval, r], state: AutomationState(rules: [
        interval.id: AutomationRuleState(revision: 1, enabled: true, nextDue: date("2026-12-04T08:00:00+01:00"), anchor: interval.createdAt),
        r.id: AutomationRuleState(revision: 1, enabled: true, nextDue: date("2026-12-04T07:30:00+01:00"), anchor: r.createdAt),
    ]), now: date("2026-12-04T09:00:00+01:00"))
    check("due rules run in the order of their planned times", both.due.map(\.rule.id) == [r.id, interval.id])
}

print("run IDs")
do {
    let id = AutomationPlanner.runID(started: date("2026-12-05T06:30:00Z"), random: 0x9a1c)
    check("run ID form", id == "r-20261205T063000Z-9a1c", id)
    check("run ID is valid", AutomationPlanner.validRunID(id))
    check("a path is not a run ID", !AutomationPlanner.validRunID("../../etc/passwd-aaaa"))
}

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
print("all passed")
