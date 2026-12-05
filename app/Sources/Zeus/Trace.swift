import Foundation

/// A debug log, written only when ZEUS_APP_TRACE names a file: setup events, session states, page loads.
/// The update lines (`UpdateLog.isUpdateLine`) also go to the update log, in every build.
enum Trace {
    private static let file: FileHandle? = {
        guard let path = DebugEnvironment.value("ZEUS_APP_TRACE"), !path.isEmpty else { return nil }
        // Appends, so that the new copy of an updated app writes after the old copy into the same file.
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        return descriptor < 0 ? nil : FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }()

    static func log(_ message: @autoclosure () -> String) {
        let text = message()
        let isUpdate = UpdateLog.isUpdateLine(text)
        guard file != nil || isUpdate else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
        file?.write(Data(line.utf8))
        if isUpdate { UpdateLog.shared.append(line) }
    }
}

/// The update log of every build, also a release build: the update lines of the trace, and only those, in
/// `~/Library/Logs/zeus-install/zeus-app.log` (Help > Open Install Logs). It keeps at most `limit` bytes: a full log
/// becomes `zeus-app.log.1` (the one before it goes), so both files together stay under twice the limit.
/// The old copy and the new copy of an update both append to it.
final class UpdateLog {
    static let shared = UpdateLog(url: URL(fileURLWithPath: Paths.logDir + "/zeus-app.log"))
    static let limit = 256 * 1024

    /// The prefixes of the update lines of the trace.
    static let prefixes = ["update:", "update window:", "app update:", "update check:", "update button:"]

    static func isUpdateLine(_ text: String) -> Bool { prefixes.contains { text.hasPrefix($0) } }

    let url: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "zeus.update-log")

    init(url: URL, limit: Int = UpdateLog.limit) {
        self.url = url
        self.limit = limit
    }

    /// Appends one line, in order, without blocking the caller. Errors are ignored: the log never stops the app.
    func append(_ line: String) {
        queue.async { self.write(line) }
    }

    /// Waits until every line is written (for the app's end and for tests).
    func flush() { queue.sync {} }

    private func write(_ line: String) {
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(line.utf8)
        let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 0, size + data.count > limit {
            let old = url.appendingPathExtension("1")
            try? manager.removeItem(at: old)
            try? manager.moveItem(at: url, to: old)
        }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard descriptor >= 0 else { return }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try? handle.write(contentsOf: data)
    }
}
