import AppKit

// The LaunchAgent of the automations starts the app binary for one tick, without a window or a Dock icon.
if CommandLine.arguments.dropFirst().first == "--automations-tick" {
    exit(AutomationCenter.headlessTick())
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
