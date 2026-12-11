import Foundation

// Microsoft 365 over the network: the Entra sign-in of a public client (authorization code with PKCE and a loopback redirect)
// and the Graph reads that the binding may send. Microsoft has no dynamic client registration and no revocation endpoint, so
// this is not the MCP sign-in of Atlassian. No request follows a redirect on its own: the one redirect that a file download
// has is read by hand, checked against a list of Microsoft hosts, and sent without the bearer token.

enum MicrosoftOAuth {
    /// The issuer that a connection stores: its organization's v2.0 address.
    static func issuer(_ endpoints: MicrosoftEndpoints, tenant: String) -> String {
        endpoints.login.absoluteString + "/" + tenant + "/v2.0"
    }

    private static func url(_ endpoints: MicrosoftEndpoints, tenant: String, _ name: String) -> URL {
        endpoints.login.appendingPathComponent(tenant).appendingPathComponent("oauth2/v2.0").appendingPathComponent(name)
    }

    /// The sign-in address in the system browser. `prompt=select_account` lets a person with several accounts choose one.
    static func authorizationURL(_ endpoints: MicrosoftEndpoints, authority: String, redirect: String, state: String, pkce: PKCE) -> URL? {
        guard var components = URLComponents(url: url(endpoints, tenant: authority, "authorize"), resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "client_id", value: endpoints.clientID), URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirect), URLQueryItem(name: "response_mode", value: "query"),
            URLQueryItem(name: "scope", value: MicrosoftBinding.requestScopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state), URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "prompt", value: "select_account"),
        ]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// The callback: the code, or the sign-in error. Entra answers an organization that needs its administrator's consent
    /// with `access_denied` and an AADSTS code in the description; only the code is read, never shown or logged.
    static func code(from query: [String: String], state: String) throws -> String {
        guard let returned = query["state"], IntegrationCrypto.equal(returned, state) else { throw IntegrationError("provider-error") }
        if let iss = query["iss"], !iss.hasPrefix("https://login.microsoftonline.com/") { throw IntegrationError("provider-error") }
        if let error = query["error"] {
            let description = query["error_description"] ?? ""
            let consentCodes = ["AADSTS65001", "AADSTS90094", "AADSTS900941", "AADSTS65004", "AADSTS500202"]
            IntegrationTrace.log("authorization error \(error.prefix(40))")
            if error == "access_denied", !consentCodes.contains(where: description.contains) { throw IntegrationError("cancelled-in-browser") }
            if error == "access_denied" || ["consent_required", "invalid_scope", "unauthorized_client", "invalid_client"].contains(error) {
                throw IntegrationError("approval-needed")
            }
            throw IntegrationError("provider-error")
        }
        guard let code = query["code"], !code.isEmpty else { throw IntegrationError("provider-error") }
        return code
    }

    /// The token answer of Entra, with its consent errors: a refused permission is `approval-needed`, and a sign-in that needs
    /// the person again (a new factor, a changed password) is `needs-sign-in`.
    private static func tokens(_ answer: HTTPAnswer) throws -> OAuthTokens {
        if answer.status == 400 || answer.status == 401 {
            let error = IntegrationJSON.object(answer.body)?["error"] as? String ?? ""
            if ["consent_required", "invalid_scope", "unauthorized_client", "invalid_client"].contains(error) { throw IntegrationError("approval-needed") }
            if error == "interaction_required" { throw IntegrationError("needs-sign-in") }
        }
        return try IntegrationOAuth.tokens(answer)
    }

    static func exchange(_ endpoints: MicrosoftEndpoints, authority: String, code: String, redirect: String, verifier: String,
                         http: IntegrationHTTPClient) throws -> OAuthTokens {
        let request = URLRequest.form(url(endpoints, tenant: authority, "token"), [
            ("client_id", endpoints.clientID), ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect),
            ("code_verifier", verifier), ("scope", MicrosoftBinding.requestScopes.joined(separator: " ")),
        ])
        return try tokens(try http.send(request, timeout: 30, cancel: nil))
    }

    static func refresh(_ endpoints: MicrosoftEndpoints, tenant: String, clientID: String, refreshToken: String,
                        http: IntegrationHTTPClient) throws -> OAuthTokens {
        let request = URLRequest.form(url(endpoints, tenant: tenant, "token"), [
            ("client_id", clientID), ("grant_type", "refresh_token"), ("refresh_token", refreshToken),
            ("scope", MicrosoftBinding.requestScopes.joined(separator: " ")),
        ])
        return try tokens(try http.send(request, timeout: 30, cancel: nil))
    }
}

/// The Graph reads of the binding. Each call takes the access token; HTTP 401 throws `Unauthorized` so that the caller refreshes once.
final class MicrosoftGraphClient {
    struct Unauthorized: Error {}

    let endpoints: MicrosoftEndpoints
    private let http: IntegrationHTTPClient

    init(endpoints: MicrosoftEndpoints, http: IntegrationHTTPClient) {
        self.endpoints = endpoints
        self.http = http
    }

    /// What a failure answer means for a call: `forbidden` and `notFound` differ between a list (the administrator's refusal)
    /// and one file (the account cannot see it).
    struct Meaning {
        var forbidden = IntegrationError("approval-needed")
        var notFound = IntegrationError("file-not-found")
        var badRequest = IntegrationError("provider-error")
    }

    /// Only the Graph error code: a short identifier such as `itemNotFound`, never the message (it can hold a file name).
    private static func graphCode(_ answer: HTTPAnswer) -> String {
        let code = ((IntegrationJSON.object(answer.body)?["error"] as? [String: Any])?["code"] as? String) ?? "-"
        return code.count <= 40 && code.allSatisfy({ $0.isASCII && $0.isLetter }) ? code : "?"
    }

    private func check(_ answer: HTTPAnswer, _ meaning: Meaning) throws {
        switch answer.status {
        case 200 ..< 300: return
        case 401:
            // SharePoint refuses a B2B guest with 401 and `accessDenied` while the token is valid; only a token Graph does not
            // accept (`InvalidAuthenticationToken`) is worth a refresh.
            if Self.graphCode(answer) == "accessDenied" {
                IntegrationTrace.log("graph 401: accessDenied")
                throw meaning.forbidden
            }
            throw Unauthorized()
        case 403:
            IntegrationTrace.log("graph 403: \(Self.graphCode(answer))")
            throw meaning.forbidden
        case 404:
            IntegrationTrace.log("graph 404: \(Self.graphCode(answer))")
            throw meaning.notFound
        case 400, 406, 415:
            IntegrationTrace.log("graph \(answer.status): \(Self.graphCode(answer))")
            throw meaning.badRequest
        case 429, 503, 504:
            throw IntegrationError.rateLimited(ProviderHTTP.retryAfter(answer), provider: MicrosoftBinding.providerID)
        default:
            if let error = ProviderHTTP.error(answer) { throw error.forProvider(MicrosoftBinding.providerID) }
            throw IntegrationError("provider-error")
        }
    }

    /// An address inside Graph (`path` begins with `/`), or the `@odata.nextLink` that Graph sent, which must stay on Graph.
    private func address(_ pathOrLink: String) throws -> URL {
        if pathOrLink.hasPrefix("/") {
            guard let url = URL(string: endpoints.graph.absoluteString + pathOrLink) else { throw IntegrationError("provider-error") }
            return url
        }
        guard let url = URL(string: pathOrLink), endpoints.pin.allows(url), url.path.hasPrefix(endpoints.graph.path + "/") else {
            IntegrationTrace.log("graph link refused")
            throw IntegrationError("provider-error")
        }
        return url
    }

    private func send(_ url: URL, method: String = "GET", body: Any? = nil, token: String, meaning: Meaning, timeout: TimeInterval,
                      cancel: HTTPCancel?) throws -> [String: Any] {
        var request = URLRequest.json(url, method: method, body: body, headers: ["Authorization": "Bearer " + token])
        if body == nil { request.httpMethod = method }
        let answer = try http.send(request, timeout: timeout, cancel: cancel)
        try check(answer, meaning)
        guard let object = IntegrationJSON.object(answer.body) else {
            IntegrationTrace.log("graph answer is not an object, status \(answer.status)")
            throw IntegrationError("provider-error")
        }
        return object
    }

    func get(_ pathOrLink: String, token: String, meaning: Meaning = Meaning(), timeout: TimeInterval = 30, cancel: HTTPCancel? = nil) throws -> [String: Any] {
        try send(try address(pathOrLink), token: token, meaning: meaning, timeout: timeout, cancel: cancel)
    }

    func post(_ path: String, body: Any, token: String, meaning: Meaning = Meaning(), timeout: TimeInterval = 30, cancel: HTTPCancel? = nil) throws -> [String: Any] {
        try send(try address(path), method: "POST", body: body, token: token, meaning: meaning, timeout: timeout, cancel: cancel)
    }

    /// The pages of a list: each page's `value`, following `@odata.nextLink` up to `limit` items.
    /// `more` is true when Graph has pages that were not read.
    func list(_ path: String, token: String, limit: Int, meaning: Meaning = Meaning(), cancel: HTTPCancel? = nil) throws -> (items: [Any], more: Bool) {
        var items: [Any] = []
        var next: String? = path
        var pages = 0
        while let link = next {
            let page = try get(link, token: token, meaning: meaning, cancel: cancel)
            guard let values = page["value"] as? [Any] else { throw IntegrationError("provider-error") }
            items += values
            next = (page["@odata.nextLink"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            pages += 1
            if items.count >= limit { return (Array(items.prefix(limit)), next != nil || items.count > limit) }
            if pages >= 20 { return (items, next != nil) }
        }
        return (items, false)
    }

    static func escaped(_ part: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return part.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    // MARK: Reads of the binding

    /// The signed-in account: Graph's object ID and its display name and mail.
    func me(token: String, cancel: HTTPCancel? = nil) throws -> (id: String, name: String, mail: String?) {
        let user = try get("/me?$select=id,displayName,mail,userPrincipalName", token: token, cancel: cancel)
        guard let id = user["id"] as? String, !id.isEmpty else { throw IntegrationError("provider-changed") }
        let name = IntegrationText.clean(user["displayName"] as? String ?? id)
        return (id, name, (user["mail"] as? String ?? user["userPrincipalName"] as? String).map(IntegrationText.clean))
    }

    /// The root SharePoint site of the organization, when the account may read it: a guest of a client's organization often may not,
    /// so nothing depends on it and a refusal is nil.
    func rootSite(token: String, cancel: HTTPCancel? = nil) throws -> (url: String, name: String)? {
        let none = Meaning(forbidden: IntegrationError("no-drive"), notFound: IntegrationError("no-drive"), badRequest: IntegrationError("no-drive"))
        do {
            let site = try get("/sites/root?$select=id,displayName,webUrl", token: token, meaning: none, cancel: cancel)
            guard let url = site["webUrl"] as? String, MicrosoftBinding.addressParts(url) != nil else { return nil }
            return (IntegrationOAuth.trimmed(url), IntegrationText.clean(site["displayName"] as? String ?? ""))
        } catch let error as IntegrationError where error.code == "no-drive" { return nil }
    }

    /// The organization's display name, when the account may read it (a guest may not).
    func organizationName(token: String, cancel: HTTPCancel? = nil) throws -> String? {
        let none = Meaning(forbidden: IntegrationError("no-drive"), notFound: IntegrationError("no-drive"), badRequest: IntegrationError("no-drive"))
        do {
            let answer = try get("/organization?$select=displayName", token: token, meaning: none, cancel: cancel)
            let name = ((answer["value"] as? [Any])?.first as? [String: Any])?["displayName"] as? String
            return name.map(IntegrationText.clean).flatMap { $0.isEmpty ? nil : $0 }
        } catch let error as IntegrationError where error.code == "no-drive" { return nil }
    }

    /// The SharePoint sites that the account can see, at most 500.
    func sites(token: String, cancel: HTTPCancel? = nil) throws -> (sites: [MicrosoftResourceRef], truncated: Bool) {
        let (items, more) = try list("/sites?search=*&$select=id,displayName,webUrl&$top=50", token: token, limit: 500, cancel: cancel)
        // A page whose items all lack an id is a changed shape, not an empty site list.
        if !items.isEmpty, items.allSatisfy({ ($0 as? [String: Any])?["id"] == nil }) { throw IntegrationError("provider-error") }
        var seen = Set<String>()
        let found = items.compactMap { MicrosoftBinding.site($0) }.filter { seen.insert($0.id).inserted }
        return (MicrosoftBinding.qualified(found), more)
    }

    /// The folders of the account's own OneDrive: the folders at the root and the folders directly below them, at most 500.
    func folders(token: String, cancel: HTTPCancel? = nil) throws -> (folders: [MicrosoftResourceRef], truncated: Bool) {
        let select = "$select=id,name,webUrl,folder,parentReference&$top=200"
        // A guest in a client's organization usually has no OneDrive there: that is an empty list (`no-drive`), not a failure of the connection.
        let noDrive = Meaning(forbidden: IntegrationError("no-drive"), notFound: IntegrationError("no-drive"), badRequest: IntegrationError("no-drive"))
        let (top, topMore): ([Any], Bool)
        do { (top, topMore) = try list("/me/drive/root/children?" + select, token: token, limit: 500, meaning: noDrive, cancel: cancel) } catch let error as IntegrationError where error.code == "no-drive" {
            return ([], false)
        }
        var result: [MicrosoftResourceRef] = []
        var truncated = topMore
        var roots: [(ref: MicrosoftResourceRef, name: String)] = []
        for item in top {
            guard let object = item as? [String: Any], object["folder"] != nil,
                  let name = object["name"] as? String, let ref = MicrosoftBinding.folder(object, path: name) else { continue }
            result.append(ref)
            roots.append((ref, name))
        }
        // One level of subfolders, with a limit on the calls that a page open can make.
        for (index, root) in roots.enumerated() {
            guard let found = MicrosoftBinding.split(itemID: root.ref.id) else { continue }
            if index >= 40 || result.count >= 500 { truncated = true; break }
            let path = "/drives/\(Self.escaped(found.drive))/items/\(Self.escaped(found.item))/children?" + select
            let (children, more) = try list(path, token: token, limit: 200, cancel: cancel)
            if more { truncated = true }
            for child in children {
                guard let object = child as? [String: Any], let name = object["name"] as? String,
                      let ref = MicrosoftBinding.folder(object, path: root.name + "/" + name) else { continue }
                if result.count >= 500 { truncated = true; break }
                result.append(ref)
            }
        }
        var seen = Set<String>()
        return (result.filter { seen.insert($0.id).inserted }, truncated)
    }

    /// A 403 or 404 on one file is that file's refusal, not the administrator's: it must not become the connection's state.
    private static let fileMeaning = Meaning(forbidden: IntegrationError("file-not-found"), notFound: IntegrationError("file-not-found"))

    /// The metadata of one file or folder (never its content).
    func item(drive: String, id: String, token: String, cancel: HTTPCancel? = nil) throws -> [String: Any] {
        try get("/drives/\(Self.escaped(drive))/items/\(Self.escaped(id))?$select=id,name,webUrl,size,file,folder,parentReference,lastModifiedDateTime",
                token: token, meaning: Self.fileMeaning, cancel: cancel)
    }

    /// The metadata of the item at a web address (Graph's sharing API: `u!` and the address in base64url).
    func item(webURL: String, token: String, cancel: HTTPCancel? = nil) throws -> [String: Any] {
        let encoded = "u!" + Base64URL.encode(Data(webURL.utf8))
        return try get("/shares/\(Self.escaped(encoded))/driveItem?$select=id,name,webUrl,size,file,folder,parentReference,lastModifiedDateTime",
                       token: token, meaning: Self.fileMeaning, cancel: cancel)
    }

    func search(_ body: [String: Any], token: String, cancel: HTTPCancel? = nil) throws -> [String: Any] {
        try post("/search/query", body: body, token: token, meaning: Meaning(forbidden: IntegrationError("approval-needed")), cancel: cancel)
    }

    /// The bytes of a file, or of its PDF rendering. Graph answers with a redirect to a pre-authenticated address; the bearer
    /// token goes only to Graph, and the redirect is followed only to a Microsoft host.
    func content(drive: String, id: String, asPDF: Bool, token: String, cancel: HTTPCancel? = nil) throws -> Data {
        var path = "/drives/\(Self.escaped(drive))/items/\(Self.escaped(id))/content"
        if asPDF { path += "?format=pdf" }
        let url = try address(path)
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        var answer = try http.send(request, timeout: 30, cancel: cancel)
        if [301, 302, 303, 307, 308].contains(answer.status) {
            guard let location = answer.header("location"), let target = URL(string: location), endpoints.allowsDownload(target) else {
                IntegrationTrace.log("graph download redirect refused")
                throw IntegrationError("provider-error")
            }
            answer = try http.send(URLRequest(url: target), timeout: 60, cancel: cancel)
            if (300 ..< 400).contains(answer.status) { throw IntegrationError("provider-error") }
        }
        try check(answer, Meaning(forbidden: IntegrationError("file-not-found"), notFound: IntegrationError("file-not-found"),
                                  badRequest: IntegrationError("unsupported-file")))
        guard answer.body.count <= MicrosoftBinding.maxFileBytes else { throw IntegrationError("file-too-large") }
        return answer.body
    }
}
