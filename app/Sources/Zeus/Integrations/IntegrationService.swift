import Foundation

// The operations of Settings > Integrations on the broker (docs/integrations.md, "Settings page bridge"): sign-in, check,
// resources, grants, pause, rename, sign-out, and reset. The native sheets that guard each access increase are in
// `IntegrationCenter`; these functions run after the sheet, off the main queue.

extension IntegrationBroker {
    // MARK: Registry changes

    /// Reads the registry, applies `change` to the body, and writes it, on the broker queue. `registry-error` when the
    /// registry is not `ok`.
    @discardableResult
    func modify(_ change: (inout RegistryBody) throws -> Void) throws -> RegistryBody {
        try queue.sync {
            let (state, body) = registry.read()
            guard state == .ok, var body else { throw IntegrationError("registry-error") }
            try change(&body)
            return try registry.write(body)
        }
    }

    func readRegistry() -> (IntegrationRegistryStore.State, RegistryBody?) { queue.sync { registry.read() } }

    // MARK: Sign-in

    /// Starts a sign-in after the connect or reconnect sheet. `progress` gets each `integration-connect-progress` event
    /// (any queue). Returns the attempt ID at once; the sign-in runs on the work queue.
    func signIn(provider: String, reconnect: IntegrationConnection?, organization: String? = nil, progress: @escaping ([String: Any]) -> Void) -> String {
        let attempt = SignInAttempt(provider: provider, connection: reconnect?.id)
        if let older = signIns.start(attempt) {
            older.cancel()
            older.phase = "cancelled"
            progress(event(older, phase: "cancelled"))
        }
        work.async { [self] in
            let started = Date()
            let op = reconnect == nil ? "connect" : "reconnect"
            do {
                let (connection, notice) = provider == MicrosoftBinding.providerID
                    ? try runMicrosoftSignIn(attempt, reconnect: reconnect, organization: organization, progress: progress)
                    : try runSignIn(attempt, reconnect: reconnect, progress: progress)
                attempt.phase = "done"
                progress(event(attempt, phase: "done", connection: connection, notice: notice))
                audit.record(op: op, connection: connection, outcome: "ok", ms: Int(Date().timeIntervalSince(started) * 1000))
            } catch {
                let failure = ((error as? IntegrationError) ?? IntegrationError("provider-error")).forProvider(provider)
                if attempt.cancelled {
                    if attempt.phase != "cancelled" {
                        attempt.phase = "cancelled"
                        progress(event(attempt, phase: "cancelled"))
                    }
                    audit.record(op: op, connection: reconnect?.id, outcome: "cancelled")
                } else {
                    attempt.phase = "failed"
                    progress(event(attempt, phase: "failed", error: failure))
                    audit.record(op: op, connection: reconnect?.id, outcome: failure.code)
                }
            }
            attempt.listener?.cancel()
            signIns.end(attempt)
            notifyMain()
        }
        return attempt.id
    }

    private func notifyMain() {
        guard let onChange else { return }
        DispatchQueue.main.async(execute: onChange)
    }

    func event(_ attempt: SignInAttempt, phase: String, connection: String? = nil, notice: String? = nil,
               error: IntegrationError? = nil, sites: [[String: Any]]? = nil) -> [String: Any] {
        var event: [String: Any] = ["type": "integration-connect-progress", "attempt": attempt.id, "provider": attempt.provider,
                                    "connection": connection ?? attempt.connection as Any? ?? NSNull(), "phase": phase,
                                    "notice": notice as Any? ?? NSNull(),
                                    "error": error.map { ["code": $0.code, "message": $0.message] as [String: Any] } as Any? ?? NSNull()]
        if let sites { event["sites"] = sites }
        return event
    }

    /// The sign-in steps (docs/integrations.md, "Sign-in"). Returns the connection ID and the notice.
    private func runSignIn(_ attempt: SignInAttempt, reconnect: IntegrationConnection?,
                           progress: @escaping ([String: Any]) -> Void) throws -> (String, String?) {
        // 2, 3: discovery and its checks.
        let endpoints = try IntegrationOAuth.discover(resource: resource, pin: pin, http: http)
        connections.remember(endpoints)
        if attempt.cancelled { throw IntegrationError("cancelled") }
        // 4, 5: the loopback listener, then the registration of this attempt.
        let listener = try LoopbackListener()
        attempt.listener = listener
        let redirect = listener.redirectURI
        let client = try IntegrationOAuth.register(endpoints, redirect: redirect, http: http)
        // 6: the authorization URL in the system browser. The sign-in must end within 5 minutes from here.
        let deadline = Date().addingTimeInterval(300)
        let state = IntegrationRandom.base64url(32)
        let pkce = PKCE.make()
        guard let url = IntegrationOAuth.authorizationURL(endpoints, client: client, redirect: redirect, state: state, pkce: pkce,
                                                         resource: resource.absoluteString, scopes: AtlassianBinding.readScopes)
        else { throw IntegrationError("provider-error") }
        if attempt.cancelled { throw IntegrationError("cancelled") }
        progress(event(attempt, phase: "browser"))
        if config.followBrowser {
            // Debug builds: the app fetches the URL and follows its redirects to the listener, as a browser would.
            work.async { URLSession.shared.dataTask(with: url).resume() }
        } else {
            DispatchQueue.main.async { self.config.openBrowser(url) }
        }
        // 7: the callback.
        guard let query = listener.wait(until: deadline) else {
            throw IntegrationError(attempt.cancelled ? "cancelled" : "timeout")
        }
        listener.cancel()
        let code = try IntegrationOAuth.code(from: query, state: state, endpoints: endpoints)
        attempt.phase = "exchanging"
        progress(event(attempt, phase: "exchanging"))
        // 8: the tokens.
        let tokens = try IntegrationOAuth.exchange(endpoints, client: client, code: code, redirect: redirect, verifier: pkce.verifier,
                                                   resource: resource.absoluteString, http: http)
        guard let refresh = tokens.refresh else { throw IntegrationError("no-offline-access") }
        let granted = tokens.scopes ?? AtlassianBinding.readScopes
        guard AtlassianBinding.hasReadScopes(granted) else {
            IntegrationTrace.log("granted scopes: \(granted.joined(separator: " "))")
            throw IntegrationError("approval-needed")
        }
        if Date() > deadline { throw IntegrationError("timeout") }
        // 9: identity, sites, and the tool-shape check.
        let mcp = AtlassianMCPClient(resource: resource, http: http)
        guard AtlassianBinding.toolShapeIsValid(try mcpCall { try mcp.listTools(token: tokens.access) }) else {
            throw IntegrationError("provider-changed")
        }
        let userResult = try mcpCall { try mcp.call(.userInfo, [:], token: tokens.access) }
        guard case let .value(userValue) = userResult,
              let user = userValue as? [String: Any], let accountID = user["account_id"] as? String ?? user["accountId"] as? String
        else {
            IntegrationTrace.log("user info answer: \(IntegrationTrace.shape(userResult))")
            throw IntegrationError("provider-error")
        }
        let sitesResult = try mcpCall { try mcp.call(.resources, [:], token: tokens.access) }
        guard case let .value(sitesValue) = sitesResult, let siteList = AtlassianBinding.siteList(sitesValue) else {
            IntegrationTrace.log("sites answer: \(IntegrationTrace.shape(sitesResult))")
            throw IntegrationError("provider-error")
        }
        let sites: [[String: Any]] = siteList.compactMap { item in
            guard let site = item as? [String: Any], let id = AtlassianBinding.siteID(site), let url = site["url"] as? String,
                  url.hasPrefix("https://") else { return nil }
            return ["cloudId": id, "name": IntegrationText.clean(site["name"] as? String ?? URL(string: url)?.host ?? id), "url": IntegrationOAuth.trimmed(url)]
        }
        var site: [String: Any]
        if let reconnect {
            guard accountID == reconnect.accountID, let same = sites.first(where: { $0["cloudId"] as? String == reconnect.cloudID }) else {
                throw IntegrationError("different-account")
            }
            site = same
        } else if sites.isEmpty {
            IntegrationTrace.log("sites answer without a usable site: \(IntegrationTrace.shape(.value(siteList))) with \(siteList.count) items")
            throw IntegrationError("no-site")
        } else if sites.count == 1 {
            site = sites[0]
        } else {
            attempt.sites = sites
            attempt.phase = "choose-site"
            progress(event(attempt, phase: "choose-site", sites: sites))
            let left = deadline.timeIntervalSinceNow
            guard left > 0, attempt.siteChosen.wait(timeout: .now() + left) == .success, !attempt.cancelled,
                  let chosen = attempt.chosenSite, let match = sites.first(where: { $0["cloudId"] as? String == chosen })
            else { throw IntegrationError(attempt.cancelled ? "cancelled" : "timeout") }
            site = match
        }
        if attempt.cancelled { throw IntegrationError("cancelled") }
        if Date() > deadline { throw IntegrationError("timeout") }
        let cloudID = site["cloudId"] as! String
        // 10: first the Keychain item, then the registry entry. A failure stores nothing.
        let (registryState, body) = readRegistry()
        guard registryState == .ok, let body else { throw IntegrationError("registry-error") }
        let existing = reconnect ?? body.connections.first { $0.provider == attempt.provider && $0.accountID == accountID && $0.cloudID == cloudID }
        let connectionID = existing?.id ?? IntegrationIDs.newConnection()
        let secret = ConnectionSecret(connection: connectionID, provider: attempt.provider, issuer: endpoints.issuer,
                                      resource: resource.absoluteString, clientID: client, accountID: accountID, cloudID: cloudID,
                                      refreshToken: refresh, savedAt: IntegrationTime.string())
        let siteName = site["name"] as? String ?? cloudID
        let hadSecret = (try? keys.readSecret(connectionID)) ?? nil
        try keys.writeSecret(secret, siteName: siteName)
        do {
            try modify { body in
                // A sign-out of this connection or a Reset cancels the attempt before it changes the registry (on the same
                // queue), so a sign-in that finishes later stores nothing.
                if attempt.cancelled { throw IntegrationError("cancelled") }
                if let index = body.connections.firstIndex(where: { $0.id == connectionID }) {
                    body.connections[index].issuer = endpoints.issuer
                    body.connections[index].grantedScopes = granted
                    if reconnect != nil { body.connections[index].revision += 1 }
                } else {
                    // A reconnect never brings back a connection that is gone.
                    if reconnect != nil { throw IntegrationError("unknown-connection") }
                    let name = IntegrationText.clean(user["name"] as? String ?? user["displayName"] as? String ?? accountID)
                    body.connections.append(IntegrationConnection(
                        id: connectionID, provider: attempt.provider, displayName: "\(siteName) Jira", issuer: endpoints.issuer,
                        resource: resource.absoluteString, accountID: accountID, accountName: name,
                        accountEmail: (user["email"] as? String).map(IntegrationText.clean), cloudID: cloudID,
                        siteURL: site["url"] as? String ?? "", siteName: siteName, grantedScopes: granted,
                        createdAt: IntegrationTime.string()))
                }
            }
        } catch {
            // Nothing stays: the Keychain item goes back to what it was, or goes when the connection is gone (a sign-out or a
            // Reset came during the sign-in). On the broker queue, so that a sign-out or a Reset can not come between.
            queue.sync {
                let (state, now) = registry.read()
                let gone = state == .ok && now?.connection(connectionID) == nil
                if let hadSecret, !gone { try? keys.writeSecret(hadSecret, siteName: siteName) } else { try? keys.deleteSecret(connectionID) }
            }
            throw error
        }
        connections.signedIn(connectionID, tokens: tokens)
        connections.setState(connectionID, "idle")
        return (connectionID, existing != nil && reconnect == nil ? "already-connected" : nil)
    }

    /// The Microsoft 365 sign-in: Entra's authorization code with PKCE and a `localhost` redirect, then Graph reads that name the
    /// account and the organization. Returns the connection ID and the notice.
    private func runMicrosoftSignIn(_ attempt: SignInAttempt, reconnect: IntegrationConnection?, organization: String?,
                                    progress: @escaping ([String: Any]) -> Void) throws -> (String, String?) {
        let endpoints = connections.microsoft
        // A reconnect stays in the organization of its connection; a new connection takes what the consultant typed.
        let authority = try reconnect.map { $0.cloudID } ?? MicrosoftBinding.authority(organization: organization)
        guard !endpoints.clientID.isEmpty else { throw IntegrationError("provider-error") }
        let listener = try LoopbackListener()
        attempt.listener = listener
        let redirect = listener.localhostRedirectURI
        let deadline = Date().addingTimeInterval(300)
        let state = IntegrationRandom.base64url(32)
        let pkce = PKCE.make()
        guard let url = MicrosoftOAuth.authorizationURL(endpoints, authority: authority, redirect: redirect, state: state, pkce: pkce)
        else { throw IntegrationError("provider-error") }
        if attempt.cancelled { throw IntegrationError("cancelled") }
        progress(event(attempt, phase: "browser"))
        if config.followBrowser {
            work.async { URLSession.shared.dataTask(with: url).resume() }
        } else {
            DispatchQueue.main.async { self.config.openBrowser(url) }
        }
        guard let query = listener.wait(until: deadline) else {
            throw IntegrationError(attempt.cancelled ? "cancelled" : "timeout")
        }
        listener.cancel()
        let code = try MicrosoftOAuth.code(from: query, state: state)
        attempt.phase = "exchanging"
        progress(event(attempt, phase: "exchanging"))
        let tokens = try MicrosoftOAuth.exchange(endpoints, authority: authority, code: code, redirect: redirect,
                                                 verifier: pkce.verifier, http: http)
        guard let refresh = tokens.refresh else { throw IntegrationError("no-offline-access") }
        let granted = tokens.scopes ?? MicrosoftBinding.graphScopes
        guard MicrosoftBinding.hasReadScopes(granted) else {
            IntegrationTrace.log("granted scopes: \(granted.joined(separator: " "))")
            throw IntegrationError("approval-needed")
        }
        if Date() > deadline { throw IntegrationError("timeout") }
        // The id_token names the organization (`tid`) and the account (`oid`); Graph confirms that the account can read.
        guard let claims = MicrosoftBinding.claims(idToken: tokens.idToken), let tenant = claims["tid"] as? String,
              let accountID = claims["oid"] as? String, MicrosoftBinding.isGUID(tenant), !accountID.isEmpty
        else { throw IntegrationError("no-organization") }
        if authority != MicrosoftBinding.defaultAuthority, MicrosoftBinding.isGUID(authority), authority.lowercased() != tenant.lowercased() {
            throw IntegrationError("provider-error")
        }
        let graph = self.graph
        let me = try graphCall { try graph.me(token: tokens.access) }
        // Only `me` is required: a guest of a client's organization often can read neither the organization nor its root site.
        let root = try graphCall { try graph.rootSite(token: tokens.access) }
        let organizationName = try graphCall { try graph.organizationName(token: tokens.access) }
        if let reconnect {
            guard accountID == reconnect.accountID, tenant == reconnect.cloudID else { throw IntegrationError("different-account") }
        }
        if attempt.cancelled { throw IntegrationError("cancelled") }
        let (registryState, body) = readRegistry()
        guard registryState == .ok, let body else { throw IntegrationError("registry-error") }
        let existing = reconnect ?? body.connections.first { $0.provider == attempt.provider && $0.accountID == accountID && $0.cloudID == tenant }
        let connectionID = existing?.id ?? IntegrationIDs.newConnection()
        let issuer = MicrosoftOAuth.issuer(endpoints, tenant: tenant)
        let resource = "https://graph.microsoft.com"
        let secret = ConnectionSecret(connection: connectionID, provider: attempt.provider, issuer: issuer, resource: resource,
                                      clientID: endpoints.clientID, accountID: accountID, cloudID: tenant, refreshToken: refresh,
                                      savedAt: IntegrationTime.string())
        // The connection's name: the organization's own name, else what the person typed, else its SharePoint host, else its ID.
        let typed = (organization ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let label = IntegrationText.clean(organizationName ?? (typed.isEmpty ? nil : typed)
            ?? root.flatMap { MicrosoftBinding.addressParts($0.url)?.host } ?? tenant)
        let siteURL = root?.url ?? MicrosoftBinding.fallbackAddress(tenant: tenant)
        let hadSecret = (try? keys.readSecret(connectionID)) ?? nil
        try keys.writeSecret(secret, siteName: label)
        do {
            try modify { body in
                if attempt.cancelled { throw IntegrationError("cancelled") }
                if let index = body.connections.firstIndex(where: { $0.id == connectionID }) {
                    body.connections[index].issuer = issuer
                    body.connections[index].grantedScopes = granted
                    if reconnect != nil { body.connections[index].revision += 1 }
                } else {
                    if reconnect != nil { throw IntegrationError("unknown-connection") }
                    body.connections.append(IntegrationConnection(
                        id: connectionID, provider: attempt.provider, displayName: "\(label) SharePoint", issuer: issuer,
                        resource: resource, accountID: accountID, accountName: me.name, accountEmail: me.mail, cloudID: tenant,
                        siteURL: siteURL, siteName: label, grantedScopes: granted, createdAt: IntegrationTime.string()))
                }
            }
        } catch {
            queue.sync {
                let (state, now) = registry.read()
                let gone = state == .ok && now?.connection(connectionID) == nil
                if let hadSecret, !gone { try? keys.writeSecret(hadSecret, siteName: label) } else { try? keys.deleteSecret(connectionID) }
            }
            throw error
        }
        connections.signedIn(connectionID, tokens: tokens)
        connections.setState(connectionID, "idle")
        return (connectionID, existing != nil && reconnect == nil ? "already-connected" : nil)
    }

    /// A Graph call of the sign-in: HTTP 401 is a provider error here (the token is new).
    private func graphCall<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch is MicrosoftGraphClient.Unauthorized { throw IntegrationError("provider-error") }
    }

    /// An MCP call of the sign-in: HTTP 401 is a provider error here (the token is new).
    private func mcpCall<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch is AtlassianMCPClient.Unauthorized { throw IntegrationError("provider-error") }
    }

    func cancelSignIn(_ id: String) -> Bool {
        guard let attempt = signIns.find(id) else { return false }
        attempt.cancel()
        return true
    }

    func chooseSite(attempt id: String, cloudID: String) -> Bool {
        guard let attempt = signIns.find(id), attempt.phase == "choose-site",
              attempt.sites.contains(where: { $0["cloudId"] as? String == cloudID }) else { return false }
        attempt.chosenSite = cloudID
        attempt.phase = "exchanging"
        attempt.siteChosen.signal()
        return true
    }

    // MARK: Check and resources

    /// `integration-check`: refreshes the token when needed, reads the account and the sites, runs the tool-shape check,
    /// and confirms that the account and the site did not change. During `rate-limited` it calls nothing.
    func check(_ connection: IntegrationConnection) throws {
        if let left = connections.rateLimitLeft(connection.id) { throw IntegrationError.rateLimited(left, provider: connection.provider) }
        if connection.provider == MicrosoftBinding.providerID { return try checkMicrosoft(connection) }
        do {
            try connections.withAccess(connection) { client, token in
                guard AtlassianBinding.toolShapeIsValid(try client.listTools(token: token)) else { throw IntegrationError("provider-changed") }
                let userResult = try client.call(.userInfo, [:], token: token)
                guard case let .value(user) = userResult,
                      let account = (user as? [String: Any])?["account_id"] as? String ?? (user as? [String: Any])?["accountId"] as? String
                else {
                    IntegrationTrace.log("check user info answer: \(IntegrationTrace.shape(userResult))")
                    throw IntegrationError("provider-error")
                }
                let sitesResult = try client.call(.resources, [:], token: token)
                guard case let .value(sites) = sitesResult, let list = AtlassianBinding.siteList(sites) else {
                    IntegrationTrace.log("check sites answer: \(IntegrationTrace.shape(sitesResult))")
                    throw IntegrationError("provider-error")
                }
                let cloudIDs = list.compactMap { ($0 as? [String: Any]).flatMap(AtlassianBinding.siteID) }
                guard account == connection.accountID, cloudIDs.contains(connection.cloudID) else { throw IntegrationError("needs-sign-in") }
            }
            connections.setState(connection.id, "ready", checked: true)
        } catch let error as IntegrationError {
            connections.record(connection.id, error: error)
            throw error
        }
    }

    /// The Microsoft check: a token, the account, and the organization, which must be those of the sign-in.
    private func checkMicrosoft(_ connection: IntegrationConnection) throws {
        do {
            let graph = self.graph
            try connections.withGraph(connection, graph: graph) { token in
                let me = try graph.me(token: token)
                guard me.id == connection.accountID else { throw IntegrationError("needs-sign-in") }
            }
            connections.setState(connection.id, "ready", checked: true)
        } catch let error as IntegrationError {
            let named = error.forProvider(connection.provider)
            connections.record(connection.id, error: named)
            throw named
        }
    }

    /// The SharePoint sites and the OneDrive folders that the account can see, for the Change access sheet.
    func microsoftResources(_ connection: IntegrationConnection) throws
        -> (sites: [MicrosoftResourceRef], sitesTruncated: Bool, folders: [MicrosoftResourceRef], foldersTruncated: Bool) {
        if let left = connections.rateLimitLeft(connection.id) { throw IntegrationError.rateLimited(left, provider: connection.provider) }
        do {
            let graph = self.graph
            let result = try connections.withGraph(connection, graph: graph) { token in
                (try graph.sites(token: token), try graph.folders(token: token))
            }
            // `folders` answers an empty list when the account has no OneDrive here; that never changes the connection's state.
            connections.setState(connection.id, "ready", checked: true)
            return (result.0.sites, result.0.truncated, result.1.folders, result.1.truncated)
        } catch let error as IntegrationError {
            let named = error.forProvider(connection.provider)
            connections.record(connection.id, error: named)
            throw named
        }
    }

    /// Sets the whole list of SharePoint sites and OneDrive folders of one Zeus project for one Microsoft connection.
    func setMicrosoftGrant(connection id: String, project: String, instance: String?, sites: [MicrosoftResourceRef],
                           folders: [MicrosoftResourceRef]) throws {
        guard sites.count <= IntegrationGrants.maxSharePointSites, folders.count <= IntegrationGrants.maxOneDriveFolders else {
            throw IntegrationError.invalid("grant", "too many sites or folders")
        }
        try modify { body in
            guard let index = body.connections.firstIndex(where: { $0.id == id }) else { throw IntegrationError("unknown-connection") }
            var connection = body.connections[index]
            let current = connection.grants.first { $0.project == project }
            let sameInstance = current != nil && (instance == nil || instance == current?.instance)
            if sites.isEmpty && folders.isEmpty {
                connection.grants.removeAll { $0.project == project }
            } else if let current, sameInstance {
                connection.grants = connection.grants.map {
                    $0.project == project ? IntegrationGrant(project: project, instance: current.instance, jiraProjects: [],
                                                             sharepointSites: sites, oneDriveFolders: folders,
                                                             grantedAt: IntegrationTime.string()) : $0
                }
            } else {
                guard let instance else { throw IntegrationError("policy-unavailable") }
                connection.grants.removeAll { $0.project == project }
                connection.grants.append(IntegrationGrant(project: project, instance: instance, jiraProjects: [], sharepointSites: sites,
                                                          oneDriveFolders: folders, grantedAt: IntegrationTime.string()))
            }
            connection.revision += 1
            body.connections[index] = connection
        }
        audit.record(op: "grant", connection: id, project: project, outcome: "ok")
    }

    /// `integration-resources`: the Jira projects that the account can see on the site, at most 500, 50 for each call.
    func resources(_ connection: IntegrationConnection) throws -> (projects: [JiraProjectRef], truncated: Bool) {
        if let left = connections.rateLimitLeft(connection.id) { throw IntegrationError.rateLimited(left) }
        do {
            let result: ([JiraProjectRef], Bool) = try connections.withAccess(connection) { client, token in
                var projects: [JiraProjectRef] = []
                var startAt = 0
                while true {
                    let pageResult = try client.call(.listProjects, ["cloudId": connection.cloudID,
                                                                     "inputs": ["startAt": startAt, "maxResults": 50]], token: token)
                    guard case let .value(page) = pageResult else {
                        IntegrationTrace.log("project list answer: \(IntegrationTrace.shape(pageResult))")
                        throw IntegrationError("provider-error")
                    }
                    let object = page as? [String: Any] ?? [:]
                    guard let list = AtlassianBinding.projectList(page) else {
                        IntegrationTrace.log("project list answer without a values or projects list: \(IntegrationTrace.shape(pageResult))")
                        throw IntegrationError("provider-error")
                    }
                    let values = list.compactMap { item -> JiraProjectRef? in
                        guard let project = item as? [String: Any], let id = project["id"] as? String,
                              let key = project["key"] as? String else { return nil }
                        return JiraProjectRef(id: id, key: IntegrationText.clean(key),
                                              name: IntegrationText.clean(project["name"] as? String ?? key))
                    }
                    // A page whose items all lack an id or key is a changed shape, not an empty project list.
                    if !list.isEmpty && values.isEmpty {
                        IntegrationTrace.log("project list items without id and key: \(IntegrationTrace.shape(.value(list)))")
                        throw IntegrationError("provider-error")
                    }
                    projects += values
                    let total = IntegrationJSON.int(object["total"])
                    let isLast = IntegrationJSON.bool(object["isLast"])
                    // Without isLast and total a full page cannot be told from the last one: say more may exist.
                    if isLast == nil && total == nil && list.count >= 50 { return (projects, true) }
                    let last = isLast ?? (values.count < 50 || (total.map { startAt + values.count >= $0 } ?? true))
                    if last || values.isEmpty { return (projects, false) }
                    if projects.count >= 500 { return (Array(projects.prefix(500)), true) }
                    startAt += values.count
                }
            }
            connections.setState(connection.id, "ready", checked: true)
            return result
        } catch let error as IntegrationError {
            connections.record(connection.id, error: error)
            throw error
        }
    }

    /// Lists the spaces visible to this connection using the deferred Confluence read tool.
    func confluenceSpaces(_ connection: IntegrationConnection) throws -> (spaces: [ConfluenceSpaceRef], truncated: Bool) {
        if let left = connections.rateLimitLeft(connection.id) { throw IntegrationError.rateLimited(left) }
        do {
            let result: ([ConfluenceSpaceRef], Bool) = try connections.withAccess(connection, confluence: true) { client, token in
                var spaces: [ConfluenceSpaceRef] = []
                var cursor: String?
                // At most 500 spaces, 50 for each call, as for Jira projects.
                while true {
                    var inputs: [String: Any] = ["limit": 50]
                    if let cursor { inputs["cursor"] = cursor }
                    let answer = try client.call(.listSpaces, ["cloudId": connection.cloudID, "inputs": inputs], token: token)
                    guard case let .value(value) = answer else { throw IntegrationError("provider-error") }
                    let object = value as? [String: Any] ?? [:]
                    guard let list = (value as? [Any]) ?? (object["results"] as? [Any]) ?? (object["spaces"] as? [Any]) else {
                        IntegrationTrace.log("space list answer: \(IntegrationTrace.shape(answer))")
                        throw IntegrationError("provider-error")
                    }
                    let page = list.compactMap { item -> ConfluenceSpaceRef? in
                        guard let entry = item as? [String: Any], let id = entry["id"] as? String,
                              let key = entry["key"] as? String, !id.isEmpty, !key.isEmpty else { return nil }
                        return ConfluenceSpaceRef(id: id, key: IntegrationText.clean(key),
                                                  name: IntegrationText.clean(entry["name"] as? String ?? key))
                    }
                    guard list.isEmpty || !page.isEmpty else { throw IntegrationError("provider-error") }
                    spaces += page
                    let (next, more) = AtlassianBinding.nextCursor(object)
                    guard let next, next != cursor, !list.isEmpty else {
                        // Without a cursor a full page cannot be told from the last one: say more may exist.
                        return (spaces, more || list.count >= 50)
                    }
                    if spaces.count >= 500 { return (Array(spaces.prefix(500)), true) }
                    cursor = next
                }
            }
            connections.setState(connection.id, "ready", checked: true)
            return result
        } catch let error as IntegrationError {
            connections.record(connection.id, error: error)
            throw error
        }
    }

    // MARK: Grants, pause, rename, sign-out, reset

    /// Sets the whole list of Jira projects of one Zeus project for one connection. `instance` is the project instance
    /// from the policy query (needed for an increase).
    func setGrant(connection id: String, project: String, instance: String?, jiraProjects: [JiraProjectRef],
                  confluenceSpaces newSpaces: [ConfluenceSpaceRef]? = nil) throws {
        try modify { body in
            guard let index = body.connections.firstIndex(where: { $0.id == id }) else { throw IntegrationError("unknown-connection") }
            var connection = body.connections[index]
            let current = connection.grants.first { $0.project == project }
            let sameInstance = current != nil && (instance == nil || instance == current?.instance)
            // Omitted spaces keep what the same project instance had; a replacement project never inherits them.
            let spaces = newSpaces ?? (sameInstance ? current?.confluenceSpaces ?? [] : [])
            if jiraProjects.isEmpty && spaces.isEmpty {
                connection.grants.removeAll { $0.project == project }
            } else if let current, sameInstance {
                connection.grants = connection.grants.map {
                    $0.project == project ? IntegrationGrant(project: project, instance: current.instance, jiraProjects: jiraProjects,
                                                             confluenceSpaces: spaces, grantedAt: IntegrationTime.string()) : $0
                }
            } else {
                guard let instance else { throw IntegrationError("policy-unavailable") }
                connection.grants.removeAll { $0.project == project }
                connection.grants.append(IntegrationGrant(project: project, instance: instance, jiraProjects: jiraProjects,
                                                          confluenceSpaces: spaces, grantedAt: IntegrationTime.string()))
            }
            connection.revision += 1
            body.connections[index] = connection
        }
        audit.record(op: "grant", connection: id, project: project, outcome: "ok")
    }

    func setPaused(_ id: String, _ paused: Bool) throws {
        try modify { body in
            guard let index = body.connections.firstIndex(where: { $0.id == id }) else { throw IntegrationError("unknown-connection") }
            guard body.connections[index].paused != paused else { return }
            body.connections[index].paused = paused
            body.connections[index].revision += 1
        }
        audit.record(op: paused ? "pause" : "resume", connection: id, outcome: "ok")
    }

    func rename(_ id: String, _ name: String) throws {
        try modify { body in
            guard let index = body.connections.firstIndex(where: { $0.id == id }) else { throw IntegrationError("unknown-connection") }
            body.connections[index].displayName = name
        }
        audit.record(op: "rename", connection: id, outcome: "ok")
    }

    /// Sign-out: the registry entry and the Keychain item go, the access token is forgotten, and last the refresh token is
    /// revoked (best effort). Calls in progress drop their content (check 14).
    func signOut(_ id: String) throws {
        // A reconnect of this connection in progress stores nothing when it finishes.
        for attempt in signIns.all where attempt.connection == id { attempt.cancel() }
        let issuer = readRegistry().1?.connection(id)?.issuer
        try modify { body in
            guard body.connection(id) != nil else { throw IntegrationError("unknown-connection") }
            body.connections.removeAll { $0.id == id }
        }
        let secret = connections.remove(id)
        audit.record(op: "sign-out", connection: id, outcome: "ok")
        if let secret, let issuer, secret.provider != MicrosoftBinding.providerID {
            work.async { [self] in
                if let endpoints = try? connections.endpoints(issuer: issuer), let revocation = endpoints.revocation {
                    IntegrationOAuth.revoke(revocation, client: secret.clientID, refreshToken: secret.refreshToken, http: http)
                }
            }
        }
    }

    /// Reset: signs out of each connection, deletes the registry and its key, and starts an empty registry. It works also
    /// when the registry is damaged.
    func reset() throws {
        // A connect or reconnect in progress stores nothing when it finishes.
        for attempt in signIns.all { attempt.cancel() }
        try queue.sync {
            // Every connection item of the service, also those of a damaged registry.
            var ids = Set((try? keys.secretConnections()) ?? [])
            if case let (.ok, body?) = registry.read() { ids.formUnion(body.connections.map(\.id)) }
            for id in ids {
                if let secret = connections.remove(id), secret.provider != MicrosoftBinding.providerID {
                    work.async { [self] in
                        if let endpoints = try? connections.endpoints(issuer: secret.issuer), let revocation = endpoints.revocation {
                            IntegrationOAuth.revoke(revocation, client: secret.clientID, refreshToken: secret.refreshToken, http: http)
                        }
                    }
                }
            }
            try registry.reset()
        }
        keys.forget()
        connections.forgetAll()
        audit.record(op: "reset", outcome: "ok")
    }

    /// The registry state for the page; the Keychain is asked again when it was unavailable.
    func registryState() -> (IntegrationRegistryStore.State, RegistryBody?) {
        let result = readRegistry()
        if result.0 == .keychainUnavailable { keys.forget() }
        return result
    }
}
