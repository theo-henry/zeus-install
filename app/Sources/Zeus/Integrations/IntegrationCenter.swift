import AppKit
import WebKit

/// Settings > Integrations in the app (docs/integrations.md): the broker, the page bridge, and the native sheets that guard
/// each access increase. The page can only ask: only a person's click on a sheet of the app can grant.
final class IntegrationCenter {
    static let shared = IntegrationCenter()

    /// `window.zeusApp.integrations` of the page bridge.
    static let pageInfo: [String: Any] = ["version": 1]

    /// The chat tabs of the app (main queue).
    var tabs: (() -> [ChatTab])?
    /// "Open in a new tab": opens a new chat tab next to a tab, with the state that the new tab continues. Returns the new tab.
    var openTab: ((ChatTab, TabRestore.Tab) throws -> ChatTab?)?

    private(set) var broker: IntegrationBroker?
    private let pages = NSHashTable<WKWebView>.weakObjects()
    /// The pages whose newest status request said `microsoft: 1`: only they hear of Microsoft 365 (an older page would show it as Jira).
    private let microsoftPages = NSHashTable<WKWebView>.weakObjects()
    /// What the person typed in the field of the open sheet, read when the action button is pressed.
    private var sheetText = ""
    private var sheetField: NSTextField?
    /// The one native sheet of the integrations.
    private var sheet: NSAlert?
    /// `integrations policy --project` answers for the page, for 20 seconds.
    private var projectAnswers: [String: (at: Date, result: Result<PolicyAnswer, IntegrationError>)] = [:]
    private let answersLock = NSLock()

    // MARK: Start and stop

    /// At app start, before the first tab.
    func start() {
        IntegrationTrace.sink = { Trace.log($0) }
        let config = IntegrationConfig(
            folder: Paths.appSupport + "/Integrations", workspace: Paths.workspace,
            commandEnvironment: { ShellEnvironment.make() }, euProfileFile: { EUProfile.load().file },
            appVersion: Updater.currentVersion,
            testAtlassianURL: Self.testAtlassianURL,
            testMicrosoftURL: Self.testMicrosoftURL, testMicrosoftClientID: Self.testMicrosoftClientID,
            pdfTextCommand: Bundle.main.executablePath.map { ($0, [FileText.childArgument]) },
            testProviders: (DebugEnvironment.value("ZEUS_APP_TEST_PROVIDERS") ?? "").split(separator: ",").map(String.init),
            followBrowser: DebugEnvironment.value("ZEUS_APP_TEST_INTEGRATIONS_BROWSER") == "follow",
            isProtected: { PrivacyStore.isProtected(project: $0) },
            openBrowser: { NSWorkspace.shared.open($0) })
        let keychain = IntegrationKeychain.make(testKeychain: DebugEnvironment.value("ZEUS_APP_TEST_KEYCHAIN"),
                                                noUserInterface: DebugEnvironment.value("ZEUS_APP_TEST_KEYCHAIN_NO_UI") == "1")
        let broker = IntegrationBroker(config: config, keychain: keychain)
        broker.onChange = { [weak self] in self?.changed() }
        broker.start()
        self.broker = broker
    }

    /// Debug builds: the stand-in origin. `http` is allowed only for 127.0.0.1.
    private static var testAtlassianURL: URL? {
        guard let text = DebugEnvironment.value("ZEUS_APP_TEST_ATLASSIAN_URL"), let url = URL(string: text),
              url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else { return nil }
        return url
    }

    /// Debug builds: the stand-in origin of Microsoft. `http` is allowed only for 127.0.0.1.
    private static var testMicrosoftURL: URL? {
        #if DEBUG
        guard let text = DebugEnvironment.value("ZEUS_APP_TEST_MICROSOFT_URL"), let url = URL(string: text),
              url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else { return nil }
        return url
        #else
        return nil
        #endif
    }

    /// An Entra client ID for a live check before the built-in one exists (debug builds only).
    private static var testMicrosoftClientID: String? {
        #if DEBUG
        DebugEnvironment.value("ZEUS_APP_TEST_MICROSOFT_CLIENT_ID")
        #else
        nil
        #endif
    }

    /// At quit: the channels close; only the registry and the Keychain items stay.
    func stop() { broker?.stop() }

    /// The variables of a Standard `zeus` session. EU sessions and automation runs never get them.
    func sessionEnvironment(mode: ZeusMode) -> [String: String] {
        guard mode == .standard, let broker, let path = broker.socketPath, !broker.startFailed else { return [:] }
        return ["ZEUS_INTEGRATIONS_PROTOCOL": "1", "ZEUS_INTEGRATIONS_SOCKET": path]
    }

    /// The sessions of the app changed (main queue).
    func sessionsChanged() {
        let list = SessionManager.shared.sessions.map {
            BrokerSession(pid: $0.pid, live: $0.isAlive, standard: $0.mode == .standard, launchID: $0.launchID)
        }
        broker?.updateSessions(list)
    }

    /// A tab state or a connection changed: each page that asked gets a new status.
    private func changed() {
        for page in pages.allObjects { sendStatus(to: page, requestId: nil) }
    }

    // MARK: Page messages

    private static let requestPattern = "^[A-Za-z0-9_-]{1,64}$"

    /// A message of a page. True when it is an integration message: the app then handles or ignores it.
    func handle(_ body: Any, from webView: WKWebView?, frame: WKFrameInfo) -> Bool {
        guard let message = body as? [String: Any], let type = message["type"] as? String, type.hasPrefix("integration") else { return false }
        guard let webView, let tab = acceptedTab(webView, frame: frame) else {
            Trace.log("integrations: message ignored (\(type.prefix(40)))")
            return true
        }
        let requestId = message["requestId"] as? String
        if let requestId, requestId.range(of: Self.requestPattern, options: .regularExpression) == nil {
            Trace.log("integrations: message ignored (request id)")
            return true
        }
        if type != "integrations-status", requestId == nil {
            Trace.log("integrations: message ignored (no request id)")
            return true
        }
        if tab.mode == .standard { pages.add(webView) }
        Trace.log("integrations: message \(type)")
        if type == "integrations-status" {
            if IntegrationJSON.int(message["microsoft"]) == 1 { microsoftPages.add(webView) } else { microsoftPages.remove(webView) }
            sendStatus(to: webView, requestId: requestId)
            return true
        }
        let requestID = requestId!
        if type == "integration-resources" {
            resources(message, tab: tab, page: webView, requestId: requestID)
            return true
        }
        guard tab.mode == .standard else {
            result(webView, requestID, .failure(IntegrationError("not-in-standard-tab")))
            return true
        }
        guard let broker else {
            result(webView, requestID, .failure(IntegrationError("registry-error")))
            return true
        }
        switch type {
        case "integration-connect": connect(message, tab: tab, page: webView, requestId: requestID, broker: broker)
        case "integration-connect-cancel":
            guard let attempt = message["attempt"] as? String, IntegrationIDs.isAttempt(attempt), broker.cancelSignIn(attempt) else {
                result(webView, requestID, .failure(.invalidField("attempt")))
                return true
            }
            result(webView, requestID, .success((nil, attempt)))
        case "integration-connect-site":
            guard let attempt = message["attempt"] as? String, let cloudID = message["cloudId"] as? String,
                  broker.chooseSite(attempt: attempt, cloudID: cloudID) else {
                result(webView, requestID, .failure(.invalidField("cloudId")))
                return true
            }
            result(webView, requestID, .success((nil, attempt)))
        case "integration-reconnect": reconnect(message, tab: tab, page: webView, requestId: requestID, broker: broker)
        case "integration-grant": grant(message, tab: tab, page: webView, requestId: requestID, broker: broker)
        case "integration-pause": pause(message, tab: tab, page: webView, requestId: requestID, broker: broker)
        case "integration-check":
            withConnection(message, page: webView, requestId: requestID, broker: broker) { connection in
                broker.work.async {
                    let outcome = Result { try broker.check(connection) }.mapError { ($0 as? IntegrationError) ?? IntegrationError("provider-error") }
                    broker.audit.record(op: "check", connection: connection.id, outcome: (try? outcome.get()) != nil ? "ok" : (outcome.failureCode ?? "provider-error"))
                    DispatchQueue.main.async {
                        self.result(webView, requestID, outcome.map { (connection.id, nil) })
                        self.changed()
                    }
                }
            }
        case "integration-rename":
            withConnection(message, page: webView, requestId: requestID, broker: broker) { connection in
                guard let name = message["displayName"] as? String, (1 ... 60).contains(name.count), !IntegrationText.hasControl(name) else {
                    self.result(webView, requestID, .failure(.invalidField("displayName")))
                    return
                }
                self.change(webView, requestID, connection: connection.id) { try broker.rename(connection.id, name) }
            }
        case "integration-sign-out":
            withConnection(message, page: webView, requestId: requestID, broker: broker) { connection in
                self.ask(.signOut(connection.displayName, provider: connection.provider), tab: tab, page: webView, requestId: requestID) {
                    self.change(webView, requestID, connection: connection.id) { try broker.signOut(connection.id) }
                }
            }
        case "integrations-reset":
            broker.work.async {
                // A locked Keychain never offers a reset: unlock it instead.
                let locked = broker.registryState().0 == .keychainUnavailable
                DispatchQueue.main.async {
                    guard !locked else { self.result(webView, requestID, .failure(IntegrationError("registry-error"))); return }
                    self.ask(.reset, tab: tab, page: webView, requestId: requestID) {
                        self.change(webView, requestID, connection: nil, needsRegistry: false) { try broker.reset() }
                    }
                }
            }
        case "integration-reopen-tab": reopen(tab: tab, page: webView, requestId: requestID)
        default:
            Trace.log("integrations: unknown message ignored")
        }
        return true
    }

    /// The tab whose chat page sent the message: the main frame of a live chat tab, whose origin and path are exactly
    /// those of the tab's chat URL (`/chat/<launch ID>`).
    private func acceptedTab(_ webView: WKWebView, frame: WKFrameInfo) -> ChatTab? {
        guard frame.isMainFrame, let tab = tabs?().first(where: { $0.webView === webView }), tab.session.isAlive,
              let chat = tab.session.chatURL, let page = webView.url else { return nil }
        let origin = frame.securityOrigin
        let originPort = origin.port == 0 ? nil : origin.port
        guard origin.protocol == chat.scheme, origin.host == chat.host, originPort == chat.port,
              page.scheme == chat.scheme, page.host == chat.host, page.port == chat.port, page.path == chat.path,
              chat.path.hasPrefix("/chat/") else { return nil }
        return tab
    }

    // MARK: Answers

    private func send(_ event: [String: Any], to page: WKWebView) {
        page.callAsyncJavaScript("window.zeusIntegrations?.onEvent?.(event)", arguments: ["event": event], in: nil, in: .page) { _ in }
    }

    private func broadcast(_ event: [String: Any]) {
        let microsoft = event["provider"] as? String == MicrosoftBinding.providerID
        for page in pages.allObjects where !microsoft || microsoftPages.contains(page) { send(event, to: page) }
    }

    private func result(_ page: WKWebView, _ requestId: String, _ outcome: Result<(String?, String?), IntegrationError>) {
        var event: [String: Any] = ["type": "integration-result", "requestId": requestId]
        switch outcome {
        case let .success((connection, attempt)):
            event["ok"] = true
            event["connection"] = connection as Any? ?? NSNull()
            event["attempt"] = attempt as Any? ?? NSNull()
            event["error"] = NSNull()
        case let .failure(error):
            event["ok"] = false
            event["connection"] = NSNull()
            event["attempt"] = NSNull()
            event["error"] = error.json
        }
        Trace.log("integrations: result \(outcome.failureCode ?? "ok")")
        send(event, to: page)
    }

    /// Runs a registry change off the main queue, answers, and sends the new status to each page.
    private func change(_ page: WKWebView, _ requestId: String, connection: String?, needsRegistry: Bool = true,
                        _ body: @escaping () throws -> Void) {
        guard let broker else { return }
        broker.work.async {
            let outcome: Result<(String?, String?), IntegrationError>
            if needsRegistry, broker.registryState().0 != .ok {
                outcome = .failure(IntegrationError("registry-error"))
            } else {
                do {
                    try body()
                    outcome = .success((connection, nil))
                } catch let error as IntegrationError {
                    outcome = .failure(error)
                } catch {
                    outcome = .failure(IntegrationError("registry-error"))
                }
            }
            DispatchQueue.main.async {
                self.result(page, requestId, outcome)
                self.changed()
            }
        }
    }

    /// Looks up the connection of a message on the work queue, then calls `body` on the main queue.
    private func withConnection(_ message: [String: Any], page: WKWebView, requestId: String, broker: IntegrationBroker,
                                _ body: @escaping (IntegrationConnection) -> Void) {
        let id = message["connection"] as? String ?? ""
        broker.work.async {
            let (state, registry) = broker.registryState()
            DispatchQueue.main.async {
                guard state == .ok, let registry else { self.result(page, requestId, .failure(IntegrationError("registry-error"))); return }
                guard let connection = registry.connection(id) else {
                    self.result(page, requestId, .failure(IntegrationError("unknown-connection")))
                    return
                }
                body(connection)
            }
        }
    }

    // MARK: Connect and reconnect

    private func connect(_ message: [String: Any], tab: ChatTab, page: WKWebView, requestId: String, broker: IntegrationBroker) {
        let provider = message["provider"] as? String ?? ""
        guard IntegrationProviders.available(testProviders: broker.config.testProviders).contains(where: { $0.id == provider }) else {
            result(page, requestId, .failure(IntegrationError("provider-unavailable")))
            return
        }
        guard provider != MicrosoftBinding.providerID || microsoftPages.contains(page) else {
            result(page, requestId, .failure(IntegrationError("provider-unavailable")))
            return
        }
        broker.work.async {
            let state = broker.registryState().0
            DispatchQueue.main.async {
                guard state == .ok else { self.result(page, requestId, .failure(IntegrationError("registry-error"))); return }
                self.ask(.connect(provider: provider), tab: tab, page: page, requestId: requestId) {
                    let organization = provider == MicrosoftBinding.providerID ? self.sheetText : nil
                    let attempt = broker.signIn(provider: provider, reconnect: nil, organization: organization) { event in
                        DispatchQueue.main.async {
                            Trace.log("integrations: sign-in \(event["phase"] as? String ?? "-") \((event["error"] as? [String: Any])?["code"] as? String ?? "")")
                            self.broadcast(event)
                            self.changed()
                        }
                    }
                    self.result(page, requestId, .success((nil, attempt)))
                    self.changed()
                }
            }
        }
    }

    private func reconnect(_ message: [String: Any], tab: ChatTab, page: WKWebView, requestId: String, broker: IntegrationBroker) {
        withConnection(message, page: page, requestId: requestId, broker: broker) { connection in
            self.ask(.reconnect(account: connection.accountName, site: connection.siteURL, provider: connection.provider), tab: tab, page: page, requestId: requestId) {
                let attempt = broker.signIn(provider: connection.provider, reconnect: connection) { event in
                    DispatchQueue.main.async {
                        Trace.log("integrations: reconnect \(event["phase"] as? String ?? "-") \((event["error"] as? [String: Any])?["code"] as? String ?? "")")
                        self.broadcast(event)
                        self.changed()
                    }
                }
                self.result(page, requestId, .success((connection.id, attempt)))
                self.changed()
            }
        }
    }

    // MARK: Resources and grants

    private func resources(_ message: [String: Any], tab: ChatTab, page: WKWebView, requestId: String) {
        let id = message["connection"] as? String ?? ""
        /// `confluence` says why the space list is empty when it is not the whole truth: `reconnect-needed`, or another error code.
        func answer(_ projects: [JiraProjectRef], _ truncated: Bool, _ error: IntegrationError?,
                    spaces: [ConfluenceSpaceRef] = [], spacesTruncated: Bool = false, confluence: String? = nil) {
            var errorJSON: Any = NSNull()
            if let error { errorJSON = error.json }
            send(["type": "integration-resources", "requestId": requestId, "connection": id, "jiraProjects": projects.map(\.json),
                  "truncated": truncated, "confluenceSpaces": spaces.map(\.json), "confluenceTruncated": spacesTruncated,
                  "confluence": confluence as Any? ?? NSNull(), "error": errorJSON], to: page)
        }
        guard tab.mode == .standard, let broker else { answer([], false, IntegrationError("not-in-standard-tab")); return }
        broker.work.async {
            let (state, registry) = broker.registryState()
            if state == .ok, let connection = registry?.connection(id), connection.provider == MicrosoftBinding.providerID {
                let outcome = Result { try broker.microsoftResources(connection) }
                    .mapError { ($0 as? IntegrationError) ?? IntegrationError("provider-error") }
                DispatchQueue.main.async {
                    guard self.microsoftPages.contains(page) else { answer([], false, IntegrationError("provider-unavailable")); return }
                    var event: [String: Any] = ["type": "integration-resources", "requestId": requestId, "connection": id,
                                                "jiraProjects": [Any](), "truncated": false, "confluenceSpaces": [Any](),
                                                "confluenceTruncated": false, "confluence": NSNull()]
                    switch outcome {
                    case let .success(found):
                        event["sharepointSites"] = found.sites.map(\.summary)
                        event["oneDriveFolders"] = found.folders.map(\.summary)
                        event["sharepointTruncated"] = found.sitesTruncated
                        event["oneDriveTruncated"] = found.foldersTruncated
                        event["error"] = NSNull()
                    case let .failure(error):
                        event["sharepointSites"] = [Any]()
                        event["oneDriveFolders"] = [Any]()
                        event["sharepointTruncated"] = false
                        event["oneDriveTruncated"] = false
                        event["error"] = error.json
                    }
                    self.send(event, to: page)
                    self.changed()
                }
                return
            }
            var outcome: Result<([JiraProjectRef], Bool), IntegrationError>
            var spaces: [ConfluenceSpaceRef] = []
            var spacesTruncated = false
            var confluence: String?
            if state != .ok {
                outcome = .failure(IntegrationError("registry-error"))
            } else if let connection = registry?.connection(id) {
                outcome = Result { try broker.resources(connection) }.map { ($0.projects, $0.truncated) }
                    .mapError { ($0 as? IntegrationError) ?? IntegrationError("provider-error") }
                if broker.capabilities["confluence.read"] ?? 0 >= 1 {
                    // The space list never fails the Jira list: a connection without the Confluence scopes shows that it needs one Reconnect.
                    if !AtlassianBinding.hasConfluenceScopes(connection.grantedScopes) {
                        confluence = "reconnect-needed"
                    } else {
                        do {
                            let listed = try broker.confluenceSpaces(connection)
                            spaces = listed.spaces
                            spacesTruncated = listed.truncated
                        } catch let error as IntegrationError { confluence = error.code } catch { confluence = "provider-error" }
                    }
                }
            } else {
                outcome = .failure(IntegrationError("unknown-connection"))
            }
            DispatchQueue.main.async {
                switch outcome {
                case let .success((projects, truncated)):
                    answer(projects, truncated, nil, spaces: spaces, spacesTruncated: spacesTruncated, confluence: confluence)
                case let .failure(error): answer([], false, error)
                }
                self.changed()
            }
        }
    }

    private func grant(_ message: [String: Any], tab: ChatTab, page: WKWebView, requestId: String, broker: IntegrationBroker) {
        guard let project = message["project"] as? String, ZeusPolicy.isProjectID(project),
              FileManager.default.fileExists(atPath: Paths.workspace + "/clients/\(project)/project.json") else {
            result(page, requestId, .failure(IntegrationError("unknown-project")))
            return
        }
        if message["sharepointSites"] != nil || message["oneDriveFolders"] != nil {
            grantMicrosoft(message, project: project, tab: tab, page: page, requestId: requestId, broker: broker)
            return
        }
        guard let list = message["jiraProjects"] as? [Any], list.count <= IntegrationGrants.maxJiraProjects,
              let ids = list as? [String], Set(ids).count == ids.count, ids.allSatisfy({ !$0.isEmpty && $0.count <= 64 }) else {
            result(page, requestId, .failure(.invalidField("jiraProjects")))
            return
        }
        // `confluenceSpaces` is optional: a message without it changes only the Jira projects and keeps the spaces.
        var spaceIDs: [String]?
        if let raw = message["confluenceSpaces"] {
            guard let spaces = raw as? [String], spaces.count <= IntegrationGrants.maxConfluenceSpaces, Set(spaces).count == spaces.count,
                  spaces.allSatisfy({ !$0.isEmpty && $0.count <= 64 }) else {
                result(page, requestId, .failure(.invalidField("confluenceSpaces")))
                return
            }
            spaceIDs = spaces
        }
        let wantedSpaces = spaceIDs
        withConnection(message, page: page, requestId: requestId, broker: broker) { connection in
            // Jira projects and Confluence spaces belong to an Atlassian connection; the call would use its provider's token.
            guard connection.provider != MicrosoftBinding.providerID else {
                self.result(page, requestId, .failure(.invalidField("jiraProjects")))
                return
            }
            let current = connection.grants.first { $0.project == project }
            let jiraChange = IntegrationGrants.change(current: current, to: ids)
            let spaceChange = wantedSpaces.map { IntegrationGrants.changeSpaces(current: current, to: $0) } ?? .none
            var jiraAdded: [String] = []
            var spaceAdded: [String] = []
            if case let .increase(added) = jiraChange { jiraAdded = added }
            if case let .increase(added) = spaceChange { spaceAdded = added }
            if !spaceAdded.isEmpty, !AtlassianBinding.hasConfluenceScopes(connection.grantedScopes) {
                self.result(page, requestId, .failure(IntegrationError("reconnect-needed")))
                return
            }
            if jiraChange == .none, spaceChange == .none {
                self.result(page, requestId, .success((connection.id, nil)))
            } else if jiraAdded.isEmpty, spaceAdded.isEmpty, current != nil {
                // Only removes: applies at once, before the answer.
                let keptJira = (current?.jiraProjects ?? []).filter { ids.contains($0.id) }
                let keptSpaces = wantedSpaces.map { wanted in (current?.confluenceSpaces ?? []).filter { wanted.contains($0.id) } }
                self.change(page, requestId, connection: connection.id) {
                    try broker.setGrant(connection: connection.id, project: project, instance: nil, jiraProjects: keptJira,
                                        confluenceSpaces: keptSpaces)
                }
            } else {
                broker.work.async {
                    let prepared = self.prepareIncrease(broker: broker, connection: connection, project: project, ids: ids,
                                                        spaceIDs: wantedSpaces)
                    DispatchQueue.main.async {
                        switch prepared {
                        case let .failure(error): self.result(page, requestId, .failure(error))
                        case let .success((projects, spaces, answer)):
                            // The sheet names every project and space of the grant, and marks the new ones.
                            let names = projects.map { "\($0.key) - \($0.name)" + (jiraAdded.contains($0.id) ? " (new)" : "") }
                            // As `setGrant` does, a replacement project instance keeps none of the old spaces.
                            let keptSpaces = answer.instance == current?.instance ? current?.confluenceSpaces ?? [] : []
                            let spaceNames = (spaces ?? keptSpaces).map {
                                "\($0.key) - \($0.name)" + (spaceAdded.contains($0.id) ? " (new)" : "")
                            }
                            let sheet = Sheet.grant(project: answer.projectName ?? project, account: connection.accountName,
                                                    email: connection.accountEmail, site: connection.siteURL, projects: names,
                                                    spaces: spaceNames)
                            self.ask(sheet, tab: tab, page: page, requestId: requestId) {
                                self.change(page, requestId, connection: connection.id) {
                                    try broker.setGrant(connection: connection.id, project: project, instance: answer.instance,
                                                        jiraProjects: projects, confluenceSpaces: spaces)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// The grant of a Microsoft connection: the whole lists of SharePoint site IDs and OneDrive folder IDs of one Zeus project.
    private func grantMicrosoft(_ message: [String: Any], project: String, tab: ChatTab, page: WKWebView, requestId: String,
                                broker: IntegrationBroker) {
        func ids(_ field: String, limit: Int) -> [String]? {
            guard let list = message[field] as? [String], list.count <= limit, Set(list).count == list.count,
                  list.allSatisfy({ !$0.isEmpty && $0.count <= 420 && !IntegrationText.hasControl($0) }) else { return nil }
            return list
        }
        guard let siteIDs = ids("sharepointSites", limit: IntegrationGrants.maxSharePointSites) else {
            result(page, requestId, .failure(.invalidField("sharepointSites")))
            return
        }
        guard let folderIDs = ids("oneDriveFolders", limit: IntegrationGrants.maxOneDriveFolders) else {
            result(page, requestId, .failure(.invalidField("oneDriveFolders")))
            return
        }
        guard microsoftPages.contains(page) else {
            result(page, requestId, .failure(IntegrationError("provider-unavailable")))
            return
        }
        withConnection(message, page: page, requestId: requestId, broker: broker) { connection in
            guard connection.provider == MicrosoftBinding.providerID else {
                self.result(page, requestId, .failure(.invalidField("sharepointSites")))
                return
            }
            let current = connection.grants.first { $0.project == project }
            let siteChange = IntegrationGrants.changeSites(current: current, to: siteIDs)
            let folderChange = IntegrationGrants.changeFolders(current: current, to: folderIDs)
            var added: [String] = []
            if case let .increase(list) = siteChange { added += list }
            if case let .increase(list) = folderChange { added += list }
            if siteChange == .none, folderChange == .none {
                self.result(page, requestId, .success((connection.id, nil)))
            } else if added.isEmpty, current != nil {
                // Only removes: applies at once, before the answer.
                let keptSites = (current?.sharepointSites ?? []).filter { siteIDs.contains($0.id) }
                let keptFolders = (current?.oneDriveFolders ?? []).filter { folderIDs.contains($0.id) }
                self.change(page, requestId, connection: connection.id) {
                    try broker.setMicrosoftGrant(connection: connection.id, project: project, instance: nil, sites: keptSites, folders: keptFolders)
                }
            } else {
                broker.work.async {
                    let prepared = self.prepareMicrosoftIncrease(broker: broker, connection: connection, project: project,
                                                                 siteIDs: siteIDs, folderIDs: folderIDs)
                    DispatchQueue.main.async {
                        switch prepared {
                        case let .failure(error): self.result(page, requestId, .failure(error))
                        case let .success((sites, folders, answer)):
                            let siteNames = sites.map { $0.name + (added.contains($0.id) ? " (new)" : "") }
                            let folderNames = folders.map { $0.name + (added.contains($0.id) ? " (new)" : "") }
                            let sheet = Sheet.grantMicrosoft(project: answer.projectName ?? project, account: connection.accountName,
                                                             email: connection.accountEmail, organization: connection.siteName,
                                                             sites: siteNames, folders: folderNames)
                            self.ask(sheet, tab: tab, page: page, requestId: requestId) {
                                self.change(page, requestId, connection: connection.id) {
                                    try broker.setMicrosoftGrant(connection: connection.id, project: project, instance: answer.instance,
                                                                 sites: sites, folders: folders)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Before a Microsoft increase: the sites and folders by ID from Microsoft, and the project policy with its instance.
    private func prepareMicrosoftIncrease(broker: IntegrationBroker, connection: IntegrationConnection, project: String,
                                          siteIDs: [String], folderIDs: [String])
        -> Result<([MicrosoftResourceRef], [MicrosoftResourceRef], PolicyAnswer), IntegrationError> {
        let answer: PolicyAnswer
        do { answer = try broker.policy.project(project) } catch let error as IntegrationError {
            return .failure(error)
        } catch { return .failure(IntegrationError("policy-unavailable")) }
        guard answer.eligible, answer.instance != nil else {
            return .failure(IntegrationError("project-blocked", message: answer.message ?? "This project cannot use integrations.",
                                             extra: ["reason": .string(answer.reason ?? "not-eligible")]))
        }
        if PrivacyStore.isProtected(project: project) {
            return .failure(IntegrationError("project-blocked", message: "Integrations are off for projects with Client names protection.",
                                             extra: ["reason": .string("client-names-protected")]))
        }
        let current = connection.grants.first { $0.project == project }
        let keptSites = answer.instance == current?.instance ? current?.sharepointSites ?? [] : []
        let keptFolders = answer.instance == current?.instance ? current?.oneDriveFolders ?? [] : []
        var visible: (sites: [MicrosoftResourceRef], folders: [MicrosoftResourceRef]) = ([], [])
        if !siteIDs.allSatisfy({ id in keptSites.contains { $0.id == id } }) || !folderIDs.allSatisfy({ id in keptFolders.contains { $0.id == id } }) {
            do {
                let found = try broker.microsoftResources(connection)
                visible = (found.sites, found.folders)
            } catch let error as IntegrationError { return .failure(error) } catch { return .failure(IntegrationError("provider-error")) }
        }
        var sites: [MicrosoftResourceRef] = []
        for id in siteIDs {
            guard let found = keptSites.first(where: { $0.id == id }) ?? visible.sites.first(where: { $0.id == id }) else {
                return .failure(.invalidField("sharepointSites"))
            }
            sites.append(found)
        }
        var folders: [MicrosoftResourceRef] = []
        for id in folderIDs {
            guard let found = keptFolders.first(where: { $0.id == id }) ?? visible.folders.first(where: { $0.id == id }) else {
                return .failure(.invalidField("oneDriveFolders"))
            }
            folders.append(found)
        }
        return .success((sites, folders, answer))
    }

    /// Before an increase: the Jira projects and Confluence spaces by ID from the provider, and the project policy with its instance.
    /// `spaces` is nil when the message did not name spaces.
    private func prepareIncrease(broker: IntegrationBroker, connection: IntegrationConnection, project: String, ids: [String],
                                 spaceIDs: [String]?) -> Result<([JiraProjectRef], [ConfluenceSpaceRef]?, PolicyAnswer), IntegrationError> {
        let answer: PolicyAnswer
        do { answer = try broker.policy.project(project) } catch let error as IntegrationError {
            return .failure(error)
        } catch { return .failure(IntegrationError("policy-unavailable")) }
        guard answer.eligible, answer.instance != nil else {
            return .failure(IntegrationError("project-blocked", message: answer.message ?? "This project cannot use integrations.",
                                             extra: ["reason": .string(answer.reason ?? "not-eligible")]))
        }
        if PrivacyStore.isProtected(project: project) {
            return .failure(IntegrationError("project-blocked", message: "Integrations are off for projects with Client names protection.",
                                             extra: ["reason": .string("client-names-protected")]))
        }
        let current = connection.grants.first { $0.project == project }?.jiraProjects ?? []
        var visible: [JiraProjectRef] = []
        if !ids.allSatisfy({ id in current.contains { $0.id == id } }) {
            do { visible = try broker.resources(connection).projects } catch let error as IntegrationError {
                return .failure(error)
            } catch { return .failure(IntegrationError("provider-error")) }
        }
        var projects: [JiraProjectRef] = []
        for id in ids {
            guard let found = visible.first(where: { $0.id == id }) ?? current.first(where: { $0.id == id }) else {
                return .failure(.invalidField("jiraProjects"))
            }
            projects.append(found)
        }
        guard let spaceIDs else { return .success((projects, nil, answer)) }
        let currentSpaces = connection.grants.first { $0.project == project }?.confluenceSpaces ?? []
        var visibleSpaces: [ConfluenceSpaceRef] = []
        if !spaceIDs.allSatisfy({ id in currentSpaces.contains { $0.id == id } }) {
            do { visibleSpaces = try broker.confluenceSpaces(connection).spaces } catch let error as IntegrationError {
                return .failure(error)
            } catch { return .failure(IntegrationError("provider-error")) }
        }
        var spaces: [ConfluenceSpaceRef] = []
        for id in spaceIDs {
            guard let found = visibleSpaces.first(where: { $0.id == id }) ?? currentSpaces.first(where: { $0.id == id }) else {
                return .failure(.invalidField("confluenceSpaces"))
            }
            spaces.append(found)
        }
        return .success((projects, spaces, answer))
    }

    private func pause(_ message: [String: Any], tab: ChatTab, page: WKWebView, requestId: String, broker: IntegrationBroker) {
        guard let paused = IntegrationJSON.bool(message["paused"]) else {
            result(page, requestId, .failure(.invalidField("paused")))
            return
        }
        withConnection(message, page: page, requestId: requestId, broker: broker) { connection in
            if paused {
                self.change(page, requestId, connection: connection.id) { try broker.setPaused(connection.id, true) }
                return
            }
            let names = connection.grants.map { Self.projectName($0.project) }
            self.ask(.resume(connection.displayName, provider: connection.provider, projects: names), tab: tab, page: page, requestId: requestId) {
                self.change(page, requestId, connection: connection.id) { try broker.setPaused(connection.id, false) }
            }
        }
    }

    /// The `name` of `project.json`, else the project ID.
    static func projectName(_ project: String) -> String {
        guard ZeusPolicy.isProjectID(project),
              let data = FileManager.default.contents(atPath: Paths.workspace + "/clients/\(project)/project.json"),
              let name = IntegrationJSON.object(data)?["name"] as? String, !name.isEmpty else { return project }
        return IntegrationText.clean(name)
    }

    // MARK: Open in a new tab

    /// The new tab resumes the Claude Code session of the tab; when its chat page has loaded and the tab is still idle with
    /// the same unsent text, the tab closes and its Claude Code ends, so that one tab owns the session. A new tab that does
    /// not continue, or a tab that became busy or changed its unsent text meanwhile, closes the new tab, and the tab stays.
    private func reopen(tab: ChatTab, page: WKWebView, requestId: String) {
        tab.continuation { [weak self, weak tab] state in
            guard let self, let tab else { return }
            guard let state else {
                self.result(page, requestId, .failure(IntegrationError("tab-busy")))
                return
            }
            let opened: ChatTab
            do {
                guard let tab = try self.openTab?(tab, state) else {
                    self.result(page, requestId, .failure(IntegrationError("try-again")))
                    return
                }
                opened = tab
            } catch {
                Trace.log("integrations: new tab not opened: \(error.localizedDescription)")
                self.result(page, requestId, .failure(IntegrationError("try-again")))
                return
            }
            let oldSession = tab.session, old = tab.session.pid, new = opened.session.pid
            opened.onContinued = { [weak self, weak tab, weak opened] continued in
                guard let self else { return }
                guard continued else {
                    Trace.log("integrations: new tab \(new) did not continue tab \(old)")
                    self.result(page, requestId, .failure(IntegrationError("try-again")))
                    opened?.closeWithoutCheck()
                    return
                }
                guard let tab, tab.session === oldSession else {
                    self.result(page, requestId, .success((nil, nil)))
                    return
                }
                tab.continuation { [weak self, weak tab, weak opened] now in
                    guard let self else { return }
                    guard let tab, tab.session === oldSession else {
                        self.result(page, requestId, .success((nil, nil)))
                        return
                    }
                    guard let now, now.draft == state.draft, now.terminalDraft == state.terminalDraft else {
                        Trace.log("integrations: tab \(old) changed while the new tab \(new) started; the new tab closes")
                        self.result(page, requestId, .failure(IntegrationError("tab-busy")))
                        opened?.closeWithoutCheck()
                        return
                    }
                    Trace.log("integrations: tab \(old) continues in the new tab \(new)")
                    self.result(page, requestId, .success((nil, nil)))
                    tab.closeWithoutCheck()
                }
            }
        }
    }

    // MARK: Status

    private func sendStatus(to page: WKWebView, requestId: String?) {
        guard let tab = tabs?().first(where: { $0.webView === page }) else { return }
        guard tab.mode == .standard else {
            var event: [String: Any] = ["type": "integrations-status", "thisTab": ["state": "eu", "detail": NSNull(), "canReopen": false],
                                        "providers": [Any](), "connections": [Any](), "attempts": [Any]()]
            if let requestId { event["requestId"] = requestId }
            Trace.log("integrations: status thisTab=eu")
            send(event, to: page)
            return
        }
        guard let broker else { return }
        let pid = tab.session.pid
        let microsoftPage = microsoftPages.contains(page)
        tab.checkTasks { [weak self, weak page] check in
            guard let self else { return }
            let idle = check.tasks.isEmpty
            broker.work.async {
                var event = self.status(broker: broker, session: pid, idle: idle, microsoft: microsoftPage)
                if let requestId { event["requestId"] = requestId }
                DispatchQueue.main.async {
                    guard let page else { return }
                    Trace.log("integrations: status thisTab=\((event["thisTab"] as? [String: Any])?["state"] as? String ?? "-")")
                    self.send(event, to: page)
                }
            }
        }
    }

    /// The status event of a Standard tab (work queue).
    private func status(broker: IntegrationBroker, session pid: pid_t, idle: Bool, microsoft: Bool) -> [String: Any] {
        let (tabState, detail) = broker.tabState(session: pid)
        let canReopen = idle && (tabState == "new-tab-needed" || tabState == "missing-file")
        let zeus: [String: Any]
        switch broker.policy.version() {
        case .ok: zeus = ["state": "ok", "message": NSNull()]
        case .tooOld: zeus = ["state": "too-old", "message": IntegrationError.message(for: "zeus-too-old")]
        case .unavailable: zeus = ["state": "unavailable", "message": IntegrationError.message(for: "policy-unavailable")]
        }
        let (state, body) = broker.registryState()
        let registryMessage: Any
        switch state {
        case .ok: registryMessage = NSNull()
        case .keychainUnavailable: registryMessage = "Unlock the Keychain so that Zeus can read its integration settings."
        case .damaged: registryMessage = "Zeus could not verify the integration settings on this Mac."
        case .newer: registryMessage = "Integration settings were written by a newer Zeus app. Update the Zeus app."
        case .unreadable: registryMessage = "Zeus could not read the integration settings on this Mac."
        }
        let providers = IntegrationProviders.available(testProviders: broker.config.testProviders)
            .filter { microsoft || $0.id != MicrosoftBinding.providerID }.map {
            ["id": $0.id, "name": $0.name, "products": $0.products, "available": true] as [String: Any]
        }
        let reconnecting = broker.signIns.connecting
        let rows: [[String: Any]] = (body?.connections ?? []).filter { microsoft || $0.provider != MicrosoftBinding.providerID }.map { connection in
            let live = broker.connections.state(connection, connecting: reconnecting.contains(connection.id))
            let message: Any = ["idle", "ready", "paused", "connecting"].contains(live.state)
                ? NSNull() : (live.state == "rate-limited"
                    ? IntegrationError.rateLimited(live.retryAfter ?? 0, provider: connection.provider).message
                    : IntegrationError.message(for: live.state, provider: connection.provider))
            let grants: [[String: Any]] = connection.grants.map { grant in
                var row: [String: Any] = ["project": grant.project, "projectName": Self.projectName(grant.project),
                                          "jiraProjects": grant.jiraProjects.map(\.json), "confluenceSpaces": grant.confluenceSpaces.map(\.json),
                                          "blocked": blocked(grant, broker: broker) as Any? ?? NSNull()]
                if connection.provider == MicrosoftBinding.providerID {
                    row["sharepointSites"] = grant.sharepointSites.map(\.summary)
                    row["oneDriveFolders"] = grant.oneDriveFolders.map(\.summary)
                }
                return row
            }
            return ["id": connection.id, "provider": connection.provider, "displayName": connection.displayName,
                    "account": ["name": connection.accountName, "email": connection.accountEmail as Any? ?? NSNull()],
                    "site": ["name": connection.siteName, "url": connection.siteURL], "access": "read", "enforcedBy": "zeus",
                    "modes": ["standard"], "state": live.state, "message": message, "retryAfter": live.retryAfter as Any? ?? NSNull(),
                    "checkedAt": live.checkedAt as Any? ?? NSNull(), "grants": grants]
        }
        let attempts: [[String: Any]] = broker.signIns.all.filter { microsoft || $0.provider != MicrosoftBinding.providerID }.map {
            ["attempt": $0.id, "provider": $0.provider, "connection": $0.connection as Any? ?? NSNull(), "phase": $0.phase]
        }
        return ["type": "integrations-status", "thisTab": ["state": tabState, "detail": detail as Any? ?? NSNull(), "canReopen": canReopen],
                "zeus": zeus, "registry": ["state": state.rawValue, "message": registryMessage], "providers": providers,
                "connections": rows, "attempts": attempts,
                // The page reads `capabilities["sharepoint.read"]` to show the SharePoint lists; an older page never sees it.
                "capabilities": broker.capabilities.filter { microsoft || $0.key != "sharepoint.read" }]
    }

    /// "Blocked by project" of a grant: the project policy, the app's Client names check, or a replaced project.
    private func blocked(_ grant: IntegrationGrant, broker: IntegrationBroker) -> [String: Any]? {
        answersLock.lock()
        var cached = projectAnswers[grant.project]
        answersLock.unlock()
        if cached == nil || Date().timeIntervalSince(cached!.at) > 20 {
            let result = Result { try broker.policy.project(grant.project) }.mapError { ($0 as? IntegrationError) ?? IntegrationError("policy-unavailable") }
            cached = (Date(), result)
            answersLock.lock()
            projectAnswers[grant.project] = cached
            answersLock.unlock()
        }
        switch cached!.result {
        case let .failure(error): return ["reason": error.code, "message": error.message]
        case let .success(answer):
            if !answer.eligible {
                return ["reason": answer.reason ?? "not-eligible", "message": answer.message ?? "This project cannot use integrations."]
            }
            if PrivacyStore.isProtected(project: grant.project) {
                return ["reason": "client-names-protected", "message": "Integrations are off for projects with Client names protection."]
            }
            if answer.instance != grant.instance {
                return ["reason": "project-replaced", "message": IntegrationError.message(for: "project-replaced")]
            }
            return nil
        }
    }

    // MARK: Sheets

    enum Sheet {
        case connect(provider: String)
        case reconnect(account: String, site: String, provider: String)
        case grant(project: String, account: String, email: String?, site: String, projects: [String], spaces: [String])
        case grantMicrosoft(project: String, account: String, email: String?, organization: String, sites: [String], folders: [String])
        case resume(String, provider: String, projects: [String])
        case signOut(String, provider: String)
        case reset

        var name: String {
            switch self {
            case .connect: return "connect"
            case .reconnect: return "reconnect"
            case .grant, .grantMicrosoft: return "grant"
            case .resume: return "resume"
            case .signOut: return "sign-out"
            case .reset: return "reset"
            }
        }

        /// Title, text, and action button. The app builds the words from the registry, the provider, and `project.json`;
        /// the page cannot change them.
        var words: (title: String, text: String, action: String) {
            switch self {
            case .connect(MicrosoftBinding.providerID):
                return ("Connect Microsoft 365?", "Zeus opens Microsoft in your browser. Sign in, then allow Zeus.\n\nZeus only reads SharePoint "
                    + "and OneDrive files. No Zeus project can use the connection until you share sites or folders with that project.\n\n"
                    + "To connect a client's organization, type its domain (client.com). Leave empty for your own organization.", "Open browser")
            case .connect:
                return ("Connect Atlassian?", "Zeus opens Atlassian in your browser. Sign in, then allow Zeus.\n\nZeus only reads Jira. "
                    + "No Zeus project can use the connection until you share it with that project.", "Open browser")
            case let .reconnect(account, site, MicrosoftBinding.providerID):
                return ("Sign in to Microsoft 365 again?", "Use the same account (\(account)) and organization (\(site)). Project access stays as it is.",
                        "Open browser")
            case let .reconnect(account, site, _):
                return ("Sign in to Atlassian again?", "Use the same account (\(account)) and site (\(site)). Project access stays as it is.",
                        "Open browser")
            case let .grant(project, account, email, site, projects, spaces):
                let who = email.map { "\(account) (\($0))" } ?? account
                if spaces.isEmpty {
                    return ("Share Jira with “\(project)”?", "Account: \(who)\nSite: \(site)\nJira projects: \(projects.joined(separator: ", "))\n"
                        + "Access: Read only in Zeus\n\nChats in this project can read these Jira issues and send their text to Claude.", "Share")
                }
                let product = projects.isEmpty ? "Confluence" : "Jira and Confluence"
                var lines = "Account: \(who)\nSite: \(site)\n"
                if !projects.isEmpty { lines += "Jira projects: \(projects.joined(separator: ", "))\n" }
                lines += "Confluence spaces: \(spaces.joined(separator: ", "))\nAccess: Read only in Zeus\n\n"
                let readable = projects.isEmpty ? "Confluence pages" : "Jira issues and Confluence pages"
                return ("Share \(product) with “\(project)”?", lines + "Chats in this project can read these \(readable) and send their text to Claude.", "Share")
            case let .grantMicrosoft(project, account, email, organization, sites, folders):
                let who = email.map { "\(account) (\($0))" } ?? account
                var lines = "Account: \(who)\nOrganization: \(organization)\n"
                if !sites.isEmpty { lines += "SharePoint sites: \(sites.joined(separator: ", "))\n" }
                if !folders.isEmpty { lines += "OneDrive folders, with everything inside them: \(folders.joined(separator: ", "))\n" }
                return ("Share SharePoint with “\(project)”?", lines + "Access: Read only in Zeus\n\n"
                    + "Chats in this project can read the files in these places and send their text to Claude.", "Share")
            case let .resume(name, MicrosoftBinding.providerID, projects):
                let text = projects.isEmpty ? "No project can read SharePoint with it yet." : "Chats in \(projects.joined(separator: ", ")) can read SharePoint again."
                return ("Resume \(name)?", text, "Resume")
            case let .resume(name, _, projects):
                let text = projects.isEmpty ? "No project can read Jira with it yet." : "Chats in \(projects.joined(separator: ", ")) can read Jira again."
                return ("Resume \(name)?", text, "Resume")
            case let .signOut(name, MicrosoftBinding.providerID):
                return ("Sign out of \(name)?", "Zeus forgets this sign-in and its access for every project. Chats keep what they already read.\n\n"
                    + "Microsoft keeps its record that you allowed Zeus. You can remove it at myaccount.microsoft.com.", "Sign out")
            case let .signOut(name, _):
                return ("Sign out of \(name)?", "Zeus forgets this sign-in and its access for every project. Chats keep what they already read.\n\n"
                    + "Atlassian keeps its record that you allowed Zeus. You can remove it in your Atlassian account settings.", "Sign out")
            case .reset:
                return ("Reset integrations?", "Zeus signs out of every app and forgets all project access on this Mac.", "Reset")
            }
        }
    }

    /// Shows a sheet on the window of the requesting tab. **Cancel** is the default button (Return); the action button has
    /// no key equivalent, so typing in the chat cannot press it. One sheet at a time: another request gets `busy`.
    private func ask(_ kind: Sheet, tab: ChatTab, page: WKWebView, requestId: String, onAction: @escaping () -> Void) {
        guard sheet == nil, let window = tab.host?.window, window.attachedSheet == nil else {
            result(page, requestId, .failure(IntegrationError("busy")))
            return
        }
        let words = kind.words
        let alert = NSAlert()
        alert.messageText = words.title
        alert.informativeText = words.text
        let cancel = alert.addButton(withTitle: "Cancel")
        let action = alert.addButton(withTitle: words.action)
        sheetText = ""
        sheetField = nil
        if case .connect(MicrosoftBinding.providerID) = kind {
            // The organization to sign in to: the page sends only the provider, so the choice is made here, in the app's own sheet.
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            field.placeholderString = "client.com (empty: your own organization)"
            alert.accessoryView = field
            sheetField = field
        }
        sheet = alert
        #if DEBUG
        // The words of the sheet, so that a test reads what the person would read.
        if let path = DebugEnvironment.value("ZEUS_APP_TEST_SHEET_TEXT"), let line = try? JSONSerialization.data(
            withJSONObject: ["kind": kind.name, "title": words.title, "text": words.text]) {
            if let handle = FileHandle(forWritingAtPath: path) ?? { FileManager.default.createFile(atPath: path, contents: nil); return FileHandle(forWritingAtPath: path) }() {
                handle.seekToEndOfFile()
                handle.write(line + Data("\n".utf8))
                try? handle.close()
            }
        }
        #endif
        tab.host?.select(tab)
        Front.show(window)
        Front.activate()
        Front.beginSheet(alert, for: window) { [weak self] response in
            guard let self else { return }
            self.sheet = nil
            self.sheetText = self.sheetField?.stringValue ?? ""
            self.sheetField = nil
            if response == .alertSecondButtonReturn {
                Trace.log("integrations: sheet \(kind.name) action")
                onAction()
            } else {
                Trace.log("integrations: sheet \(kind.name) cancelled")
                self.result(page, requestId, .failure(IntegrationError("cancelled")))
            }
        }
        // NSAlert gives the buttons their keys when it shows (Escape to a button named Cancel), so the keys are set after.
        cancel.keyEquivalent = "\r"
        action.keyEquivalent = ""
        let returnKey = alert.buttons.first { $0.keyEquivalent == "\r" }?.title ?? "none"
        Trace.log("integrations: sheet \(kind.name) default=\(returnKey) action-key=\(action.keyEquivalent.isEmpty ? "none" : "set")")
    }

    // MARK: Tests

    #if DEBUG
    /// Debug test actions (app/test/integrations, app/test/sim): "test-integration-sheet:<n>" presses button n of the open
    /// sheet (0 Cancel, 1 the action); "test-integration-frame-post:<json>" posts from an artifact frame of the last tab;
    /// "test-integration-popup-post:<json>" posts from the newest Zeus Editor window.
    func testAction(_ action: String, _ argument: String, lastTab: ChatTab?) -> Bool {
        switch action {
        case "test-integration-sheet":
            guard let sheet, let index = Int(argument), let parent = sheet.window.sheetParent else {
                Trace.log("integrations: test sheet none")
                return true
            }
            parent.endSheet(sheet.window, returnCode: NSApplication.ModalResponse(rawValue: 1000 + index))
        case "test-integration-sheet-text":
            sheetField?.stringValue = argument
        // Return on the open sheet: the button that has Return as its key equivalent takes it. A test app cannot take
        // the focus from the app in front, so the test presses that button as AppKit does for the key.
        case "test-integration-sheet-key":
            guard let sheet else {
                Trace.log("integrations: test sheet none")
                return true
            }
            let buttons = sheet.buttons.filter { $0.keyEquivalent == "\r" }
            Trace.log("integrations: test sheet return-key buttons=\(buttons.map(\.title))")
            buttons.first?.performClick(nil)
        // A Zeus Editor pop-up of the last tab's page (`window.open` of a local page).
        case "test-integration-open-popup":
            lastTab?.webView.evaluateJavaScript("window.open('/review/integrations-test', '_blank'); void 0")
        // The main frame of the last tab goes to another page (another local server).
        case "test-integration-navigate":
            if let url = URL(string: argument) { lastTab?.webView.load(URLRequest(url: url)) }
        case "test-integration-frame-post":
            let script = """
                const frame = document.createElement('iframe');
                frame.setAttribute('sandbox', 'allow-scripts');
                frame.srcdoc = '<script>window.webkit.messageHandlers.zeusApp.postMessage(' + message + ');<\\/script>';
                document.body.appendChild(frame);
                """
            lastTab?.webView.callAsyncJavaScript(script, arguments: ["message": argument], in: nil, in: .page)
        case "test-integration-popup-post":
            EditorWindowController.newestWebView?.callAsyncJavaScript("window.webkit.messageHandlers.zeusApp.postMessage(JSON.parse(message))",
                                                                     arguments: ["message": argument], in: nil, in: .page)
        default: return false
        }
        return true
    }
    #endif
}

extension IntegrationError {
    static func invalidField(_ field: String) -> IntegrationError {
        IntegrationError("invalid", message: "\(field) is not valid.", extra: ["field": .string(field)])
    }
}

extension Result where Failure == IntegrationError {
    var failureCode: String? {
        if case let .failure(error) = self { return error.code }
        return nil
    }
}
