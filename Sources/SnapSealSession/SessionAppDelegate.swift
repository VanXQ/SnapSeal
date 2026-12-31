import AppKit
import CanvasModel
import CanvasRender
import CaptureCore
import CoreGraphics
import Darwin
import Foundation
import os
import PinBoard
import RedactionCore
import SessionIPC

@MainActor
final class SessionAppDelegate: NSObject, NSApplicationDelegate, CaptureSessionCoordinatorDelegate, ScrollCaptureCoordinatorDelegate {
    private let config: SessionLaunchConfig
    private let ipcInputFD: Int32
    private let ipcOutputFD: Int32
    private let ipcWriteLock = OSAllocatedUnfairLock()
    private let ipcOutputClosedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    private let captureCoordinator = CaptureSessionCoordinator()
    private let scrollCaptureCoordinator = ScrollCaptureCoordinator()
    private let closedPinArchiveStore: ClosedPinArchiveStore?
    private let pinBoardController: PinBoardController

    private var permissionGuide: PermissionGuideWindow?
    private var settingsWindow: SnapSealSettingsWindow?
    private var lastHostSettings: HostSettingsState
    private var captureOCRTask: Task<Void, Never>?
    private var captureOCRToken: UInt64 = 0
    private var inFlightSaveCount: Int = 0
    private var idleTask: Task<Void, Never>?
    private var hostExitSource: DispatchSourceProcess?
    nonisolated(unsafe) private var wakeObserver: (any NSObjectProtocol)?
    private var lastSentSnapshot: SessionStateSnapshot?
    private var lastHandledCommandSeq: UInt64 = 0
    private var isShuttingDown = false

    init(config: SessionLaunchConfig, ipcInputFD: Int32, ipcOutputFD: Int32) {
        self.config = config
        self.ipcInputFD = ipcInputFD
        self.ipcOutputFD = ipcOutputFD
        if let dirURL = config.closedPinsDirectoryURL {
            let archiveStore = ClosedPinArchiveStore(directoryURL: dirURL)
            self.closedPinArchiveStore = archiveStore
            self.pinBoardController = PinBoardController(
                maxClosedHistory: ClosedPinArchiveStore.defaultMaxEntries,
                closedPinArchiveStore: archiveStore
            )
        } else {
            self.closedPinArchiveStore = nil
            self.pinBoardController = PinBoardController(
                maxClosedHistory: ClosedPinArchiveStore.defaultMaxEntries,
                closedPinArchiveStore: nil
            )
        }
        self.lastHostSettings = HostSettingsState(
            autoCopyOnSelection: config.initialAutoCopyOnSelection,
            launchAtLogin: .disabled
        )
        super.init()
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        VisionOCRService.configureWorkerExecutableURL(
            Self.resolveVisionWorkerExecutableURL(),
            idleTimeoutSeconds: 45
        )

        captureCoordinator.autoCopyOnSelection = config.initialAutoCopyOnSelection
        captureCoordinator.delegate = self
        if config.hostPID > 0 {
            captureCoordinator.ignoredFrontmostPIDs = [config.hostPID]
            pinBoardController.ignoredFrontmostPIDs = [config.hostPID]
        }
        captureCoordinator.onSessionStateChanged = { [weak self] in
            self?.handleStateOrActivityChanged()
        }

        scrollCaptureCoordinator.delegate = self
        scrollCaptureCoordinator.onSessionStateChanged = { [weak self] in
            self?.handleStateOrActivityChanged()
        }

        pinBoardController.onShowHUDMessage = { message, symbol in
            HUDToastController.shared.show(message: message, symbol: symbol)
        }
        pinBoardController.onStateDidChange = { [weak self] in
            self?.handleStateOrActivityChanged()
        }

        HUDToastController.shared.onVisibilityChanged = { [weak self] in
            self?.reevaluateIdleWatchdog()
        }
        PinBoardController.pasteboardPromiseController.onPendingStateChanged = { [weak self] in
            self?.reevaluateIdleWatchdog()
        }

        startHostProcessMonitor()
        if isShuttingDown {
            return
        }

        let initialSnapshot = currentSnapshot()
        lastSentSnapshot = initialSnapshot
        sendEvent(.ready(pid: Int32(getpid()), state: initialSnapshot))

        startIPCReaderLoop()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            DisplayCaptureService.invalidateDisplayCache()
        }
        reevaluateIdleWatchdog()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        DisplayCaptureService.invalidateDisplayCache()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupSessionResources()
    }

    // MARK: - Helper Binary Resolution

    private static func resolveVisionWorkerExecutableURL() -> URL? {
        let fileManager = FileManager.default
        if let siblingHelper = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("SnapSealVisionWorker", isDirectory: false),
           fileManager.isExecutableFile(atPath: siblingHelper.path) {
            return siblingHelper
        }
        if let argv0 = CommandLine.arguments.first, !argv0.isEmpty {
            let resolvedSibling = URL(fileURLWithPath: argv0)
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("SnapSealVisionWorker", isDirectory: false)
            if fileManager.isExecutableFile(atPath: resolvedSibling.path) {
                return resolvedSibling
            }
        }
        let bundledHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/SnapSealVisionWorker", isDirectory: false)
        if fileManager.isExecutableFile(atPath: bundledHelper.path) {
            return bundledHelper
        }
        return nil
    }

    // MARK: - Host Liveness & IPC

    private func startHostProcessMonitor() {
        guard config.hostPID > 0 else { return }

        let source = DispatchSource.makeProcessSource(
            identifier: config.hostPID,
            eventMask: .exit,
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.performGracefulExit()
            }
        }
        source.resume()
        hostExitSource = source

        // Close race where Host already exited before the DispatchSource was armed.
        if Darwin.kill(config.hostPID, 0) != 0 && errno == ESRCH {
            performGracefulExit()
        }
    }

    private func startIPCReaderLoop() {
        let inputFD = ipcInputFD
        guard inputFD >= 0 else { return }

        let readerQueue = DispatchQueue(label: "com.snapseal.session.ipc-reader", qos: .userInitiated)
        readerQueue.async { [weak self] in
            while true {
                let envelope: HostToSessionEnvelope
                do {
                    envelope = try SessionIPCCodec.readFrame(HostToSessionEnvelope.self, from: inputFD)
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.performGracefulExit()
                        }
                    }
                    return
                }

                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.handleCommand(envelope.command, seq: envelope.seq)
                    }
                }
            }
        }
    }

    private func sendEvent(_ event: SessionToHostEvent) {
        let outputFD = ipcOutputFD
        guard outputFD >= 0 else { return }
        ipcWriteLock.withLock {
            let isClosed = ipcOutputClosedLock.withLock { $0 }
            guard !isClosed else { return }
            try? SessionIPCCodec.writeFrame(event, to: outputFD)
        }
    }

    private func closeIPCOutputFD() {
        let outputFD = ipcOutputFD
        guard outputFD >= 0 else { return }
        ipcWriteLock.withLock {
            let shouldClose = ipcOutputClosedLock.withLock { closed -> Bool in
                if closed { return false }
                closed = true
                return true
            }
            guard shouldClose else { return }
            _ = Darwin.close(outputFD)
        }
    }

    private func handleCommand(_ command: HostToSessionCommand, seq: UInt64) {
        guard !isShuttingDown else { return }
        if seq > lastHandledCommandSeq {
            lastHandledCommandSeq = seq
        }

        // Every incoming command resets any running idle auto-reap timer.
        cancelIdleWatchdog()

        switch command {
        case .hotKeyCapture(let autoCopyOnSelection, let previousAppPID):
            if scrollCaptureCoordinator.isScrollCapturing {
                scrollCaptureCoordinator.finishCapture(reachedLimit: false)
            } else if scrollCaptureCoordinator.isFinishing {
                // Ignore rapid repeat hotkey while finalize() is in flight so a concurrent
                // capture session cannot race with the closing scroll stitcher.
                break
            } else {
                if scrollCaptureCoordinator.isEditorOpen {
                    scrollCaptureCoordinator.cancelActiveSession(restorePreviousApp: false)
                }
                captureCoordinator.autoCopyOnSelection = autoCopyOnSelection
                captureCoordinator.startCaptureSession(
                    fallbackPreviousAppPID: previousAppPID.map { pid_t($0) }
                )
            }

        case .hotKeyPin:
            if captureCoordinator.isCapturing {
                _ = captureCoordinator.pinActiveSelectionIfPossible()
            } else if scrollCaptureCoordinator.isEditorOpen {
                _ = scrollCaptureCoordinator.pinActiveEditorIfPossible()
            } else if !scrollCaptureCoordinator.isScrollCapturing && !scrollCaptureCoordinator.isFinishing {
                _ = pinBoardController.pinFromPasteboard()
            }

        case .pinClipboard:
            _ = pinBoardController.pinFromPasteboard()

        case .reopenLastClosedPin:
            _ = pinBoardController.reopenLastClosed()

        case .restoreAllClickThrough:
            pinBoardController.restoreAllClickThrough()

        case .setAutoCopyOnSelection(let enabled):
            captureCoordinator.autoCopyOnSelection = enabled
            lastHostSettings = HostSettingsState(
                autoCopyOnSelection: enabled,
                launchAtLogin: lastHostSettings.launchAtLogin
            )
            settingsWindow?.updateHostSettings(lastHostSettings)

        case .openSettings(let hostSettings):
            lastHostSettings = hostSettings
            captureCoordinator.autoCopyOnSelection = hostSettings.autoCopyOnSelection
            showSettingsWindow(hostSettings: hostSettings)

        case .updateHostSettings(let hostSettings):
            lastHostSettings = hostSettings
            captureCoordinator.autoCopyOnSelection = hostSettings.autoCopyOnSelection
            settingsWindow?.updateHostSettings(hostSettings)

        case .openPermissionGuide:
            showPermissionGuide()

        case .ping(let id):
            sendEvent(.pong(id: id))

        case .shutdown:
            performGracefulExit()
            return
        }

        pushStateSnapshotIfChanged()
        reevaluateIdleWatchdog()
    }

    // MARK: - State Mirroring & Race-Free Idle Watchdog

    private func currentSnapshot() -> SessionStateSnapshot {
        SessionStateSnapshot(
            isCapturing: captureCoordinator.isCapturing,
            isScrollCapturing: scrollCaptureCoordinator.isScrollCapturing || scrollCaptureCoordinator.isFinishing,
            activePinCount: pinBoardController.activePinCount,
            clickThroughPinCount: pinBoardController.clickThroughPinCount,
            closedHistoryCount: pinBoardController.closedHistoryCount
        )
    }

    private func handleStateOrActivityChanged() {
        guard !isShuttingDown else { return }
        let snapshot = currentSnapshot()
        settingsWindow?.updateSessionSnapshot(snapshot)
        pushStateSnapshotIfChanged(snapshot)
        reevaluateIdleWatchdog()
    }

    private func pushStateSnapshotIfChanged(_ precomputed: SessionStateSnapshot? = nil) {
        let snapshot = precomputed ?? currentSnapshot()
        guard snapshot != lastSentSnapshot else { return }
        lastSentSnapshot = snapshot
        sendEvent(.stateChanged(snapshot))
    }

    private var isIdleEligible: Bool {
        !captureCoordinator.isCaptureActiveOrInFlight
            && !scrollCaptureCoordinator.isActive
            && pinBoardController.activePinCount == 0
            && permissionGuide == nil
            && settingsWindow == nil
            && captureOCRTask == nil
            && inFlightSaveCount == 0
            && !pinBoardController.hasInFlightBackgroundWork
            && !HUDToastController.shared.isVisible
    }

    private func cancelIdleWatchdog() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func reevaluateIdleWatchdog() {
        guard !isShuttingDown else {
            cancelIdleWatchdog()
            return
        }

        guard isIdleEligible else {
            cancelIdleWatchdog()
            return
        }

        guard idleTask == nil else {
            return
        }

        let timeoutSeconds = config.idleTimeoutSeconds
        guard timeoutSeconds.isFinite, timeoutSeconds > 0 else { return }
        let nanoseconds = UInt64(min(timeoutSeconds, 86_400) * 1_000_000_000)

        idleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
            guard self.isIdleEligible else {
                self.idleTask = nil
                return
            }

            await self.pinBoardController.waitForInFlightArchives()
            PinBoardController.flushPendingPasteboardIfNeeded()

            // Re-check after awaiting flush: if a command arrived mid-flush, abort idle request.
            guard !Task.isCancelled, !self.isShuttingDown, self.isIdleEligible else {
                self.idleTask = nil
                self.reevaluateIdleWatchdog()
                return
            }

            // Two-phase idle handshake: ask Host to approve exit only if no newer command is in flight.
            // Do NOT set `isShuttingDown = true` or exit unilaterally; Host replies with `.shutdown` + EOF
            // when `lastSentCommandSeq == lastHandledCommandSeq`, or ignores this request if a newer command
            // is already in flight on `ipcInputFD`.
            self.idleTask = nil
            let persistedClosedCount = self.closedPinArchiveStore != nil
                ? self.pinBoardController.closedHistoryCount
                : 0
            self.sendEvent(
                .requestIdleExit(
                    lastCommandSeq: self.lastHandledCommandSeq,
                    closedHistoryCount: persistedClosedCount
                )
            )
        }
    }

    private func performGracefulExit() {
        guard !isShuttingDown else { return }
        cleanupSessionResources()
        Darwin.exit(0)
    }

    private func cleanupSessionResources() {
        guard !isShuttingDown else { return }
        isShuttingDown = true

        cancelIdleWatchdog()
        hostExitSource?.cancel()
        hostExitSource = nil
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            wakeObserver = nil
        }

        // Cancel all UI & OCR work BEFORE shutting down VisionWorker so no in-flight task
        // can respawn SnapSealVisionWorker during teardown.
        captureOCRToken &+= 1
        captureOCRTask?.cancel()
        captureOCRTask = nil

        HUDToastController.shared.onVisibilityChanged = nil
        HUDToastController.shared.dismiss()
        PinBoardController.pasteboardPromiseController.onPendingStateChanged = nil

        permissionGuide?.onDidClose = nil
        permissionGuide?.close()
        permissionGuide = nil

        settingsWindow?.onDidClose = nil
        settingsWindow?.close()
        settingsWindow = nil

        captureCoordinator.onSessionStateChanged = nil
        captureCoordinator.cancelCaptureSession()

        scrollCaptureCoordinator.onSessionStateChanged = nil
        scrollCaptureCoordinator.cancelActiveSession(restorePreviousApp: false)

        pinBoardController.onStateDidChange = nil
        pinBoardController.invalidateAll()

        // Disarm worker URL and terminate any warm SnapSealVisionWorker cleanly.
        VisionOCRService.configureWorkerExecutableURL(nil)
        VisionOCRService.shutdownWorker()

        // Commit concrete clipboard PNG and drain any optional disk-archive writes before exit.
        PinBoardController.flushPendingPasteboardIfNeeded()
        closedPinArchiveStore?.drainPendingWrites()

        closeIPCOutputFD()
    }

    // MARK: - CaptureSessionCoordinatorDelegate

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyImage backing: ImageBackingStore) {
        PinBoardController.copyImageToPasteboardDeferred(backing)
        reevaluateIdleWatchdog()
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didSaveImage backing: ImageBackingStore) {
        inFlightSaveCount += 1
        reevaluateIdleWatchdog()
        PinBoardController.saveImageToDesktopPNGAsync(backing) { [weak self] savedURL in
            if savedURL == nil {
                UIFeedbackRuntime.beep()
            }
            guard let self else { return }
            self.inFlightSaveCount = max(0, self.inFlightSaveCount - 1)
            self.reevaluateIdleWatchdog()
        }
    }

    func captureCoordinator(
        _ coordinator: CaptureSessionCoordinator,
        didPinImage backing: ImageBackingStore,
        document: CanvasDocument,
        globalFrame: CGRect
    ) {
        pinBoardController.pin(backingStore: backing, document: document, atGlobalFrame: globalFrame)
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyHexColor hex: String) {
        PinBoardController.copyTextToPasteboard(hex)
        HUDToastController.shared.show(message: "Copied \(hex)", symbol: "eyedropper")
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didRequestOCRFor backing: ImageBackingStore) {
        captureOCRTask?.cancel()
        captureOCRToken &+= 1
        let token = captureOCRToken

        captureOCRTask = Task { @MainActor [weak self] in
            do {
                let result = try await VisionOCRService.recognizeText(in: backing)
                guard let self, !Task.isCancelled, self.captureOCRToken == token else { return }
                self.captureOCRTask = nil
                self.reevaluateIdleWatchdog()
                if !result.fullText.isEmpty {
                    PinBoardController.copyTextToPasteboard(result.fullText)
                    HUDToastController.shared.show(
                        message: "Copied OCR text (\(result.fullText.count) chars)",
                        symbol: "text.viewfinder"
                    )
                } else {
                    HUDToastController.shared.show(
                        message: "No text detected",
                        symbol: "text.viewfinder"
                    )
                }
            } catch is CancellationError {
                // If cancellation originated internally rather than from a superseding request,
                // clear `captureOCRTask` so idle reaping is never permanently blocked.
                if let self, self.captureOCRToken == token {
                    self.captureOCRTask = nil
                    self.reevaluateIdleWatchdog()
                }
            } catch {
                guard let self, !Task.isCancelled, self.captureOCRToken == token else { return }
                self.captureOCRTask = nil
                self.reevaluateIdleWatchdog()
                HUDToastController.shared.show(
                    message: "OCR failed",
                    symbol: "exclamationmark.triangle"
                )
                UIFeedbackRuntime.beep()
            }
        }
        reevaluateIdleWatchdog()
    }

    func captureCoordinator(
        _ coordinator: CaptureSessionCoordinator,
        didRequestScrollCapture geometry: DisplayGeometry,
        localAppKitRect: CGRect,
        initialFrame: ImageBackingStore,
        previousAppPID: pid_t?
    ) {
        scrollCaptureCoordinator.startScrollCapture(
            geometry: geometry,
            localAppKitRect: localAppKitRect,
            initialFrame: initialFrame,
            previousAppPID: previousAppPID
        )
    }

    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator) {
        showPermissionGuide()
    }

    // MARK: - ScrollCaptureCoordinatorDelegate

    func scrollCaptureCoordinator(_ coordinator: ScrollCaptureCoordinator, didCopyImage backing: ImageBackingStore) {
        captureCoordinator(captureCoordinator, didCopyImage: backing)
    }

    func scrollCaptureCoordinator(_ coordinator: ScrollCaptureCoordinator, didSaveImage backing: ImageBackingStore) {
        captureCoordinator(captureCoordinator, didSaveImage: backing)
    }

    func scrollCaptureCoordinator(
        _ coordinator: ScrollCaptureCoordinator,
        didPinImage backing: ImageBackingStore,
        document: CanvasDocument,
        globalFrame: CGRect
    ) {
        pinBoardController.pin(backingStore: backing, document: document, atGlobalFrame: globalFrame)
    }

    func scrollCaptureCoordinator(_ coordinator: ScrollCaptureCoordinator, didRequestOCRFor backing: ImageBackingStore) {
        captureCoordinator(captureCoordinator, didRequestOCRFor: backing)
    }

    func scrollCaptureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: ScrollCaptureCoordinator) {
        showPermissionGuide()
    }

    // MARK: - Auxiliary Windows (Created On Demand, Destroyed On Close)

    private func showPermissionGuide() {
        if let existing = permissionGuide {
            existing.showAndFocus()
            reevaluateIdleWatchdog()
            return
        }
        let window = PermissionGuideWindow()
        window.onDidClose = { [weak self, weak window] in
            guard let self, self.permissionGuide === window else { return }
            self.permissionGuide = nil
            self.reevaluateIdleWatchdog()
        }
        permissionGuide = window
        window.showAndFocus()
        reevaluateIdleWatchdog()
    }

    private func showSettingsWindow(hostSettings: HostSettingsState) {
        let snapshot = currentSnapshot()
        if let existing = settingsWindow {
            existing.showAndFocus(hostSettings: hostSettings, sessionSnapshot: snapshot)
            reevaluateIdleWatchdog()
            return
        }
        let window = SnapSealSettingsWindow(
            hostSettings: hostSettings,
            sessionSnapshot: snapshot
        )
        window.onToggleAutoCopy = { [weak self] enabled in
            guard let self else { return }
            self.captureCoordinator.autoCopyOnSelection = enabled
            self.lastHostSettings = HostSettingsState(
                autoCopyOnSelection: enabled,
                launchAtLogin: self.lastHostSettings.launchAtLogin
            )
            self.sendEvent(.requestSetAutoCopyOnSelection(enabled))
        }
        window.onToggleLaunchAtLogin = { [weak self] in
            self?.sendEvent(.requestToggleLaunchAtLogin)
        }
        window.onRequestRefreshHostSettings = { [weak self] in
            self?.sendEvent(.requestRefreshHostSettings)
        }
        window.onReopenLastClosedPin = { [weak self] in
            guard let self else { return }
            _ = self.pinBoardController.reopenLastClosed()
            self.handleStateOrActivityChanged()
        }
        window.onRestoreAllClickThrough = { [weak self] in
            guard let self else { return }
            self.pinBoardController.restoreAllClickThrough()
            self.handleStateOrActivityChanged()
        }
        window.onRequestQuitApp = { [weak self] in
            self?.sendEvent(.requestQuitHost)
        }
        window.onDidClose = { [weak self, weak window] in
            guard let self, self.settingsWindow === window else { return }
            self.settingsWindow = nil
            self.reevaluateIdleWatchdog()
        }
        settingsWindow = window
        window.showAndFocus(hostSettings: hostSettings, sessionSnapshot: snapshot)
        reevaluateIdleWatchdog()
    }
}
