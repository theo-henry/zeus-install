import Foundation

// The live state of each connection in this app run: the access token (memory only), the refresh token after its first
// read, the MCP client, and the state that the page and `list_connections` show.

/// A result that another queue fills.
final class ResultBox<T> {
    var result: Result<T, Error> = .failure(IntegrationError("keychain-unavailable"))
}

/// Keychain access off the main queue with a wait limit: a read that waits more than 60 seconds for a macOS question gives
/// `keychain-unavailable` to its caller; the read goes on, and a later read uses its result.
final class TimedKeychain: RegistryKeyStore, ConnectionSecretStore {
    private let inner: RegistryKeyStore & ConnectionSecretStore
    private let queue = DispatchQueue(label: "zeus.integrations.keychain")
    private let lock = NSLock()
    private let limit: TimeInterval
    /// Results of reads that ended after their caller stopped waiting, and of each read and write since (a cache).
    private var registryKey: RegistryKeyItem??
    private var secrets: [String: ConnectionSecret?] = [:]

    init(_ inner: RegistryKeyStore & ConnectionSecretStore, limit: TimeInterval = 60) {
        self.inner = inner
        self.limit = limit
    }

    /// Runs `body` on the Keychain queue and waits at most `limit`. `keep` runs when `body` succeeds, also after the
    /// caller stopped waiting, so that a late answer serves the next call.
    private func timed<T>(_ body: @escaping () throws -> T, keep: @escaping (T) -> Void = { _ in }) throws -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            do {
                let value = try body()
                keep(value)
                box.result = .success(value)
            } catch {
                box.result = .failure(error)
            }
            done.signal()
        }
        if done.wait(timeout: .now() + limit) == .timedOut { throw IntegrationError("keychain-unavailable") }
        return try box.result.get()
    }

    /// Forgets the cache, so that the next read asks the Keychain (after a reset, or to see a locked Keychain again).
    func forget() {
        lock.lock()
        registryKey = nil
        secrets = [:]
        lock.unlock()
    }

    func readRegistryKey() throws -> RegistryKeyItem? {
        lock.lock()
        if let cached = registryKey { lock.unlock(); return cached }
        lock.unlock()
        return try timed({ [inner] in try inner.readRegistryKey() }, keep: { [weak self] item in
            guard let self else { return }
            self.lock.lock()
            self.registryKey = .some(item)
            self.lock.unlock()
        })
    }

    func writeRegistryKey(_ item: RegistryKeyItem) throws {
        try timed { [inner] in try inner.writeRegistryKey(item) }
        lock.lock()
        registryKey = .some(item)
        lock.unlock()
    }

    func deleteRegistryKey() throws {
        try timed { [inner] in try inner.deleteRegistryKey() }
        lock.lock()
        registryKey = .some(nil)
        lock.unlock()
    }

    func secretConnections() throws -> [String] {
        try timed { [inner] in try inner.secretConnections() }
    }

    func readSecret(_ connection: String) throws -> ConnectionSecret? {
        lock.lock()
        if let cached = secrets[connection] { lock.unlock(); return cached }
        lock.unlock()
        return try timed({ [inner] in try inner.readSecret(connection) }, keep: { [weak self] secret in
            guard let self else { return }
            self.lock.lock()
            self.secrets[connection] = .some(secret)
            self.lock.unlock()
        })
    }

    func writeSecret(_ secret: ConnectionSecret, siteName: String) throws {
        try timed { [inner] in try inner.writeSecret(secret, siteName: siteName) }
        lock.lock()
        secrets[secret.connection] = .some(secret)
        lock.unlock()
    }

    func deleteSecret(_ connection: String) throws {
        try timed { [inner] in try inner.deleteSecret(connection) }
        lock.lock()
        secrets[connection] = .some(nil)
        lock.unlock()
    }
}

/// The provider side of the connections.
final class ConnectionRuntimes {
    final class Runtime {
        var accessToken: String?
        var expiresAt = Date.distantPast
        var client: AtlassianMCPClient
        /// The state for the page (`idle` until a check or a call succeeds in this app run).
        var state = "idle"
        var rateLimitedUntil: Date?
        var checkedAt: String?
        /// The tool-shape check passed for the current access token.
        var shapeChecked = false
        var confluenceChecked = false
        /// Refreshes of this connection run one at a time.
        let refreshLock = NSLock()

        init(client: AtlassianMCPClient) { self.client = client }
    }

    private let lock = NSLock()
    /// The rotated refresh token of a refresh and the removal of a sign-out or a reset change the Keychain item one at a time.
    private let secretLock = NSLock()
    private var runtimes: [String: Runtime] = [:]
    private var endpoints: [String: OAuthEndpoints] = [:]
    let http: IntegrationHTTPClient
    let secrets: ConnectionSecretStore
    let resource: URL
    let pin: HostPin
    let microsoft: MicrosoftEndpoints

    init(http: IntegrationHTTPClient, secrets: ConnectionSecretStore, resource: URL, pin: HostPin,
         microsoft: MicrosoftEndpoints = .release(clientID: MicrosoftBinding.builtInClientID)) {
        self.microsoft = microsoft
        self.http = http
        self.secrets = secrets
        self.resource = resource
        self.pin = pin
    }

    func runtime(_ id: String) -> Runtime {
        lock.lock()
        defer { lock.unlock() }
        if let runtime = runtimes[id] { return runtime }
        let runtime = Runtime(client: AtlassianMCPClient(resource: resource, http: http))
        runtimes[id] = runtime
        return runtime
    }

    func forget(_ id: String) {
        lock.lock()
        runtimes[id] = nil
        lock.unlock()
    }

    /// Sign-out and reset: forgets the connection and removes its Keychain item. Returns the item that it removed, for the
    /// revocation. A refresh that ends later can not write the item again (`accessToken`).
    func remove(_ id: String) -> ConnectionSecret? {
        secretLock.lock()
        defer { secretLock.unlock() }
        forget(id)
        let secret = try? secrets.readSecret(id)
        try? secrets.deleteSecret(id)
        return secret
    }

    func forgetAll() {
        lock.lock()
        runtimes = [:]
        lock.unlock()
    }

    /// The state of a connection for the page and `list_connections`, with the seconds left in `rate-limited`.
    func state(_ connection: IntegrationConnection, connecting: Bool) -> (state: String, retryAfter: Int?, checkedAt: String?) {
        if connection.paused { return ("paused", nil, nil) }
        if connecting { return ("connecting", nil, nil) }
        let runtime = self.runtime(connection.id)
        lock.lock()
        defer { lock.unlock() }
        if runtime.state == "rate-limited", let until = runtime.rateLimitedUntil {
            let left = Int(until.timeIntervalSinceNow.rounded(.up))
            if left > 0 { return ("rate-limited", left, runtime.checkedAt) }
            runtime.state = runtime.checkedAt == nil ? "idle" : "ready"
        }
        return (runtime.state, nil, runtime.checkedAt)
    }

    func setState(_ id: String, _ state: String, retryAfter: Int? = nil, checked: Bool = false) {
        let runtime = self.runtime(id)
        lock.lock()
        runtime.state = state
        runtime.rateLimitedUntil = retryAfter.map { Date().addingTimeInterval(TimeInterval($0)) }
        if checked { runtime.checkedAt = IntegrationTime.string() }
        lock.unlock()
    }

    /// The state that an error leaves. `offline` and `rate-limited` never mean that the consultant is signed out.
    func record(_ id: String, error: IntegrationError) {
        switch error.code {
        case "needs-sign-in", "approval-needed", "provider-changed", "keychain-unavailable", "offline":
            setState(id, error.code)
        case "rate-limited":
            if case let .int(seconds)? = error.extra["retryAfter"] { setState(id, "rate-limited", retryAfter: seconds) }
        default: break
        }
    }

    /// Seconds left in `rate-limited`, else nil.
    func rateLimitLeft(_ id: String) -> Int? {
        let runtime = self.runtime(id)
        lock.lock()
        defer { lock.unlock() }
        guard runtime.state == "rate-limited", let until = runtime.rateLimitedUntil else { return nil }
        let left = Int(until.timeIntervalSinceNow.rounded(.up))
        return left > 0 ? left : nil
    }

    // MARK: Endpoints and tokens

    func remember(_ endpoints: OAuthEndpoints) {
        lock.lock()
        self.endpoints[endpoints.issuer] = endpoints
        lock.unlock()
    }

    /// The endpoints of an issuer: from the sign-in of this app run, else a new discovery.
    func endpoints(issuer: String) throws -> OAuthEndpoints {
        lock.lock()
        let known = endpoints[issuer]
        lock.unlock()
        if let known { return known }
        let found = try IntegrationOAuth.discover(resource: resource, pin: pin, http: http)
        guard IntegrationOAuth.trimmed(found.issuer) == IntegrationOAuth.trimmed(issuer) else { throw IntegrationError("provider-changed") }
        remember(found)
        return found
    }

    /// Sets the tokens of a sign-in (the refresh token is already in the Keychain).
    func signedIn(_ id: String, tokens: OAuthTokens) {
        let runtime = self.runtime(id)
        lock.lock()
        runtime.accessToken = tokens.access
        runtime.expiresAt = tokens.expiresAt
        runtime.shapeChecked = true
        runtime.confluenceChecked = false
        runtime.client.reset()
        lock.unlock()
    }

    /// An access token with at least 60 seconds left: from memory, else a refresh with the Keychain refresh token.
    /// A refreshed refresh token goes into the Keychain before the new access token is used.
    func accessToken(_ connection: IntegrationConnection, forceRefresh: Bool = false) throws -> (AtlassianMCPClient, String) {
        // A cached Graph token must never reach Atlassian's server, nor an Atlassian token Graph.
        guard connection.provider != MicrosoftBinding.providerID else { throw IntegrationError("unknown-connection") }
        let runtime = self.runtime(connection.id)
        runtime.refreshLock.lock()
        defer { runtime.refreshLock.unlock() }
        lock.lock()
        if !forceRefresh, let token = runtime.accessToken, runtime.expiresAt.timeIntervalSinceNow > 60 {
            lock.unlock()
            return (runtime.client, token)
        }
        lock.unlock()
        guard let secret = try secrets.readSecret(connection.id) else { throw IntegrationError("needs-sign-in") }
        guard secret.matches(connection) else { throw IntegrationError("needs-sign-in") }
        let endpoints = try self.endpoints(issuer: connection.issuer)
        let tokens = try IntegrationOAuth.refresh(token: endpoints.token, client: secret.clientID, refreshToken: secret.refreshToken,
                                                  resource: connection.resource, http: http)
        if let rotated = tokens.refresh, rotated != secret.refreshToken {
            var updated = secret
            updated.refreshToken = rotated
            updated.savedAt = IntegrationTime.string()
            secretLock.lock()
            defer { secretLock.unlock() }
            guard (try? secrets.readSecret(connection.id))?.refreshToken == secret.refreshToken else {
                if let revocation = endpoints.revocation {
                    IntegrationOAuth.revoke(revocation, client: secret.clientID, refreshToken: rotated, http: http)
                }
                throw IntegrationError("needs-sign-in")
            }
            try secrets.writeSecret(updated, siteName: connection.siteName)
        }
        lock.lock()
        runtime.accessToken = tokens.access
        runtime.expiresAt = tokens.expiresAt
        runtime.shapeChecked = false
        runtime.confluenceChecked = false
        runtime.client.reset()
        lock.unlock()
        return (runtime.client, tokens.access)
    }

    /// The Microsoft form of `accessToken`: Entra has no discovery here and no resource parameter, and the organization is the
    /// connection's `cloudID` (the `tid` of its sign-in).
    func graphToken(_ connection: IntegrationConnection, forceRefresh: Bool = false) throws -> String {
        guard connection.provider == MicrosoftBinding.providerID else { throw IntegrationError("unknown-connection") }
        let runtime = self.runtime(connection.id)
        runtime.refreshLock.lock()
        defer { runtime.refreshLock.unlock() }
        lock.lock()
        if !forceRefresh, let token = runtime.accessToken, runtime.expiresAt.timeIntervalSinceNow > 60 {
            lock.unlock()
            return token
        }
        lock.unlock()
        guard let secret = try secrets.readSecret(connection.id), secret.matches(connection) else { throw IntegrationError("needs-sign-in") }
        let tokens = try MicrosoftOAuth.refresh(microsoft, tenant: connection.cloudID, clientID: secret.clientID,
                                                refreshToken: secret.refreshToken, http: http)
        if let rotated = tokens.refresh, rotated != secret.refreshToken {
            var updated = secret
            updated.refreshToken = rotated
            updated.savedAt = IntegrationTime.string()
            secretLock.lock()
            defer { secretLock.unlock() }
            // A sign-out that ran during the refresh removed the item; the rotated token must not bring it back.
            guard (try? secrets.readSecret(connection.id))?.refreshToken == secret.refreshToken else { throw IntegrationError("needs-sign-in") }
            try secrets.writeSecret(updated, siteName: connection.siteName)
        }
        lock.lock()
        runtime.accessToken = tokens.access
        runtime.expiresAt = tokens.expiresAt
        lock.unlock()
        return tokens.access
    }

    /// Runs `body` with a Graph access token; HTTP 401 refreshes once, and a second 401 is `needs-sign-in`.
    func withGraph<T>(_ connection: IntegrationConnection, graph: MicrosoftGraphClient, _ body: (String) throws -> T) throws -> T {
        var refreshed = false
        while true {
            let token = try graphToken(connection, forceRefresh: refreshed)
            do { return try body(token) } catch is MicrosoftGraphClient.Unauthorized {
                if refreshed { throw IntegrationError("needs-sign-in") }
                refreshed = true
            }
        }
    }

    /// Runs `body` with an access token. HTTP 401 refreshes once; a second 401 is `needs-sign-in`. Before the first call
    /// with a token, the tool-shape check runs; a failed check is `provider-changed` and calls nothing.
    func withAccess<T>(_ connection: IntegrationConnection, confluence: Bool = false, _ body: (AtlassianMCPClient, String) throws -> T) throws -> T {
        guard connection.provider != MicrosoftBinding.providerID else { throw IntegrationError("unknown-connection") }
        var refreshed = false
        while true {
            let (client, token) = try accessToken(connection, forceRefresh: refreshed)
            do {
                let runtime = self.runtime(connection.id)
                lock.lock()
                let checked = runtime.shapeChecked
                lock.unlock()
                if !checked {
                    guard AtlassianBinding.toolShapeIsValid(try client.listTools(token: token)) else {
                        throw IntegrationError("provider-changed")
                    }
                    lock.lock()
                    runtime.shapeChecked = true
                    lock.unlock()
                }
                if confluence {
                    // A connection made before Confluence was offered lacks its scopes: it needs one Reconnect, and Jira is not affected.
                    guard AtlassianBinding.hasConfluenceScopes(connection.grantedScopes) else { throw IntegrationError("reconnect-needed") }
                    lock.lock()
                    let confluenceChecked = runtime.confluenceChecked
                    lock.unlock()
                    if !confluenceChecked {
                        guard AtlassianBinding.toolShapeIsValid(try client.listTools(token: token), confluence: true) else {
                            throw IntegrationError("confluence-changed")
                        }
                        lock.lock()
                        runtime.confluenceChecked = true
                        lock.unlock()
                    }
                }
                if confluence {
                    // A 403 on a Confluence call means the administrator blocks Confluence only. `approval-needed` would be recorded as
                    // the state of the connection, and the broker refuses every Jira call in that state.
                    do { return try body(client, token) } catch let error as IntegrationError where error.code == "approval-needed" {
                        throw IntegrationError("confluence-blocked")
                    }
                }
                return try body(client, token)
            } catch is AtlassianMCPClient.Unauthorized {
                if refreshed { throw IntegrationError("needs-sign-in") }
                refreshed = true
            }
        }
    }
}
