import AppKit
import Darwin
import Foundation
import SessionIPC

/// Pure-background resident Host for SnapSeal:
/// - Zero Dock icon (`LSUIElement = true`) and zero menu bar icon (`NSStatusItem` removed).
/// - Registers Carbon global hotkeys (`⌥C` capture, `⌥V` pin) and dispatches all UI/capture/pin
///   work to the ephemeral `SnapSealSession` helper process.
/// - Re-opening `SnapSeal.app` via Spotlight, Finder, or `open -a SnapSeal` opens the unified
///   Settings window inside `SnapSealSession` (auto-reaped after idle).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let autoCopyDefaultsKey = "autoCopyOnSelection"
    private static let persistClosedPinsToDiskDefaultsKey = "persistClosedPinsToDisk"

    private var closedPinsDirectoryURL: URL?
    private var sessionHost: SessionHostController?
    private var hotKeyManager: CarbonHotKeyManager?
    private var autoCopyOnSelection: Bool = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        UserDefaults.standard.register(defaults: [
            Self.autoCopyDefaultsKey: true,
            Self.persistClosedPinsToDiskDefaultsKey: false
        ])
        autoCopyOnSelection = UserDefaults.standard.bool(forKey: Self.autoCopyDefaultsKey)
        let persistClosedPinsToDisk = UserDefaults.standard.bool(
            forKey: Self.persistClosedPinsToDiskDefaultsKey
        )

        // Always sweep stale temp directories left by any prior abnormal exit.
        let currentPID = getpid()
        ClosedPinDirectoryHelper.cleanupStaleDirectories(
            preservingHostPID: persistClosedPinsToDisk ? currentPID : nil
        )
        let optInClosedPinsDir: URL? = persistClosedPinsToDisk
            ? ClosedPinDirectoryHelper.directoryURL(hostPID: currentPID)
            : nil
        closedPinsDirectoryURL = optInClosedPinsDir

        let host = SessionHostController(
            executableURLProvider: { Self.resolveSessionExecutableURL() },
            closedPinsDirectoryURL: optInClosedPinsDir,
            idleTimeoutSeconds: 45,
            autoCopyProvider: { [weak self] in
                self?.autoCopyOnSelection ?? true
            }
        )
        host.onRequestSetAutoCopyOnSelection = { [weak self] enabled in
            self?.applyAutoCopySetting(enabled)
        }
        host.onRequestToggleLaunchAtLogin = { [weak self] in
            self?.toggleLaunchAtLogin()
        }
        host.onRequestRefreshHostSettings = { [weak self] in
            self?.pushHostSettingsIfRunning()
        }
        host.onRequestQuitHost = {
            NSApplication.shared.terminate(nil)
        }
        sessionHost = host

        let hotKeys = CarbonHotKeyManager { [weak self] action in
            self?.handleGlobalHotKey(action)
        }
        hotKeys.registerDefaults()
        hotKeyManager = hotKeys

        if CommandLine.arguments.contains("--settings") {
            openSettingsWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettingsWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager?.unregisterAll()
        sessionHost?.shutdownSynchronously(timeoutSeconds: 2.0)
        if let closedPinsDirectoryURL {
            ClosedPinDirectoryHelper.removeDirectory(closedPinsDirectoryURL)
        }
    }

    // MARK: - Helper Binary Resolution & Frontmost App Detection

    private nonisolated static func resolveSessionExecutableURL() -> URL? {
        let fileManager = FileManager.default
        let bundledHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/SnapSealSession", isDirectory: false)
        if fileManager.isExecutableFile(atPath: bundledHelper.path) {
            return bundledHelper
        }
        if let siblingHelper = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("SnapSealSession", isDirectory: false),
           fileManager.isExecutableFile(atPath: siblingHelper.path) {
            return siblingHelper
        }
        if let argv0 = CommandLine.arguments.first, !argv0.isEmpty {
            let resolvedSibling = URL(fileURLWithPath: argv0)
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("SnapSealSession", isDirectory: false)
            if fileManager.isExecutableFile(atPath: resolvedSibling.path) {
                return resolvedSibling
            }
        }
        return nil
    }

    private func frontmostExternalAppPID() -> Int32? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let pid = frontmost.processIdentifier
        guard pid > 0, pid != getpid() else {
            return nil
        }
        if let sessionPID = sessionHost?.currentSessionPID, pid == sessionPID {
            return nil
        }
        return Int32(pid)
    }

    // MARK: - Actions & Host Settings

    private func currentHostSettings() -> HostSettingsState {
        HostSettingsState(
            autoCopyOnSelection: autoCopyOnSelection,
            launchAtLogin: LaunchAtLoginManager.currentState()
        )
    }

    private func openSettingsWindow() {
        sessionHost?.send(.openSettings(currentHostSettings()))
    }

    private func pushHostSettingsIfRunning() {
        sessionHost?.sendIfRunning(.updateHostSettings(currentHostSettings()))
    }

    private func applyAutoCopySetting(_ enabled: Bool) {
        autoCopyOnSelection = enabled
        UserDefaults.standard.set(enabled, forKey: Self.autoCopyDefaultsKey)
        sessionHost?.sendIfRunning(.setAutoCopyOnSelection(enabled))
        pushHostSettingsIfRunning()
    }

    private func toggleLaunchAtLogin() {
        do {
            let previousState = LaunchAtLoginManager.currentState()
            let nextState = try LaunchAtLoginManager.toggle()
            if nextState == .requiresApproval && previousState != .requiresApproval {
                LaunchAtLoginManager.openSystemSettings()
            }
        } catch {
            NSSound.beep()
        }
        pushHostSettingsIfRunning()
    }

    private func handleGlobalHotKey(_ action: GlobalHotKeyAction) {
        switch action {
        case .capture:
            sessionHost?.send(
                .hotKeyCapture(
                    autoCopyOnSelection: autoCopyOnSelection,
                    previousAppPID: frontmostExternalAppPID()
                )
            )
        case .pin:
            sessionHost?.send(
                .hotKeyPin(previousAppPID: frontmostExternalAppPID())
            )
        }
    }
}
