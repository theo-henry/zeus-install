import Darwin
import Foundation

/// The processes of this Mac as a tree, read once (`sysctl` KERN_PROC_ALL). A process is its ID with its start time,
/// so that a later signal does not reach a new process that got the same ID.
struct ProcessTree {
    struct Process: Hashable {
        let pid: pid_t
        let parent: pid_t
        let start: timeval

        static func == (lhs: Process, rhs: Process) -> Bool {
            lhs.pid == rhs.pid && lhs.start.tv_sec == rhs.start.tv_sec && lhs.start.tv_usec == rhs.start.tv_usec
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(pid)
            hasher.combine(start.tv_sec)
            hasher.combine(start.tv_usec)
        }
    }

    private let processes: [pid_t: Process]
    private let children: [pid_t: [pid_t]]

    /// The processes now. An error gives an empty tree.
    static func now() -> ProcessTree { ProcessTree(processes: read()) }

    init(processes: [Process]) {
        var byID: [pid_t: Process] = [:]
        var children: [pid_t: [pid_t]] = [:]
        for process in processes {
            byID[process.pid] = process
            children[process.parent, default: []].append(process.pid)
        }
        self.processes = byID
        self.children = children
    }

    func process(_ pid: pid_t) -> Process? { processes[pid] }

    /// `pid` and every process under it (children, their children, ...), or nothing when `pid` does not run.
    func subtree(of pid: pid_t) -> [Process] {
        guard let root = processes[pid] else { return [] }
        var result = [root]
        var queue = [pid]
        var seen: Set<pid_t> = [pid]
        while let next = queue.popLast() {
            for child in children[next] ?? [] where seen.insert(child).inserted {
                if let process = processes[child] { result.append(process) }
                queue.append(child)
            }
        }
        return result
    }

    /// Sends `signal` to each process that still runs as the same process (same ID and start time).
    static func signal(_ processes: [Process], _ signal: Int32) {
        let tree = now()
        for process in processes where tree.process(process.pid) == process {
            kill(process.pid, signal)
        }
    }

    /// The processes of `list` that still run as the same process.
    static func alive(_ list: [Process]) -> [Process] {
        let tree = now()
        return list.filter { tree.process($0.pid) == $0 }
    }

    private static func read() -> [Process] {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        // The list can grow between the two calls: retry with room for more.
        for _ in 0 ..< 4 {
            guard sysctl(&name, 4, nil, &size, nil, 0) == 0 else { return [] }
            size += size / 8
            let count = size / MemoryLayout<kinfo_proc>.stride
            var list = [kinfo_proc](repeating: kinfo_proc(), count: count)
            let result = list.withUnsafeMutableBytes { buffer in sysctl(&name, 4, buffer.baseAddress, &size, nil, 0) }
            if result == 0 {
                return list.prefix(size / MemoryLayout<kinfo_proc>.stride).map {
                    Process(pid: $0.kp_proc.p_pid, parent: $0.kp_eproc.e_ppid, start: $0.kp_proc.p_un.__p_starttime)
                }
            }
            guard errno == ENOMEM else { return [] }
        }
        return []
    }
}
