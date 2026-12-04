import Foundation

// Unit test of TabWork (app/Sources/Zeus/TabWork.swift): the tasks that a launcher state of a tab shows, and the words
// of the close and quit questions.

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)")
    if !ok { failures += 1 }
}

/// A launcher state as zeus-editor packages/launcher `state()` gives it.
func state(status: String?, running: Bool = true, pending: [Any] = [], pid: Int? = 4242, dialog: Any? = nil,
           draft: String = "") -> [String: Any] {
    var value: [String: Any] = ["running": running, "starting": false, "restarting": false, "pending": pending,
                                "input": ["present": true, "empty": draft.isEmpty, "draft": draft]]
    if let status { value["status"] = status }
    if let pid { value["pid"] = pid }
    if let dialog { value["dialog"] = dialog }
    return value
}

print("Tasks")
check("idle: no task", TabWork.tasks(launcherState: state(status: "idle")) == [])
check("a turn runs: a Claude task", TabWork.tasks(launcherState: state(status: "busy")) == [.claude])
check("a turn waits for a permission or a question: a Claude task", TabWork.tasks(launcherState: state(status: "waiting")) == [.claude])
check("a message on its way: a Claude task", TabWork.tasks(launcherState: state(status: "idle", pending: [["id": "1"]])) == [.claude])
check("a background shell after the turn: a terminal task", TabWork.tasks(launcherState: state(status: "shell")) == [.terminal])
check("a background shell and a message on its way: both", TabWork.tasks(launcherState: state(status: "shell", pending: [["id": "1"]])) == [.claude, .terminal])
// The bug: Claude Code showed a question outside a turn (the folder trust question), or the terminal had unsent text,
// and the close waited for "Zeus is working" that never ended.
check("a question outside a turn: no task", TabWork.tasks(launcherState: state(status: nil, dialog: ["title": "trust"])) == [])
check("unsent text in the terminal: no task", TabWork.tasks(launcherState: state(status: "idle", draft: "half a message")) == [])
check("Claude Code does not run: no task", TabWork.tasks(launcherState: state(status: "busy", running: false)) == [])
check("no launcher state: no task", TabWork.tasks(launcherState: nil) == [])
check("an unknown status: no task", TabWork.tasks(launcherState: state(status: "compacting-later")) == [])

print("Check")
check("the check has the Claude Code process", TabWork.check(launcherState: state(status: "busy")) == .init(tasks: [.claude], claudePID: 4242))
check("no process ID: none", TabWork.check(launcherState: state(status: "busy", pid: nil)).claudePID == nil)
check("process ID 1 or less is refused", TabWork.check(launcherState: state(status: "busy", pid: 1)).claudePID == nil)
check("an ended Claude Code has no process", TabWork.check(launcherState: state(status: "busy", running: false)) == .none)
check("no state: none", TabWork.check(launcherState: nil) == .none)

print("Questions")
check("words of one task", TabWork.words([.terminal]) == "a terminal task")
check("words of two tasks, Claude first", TabWork.words([.terminal, .claude]) == "a Claude task and a terminal task")
let close = TabWork.closeQuestion(tab: "Sales", tasks: [.claude])
check("the close question names the tab", close.title == "Close the tab “Sales”?")
check("the close question names the task", close.text == "Zeus is still running a Claude task in this tab.\n\nIf you close the tab, the task stops.")
check("two tasks stop", TabWork.closeQuestion(tab: "Sales", tasks: [.claude, .terminal]).text.hasSuffix("the tasks stop."))
let quit = TabWork.quitQuestion([(name: "Sales", tasks: [.claude]), (name: "Project (tab 2)", tasks: [.terminal])])
check("the quit question asks to quit", quit.title == "Do you want to quit Zeus?")
check("the quit question names each tab and its tasks",
      quit.text == "Zeus is still running:\n• Sales: a Claude task\n• Project (tab 2): a terminal task\n\nIf you quit, these tasks stop.")
check("one task stops", TabWork.quitQuestion([(name: "Sales", tasks: [.terminal])]).text
      == "Zeus is still running:\n• Sales: a terminal task\n\nIf you quit, the task stops.")

if failures == 0 { print("All checks passed."); exit(0) }
print("\(failures) checks failed.")
exit(1)
