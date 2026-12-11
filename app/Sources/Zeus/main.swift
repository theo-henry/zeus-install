import AppKit

// The LaunchAgent of the automations starts the app binary for one tick, without a window or a Dock icon.
if CommandLine.arguments.dropFirst().first == "--automations-tick" {
    exit(AutomationCenter.headlessTick())
}

// A file of Microsoft 365 becomes text in a child process of the app (IntegrationFileText.swift), away from the broker.
if CommandLine.arguments.dropFirst().first == FileText.childArgument {
    exit(PDFTextChild.run())
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
