import Foundation

/// The work that runs in a tab now and that stops when the tab closes or the app quits: a Claude task (a turn, also
/// one that waits for a permission or a question, or a message on its way into a turn) and a terminal task (a shell
/// that Claude Code runs in the background after its turn).
///
/// The source is the launcher state of the tab's `zeus` launch (`{op: "state"}`, zeus-editor packages/launcher):
/// its `status` is Claude Code's own record of the process (`~/.claude/sessions/<pid>.json`): `busy` while a turn runs,
/// `waiting` while a turn waits for the user, `shell` when the turn ended but a background shell still runs, and `idle`.
/// A question that Claude Code shows outside a turn (such as the folder trust question) and unsent text are not tasks:
/// the tab closes and the app quits without a question for them.
///
/// It is pure Foundation code (no AppKit), so that a unit test compiles it alone (app/test/tab-work).
enum TabTask: String, Equatable, CaseIterable {
    case claude
    case terminal

    var words: String {
        switch self {
        case .claude: return "a Claude task"
        case .terminal: return "a terminal task"
        }
    }
}

enum TabWork {
    /// One check of a tab: its tasks, and its Claude Code process (the launcher state's `pid`), which a quit or a
    /// confirmed close stops at once.
    struct Check: Equatable {
        var tasks: [TabTask]
        var claudePID: Int32?

        static let none = Check(tasks: [], claudePID: nil)
    }

    /// How long the app waits for the launcher state of a tab. A launcher that does not answer shows no task.
    static let stateLimit: TimeInterval = 2

    static func check(launcherState state: [String: Any]?) -> Check {
        guard let state, state["running"] as? Bool == true else { return .none }
        let pid = (state["pid"] as? Int).flatMap { $0 > 1 && $0 <= Int(Int32.max) ? Int32($0) : nil }
        return Check(tasks: tasks(launcherState: state), claudePID: pid)
    }

    /// The tasks that a launcher state shows. No state (the launcher does not answer) and an ended Claude Code show none.
    static func tasks(launcherState state: [String: Any]?) -> [TabTask] {
        guard let state, state["running"] as? Bool == true else { return [] }
        let status = state["status"] as? String
        let pending = !((state["pending"] as? [Any])?.isEmpty ?? true)
        var tasks: [TabTask] = []
        if status == "busy" || status == "waiting" || pending { tasks.append(.claude) }
        if status == "shell" { tasks.append(.terminal) }
        return tasks
    }

    /// "a Claude task", "a terminal task", or "a Claude task and a terminal task".
    static func words(_ tasks: [TabTask]) -> String {
        TabTask.allCases.filter(tasks.contains).map(\.words).joined(separator: " and ")
    }

    /// The question of a close (Cmd+W, the close button of a tab) of a tab where tasks run.
    static func closeQuestion(tab: String, tasks: [TabTask]) -> (title: String, text: String) {
        ("Close the tab “\(tab)”?",
         "Zeus is still running \(words(tasks)) in this tab.\n\nIf you close the tab, \(tasks.count == 1 ? "the task stops" : "the tasks stop").")
    }

    /// The question of a quit (the red close button of a chat window, Cmd+Q) while tasks run in these tabs.
    static func quitQuestion(_ tabs: [(name: String, tasks: [TabTask])]) -> (title: String, text: String) {
        let lines = tabs.map { "• \($0.name): \(words($0.tasks))" }.joined(separator: "\n")
        let one = tabs.reduce(0) { $0 + $1.tasks.count } == 1
        return ("Do you want to quit Zeus?", "Zeus is still running:\n\(lines)\n\nIf you quit, \(one ? "the task stops" : "these tasks stop").")
    }
}
