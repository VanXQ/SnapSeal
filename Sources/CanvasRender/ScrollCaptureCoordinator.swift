import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Darwin
import Foundation
import os
import QuartzCore
import ScrollCaptureCore

@MainActor
public protocol ScrollCaptureCoordinatorDelegate: AnyObject {
    func scrollCaptureCoordinator(_ coordinator: ScrollCaptureCoordinator, didCopyImage backing: ImageBackingStore)
    func scrollCaptureCoordinator(_ coordinator: ScrollCaptureCoordinator, didSaveImage backing: ImageBackingStore)
    func scrollCaptureCoordinator(
        _ coordinator: ScrollCaptureCoordinator,
        didPinImage backing: ImageBackingStore,
        document: CanvasDocument,
        globalFrame: CGRect
    )
    func scrollCaptureCoordinator(_ coordinator: ScrollCaptureCoordinator, didRequestOCRFor backing: ImageBackingStore)
    func scrollCaptureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: ScrollCaptureCoordinator)
}

/// Manages Phase 1 manual scrolling capture inside `SnapSealSession`:
/// - Drives `SCStreamScrollSampler` on the selected region (zero Accessibility / zero `CGEventTap`).
/// - Feeds incoming damage-driven frames into `ScrollStitchEngine` on a dedicated serial queue.
/// - Presents click-through border + external floating HUD during scrolling, then hands the
///   stitched `ImageBackingStore` to `ScrollCaptureEditorWindow` for review, redaction, and export.
@MainActor
public final class ScrollCaptureCoordinator: ScrollCaptureEditorWindowDelegate {
    private final class StitchQueueBox: @unchecked Sendable {
        let engine: ScrollStitchEngine
        var isAcceptingFrames: Bool = true

        init(engine: ScrollStitchEngine) {
            self.engine = engine
        }
    }

    public weak var delegate: (any ScrollCaptureCoordinatorDelegate)?
    public var onSessionStateChanged: (@MainActor () -> Void)?

    private let limits: ScrollCaptureLimits
    private let stitchQueue = DispatchQueue(label: "com.snapseal.scroll-stitch", qos: .userInitiated)

    private var sessionToken: UInt64 = 0
    private var sampler: SCStreamScrollSampler?
    private var streamStartTask: Task<Void, Never>?
    private var stitchBox: StitchQueueBox?
    private var borderWindow: ScrollCaptureBorderWindow?
    private var hudPanel: ScrollCaptureHUDPanel?
    private var editorWindow: ScrollCaptureEditorWindow?
    private var targetDisplayVisibleFrame: CGRect = .zero
    private var previousAppPID: pid_t?
    private var lastHUDUpdateTime: CFAbsoluteTime = 0
    private var activeAlert: ScrollCaptureHUDAlert = .none

    public init(limits: ScrollCaptureLimits = .default) {
        self.limits = limits
    }

    public var isScrollCapturing: Bool {
        stitchBox != nil
    }

    public var isEditorOpen: Bool {
        editorWindow != nil
    }

    public var isActive: Bool {
        isScrollCapturing || isEditorOpen
    }

    public func startScrollCapture(
        geometry: DisplayGeometry,
        localAppKitRect: CGRect,
        initialFrame: ImageBackingStore,
        previousAppPID: pid_t?
    ) {
        cancelActiveSession(restorePreviousApp: false)

        guard DisplayCaptureService.hasScreenRecordingPermission() else {
            delegate?.scrollCaptureCoordinatorDidRequireScreenRecordingPermission(self)
            onSessionStateChanged?()
            return
        }

        let rawPixelRect = geometry.localAppKitRectToPixelRect(localAppKitRect)
        guard let targetPixelRect = rawPixelRect.integralClamped(to: geometry.pixelSize),
              targetPixelRect.width >= 32,
              targetPixelRect.height >= 32 else {
            HUDToastController.shared.show(
                message: "Selection too small for scrolling capture",
                symbol: "exclamationmark.triangle"
            )
            NSSound.beep()
            onSessionStateChanged?()
            return
        }

        let globalRect = geometry.localAppKitRectToGlobalAppKitRect(localAppKitRect)
        self.targetDisplayVisibleFrame = Self.visibleFrame(forDisplayID: geometry.displayID, fallbackRect: geometry.appKitFrame)
        self.previousAppPID = previousAppPID
        self.activeAlert = .none
        self.lastHUDUpdateTime = 0

        sessionToken &+= 1
        let token = sessionToken

        let engine = ScrollStitchEngine(scaleFactor: geometry.scaleFactor, limits: limits)
        let box = StitchQueueBox(engine: engine)
        self.stitchBox = box

        let seedOutcome = engine.appendFrame(initialFrame.cgImage)
        guard case .initial = seedOutcome else {
            self.stitchBox = nil
            HUDToastController.shared.show(
                message: "Failed to initialize scrolling capture",
                symbol: "exclamationmark.triangle"
            )
            NSSound.beep()
            onSessionStateChanged?()
            return
        }
        let initialProgress = engine.currentProgress

        let border = ScrollCaptureBorderWindow(captureGlobalRect: globalRect)
        border.orderFrontRegardless()
        borderWindow = border

        let hud = ScrollCaptureHUDPanel()
        hud.onDone = { [weak self] in
            self?.finishCapture(reachedLimit: false)
        }
        hud.onCancel = { [weak self] in
            self?.cancelActiveSession(restorePreviousApp: true)
        }
        hud.present(near: globalRect, progress: initialProgress)
        hudPanel = hud

        // Return focus to the underlying app so the user can scroll immediately.
        restorePreviousAppIfPossible()

        var excludedWindowIDs: Set<CGWindowID> = []
        if border.windowNumber > 0 {
            excludedWindowIDs.insert(CGWindowID(border.windowNumber))
        }
        if hud.windowNumber > 0 {
            excludedWindowIDs.insert(CGWindowID(hud.windowNumber))
        }

        let samplerInstance = SCStreamScrollSampler(
            expectedWidth: initialFrame.cgImage.width,
            expectedHeight: initialFrame.cgImage.height
        )
        self.sampler = samplerInstance

        let streamConfig = SCStreamScrollSampler.Configuration(
            geometry: geometry,
            targetPixelRect: targetPixelRect,
            excludingWindowIDs: excludedWindowIDs,
            maxFramesPerSecond: 20
        )

        let queue = stitchQueue
        let frameHandler: @Sendable (CGImage) -> Void = { [weak self] cgImage in
            queue.async { [weak self] in
                guard box.isAcceptingFrames else { return }
                let outcome = box.engine.appendFrame(cgImage)
                let progress = box.engine.currentProgress
                if case .appended(_, _, let reachedLimit) = outcome, reachedLimit {
                    box.isAcceptingFrames = false
                }
                Task { @MainActor [weak self] in
                    self?.handleFrameOutcome(outcome, progress: progress, token: token)
                }
            }
        }
        let errorHandler: @Sendable (any Error) -> Void = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.handleStreamError(error, token: token)
            }
        }

        streamStartTask = Task { [weak self] in
            do {
                try await samplerInstance.start(
                    configuration: streamConfig,
                    onFrame: frameHandler,
                    onError: errorHandler
                )
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    self?.handleStreamError(error, token: token)
                }
            }
        }

        onSessionStateChanged?()
    }

    public func finishCapture(reachedLimit: Bool = false) {
        guard isScrollCapturing, let box = stitchBox else { return }

        sessionToken &+= 1
        let token = sessionToken
        let samplerToStop = sampler
        let startTask = streamStartTask
        let targetVisible = targetDisplayVisibleFrame

        sampler = nil
        streamStartTask = nil
        stitchBox = nil
        dismissCaptureChrome()

        startTask?.cancel()
        if let samplerToStop {
            Task {
                await samplerToStop.stop()
            }
        }

        let queue = stitchQueue
        queue.async { [weak self] in
            box.isAcceptingFrames = false
            let stitched = box.engine.finalize()
            box.engine.reset()
            malloc_zone_pressure_relief(nil, 0)

            Task { @MainActor [weak self] in
                guard let self, self.sessionToken == token else { return }
                guard let stitched else {
                    HUDToastController.shared.show(
                        message: "Failed to stitch scrolling capture",
                        symbol: "exclamationmark.triangle"
                    )
                    NSSound.beep()
                    self.restorePreviousAppIfPossible()
                    self.onSessionStateChanged?()
                    return
                }

                let editor = ScrollCaptureEditorWindow(
                    backingStore: stitched,
                    targetScreenFrame: targetVisible
                )
                editor.editorDelegate = self
                self.editorWindow = editor
                editor.showAndFocus()

                if reachedLimit {
                    HUDToastController.shared.show(
                        message: "Reached max height — capture finished",
                        symbol: "checkmark.circle",
                        duration: 2.0
                    )
                }
                self.onSessionStateChanged?()
            }
        }
    }

    @discardableResult
    public func pinActiveEditorIfPossible() -> Bool {
        guard let editor = editorWindow else { return false }
        editor.pinCurrentDocument()
        return true
    }

    public func cancelActiveSession(restorePreviousApp: Bool = true) {
        sessionToken &+= 1
        streamStartTask?.cancel()
        streamStartTask = nil

        if let samplerToStop = sampler {
            sampler = nil
            Task {
                await samplerToStop.stop()
            }
        }

        if let box = stitchBox {
            stitchBox = nil
            stitchQueue.async {
                box.isAcceptingFrames = false
                box.engine.reset()
                malloc_zone_pressure_relief(nil, 0)
            }
        }

        dismissCaptureChrome()

        if let editor = editorWindow {
            editorWindow = nil
            editor.closeAndTeardown(notifyDelegate: false)
        }

        if restorePreviousApp {
            restorePreviousAppIfPossible()
        }
        previousAppPID = nil
        onSessionStateChanged?()
    }

    // MARK: - Live Frame & Error Handling

    private func handleFrameOutcome(
        _ outcome: ScrollFrameOutcome,
        progress: ScrollStitchProgress,
        token: UInt64
    ) {
        guard sessionToken == token, isScrollCapturing else { return }

        switch outcome {
        case .initial:
            activeAlert = .none
            updateChrome(progress: progress, alert: .none, force: true)

        case .appended(_, _, let reachedLimit):
            if reachedLimit {
                activeAlert = .reachedLimit
                updateChrome(progress: progress, alert: .reachedLimit, force: true)
                finishCapture(reachedLimit: true)
                return
            }
            let nextAlert: ScrollCaptureHUDAlert = progress.isNearLimit ? .nearLimit : .none
            activeAlert = nextAlert
            updateChrome(progress: progress, alert: nextAlert, force: false)

        case .reversed:
            activeAlert = .reverseScroll
            updateChrome(progress: progress, alert: .reverseScroll, force: true)

        case .tooFast:
            activeAlert = .tooFast
            updateChrome(progress: progress, alert: .tooFast, force: true)

        case .unchanged, .ignoredInvalid:
            break
        }
    }

    private func handleStreamError(_ error: any Error, token: UInt64) {
        guard sessionToken == token, isScrollCapturing else { return }
        if (error as? CaptureError) == .screenRecordingDenied {
            cancelActiveSession(restorePreviousApp: false)
            delegate?.scrollCaptureCoordinatorDidRequireScreenRecordingPermission(self)
            return
        }
        // If we already captured frames, finalize gracefully instead of losing user's work.
        let detail = (error as? LocalizedError)?.errorDescription ?? "Scrolling capture interrupted."
        HUDToastController.shared.show(message: detail, symbol: "exclamationmark.triangle", duration: 2.2)
        finishCapture(reachedLimit: false)
    }

    private func updateChrome(
        progress: ScrollStitchProgress,
        alert: ScrollCaptureHUDAlert,
        force: Bool
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastHUDUpdateTime) < 0.05 {
            return
        }
        lastHUDUpdateTime = now
        borderWindow?.updateAlert(alert)
        hudPanel?.update(progress: progress, alert: alert)
    }

    private func dismissCaptureChrome() {
        borderWindow?.dismiss()
        borderWindow = nil
        hudPanel?.dismiss()
        hudPanel = nil
    }

    private func restorePreviousAppIfPossible() {
        guard let pid = previousAppPID, pid > 0, pid != getpid() else { return }
        if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            _ = app.activate()
        }
    }

    private static func visibleFrame(forDisplayID displayID: CGDirectDisplayID, fallbackRect: CGRect) -> CGRect {
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == displayID {
                return screen.visibleFrame
            }
        }
        return (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? fallbackRect
    }

    // MARK: - ScrollCaptureEditorWindowDelegate

    func scrollEditor(_ window: ScrollCaptureEditorWindow, didCopyImage backing: ImageBackingStore) {
        if editorWindow === window { editorWindow = nil }
        restorePreviousAppIfPossible()
        previousAppPID = nil
        delegate?.scrollCaptureCoordinator(self, didCopyImage: backing)
        onSessionStateChanged?()
    }

    func scrollEditor(_ window: ScrollCaptureEditorWindow, didSaveImage backing: ImageBackingStore) {
        if editorWindow === window { editorWindow = nil }
        restorePreviousAppIfPossible()
        previousAppPID = nil
        delegate?.scrollCaptureCoordinator(self, didSaveImage: backing)
        onSessionStateChanged?()
    }

    func scrollEditor(
        _ window: ScrollCaptureEditorWindow,
        didPinImage backing: ImageBackingStore,
        document: CanvasDocument,
        preferredGlobalFrame: CGRect
    ) {
        if editorWindow === window { editorWindow = nil }
        previousAppPID = nil
        delegate?.scrollCaptureCoordinator(
            self,
            didPinImage: backing,
            document: document,
            globalFrame: preferredGlobalFrame
        )
        onSessionStateChanged?()
    }

    func scrollEditor(_ window: ScrollCaptureEditorWindow, didRequestOCR backing: ImageBackingStore) {
        delegate?.scrollCaptureCoordinator(self, didRequestOCRFor: backing)
    }

    func scrollEditorDidClose(_ window: ScrollCaptureEditorWindow) {
        guard editorWindow === window else { return }
        editorWindow = nil
        restorePreviousAppIfPossible()
        previousAppPID = nil
        onSessionStateChanged?()
    }
}
