import AppKit

// Unit test of the tab notifications (app/Sources/Zeus/TabNotice.swift and TabMarkView.swift): the activity messages,
// the marks and their changes, "Only when I'm not looking" and "Always", the settings, and the layers of the mark.

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)")
    if !ok { failures += 1 }
}

typealias Outcome = TabNotice.Outcome

// MARK: Activity messages

print("activity messages")
check("done", TabActivityEvent(message: ["type": "tab-activity", "kind": "done"]) == .done(background: false))
check("done with a background task",
      TabActivityEvent(message: ["type": "tab-activity", "kind": "done", "background": true]) == .done(background: true))
check("a background flag that is not a boolean is no background task",
      TabActivityEvent(message: ["type": "tab-activity", "kind": "done", "background": 1]) == .done(background: false))
check("question", TabActivityEvent(message: ["type": "tab-activity", "kind": "question"]) == .question)
check("background ended", TabActivityEvent(message: ["type": "tab-activity", "kind": "background-ended"]) == .backgroundEnded)
check("an unknown kind is no event", TabActivityEvent(message: ["type": "tab-activity", "kind": "other"]) == nil)
check("another type is no event", TabActivityEvent(message: ["type": "project", "kind": "done"]) == nil)

// MARK: Marks

print("marks of a tab that does not show")
func receive(_ event: TabActivityEvent, _ mark: TabMark, inFront: Bool = false, when: NotifyWhen = .unseen) -> Outcome {
    TabNotice.receive(event, mark: mark, inFront: inFront, when: when)
}
check("done: the dot pops in, with the done alert",
      receive(.done(background: false), .none) == Outcome(mark: .done, animation: .popIn, alert: .done))
check("question: the pulsing dot pops in, with the question alert",
      receive(.question, .none) == Outcome(mark: .question, animation: .popIn, alert: .question))
check("done with a background task: the ring pops in, with the background alert",
      receive(.done(background: true), .none) == Outcome(mark: .background, animation: .popIn, alert: .background))
check("the background task ends: the ring fills into the dot, without an alert",
      receive(.backgroundEnded, .background) == Outcome(mark: .done, animation: .fill, alert: nil))
check("a later turn without a background task also fills the ring, without an alert",
      receive(.done(background: false), .background) == Outcome(mark: .done, animation: .fill, alert: nil))
check("the background status after the done report turns the dot into the ring, without an alert",
      receive(.done(background: true), .done) == Outcome(mark: .background, animation: nil, alert: nil))
check("a second done reply keeps the dot, without a second alert",
      receive(.done(background: false), .done) == Outcome(mark: .done, animation: nil, alert: nil))
check("a question after a done reply pulses, with the question alert",
      receive(.question, .done) == Outcome(mark: .question, animation: .popIn, alert: .question))
check("a question after a background done reply pulses, with the question alert",
      receive(.question, .background) == Outcome(mark: .question, animation: .popIn, alert: .question))
check("a done reply keeps the question, without an alert",
      receive(.done(background: false), .question) == Outcome(mark: .question, animation: nil, alert: nil))
check("a second question keeps the question, without a second alert",
      receive(.question, .question) == Outcome(mark: .question, animation: nil, alert: nil))
check("the end of a background task without a ring changes nothing",
      receive(.backgroundEnded, .done) == Outcome(mark: .done, animation: nil, alert: nil)
          && receive(.backgroundEnded, .none) == Outcome(mark: .none, animation: nil, alert: nil))
check("\"Always\" marks a tab that does not show in the same way",
      receive(.question, .none, when: .always) == Outcome(mark: .question, animation: .popIn, alert: .question))

print("the tab in front")
check("only when not looking: no mark and no alert",
      receive(.done(background: false), .none, inFront: true) == Outcome(mark: .none, animation: nil, alert: nil)
          && receive(.question, .none, inFront: true) == Outcome(mark: .none, animation: nil, alert: nil))
check("always: no mark, but the alert of each event",
      receive(.done(background: false), .none, inFront: true, when: .always) == Outcome(mark: .none, animation: nil, alert: .done)
          && receive(.done(background: true), .none, inFront: true, when: .always) == Outcome(mark: .none, animation: nil, alert: .background)
          && receive(.question, .none, inFront: true, when: .always) == Outcome(mark: .none, animation: nil, alert: .question))
check("always: the end of a background task has no alert",
      receive(.backgroundEnded, .none, inFront: true, when: .always) == Outcome(mark: .none, animation: nil, alert: nil))

print("banner texts")
check("done", TabAlert.done.body == "Zeus finished")
check("question", TabAlert.question.body == "Zeus has a question")
check("background", TabAlert.background.body == "Zeus finished - a background task is still running")

// MARK: Settings

print("settings")
let sounds = ["zeus-chime", "glass", "tink", "pop", "purr", "ping"]
let suite = "io.github.theo-henry.zeus.tab-notify-test-\(ProcessInfo.processInfo.processIdentifier)"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let fresh = NotifySettings.load(from: defaults, soundIDs: sounds)
check("a new user: on, sound on, the Zeus chime at 50, banners on, only when not looking",
      fresh.enabled && fresh.sound && fresh.soundID == "zeus-chime" && fresh.volume == 50 && fresh.banners && fresh.when == .unseen)
check("the defaults are the defaults of the struct", fresh == NotifySettings())

var changed = NotifySettings()
changed.enabled = false
changed.when = .always
changed.sound = false
changed.soundID = "glass"
changed.volume = 0
changed.banners = false
changed.save(to: defaults)
check("saved settings load again", NotifySettings.load(from: defaults, soundIDs: sounds) == changed)
check("a saved sound that this Mac does not have is the Zeus chime",
      NotifySettings.load(from: defaults, soundIDs: ["zeus-chime"]).soundID == "zeus-chime")

defaults.set("never", forKey: "notifyWhen")
defaults.set(250, forKey: "notifyVolume")
defaults.set("yes", forKey: "notifyEnabled")
let damaged = NotifySettings.load(from: defaults, soundIDs: sounds)
check("damaged values have their defaults", damaged.when == .unseen && damaged.volume == 50 && damaged.enabled)

var settings = NotifySettings()
var invalid = settings.apply(["when": "always", "volume": 80, "soundId": "tink"], soundIDs: sounds)
check("a subset of fields applies, the others stay",
      invalid.isEmpty && settings.when == .always && settings.volume == 80 && settings.soundID == "tink"
          && settings.enabled && settings.sound && settings.banners)
invalid = settings.apply(["enabled": false, "sound": false, "banners": false], soundIDs: sounds)
check("the switches apply", invalid.isEmpty && !settings.enabled && !settings.sound && !settings.banners)
let before = settings
invalid = settings.apply(["enabled": 1, "when": "sometimes", "soundId": "Basso", "volume": 101, "banners": "true"], soundIDs: sounds)
check("values that are not valid change nothing and are named",
      settings == before && Set(invalid) == ["enabled", "when", "soundId", "volume", "banners"])
invalid = settings.apply(["volume": 12.5], soundIDs: sounds)
check("a fraction is not a volume", settings == before && invalid == ["volume"])
invalid = settings.apply(["volume": true], soundIDs: sounds)
check("a boolean is not a volume", settings == before && invalid == ["volume"])
invalid = settings.apply(["volume": 0.0, "sound": true, "other": 1], soundIDs: sounds)
check("a whole number with a fraction part of 0 is a volume; unknown fields do nothing",
      invalid.isEmpty && settings.volume == 0 && settings.sound)
let page = NotifySettings().page
check("the page settings have the names of the bridge",
      page["enabled"] as? Bool == true && page["when"] as? String == "unseen" && page["sound"] as? Bool == true
          && page["soundId"] as? String == "zeus-chime" && page["volume"] as? Int == 50 && page["banners"] as? Bool == true
          && page.count == 6)

// MARK: The mark view

for reduceMotion in [false, true] {
    print(reduceMotion ? "the pink dot and ring, with Reduce motion" : "the pink dot and ring")
    TabMarkView.reduceMotionOverride = reduceMotion
    let view = TabMarkView()
    view.frame = NSRect(x: 0, y: 0, width: TabMarkView.size, height: TabMarkView.size)
    view.layout()
    let content = view.layer!.sublayers![0]
    let ring = content.sublayers![0] as! CAShapeLayer
    let dot = content.sublayers![1] as! CAShapeLayer
    let pink = NSColor(srgbRed: 244/255, green: 172/255, blue: 183/255, alpha: 1).cgColor
    check("the mark is Apolix Nebula Pink #F4ACB7", dot.fillColor == pink && ring.strokeColor == pink && TabMarkView.pink.cgColor == pink)
    check("no mark shows nothing", view.mark == .none && content.opacity == 0)
    check("the dot is 7 pt, centred", dot.path?.boundingBox == CGRect(x: 10.5, y: 10.5, width: 7, height: 7))

    view.show(.done, animation: .popIn)
    check("done: the dot shows, the ring does not", content.opacity == 1 && dot.opacity == 1 && ring.opacity == 0)
    if reduceMotion {
        check("done: the dot fades in, without a change of size",
              content.animation(forKey: "pop") == nil && content.animation(forKey: "fade") != nil)
    } else {
        check("done: the dot pops in with a spring",
              content.animation(forKey: "pop") is CASpringAnimation && content.animation(forKey: "fade") != nil)
    }
    check("done: the dot stays still", view.state == "done")

    view.show(.question, animation: .popIn)
    let pulse = dot.animation(forKey: "pulse") as? CAAnimationGroup
    check("question: the dot shows, its glow pulses in a 2 s cycle",
          dot.opacity == 1 && ring.opacity == 0 && view.state == "question~pulse" && pulse?.duration == 1
              && pulse?.autoreverses == true && pulse?.repeatCount == .infinity)
    check("question: the glow changes only its strength and size",
          Set(pulse?.animations?.compactMap { ($0 as? CABasicAnimation)?.keyPath } ?? []) == ["shadowOpacity", "shadowRadius"])

    view.show(.none, animation: nil)
    check("opened: nothing shows, the pulse stops", content.opacity == 0 && view.state == "none" && dot.shadowOpacity == 0)

    view.show(.background, animation: .popIn)
    check("background: the hollow ring shows, the dot does not", ring.opacity == 1 && dot.opacity == 0 && ring.fillColor == nil)
    check("background: the outer edge of the ring is the edge of the dot", ring.lineWidth == 1.5
              && ring.path?.boundingBox == CGRect(x: 11.25, y: 11.25, width: 5.5, height: 5.5))

    view.show(.done, animation: .fill)
    check("the background task ends: the dot shows, the ring goes", dot.opacity == 1 && ring.opacity == 0 && view.state == "done")
    let fill = dot.animation(forKey: "fill") as? CABasicAnimation
    check(reduceMotion ? "the dot fades in over the ring" : "the dot grows inside the ring",
          fill?.keyPath == (reduceMotion ? "opacity" : "transform.scale") && ring.animation(forKey: "fill") != nil)
}

print(failures == 0 ? "PASS" : "FAIL: \(failures)")
exit(failures == 0 ? 0 : 1)
