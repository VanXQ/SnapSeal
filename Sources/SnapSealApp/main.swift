import AppKit
import Darwin
import Foundation
import RedactionCore

if CommandLine.arguments.contains("--vision-worker") {
    var idleTimeout: TimeInterval = 45
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--idle-timeout"),
       idx + 1 < args.count,
       let parsed = TimeInterval(args[idx + 1]),
       parsed.isFinite,
       parsed > 0 {
        idleTimeout = parsed
    }
    Darwin.exit(VisionWorkerServer.run(idleTimeoutSeconds: idleTimeout))
}

if CommandLine.arguments.contains("--launch-at-login-status") {
    print(LaunchAtLoginManager.currentState().statusLabel)
    Darwin.exit(0)
}

if CommandLine.arguments.contains("--enable-launch-at-login") {
    do {
        let state = try LaunchAtLoginManager.setEnabled(true)
        print(state.statusLabel)
        Darwin.exit(0)
    } catch {
        fputs("Failed to enable Launch at Login: \(error.localizedDescription)\n", stderr)
        Darwin.exit(1)
    }
}

if CommandLine.arguments.contains("--disable-launch-at-login") {
    do {
        let state = try LaunchAtLoginManager.setEnabled(false)
        print(state.statusLabel)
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
