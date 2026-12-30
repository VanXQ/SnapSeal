import AppKit
import Darwin
import Foundation
import SnapSealVersion

if CommandLine.arguments.contains("--version") {
    print(String(cString: snapseal_git_desc()))
    Darwin.exit(0)
}

if CommandLine.arguments.contains("--launch-at-login-status") {
    print(LaunchAtLoginManager.currentState().rawValue)
    Darwin.exit(0)
}

if CommandLine.arguments.contains("--enable-launch-at-login") {
    do {
        let state = try LaunchAtLoginManager.setEnabled(true)
        print(state.rawValue)
        Darwin.exit(0)
    } catch {
        fputs("Failed to enable Launch at Login: \(error.localizedDescription)\n", stderr)
        Darwin.exit(1)
    }
}

if CommandLine.arguments.contains("--disable-launch-at-login") {
    do {
        let state = try LaunchAtLoginManager.setEnabled(false)
        print(state.rawValue)
        Darwin.exit(0)
    } catch {
        fputs("Failed to disable Launch at Login: \(error.localizedDescription)\n", stderr)
        Darwin.exit(1)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
