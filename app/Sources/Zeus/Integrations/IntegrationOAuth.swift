import Darwin
import Foundation

// Sign-in (docs/integrations.md, "Sign-in"): OAuth 2.1 for a public client, with discovery, dynamic client registration,
// a loopback redirect, PKCE S256, and the resource indicator.

/// The hosts that the endpoints of a binding may use. A release build pins the provider's hosts with https; a debug build
/// with the stand-in pins only its origin, where http is allowed for 127.0.0.1.
struct HostPin: Equatable {
    /// `host` or `host:port`, in lower case.
    let authorities: Set<String>
    let allowLoopbackHTTP: Bool

    func allows(_ url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased() else { return false }
        let authority = url.port.map { "\(host):\($0)" } ?? host
        guard authorities.contains(authority) || (url.port == nil && authorities.contains(host)) else { return false }
        if url.scheme == "https" { return true }
        return allowLoopbackHTTP && url.scheme == "http" && host == "127.0.0.1"
    }
}

struct OAuthEndpoints: Equatable {
    let issuer: String
    let authorization: URL
    let token: URL
    let registration: URL
    let revocation: URL?
    let issParameterRequired: Bool
}

struct OAuthTokens {
    let access: String
    let refresh: String?
    let expiresAt: Date
    let scopes: [String]?
    /// The OpenID Connect identity token, when the provider sends one (Microsoft).
    var idToken: String? = nil
}

struct PKCE {
    let verifier: String
    let challenge: String

    static func make() -> PKCE {
        let verifier = IntegrationRandom.base64url(64)
        return PKCE(verifier: verifier, challenge: Base64URL.encode(IntegrationCrypto.sha256(Data(verifier.utf8))))
    }
}

enum IntegrationOAuth {
    static let callbackPath = "/integrations/callback"

    // MARK: Discovery

    /// The `resource_metadata` URL of a `WWW-Authenticate: Bearer resource_metadata="..."` header.
    static func resourceMetadataURL(_ header: String?) -> URL? {
        guard let header, let range = header.range(of: "resource_metadata=\"") else { return nil }
        let rest = header[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return URL(string: String(rest[..<end]))
    }

    /// `<origin>/.well-known/<name><path>` (RFC 9728 and RFC 8414 put the path after the well-known name).
    static func wellKnown(_ base: URL, _ name: String) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.path == "/" ? "" : components.path
        components.path = "/.well-known/" + name + path
        components.query = nil
        components.fragment = nil
        return components.url
    }

    static func trimmed(_ url: String) -> String { url.hasSuffix("/") ? String(url.dropLast()) : url }

    /// The authorization server of the protected resource metadata; `provider-changed` when `resource` differs.
    static func authorizationServer(protectedResource: [String: Any], resource: URL, pin: HostPin) throws -> URL {
        guard let named = protectedResource["resource"] as? String, trimmed(named) == trimmed(resource.absoluteString),
              let servers = protectedResource["authorization_servers"] as? [String], let first = servers.first,
              let server = URL(string: first), pin.allows(server) else { throw IntegrationError("provider-changed") }
        return server
    }

    /// Checks the authorization server metadata (RFC 8414, section 3.3) and the binding's pins.
    static func endpoints(metadata: [String: Any], server: URL, pin: HostPin) throws -> OAuthEndpoints {
        guard let issuer = metadata["issuer"] as? String, trimmed(issuer) == trimmed(server.absoluteString),
              let authorization = (metadata["authorization_endpoint"] as? String).flatMap(URL.init(string:)), pin.allows(authorization),
              let token = (metadata["token_endpoint"] as? String).flatMap(URL.init(string:)), pin.allows(token),
              let registration = (metadata["registration_endpoint"] as? String).flatMap(URL.init(string:)), pin.allows(registration),
              (metadata["code_challenge_methods_supported"] as? [String] ?? []).contains("S256")
        else { throw IntegrationError("provider-changed") }
        var revocation: URL?
        if let text = metadata["revocation_endpoint"] as? String {
            guard let url = URL(string: text), pin.allows(url) else { throw IntegrationError("provider-changed") }
            revocation = url
        }
        return OAuthEndpoints(issuer: issuer, authorization: authorization, token: token, registration: registration,
                              revocation: revocation,
                              issParameterRequired: IntegrationJSON.bool(metadata["authorization_response_iss_parameter_supported"]) == true)
    }

    private static func getJSON(_ url: URL, http: IntegrationHTTPClient) throws -> [String: Any]? {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let answer = try http.send(request, timeout: 30, cancel: nil)
        if (300 ..< 400).contains(answer.status) { throw IntegrationError("provider-error") }
        guard answer.status == 200 else { return nil }
        return IntegrationJSON.object(answer.body)
    }

    /// Steps 2 and 3: the MCP `initialize` without a token, the protected resource metadata, and the authorization server
    /// metadata, each checked.
    static func discover(resource: URL, pin: HostPin, http: IntegrationHTTPClient) throws -> OAuthEndpoints {
        let probe = URLRequest.json(resource, body: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any], "clientInfo": ["name": "Zeus", "version": "1"],
        ]], headers: ["Accept": "application/json, text/event-stream"])
        let answer = try http.send(probe, timeout: 30, cancel: nil)
        if (300 ..< 400).contains(answer.status) { throw IntegrationError("provider-error") }
        var metadataURL = answer.status == 401 ? resourceMetadataURL(answer.header("www-authenticate")) : nil
        if let url = metadataURL, !pin.allows(url) { metadataURL = nil }
        let fallback = wellKnown(resource, "oauth-protected-resource")
        guard let protected = try metadataURL.flatMap({ try getJSON($0, http: http) }) ?? fallback.flatMap({ try getJSON($0, http: http) })
        else { throw IntegrationError("provider-changed") }
        let server = try authorizationServer(protectedResource: protected, resource: resource, pin: pin)
        let metadata = try wellKnown(server, "oauth-authorization-server").flatMap { try getJSON($0, http: http) }
            ?? wellKnown(server, "openid-configuration").flatMap { try getJSON($0, http: http) }
        guard let metadata else { throw IntegrationError("provider-changed") }
        return try endpoints(metadata: metadata, server: server, pin: pin)
    }

    // MARK: Registration and authorization

    /// RFC 7591, for each attempt. A 4xx answer is `approval-needed`.
    static func register(_ endpoints: OAuthEndpoints, redirect: String, http: IntegrationHTTPClient) throws -> String {
        let body: [String: Any] = ["client_name": "Zeus", "redirect_uris": [redirect],
                                   "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                                   "token_endpoint_auth_method": "none"]
        let answer = try http.send(.json(endpoints.registration, body: body), timeout: 30, cancel: nil)
        if (400 ..< 500).contains(answer.status) { throw IntegrationError("approval-needed") }
        guard (200 ..< 300).contains(answer.status), let object = IntegrationJSON.object(answer.body),
              let client = object["client_id"] as? String, !client.isEmpty else { throw IntegrationError("provider-error") }
        return client
    }

    static func authorizationURL(_ endpoints: OAuthEndpoints, client: String, redirect: String, state: String, pkce: PKCE,
                                 resource: String, scopes: [String]) -> URL? {
        guard var components = URLComponents(url: endpoints.authorization, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: client),
            URLQueryItem(name: "redirect_uri", value: redirect), URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge), URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "resource", value: resource), URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
        ]
        // `+` in a query value means a space to many servers.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// Step 7: the callback. Returns the code, or throws the sign-in error.
    static func code(from query: [String: String], state: String, endpoints: OAuthEndpoints) throws -> String {
        guard let returned = query["state"], IntegrationCrypto.equal(returned, state) else { throw IntegrationError("provider-error") }
        if let iss = query["iss"] {
            guard trimmed(iss) == trimmed(endpoints.issuer) else { throw IntegrationError("provider-error") }
        } else if endpoints.issParameterRequired {
            throw IntegrationError("provider-error")
        }
        if let error = query["error"] {
            IntegrationTrace.log("authorization error \(error)")
            switch error {
            case "access_denied": throw IntegrationError("cancelled-in-browser")
            case "unauthorized_client", "invalid_client", "invalid_scope": throw IntegrationError("approval-needed")
            default: throw IntegrationError("provider-error")
            }
        }
        guard let code = query["code"], !code.isEmpty else { throw IntegrationError("provider-error") }
        return code
    }

    // MARK: Tokens

    static func tokens(_ answer: HTTPAnswer, now: Date = Date()) throws -> OAuthTokens {
        if (300 ..< 400).contains(answer.status) {
            IntegrationTrace.log("token answer \(answer.status): redirect")
            throw IntegrationError("provider-error")
        }
        let object = IntegrationJSON.object(answer.body) ?? [:]
        if answer.status == 400 || answer.status == 401 {
            // OAuth error codes and scope names are not secret; they say why a provider refused the scopes.
            IntegrationTrace.log("token error \(answer.status) \(object["error"] as? String ?? "-")")
            if object["error"] as? String == "invalid_grant" { throw IntegrationError("needs-sign-in") }
            if ["unauthorized_client", "invalid_client", "invalid_scope"].contains(object["error"] as? String ?? "") {
                throw IntegrationError("approval-needed")
            }
            throw IntegrationError("provider-error")
        }
        if answer.status == 429 { throw IntegrationError.rateLimited(ProviderHTTP.retryAfter(answer)) }
        guard answer.status == 200, let access = object["access_token"] as? String, !access.isEmpty else {
            IntegrationTrace.log("token answer \(answer.status) without an access token")
            throw IntegrationError("provider-error")
        }
        let expires = IntegrationJSON.int(object["expires_in"]) ?? 3600
        let scopes = (object["scope"] as? String).map { $0.split(separator: " ").map(String.init) }
        return OAuthTokens(access: access, refresh: (object["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                           expiresAt: now.addingTimeInterval(TimeInterval(expires)), scopes: scopes, idToken: object["id_token"] as? String)
    }

    static func exchange(_ endpoints: OAuthEndpoints, client: String, code: String, redirect: String, verifier: String,
                         resource: String, http: IntegrationHTTPClient) throws -> OAuthTokens {
        let request = URLRequest.form(endpoints.token, [("grant_type", "authorization_code"), ("code", code),
                                                        ("redirect_uri", redirect), ("client_id", client),
                                                        ("code_verifier", verifier), ("resource", resource)])
        return try tokens(try http.send(request, timeout: 30, cancel: nil))
    }

    static func refresh(token: URL, client: String, refreshToken: String, resource: String,
                        http: IntegrationHTTPClient) throws -> OAuthTokens {
        let request = URLRequest.form(token, [("grant_type", "refresh_token"), ("refresh_token", refreshToken),
                                              ("client_id", client), ("resource", resource)])
        return try tokens(try http.send(request, timeout: 30, cancel: nil))
    }

    /// Best effort, 10 seconds.
    static func revoke(_ url: URL, client: String, refreshToken: String, http: IntegrationHTTPClient) {
        let request = URLRequest.form(url, [("token", refreshToken), ("token_type_hint", "refresh_token"), ("client_id", client)])
        _ = try? http.send(request, timeout: 10, cancel: nil)
    }
}

/// The loopback listener of one sign-in: `127.0.0.1` on a port that the system chooses, for one request to
/// `/integrations/callback`. It answers with a plain page that loads nothing else.
final class LoopbackListener {
    let port: UInt16
    private let descriptor: Int32
    private let lock = NSLock()
    private var closed = false

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw IntegrationError("provider-error") }
        // Close on exec: a chat process that the app starts must not keep the sign-in callback socket.
        _ = fcntl(descriptor, F_SETFD, fcntl(descriptor, F_GETFD) | FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else { close(descriptor); throw IntegrationError("provider-error") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
    }

    var redirectURI: String { "http://127.0.0.1:\(port)\(IntegrationOAuth.callbackPath)" }

    /// Microsoft's public-client rule matches `http://localhost` with any port; it does not match `127.0.0.1`.
    var localhostRedirectURI: String { "http://localhost:\(port)\(IntegrationOAuth.callbackPath)" }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
    }

    deinit { cancel() }

    /// Waits for the callback until `deadline`. Returns its query, or nil after a cancel or the deadline.
    func wait(until deadline: Date) -> [String: String]? {
        while Date() < deadline {
            lock.lock()
            let isClosed = closed
            lock.unlock()
            if isClosed { return nil }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let left = max(0, deadline.timeIntervalSinceNow)
            guard poll(&poller, 1, Int32(min(left, 0.5) * 1000)) > 0 else { continue }
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { continue }
            if let query = handle(client) { return query }
        }
        return nil
    }

    private func handle(_ client: Int32) -> [String: String]? {
        defer { close(client) }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count < 16384, !data.contains(0x0A) {
            let count = read(client, &chunk, chunk.count)
            guard count > 0 else { break }
            data.append(contentsOf: chunk[0 ..< count])
        }
        let line = String(decoding: data.prefix { $0 != 0x0D && $0 != 0x0A }, as: UTF8.self)
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET", let components = URLComponents(string: String(parts[1])),
              components.path == IntegrationOAuth.callbackPath else {
            respond(client, status: "404 Not Found", text: "Not found.")
            return nil
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] where query[item.name] == nil { query[item.name] = item.value ?? "" }
        respond(client, status: "200 OK", text: "You can close this tab and go back to Zeus.")
        return query
    }

    private func respond(_ client: Int32, status: String, text: String) {
        let body = Data(text.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
            + "Content-Security-Policy: default-src 'none'\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        let reply = Data(head.utf8) + body
        reply.withUnsafeBytes { buffer in _ = write(client, buffer.baseAddress, buffer.count) }
    }
}
