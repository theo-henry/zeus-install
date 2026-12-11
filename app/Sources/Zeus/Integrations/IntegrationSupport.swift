import CryptoKit
import Foundation

// Shared parts of Zeus integrations (docs/integrations.md): settings, error codes, JSON, and random values.
// The files in this folder other than IntegrationCenter.swift use only Foundation, Security, and Darwin, so that
// app/test/integrations/run.sh unit can build them without the app.

/// The settings of the integrations that come from the app. The app makes them once (`IntegrationCenter`); the unit
/// test makes its own.
struct IntegrationConfig {
    /// `<support>/Integrations`.
    var folder: String
    /// The Zeus workspace (`Paths.workspace`).
    var workspace: String
    /// The environment of the zeus commands (`ShellEnvironment.make`), before the integration changes.
    var commandEnvironment: () -> [String: String]
    /// The app's EU profile file, when there is one (`HandoffCLI`).
    var euProfileFile: () -> String?
    /// The app version for `hello`.
    var appVersion: String
    /// Debug builds: the stand-in origin (`ZEUS_APP_TEST_ATLASSIAN_URL`).
    var testAtlassianURL: URL?
    /// Debug builds: the stand-in origin of Microsoft sign-in, Graph and downloads (`ZEUS_APP_TEST_MICROSOFT_URL`).
    var testMicrosoftURL: URL? = nil
    /// Debug builds: the Entra client ID of a test (`ZEUS_APP_TEST_MICROSOFT_CLIENT_ID`), for a live check before Apolix IT's ID is built in.
    var testMicrosoftClientID: String? = nil
    /// The program that turns a PDF into text: the app's own executable and its child-mode argument. nil: files cannot be read.
    var pdfTextCommand: (path: String, arguments: [String])? = nil
    /// Debug builds: the providers that the test turns on (`ZEUS_APP_TEST_PROVIDERS`).
    var testProviders: [String]
    /// Debug builds: the app follows the authorization URL itself (`ZEUS_APP_TEST_INTEGRATIONS_BROWSER=follow`).
    var followBrowser: Bool
    /// The app's Client names check (`PrivacyStore.isProtected`), as a second layer to zeus check 9.
    var isProtected: (String) -> Bool
    /// Opens a URL in the system browser.
    var openBrowser: (URL) -> Void
}

/// The debug log of the integrations (the app sets it to `Trace.log`). It never gets tokens, tickets, account names or
/// emails, site URLs, issue keys, Jira text, search words, or JQL.
enum IntegrationTrace {
    static var sink: (String) -> Void = { _ in }
    static func log(_ message: String) { sink("integrations: " + message) }

    /// The outline of a tool answer for a trace: kinds, field counts and field names, never a value. The answer is the
    /// account's own data, and a map can be keyed by data (an ID, an issue key), so a key shows only when it is a short
    /// lower-case identifier (letters and underscores, at most 24) and is `?` otherwise.
    static func shape(_ result: AtlassianMCPClient.ToolResult) -> String {
        guard case let .value(value) = result else { return "tool error" }
        return outline(value, depth: 0)
    }

    private static func outline(_ value: Any, depth: Int) -> String {
        if let object = value as? [String: Any] {
            let names = object.keys.sorted().prefix(12).map { key in
                key.count <= 24 && !key.isEmpty && key.allSatisfy { $0.isASCII && ($0.isLowercase || $0 == "_") } ? key : "?"
            }
            return "object(\(object.count)){" + names.joined(separator: ",") + "}"
        }
        if let list = value as? [Any] {
            guard let first = list.first, depth == 0 else { return "list(\(list.count))" }
            return "list(\(list.count)) of " + outline(first, depth: 1)
        }
        if value is String { return "string" }
        if value is NSNumber { return "number" }
        return "other"
    }
}

/// The providers that release builds offer (docs/integrations.md, "Provider release gate"). A provider is added only when
/// the three parts are released and the binding is checked live against the real endpoint.
enum IntegrationProviders {
    static let released: [String] = ["atlassian"]
    /// Microsoft 365 joins `released` when its live check passed on a real tenant (docs/integrations.md, "Provider release gate").
    static let microsoftReleased = false

    struct Provider {
        let id: String
        let name: String
        let products: [String]
        /// The capabilities of the provider in `hello`.
        let capabilities: [String: Int]
    }

    static let all: [Provider] = [
        Provider(id: "atlassian", name: "Atlassian", products: ["Jira"], capabilities: ["jira.read": 1]),
        Provider(id: "microsoft", name: "Microsoft 365", products: ["SharePoint", "OneDrive"], capabilities: ["sharepoint.read": 1]),
    ]

    /// Microsoft 365 is offered when it is released and Apolix's Entra client is built in, or a debug build turns it on.
    static func microsoftOffered(testProviders: [String]) -> Bool {
        (microsoftReleased && !MicrosoftBinding.builtInClientID.isEmpty) || testProviders.contains("microsoft")
    }

    /// Confluence reads of the Atlassian binding. Release builds offer them only when this is true
    /// (docs/integrations.md, "Provider release gate"). The test switch offers them beside Jira.
    static let confluenceReleased = true

    static func confluenceOffered(testProviders: [String]) -> Bool { confluenceReleased || testProviders.contains("atlassian") }

    static func available(testProviders: [String]) -> [Provider] {
        all.filter { $0.id == "microsoft" ? microsoftOffered(testProviders: testProviders) : released.contains($0.id) || testProviders.contains($0.id) }.map { provider in
            guard provider.id == "atlassian", confluenceOffered(testProviders: testProviders) else { return provider }
            return Provider(id: provider.id, name: provider.name, products: provider.products + ["Confluence"],
                            capabilities: provider.capabilities.merging(["confluence.read": 1]) { max($0, $1) })
        }
    }

    static func capabilities(testProviders: [String]) -> [String: Int] {
        var result: [String: Int] = [:]
        for provider in available(testProviders: testProviders) { result.merge(provider.capabilities) { max($0, $1) } }
        return result
    }
}

/// An error of the broker (docs/integrations.md, "Error codes"), with the message that the model and the page see.
struct IntegrationError: Error, Equatable {
    let code: String
    var message: String
    var extra: [String: AnySendableJSON] = [:]

    init(_ code: String, message: String? = nil, extra: [String: AnySendableJSON] = [:]) {
        self.code = code
        self.message = message ?? IntegrationError.message(for: code)
        self.extra = extra
    }

    static func invalid(_ field: String, _ problem: String) -> IntegrationError {
        IntegrationError("invalid-arguments", message: "\(field): \(problem).", extra: ["field": .string(field)])
    }

    static func rateLimited(_ seconds: Int, provider: String = "atlassian") -> IntegrationError {
        IntegrationError("rate-limited", message: "\(providerName(provider)) asks Zeus to wait \(seconds) seconds.", extra: ["retryAfter": .int(seconds)])
    }

    static func providerName(_ provider: String) -> String { provider == "microsoft" ? "Microsoft" : "Atlassian" }

    /// The same error with the words of a provider (the codes that name the provider differ).
    func forProvider(_ provider: String) -> IntegrationError {
        guard provider == "microsoft" else { return self }
        if code == "rate-limited", case let .int(seconds)? = extra["retryAfter"] { return .rateLimited(seconds, provider: provider) }
        return IntegrationError(code, message: IntegrationError.message(for: code, provider: provider), extra: extra)
    }

    static func notFound(_ key: String) -> IntegrationError {
        IntegrationError("not-found", message: "Jira found no issue \(key) that this account can see.")
    }

    static func notEligible(reason: String, message: String) -> IntegrationError {
        IntegrationError("not-eligible", message: message, extra: ["reason": .string(reason)])
    }

    var json: [String: Any] {
        var result: [String: Any] = ["code": code, "message": message]
        for (key, value) in extra { result[key] = value.value }
        return result
    }

    static func message(for code: String, provider: String) -> String {
        guard provider == "microsoft" else { return message(for: code) }
        switch code {
        case "approval-needed": return "The Microsoft 365 administrator of this organization has not allowed Zeus."
        case "provider-changed": return "Microsoft changed its service. Update the Zeus app."
        case "out-of-grant": return "This SharePoint site or OneDrive folder is not shared with this Zeus project."
        case "offline": return "Zeus cannot reach Microsoft. Check the network."
        case "timeout": return "Microsoft did not answer in time."
        case "provider-error": return "Microsoft gave an error."
        case "provider-boundary-violation": return "Zeus stopped a Microsoft result that was outside the shared sites and folders."
        case "policy-changed": return "Access changed while Zeus read SharePoint. Zeus returned nothing."
        case "no-offline-access": return "Microsoft did not allow Zeus to stay signed in."
        case "reconnect-needed": return "Zeus needs one Reconnect in Settings > Integrations before it can read SharePoint."
        case "project-replaced": return "This project was renamed or made again. Share SharePoint with it again."
        default: return message(for: code)
        }
    }

    static func message(for code: String) -> String {
        switch code {
        case "file-not-found": return "SharePoint found no such file that this account can see."
        case "unsupported-file": return "Zeus reads only Word, PowerPoint, Excel, PDF and text files."
        case "file-too-large": return "This file is too large for Zeus to read (the limit is 25 MB)."
        case "file-unreadable": return "Zeus could not read the text of this file."
        case "invalid-organization": return "Enter the organization as a domain such as client.com, or leave it empty for your own."
        case "no-organization": return "This account has no Microsoft 365 organization that Zeus can use."
        case "unsupported-protocol": return "The Zeus app and Zeus Editor do not match. Update both."
        case "bad-request": return "Zeus Editor sent a request that the Zeus app does not know."
        case "unauthorized": return "This process may not use Zeus integrations."
        case "try-again": return "The Zeus app is busy. Try again."
        case "channel-stale": return "Integrations need a new chat tab."
        case "zeus-too-old": return "Zeus needs an update before chats can use integrations."
        case "policy-unavailable": return "Zeus could not check the project policy of this chat."
        case "registry-error": return "The integration settings on this Mac need attention. Open Settings > Integrations."
        case "no-connection": return "This chat's project has no such connection. Call list_connections."
        case "connection-paused": return "The consultant paused this connection in Settings > Integrations."
        case "needs-sign-in": return "This connection needs a new sign-in in Settings > Integrations."
        case "keychain-unavailable":
            return "The Mac Keychain did not give Zeus the sign-in. Unlock the Keychain, then use Check connection in Settings > Integrations."
        case "approval-needed": return "The Atlassian administrator has not allowed Zeus."
        case "provider-changed": return "Atlassian changed its service. Update the Zeus app."
        case "unknown-tool": return "Zeus has no such integration tool."
        case "reconnect-needed": return "Zeus needs one Reconnect in Settings > Integrations before it can read Confluence."
        case "confluence-blocked": return "The Atlassian administrator has not allowed Zeus to read Confluence."
        case "confluence-not-found": return "Confluence found no such page that this account can see."
        case "confluence-changed": return "Atlassian changed its Confluence service. Update the Zeus app."
        case "out-of-grant": return "This Jira project or Confluence space is not shared with this Zeus project."
        case "offline": return "Zeus cannot reach Atlassian. Check the network."
        case "timeout": return "Atlassian did not answer in time."
        case "provider-error": return "Atlassian gave an error."
        case "provider-boundary-violation": return "Zeus stopped a Jira result that was outside the shared projects."
        case "policy-changed": return "Access changed while Zeus read Jira. Zeus returned nothing."
        case "cancelled": return "The request was cancelled."
        case "broker-unavailable": return "The Zeus app is not available. Use a chat tab of the Zeus app."
        // Sign-in (progress `failed`) and page answers.
        case "cancelled-in-browser": return "The sign-in was cancelled in the browser."
        case "no-site": return "This Atlassian account has no Jira site that Zeus can use."
        case "no-offline-access": return "Atlassian did not allow Zeus to stay signed in."
        case "different-account": return "You signed in with another account or site. Sign out, then connect the new account."
        case "busy": return "Another Zeus question is open. Answer it first."
        case "unknown-connection": return "Zeus does not know this connection."
        case "unknown-project": return "Zeus does not know this project."
        case "provider-unavailable": return "This app is not available in this Zeus app."
        case "not-in-standard-tab": return "Integrations work only in Standard chat tabs."
        case "tab-busy": return "Zeus is working in this tab. Try again when the task ends."
        case "project-replaced": return "This project was renamed or made again. Share Jira with it again."
        default: return "Zeus integrations had an error."
        }
    }
}

/// A JSON value that can cross queues.
enum AnySendableJSON: Equatable {
    case string(String)
    case int(Int)

    var value: Any {
        switch self {
        case let .string(text): return text
        case let .int(number): return number
        }
    }
}

enum IntegrationJSON {
    /// The canonical bytes of a JSON value: sorted keys, no escaped slashes, no white space (the registry MAC).
    static func canonical(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }

    /// Compact JSON text.
    static func text(_ value: Any) -> String {
        String(decoding: (try? canonical(value)) ?? Data("null".utf8), as: UTF8.self)
    }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any]
    }

    /// An integer of a JSON object, never a Bool or a floating-point number.
    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double == double.rounded(), abs(double) < 9e15 else { return nil }
        return number.intValue
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

enum IntegrationRandom {
    static func bytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "no random bytes")
        return bytes
    }

    static func hex(_ count: Int) -> String { bytes(count).map { String(format: "%02x", $0) }.joined() }

    static func base64url(_ count: Int) -> String { Base64URL.encode(Data(bytes(count))) }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base += "=" }
        return Data(base64Encoded: base)
    }
}

enum IntegrationCrypto {
    static func hmac(key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    /// Compares two values in a time that does not depend on where they differ.
    static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }

    static func equal(_ a: String, _ b: String) -> Bool { equal(Data(a.utf8), Data(b.utf8)) }
}

enum IntegrationTime {
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let lock = NSLock()

    static func string(_ date: Date = Date()) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

enum IntegrationText {
    /// Removes control characters other than `\n` and `\t`.
    static func clean(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\t" { result.append(scalar); continue }
            if scalar.properties.generalCategory == .control { continue }
            result.append(scalar)
        }
        return String(result)
    }

    static func hasControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// The first `limit` characters, and whether text was cut.
    static func cut(_ text: String, _ limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }
}

/// Small file helpers: atomic writes with one writer, and plain-file checks.
enum IntegrationFiles {
    static func isPlainFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// The folder `<int>`, made with mode 0700. False when it is a link or not a folder.
    static func prepareFolder(_ path: String) -> Bool {
        if !FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard isPlainFolder(path) else { return false }
        chmod(path, 0o700)
        return true
    }

    /// Writes a temporary file in the same folder, then renames it over `path` (mode 0600).
    static func writeAtomically(_ data: Data, to path: String) throws {
        let folder = (path as NSString).deletingLastPathComponent
        let temporary = folder + "/." + (path as NSString).lastPathComponent + "." + IntegrationRandom.hex(6)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw IntegrationError("registry-error") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            unlink(temporary)
            throw IntegrationError("registry-error")
        }
        guard rename(temporary, path) == 0 else {
            unlink(temporary)
            throw IntegrationError("registry-error")
        }
    }

    enum ReadResult {
        case missing
        case data(Data)
        case unreadable
    }

    /// The content of a regular file, without following a link.
    static func read(_ path: String) -> ReadResult {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 { return errno == ENOENT ? .missing : .unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return .unreadable }
        guard let data = try? handle.readToEnd() else { return .unreadable }
        return .data(data)
    }

    /// `exists`, `mtime_ns`, and `size` of a file, as `integrations policy` reports them in `inputs`.
    static func fingerprint(_ path: String) -> (exists: Bool, mtime: Int64?, size: Int64?) {
        var info = stat()
        guard stat(path, &info) == 0 else { return (false, nil, nil) }
        let nanoseconds = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        return (true, nanoseconds, Int64(info.st_size))
    }
}
