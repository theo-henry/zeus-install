import Foundation
import Security

// The Keychain items of the integrations (docs/integrations.md, "Keychain items"): generic passwords in the login keychain,
// service `io.github.theo-henry.zeus.integrations`, each with an access list that trusts only the app.

/// The sign-in of one connection (`connection.<ID>.read`).
struct ConnectionSecret: Equatable {
    var connection: String
    var provider: String
    var issuer: String
    var resource: String
    var clientID: String
    var accountID: String
    var cloudID: String
    var refreshToken: String
    var savedAt: String

    var data: Data {
        Data(IntegrationJSON.text([
            "version": 1, "connection": connection, "provider": provider, "issuer": issuer, "resource": resource,
            "clientId": clientID, "accountId": accountID, "cloudId": cloudID, "grantClass": "read",
            "refreshToken": refreshToken, "savedAt": savedAt,
        ]).utf8)
    }

    init(connection: String, provider: String, issuer: String, resource: String, clientID: String, accountID: String,
         cloudID: String, refreshToken: String, savedAt: String) {
        self.connection = connection
        self.provider = provider
        self.issuer = issuer
        self.resource = resource
        self.clientID = clientID
        self.accountID = accountID
        self.cloudID = cloudID
        self.refreshToken = refreshToken
        self.savedAt = savedAt
    }

    init?(data: Data) {
        guard let object = IntegrationJSON.object(data), IntegrationJSON.int(object["version"]) == 1,
              object["grantClass"] as? String == "read",
              let connection = object["connection"] as? String, let provider = object["provider"] as? String,
              let issuer = object["issuer"] as? String, let resource = object["resource"] as? String,
              let clientID = object["clientId"] as? String, let accountID = object["accountId"] as? String,
              let cloudID = object["cloudId"] as? String, let refreshToken = object["refreshToken"] as? String,
              let savedAt = object["savedAt"] as? String else { return nil }
        self.init(connection: connection, provider: provider, issuer: issuer, resource: resource, clientID: clientID,
                  accountID: accountID, cloudID: cloudID, refreshToken: refreshToken, savedAt: savedAt)
    }

    /// The item belongs to this registry entry.
    func matches(_ entry: IntegrationConnection) -> Bool {
        connection == entry.id && provider == entry.provider && issuer == entry.issuer && accountID == entry.accountID
            && cloudID == entry.cloudID
    }
}

/// Where the connection sign-ins live: the Keychain in the app, memory in the unit test.
protocol ConnectionSecretStore: AnyObject {
    /// The connection IDs of the items that exist (their attributes only, never their data).
    func secretConnections() throws -> [String]
    /// The item, nil when there is none. Throws `keychain-unavailable`.
    func readSecret(_ connection: String) throws -> ConnectionSecret?
    func writeSecret(_ secret: ConnectionSecret, siteName: String) throws
    func deleteSecret(_ connection: String) throws
}

final class IntegrationKeychain: RegistryKeyStore, ConnectionSecretStore {
    static let service = "io.github.theo-henry.zeus.integrations"

    private let keychain: SecKeychain?
    /// Debug builds: a needed macOS question becomes `keychain-unavailable` (`ZEUS_APP_TEST_KEYCHAIN_NO_UI=1`).
    private let noUserInterface: Bool

    init(keychain: SecKeychain? = nil, noUserInterface: Bool = false) {
        self.keychain = keychain
        self.noUserInterface = noUserInterface
    }

    /// The login keychain. Debug builds: `testKeychain` names a keychain file of a test instead.
    static func make(testKeychain: String?, noUserInterface: Bool) -> IntegrationKeychain {
        if let testKeychain, !testKeychain.isEmpty {
            var keychain: SecKeychain?
            if SecKeychainOpen(testKeychain, &keychain) == errSecSuccess, let keychain {
                return IntegrationKeychain(keychain: keychain, noUserInterface: noUserInterface)
            }
        }
        return IntegrationKeychain(noUserInterface: noUserInterface)
    }

    // MARK: Registry key

    func readRegistryKey() throws -> RegistryKeyItem? {
        guard let data = try read(account: "registry-key") else { return nil }
        // An item that does not parse is not a key: the registry is then damaged, and the reset writes a new one.
        return RegistryKeyItem(data: data) ?? RegistryKeyItem(key: Data(), revision: Int.max)
    }

    func writeRegistryKey(_ item: RegistryKeyItem) throws {
        try write(account: "registry-key", label: "Zeus integrations settings key", data: item.data)
    }

    func deleteRegistryKey() throws { try delete(account: "registry-key") }

    // MARK: Connections

    func secretConnections() throws -> [String] {
        try withInteraction {
            var search: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
                                         kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
            if let keychain { search[kSecMatchSearchList as String] = [keychain] as CFArray }
            var items: CFTypeRef?
            let status = SecItemCopyMatching(search as CFDictionary, &items)
            if status == errSecItemNotFound { return [] }
            guard status == errSecSuccess, let list = items as? [[String: Any]] else { throw IntegrationError("keychain-unavailable") }
            return list.compactMap { item in
                guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix("connection."),
                      account.hasSuffix(".read") else { return nil }
                return String(account.dropFirst("connection.".count).dropLast(".read".count))
            }
        }
    }

    func readSecret(_ connection: String) throws -> ConnectionSecret? {
        guard let data = try read(account: "connection.\(connection).read") else { return nil }
        return ConnectionSecret(data: data)
    }

    func writeSecret(_ secret: ConnectionSecret, siteName: String) throws {
        try write(account: "connection.\(secret.connection).read", label: "Zeus integration: Atlassian (\(siteName))", data: secret.data)
    }

    func deleteSecret(_ connection: String) throws { try delete(account: "connection.\(connection).read") }

    // MARK: Items

    private func query(account: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: Self.service,
                                    kSecAttrAccount as String: account]
        if let keychain { query[kSecMatchSearchList as String] = [keychain] as CFArray }
        return query
    }

    /// Runs `body` with macOS questions off when the test asks for it. The setting is global to the process, so the
    /// reads and writes of this class run one at a time.
    private static let interactionLock = NSLock()

    private func withInteraction<T>(_ body: () throws -> T) rethrows -> T {
        guard noUserInterface else { return try body() }
        Self.interactionLock.lock()
        defer { Self.interactionLock.unlock() }
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        return try body()
    }

    private func read(account: String) throws -> Data? {
        try withInteraction {
            var search = query(account: account)
            search[kSecReturnData as String] = true
            search[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(search as CFDictionary, &item)
            switch status {
            case errSecSuccess: return item as? Data
            case errSecItemNotFound: return nil
            default:
                IntegrationTrace.log("keychain read refused (\(status))")
                throw IntegrationError("keychain-unavailable")
            }
        }
    }

    private func write(account: String, label: String, data: Data) throws {
        try withInteraction {
            // An item that exists keeps its access list: only its data changes.
            let update = SecItemUpdate(query(account: account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if update == errSecSuccess { return }
            guard update == errSecItemNotFound else {
                IntegrationTrace.log("keychain update refused (\(update))")
                throw IntegrationError("keychain-unavailable")
            }
            var me: SecTrustedApplication?
            var access: SecAccess?
            guard SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me,
                  SecAccessCreate(label as CFString, [me] as CFArray, &access) == errSecSuccess, let access
            else { throw IntegrationError("keychain-unavailable") }
            var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: Self.service,
                                       kSecAttrAccount as String: account,
                                       kSecAttrLabel as String: label,
                                       kSecAttrAccess as String: access,
                                       kSecValueData as String: data]
            if let keychain { item[kSecUseKeychain as String] = keychain }
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else {
                IntegrationTrace.log("keychain add refused (\(status))")
                throw IntegrationError("keychain-unavailable")
            }
        }
    }

    private func delete(account: String) throws {
        try withInteraction {
            let status = SecItemDelete(query(account: account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                IntegrationTrace.log("keychain delete refused (\(status))")
                throw IntegrationError("keychain-unavailable")
            }
        }
    }
}

/// Memory stores for the unit test.
final class MemoryIntegrationKeys: RegistryKeyStore, ConnectionSecretStore {
    var registryKey: RegistryKeyItem?
    var secrets: [String: ConnectionSecret] = [:]
    var locked = false

    func readRegistryKey() throws -> RegistryKeyItem? {
        if locked { throw IntegrationError("keychain-unavailable") }
        return registryKey
    }

    func writeRegistryKey(_ item: RegistryKeyItem) throws {
        if locked { throw IntegrationError("keychain-unavailable") }
        registryKey = item
    }

    func deleteRegistryKey() throws {
        if locked { throw IntegrationError("keychain-unavailable") }
        registryKey = nil
    }

    func secretConnections() throws -> [String] {
        if locked { throw IntegrationError("keychain-unavailable") }
        return Array(secrets.keys)
    }

    func readSecret(_ connection: String) throws -> ConnectionSecret? {
        if locked { throw IntegrationError("keychain-unavailable") }
        return secrets[connection]
    }

    func writeSecret(_ secret: ConnectionSecret, siteName: String) throws {
        if locked { throw IntegrationError("keychain-unavailable") }
        secrets[secret.connection] = secret
    }

    func deleteSecret(_ connection: String) throws {
        if locked { throw IntegrationError("keychain-unavailable") }
        secrets[connection] = nil
    }
}
