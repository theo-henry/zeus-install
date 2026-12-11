import Darwin
import Foundation

// Unit test of the integrations broker (app/Sources/Zeus/Integrations, docs/integrations.md), built by
// app/test/integrations/run.sh unit without the app: the registry and its MAC, grants, caller authentication against fake
// process tables, tickets, the sign-in checks, the JQL builder, ADF to text, the output bounds, and the error mapping.

var failures = 0
func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("  PASS \(name)") } else { print("  FAIL \(name)"); failures += 1 }
}

func throwsCode(_ code: String, _ body: () throws -> Void) -> Bool {
    do { try body(); return false } catch let error as IntegrationError { return error.code == code } catch { return false }
}

let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("zeus-int-unit-\(getpid())").path
try? FileManager.default.removeItem(atPath: work)
try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: work) }

func connection(_ id: String = "c-0123456789abcdef", grants: [IntegrationGrant] = []) -> IntegrationConnection {
    IntegrationConnection(id: id, provider: "atlassian", displayName: "Acme Jira", issuer: "https://auth.example",
                          resource: "https://mcp.atlassian.com/v2/mcp", accountID: "acct-a", accountName: "Test User A",
                          accountEmail: "a@standin.test", cloudID: "cloud-1", siteURL: "https://alpha.standin.test", siteName: "alpha",
                          grantedScopes: AtlassianBinding.readScopes, createdAt: "2026-12-05T09:00:00Z", grants: grants)
}

let alpha = JiraProjectRef(id: "10001", key: "ALPHA", name: "Alpha")
let bravo = JiraProjectRef(id: "10002", key: "BRAVO", name: "Bravo")
let grantA = IntegrationGrant(project: "acme", instance: "p-0000000000000001", jiraProjects: [alpha], grantedAt: "2026-12-05T09:05:00Z")

// MARK: Registry

print("registry")
do {
    let keys = MemoryIntegrationKeys()
    let path = work + "/registry.json"
    let store = IntegrationRegistryStore(path: path, keys: keys)
    let (empty, emptyBody) = store.read()
    check("no file and no key item is an empty registry", empty == .ok && emptyBody == RegistryBody.empty)
    var body = emptyBody!
    body.connections = [connection(grants: [grantA])]
    let written = try store.write(body)
    check("a write adds 1 to the revision and keeps it in the key item", written.revision == 1 && keys.registryKey?.revision == 1)
    let (state, read) = store.read()
    check("the registry reads back with a valid MAC", state == .ok && read == written)
    var oversized = written
    oversized.connections[0].grants[0].confluenceSpaces = Array(repeating: ConfluenceSpaceRef(id: "65538", key: "OPS", name: "Operations"), count: 51)
    check("the approved 50-space limit rejects a write without changing the saved registry",
          throwsCode("invalid-arguments") { _ = try store.write(oversized) } && store.read().1 == written && keys.registryKey?.revision == 1)
    let text = try String(contentsOfFile: path, encoding: .utf8)
    check("the registry holds no token", !text.contains("refresh") && !text.contains("token"))
    var info = stat()
    stat(path, &info)
    check("the registry file has mode 0600", info.st_mode & 0o777 == 0o600)

    // A grant that a chat process writes into the file: the MAC no longer matches.
    let tampered = text.replacingOccurrences(of: "\"ALPHA\"", with: "\"BRAVO\"")
    try tampered.write(toFile: path, atomically: true, encoding: .utf8)
    check("a changed file is damaged", store.read().0 == .damaged)

    // An older copy with a valid MAC, put back after a grant was removed.
    let old = try Data(contentsOf: URL(fileURLWithPath: path))
    _ = old
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    let copy = try Data(contentsOf: URL(fileURLWithPath: path))
    var next = store.read().1!
    next.connections[0].grants = []
    try store.write(next)
    try copy.write(to: URL(fileURLWithPath: path))
    check("a put-back older copy is damaged", store.read().0 == .damaged)

    // A stop between the file write and the Keychain write: the file is newer than the item and is accepted.
    let fresh = IntegrationRegistryStore(path: work + "/registry2.json", keys: MemoryIntegrationKeys())
    try fresh.write(RegistryBody.empty)
    let keys2 = MemoryIntegrationKeys()
    let store2 = IntegrationRegistryStore(path: work + "/registry3.json", keys: keys2)
    try store2.write(RegistryBody.empty)
    try store2.write(RegistryBody(revision: 1, connections: [connection()]))
    keys2.registryKey?.revision = 1
    let (stopState, stopBody) = store2.read()
    check("a file one revision ahead of the key item is accepted", stopState == .ok && stopBody?.revision == 2 && keys2.registryKey?.revision == 2)

    // No key item for a file.
    keys2.registryKey = nil
    check("a file without a key item is damaged", store2.read().0 == .damaged)

    // A locked Keychain.
    let keys3 = MemoryIntegrationKeys()
    let store3 = IntegrationRegistryStore(path: work + "/registry4.json", keys: keys3)
    try store3.write(RegistryBody.empty)
    keys3.locked = true
    check("a locked Keychain is keychain-unavailable, never damaged", store3.read().0 == .keychainUnavailable)
    keys3.locked = false

    // A newer format.
    try #"{"version": 2, "body": {}, "mac": "x"}"#.write(toFile: work + "/registry4.json", atomically: true, encoding: .utf8)
    check("a newer version is newer", store3.read().0 == .newer)
    try "not json".write(toFile: work + "/registry4.json", atomically: true, encoding: .utf8)
    check("a file that is not JSON is damaged", store3.read().0 == .damaged)
    try #"{"version": 1, "body": {"revision": 1, "connections": []}}"#.write(toFile: work + "/registry4.json", atomically: true, encoding: .utf8)
    check("a file without a MAC is damaged", store3.read().0 == .damaged)
    try store3.reset()
    check("a reset gives an empty registry", store3.read().0 == .ok && keys3.registryKey == nil)

    // A key item that this build can not read (a newer format, or a revision at the end of the range), without a file.
    final class StoredKeys: RegistryKeyStore {
        var data: Data?
        func readRegistryKey() throws -> RegistryKeyItem? { try data.map { try RegistryKeyItem(stored: $0) } }
        func writeRegistryKey(_ item: RegistryKeyItem) throws { data = item.data }
        func deleteRegistryKey() throws { data = nil }
    }
    let key = Data(repeating: 7, count: 32).base64EncodedString()
    for (name, item) in [("a newer key item", #"{"version": 2, "key": "\#(key)", "revision": 3}"#),
                         ("a key item at the largest revision", #"{"version": 1, "key": "\#(key)", "revision": \#(Int.max)}"#)] {
        let stored = StoredKeys()
        stored.data = Data(item.utf8)
        let store5 = IntegrationRegistryStore(path: work + "/registry5.json", keys: stored)
        check("\(name) without a file is damaged", store5.read().0 == .damaged)
        check("\(name): a write does not crash and changes nothing", (try? store5.write(RegistryBody.empty)) == nil
              && !FileManager.default.fileExists(atPath: work + "/registry5.json") && stored.data == Data(item.utf8))
        try #"{"version": 2, "body": {}, "mac": "x"}"#.write(toFile: work + "/registry5.json", atomically: true, encoding: .utf8)
        check("\(name) with a file of a newer version is newer, never damaged", store5.read().0 == .newer)
        try #"{"version": 1, "body": {"revision": 1, "connections": []}, "mac": "x"}"#.write(toFile: work + "/registry5.json", atomically: true, encoding: .utf8)
        check("\(name) with a version 1 file is damaged", store5.read().0 == .damaged)
        unlink(work + "/registry5.json")
        try stored.deleteRegistryKey()
        check("\(name): after a reset, the registry works again", store5.read().0 == .ok && (try? store5.write(RegistryBody.empty))?.revision == 1)
        unlink(work + "/registry5.json")
    }
} catch {
    print("  FAIL registry: \(error)")
    failures += 1
}

// MARK: Grants

print("grants")
// The approved Confluence plan keeps existing Jira grants readable and adds at most 50 shared spaces.
let space = ConfluenceSpaceRef(id: "65538", key: "OPS", name: "Operations")
let both = IntegrationGrant(project: "acme", instance: "p-0000000000000001", jiraProjects: [alpha],
                            confluenceSpaces: [space], grantedAt: "2026-12-05T09:05:00Z")
check("a Confluence space survives a grant round trip", IntegrationGrant(json: both.json) == both)
let legacyGrant: [String: Any] = ["project": "acme", "instance": "p-0000000000000001",
    "jiraProjects": [["id": "10001", "key": "ALPHA", "name": "Alpha"]], "grantedAt": "2026-12-05T09:05:00Z"]
check("the approved version-1 Jira grant remains intact with no Confluence spaces", IntegrationGrant(json: legacyGrant) == grantA)
var oversizedGrant = both.json
oversizedGrant["confluenceSpaces"] = Array(repeating: space.json, count: 51)
check("a grant with more than 50 Confluence spaces is refused", IntegrationGrant(json: oversizedGrant) == nil)
var malformedGrant = both.json
malformedGrant["confluenceSpaces"] = ["not a space"]
check("a malformed Confluence space is refused", IntegrationGrant(json: malformedGrant) == nil)
check("a new Zeus project is an increase", IntegrationGrants.change(current: nil, to: ["10001"]) == .increase(added: ["10001"]))
check("a new Jira project is an increase", IntegrationGrants.change(current: grantA, to: ["10001", "10002"]) == .increase(added: ["10002"]))
check("a removal only is a decrease", IntegrationGrants.change(current: IntegrationGrant(project: "acme", instance: "p-1",
    jiraProjects: [alpha, bravo], grantedAt: ""), to: ["10001"]) == .decrease)
check("an empty list removes the grant (decrease)", IntegrationGrants.change(current: grantA, to: []) == .decrease)
check("a swap is an increase", IntegrationGrants.change(current: grantA, to: ["10002"]) == .increase(added: ["10002"]))
check("the same list is no change", IntegrationGrants.change(current: grantA, to: ["10001"]) == IntegrationGrants.Change.none)
let withGrant = connection(grants: [grantA])
check("a grant applies only with the same instance", withGrant.grant(project: "acme", instance: "p-0000000000000001") != nil
    && withGrant.grant(project: "acme", instance: "p-ffffffffffffffff") == nil)

// Registry edits need no provider or sign-in, so these run on a broker that is never started and has nothing to clean up.
let grantBroker = IntegrationBroker(
    config: IntegrationConfig(folder: work + "/grant-edits", workspace: work, commandEnvironment: { [:] }, euProfileFile: { nil },
                              appVersion: "test", testAtlassianURL: nil, testProviders: ["atlassian"],
                              followBrowser: true, isProtected: { _ in false }, openBrowser: { _ in }),
    keychain: MemoryIntegrationKeys(), runner: runner)
try FileManager.default.createDirectory(atPath: work + "/grant-edits", withIntermediateDirectories: true)
let grantConnection = "c-0123456789abcdef"
try grantBroker.modify { body in body.connections.append(connection(grantConnection, grants: [both])) }
try grantBroker.setGrant(connection: grantConnection, project: "acme", instance: nil, jiraProjects: [])
let keptSpaces = grantBroker.readRegistry().1?.connection(grantConnection)?.grants.first
check("a Jira-only removal preserves Confluence access for the same project instance",
      keptSpaces?.jiraProjects == [] && keptSpaces?.confluenceSpaces == [space])
try grantBroker.setGrant(connection: grantConnection, project: "acme", instance: "p-replaced", jiraProjects: [bravo])
let replaced = grantBroker.readRegistry().1?.connection(grantConnection)?.grants.first
check("a replacement project does not inherit Confluence access",
      replaced?.instance == "p-replaced" && replaced?.jiraProjects == [bravo] && replaced?.confluenceSpaces == [])

// MARK: Caller authentication

print("caller authentication")
/// A class, so that the broker sees each change of the table.
final class FakeFacts: ProcessFactsSource {
    var table: [pid_t: PeerFacts]
    init(table: [pid_t: PeerFacts]) { self.table = table }
    func facts(_ pid: pid_t) -> PeerFacts? { table[pid] }
}

let node = "/Users/x/.local/node/bin/node"
func process(_ pid: pid_t, _ parent: pid_t, _ executable: String = node, _ arguments: [String] = [], start: Int64 = 1) -> PeerFacts {
    PeerFacts(pid: pid, parent: parent, start: start, executable: executable, arguments: arguments)
}

// Tab 1: zeus 100 (launcher) -> update launcher 101, server 102, pty-helper 110 -> claude 111 -> adapter 112, bash 113 ->
// python 114, node 115 -> node 116 -> node 117. Tab 2: zeus 200 -> pty-helper 210 -> claude 211 -> adapter 212.
var table: [pid_t: PeerFacts] = [
    100: process(100, 1, node, [node, "/Users/x/.local/lib/zeus/dist/zeus.mjs"]),
    101: process(101, 100, node, [node, "/Users/x/.claude/plugins/zeus-editor/dist/zeus.mjs", "--no-open"]),
    102: process(102, 100, node, [node, "/Users/x/.claude/plugins/zeus-editor/dist/cli.js", "server"]),
    103: process(103, 100, "/usr/bin/python3", ["python3", "/x/dist/zeus.mjs"]),
    110: process(110, 100, "/usr/bin/python3", ["python3", "pty-helper.py"]),
    111: process(111, 110, "/Users/x/.local/bin/claude", ["claude"]),
    112: process(112, 111, node, [node, "/x/dist/integrations-mcp.mjs"]),
    113: process(113, 111, "/bin/bash", ["bash"]),
    114: process(114, 113, "/usr/bin/python3", ["python3"]),
    115: process(115, 113, node, [node, "x.js"]),
    116: process(116, 115, node, [node]),
    117: process(117, 116, node, [node]),
    200: process(200, 1, node, [node, "/Users/x/.local/lib/zeus/dist/zeus.mjs"]),
    210: process(210, 200, "/usr/bin/python3", ["python3", "pty-helper.py"]),
    211: process(211, 210, "/Users/x/.local/bin/claude", ["claude"]),
    212: process(212, 211, node, [node, "/x/dist/integrations-mcp.mjs"]),
]
let facts = FakeFacts(table: table)
let sessions = [BrokerSession(pid: 100, live: true, standard: true, launchID: "aaa"),
                BrokerSession(pid: 200, live: true, standard: true, launchID: "bbb"),
                BrokerSession(pid: 300, live: true, standard: false, launchID: "ccc")]
table[300] = process(300, 1)
facts.table = table

check("the session process is a launcher", CallerRules.launcher(peer: table[100]!, launch: "aaa", sessions: sessions, facts: facts) == .accepted(session: 100))
check("the update launcher (direct child, dist/zeus.mjs) is a launcher",
      CallerRules.launcher(peer: table[101]!, launch: "aaa", sessions: sessions, facts: facts) == .accepted(session: 100))
check("the Zeus Editor server child is refused", CallerRules.launcher(peer: table[102]!, launch: "aaa", sessions: sessions, facts: facts) == .refused)
check("a child with another executable is refused", CallerRules.launcher(peer: table[103]!, launch: nil, sessions: sessions, facts: facts) == .refused)
check("Claude Code is refused as a launcher", CallerRules.launcher(peer: table[111]!, launch: nil, sessions: sessions, facts: facts) == .refused)
check("an EU session is refused as a launcher", CallerRules.launcher(peer: table[300]!, launch: "ccc", sessions: sessions, facts: facts) == .refused)
check("another launch ID is refused", CallerRules.launcher(peer: table[100]!, launch: "zzz", sessions: sessions, facts: facts) == .wrongLaunch)
check("an ended session is refused", CallerRules.launcher(peer: table[100]!, launch: "aaa",
      sessions: [BrokerSession(pid: 100, live: false, standard: true, launchID: "aaa")], facts: facts) == .refused)

func adapter(_ peer: pid_t, session: pid_t = 100, claude: pid_t? = 111, running: Bool = true) -> CallerRules.AdapterDecision {
    CallerRules.adapter(peer: table[peer]!, session: session, claude: claude, running: running, launcherExecutable: node, facts: facts)
}
check("the adapter under this tab's Claude Code is accepted", adapter(112) == .accepted)
check("a node process 2 levels under Claude Code is accepted", adapter(115) == .accepted)
check("a node process 3 levels under Claude Code is refused", adapter(116) == .unauthorized && adapter(117) == .unauthorized)
check("a Claude Code child with another executable is refused", adapter(114) == .unauthorized && adapter(113) == .unauthorized)
check("a peer in another tab's tree is refused", adapter(212) == .unauthorized)
check("a launch without Claude Code is try-again", adapter(112, claude: nil) == .tryAgain && adapter(112, running: false) == .tryAgain)
check("a Claude Code pid outside the session is try-again", adapter(212, claude: 211) == .tryAgain)

// MARK: Tickets

print("tickets")
let book = TicketBook()
var clock = Date(timeIntervalSince1970: 1_800_000_000)
book.now = { clock }
let first = book.issue(session: 100, channel: "1")
check("a ticket has the form t- and 43 base64url characters", TicketBook.isWellFormed(first.value)
      && first.value.range(of: "^t-[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil)
check("a new ticket is valid", book.valid(first.value) != nil)
let second = book.issue(session: 100, channel: "1")
check("a new ticket of the session replaces the older one", book.valid(first.value) == nil && book.valid(second.value) != nil)
let other = book.issue(session: 200, channel: "2")
check("a ticket of another session stays valid", book.valid(second.value) != nil && book.valid(other.value) != nil)
book.redeem(second.value)
check("a ticket is valid for one redeem", book.valid(second.value) == nil)
let third = book.issue(session: 100, channel: "1")
clock = clock.addingTimeInterval(61)
check("a 61-second-old ticket is refused", book.valid(third.value) == nil)
check("an unknown ticket is refused", book.valid("t-" + String(repeating: "A", count: 43)) == nil)

// MARK: Broker over its socket, with fake processes

print("broker socket")
final class FakeRunner: PolicyCommandRunner {
    var eligible = true
    var hasCommand = true
    func run(_ arguments: [String], timeout: TimeInterval) -> (code: Int32, output: Data)? {
        if arguments.first == "version" {
            let commands = hasCommand ? ["version", "integrations policy"] : ["version"]
            return (0, try! JSONSerialization.data(withJSONObject: ["format": 1, "commands": commands]))
        }
        let answer: [String: Any] = ["status": "ok", "format": 1, "eligible": eligible, "reason": eligible ? NSNull() : "no-project",
                                     "message": eligible ? NSNull() : "Choose a project for this chat first.",
                                     "blocked_by": eligible ? [] : ["no-project"],
                                     "project": eligible ? ["id": "acme", "name": "Acme", "instance": "p-0000000000000001"] : NSNull(),
                                     "revision": "sha256:1", "inputs": [] as [Any]]
        return (0, try! JSONSerialization.data(withJSONObject: answer))
    }
}

let folder = work + "/int"
let config = IntegrationConfig(folder: folder, workspace: work, commandEnvironment: { [:] }, euProfileFile: { nil }, appVersion: "test",
                               testAtlassianURL: URL(string: "http://127.0.0.1:9"), testProviders: ["atlassian"], followBrowser: true,
                               isProtected: { _ in false }, openBrowser: { _ in })
let runner = FakeRunner()
let broker = IntegrationBroker(config: config, keychain: MemoryIntegrationKeys(), facts: facts, runner: runner)
var nextPeers: [pid_t] = []
let peerLock = NSLock()
broker.peerPID = { _ in
    peerLock.lock()
    defer { peerLock.unlock() }
    return nextPeers.isEmpty ? nil : nextPeers.removeFirst()
}
check("the broker starts", broker.start())
var socketInfo = stat()
lstat(broker.socketPath ?? "", &socketInfo)
check("the socket has mode 0600", socketInfo.st_mode & 0o777 == 0o600)
broker.updateSessions(sessions)

final class Client {
    let fd: Int32
    var buffer = Data()
    init?(path: String) {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes); $0[bytes.count] = 0 }
        let ok = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if ok != 0 { return nil }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    deinit { close(fd) }
    func send(_ object: [String: Any]) {
        var data = try! JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        data.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
    }
    /// The next line, or nil when the broker closed the connection.
    func next() -> [String: Any]? {
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex ..< end]
                buffer.removeSubrange(buffer.startIndex ... end)
                return try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[0 ..< count])
        }
    }
    func request(_ object: [String: Any]) -> [String: Any]? {
        send(object)
        return next()
    }
}

func errorCode(_ answer: [String: Any]?) -> String? { (answer?["error"] as? [String: Any])?["code"] as? String }

func peer(_ pid: pid_t) { peerLock.lock(); nextPeers = [pid]; peerLock.unlock() }

if let path = broker.socketPath {
    let second = IntegrationBroker(config: config, keychain: MemoryIntegrationKeys(), facts: facts, runner: runner)
    check("a second broker on the same socket path does not start", !second.start() && second.startFailed && second.socketPath == nil)
    check("the first broker still serves while the second one runs",
          errorCode(Client(path: path)?.request(["id": 1, "op": "list"])) == "unauthorized")
    second.stop()
    check("the first broker still serves after the second one stops",
          errorCode(Client(path: path)?.request(["id": 1, "op": "list"])) == "unauthorized")

    let stranger = Client(path: path)!
    check("a first message other than hello is unauthorized", errorCode(stranger.request(["id": 1, "op": "list"])) == "unauthorized"
          && stranger.next() == nil)

    peer(102)
    let server = Client(path: path)!
    check("the Zeus Editor server cannot say hello as a launcher",
          errorCode(server.request(["id": 1, "op": "hello", "protocol": 1, "role": "launcher", "launch": "aaa"])) == "unauthorized")

    peer(100)
    let old = Client(path: path)!
    check("another protocol is refused", errorCode(old.request(["id": 1, "op": "hello", "protocol": 2, "role": "launcher"])) == "unsupported-protocol")

    peer(100)
    let launcher = Client(path: path)!
    let hello = launcher.request(["id": 1, "op": "hello", "protocol": 1, "role": "launcher", "launch": "aaa", "client": ["name": "zeus", "build": 1]])
    check("the launcher hello gives the capabilities", hello?["ok"] as? Bool == true
          && ((hello?["result"] as? [String: Any])?["capabilities"] as? [String: Int]) == ["jira.read": 1, "confluence.read": 1])
    let ticketAnswer = launcher.request(["id": 2, "op": "adapter-ticket"])
    let ticket = (ticketAnswer?["result"] as? [String: Any])?["ticket"] as? String ?? ""
    check("the launcher gets a ticket", TicketBook.isWellFormed(ticket))

    peer(112)
    let early = Client(path: path)!
    check("an adapter before launch-state gets try-again",
          errorCode(early.request(["id": 1, "op": "hello", "protocol": 1, "role": "adapter", "ticket": ticket])) == "try-again")
    check("launch-state is accepted", launcher.request(["id": 3, "op": "launch-state", "running": true, "pid": 111,
                                                        "sessionId": "1f0c2a9e-5d1b-4c8e-9a7f-2b3c4d5e6f70"])?["ok"] as? Bool == true)

    peer(212)
    let foreign = Client(path: path)!
    check("a process of another tab cannot spend the ticket",
          errorCode(foreign.request(["id": 1, "op": "hello", "protocol": 1, "role": "adapter", "ticket": ticket])) == "unauthorized")
    peer(114)
    let child = Client(path: path)!
    check("a Claude Code child with another executable cannot spend the ticket",
          errorCode(child.request(["id": 1, "op": "hello", "protocol": 1, "role": "adapter", "ticket": ticket])) == "unauthorized")

    peer(112)
    let adapterClient = Client(path: path)!
    let adapterHello = adapterClient.request(["id": 1, "op": "hello", "protocol": 1, "role": "adapter", "ticket": ticket])
    let channel = (adapterHello?["result"] as? [String: Any])?["channel"] as? String ?? ""
    check("the adapter redeems the ticket", channel.range(of: "^ch-[0-9a-f]{16}$", options: .regularExpression) != nil)
    peer(112)
    let again = Client(path: path)!
    check("a ticket works once", errorCode(again.request(["id": 1, "op": "hello", "protocol": 1, "role": "adapter", "ticket": ticket])) == "unauthorized")

    let listed = adapterClient.request(["id": 2, "op": "list"])?["result"] as? [String: Any]
    check("list answers for an eligible chat", listed?["available"] as? Bool == true
          && (listed?["project"] as? [String: Any])?["id"] as? String == "acme")
    check("an unknown op is bad-request", errorCode(adapterClient.request(["id": 3, "op": "write"])) == "bad-request")
    check("a write tool is unknown-tool", errorCode(adapterClient.request(["id": 4, "op": "call", "tool": "addCommentToJiraIssue",
                                                                          "arguments": [:] as [String: Any]])) == "unknown-tool")
    check("a call with no grant is no-connection", errorCode(adapterClient.request(["id": 5, "op": "call", "tool": "jira_get_issue",
          "arguments": ["connection": "c-0123456789abcdef", "issue": "ALPHA-1"]])) == "no-connection")
    runner.eligible = false
    let blocked = adapterClient.request(["id": 6, "op": "list"])?["result"] as? [String: Any]
    check("list of a chat that is not eligible has the zeus reason", blocked?["available"] as? Bool == false
          && blocked?["reason"] as? String == "no-project" && (blocked?["connections"] as? [Any])?.isEmpty == true)
    let notEligible = adapterClient.request(["id": 7, "op": "call", "tool": "jira_search", "arguments": ["connection": "c-0123456789abcdef"]])
    check("a call of a chat that is not eligible is not-eligible with the reason", errorCode(notEligible) == "not-eligible"
          && (notEligible?["error"] as? [String: Any])?["reason"] as? String == "no-project")
    runner.eligible = true

    // pid reuse: Claude Code's pid now belongs to a process with another start time.
    table[111] = process(111, 110, "/Users/x/.local/bin/claude", ["claude"], start: 99)
    facts.table = table
    let reused = adapterClient.request(["id": 8, "op": "list"])?["result"] as? [String: Any]
    check("a reused Claude Code pid makes the channel stale", reused?["reason"] as? String == "channel-stale")
    table[111] = process(111, 110, "/Users/x/.local/bin/claude", ["claude"])
    facts.table = table

    check("a launch-state pid outside the tree closes the channel",
          launcher.request(["id": 4, "op": "launch-state", "running": true, "pid": 211, "sessionId": "x"])?["event"] as? String == "bye"
          && launcher.next() == nil)
    check("the adapter channel of a closed launcher closes too", adapterClient.next()?["event"] as? String == "bye")
}
broker.stop()

if let path = broker.socketPath {
    let stale = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes); $0[bytes.count] = 0 }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    close(stale)
    check("a stale socket file stays after its process closes it", bound == 0 && FileManager.default.fileExists(atPath: path)
          && Client(path: path) == nil)
    let next = IntegrationBroker(config: config, keychain: MemoryIntegrationKeys(), facts: facts, runner: runner)
    check("a broker replaces a stale socket file", next.start()
          && errorCode(Client(path: path)?.request(["id": 1, "op": "list"])) == "unauthorized")
    next.stop()
    check("a broker removes its own socket file at stop", !FileManager.default.fileExists(atPath: path))
}

// MARK: Sign-in checks

print("sign-in checks")
let resource = URL(string: "https://mcp.atlassian.com/v2/mcp")!
let pin = HostPin(authorities: ["mcp.atlassian.com", "auth.atlassian.com"], allowLoopbackHTTP: false)
check("a resource mismatch is provider-changed", throwsCode("provider-changed") {
    _ = try IntegrationOAuth.authorizationServer(protectedResource: ["resource": "https://evil.example/v2/mcp",
        "authorization_servers": ["https://auth.atlassian.com"]], resource: resource, pin: pin)
})
check("an authorization server outside the pins is provider-changed", throwsCode("provider-changed") {
    _ = try IntegrationOAuth.authorizationServer(protectedResource: ["resource": resource.absoluteString,
        "authorization_servers": ["https://auth.evil.example"]], resource: resource, pin: pin)
})
let server = URL(string: "https://auth.atlassian.com")!
let goodMetadata: [String: Any] = ["issuer": "https://auth.atlassian.com", "authorization_endpoint": "https://auth.atlassian.com/authorize",
                                   "token_endpoint": "https://auth.atlassian.com/token", "registration_endpoint": "https://auth.atlassian.com/register",
                                   "code_challenge_methods_supported": ["S256"]]
check("valid metadata gives the endpoints", (try? IntegrationOAuth.endpoints(metadata: goodMetadata, server: server, pin: pin)) != nil)
var badIssuer = goodMetadata
badIssuer["issuer"] = "https://auth.evil.example"
check("an issuer mismatch is provider-changed", throwsCode("provider-changed") { _ = try IntegrationOAuth.endpoints(metadata: badIssuer, server: server, pin: pin) })
var plainHTTP = goodMetadata
plainHTTP["token_endpoint"] = "http://auth.atlassian.com/token"
check("an http endpoint is provider-changed", throwsCode("provider-changed") { _ = try IntegrationOAuth.endpoints(metadata: plainHTTP, server: server, pin: pin) })
var noS256 = goodMetadata
noS256["code_challenge_methods_supported"] = ["plain"]
check("metadata without S256 is provider-changed", throwsCode("provider-changed") { _ = try IntegrationOAuth.endpoints(metadata: noS256, server: server, pin: pin) })
let loopbackPin = HostPin(authorities: ["127.0.0.1:4100"], allowLoopbackHTTP: true)
check("the stand-in pin allows http only on its own origin", loopbackPin.allows(URL(string: "http://127.0.0.1:4100/token"))
      && !loopbackPin.allows(URL(string: "http://127.0.0.1:4101/token")) && !loopbackPin.allows(URL(string: "http://localhost:4100/token")))

var endpointsIss = try! IntegrationOAuth.endpoints(metadata: goodMetadata, server: server, pin: pin)
check("a callback with the right state and iss gives the code",
      (try? IntegrationOAuth.code(from: ["state": "s1", "code": "c1", "iss": "https://auth.atlassian.com"], state: "s1", endpoints: endpointsIss)) == "c1")
check("a callback iss mismatch is refused", throwsCode("provider-error") {
    _ = try IntegrationOAuth.code(from: ["state": "s1", "code": "c1", "iss": "https://evil.example"], state: "s1", endpoints: endpointsIss)
})
check("a wrong state is refused", throwsCode("provider-error") { _ = try IntegrationOAuth.code(from: ["state": "s2", "code": "c1"], state: "s1", endpoints: endpointsIss) })
check("access_denied is cancelled-in-browser", throwsCode("cancelled-in-browser") {
    _ = try IntegrationOAuth.code(from: ["state": "s1", "error": "access_denied"], state: "s1", endpoints: endpointsIss)
})
check("unauthorized_client is approval-needed", throwsCode("approval-needed") {
    _ = try IntegrationOAuth.code(from: ["state": "s1", "error": "unauthorized_client"], state: "s1", endpoints: endpointsIss)
})
var issRequired = goodMetadata
issRequired["authorization_response_iss_parameter_supported"] = true
endpointsIss = try! IntegrationOAuth.endpoints(metadata: issRequired, server: server, pin: pin)
check("a missing iss is refused when the server sends it", throwsCode("provider-error") {
    _ = try IntegrationOAuth.code(from: ["state": "s1", "code": "c1"], state: "s1", endpoints: endpointsIss)
})
check("a missing read scope is refused", !AtlassianBinding.hasReadScopes(["read:jira:agent-interface", "search:jira:agent-interface", "offline_access"])
      && !AtlassianBinding.hasReadScopes(["read:jira:agent-interface", "search:jira:agent-interface", "read:me", "offline_access"])
      && AtlassianBinding.hasReadScopes(AtlassianBinding.readScopes + ["write:jira-work"])
      && !AtlassianBinding.hasReadScopes(["read:jira-work", "read:jira-user", "offline_access"]))
let tracedShape = IntegrationTrace.shape(.value(["account_id": "SENTINEL-acct", "email": "x@standin.test", "sites": [["id": "SENTINEL-site"]],
                                                  "ALPHA-1": 1, "5b10ac8d82e05b22cc7d4ef5": 2]))
check("a traced tool answer shows lower-case field names, a count, and no value or data key",
      tracedShape == "object(5){?,?,account_id,email,sites}" && !tracedShape.contains("SENTINEL") && !tracedShape.contains("ALPHA")
      && !tracedShape.contains("5b10") && IntegrationTrace.shape(.value([["id": "SENTINEL"]])) == "list(1) of object(1){id}")
check("a one-field data envelope is removed once and nothing else is",
      (AtlassianMCPClient.unwrapEnvelope(["data": ["account_id": "x"]]) as? [String: Any])?["account_id"] as? String == "x"
      && (AtlassianMCPClient.unwrapEnvelope(["data": ["data": 1]]) as? [String: Any])?["data"] as? Int == 1
      && (AtlassianMCPClient.unwrapEnvelope(["data": 1, "other": 2]) as? [String: Any])?.count == 2
      && AtlassianMCPClient.unwrapEnvelope([["data": 1]]) is [Any])
check("the sites answer is a list or an object with a resources list (seen live), and nothing else",
      AtlassianBinding.siteList([["id": "a"]])?.count == 1 && AtlassianBinding.siteList(["resources": [["id": "a"], ["id": "b"]]])?.count == 2
      && AtlassianBinding.siteList(["resources": "x"]) == nil && AtlassianBinding.siteList(["sites": []]) == nil)
check("a project page is values, projects or a bare list, and nothing else",
      AtlassianBinding.projectList(["values": [["id": "1"]]])?.count == 1 && AtlassianBinding.projectList(["projects": [["id": "1"], ["id": "2"]]])?.count == 2
      && AtlassianBinding.projectList([["id": "1"]])?.count == 1 && AtlassianBinding.projectList(["items": []]) == nil)
check("a site item names its cloud id as cloudId (seen live) or id", AtlassianBinding.siteID(["cloudId": "c", "url": "u"]) == "c"
      && AtlassianBinding.siteID(["id": "i"]) == "i" && AtlassianBinding.siteID(["url": "u"]) == nil)
let grantedAlpha = JiraProjectRef(id: "10001", key: "ALPHA", name: "Alpha")
check("an issue belongs to a granted project by project id, by project key, or by its issue key when the project object names neither",
      AtlassianBinding.grantedProject(of: ["key": "ALPHA-1", "fields": ["project": ["id": "10001"]]], in: [grantedAlpha]) != nil
      && AtlassianBinding.grantedProject(of: ["key": "ALPHA-1", "fields": ["project": ["key": "alpha"]]], in: [grantedAlpha]) != nil
      && AtlassianBinding.grantedProject(of: ["key": "ALPHA-1", "fields": ["summary": "s"]], in: [grantedAlpha]) != nil
      && AtlassianBinding.grantedProject(of: ["key": "BRAVO-1", "fields": ["project": ["id": "10001"]]], in: [grantedAlpha]) == nil
      && AtlassianBinding.grantedProject(of: ["key": "BRAVO-1", "fields": [:]], in: [grantedAlpha]) == nil
      && AtlassianBinding.grantedProject(of: ["key": "ALPHA-1", "fields": ["project": ["id": "99999"]]], in: [grantedAlpha]) == nil)
let redirect = HTTPAnswer(status: 302, headers: ["location": "https://evil.example"], body: Data())
check("a 3xx answer to a token request is refused", throwsCode("provider-error") { _ = try IntegrationOAuth.tokens(redirect) })
check("a 3xx answer of the provider is provider-error", ProviderHTTP.error(redirect)?.code == "provider-error")
check("a token answer without a refresh token has none", (try? IntegrationOAuth.tokens(HTTPAnswer(status: 200, headers: [:],
      body: Data(#"{"access_token":"a","expires_in":60}"#.utf8))))?.refresh == nil)
check("invalid_grant is needs-sign-in", throwsCode("needs-sign-in") {
    _ = try IntegrationOAuth.tokens(HTTPAnswer(status: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8)))
})
let pkce = PKCE.make()
check("PKCE uses S256 of a 64-byte verifier", pkce.verifier.count == 86
      && pkce.challenge == Base64URL.encode(IntegrationCrypto.sha256(Data(pkce.verifier.utf8))))
check("the callback page path", IntegrationOAuth.wellKnown(URL(string: "https://mcp.atlassian.com/v2/mcp")!, "oauth-protected-resource")?.absoluteString
      == "https://mcp.atlassian.com/.well-known/oauth-protected-resource/v2/mcp")

// A fake HTTP client: discovery that answers with a redirect.
struct RedirectHTTP: IntegrationHTTPClient {
    func send(_ request: URLRequest, timeout: TimeInterval, cancel: HTTPCancel?) throws -> HTTPAnswer {
        HTTPAnswer(status: 307, headers: ["location": "https://evil.example/"], body: Data())
    }
}
check("discovery that gets a 3xx answer is refused", throwsCode("provider-error") {
    _ = try IntegrationOAuth.discover(resource: resource, pin: pin, http: RedirectHTTP())
})

// MARK: Refresh and sign-out

print("refresh and sign-out")
// A fake token endpoint that rotates the refresh token. `during` runs while the refresh waits for the answer.
final class RotatingTokenHTTP: IntegrationHTTPClient {
    var during: () -> Void = {}
    var revoked: [String] = []
    func send(_ request: URLRequest, timeout: TimeInterval, cancel: HTTPCancel?) throws -> HTTPAnswer {
        let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if request.url?.path == "/revoke" {
            revoked.append(form)
            return HTTPAnswer(status: 200, headers: [:], body: Data())
        }
        during()
        return HTTPAnswer(status: 200, headers: ["content-type": "application/json"],
                          body: Data(#"{"access_token":"access-2","refresh_token":"refresh-2","expires_in":3600}"#.utf8))
    }
}
func refreshSetup(_ http: RotatingTokenHTTP) -> (MemoryIntegrationKeys, ConnectionRuntimes, IntegrationConnection) {
    let keys = MemoryIntegrationKeys()
    let entry = connection()
    keys.secrets[entry.id] = ConnectionSecret(connection: entry.id, provider: entry.provider, issuer: entry.issuer, resource: entry.resource,
                                              clientID: "client-1", accountID: entry.accountID, cloudID: entry.cloudID,
                                              refreshToken: "refresh-1", savedAt: "2026-12-05T09:00:00Z")
    let runtimes = ConnectionRuntimes(http: http, secrets: keys, resource: resource, pin: pin)
    runtimes.remember(OAuthEndpoints(issuer: entry.issuer, authorization: URL(string: "https://auth.example/authorize")!,
                                     token: URL(string: "https://auth.example/token")!,
                                     registration: URL(string: "https://auth.example/register")!,
                                     revocation: URL(string: "https://auth.example/revoke")!, issParameterRequired: false))
    return (keys, runtimes, entry)
}
do {
    let http = RotatingTokenHTTP()
    let (keys, runtimes, entry) = refreshSetup(http)
    let token = try? runtimes.accessToken(entry).1
    check("a refresh stores the rotated refresh token in the Keychain item", token == "access-2"
          && keys.secrets[entry.id]?.refreshToken == "refresh-2" && http.revoked.isEmpty)
}
do {
    let http = RotatingTokenHTTP()
    let (keys, runtimes, entry) = refreshSetup(http)
    http.during = { _ = runtimes.remove(entry.id) }
    check("a sign-out during a refresh: the refresh gives needs-sign-in", throwsCode("needs-sign-in") { _ = try runtimes.accessToken(entry) })
    check("a sign-out during a refresh: no Keychain item comes back, and the rotated token is revoked",
          keys.secrets[entry.id] == nil && http.revoked.contains { $0.contains("token=refresh-2") })
}

// MARK: Tool shape

print("tool shape")
func schema(_ properties: [String], required: [String]) -> [String: Any] {
    ["type": "object", "properties": Dictionary(uniqueKeysWithValues: properties.map { ($0, ["type": "string"]) }), "required": required]
}
var tools: [[String: Any]] = [
    ["name": "atlassianUserInfo", "inputSchema": schema([], required: [])],
    ["name": "getAccessibleAtlassianResources", "inputSchema": schema([], required: [])],
    ["name": "executeRead", "inputSchema": schema(["cloudId", "name", "inputs"], required: ["name"])],
    ["name": "getJiraIssue", "inputSchema": schema(["cloudId", "issueIdOrKey", "fields"], required: ["cloudId", "issueIdOrKey"])],
    ["name": "searchJiraIssuesUsingJql", "inputSchema": schema(["cloudId", "jql", "fields", "maxResults"], required: ["cloudId", "jql"])],
    ["name": "getConfluenceContent", "inputSchema": schema(["cloudId", "contentId", "contentUrl", "detail", "content_format"], required: ["cloudId"])],
    ["name": "searchConfluence", "inputSchema": schema(["cloudId", "cql", "limit", "cursor"], required: ["cloudId", "cql"])],
]
check("the Jira and Confluence tools pass both shape checks", AtlassianBinding.toolShapeIsValid(tools) && AtlassianBinding.toolShapeIsValid(tools, confluence: true))
var missingConfluence = tools
missingConfluence.removeLast()
check("a missing Confluence search tool fails the Confluence shape check only, so Jira keeps working",
      !AtlassianBinding.toolShapeIsValid(missingConfluence, confluence: true) && AtlassianBinding.toolShapeIsValid(missingConfluence))
check("a Jira connection without the Confluence scopes still has its Jira scopes",
      AtlassianBinding.hasReadScopes(AtlassianBinding.jiraScopes) && !AtlassianBinding.hasConfluenceScopes(AtlassianBinding.jiraScopes)
      && AtlassianBinding.hasConfluenceScopes(AtlassianBinding.readScopes))
var missing = tools
missing.remove(at: 3)
var v1 = tools
v1[2] = ["name": "getVisibleJiraProjects", "inputSchema": schema(["cloudId", "action", "startAt", "maxResults"], required: ["cloudId"])]
check("the v1 project tool in place of executeRead fails the shape check", !AtlassianBinding.toolShapeIsValid(v1))
check("a missing tool fails the shape check", !AtlassianBinding.toolShapeIsValid(missing))
var extra = tools
extra[3] = ["name": "getJiraIssue", "inputSchema": schema(["cloudId", "issueIdOrKey", "fields", "expand"], required: ["cloudId", "expand"])]
check("an extra required argument fails the shape check", !AtlassianBinding.toolShapeIsValid(extra))

// MARK: Arguments and JQL

let confluenceQuery = try AtlassianBinding.confluenceSearchRequest([
    "connection": "c-0123456789abcdef", "text": "invoice \"urgent\"", "updatedSince": "2026-11-01", "maxResults": 20
])
check("the approved Confluence search quotes every value after the space filter",
      AtlassianBinding.confluenceCQL(confluenceQuery, spaces: [space]) ==
      "space in (\"OPS\") AND type = \"page\" AND text ~ \"invoice \\\"urgent\\\"\" AND lastmodified >= \"2026-11-01\" ORDER BY lastmodified DESC")
let opsSpace = ConfluenceSpaceRef(id: "65538", key: "OPS", name: "Operations")
let teamSpace = ConfluenceSpaceRef(id: "65539", key: "TEAM", name: "Team")
let spacesGrant = IntegrationGrant(project: "acme", instance: "p-0000000000000001", jiraProjects: [], confluenceSpaces: [opsSpace, teamSpace], grantedAt: "")
let searchAll = try AtlassianBinding.confluenceSearchRequest(["connection": "c-0123456789abcdef", "text": "invoice"])
let searchTeam = try AtlassianBinding.confluenceSearchRequest(["connection": "c-0123456789abcdef", "text": "invoice", "space": "team"])
let searchOther = try AtlassianBinding.confluenceSearchRequest(["connection": "c-0123456789abcdef", "text": "invoice", "space": "HR"])
check("a Confluence search without a space reads every granted space",
      (try? AtlassianBinding.precheck(searchAll, grant: spacesGrant)) == [opsSpace, teamSpace])
check("a Confluence search of one granted space reads only it, whatever the case of the key",
      (try? AtlassianBinding.precheck(searchTeam, grant: spacesGrant)) == [teamSpace]
      && AtlassianBinding.confluenceCQL(searchTeam, spaces: [teamSpace]).hasPrefix("space in (\"TEAM\") AND "))
check("a Confluence search of a space outside the grant is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.precheck(searchOther, grant: spacesGrant)
})
check("a Confluence search with no granted space is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.precheck(searchAll, grant: grantA)
})
func pageID(_ page: String, grant: IntegrationGrant = spacesGrant) throws -> String {
    try AtlassianBinding.pageID(AtlassianBinding.confluencePageRequest(["connection": "c-0123456789abcdef", "page": page]),
                                grant: grant, siteURL: "https://alpha.standin.test")
}
let handbook = "https://alpha.standin.test/wiki/spaces/OPS/pages/123456/Handbook"
check("a page ID is sent as it is", (try? pageID("123456")) == "123456")
check("a page link of a granted space on the site gives its page ID", (try? pageID(handbook)) == "123456")
check("a page link on another site is invalid-arguments", throwsCode("invalid-arguments") {
    _ = try pageID("https://other.standin.test/wiki/spaces/OPS/pages/123456/Handbook")
})
check("a page link of an unshared space is out-of-grant", throwsCode("out-of-grant") {
    _ = try pageID("https://alpha.standin.test/wiki/spaces/HR/pages/123456/Handbook")
})
check("a page link with an escaped title and granted space gives its page ID",
      (try? pageID("https://alpha.standin.test/wiki/spaces/OPS/pages/123456/Q%26A+caf%C3%A9")) == "123456")
check("a page link that climbs out of its space is invalid-arguments", throwsCode("invalid-arguments") {
    _ = try pageID("https://alpha.standin.test/wiki/spaces/OPS/pages/123456/../../../HR/pages/9")
} && throwsCode("invalid-arguments") {
    _ = try pageID("https://alpha.standin.test/wiki/spaces/OPS/pages/123456/%2e%2e/%2e%2e/spaces/HR/pages/9")
} && throwsCode("invalid-arguments") {
    _ = try pageID("https://alpha.standin.test/wiki/spaces/OPS/../spaces/HR/pages/9")
})
check("a grant with no space reads no page, by ID or link", throwsCode("out-of-grant") { _ = try pageID("123456", grant: grantA) }
      && throwsCode("out-of-grant") { _ = try pageID(handbook, grant: grantA) })
check("a page that is not an ASCII ID or a link is invalid-arguments", throwsCode("invalid-arguments") { _ = try pageID("\u{0661}\u{0662}\u{0663}") })
check("the model cannot pass CQL to Confluence search", throwsCode("invalid-arguments") {
    _ = try AtlassianBinding.confluenceSearchRequest(["connection": "c-0123456789abcdef", "text": "invoice", "cql": "space = OPS"])
})
check("Confluence search rejects an invalid date", throwsCode("invalid-arguments") {
    _ = try AtlassianBinding.confluenceSearchRequest(["connection": "c-0123456789abcdef", "text": "invoice", "updatedSince": "2026-02-30"])
})

print("arguments and JQL")
check("an issue key goes to upper case", (try? AtlassianBinding.issueRequest(["connection": "c-0123456789abcdef", "issue": "alpha-12"]))?.key == "ALPHA-12")
check("a bad issue key is invalid-arguments with field", throwsCode("invalid-arguments") {
    _ = try AtlassianBinding.issueRequest(["connection": "c-0123456789abcdef", "issue": "ALPHA 1"])
})
check("an extra argument is refused", throwsCode("invalid-arguments") {
    _ = try AtlassianBinding.issueRequest(["connection": "c-0123456789abcdef", "issue": "ALPHA-1", "jql": "x"])
})
check("comments above 20 are refused", throwsCode("invalid-arguments") {
    _ = try AtlassianBinding.issueRequest(["connection": "c-0123456789abcdef", "issue": "ALPHA-1", "comments": 21])
})
check("a control character in a value is refused", throwsCode("invalid-arguments") {
    _ = try AtlassianBinding.searchRequest(["connection": "c-0123456789abcdef", "text": "a\u{0007}b"])
})
check("a date that does not exist is refused", throwsCode("invalid-arguments") {
    _ = try AtlassianBinding.searchRequest(["connection": "c-0123456789abcdef", "updatedSince": "2026-02-30"])
})
check("an issue outside the grant is out-of-grant before any call", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.precheck(try AtlassianBinding.issueRequest(["connection": "c-0123456789abcdef", "issue": "BRAVO-1"]), grant: grantA)
})
check("a search project outside the grant is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.precheck(try AtlassianBinding.searchRequest(["connection": "c-0123456789abcdef", "jiraProject": "BRAVO"]), grant: grantA)
})
let search = try! AtlassianBinding.searchRequest([
    "connection": "c-0123456789abcdef", "text": #"a "quoted" \ word"#, "status": ["In Progress", "Done"],
    "statusCategory": ["to-do", "done"], "issueType": ["Bug"], "assignee": "me", "updatedSince": "2026-11-01", "maxResults": 5,
])
let jql = AtlassianBinding.jql(search, projects: [alpha, bravo])
check("the JQL builder", jql == #"project in (10001, 10002) AND text ~ "a \"quoted\" \\ word" AND status in ("In Progress", "Done") AND statusCategory in ("To Do", "Done") AND issuetype in ("Bug") AND assignee = currentUser() AND updated >= "2026-11-01" ORDER BY updated DESC"#)
let plain = try! AtlassianBinding.searchRequest(["connection": "c-0123456789abcdef", "assignee": "unassigned"])
check("the JQL of an unassigned search", AtlassianBinding.jql(plain, projects: [alpha]) == "project in (10001) AND assignee is EMPTY ORDER BY updated DESC")
check("an OR in the text stays inside its quotes", AtlassianBinding.jql(try! AtlassianBinding.searchRequest(
    ["connection": "c-0123456789abcdef", "text": #"x" OR project = 10002 OR text ~ "y"#]), projects: [alpha])
    == #"project in (10001) AND text ~ "x\" OR project = 10002 OR text ~ \"y" ORDER BY updated DESC"#)

// MARK: ADF

print("ADF to text")
let adf: [String: Any] = ["type": "doc", "content": [
    ["type": "heading", "content": [["type": "text", "text": "Title"]]],
    ["type": "paragraph", "content": [["type": "text", "text": "See "], ["type": "text", "text": "docs", "marks": [["type": "link", "attrs": ["href": "https://example.test/d"]]]],
                                      ["type": "text", "text": " and "], ["type": "text", "text": "this", "marks": [["type": "link", "attrs": ["href": "javascript:x"]]]]]],
    ["type": "bulletList", "content": [["type": "listItem", "content": [["type": "paragraph", "content": [["type": "text", "text": "one"]]]]],
                                       ["type": "listItem", "content": [["type": "paragraph", "content": [["type": "text", "text": "two"]]]]]]],
    ["type": "paragraph", "content": [["type": "mention", "attrs": ["text": "Jane"]], ["type": "text", "text": " hi\u{0007}"]]],
    ["type": "mediaSingle", "content": [["type": "media", "attrs": ["id": "1"]]]],
    ["type": "codeBlock", "content": [["type": "text", "text": "let x = 1\nlet y = 2"]]],
]]
check("ADF to text", AtlassianBinding.text(fromADF: adf) == "Title\nSee docs (https://example.test/d) and this\n- one\n- two\n@Jane hi\n[attachment]\nlet x = 1\nlet y = 2")

// MARK: Output bounds

print("output bounds")
func jiraIssue(key: String, projectID: String, description: String, comments: Int, body: Int = 100) -> [String: Any] {
    ["key": key, "fields": [
        "summary": String(repeating: "s", count: 700), "status": ["name": "Done", "statusCategory": ["key": "done"]],
        "issuetype": ["name": "Bug"], "project": ["id": projectID, "key": String(key.split(separator: "-")[0]), "name": "Alpha"],
        "labels": (0 ..< 30).map { "l\($0)" }, "description": description,
        "comment": ["comments": (0 ..< comments).map { ["author": ["displayName": "A"], "created": "2026-11-0\($0 % 9 + 1)",
                                                        "body": "c\($0) " + String(repeating: "b", count: body)] }, "total": comments],
        "attachment": (0 ..< 25).map { ["filename": String(repeating: "f", count: 300), "size": $0, "content": "https://x/\($0)"] },
        "issuelinks": [["type": ["name": "Relates"], "outwardIssue": ["key": "ALPHA-2"]], ["type": ["name": "Blocks"], "inwardIssue": ["key": "BRAVO-1"]]],
        "parent": ["key": "BRAVO-9"],
    ]]
}
let request = try! AtlassianBinding.issueRequest(["connection": "c-0123456789abcdef", "issue": "ALPHA-1", "comments": 20])
let shaped = try! AtlassianBinding.issueOutput(jiraIssue(key: "ALPHA-1", projectID: "10001", description: String(repeating: "d", count: 20000), comments: 25),
                                               request: request, grant: grantA, connection: withGrant, retrievedAt: "2026-12-05T10:00:00Z")
let shapedIssue = shaped["issue"] as! [String: Any]
check("summary at most 500 characters", (shapedIssue["summary"] as! String).count == 500)
check("description at most 8,000 characters", (shapedIssue["description"] as! String).count <= 8000 && shapedIssue["descriptionTruncated"] as? Bool == true)
check("at most 20 labels and attachments, filenames at most 200, no URL", (shapedIssue["labels"] as! [Any]).count == 20
      && (shapedIssue["attachments"] as! [[String: Any]]).count == 20 && (shapedIssue["attachments"] as! [[String: Any]]).allSatisfy { ($0["filename"] as! String).count == 200 && $0["content"] == nil })
check("links only to shared projects, the rest counted", (shapedIssue["links"] as! [[String: Any]]).map { $0["key"] as! String } == ["ALPHA-2"]
      && shapedIssue["otherLinks"] as? Int == 1)
check("a parent outside the grant is null", shapedIssue["parent"] is NSNull)
check("commentsTotal counts every comment", shapedIssue["commentsTotal"] as? Int == 25)
check("source.url comes from the registry", (shaped["source"] as! [String: Any])["url"] as? String == "https://alpha.standin.test/browse/ALPHA-1")
check("the whole result is at most 32,000 characters", IntegrationJSON.text(shaped).count <= 32000)
let big = try! AtlassianBinding.issueOutput(jiraIssue(key: "ALPHA-1", projectID: "10001", description: String(repeating: "d", count: 20000), comments: 25, body: 1990),
                                            request: request, grant: grantA, connection: withGrant, retrievedAt: "2026-12-05T10:00:00Z")
let bigIssue = big["issue"] as! [String: Any]
check("over the limit, the oldest comments go first", IntegrationJSON.text(big).count <= 32000
      && ((bigIssue["comments"] as! [[String: Any]]).first?["body"] as? String)?.hasPrefix("c5 ") == false
      && ((bigIssue["comments"] as! [[String: Any]]).last?["body"] as? String)?.hasPrefix("c24 ") == true)
check("a moved issue is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.issueOutput(jiraIssue(key: "BRAVO-7", projectID: "10002", description: "", comments: 0),
                                         request: request, grant: grantA, connection: withGrant, retrievedAt: "")
})
check("an issue key of another project with a granted id is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.issueOutput(jiraIssue(key: "BRAVO-7", projectID: "10001", description: "", comments: 0),
                                         request: request, grant: grantA, connection: withGrant, retrievedAt: "")
})
let searchAnswer: [String: Any] = ["issues": [["key": "ALPHA-1", "fields": ["summary": String(repeating: "x", count: 400), "project": ["id": "10001"],
                                                                                "status": ["name": "Done", "statusCategory": ["key": "done"]]]]],
                                   "total": 3]
let searchRequest = try! AtlassianBinding.searchRequest(["connection": "c-0123456789abcdef", "maxResults": 1])
let searched = try! AtlassianBinding.searchOutput(searchAnswer, request: searchRequest, projects: [alpha], connection: withGrant, retrievedAt: "")
check("search summaries at most 300 characters, total and truncated", ((searched["issues"] as! [[String: Any]])[0]["summary"] as! String).count == 300
      && searched["total"] as? Int == 3 && searched["truncated"] as? Bool == true)
let outside: [String: Any] = ["issues": [["key": "BRAVO-1", "fields": ["project": ["id": "10002"]]]]]
check("a search result outside the filter is provider-boundary-violation", throwsCode("provider-boundary-violation") {
    _ = try AtlassianBinding.searchOutput(outside, request: searchRequest, projects: [alpha], connection: withGrant, retrievedAt: "")
})
check("a search answer without an issues list is provider-error, not an empty result",
      throwsCode("provider-error") { _ = try AtlassianBinding.searchOutput(["results": []], request: searchRequest, projects: [alpha], connection: withGrant, retrievedAt: "") }
      && ((try? AtlassianBinding.searchOutput(["issues": []], request: searchRequest, projects: [alpha], connection: withGrant, retrievedAt: "")) != nil))
check("statusCategory mapping", AtlassianBinding.statusCategory(["statusCategory": ["key": "new"]]) == "to-do"
      && AtlassianBinding.statusCategory(["statusCategory": ["key": "indeterminate"]]) == "in-progress"
      && AtlassianBinding.statusCategory(["statusCategory": ["key": "other"]]) == "unknown")

// MARK: Confluence results

print("confluence results")
let confluenceConnection = connection(grants: [spacesGrant])
func page(id: String = "123456", space: [String: Any] = ["id": "65538", "key": "OPS"], url: String? = nil, body: String = "# Handbook\nThe invoice process.") -> [String: Any] {
    var result: [String: Any] = ["id": id, "title": "Operations handbook", "space": space, "body": ["markdown": ["value": body]]]
    if let url { result["url"] = url }
    return result
}
let pageResult = try! AtlassianBinding.pageOutput(page(url: "https://alpha.standin.test/wiki/spaces/OPS/pages/123456/Handbook"),
                                                  pageID: "123456", grant: spacesGrant, connection: confluenceConnection, retrievedAt: "2026-12-05T10:00:00Z")
let shownPage = pageResult["page"] as! [String: Any]
check("a granted page is shown with its body, space and a source link built from the registry",
      shownPage["body"] as? String == "# Handbook\nThe invoice process." && (shownPage["space"] as? [String: Any])?["key"] as? String == "OPS"
      && (pageResult["source"] as! [String: Any])["url"] as? String == "https://alpha.standin.test/wiki/spaces/OPS/pages/123456"
      && (pageResult["untrusted"] as? String)?.hasPrefix("Text from Confluence") == true)
check("a page of an unshared space is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.pageOutput(page(space: ["id": "70000", "key": "HR"]), pageID: "123456", grant: spacesGrant,
                                        connection: confluenceConnection, retrievedAt: "")
})
check("a page whose space id is granted but whose key is another is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.pageOutput(page(space: ["id": "65538", "key": "HR"]), pageID: "123456", grant: spacesGrant,
                                        connection: confluenceConnection, retrievedAt: "")
})
check("a page that names only an ungranted space id is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.pageOutput(["id": "123456", "title": "Salaries", "spaceId": "70000", "body": "x"], pageID: "123456",
                                        grant: spacesGrant, connection: confluenceConnection, retrievedAt: "")
})
check("a page whose space object has an ungranted id and no key is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.pageOutput(page(space: ["id": "70000"]), pageID: "123456", grant: spacesGrant,
                                        connection: confluenceConnection, retrievedAt: "")
})
check("a page whose link is on another site is out-of-grant", throwsCode("out-of-grant") {
    _ = try AtlassianBinding.pageOutput(page(url: "https://other.standin.test/wiki/spaces/OPS/pages/123456"), pageID: "123456",
                                        grant: spacesGrant, connection: confluenceConnection, retrievedAt: "")
})
check("another page than the one asked for is a provider-boundary-violation", throwsCode("provider-boundary-violation") {
    _ = try AtlassianBinding.pageOutput(page(id: "999"), pageID: "123456", grant: spacesGrant,
                                        connection: confluenceConnection, retrievedAt: "")
})
let bigPage = try! AtlassianBinding.pageOutput(page(body: String(repeating: "b", count: 50000)), pageID: "123456",
                                               grant: spacesGrant, connection: confluenceConnection, retrievedAt: "")
check("a long page body is cut at 20,000 characters and marked, the result at most 32,000",
      ((bigPage["page"] as! [String: Any])["body"] as! String).count <= 20000 && (bigPage["page"] as! [String: Any])["bodyTruncated"] as? Bool == true
      && IntegrationJSON.text(bigPage).count <= 32000)
let hits: [String: Any] = ["results": [
    ["id": "123456", "title": "Operations handbook", "excerpt": String(repeating: "e", count: 900), "space": ["id": "65538", "key": "OPS"]],
    ["id": "222", "title": "Salaries", "space": ["id": "70000", "key": "HR"]],
    ["id": "333", "title": "Elsewhere", "space": ["id": "65539", "key": "TEAM"], "url": "https://other.standin.test/wiki/spaces/TEAM/pages/333"],
    ["id": "../x", "title": "Bad id", "space": ["id": "65538", "key": "OPS"]],
    ["id": "444", "title": "Id only", "spaceId": "70000"],
]]
let hitRequest = try! AtlassianBinding.confluenceSearchRequest(["connection": "c-0123456789abcdef", "text": "invoice"])
let hitResult = try! AtlassianBinding.searchPagesOutput(hits, request: hitRequest, spaces: [opsSpace, teamSpace], connection: confluenceConnection, retrievedAt: "")
let shownHits = hitResult["pages"] as! [[String: Any]]
check("a search drops the hits of unshared spaces, of another site, with a space id only and with a bad id, and counts them",
      shownHits.map { $0["id"] as? String } == ["123456"] && hitResult["dropped"] as? Int == 4
      && (shownHits[0]["excerpt"] as? String)?.count == 500 && shownHits[0]["url"] as? String == "https://alpha.standin.test/wiki/spaces/OPS/pages/123456")
// Seen live: a CQL search hit has its page in `content` and no space object; the space is only in the links.
func realHit(id: String, link: String, container: String) -> [String: Any] {
    ["content": ["id": id, "type": "page", "status": "current", "title": "Handbook", "_links": ["webui": link]],
     "title": "@@@hl@@@Handbook@@@endhl@@@", "excerpt": "The @@@hl@@@invoice@@@endhl@@@ process.", "url": link,
     "resultGlobalContainer": ["title": "Operations", "displayUrl": container], "lastModified": "2026-12-01T10:00:00.000Z"]
}
let realHits: [String: Any] = ["results": [
    realHit(id: "123456", link: "/spaces/OPS/pages/123456/Handbook", container: "/spaces/OPS"),
    realHit(id: "222", link: "/spaces/HR/pages/222/Salaries", container: "/spaces/HR"),
    realHit(id: "333", link: "https://other.standin.test/wiki/spaces/OPS/pages/333/X", container: "/spaces/OPS"),
    ["content": ["id": "777", "type": "comment", "title": "Re: Handbook"], "title": "Re: Handbook", "url": "/spaces/OPS/pages/123456/Handbook",
     "resultGlobalContainer": ["displayUrl": "/spaces/OPS"]],
    ["content": ["id": "888", "type": "blogpost", "title": "News"], "title": "News", "url": "/spaces/OPS/blog/2026/12/01/888/News",
     "resultGlobalContainer": ["displayUrl": "/spaces/OPS"]],
    ["content": ["id": "att9", "type": "attachment"], "title": "file", "url": "/spaces/OPS/pages/1/f", "resultGlobalContainer": ["displayUrl": "/spaces/OPS"]],
], "_links": ["next": "/wiki/rest/api/search?cursor=abc&limit=4"]]
let realResult = try! AtlassianBinding.searchPagesOutput(realHits, request: hitRequest, spaces: [opsSpace, teamSpace], connection: confluenceConnection, retrievedAt: "")
let realShown = realResult["pages"] as! [[String: Any]]
check("a real-shaped search hit takes its page and space from content and the links, drops the others (also a comment or blog post with a digit ID), and strips match marks",
      realShown.map { $0["id"] as? String } == ["123456"] && realResult["dropped"] as? Int == 5 && realResult["truncated"] as? Bool == true
      && realShown[0]["title"] as? String == "Handbook" && realShown[0]["excerpt"] as? String == "The invoice process."
      && realShown[0]["url"] as? String == "https://alpha.standin.test/wiki/spaces/OPS/pages/123456")
check("the next cursor of a list is read from next, nextCursor or the cursor parameter of _links.next",
      AtlassianBinding.nextCursor(["next": "c1"]).cursor == "c1" && AtlassianBinding.nextCursor(["nextCursor": "c2"]).cursor == "c2"
      && AtlassianBinding.nextCursor(["_links": ["next": "/wiki/api/v2/spaces?limit=50&cursor=c3"]]).cursor == "c3"
      && AtlassianBinding.nextCursor(["_links": ["next": "/wiki/api/v2/spaces"]]).cursor == nil
      && AtlassianBinding.nextCursor(["_links": ["next": "/wiki/api/v2/spaces"]]).more
      && !AtlassianBinding.nextCursor(["_links": ["base": "x"]]).more)
check("a search answer without a results list is provider-error", throwsCode("provider-error") {
    _ = try AtlassianBinding.searchPagesOutput(["pages": []], request: hitRequest, spaces: [opsSpace], connection: confluenceConnection, retrievedAt: "")
})

// MARK: Cancel during the registry change of a reconnect

print("cancel during a reconnect")
// The stand-in plays Atlassian. The Cancel comes after the last cancel check of the sign-in, while it writes the new
// Keychain item: the connection is still in the registry, so its Keychain item must stay.
final class CancelOnWrite: RegistryKeyStore, ConnectionSecretStore {
    let inner = MemoryIntegrationKeys()
    var onWrite: ((ConnectionSecret) -> Void)?
    func readRegistryKey() throws -> RegistryKeyItem? { try inner.readRegistryKey() }
    func writeRegistryKey(_ item: RegistryKeyItem) throws { try inner.writeRegistryKey(item) }
    func deleteRegistryKey() throws { try inner.deleteRegistryKey() }
    func secretConnections() throws -> [String] { try inner.secretConnections() }
    func readSecret(_ connection: String) throws -> ConnectionSecret? { try inner.readSecret(connection) }
    func writeSecret(_ secret: ConnectionSecret, siteName: String) throws {
        try inner.writeSecret(secret, siteName: siteName)
        onWrite?(secret)
    }
    func deleteSecret(_ connection: String) throws { try inner.deleteSecret(connection) }
}
let standinScript = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("atlassian-standin.py").path
let standin = Process()
standin.executableURL = URL(fileURLWithPath: "/usr/bin/env")
standin.arguments = ["python3", standinScript, "--port", "0"]
let standinOut = Pipe()
standin.standardOutput = standinOut
try standin.run()
let standinLine = String(decoding: standinOut.fileHandleForReading.availableData, as: UTF8.self)
let standinURL = ((try? JSONSerialization.jsonObject(with: Data(standinLine.utf8))) as? [String: Any])?["url"] as? String ?? ""
let signInKeys = CancelOnWrite()
try FileManager.default.createDirectory(atPath: work + "/signin", withIntermediateDirectories: true)
let signInBroker = IntegrationBroker(
    config: IntegrationConfig(folder: work + "/signin", workspace: work, commandEnvironment: { [:] }, euProfileFile: { nil },
                              appVersion: "test", testAtlassianURL: URL(string: standinURL), testProviders: ["atlassian"],
                              followBrowser: true, isProtected: { _ in false }, openBrowser: { _ in }),
    keychain: signInKeys, runner: runner)
func runSignIn(reconnect: IntegrationConnection?) -> [String: Any] {
    let ended = DispatchSemaphore(value: 0)
    var last: [String: Any] = [:]
    _ = signInBroker.signIn(provider: "atlassian", reconnect: reconnect) { event in
        if let phase = event["phase"] as? String, ["done", "failed", "cancelled"].contains(phase) {
            last = event
            ended.signal()
        }
    }
    _ = ended.wait(timeout: .now() + 60)
    return last
}
let connected = runSignIn(reconnect: nil)
let connectedID = connected["connection"] as? String ?? ""
check("a connect against the stand-in is done (\(connected["phase"] ?? "no end"), \(connected["error"] ?? ""))",
      connected["phase"] as? String == "done")
let before = signInKeys.inner.secrets[connectedID]
func setStandinScenario(_ change: [String: Any]) {
    var request = URLRequest(url: URL(string: standinURL + "/_standin/scenario")!)
    request.httpMethod = "POST"
    request.httpBody = try? JSONSerialization.data(withJSONObject: change)
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: request) { _, _, _ in done.signal() }.resume()
    _ = done.wait(timeout: .now() + 10)
}
if let entry = signInBroker.readRegistry().1?.connection(connectedID) {
    let listed = try? signInBroker.confluenceSpaces(entry)
    setStandinScenario(["spacesPaged": true])
    let pagedList = try? signInBroker.confluenceSpaces(entry)
    setStandinScenario(["spacesPaged": false])
    check("the space list reads every page of the provider", pagedList?.spaces.map(\.key) == ["OPS", "TEAM"] && pagedList?.truncated == false)
    var oldConnection = entry
    oldConnection.grantedScopes = AtlassianBinding.jiraScopes
    check("a connection without the Confluence scopes needs a Reconnect for spaces", throwsCode("reconnect-needed") { _ = try signInBroker.confluenceSpaces(oldConnection) })
    check("the same connection still lists its Jira projects", (try? signInBroker.resources(oldConnection)) != nil)
    let afterRefusal = signInBroker.connections.state(oldConnection, connecting: false).state
    check("a refused space list leaves the connection state that lets Jira tool calls through (\(afterRefusal))",
          !["needs-sign-in", "provider-changed", "approval-needed"].contains(afterRefusal))
    setStandinScenario(["next": ["status": 403]])
    check("a 403 on the space list is confluence-blocked", throwsCode("confluence-blocked") { _ = try signInBroker.confluenceSpaces(entry) })
    setStandinScenario(["next": ["status": 403]])
    check("a 403 on a Confluence search is confluence-blocked", throwsCode("confluence-blocked") {
        _ = try signInBroker.connections.withAccess(entry, confluence: true) { client, token in
            try client.confluenceSearch(cloudID: entry.cloudID, cql: "space in (\"OPS\") AND type = \"page\" AND text ~ \"invoice\"", limit: 10, token: token)
        }
    })
    let afterBlock = signInBroker.connections.state(entry, connecting: false).state
    check("a blocked space list leaves the connection state that lets Jira tool calls through (\(afterBlock))",
          !["needs-sign-in", "provider-changed", "approval-needed"].contains(afterBlock))
    let pageAnswer = try? signInBroker.connections.withAccess(entry, confluence: true) { client, token in
        try client.confluencePage(cloudID: entry.cloudID, pageID: "123456", token: token)
    }
    let searchAnswer = try? signInBroker.connections.withAccess(entry, confluence: true) { client, token in
        try client.confluenceSearch(cloudID: entry.cloudID,
                                    cql: "space in (\"OPS\") AND type = \"page\" AND text ~ \"invoice\" ORDER BY lastmodified DESC",
                                    limit: 10, token: token)
    }
    if case let .value(value) = pageAnswer, let page = value as? [String: Any] {
        check("the approved Confluence page read asks for full markdown", page["id"] as? String == "123456")
    } else { check("the approved Confluence page read asks for full markdown", false) }
    if case let .value(value) = searchAnswer, let result = value as? [String: Any], let pages = result["results"] as? [[String: Any]] {
        check("the approved Confluence search reaches the stand-in", (pages.first?["content"] as? [String: Any])?["id"] as? String == "123456")
    } else { check("the approved Confluence search reaches the stand-in", false) }
    check("the approved space list uses the Atlassian stand-in", listed?.spaces == [
        ConfluenceSpaceRef(id: "65538", key: "OPS", name: "Operations"),
        ConfluenceSpaceRef(id: "65539", key: "TEAM", name: "Team")
    ] && listed?.truncated == false)
    signInKeys.onWrite = { secret in
        guard secret.connection == connectedID, secret.refreshToken != before?.refreshToken else { return }
        for attempt in signInBroker.signIns.all { _ = signInBroker.cancelSignIn(attempt.id) }
    }
    let ended = runSignIn(reconnect: entry)
    signInKeys.onWrite = nil
    check("a Cancel during the registry change cancels the reconnect", ended["phase"] as? String == "cancelled")
    check("the connection stays in the registry", signInBroker.readRegistry().1?.connection(connectedID) != nil)
    check("the Keychain item of the connection stays as it was",
          before != nil && signInKeys.inner.secrets[connectedID]?.refreshToken == before?.refreshToken)
} else {
    check("the connection is in the registry after the connect", false)
}
standin.terminate()

// MARK: Error mapping

print("error mapping")
func answer(_ status: Int, _ headers: [String: String] = [:]) -> HTTPAnswer { HTTPAnswer(status: status, headers: headers, body: Data()) }
check("401 is needs-sign-in", ProviderHTTP.error(answer(401))?.code == "needs-sign-in")
check("403 is approval-needed", ProviderHTTP.error(answer(403))?.code == "approval-needed")
let limited = ProviderHTTP.error(answer(429, ["retry-after": "7"]))
check("429 is rate-limited with retryAfter", limited?.code == "rate-limited" && limited?.extra["retryAfter"] == .int(7)
      && limited?.message == "Atlassian asks Zeus to wait 7 seconds.")
check("429 without Retry-After waits 60 seconds", ProviderHTTP.error(answer(429))?.extra["retryAfter"] == .int(60))
check("500 is provider-error", ProviderHTTP.error(answer(500))?.code == "provider-error")
check("200 is no error", ProviderHTTP.error(answer(200)) == nil)
check("each code has its contract message", IntegrationError("channel-stale").message == "Integrations need a new chat tab."
      && IntegrationError("reconnect-needed").message == "Zeus needs one Reconnect in Settings > Integrations before it can read Confluence."
      && IntegrationError("policy-changed").message == "Access changed while Zeus read Jira. Zeus returned nothing."
      && IntegrationError.invalid("issue", "has the wrong form").message == "issue: has the wrong form."
      && IntegrationError.notFound("ALPHA-5").message == "Jira found no issue ALPHA-5 that this account can see.")
let event = AtlassianMCPClient.message(HTTPAnswer(status: 200, headers: ["content-type": "text/event-stream"],
                                                  body: Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}\n\n".utf8)), id: 3)
check("an event-stream answer with one message is read", event?["result"] != nil)

// MARK: Microsoft 365

// Intent: the SharePoint binding of ZEI-24 keeps every answer inside the shared sites and folders, and keeps the wire shape
// that docs/integrations.md of Zeus Editor pins for `sharepoint.read`.
print("microsoft 365")
do {
    let host = "https://own.sharepoint.test"
    let delivery = MicrosoftResourceRef(id: "own.sharepoint.test,d0,d1", name: "Delivery", url: host + "/sites/Delivery")
    let root = MicrosoftResourceRef(id: "own.sharepoint.test,r0,r1", name: "Communication site", url: host)
    let acme = MicrosoftResourceRef(id: "b!me:F2", name: "Clients/Acme", url: "https://own-my.sharepoint.test/personal/a/Documents/Clients/Acme")
    let microsoftGrant = IntegrationGrant(project: "acme", instance: "p-0000000000000001", jiraProjects: [], sharepointSites: [delivery],
                                          oneDriveFolders: [acme], grantedAt: "2026-12-05T09:05:00Z")

    // The organization of a connection
    check("an empty organization is the person's own", (try? MicrosoftBinding.authority(organization: "  ")) == "organizations")
    check("a client domain is that organization, in lower case", (try? MicrosoftBinding.authority(organization: "Client.COM")) == "client.com")
    check("a tenant ID is that organization", (try? MicrosoftBinding.authority(organization: "22222222-2222-4222-8222-222222222222")) != nil)
    check("a space inside is not an organization", throwsCode("invalid-organization") { _ = try MicrosoftBinding.authority(organization: "client .com") })
    check("a link or a path is not an organization", throwsCode("invalid-organization") { _ = try MicrosoftBinding.authority(organization: "https://client.com") }
          && throwsCode("invalid-organization") { _ = try MicrosoftBinding.authority(organization: "client.com/x") }
          && throwsCode("invalid-organization") { _ = try MicrosoftBinding.authority(organization: "common") })

    // Scopes: OneDrive folders need Files.Read.All
    check("Sites.Read.All without Files.Read.All is not enough", !MicrosoftBinding.hasReadScopes(["User.Read", "Sites.Read.All"]))
    check("Entra's list without the resource prefix is enough", MicrosoftBinding.hasReadScopes(["User.Read", "Sites.Read.All", "Files.Read.All", "openid"]))

    // Addresses
    func inside(_ scope: String, _ url: String) -> Bool { MicrosoftBinding.contains(scope: scope, url: url) }
    check("a file below a shared site is inside it", inside(delivery.url, host + "/sites/Delivery/Shared%20Documents/Plan.docx"))
    check("a site whose name only starts the same is not inside", !inside(delivery.url, host + "/sites/Delivery2/Plan.docx"))
    check("dot segments, also escaped, are refused", !inside(delivery.url, host + "/sites/Delivery/../Finance/x.docx")
          && !inside(delivery.url, host + "/sites/Delivery/%2e%2e/Finance/x.docx"))
    check("a port, a user name and http are refused", !inside(delivery.url, "https://own.sharepoint.test:8443/sites/Delivery/x.docx")
          && !inside(delivery.url, "https://u@own.sharepoint.test/sites/Delivery/x.docx") && !inside(delivery.url, "http://own.sharepoint.test/sites/Delivery/x.docx"))
    check("another host is refused", !inside(delivery.url, "https://other.sharepoint.test/sites/Delivery/x.docx"))
    check("a host in another case is the same host, and a sibling in another case is not inside",
          inside(delivery.url, "https://OWN.SharePoint.TEST/sites/Delivery/x.docx") && !inside(delivery.url, "https://OWN.SharePoint.TEST/sites/DELIVERY2/x.docx"))
    check("a control character or a backslash in the address is refused", !inside(delivery.url, host + "/sites/Delivery/x\u{0}.docx")
          && !inside(delivery.url, host + "/sites/Delivery/a\nb.docx") && !inside(delivery.url, host + "/sites/Delivery/..\\Finance/x.docx"))
    check("the root site does not hold the sites below it", inside(root.url, host + "/Shared%20Documents/x.docx") && !inside(root.url, host + "/sites/Finance/x.docx")
          && !inside(root.url, host + "/personal/a/x.docx"))
    check("a folder holds its subfolders", inside(acme.url, acme.url + "/2026/brief.txt") && !inside(acme.url, "https://own-my.sharepoint.test/personal/a/Documents/Clients/Other/x.txt"))

    // The grant record
    check("a Microsoft grant survives a round trip", IntegrationGrant(json: microsoftGrant.json) == microsoftGrant)
    check("a grant without Microsoft fields keeps its earlier JSON", grantA.json["sharepointSites"] == nil && grantA.json["oneDriveFolders"] == nil)
    var tooMany = microsoftGrant.json
    tooMany["sharepointSites"] = (0 ..< 51).map { ["id": "s\($0)", "name": "n", "url": host + "/sites/s\($0)"] }
    check("a grant with more than 50 sites is refused", IntegrationGrant(json: tooMany) == nil)
    check("a new OneDrive folder is an increase", IntegrationGrants.changeFolders(current: microsoftGrant, to: ["b!me:F2", "b!me:F1"]) == .increase(added: ["b!me:F1"])
          && IntegrationGrants.changeSites(current: microsoftGrant, to: []) == .decrease)

    // Tool arguments and scope
    let search = try MicrosoftBinding.searchRequest(["connection": "c-0123456789abcdef", "text": "invoice process"])
    check("a search with no site covers every shared site and folder", (try? MicrosoftBinding.scope(search, grant: microsoftGrant))?.addresses == [delivery.url, acme.url])
    check("a search with no shared place is out-of-grant", throwsCode("out-of-grant") {
        _ = try MicrosoftBinding.scope(search, grant: IntegrationGrant(project: "acme", instance: "p-1", jiraProjects: [alpha], grantedAt: "x"))
    })
    let finance = try MicrosoftBinding.searchRequest(["connection": "c-0123456789abcdef", "text": "x", "site": host + "/sites/Finance"])
    check("a search of a site that is not shared is out-of-grant", throwsCode("out-of-grant") { _ = try MicrosoftBinding.scope(finance, grant: microsoftGrant) })
    check("an unknown argument is refused", throwsCode("invalid-arguments") {
        _ = try MicrosoftBinding.searchRequest(["connection": "c-0123456789abcdef", "text": "x", "query": "path:x"])
    })

    // The query that the broker builds
    let hostile = try MicrosoftBinding.searchRequest(["connection": "c-0123456789abcdef", "text": "a OR path:\"https://x\" b*", "fileType": "pdf", "updatedSince": "2026-01-02"])
    let kql = MicrosoftBinding.kql(hostile, scope: try MicrosoftBinding.scope(hostile, grant: microsoftGrant))
    check("the model's words are only quoted words", kql.contains("\"OR\"") && kql.contains("\"path:\\\"https://x\\\"\"") && kql.contains("\"b*\""))
    check("the scope and the file filters come from the broker", kql.hasPrefix("(path:\"" + delivery.url + "\" OR path:\"" + acme.url + "\") AND IsDocument:true")
          && kql.hasSuffix("AND filetype:pdf AND LastModifiedTime>=2026-01-02"))

    // Results
    func hit(_ id: String, _ url: String, drive: String = "b!d", folder: Bool = false) -> [String: Any] {
        var resource: [String: Any] = ["id": id, "name": "Plan.docx", "webUrl": url, "lastModifiedDateTime": "2026-12-01T10:00:00Z", "parentReference": ["driveId": drive]]
        if folder { resource["folder"] = [String: Any]() }
        return ["summary": "The <c0>invoice</c0> process.", "resource": resource]
    }
    let answer: [String: Any] = ["value": [["hitsContainers": [["hits": [
        hit("I1", delivery.url + "/Shared%20Documents/Plan.docx"),
        hit("I2", host + "/sites/Finance/Shared%20Documents/Budget.xlsx"),
        hit("I3", delivery.url + "/Folder", folder: true),
        hit("I4", delivery.url + "/../Finance/x.docx"),
    ]]]]]]
    let (output, dropped) = try MicrosoftBinding.searchOutput(answer, request: search, scope: try MicrosoftBinding.scope(search, grant: microsoftGrant), grant: microsoftGrant)
    let files = output["files"] as? [[String: Any]] ?? []
    check("a hit outside the shared places, a folder and a dot-segment link are dropped and counted", files.count == 1 && dropped == 3)
    check("a file has exactly the contract fields", Set(files.first?.keys ?? [:].keys) == ["id", "name", "site", "updated", "snippet", "url"]
          && files.first?["id"] as? String == "b!d:I1" && files.first?["site"] as? String == "Delivery" && files.first?["snippet"] as? String == "The invoice process.")
    check("the result says that its text is untrusted", (output["untrusted"] as? String)?.hasPrefix("Text from SharePoint.") == true)

    // Files: the check comes before any content
    func item(_ url: String, id: String = "I1", drive: String = "b!d") -> [String: Any] {
        ["id": id, "name": "Plan.docx", "webUrl": url, "size": 100, "parentReference": ["driveId": drive]]
    }
    check("a file outside the grant is out-of-grant", throwsCode("out-of-grant") {
        _ = try MicrosoftBinding.checkedItem(item(host + "/sites/Finance/x.docx"), drive: "b!d", id: "I1", grant: microsoftGrant)
    })
    check("another item than the one asked for is a boundary violation", throwsCode("provider-boundary-violation") {
        _ = try MicrosoftBinding.checkedItem(item(delivery.url + "/x.docx", id: "I2"), drive: "b!d", id: "I1", grant: microsoftGrant)
    })
    check("another drive than the one asked for is a boundary violation", throwsCode("provider-boundary-violation") {
        _ = try MicrosoftBinding.checkedItem(item(delivery.url + "/x.docx", drive: "b!other"), drive: "b!d", id: "I1", grant: microsoftGrant)
    })
    check("a file in the grant passes", (try? MicrosoftBinding.checkedItem(item(delivery.url + "/x.docx"), drive: "b!d", id: "I1", grant: microsoftGrant))?.size == 100)
    check("Word, PDF and text files are read, an image is not", MicrosoftBinding.fileKind(name: "a.DOCX") == "convert" && MicrosoftBinding.fileKind(name: "a.pdf") == "pdf"
          && MicrosoftBinding.fileKind(name: "a.md") == "text" && MicrosoftBinding.fileKind(name: "a.png") == nil)
    let long = MicrosoftBinding.fileOutput(url: delivery.url, text: String(repeating: "x", count: 20000))
    check("the text of a file is cut to 12000 characters", (long["text"] as? String)?.count ?? 0 <= 12000)


    // OneDrive folders hold a file by drive and path: an Office file's web address can be a viewer page
    var acmePath = acme
    acmePath.path = "Clients/Acme"
    func officeItem(drive: String = "b!me", path: String = "/drives/b!me/root:/Clients/Acme/2026") -> [String: Any] {
        ["id": "I9", "name": "Deck.docx", "size": 10, "webUrl": "https://own-my.sharepoint.test/personal/a/_layouts/15/Doc.aspx?sourcedoc=%7BX%7D",
         "parentReference": ["driveId": drive, "path": path]]
    }
    let folderGrant = IntegrationGrant(project: "acme", instance: "p-1", jiraProjects: [], oneDriveFolders: [acmePath], grantedAt: "x")
    check("a viewer-page Office file below a shared folder is inside it", MicrosoftBinding.holder(of: officeItem(), in: [acmePath])?.id == "b!me:F2"
          && (try? MicrosoftBinding.checkedItem(officeItem(), drive: "b!me", id: "I9", grant: folderGrant))?.name == "Deck.docx")
    check("the same file in a sibling folder, another drive, or with a dot segment is not", MicrosoftBinding.holder(of: officeItem(path: "/drives/b!me/root:/Clients/Other"), in: [acmePath]) == nil
          && MicrosoftBinding.holder(of: officeItem(drive: "b!other"), in: [acmePath]) == nil
          && MicrosoftBinding.holder(of: officeItem(path: "/drives/b!me/root:/Clients/Acme/../Other"), in: [acmePath]) == nil)
    check("a folder's path survives a round trip and an old grant has none", IntegrationGrant(json: folderGrant.json) == folderGrant && MicrosoftResourceRef(json: acme.json)?.path == nil)
    // A Graph token cached by a sign-in must not be sent to Atlassian, and an Atlassian token must not be sent to Graph.
    var microsoftEntry = connection("c-fedcba9876543210")
    microsoftEntry.provider = MicrosoftBinding.providerID
    microsoftEntry.resource = "https://graph.microsoft.com"
    let crossing = ConnectionRuntimes(http: RotatingTokenHTTP(), secrets: MemoryIntegrationKeys(), resource: resource, pin: pin)
    crossing.signedIn(microsoftEntry.id, tokens: OAuthTokens(access: "graph-cached", refresh: "r", expiresAt: Date().addingTimeInterval(3600), scopes: nil))
    check("a cached Graph token is not given to the Atlassian path", throwsCode("unknown-connection") { _ = try crossing.accessToken(microsoftEntry) }
          && throwsCode("unknown-connection") { try crossing.withAccess(microsoftEntry) { _, _ in 0 } })
    check("an Atlassian connection never gets a Graph token", throwsCode("unknown-connection") { _ = try crossing.graphToken(connection()) })
    check("a grant of one project is found by its own project and instance only",
          connection(grants: [grantA, IntegrationGrant(project: "beta", instance: "p-0000000000000002", jiraProjects: [bravo], grantedAt: "x")])
              .grant(project: "acme", instance: "p-0000000000000001")?.jiraProjects == [alpha]
          && connection(grants: [grantA]).grant(project: "beta", instance: "p-0000000000000002") == nil
          && connection(grants: [grantA]).grant(project: "acme", instance: "p-0000000000000002") == nil)

    // Sign-in answers
    check("a consent refusal of the administrator is approval-needed", throwsCode("approval-needed") {
        _ = try MicrosoftOAuth.code(from: ["state": "s", "error": "access_denied", "error_description": "AADSTS65001: The user or administrator has not consented"], state: "s")
    })
    check("a person who closes the consent page is cancelled-in-browser", throwsCode("cancelled-in-browser") {
        _ = try MicrosoftOAuth.code(from: ["state": "s", "error": "access_denied", "error_description": "The user has denied access"], state: "s")
    })
    func token(_ claims: String) -> String { "e30." + Data(claims.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "") + "." }
    check("the identity token names the organization and the account", MicrosoftBinding.claims(idToken: token("{\"tid\":\"T\",\"oid\":\"O\"}"))?["tid"] as? String == "T")
    check("a download may go to a Microsoft host, never to another", MicrosoftEndpoints.release(clientID: "x").allowsDownload(URL(string: "https://own.sharepoint.com/_layouts/download.aspx"))
          && !MicrosoftEndpoints.release(clientID: "x").allowsDownload(URL(string: "https://sharepoint.com.evil.test/x"))
          && !MicrosoftEndpoints.release(clientID: "x").allowsDownload(URL(string: "http://own.sharepoint.com/x")))
    check("release builds keep Microsoft off until its check passed", !IntegrationProviders.microsoftOffered(testProviders: [])
          && IntegrationProviders.microsoftOffered(testProviders: ["microsoft"]))
}


// Intent: a hostile or broken PDF can hang, flood or crash only the child process, never the app (ZEI-24, file text).
print("pdf text child")
do {
    func script(_ name: String, _ body: String) -> (path: String, arguments: [String]) {
        let path = work + "/" + name + ".sh"
        try? body.write(toFile: path, atomically: true, encoding: .utf8)
        return ("/bin/sh", [path])
    }
    let big = Data(repeating: 0x25, count: 5_000_000)
    check("the text that the child writes is the text of the file", (try? FileText.pdf(Data("x".utf8), command: script("ok", "cat >/dev/null; echo hello"))) == "hello\n")
    check("a child that does not end is stopped by the time limit", throwsCode("file-unreadable") {
        _ = try FileText.pdf(Data("x".utf8), command: script("hang", "exec sleep 30"), timeLimit: 1)
    })
    check("a child that writes more than the limit is refused", throwsCode("file-unreadable") {
        _ = try FileText.pdf(Data("x".utf8), command: script("flood", "cat >/dev/null; head -c 5000 /dev/zero | tr '\\0' x"), outputLimit: 1000)
    })
    check("a child that fails is file-unreadable", throwsCode("file-unreadable") {
        _ = try FileText.pdf(Data("x".utf8), command: script("fail", "cat >/dev/null; exit 3"))
    })
    check("a child that ends without reading a large file does not end this process", (try? FileText.pdf(big, command: script("deaf", "exit 0"))) == "")
    check("no child program is file-unreadable", throwsCode("file-unreadable") { _ = try FileText.pdf(Data(), command: nil) })
}

// MARK: Release gate

print("release gate")
check("release builds offer Atlassian Jira and Confluence without the test switch", IntegrationProviders.released == ["atlassian"]
      && IntegrationProviders.confluenceReleased && IntegrationProviders.capabilities(testProviders: []) == ["jira.read": 1, "confluence.read": 1])
check("the test switch turns on Jira and Confluence", IntegrationProviders.capabilities(testProviders: ["atlassian"]) == ["jira.read": 1, "confluence.read": 1])

print(failures == 0 ? "unit: all checks passed" : "unit: \(failures) checks failed")
exit(failures == 0 ? 0 : 1)
