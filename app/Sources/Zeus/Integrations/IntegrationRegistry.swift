import Foundation

// The registry `<int>/registry.json` (docs/integrations.md, "Registry"): the connections and their project grants, with
// an HMAC from a key in the Keychain, and the revision of the last write in the same Keychain item, so that a process of a
// chat (the same user) can neither add a grant nor put back an older copy.

struct JiraProjectRef: Equatable {
    var id: String
    var key: String
    var name: String

    var json: [String: Any] { ["id": id, "key": key, "name": name] }

    init(id: String, key: String, name: String) {
        self.id = id
        self.key = key
        self.name = name
    }

    init?(json: Any?) {
        guard let object = json as? [String: Any], let id = object["id"] as? String, let key = object["key"] as? String,
              let name = object["name"] as? String else { return nil }
        self.init(id: id, key: key, name: name)
    }
}

typealias ConfluenceSpaceRef = JiraProjectRef

struct IntegrationGrant: Equatable {
    var project: String
    var instance: String
    var jiraProjects: [JiraProjectRef]
    var confluenceSpaces: [ConfluenceSpaceRef]
    /// Microsoft 365: the shared SharePoint sites, and the OneDrive folders with everything below them.
    var sharepointSites: [MicrosoftResourceRef]
    var oneDriveFolders: [MicrosoftResourceRef]
    var grantedAt: String

    var json: [String: Any] {
        var result: [String: Any] = ["project": project, "instance": instance, "jiraProjects": jiraProjects.map(\.json),
                                     "confluenceSpaces": confluenceSpaces.map(\.json), "grantedAt": grantedAt]
        // Only a Microsoft grant has these fields, so that a registry of Atlassian connections keeps its earlier shape.
        if !sharepointSites.isEmpty || !oneDriveFolders.isEmpty {
            result["sharepointSites"] = sharepointSites.map(\.json)
            result["oneDriveFolders"] = oneDriveFolders.map(\.json)
        }
        return result
    }

    init(project: String, instance: String, jiraProjects: [JiraProjectRef], confluenceSpaces: [ConfluenceSpaceRef] = [],
         sharepointSites: [MicrosoftResourceRef] = [], oneDriveFolders: [MicrosoftResourceRef] = [], grantedAt: String) {
        self.project = project
        self.instance = instance
        self.jiraProjects = jiraProjects
        self.confluenceSpaces = confluenceSpaces
        self.sharepointSites = sharepointSites
        self.oneDriveFolders = oneDriveFolders
        self.grantedAt = grantedAt
    }

    init?(json: Any?) {
        guard let object = json as? [String: Any], let project = object["project"] as? String,
              let instance = object["instance"] as? String, let list = object["jiraProjects"] as? [Any],
              let grantedAt = object["grantedAt"] as? String else { return nil }
        let projects = list.compactMap(JiraProjectRef.init(json:))
        guard projects.count == list.count else { return nil }
        let spacesList: [Any]
        if let raw = object["confluenceSpaces"] {
            guard let list = raw as? [Any], list.count <= IntegrationGrants.maxConfluenceSpaces else { return nil }
            spacesList = list
        } else {
            spacesList = []
        }
        let spaces = spacesList.compactMap(ConfluenceSpaceRef.init(json:))
        guard spaces.count == spacesList.count else { return nil }
        func resources(_ field: String, limit: Int) -> [MicrosoftResourceRef]? {
            guard let raw = object[field] else { return [] }
            guard let list = raw as? [Any], list.count <= limit else { return nil }
            let refs = list.compactMap(MicrosoftResourceRef.init(json:))
            return refs.count == list.count ? refs : nil
        }
        guard let sites = resources("sharepointSites", limit: IntegrationGrants.maxSharePointSites),
              let folders = resources("oneDriveFolders", limit: IntegrationGrants.maxOneDriveFolders) else { return nil }
        self.init(project: project, instance: instance, jiraProjects: projects, confluenceSpaces: spaces, sharepointSites: sites,
                  oneDriveFolders: folders, grantedAt: grantedAt)
    }
}

struct IntegrationConnection: Equatable {
    var id: String
    var provider: String
    var displayName: String
    var issuer: String
    var resource: String
    var accountID: String
    var accountName: String
    var accountEmail: String?
    var cloudID: String
    var siteURL: String
    var siteName: String
    var grantedScopes: [String]
    var paused: Bool
    var revision: Int
    var createdAt: String
    var grants: [IntegrationGrant]

    var json: [String: Any] {
        [
            "id": id, "provider": provider, "displayName": displayName, "issuer": issuer, "resource": resource,
            "account": ["id": accountID, "name": accountName, "email": accountEmail as Any? ?? NSNull()],
            "site": ["cloudId": cloudID, "url": siteURL, "name": siteName],
            "grantedScopes": grantedScopes, "access": "read", "modes": ["standard"], "paused": paused, "revision": revision,
            "createdAt": createdAt, "grants": grants.map(\.json),
        ]
    }

    init(id: String, provider: String, displayName: String, issuer: String, resource: String, accountID: String,
         accountName: String, accountEmail: String?, cloudID: String, siteURL: String, siteName: String,
         grantedScopes: [String], paused: Bool = false, revision: Int = 1, createdAt: String, grants: [IntegrationGrant] = []) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.issuer = issuer
        self.resource = resource
        self.accountID = accountID
        self.accountName = accountName
        self.accountEmail = accountEmail
        self.cloudID = cloudID
        self.siteURL = siteURL
        self.siteName = siteName
        self.grantedScopes = grantedScopes
        self.paused = paused
        self.revision = revision
        self.createdAt = createdAt
        self.grants = grants
    }

    init?(json: Any?) {
        guard let object = json as? [String: Any], let id = object["id"] as? String, IntegrationIDs.isConnection(id),
              let provider = object["provider"] as? String, let displayName = object["displayName"] as? String,
              let issuer = object["issuer"] as? String, let resource = object["resource"] as? String,
              let account = object["account"] as? [String: Any], let accountID = account["id"] as? String,
              let accountName = account["name"] as? String,
              let site = object["site"] as? [String: Any], let cloudID = site["cloudId"] as? String,
              let siteURL = site["url"] as? String, let siteName = site["name"] as? String,
              let scopes = object["grantedScopes"] as? [String], let paused = IntegrationJSON.bool(object["paused"]),
              let revision = IntegrationJSON.int(object["revision"]), let createdAt = object["createdAt"] as? String,
              let grantList = object["grants"] as? [Any] else { return nil }
        let grants = grantList.compactMap(IntegrationGrant.init(json:))
        guard grants.count == grantList.count else { return nil }
        self.init(id: id, provider: provider, displayName: displayName, issuer: issuer, resource: resource,
                  accountID: accountID, accountName: accountName, accountEmail: account["email"] as? String, cloudID: cloudID,
                  siteURL: siteURL, siteName: siteName, grantedScopes: scopes, paused: paused, revision: revision,
                  createdAt: createdAt, grants: grants)
    }

    /// The grant of a Zeus project, by its ID and instance (both must match).
    func grant(project: String, instance: String) -> IntegrationGrant? {
        grants.first { $0.project == project && $0.instance == instance }
    }
}

enum IntegrationIDs {
    static func newConnection() -> String { "c-" + IntegrationRandom.hex(8) }
    static func newAttempt() -> String { "a-" + IntegrationRandom.hex(8) }

    static func isConnection(_ text: String) -> Bool { matches(text, prefix: "c-") }
    static func isAttempt(_ text: String) -> Bool { matches(text, prefix: "a-") }

    private static func matches(_ text: String, prefix: String) -> Bool {
        guard text.hasPrefix(prefix), text.count == prefix.count + 16 else { return false }
        return text.dropFirst(prefix.count).allSatisfy { ("0" ... "9").contains($0) || ("a" ... "f").contains($0) }
    }
}

/// The body of the registry: what the MAC covers.
struct RegistryBody: Equatable {
    var revision: Int
    var connections: [IntegrationConnection]

    static let empty = RegistryBody(revision: 0, connections: [])

    var json: [String: Any] { ["revision": revision, "connections": connections.map(\.json)] }

    init(revision: Int, connections: [IntegrationConnection]) {
        self.revision = revision
        self.connections = connections
    }

    init?(json: Any?) {
        guard let object = json as? [String: Any], let revision = IntegrationJSON.int(object["revision"]),
              let list = object["connections"] as? [Any] else { return nil }
        let connections = list.compactMap(IntegrationConnection.init(json:))
        guard connections.count == list.count else { return nil }
        self.init(revision: revision, connections: connections)
    }

    func connection(_ id: String) -> IntegrationConnection? { connections.first { $0.id == id } }
}

/// The `registry-key` Keychain item: the MAC key and the revision of the last write.
struct RegistryKeyItem: Equatable {
    var key: Data
    var revision: Int

    var data: Data {
        Data(IntegrationJSON.text(["version": 1, "key": key.base64EncodedString(), "revision": revision]).utf8)
    }

    init(key: Data, revision: Int) {
        self.key = key
        self.revision = revision
    }

    /// An item that does not parse is not a key: the registry is then damaged, and only a reset writes a new item.
    struct Unreadable: Error {}

    /// The item of the stored data. Throws `Unreadable` for data that does not parse.
    init(stored data: Data) throws {
        guard let object = IntegrationJSON.object(data), IntegrationJSON.int(object["version"]) == 1,
              let text = object["key"] as? String, let key = Data(base64Encoded: text), key.count == 32,
              let revision = IntegrationJSON.int(object["revision"]), revision >= 0, revision < Int.max else { throw Unreadable() }
        self.init(key: key, revision: revision)
    }
}

/// Where the registry key lives: the Keychain in the app, memory in the unit test.
protocol RegistryKeyStore: AnyObject {
    /// The item, nil when there is none. Throws `keychain-unavailable` when the Keychain is locked or macOS did not give it,
    /// and `RegistryKeyItem.Unreadable` for an item that does not parse.
    func readRegistryKey() throws -> RegistryKeyItem?
    func writeRegistryKey(_ item: RegistryKeyItem) throws
    func deleteRegistryKey() throws
}

/// The registry file with its MAC. Only the broker's serial queue uses it.
final class IntegrationRegistryStore {
    enum State: String {
        case ok
        case keychainUnavailable = "keychain-unavailable"
        case damaged
        case newer
        case unreadable
    }

    let path: String
    private let keys: RegistryKeyStore

    init(path: String, keys: RegistryKeyStore) {
        self.path = path
        self.keys = keys
    }

    /// Reads and checks the registry. A state other than `ok` gives no body.
    func read() -> (State, RegistryBody?) {
        let file = IntegrationFiles.read(path)
        let item: RegistryKeyItem?
        var keyUnreadable = false
        do { item = try keys.readRegistryKey() } catch is RegistryKeyItem.Unreadable {
            item = nil
            keyUnreadable = true
        } catch {
            return (.keychainUnavailable, nil)
        }
        let data: Data
        switch file {
        case .unreadable: return (.unreadable, nil)
        case .missing where keyUnreadable: return (.damaged, nil)
        // A removed file only removes access: an empty registry that keeps counting from the revision of the item.
        case .missing: return (.ok, RegistryBody(revision: item?.revision ?? 0, connections: []))
        case let .data(content): data = content
        }
        guard let object = IntegrationJSON.object(data), let version = IntegrationJSON.int(object["version"]) else { return (.damaged, nil) }
        if version > 1 { return (.newer, nil) }
        guard version == 1, let macText = object["mac"] as? String, let mac = Base64URL.decode(macText),
              let bodyObject = object["body"], let item,
              let canonical = try? IntegrationJSON.canonical(bodyObject),
              IntegrationCrypto.equal(IntegrationCrypto.hmac(key: item.key, canonical), mac),
              let body = RegistryBody(json: bodyObject) else { return (.damaged, nil) }
        if body.revision < item.revision { return (.damaged, nil) }
        if body.revision > item.revision {
            // A stop between the file write and the Keychain write: the file is newer and its MAC is valid.
            try? keys.writeRegistryKey(RegistryKeyItem(key: item.key, revision: body.revision))
        }
        return (.ok, body)
    }

    /// Writes `body` with the next revision: the file first, then the revision in the Keychain item.
    /// Call only after a `read` that gave `ok`.
    @discardableResult
    func write(_ body: RegistryBody) throws -> RegistryBody {
        guard body.connections.allSatisfy({ connection in
            connection.grants.allSatisfy { $0.confluenceSpaces.count <= IntegrationGrants.maxConfluenceSpaces }
        }) else { throw IntegrationError.invalid("confluenceSpaces", "has more than 50 items") }
        guard body.connections.allSatisfy({ connection in
            connection.grants.allSatisfy {
                $0.sharepointSites.count <= IntegrationGrants.maxSharePointSites && $0.oneDriveFolders.count <= IntegrationGrants.maxOneDriveFolders
            }
        }) else { throw IntegrationError.invalid("sharepointSites", "has more than 50 items") }
        var next = body
        let existing = try keys.readRegistryKey()
        let item = existing ?? RegistryKeyItem(key: Data(IntegrationRandom.bytes(32)), revision: 0)
        next.revision = max(body.revision, item.revision) + 1
        if existing == nil { try keys.writeRegistryKey(item) }
        let bodyJSON = next.json
        let mac = IntegrationCrypto.hmac(key: item.key, try IntegrationJSON.canonical(bodyJSON))
        let file: [String: Any] = ["version": 1, "body": bodyJSON, "mac": Base64URL.encode(mac)]
        let data = try JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try IntegrationFiles.writeAtomically(data, to: path)
        try keys.writeRegistryKey(RegistryKeyItem(key: item.key, revision: next.revision))
        return next
    }

    /// Reset: deletes the file and the key item.
    func reset() throws {
        unlink(path)
        try keys.deleteRegistryKey()
    }
}

/// Grant changes (docs/integrations.md, "Grants").
enum IntegrationGrants {
    static let maxJiraProjects = 50
    static let maxConfluenceSpaces = 50
    static let maxSharePointSites = 50
    static let maxOneDriveFolders = 50

    enum Change: Equatable {
        /// Only removes: applies at once.
        case decrease
        /// Adds the Zeus project or a Jira project: needs the grant sheet. The IDs that the change adds.
        case increase(added: [String])
        case none
    }

    /// The change from the current grant (nil: none) to the new list of Jira project IDs.
    static func change(current: IntegrationGrant?, to ids: [String]) -> Change {
        change(before: Set(current?.jiraProjects.map(\.id) ?? []), to: ids, hasGrant: current != nil)
    }

    /// The same for the Confluence space IDs.
    static func changeSpaces(current: IntegrationGrant?, to ids: [String]) -> Change {
        change(before: Set(current?.confluenceSpaces.map(\.id) ?? []), to: ids, hasGrant: current != nil)
    }

    /// The same for the SharePoint site IDs and the OneDrive folder IDs of a Microsoft grant.
    static func changeSites(current: IntegrationGrant?, to ids: [String]) -> Change {
        change(before: Set(current?.sharepointSites.map(\.id) ?? []), to: ids, hasGrant: current != nil)
    }

    static func changeFolders(current: IntegrationGrant?, to ids: [String]) -> Change {
        change(before: Set(current?.oneDriveFolders.map(\.id) ?? []), to: ids, hasGrant: current != nil)
    }

    private static func change(before: Set<String>, to ids: [String], hasGrant: Bool) -> Change {
        let after = Set(ids)
        if after == before { return .none }
        if !hasGrant, !after.isEmpty { return .increase(added: ids.filter { !before.contains($0) }) }
        let added = ids.filter { !before.contains($0) }
        return added.isEmpty ? .decrease : .increase(added: added)
    }
}
