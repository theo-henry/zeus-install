import Darwin
import Foundation
import PDFKit

// The child process of `FileText.pdf`: reads a PDF from standard input and writes its text to standard output. It runs in the
// app's own executable (main.swift) before any window or setting is read, and holds no token: the parent gives it only the file.

enum PDFTextChild {
    static func run() -> Int32 {
        var limit = rlimit(rlim_cur: 15, rlim_max: 15)
        setrlimit(RLIMIT_CPU, &limit)
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let document = PDFDocument(data: data), !document.isLocked else { return 2 }
        var written = 0
        for index in 0 ..< min(document.pageCount, 300) {
            guard let text = document.page(at: index)?.string else { continue }
            let chunk = Data((text + "\n").utf8)
            FileHandle.standardOutput.write(chunk)
            written += chunk.count
            if written > FileText.outputLimit / 2 { break }
        }
        return 0
    }
}
