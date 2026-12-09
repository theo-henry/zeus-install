import Foundation

// HTTP for the broker: metadata, registration, tokens, revocation, and MCP. No request follows a redirect: a 3xx answer is
// `provider-error`, so that a bearer token never goes to another host. Only the system browser follows the redirects of
// the authorization URL.

struct HTTPAnswer {
    let status: Int
    /// Header names in lower case.
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// A request in progress that a cancel can stop.
final class HTTPCancel {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private(set) var cancelled = false

    func attach(_ task: URLSessionTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        self.task = task
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

protocol IntegrationHTTPClient {
    /// Off the main queue. Throws `offline`, `timeout`, or `cancelled`.
    func send(_ request: URLRequest, timeout: TimeInterval, cancel: HTTPCancel?) throws -> HTTPAnswer
}

final class URLSessionHTTPClient: NSObject, IntegrationHTTPClient, URLSessionTaskDelegate {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func send(_ request: URLRequest, timeout: TimeInterval, cancel: HTTPCancel?) throws -> HTTPAnswer {
        var request = request
        request.timeoutInterval = timeout
        request.httpShouldHandleCookies = false
        let done = DispatchSemaphore(value: 0)
        var result: Result<HTTPAnswer, IntegrationError> = .failure(IntegrationError("offline"))
        let task = session.dataTask(with: request) { data, response, error in
            if let error = error as? URLError {
                switch error.code {
                case .timedOut: result = .failure(IntegrationError("timeout"))
                case .cancelled: result = .failure(IntegrationError("cancelled"))
                default: result = .failure(IntegrationError("offline"))
                }
            } else if let response = response as? HTTPURLResponse {
                var headers: [String: String] = [:]
                for (key, value) in response.allHeaderFields {
                    if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
                }
                result = .success(HTTPAnswer(status: response.statusCode, headers: headers, body: data ?? Data()))
            }
            done.signal()
        }
        if let cancel, !cancel.attach(task) { throw IntegrationError("cancelled") }
        task.resume()
        if done.wait(timeout: .now() + timeout + 5) == .timedOut {
            task.cancel()
            throw IntegrationError("timeout")
        }
        return try result.get()
    }
}

extension URLRequest {
    static func json(_ url: URL, method: String = "POST", body: Any?, headers: [String: String] = [:]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    static func form(_ url: URL, _ fields: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = fields.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
        request.httpBody = Data(body.utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

/// The provider's HTTP errors (docs/integrations.md, "Atlassian binding", result check).
enum ProviderHTTP {
    /// Seconds of `Retry-After`, 60 when the provider gives none.
    static func retryAfter(_ answer: HTTPAnswer) -> Int {
        if let text = answer.header("retry-after"), let seconds = Int(text.trimmingCharacters(in: .whitespaces)), seconds >= 0 {
            return min(seconds, 3600)
        }
        return 60
    }

    /// Only code tokens of a refusal: the `error` and `scope` parameters of `WWW-Authenticate` and a JSON body's string
    /// `error` or `code`. A value shows only when it is one OAuth code token (lower-case letters, digits and `_ : -`, no space
    /// or dot; a scope is a list of such tokens), else as `?` and its length. Free text of the body can hold an issue key, a
    /// site or an e-mail address and never reaches the trace.
    static func refusalCodes(_ answer: HTTPAnswer) -> String {
        func token(_ value: Substring) -> String {
            let isCode = !value.isEmpty && value.count <= 60 && value.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || "_:-".contains($0)) }
            return isCode ? String(value) : "?\(value.count)"
        }
        func code(_ value: String, list: Bool = false) -> String {
            list ? value.split(separator: " ", omittingEmptySubsequences: true).prefix(12).map(token).joined(separator: " ") : token(Substring(value))
        }
        var parts: [String] = []
        if let header = answer.header("www-authenticate") {
            for name in ["error", "scope"] {
                if let range = header.range(of: name + "=\"") {
                    parts.append(name + "=" + code(String(header[range.upperBound...].prefix { $0 != "\"" }), list: name == "scope"))
                }
            }
        }
        if let object = IntegrationJSON.object(answer.body) {
            for name in ["error", "code"] {
                if let value = object[name] as? String { parts.append("body." + name + "=" + code(value)) }
            }
        }
        return parts.isEmpty ? "-" : parts.joined(separator: " ")
    }

    /// The error of an answer that is not a success, or nil.
    static func error(_ answer: HTTPAnswer) -> IntegrationError? {
        switch answer.status {
        case 200 ..< 300: return nil
        case 300 ..< 400:
            IntegrationTrace.log("provider \(answer.status): redirect")
            return IntegrationError("provider-error")
        case 401: return IntegrationError("needs-sign-in")
        case 403:
            IntegrationTrace.log("provider 403: \(refusalCodes(answer))")
            return IntegrationError("approval-needed")
        case 429: return .rateLimited(retryAfter(answer))
        default:
            if answer.header("retry-after") != nil { return .rateLimited(retryAfter(answer)) }
            IntegrationTrace.log("provider \(answer.status): \(refusalCodes(answer))")
            return IntegrationError("provider-error")
        }
    }
}

/// A Streamable HTTP MCP client for the five read operations of the binding. It sends `initialize` once per access token,
/// keeps the `Mcp-Session-Id` that it gets, and accepts a JSON answer or an event stream with one message.
final class AtlassianMCPClient {
    let resource: URL
    private let http: IntegrationHTTPClient
    private var sessionID: String?
    private var protocolVersion = "2025-06-18"
    private var initializedToken: String?
    private var nextID = 1
    private let lock = NSLock()

    init(resource: URL, http: IntegrationHTTPClient) {
        self.resource = resource
        self.http = http
    }

    /// Thrown when the access token was refused (HTTP 401): the caller refreshes once.
    struct Unauthorized: Error {}

    func reset() {
        lock.lock()
        sessionID = nil
        initializedToken = nil
        lock.unlock()
    }

    private func rpc(_ method: String, params: [String: Any], token: String, notification: Bool = false,
                     timeout: TimeInterval, cancel: HTTPCancel?) throws -> [String: Any]? {
        lock.lock()
        let id = nextID
        nextID += 1
        let session = sessionID
        let version = protocolVersion
        lock.unlock()
        var body: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        if !notification { body["id"] = id }
        var headers = ["Authorization": "Bearer " + token, "MCP-Protocol-Version": version]
        if let session { headers["Mcp-Session-Id"] = session }
        var request = URLRequest.json(resource, body: body, headers: headers)
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let answer = try http.send(request, timeout: timeout, cancel: cancel)
        let label = method == "tools/call" ? "tools/call \((params["name"] as? String) ?? "-")" : method
        if answer.status == 401 {
            IntegrationTrace.log("\(label) 401: \(ProviderHTTP.refusalCodes(answer))")
            throw Unauthorized()
        }
        if let error = ProviderHTTP.error(answer) {
            IntegrationTrace.log("\(label) refused")
            throw error
        }
        if let new = answer.header("mcp-session-id"), method == "initialize" {
            lock.lock()
            sessionID = new
            lock.unlock()
        }
        if notification { return nil }
        guard let message = Self.message(answer, id: id) else {
            IntegrationTrace.log("\(label): no message, content-type \(Self.contentKind(answer))")
            throw IntegrationError("provider-error")
        }
        if let rpcError = message["error"] {
            let code = (rpcError as? [String: Any]).flatMap { IntegrationJSON.int($0["code"]) }
            IntegrationTrace.log("\(label): JSON-RPC error code \(code.map(String.init) ?? "-")")
            throw IntegrationError("provider-error")
        }
        guard let result = message["result"] as? [String: Any] else {
            IntegrationTrace.log("\(label): result is not an object")
            throw IntegrationError("provider-error")
        }
        return result
    }

    private static func contentKind(_ answer: HTTPAnswer) -> String {
        let type = answer.header("content-type")?.lowercased() ?? ""
        if type.contains("text/event-stream") { return "event-stream" }
        if type.contains("json") { return "json" }
        return type.isEmpty ? "none" : "other"
    }

    /// The JSON-RPC answer with this id, from a JSON body or an event stream.
    static func message(_ answer: HTTPAnswer, id: Int) -> [String: Any]? {
        let type = answer.header("content-type")?.lowercased() ?? ""
        if type.contains("text/event-stream") {
            let text = String(decoding: answer.body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            for event in text.components(separatedBy: "\n\n") {
                let data = event.split(separator: "\n").filter { $0.hasPrefix("data:") }
                    .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
                if let object = IntegrationJSON.object(Data(data.utf8)), IntegrationJSON.int(object["id"]) == id { return object }
            }
            return nil
        }
        guard let object = IntegrationJSON.object(answer.body), IntegrationJSON.int(object["id"]) == id else { return nil }
        return object
    }

    private func ensureInitialized(token: String, timeout: TimeInterval, cancel: HTTPCancel?) throws {
        lock.lock()
        let ready = initializedToken == token
        if !ready {
            sessionID = nil
        }
        lock.unlock()
        if ready { return }
        let result = try rpc("initialize", params: [
            "protocolVersion": "2025-06-18",
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "Zeus", "version": "1"],
        ], token: token, timeout: timeout, cancel: cancel)
        lock.lock()
        if let version = result?["protocolVersion"] as? String { protocolVersion = version }
        initializedToken = token
        lock.unlock()
        _ = try rpc("notifications/initialized", params: [:], token: token, notification: true, timeout: timeout, cancel: cancel)
    }

    func listTools(token: String, timeout: TimeInterval = 30) throws -> [[String: Any]] {
        try ensureInitialized(token: token, timeout: timeout, cancel: nil)
        var tools: [[String: Any]] = []
        var cursor: String?
        repeat {
            let result = try rpc("tools/list", params: cursor.map { ["cursor": $0] } ?? [:], token: token, timeout: timeout, cancel: nil)
            tools += (result?["tools"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            cursor = result?["nextCursor"] as? String
        } while cursor != nil && tools.count < 1000
        return tools
    }

    func confluencePage(cloudID: String, page: String, token: String, cancel: HTTPCancel? = nil) throws -> ToolResult {
        let selector = page.allSatisfy(\.isNumber) ? "contentId" : "contentUrl"
        return try call(.getPage, ["cloudId": cloudID, selector: page, "detail": "full", "content_format": "markdown"],
                        token: token, cancel: cancel)
    }

    func confluenceSearch(cloudID: String, cql: String, limit: Int, token: String, cancel: HTTPCancel? = nil) throws -> ToolResult {
        try call(.searchPages, ["cloudId": cloudID, "cql": cql, "limit": limit], token: token, cancel: cancel)
    }

    enum ToolResult {
        case value(Any)
        /// The tool answered with `isError`.
        case toolError
    }

    /// The Atlassian v2 server wraps a tool's answer in a one-field `data` object (seen in the answer of `atlassianUserInfo`);
    /// the binding reads the answer inside it. Only that exact envelope is removed, once.
    static func unwrapEnvelope(_ value: Any) -> Any {
        if let object = value as? [String: Any], object.count == 1, let inner = object["data"] { return inner }
        return value
    }

    /// Calls a binding operation. The result is `structuredContent`, else the first text content parsed as JSON, with
    /// a one-field `data` envelope removed (`unwrapEnvelope`).
    func call(_ operation: AtlassianOperation, _ arguments: [String: Any], token: String, timeout: TimeInterval = 30,
              cancel: HTTPCancel? = nil) throws -> ToolResult {
        try ensureInitialized(token: token, timeout: timeout, cancel: cancel)
        var arguments = arguments
        if operation == .listProjects { arguments["name"] = AtlassianBinding.listProjectsTool }
        if operation == .listSpaces { arguments["name"] = operation.rawValue }
        let result = try rpc("tools/call", params: ["name": operation.wireName, "arguments": arguments], token: token,
                             timeout: timeout, cancel: cancel) ?? [:]
        if IntegrationJSON.bool(result["isError"]) == true { return .toolError }
        if let structured = result["structuredContent"] { return .value(Self.unwrapEnvelope(structured)) }
        for item in (result["content"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) where item["type"] as? String == "text" {
            guard let text = item["text"] as? String,
                  let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
            else {
                IntegrationTrace.log("tools/call \(operation.rawValue): text content is not JSON, length \((item["text"] as? String)?.count ?? 0)")
                throw IntegrationError("provider-error")
            }
            return .value(Self.unwrapEnvelope(value))
        }
        let kinds = (result["content"] as? [Any] ?? []).map { ($0 as? [String: Any])?["type"] as? String ?? "?" }
        IntegrationTrace.log("tools/call \(operation.rawValue): no usable content, item types \(kinds.map { String($0.filter(\.isLetter).prefix(16)) }.prefix(6).joined(separator: ","))")
        throw IntegrationError("provider-error")
    }
}
