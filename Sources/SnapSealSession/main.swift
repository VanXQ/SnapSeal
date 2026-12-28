import AppKit
import Darwin
import Foundation
import SessionIPC

struct SessionLaunchConfig: Sendable {
    let ipcStdio: Bool
    let hostPID: pid_t
    let closedPinsDirectoryURL: URL?
    let idleTimeoutSeconds: TimeInterval
    let initialAutoCopyOnSelection: Bool

    static func parse(arguments: [String]) -> SessionLaunchConfig {
        let ipcStdio = arguments.contains("--ipc-stdio")

        var hostPID: pid_t = 0
        if let idx = arguments.firstIndex(of: "--host-pid"),
           idx + 1 < arguments.count,
           let parsed = Int32(arguments[idx + 1]),
           parsed > 0 {
            hostPID = pid_t(parsed)
        }

        // Default nil = strictly in-memory bounded closed-pin history (zero disk persistence).
        // Disk archiving is only enabled when explicitly requested via `--closed-pins-dir`.
        let closedPinsDirectoryURL: URL?
        if let idx = arguments.firstIndex(of: "--closed-pins-dir"),
           idx + 1 < arguments.count,
           !arguments[idx + 1].isEmpty {
            closedPinsDirectoryURL = URL(fileURLWithPath: arguments[idx + 1], isDirectory: true)
        } else {
            closedPinsDirectoryURL = nil
        }

        var idleTimeoutSeconds: TimeInterval = 45
        if let idx = arguments.firstIndex(of: "--idle-timeout"),
           idx + 1 < arguments.count,
           let parsed = TimeInterval(arguments[idx + 1]),
           parsed.isFinite,
           parsed > 0 {
            idleTimeoutSeconds = parsed
        }

        var initialAutoCopyOnSelection = true
        if let idx = arguments.firstIndex(of: "--auto-copy"),
           idx + 1 < arguments.count {
            let raw = arguments[idx + 1].lowercased()
            if raw == "0" || raw == "false" {
                initialAutoCopyOnSelection = false
            } else if raw == "1" || raw == "true" {
                initialAutoCopyOnSelection = true
            }
        }

        return SessionLaunchConfig(
            ipcStdio: ipcStdio,
            hostPID: hostPID,
            closedPinsDirectoryURL: closedPinsDirectoryURL,
            idleTimeoutSeconds: idleTimeoutSeconds,
            initialAutoCopyOnSelection: initialAutoCopyOnSelection
        )
    }
}

let launchConfig = SessionLaunchConfig.parse(arguments: CommandLine.arguments)

var ipcInputFD: Int32 = -1
var ipcOutputFD: Int32 = -1

if launchConfig.ipcStdio {
    Darwin.signal(SIGPIPE, SIG_IGN)
    do {
        let isolated = try SessionIPCCodec.isolateStdioToPrivateFDs()
        ipcInputFD = isolated.inputFD
        ipcOutputFD = isolated.outputFD
    } catch {
        Darwin.exit(1)
    }
}

let capturedConfig = launchConfig
let capturedInputFD = ipcInputFD
let capturedOutputFD = ipcOutputFD

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = SessionAppDelegate(
        config: capturedConfig,
        ipcInputFD: capturedInputFD,
        ipcOutputFD: capturedOutputFD
    )
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
