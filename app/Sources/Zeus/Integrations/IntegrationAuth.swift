import Darwin
import Foundation

// Caller authentication of the broker (docs/integrations.md, "Caller authentication"). The broker never takes a project,
// tenant, account, or mode from a message: it derives the session from the place of the connected process in the
// process tree, which no process can choose.

/// The facts of one process: its parent, its start time, its executable, and its arguments.
struct PeerFacts: Equatable {
    let pid: pid_t
    let parent: pid_t
    /// Start time in microseconds since 1970.
    let start: Int64
    let executable: String
    let arguments: [String]
}

/// Reads process facts: the kernel in the app, a table in the unit test.
protocol ProcessFactsSource {
    func facts(_ pid: pid_t) -> PeerFacts?
}

/// The kernel: `proc_pidinfo` (PROC_PIDTBSDINFO), `proc_pidpath`, and `KERN_PROCARGS2`.
struct KernelProcessFacts: ProcessFactsSource {
    func facts(_ pid: pid_t) -> PeerFacts? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let start = Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec)
        return PeerFacts(pid: pid, parent: pid_t(info.pbi_ppid), start: start,
                         executable: String(cString: path), arguments: Self.arguments(pid) ?? [])
    }

    /// The arguments of a process (`KERN_PROCARGS2`: argc, the executable path, padding, then argv).
    static func arguments(_ pid: pid_t) -> [String]? {
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let count = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        // The executable path, then NUL padding.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        while result.count < count, index < size {
            let begin = index
            while index < size, buffer[index] != 0 { index += 1 }
            result.append(String(decoding: buffer[begin ..< index], as: UTF8.self))
            index += 1
        }
        return result
    }
}

extension ProcessFactsSource {
    /// True when `pid` is `ancestor` or under it, at most `depth` levels down (nil: any depth).
    func isDescendant(_ pid: pid_t, of ancestor: pid_t, maxDepth: Int? = nil, includeSelf: Bool = false) -> Bool {
        if includeSelf, pid == ancestor { return true }
        var current = pid
        var level = 0
        var seen: Set<pid_t> = []
        while let facts = facts(current), facts.parent > 0, seen.insert(current).inserted {
            level += 1
            if let maxDepth, level > maxDepth { return false }
            if facts.parent == ancestor { return true }
            current = facts.parent
        }
        return false
    }
}

/// The peer pid of a connected Unix socket (`LOCAL_PEERPID`).
enum SocketPeer {
    static func pid(_ descriptor: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        // SOL_LOCAL is 0 and LOCAL_PEERPID is 2 (sys/un.h); Swift does not import both names on every SDK.
        guard getsockopt(descriptor, 0, 0x002, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }
}

/// A Standard session of the app that a launcher may speak for: its pid and launch ID.
struct BrokerSession: Equatable {
    let pid: pid_t
    /// True while the session is Standard and `starting` or `running`.
    let live: Bool
    let standard: Bool
    let launchID: String?
}

enum CallerRules {
    enum LauncherDecision: Equatable {
        case accepted(session: pid_t)
        case refused
        /// The launch ID differs from the tab's: the broker closes the channel.
        case wrongLaunch
    }

    /// The launcher `hello`: the peer is the pid of a live Standard session S, or a direct child of S with the same
    /// executable whose first argument is a path that ends with `/dist/zeus.mjs` (the launcher of an update).
    static func launcher(peer: PeerFacts, launch: String?, sessions: [BrokerSession], facts: ProcessFactsSource) -> LauncherDecision {
        let usable = sessions.filter { $0.live && $0.standard }
        var found: BrokerSession?
        if let session = usable.first(where: { $0.pid == peer.pid }) {
            found = session
        } else if let session = usable.first(where: { $0.pid == peer.parent }), let parent = facts.facts(session.pid),
                  parent.executable == peer.executable, peer.arguments.count >= 2, peer.arguments[1].hasSuffix("/dist/zeus.mjs") {
            found = session
        }
        guard let session = found else { return .refused }
        if let known = session.launchID, let launch, known != launch { return .wrongLaunch }
        return .accepted(session: session.pid)
    }

    enum AdapterDecision: Equatable {
        case accepted
        case unauthorized
        case tryAgain
    }

    /// Checks 2 and 3 of the adapter `hello` (check 1, the ticket, is the ticket book's).
    static func adapter(peer: PeerFacts, session: pid_t, claude: pid_t?, running: Bool, launcherExecutable: String,
                        facts: ProcessFactsSource) -> AdapterDecision {
        guard running, let claude, facts.isDescendant(claude, of: session) else { return .tryAgain }
        guard facts.isDescendant(peer.pid, of: claude, maxDepth: 2), peer.executable == launcherExecutable else { return .unauthorized }
        return .accepted
    }
}

/// The adapter tickets: `t-` and 32 random bytes, one redeem, 60 seconds, and a new ticket of a session makes its older
/// unredeemed tickets invalid.
final class TicketBook {
    struct Ticket {
        let value: String
        let session: pid_t
        let channel: String
        let expires: Date
        var redeemed = false
        var replaced = false
    }

    static let lifetime: TimeInterval = 60
    private(set) var tickets: [String: Ticket] = [:]
    var now: () -> Date = Date.init

    static func isWellFormed(_ text: String) -> Bool {
        guard text.hasPrefix("t-"), text.count == 45 else { return false }
        return text.dropFirst(2).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    func issue(session: pid_t, channel: String) -> Ticket {
        for (key, var ticket) in tickets where ticket.session == session && !ticket.redeemed {
            ticket.replaced = true
            tickets[key] = ticket
        }
        let ticket = Ticket(value: "t-" + IntegrationRandom.base64url(32), session: session, channel: channel,
                            expires: now().addingTimeInterval(Self.lifetime))
        tickets[ticket.value] = ticket
        prune()
        return ticket
    }

    /// The ticket when it is valid now: issued, not redeemed, not expired, not replaced.
    func valid(_ value: String) -> Ticket? {
        guard Self.isWellFormed(value), let ticket = tickets[value], !ticket.redeemed, !ticket.replaced,
              ticket.expires > now() else { return nil }
        return ticket
    }

    func redeem(_ value: String) { tickets[value]?.redeemed = true }

    /// The newest ticket of a session that is not redeemed and still valid.
    func pending(session: pid_t) -> Ticket? {
        tickets.values.filter { $0.session == session && !$0.redeemed && !$0.replaced && $0.expires > now() }
            .max { $0.expires < $1.expires }
    }

    func forget(session: pid_t) { tickets = tickets.filter { $0.value.session != session } }

    private func prune() {
        let limit = now().addingTimeInterval(-600)
        tickets = tickets.filter { $0.value.expires > limit }
    }
}
