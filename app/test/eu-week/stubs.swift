import Foundation

// The few app parts that EUCost.swift uses, for the unit test only.
enum Paths {
    static let appSupport = ProcessInfo.processInfo.environment["ZEUS_TEST_APP_SUPPORT"] ?? NSTemporaryDirectory()
}

enum Trace {
    static func log(_ message: @autoclosure () -> String) {}
}

enum DebugEnvironment {
    static func value(_ name: String) -> String? { nil }
}
