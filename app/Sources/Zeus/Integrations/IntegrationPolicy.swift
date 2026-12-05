import Foundation

// The zeus policy query (docs/integrations.md, "Zeus policy query"): zeus alone decides if a chat may use integrations.
// The broker runs it for each call and checks its inputs again before it answers.

struct PolicyInput: Equatable {
    let path: String
    let exists: Bool
    let mtime: Int64?
    let size: Int64?

    /// The file has the same `exists`, `mtime_ns`, and `size` now.
    var unchanged: Bool {
        let now = IntegrationFiles.fingerprint(path)
        return now.exists == exists && now.mtime == mtime && now.size == size
    }
}

struct PolicyAnswer: Equatable {
    let eligible: Bool
    let reason: String?
    let message: String?
    let blockedBy: [String]
    let projectID: String?
    let projectName: String?
    let instance: String?
    let revision: String
    let inputs: [PolicyInput]

    init?(json: [String: Any]) {
        guard json["status"] as? String == "ok", IntegrationJSON.int(json["format"]) == 1,
              let eligible = IntegrationJSON.bool(json["eligible"]), let revision = json["revision"] as? String,
              let blocked = json["blocked_by"] as? [String] else { return nil }
        self.eligible = eligible
        reason = json["reason"] as? String
        message = json["message"] as? String
        blockedBy = blocked
        let project = json["project"] as? [String: Any]
        projectID = project?["id"] as? String
        projectName = project?["name"] as? String
        instance = project?["instance"] as? String
        self.revision = revision
        inputs = (json["inputs"] as? [Any] ?? []).compactMap { item in
            guard let object = item as? [String: Any], let path = object["path"] as? String,
                  let exists = IntegrationJSON.bool(object["exists"]) else { return nil }
            return PolicyInput(path: path, exists: exists, mtime: (object["mtime_ns"] as? NSNumber)?.int64Value,
                               size: (object["size"] as? NSNumber)?.int64Value)
        }
        if eligible && (projectID == nil || instance == nil) { return nil }
    }

    var inputsUnchanged: Bool { inputs.allSatisfy(\.unchanged) }
}

/// Runs a command with a time limit and gives its exit code and standard output.
protocol PolicyCommandRunner {
    func run(_ arguments: [String], timeout: TimeInterval) -> (code: Int32, output: Data)?
}

/// `/usr/bin/env python3 -E -s <ws>/scripts/zeus.py --workspace <ws> ...` in the workspace, as the EU app-contract commands
/// run (`HandoffCLI`).
struct ZeusPythonRunner: PolicyCommandRunner {
    let workspace: String
    let environment: () -> [String: String]
    let euProfileFile: () -> String?

    func run(_ arguments: [String], timeout: TimeInterval) -> (code: Int32, output: Data)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let script = (workspace as NSString).appendingPathComponent("scripts/zeus.py")
        process.arguments = ["python3", "-E", "-s", script, "--workspace", workspace] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workspace)
        var env = environment()
        for key in env.keys where key.hasPrefix("CLAUDE_") || key.hasPrefix("ANTHROPIC_") || key == "ZEUS_MODE" || key == "CLOUD_ML_REGION" {
            env.removeValue(forKey: key)
        }
        env.removeValue(forKey: "ZEUS_EU_PROFILE")
        if let file = euProfileFile() { env["ZEUS_EU_PROFILE"] = file }
        process.environment = env
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return nil }
        var data = Data()
        let read = DispatchGroup()
        read.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            read.leave()
        }
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            kill(process.processIdentifier, SIGKILL)
            _ = read.wait(timeout: .now() + 2)
            IntegrationTrace.log("zeus \(arguments.prefix(2).joined(separator: " ")): no answer in \(Int(timeout)) s")
            return nil
        }
        _ = read.wait(timeout: .now() + 2)
        return (process.terminationStatus, data)
    }
}

final class ZeusPolicy {
    static let timeout: TimeInterval = 10
    static let versionCache: TimeInterval = 600

    private let runner: PolicyCommandRunner
    private let lock = NSLock()
    private var versionCheckedAt: Date?
    var now: () -> Date = Date.init

    init(runner: PolicyCommandRunner) { self.runner = runner }

    enum VersionState: String {
        case ok
        case tooOld = "too-old"
        case unavailable
    }

    /// Check 3: `zeus.py version` lists `integrations policy`. A passed check counts for 10 minutes; a failure asks again.
    func version() -> VersionState {
        lock.lock()
        if let checked = versionCheckedAt, now().timeIntervalSince(checked) < Self.versionCache {
            lock.unlock()
            return .ok
        }
        lock.unlock()
        guard let result = runner.run(["version", "--json"], timeout: Self.timeout), result.code == 0,
              let object = IntegrationJSON.object(result.output), let commands = object["commands"] as? [String] else {
            return .unavailable
        }
        guard commands.contains("integrations policy") else { return .tooOld }
        lock.lock()
        versionCheckedAt = now()
        lock.unlock()
        return .ok
    }

    /// Forgets the version answer (after a failed policy query).
    func forgetVersion() {
        lock.lock()
        versionCheckedAt = nil
        lock.unlock()
    }

    private func query(_ arguments: [String]) throws -> PolicyAnswer {
        switch version() {
        case .tooOld: throw IntegrationError("zeus-too-old")
        case .unavailable: throw IntegrationError("policy-unavailable")
        case .ok: break
        }
        guard let result = runner.run(arguments, timeout: Self.timeout), result.code == 0,
              let object = IntegrationJSON.object(result.output), let answer = PolicyAnswer(json: object) else {
            forgetVersion()
            throw IntegrationError("policy-unavailable")
        }
        return answer
    }

    /// The session form. `use` binds the chat to its project (`integration_project`) when it is eligible.
    func session(_ id: String, claudePID: pid_t, use: Bool) throws -> PolicyAnswer {
        try query(["integrations", "policy", "--session", id, "--claude-pid", String(claudePID)] + (use ? ["--use"] : []) + ["--json"])
    }

    /// The project form: checks 7, 9, 10, and 11, for the page and before a grant increase.
    func project(_ id: String) throws -> PolicyAnswer {
        try query(["integrations", "policy", "--project", id, "--json"])
    }

    /// A session ID as zeus accepts it (`zeus_sessions.SESSION_ID`).
    static func isSessionID(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$", options: .regularExpression) != nil
    }

    /// A project ID as zeus `slug` accepts it.
    static func isProjectID(_ text: String) -> Bool {
        text.range(of: "^[a-z0-9][a-z0-9-]{0,63}$", options: .regularExpression) != nil
    }
}
