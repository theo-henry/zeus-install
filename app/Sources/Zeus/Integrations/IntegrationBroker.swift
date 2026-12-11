import Darwin
import Foundation

// The integrations broker (docs/integrations.md): a Unix socket in the app that the `zeus` launcher and the MCP adapter of
// each Standard chat connect to. It authenticates each caller by its place in the process tree, asks zeus for the chat's
// project and policy, checks the grant, calls the provider, checks the result, and returns a bounded excerpt.

final class BrokerChannel {
    enum Role { case none, launcher, adapter }

    let fd: Int32
    var source: DispatchSourceRead?
    var buffer = Data()
    var role = Role.none
    var peer: PeerFacts?
    var closed = false
    /// The pid of the session S of the channel.
    var session: pid_t = 0

    // Launcher channels.
    var launchID: String?
    var running = false
    var claude: pid_t?
    var sessionID: String?
    var adapterState: String?
    var adapterDetail: String?

    // Adapter channels.
    var channelID = ""
    weak var launcher: BrokerChannel?
    var claudeStart: Int64 = 0
    /// The Zeus Editor build that the adapter sent in its `hello` (`client.build`); 0 when it sent none.
    var build = 0
    var active = 0
    var waiting: [(id: Int, tool: String, arguments: [String: Any])] = []
    var cancels: [Int: HTTPCancel] = [:]

    init(fd: Int32) { self.fd = fd }
}

/// The audit file `<int>/audit.jsonl`: one line per broker action, with no token, ticket, account, site URL, issue key,
/// Jira text, search word, or JQL. At 1 MiB it becomes `audit.1.jsonl`.
final class IntegrationAudit {
    let folder: String
    private let lock = NSLock()

    init(folder: String) { self.folder = folder }

    func record(op: String, connection: String? = nil, project: String? = nil, tool: String? = nil, outcome: String, ms: Int? = nil) {
        let line: [String: Any] = ["at": IntegrationTime.string(), "op": op, "connection": connection as Any? ?? NSNull(),
                                   "project": project as Any? ?? NSNull(), "tool": tool as Any? ?? NSNull(),
                                   "outcome": outcome, "ms": ms as Any? ?? NSNull()]
        let data = Data((IntegrationJSON.text(line) + "\n").utf8)
        lock.lock()
        defer { lock.unlock() }
        let path = folder + "/audit.jsonl"
        if IntegrationFiles.fingerprint(path).size ?? 0 >= 1_048_576 { rename(path, folder + "/audit.1.jsonl") }
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        data.withUnsafeBytes { _ = write(descriptor, $0.baseAddress, $0.count) }
        IntegrationTrace.log("audit \(op) \(outcome)")
    }
}

final class IntegrationBroker {
    static let maxLine = 1_048_576
    static let maxCallsPerChannel = 4

    let config: IntegrationConfig
    /// Channels, sessions, tickets, and registry writes: one serial queue.
    let queue = DispatchQueue(label: "zeus.integrations.broker")
    /// Calls, policy queries, and sign-ins.
    let work = DispatchQueue(label: "zeus.integrations.work", qos: .userInitiated, attributes: .concurrent)
    let facts: ProcessFactsSource
    let keys: TimedKeychain
    let registry: IntegrationRegistryStore
    let connections: ConnectionRuntimes
    let policy: ZeusPolicy
    let tickets = TicketBook()
    let audit: IntegrationAudit
    let http: IntegrationHTTPClient
    let capabilities: [String: Int]
    let resource: URL
    let pin: HostPin
    let microsoft: MicrosoftEndpoints
    let graph: MicrosoftGraphClient

    private var listener: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private(set) var socketPath: String?
    private(set) var startFailed = false
    /// The device and inode of the socket file that this broker bound.
    private var boundFile: (dev: dev_t, ino: ino_t)?
    private var sessions: [BrokerSession] = []
    private var channels: [Int32: BrokerChannel] = [:]
    /// The newest launcher channel of each session.
    private var launchers: [pid_t: BrokerChannel] = [:]
    /// Called on the main queue when a tab state can have changed.
    var onChange: (() -> Void)?
    /// The peer pid of a connection (`LOCAL_PEERPID`). The unit test replaces it to act as several processes.
    var peerPID: (Int32) -> pid_t? = SocketPeer.pid

    init(config: IntegrationConfig, keychain: RegistryKeyStore & ConnectionSecretStore, facts: ProcessFactsSource = KernelProcessFacts(),
         http: IntegrationHTTPClient = URLSessionHTTPClient(), runner: PolicyCommandRunner? = nil) {
        self.config = config
        self.facts = facts
        self.http = http
        keys = TimedKeychain(keychain)
        registry = IntegrationRegistryStore(path: config.folder + "/registry.json", keys: keys)
        audit = IntegrationAudit(folder: config.folder)
        policy = ZeusPolicy(runner: runner ?? ZeusPythonRunner(workspace: config.workspace, environment: config.commandEnvironment,
                                                               euProfileFile: config.euProfileFile))
        capabilities = IntegrationProviders.capabilities(testProviders: config.testProviders)
        if let test = config.testAtlassianURL, let host = test.host {
            resource = test.appendingPathComponent("v2/mcp")
            pin = HostPin(authorities: [test.port.map { "\(host):\($0)" } ?? host], allowLoopbackHTTP: host == "127.0.0.1")
        } else {
            resource = URL(string: AtlassianBinding.resource)!
            pin = HostPin(authorities: Set(AtlassianBinding.pinnedHosts), allowLoopbackHTTP: false)
        }
        let clientID = config.testMicrosoftClientID ?? MicrosoftBinding.builtInClientID
        if let test = config.testMicrosoftURL, test.host != nil {
            microsoft = .standIn(test, clientID: clientID)
        } else {
            microsoft = .release(clientID: clientID)
        }
        graph = MicrosoftGraphClient(endpoints: microsoft, http: http)
        connections = ConnectionRuntimes(http: http, secrets: keys, resource: resource, pin: pin, microsoft: microsoft)
    }

    // MARK: Socket

    /// `<int>/broker.sock`, or `/private/tmp/zeus-integrations-<uid>/broker.sock` when that path is too long for a Unix socket.
    static func socketPath(folder: String) -> (folder: String, path: String) {
        let path = folder + "/broker.sock"
        if path.utf8.count < 104 { return (folder, path) }
        let short = "/private/tmp/zeus-integrations-\(getuid())"
        return (short, short + "/broker.sock")
    }

    /// Starts the socket (at app start, before the first tab). False when integrations cannot start on this Mac.
    @discardableResult
    func start() -> Bool {
        guard IntegrationFiles.prepareFolder(config.folder) else { return fail("the integrations folder is not a plain folder") }
        let (folder, path) = Self.socketPath(folder: config.folder)
        if folder != config.folder {
            if !FileManager.default.fileExists(atPath: folder) { mkdir(folder, 0o700) }
            var info = stat()
            guard lstat(folder, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
                return fail("the short socket folder is a link or has another owner")
            }
            chmod(folder, 0o700)
        }
        if Self.answers(path) { return fail("another Zeus app owns the integrations socket") }
        unlink(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return fail("no socket") }
        // Close on exec: a chat process that the app starts (forkpty keeps every other descriptor) must not keep the
        // listening socket. Such a process could accept the connections of other sessions, and after a crash of the
        // app it would keep the socket alive, so that the next app start would find "another Zeus app".
        _ = fcntl(descriptor, F_SETFD, fcntl(descriptor, F_GETFD) | FD_CLOEXEC)
        var address = Self.address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { close(descriptor); return fail("bind failed (\(errno))") }
        var info = stat()
        guard lstat(path, &info) == 0 else { close(descriptor); return fail("the bound socket is missing") }
        boundFile = (info.st_dev, info.st_ino)
        chmod(path, 0o600)
        guard listen(descriptor, 32) == 0 else { close(descriptor); return fail("listen failed") }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        listener = descriptor
        socketPath = path
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll() }
        source.resume()
        acceptSource = source
        IntegrationTrace.log("broker started")
        return true
    }

    private static func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        return address
    }

    /// True when a process accepts connections on the socket at `path`. A stale socket file refuses them.
    private static func answers(_ path: String) -> Bool {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = address(path)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    private func fail(_ reason: String) -> Bool {
        startFailed = true
        IntegrationTrace.log("broker not started: \(reason)")
        return false
    }

    /// At quit: each channel gets `bye app-quit`, then the socket goes.
    func stop() {
        queue.sync {
            for channel in channels.values { bye(channel, "app-quit") }
            acceptSource?.cancel()
            acceptSource = nil
            if listener >= 0 { close(listener) }
            listener = -1
            var info = stat()
            if let socketPath, let boundFile, lstat(socketPath, &info) == 0, info.st_dev == boundFile.dev, info.st_ino == boundFile.ino {
                unlink(socketPath)
            }
            boundFile = nil
        }
    }

    private func acceptAll() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            _ = fcntl(client, F_SETFD, fcntl(client, F_GETFD) | FD_CLOEXEC)
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            let channel = BrokerChannel(fd: client)
            channels[client] = channel
            let source = DispatchSource.makeReadSource(fileDescriptor: client, queue: queue)
            source.setEventHandler { [weak self, weak channel] in
                guard let self, let channel else { return }
                self.readable(channel)
            }
            channel.source = source
            source.resume()
        }
    }

    private func readable(_ channel: BrokerChannel) {
        guard !channel.closed else { return }
        var chunk = [UInt8](repeating: 0, count: 65536)
        let count = read(channel.fd, &chunk, chunk.count)
        guard count > 0 else { closeChannel(channel); return }
        channel.buffer.append(contentsOf: chunk[0 ..< count])
        while !channel.closed, let end = channel.buffer.firstIndex(of: 0x0A) {
            let line = channel.buffer[channel.buffer.startIndex ..< end]
            channel.buffer.removeSubrange(channel.buffer.startIndex ... end)
            guard line.count <= Self.maxLine else { closeChannel(channel); return }
            handle(Data(line), on: channel)
        }
        if channel.buffer.count > Self.maxLine { closeChannel(channel) }
    }

    private func send(_ channel: BrokerChannel, _ object: [String: Any]) {
        guard !channel.closed, var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        let ok = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let written = write(channel.fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
        if !ok { closeChannel(channel) }
    }

    private func answer(_ channel: BrokerChannel, _ id: Int, _ result: [String: Any]) {
        send(channel, ["id": id, "ok": true, "result": result])
    }

    private func refuse(_ channel: BrokerChannel, _ id: Int?, _ error: IntegrationError) {
        send(channel, ["id": id as Any? ?? NSNull(), "ok": false, "error": error.json])
    }

    private func bye(_ channel: BrokerChannel, _ reason: String) {
        send(channel, ["event": "bye", "reason": reason])
        closeChannel(channel)
    }

    private func closeChannel(_ channel: BrokerChannel) {
        guard !channel.closed else { return }
        channel.closed = true
        channel.source?.cancel()
        channel.source = nil
        close(channel.fd)
        channels[channel.fd] = nil
        for cancel in channel.cancels.values { cancel.cancel() }
        if channel.role == .launcher {
            if launchers[channel.session] === channel { launchers[channel.session] = nil }
            // The adapter channels of this launcher are stale now.
            for other in channels.values where other.role == .adapter && other.launcher === channel { bye(other, "tab-closed") }
        }
        notifyChange()
    }

    private func notifyChange() {
        guard let onChange else { return }
        DispatchQueue.main.async(execute: onChange)
    }

    // MARK: Sessions of the app

    /// The Standard sessions of the app (main queue, after each change). A session that is no longer live closes its
    /// channels with `bye tab-closed`.
    func updateSessions(_ list: [BrokerSession]) {
        queue.async { [self] in
            sessions = list
            let live = Set(list.filter { $0.live && $0.standard }.map(\.pid))
            for channel in channels.values where channel.role != .none && !live.contains(channel.session) {
                bye(channel, "tab-closed")
            }
            for pid in launchers.keys where !live.contains(pid) { launchers[pid] = nil; tickets.forget(session: pid) }
            for channel in channels.values where channel.role == .launcher {
                if let known = list.first(where: { $0.pid == channel.session })?.launchID, let launch = channel.launchID, known != launch {
                    IntegrationTrace.log("launcher of session \(channel.session) has another launch ID")
                    bye(channel, "protocol-error")
                }
            }
        }
    }

    // MARK: Messages

    private func handle(_ line: Data, on channel: BrokerChannel) {
        guard let message = IntegrationJSON.object(line), let id = IntegrationJSON.int(message["id"]), id > 0,
              let op = message["op"] as? String else {
            if channel.role == .none {
                IntegrationTrace.log("first message refused: not a request")
                refuse(channel, nil, IntegrationError("unauthorized"))
                closeChannel(channel)
                return
            }
            refuse(channel, IntegrationJSON.int(IntegrationJSON.object(line)?["id"]), IntegrationError("bad-request"))
            return
        }
        if channel.role == .none {
            guard op == "hello" else { refuse(channel, id, IntegrationError("unauthorized")); closeChannel(channel); return }
            hello(message, id: id, on: channel)
            return
        }
        switch (channel.role, op) {
        case (.launcher, "adapter-ticket"):
            let ticket = tickets.issue(session: channel.session, channel: "\(channel.fd)")
            answer(channel, id, ["ticket": ticket.value, "expiresAt": IntegrationTime.string(ticket.expires)])
            IntegrationTrace.log("ticket issued for session \(channel.session)")
            notifyChange()
        case (.launcher, "launch-state"):
            launchState(message, id: id, on: channel)
        case (.launcher, "adapter-state"):
            let state = message["state"] as? String
            guard let state, ["added", "blocked-by-it", "name-collision", "missing-file"].contains(state) else {
                refuse(channel, id, IntegrationError("bad-request"))
                return
            }
            channel.adapterState = state
            channel.adapterDetail = (message["detail"] as? String).map { IntegrationText.cut(IntegrationText.clean($0), 300).0 }
            answer(channel, id, [:])
            IntegrationTrace.log("adapter state of session \(channel.session): \(state)")
            notifyChange()
        case (.adapter, "list"):
            let snapshot = callContext(channel)
            work.async { [self] in
                let result = list(snapshot)
                queue.async { self.answer(channel, id, result) }
            }
        case (.adapter, "call"):
            guard let tool = message["tool"] as? String, let arguments = message["arguments"] as? [String: Any] else {
                refuse(channel, id, IntegrationError("bad-request"))
                return
            }
            guard AtlassianBinding.tools[tool] != nil || MicrosoftBinding.tools[tool] != nil else {
                refuse(channel, id, IntegrationError("unknown-tool"))
                audit.record(op: "call", tool: "unknown", outcome: "unknown-tool")
                return
            }
            channel.waiting.append((id, tool, arguments))
            startCalls(channel)
        case (.adapter, "cancel"):
            if let call = IntegrationJSON.int(message["call"]) {
                if let index = channel.waiting.firstIndex(where: { $0.id == call }) {
                    channel.waiting.remove(at: index)
                    refuse(channel, call, IntegrationError("cancelled"))
                } else {
                    channel.cancels[call]?.cancel()
                }
            }
            answer(channel, id, [:])
        default:
            refuse(channel, id, IntegrationError("bad-request"))
        }
    }

    private func hello(_ message: [String: Any], id: Int, on channel: BrokerChannel) {
        guard IntegrationJSON.int(message["protocol"]) == 1 else {
            refuse(channel, id, IntegrationError("unsupported-protocol"))
            closeChannel(channel)
            return
        }
        guard let pid = peerPID(channel.fd), let peer = facts.facts(pid) else {
            refuse(channel, id, IntegrationError("unauthorized"))
            closeChannel(channel)
            return
        }
        channel.peer = peer
        switch message["role"] as? String {
        case "launcher":
            switch CallerRules.launcher(peer: peer, launch: message["launch"] as? String, sessions: sessions, facts: facts) {
            case let .accepted(session):
                channel.role = .launcher
                channel.session = session
                channel.launchID = message["launch"] as? String
                launchers[session] = channel
                answer(channel, id, ["protocol": 1, "app": config.appVersion, "capabilities": capabilities])
                IntegrationTrace.log("launcher of session \(session) connected")
                notifyChange()
            case .refused, .wrongLaunch:
                IntegrationTrace.log("launcher refused (pid \(pid))")
                refuse(channel, id, IntegrationError("unauthorized"))
                closeChannel(channel)
            }
        case "adapter":
            let value = message["ticket"] as? String ?? ""
            guard let ticket = tickets.valid(value), let launcher = channels[Int32(ticket.channel) ?? -1],
                  launcher.role == .launcher, launcher.session == ticket.session, let launcherPeer = launcher.peer else {
                IntegrationTrace.log("adapter refused: ticket (pid \(pid))")
                refuse(channel, id, IntegrationError("unauthorized"))
                closeChannel(channel)
                return
            }
            switch CallerRules.adapter(peer: peer, session: ticket.session, claude: launcher.claude, running: launcher.running,
                                       launcherExecutable: launcherPeer.executable, facts: facts) {
            case .tryAgain:
                // The ticket stays valid: the launcher has not reported the new Claude Code process yet.
                IntegrationTrace.log("adapter of session \(ticket.session): try again")
                refuse(channel, id, IntegrationError("try-again"))
                closeChannel(channel)
            case .unauthorized:
                IntegrationTrace.log("adapter refused: process tree (pid \(pid))")
                refuse(channel, id, IntegrationError("unauthorized"))
                closeChannel(channel)
            case .accepted:
                tickets.redeem(value)
                channel.role = .adapter
                channel.session = ticket.session
                channel.launcher = launcher
                channel.claude = launcher.claude
                channel.claudeStart = launcher.claude.flatMap { facts.facts($0)?.start } ?? 0
                channel.build = IntegrationJSON.int((message["client"] as? [String: Any])?["build"]) ?? 0
                channel.channelID = "ch-" + IntegrationRandom.hex(8)
                answer(channel, id, ["protocol": 1, "app": config.appVersion, "channel": channel.channelID, "capabilities": capabilities])
                IntegrationTrace.log("adapter of session \(ticket.session) connected")
                notifyChange()
            }
        default:
            refuse(channel, id, IntegrationError("unauthorized"))
            closeChannel(channel)
        }
    }

    private func launchState(_ message: [String: Any], id: Int, on channel: BrokerChannel) {
        guard let running = IntegrationJSON.bool(message["running"]) else { refuse(channel, id, IntegrationError("bad-request")); return }
        let pid = IntegrationJSON.int(message["pid"]).map { pid_t($0) }
        let sessionID = message["sessionId"] as? String
        if let pid, !facts.isDescendant(pid, of: channel.session) {
            IntegrationTrace.log("launch-state of session \(channel.session) names a process outside its tree")
            bye(channel, "protocol-error")
            return
        }
        let changed = channel.claude != pid || channel.running != running
        channel.running = running
        channel.claude = running ? pid : nil
        channel.sessionID = running ? sessionID : nil
        if changed {
            for other in channels.values where other.role == .adapter && other.launcher === channel { bye(other, "claude-restarted") }
        }
        answer(channel, id, [:])
        notifyChange()
    }

    // MARK: Calls

    /// What a call needs from the channel, read on the broker queue.
    struct CallContext {
        let channel: BrokerChannel
        let session: pid_t
        let claude: pid_t?
        let sessionID: String?
    }

    private func callContext(_ channel: BrokerChannel) -> CallContext {
        CallContext(channel: channel, session: channel.session, claude: channel.claude, sessionID: channel.launcher?.sessionID)
    }

    /// Check 1 and 2 on the broker queue: S is alive and Standard, its launcher channel is open, and its latest
    /// `launch-state` runs C; then the session ID of that state.
    private func channelCheck(_ channel: BrokerChannel) -> Result<String, IntegrationError> {
        guard !channel.closed, let launcher = channel.launcher, !launcher.closed, launchers[channel.session] === launcher,
              sessions.contains(where: { $0.pid == channel.session && $0.live && $0.standard }),
              launcher.running, let claude = channel.claude, launcher.claude == claude,
              facts.facts(claude)?.start == channel.claudeStart else { return .failure(IntegrationError("channel-stale")) }
        guard let sessionID = launcher.sessionID, ZeusPolicy.isSessionID(sessionID) else { return .failure(IntegrationError("try-again")) }
        return .success(sessionID)
    }

    private func startCalls(_ channel: BrokerChannel) {
        while channel.active < Self.maxCallsPerChannel, !channel.waiting.isEmpty {
            let call = channel.waiting.removeFirst()
            channel.active += 1
            let cancel = HTTPCancel()
            channel.cancels[call.id] = cancel
            work.async { [self] in
                let started = Date()
                let (result, project, connection) = perform(channel, tool: call.tool, arguments: call.arguments, cancel: cancel)
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                queue.async { [self] in
                    channel.active -= 1
                    channel.cancels[call.id] = nil
                    switch result {
                    case let .success(value): answer(channel, call.id, value)
                    case let .failure(error): refuse(channel, call.id, error)
                    }
                    let outcome: String
                    if case let .failure(error) = result { outcome = error.code } else { outcome = "ok" }
                    audit.record(op: "call", connection: connection, project: project, tool: call.tool, outcome: outcome, ms: ms)
                    startCalls(channel)
                    notifyChange()
                }
            }
        }
    }

    /// The checks of a call, in order (docs/integrations.md, "Per-call checks"). Runs on the work queue.
    private func perform(_ channel: BrokerChannel, tool: String, arguments: [String: Any],
                         cancel: HTTPCancel) -> (Result<[String: Any], IntegrationError>, String?, String?) {
        var project: String?
        var connectionID: String?
        func done(_ error: IntegrationError) -> (Result<[String: Any], IntegrationError>, String?, String?) {
            if let connectionID { connections.record(connectionID, error: error) }
            return (.failure(error), project, connectionID)
        }
        // 1, 2: the channel and the session.
        let sessionID: String
        switch queue.sync(execute: { channelCheck(channel) }) {
        case let .failure(error): return done(error)
        case let .success(value): sessionID = value
        }
        guard let claude = queue.sync(execute: { channel.claude }) else { return done(IntegrationError("channel-stale")) }
        // 3, 4: zeus and the policy of the chat.
        let answer: PolicyAnswer
        do { answer = try policy.session(sessionID, claudePID: claude, use: true) } catch let error as IntegrationError {
            return done(error)
        } catch { return done(IntegrationError("policy-unavailable")) }
        guard answer.eligible, let projectID = answer.projectID, let instance = answer.instance else {
            return done(.notEligible(reason: answer.reason ?? "not-eligible", message: answer.message ?? "Integrations are off for this chat."))
        }
        project = projectID
        if config.isProtected(projectID) {
            return done(.notEligible(reason: "client-names-protected", message: "Integrations are off for projects with Client names protection."))
        }
        // 5: the registry.
        let (state, body) = queue.sync { registry.read() }
        guard state == .ok, let body else { return done(IntegrationError("registry-error")) }
        // 6: a connection with a grant for this project and instance.
        guard let id = AtlassianBinding.connection(of: arguments), let connection = body.connection(id),
              let grant = connection.grant(project: projectID, instance: instance) else { return done(IntegrationError("no-connection")) }
        connectionID = connection.id
        // 7: the connection state.
        if connection.paused { return (.failure(IntegrationError("connection-paused")), project, connectionID) }
        let runtimeState = connections.state(connection, connecting: false).state
        if ["needs-sign-in", "provider-changed", "approval-needed"].contains(runtimeState) {
            return (.failure(IntegrationError(runtimeState).forProvider(connection.provider)), project, connectionID)
        }
        // 8: the capability of the tool.
        guard let capability = AtlassianBinding.tools[tool] ?? MicrosoftBinding.tools[tool], capabilities[capability] ?? 0 >= 1,
              (MicrosoftBinding.tools[tool] != nil) == (connection.provider == MicrosoftBinding.providerID),
              MicrosoftBinding.tools[tool] == nil || queue.sync(execute: { channel.build }) >= MicrosoftBinding.firstAdapterBuild
        else { return done(IntegrationError("unknown-tool")) }
        // 9, 10: the arguments and the pre-check.
        let output: [String: Any]
        do {
            if let left = connections.rateLimitLeft(connection.id) { throw IntegrationError.rateLimited(left, provider: connection.provider) }
            let retrievedAt = IntegrationTime.string()
            if MicrosoftBinding.tools[tool] != nil {
                output = try microsoftOutput(tool: tool, arguments: arguments, connection: connection, grant: grant, cancel: cancel)
            } else if tool == "confluence_get_page" {
                let request = try AtlassianBinding.confluencePageRequest(arguments)
                let pageID = try AtlassianBinding.pageID(request, grant: grant, siteURL: connection.siteURL)
                let value = try providerCall(connection, confluence: true, cancel: cancel) { client, token in
                    try client.confluencePage(cloudID: connection.cloudID, pageID: pageID, token: token, cancel: cancel)
                }
                guard case let .value(raw) = value, let page = raw as? [String: Any] else {
                    IntegrationTrace.log("page answer: \(IntegrationTrace.shape(value))")
                    throw IntegrationError("confluence-not-found")
                }
                output = try AtlassianBinding.pageOutput(page, pageID: pageID, grant: grant, connection: connection,
                                                         retrievedAt: retrievedAt)
            } else if tool == "confluence_search" {
                let request = try AtlassianBinding.confluenceSearchRequest(arguments)
                let spaces = try AtlassianBinding.precheck(request, grant: grant)
                let cql = AtlassianBinding.confluenceCQL(request, spaces: spaces)
                let value = try providerCall(connection, confluence: true, cancel: cancel) { client, token in
                    try client.confluenceSearch(cloudID: connection.cloudID, cql: cql, limit: request.maxResults, token: token, cancel: cancel)
                }
                guard case let .value(raw) = value, let result = raw as? [String: Any] else {
                    IntegrationTrace.log("confluence search answer: \(IntegrationTrace.shape(value))")
                    throw IntegrationError("provider-error")
                }
                output = try AtlassianBinding.searchPagesOutput(result, request: request, spaces: spaces, connection: connection,
                                                                retrievedAt: retrievedAt)
            } else if tool == "jira_get_issue" {
                let request = try AtlassianBinding.issueRequest(arguments)
                _ = try AtlassianBinding.precheck(request, grant: grant)
                // 11, 12: credentials and the provider call.
                let value = try providerCall(connection, cancel: cancel) { client, token in
                    try client.call(.getIssue, ["cloudId": connection.cloudID, "issueIdOrKey": request.key,
                                                "fields": AtlassianBinding.issueFields], token: token, cancel: cancel)
                }
                guard case let .value(raw) = value, let issue = raw as? [String: Any] else {
                    IntegrationTrace.log("issue answer: \(IntegrationTrace.shape(value))")
                    throw IntegrationError.notFound(request.key)
                }
                // 13: the result check.
                output = try AtlassianBinding.issueOutput(issue, request: request, grant: grant, connection: connection, retrievedAt: retrievedAt)
            } else {
                let request = try AtlassianBinding.searchRequest(arguments)
                let projects = try AtlassianBinding.precheck(request, grant: grant)
                let jql = AtlassianBinding.jql(request, projects: projects)
                let value = try providerCall(connection, cancel: cancel) { client, token in
                    try client.call(.search, ["cloudId": connection.cloudID, "jql": jql, "fields": AtlassianBinding.searchFields,
                                              "maxResults": request.maxResults], token: token, cancel: cancel)
                }
                guard case let .value(raw) = value, let result = raw as? [String: Any] else {
                    IntegrationTrace.log("search answer: \(IntegrationTrace.shape(value))")
                    throw IntegrationError("provider-error")
                }
                output = try AtlassianBinding.searchOutput(result, request: request, projects: projects, connection: connection,
                                                           retrievedAt: retrievedAt)
            }
        } catch let error as IntegrationError {
            if error.code == "provider-error" { IntegrationTrace.log("tool call ended provider-error") }
            return done(cancel.cancelled ? IntegrationError("cancelled") : error.forProvider(connection.provider))
        } catch {
            IntegrationTrace.log("tool call ended with an error that is not an integration error")
            return done(IntegrationError("provider-error"))
        }
        connections.setState(connection.id, "ready", checked: true)
        // 14: the checks again, before the answer.
        if cancel.cancelled { return done(IntegrationError("cancelled")) }
        let again: Result<String, IntegrationError> = queue.sync { channelCheck(channel) }
        guard case let .success(sameSession) = again, sameSession == sessionID else {
            return done(IntegrationError(channel.closed ? "cancelled" : "policy-changed"))
        }
        let (stateNow, bodyNow) = queue.sync { registry.read() }
        guard stateNow == .ok, let now = bodyNow?.connection(connection.id), now.revision == connection.revision, !now.paused else {
            return done(IntegrationError("policy-changed"))
        }
        if !answer.inputsUnchanged {
            guard let fresh = try? policy.session(sessionID, claudePID: claude, use: false), fresh.revision == answer.revision else {
                return done(IntegrationError("policy-changed"))
            }
        }
        // 15: the audit record follows in `startCalls`.
        return (.success(output), project, connectionID)
    }

    /// Credentials and the provider call with its limit of 30 seconds. A tool-level error is `not-found` for an issue.
    private func providerCall(_ connection: IntegrationConnection, confluence: Bool = false, cancel: HTTPCancel,
                              _ body: (AtlassianMCPClient, String) throws -> AtlassianMCPClient.ToolResult) throws -> AtlassianMCPClient.ToolResult {
        try connections.withAccess(connection, confluence: confluence) { client, token in
            if cancel.cancelled { throw IntegrationError("cancelled") }
            return try body(client, token)
        }
    }

    // MARK: Microsoft 365 calls

    /// The tools of Microsoft 365 after the checks 1 to 8 (docs/integrations.md, "The checks of a call"): the arguments, the
    /// pre-check against the grant, the Graph call, and the result check.
    private func microsoftOutput(tool: String, arguments: [String: Any], connection: IntegrationConnection, grant: IntegrationGrant,
                                 cancel: HTTPCancel) throws -> [String: Any] {
        func call<T>(_ body: @escaping (String) throws -> T) throws -> T {
            try connections.withGraph(connection, graph: graph) { token in
                if cancel.cancelled { throw IntegrationError("cancelled") }
                return try body(token)
            }
        }
        if tool == "sharepoint_search" {
            let request = try MicrosoftBinding.searchRequest(arguments)
            let scope = try MicrosoftBinding.scope(request, grant: grant)
            let body = MicrosoftBinding.searchBody(request, scope: scope)
            let answer = try call { try self.graph.search(body, token: $0, cancel: cancel) }
            let (output, dropped) = try MicrosoftBinding.searchOutput(answer, request: request, scope: scope, grant: grant)
            if dropped > 0 { IntegrationTrace.log("sharepoint search dropped \(dropped) hits outside the shared sites and folders") }
            return output
        }
        let request = try MicrosoftBinding.fileRequest(arguments)
        let shared = grant.sharepointSites + grant.oneDriveFolders
        let metadata: [String: Any]
        if let (drive, item) = MicrosoftBinding.split(itemID: request.file) {
            metadata = try call { try self.graph.item(drive: drive, id: item, token: $0, cancel: cancel) }
        } else {
            // A link: only one on a shared site or folder is looked up.
            guard request.file.lowercased().hasPrefix("https://"), MicrosoftBinding.addressParts(request.file) != nil else {
                throw IntegrationError.invalid("file", "must be a search ID or a link on a shared site or folder")
            }
            guard MicrosoftBinding.resource(holding: request.file, in: shared) != nil else { throw IntegrationError("out-of-grant") }
            metadata = try call { try self.graph.item(webURL: request.file, token: $0, cancel: cancel) }
        }
        guard let id = metadata["id"] as? String, let drive = (metadata["parentReference"] as? [String: Any])?["driveId"] as? String,
              MicrosoftBinding.isItemID(MicrosoftBinding.itemID(drive: drive, item: id)) else { throw IntegrationError("provider-error") }
        // The check before any content: the item's own address must lie in a shared site or folder.
        let checked = try MicrosoftBinding.checkedItem(metadata, drive: drive, id: id, grant: grant)
        guard let kind = MicrosoftBinding.fileKind(name: checked.name) else { throw IntegrationError("unsupported-file") }
        guard checked.size <= MicrosoftBinding.maxFileBytes else { throw IntegrationError("file-too-large") }
        let data = try call { try self.graph.content(drive: drive, id: id, asPDF: kind == "convert", token: $0, cancel: cancel) }
        let text = kind == "text" ? FileText.plain(data) : try FileText.pdf(data, command: config.pdfTextCommand)
        return MicrosoftBinding.fileOutput(url: checked.url, text: text)
    }

    // MARK: list_connections

    func list(_ context: CallContext) -> [String: Any] {
        func unavailable(_ reason: String, _ message: String) -> [String: Any] {
            audit.record(op: "list", outcome: reason)
            return ["available": false, "reason": reason, "message": message, "project": NSNull(), "connections": [Any]()]
        }
        let sessionID: String
        switch queue.sync(execute: { channelCheck(context.channel) }) {
        case let .failure(error): return unavailable(error.code, error.message)
        case let .success(value): sessionID = value
        }
        let answer: PolicyAnswer
        do { answer = try policy.session(sessionID, claudePID: context.claude ?? 0, use: false) } catch let error as IntegrationError {
            return unavailable(error.code, error.message)
        } catch { return unavailable("policy-unavailable", IntegrationError.message(for: "policy-unavailable")) }
        guard answer.eligible, let projectID = answer.projectID, let instance = answer.instance else {
            return unavailable(answer.reason ?? "not-eligible", answer.message ?? "Integrations are off for this chat.")
        }
        if config.isProtected(projectID) {
            return unavailable("client-names-protected", "Integrations are off for projects with Client names protection.")
        }
        let (state, body) = queue.sync { registry.read() }
        guard state == .ok, let body else { return unavailable("registry-error", IntegrationError.message(for: "registry-error")) }
        let attempts = signIns.connecting
        let jiraTools = capabilities["jira.read"] ?? 0 >= 1 ? ["jira_get_issue", "jira_search"] : []
        let build = queue.sync { context.channel.build }
        let microsoftOn = capabilities["sharepoint.read"] ?? 0 >= 1 && build >= MicrosoftBinding.firstAdapterBuild
        let rows: [[String: Any]] = body.connections.compactMap { connection in
            guard let grant = connection.grant(project: projectID, instance: instance) else { return nil }
            if connection.provider == MicrosoftBinding.providerID {
                // An adapter before the first Microsoft build, or a channel without sharepoint.read, never hears of Microsoft.
                guard microsoftOn else { return nil }
                return ["connection": connection.id, "provider": connection.provider, "displayName": connection.displayName,
                        "account": connection.accountName, "site": ["name": connection.siteName, "url": connection.siteURL],
                        "access": "read", "state": connections.state(connection, connecting: attempts.contains(connection.id)).state,
                        "tools": MicrosoftBinding.toolNames, "jiraProjects": [Any](),
                        "sharepointSites": grant.sharepointSites.map(\.summary), "oneDriveFolders": grant.oneDriveFolders.map(\.summary)]
            }
            // Confluence tools are listed only for a connection that holds the Confluence scopes; the others need one Reconnect.
            let confluenceReady = capabilities["confluence.read"] ?? 0 >= 1 && AtlassianBinding.hasConfluenceScopes(connection.grantedScopes)
            let tools = jiraTools + (confluenceReady ? ["confluence_get_page", "confluence_search"] : [])
            return ["connection": connection.id, "provider": connection.provider, "displayName": connection.displayName,
                    "account": connection.accountName, "site": ["name": connection.siteName, "url": connection.siteURL],
                    "access": "read", "state": connections.state(connection, connecting: attempts.contains(connection.id)).state,
                    "tools": tools, "jiraProjects": grant.jiraProjects.map { ["key": $0.key, "name": $0.name] },
                    "confluenceSpaces": grant.confluenceSpaces.map { ["key": $0.key, "name": $0.name] },
                    "needsReconnect": capabilities["confluence.read"] ?? 0 >= 1 && !confluenceReady]
        }
        audit.record(op: "list", project: projectID, outcome: "ok")
        return ["available": true, "reason": NSNull(), "message": NSNull(),
                "project": ["id": projectID, "name": answer.projectName as Any? ?? NSNull()], "connections": rows]
    }

    // MARK: Tabs

    /// What the page shows for one tab (`thisTab`), before the task check.
    func tabState(session pid: pid_t) -> (state: String, detail: String?) {
        queue.sync {
            if startFailed { return ("broker-error", nil) }
            guard let launcher = launchers[pid], !launcher.closed else { return ("new-tab-needed", nil) }
            if let state = launcher.adapterState, state != "added" { return (state, launcher.adapterDetail) }
            let adapterOn = channels.values.contains { $0.role == .adapter && $0.launcher === launcher && !$0.closed
                && launcher.running && $0.claude == launcher.claude }
            if adapterOn { return ("on", nil) }
            if tickets.pending(session: pid) != nil { return ("starting", nil) }
            return ("new-tab-needed", nil)
        }
    }

    /// Sign-in attempts (`IntegrationService`).
    let signIns = SignInAttempts()
}

/// The sign-in attempts in progress, one per provider.
final class SignInAttempts {
    private let lock = NSLock()
    private var attempts: [String: SignInAttempt] = [:]

    func start(_ attempt: SignInAttempt) -> SignInAttempt? {
        lock.lock()
        defer { lock.unlock() }
        let older = attempts[attempt.provider]
        attempts[attempt.provider] = attempt
        return older
    }

    func end(_ attempt: SignInAttempt) {
        lock.lock()
        if attempts[attempt.provider] === attempt { attempts[attempt.provider] = nil }
        lock.unlock()
    }

    func find(_ id: String) -> SignInAttempt? {
        lock.lock()
        defer { lock.unlock() }
        return attempts.values.first { $0.id == id }
    }

    var all: [SignInAttempt] {
        lock.lock()
        defer { lock.unlock() }
        return Array(attempts.values)
    }

    /// The connections that a reconnect runs for.
    var connecting: Set<String> { Set(all.compactMap(\.connection)) }
}

final class SignInAttempt {
    let id = IntegrationIDs.newAttempt()
    let provider: String
    let connection: String?
    private let lock = NSLock()
    private var _phase = "browser"
    private var _cancelled = false
    var listener: LoopbackListener?
    /// The sites of `choose-site`, and the answer of the page.
    var sites: [[String: Any]] = []
    let siteChosen = DispatchSemaphore(value: 0)
    var chosenSite: String?

    init(provider: String, connection: String?) {
        self.provider = provider
        self.connection = connection
    }

    var phase: String {
        get { lock.lock(); defer { lock.unlock() }; return _phase }
        set { lock.lock(); _phase = newValue; lock.unlock() }
    }

    var cancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        lock.unlock()
        listener?.cancel()
        siteChosen.signal()
    }
}
