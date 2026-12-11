import Foundation

// The text of a SharePoint or OneDrive file (docs/integrations.md, "Microsoft 365 binding"). Graph renders Office files as
// PDF, and a PDF becomes text in a child process of the app with a time limit, an output limit, and an empty environment, so
// that a hostile file can hang or crash only the child. The child is the app's own executable in `--integrations-pdf-text`
// mode (`IntegrationPDFChild.swift`); the unit test starts a shell script instead.

enum FileText {
    static let childArgument = "--integrations-pdf-text"
    static let timeLimit: TimeInterval = 20
    static let outputLimit = 1_000_000

    /// The text of a plain text file: UTF-8, else UTF-16 with a byte order mark, else Latin-1.
    static func plain(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return text }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// The text of a PDF from the child process. `file-unreadable` when the child fails, runs too long, or writes too much.
    static func pdf(_ data: Data, command: (path: String, arguments: [String])?, timeLimit: TimeInterval = FileText.timeLimit,
                    outputLimit: Int = FileText.outputLimit) throws -> String {
        guard let command else { throw IntegrationError("file-unreadable") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.path)
        process.arguments = command.arguments
        process.environment = [:]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { throw IntegrationError("file-unreadable") }
        // A child that ends before it reads everything must give an error on the write, never SIGPIPE (which would end the whole app).
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // The PDF goes in and the text comes out on their own threads, so that a child that stops reading or writing cannot block us.
        DispatchQueue.global().async {
            try? input.fileHandleForWriting.write(contentsOf: data)
            try? input.fileHandleForWriting.close()
        }
        let box = OutputBox()
        let reading = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let handle = output.fileHandleForReading
            while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
                if !box.add(chunk, limit: outputLimit) { process.terminate(); break }
            }
            reading.signal()
        }
        var timedOut = false
        if finished.wait(timeout: .now() + timeLimit) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        }
        _ = reading.wait(timeout: .now() + 2)
        let (bytes, overflow) = box.value
        guard !timedOut, !overflow, process.terminationStatus == 0 else {
            IntegrationTrace.log("pdf child ended: \(timedOut ? "time limit" : overflow ? "output limit" : "status \(process.terminationStatus)")")
            throw IntegrationError("file-unreadable")
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private final class OutputBox {
        private let lock = NSLock()
        private var data = Data()
        private var overflow = false

        /// False when the limit is passed.
        func add(_ chunk: Data, limit: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            data.append(chunk)
            if data.count > limit { overflow = true; return false }
            return true
        }

        var value: (Data, Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (data, overflow)
        }
    }
}
