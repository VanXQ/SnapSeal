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
/// - Strict phase state machine (`.idle` / `.capturing` / `.finishing` / `.editing`) closing
///   watchdog/hotkey races during asynchronous finalization.
/// - Bounded backpressure (`ScrollFrameBackpressureQueue`, at most 1 in-flight + 1 pending)
///   with explicit overload warning and preemptive cancellation.
/// - Strict initial-frame ceiling enforcement (rejects oversized first frames).
@MainActor
public final class ScrollCaptureCoordinator: ScrollCaptureEditorWindowDelegate {
    public enum Phase: Sendable, Equatable {
        case idle
        case capturing
        case finishing
        case editing
    }

    private final class EngineBox: @unchecked Sendable {
        let engine: ScrollStitchEngine

        init(_ engine: ScrollStitchEngine) {
            self.engine = engine
        }
    }

    private final class StitchSessionBox: @unchecked Sendable {
        let engineBox: EngineBox
        let backpressureQueue: ScrollFrameBackpressureQueue<CGImage>

        init(
            engine: ScrollStitchEngine,
            workerQueue: DispatchQueue,
            onFrameProcessed: @escaping @Sendable (ScrollFrameOutcome, ScrollStitchProgress) -> Void
        ) {
            let box = EngineBox(engine)
            self.engineBox = box
            self.backpressureQueue = ScrollFrameBackpressureQueue<CGImage>(workerQueue: workerQueue) { cgImage in
                let outcome = box.engine.appendFrame(cgImage)
                let progress = box.engine.currentProgress
                onFrameProcessed(outcome, progress)
            }
        }
    }

    private static let overloadAlertMinDisplayDuration: CFAbsoluteTime = 1.2

    public weak var delegate: (any ScrollCaptureCoordinatorDelegate)?
    public var onSessionStateChanged: (@MainActor () -> Void)?
    internal var onChromeUpdatedForTesting: (@MainActor (ScrollStitchProgress, ScrollCaptureHUDAlert) -> Void)?

    private let limits: ScrollCaptureLimits
    private let nowProvider: @MainActor () -> CFAbsoluteTime
    private let stitchQueue = DispatchQueue(label: "com.snapseal.scroll-stitch", qos: .userInitiated)

    public private(set) var phase: Phase = .idle
    private var sessionToken: UInt64 = 0
    private var sampler: SCStreamScrollSampler?
    private var streamStartTask: Task<Void, Never>?
    private var stitchBox: StitchSessionBox?
    private var finishingBox: StitchSessionBox?
    private var latestProgress: ScrollStitchProgress?
    private var borderWindow: ScrollCaptureBorderWindow?
    private var hudPanel: ScrollCaptureHUDPanel?
    private var editorWindow: ScrollCaptureEditorWindow?
    private var targetDisplayVisibleFrame: CGRect = .zero
    private var previousAppPID: pid_t?
    private var lastHUDUpdateTime: CFAbsoluteTime = 0
    private var overloadAlertStickyUntil: CFAbsoluteTime = 0
    private var activeAlert: ScrollCaptureHUDAlert = .none

    public convenience init(limits: ScrollCaptureLimits = .default) {
        self.init(limits: limits, nowProvider: { CFAbsoluteTimeGetCurrent() })
    }

    internal init(
        limits: ScrollCaptureLimits = .default,
        nowProvider: @escaping @MainActor () -> CFAbsoluteTime
    ) {
        self.limits = limits
        self.nowProvider = nowProvider
    }

    public var isScrollCapturing: Bool {
        phase == .capturing
    }

    public var isFinishing: Bool {
        phase == .finishing
    }

    public var isEditorOpen: Bool {
        phase == .editing && editorWindow != nil
    }

    public var isActive: Bool {
        phase != .idle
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
            UIFeedbackRuntime.beep()
            onSessionStateChanged?()
            return
        }

        let engine = ScrollStitchEngine(scaleFactor: geometry.scaleFactor, limits: limits)
        let seedOutcome = engine.appendFrame(initialFrame.cgImage)
        switch seedOutcome {
        case .initial:
            break
        case .rejectedExceedsLimit(let w, let h, let maxH):
            HUDToastController.shared.show(
                message: "Selection (\(w)×\(h)) exceeds scrolling limit (max height \(maxH) px)",
                symbol: "exclamationmark.triangle",
                duration: 2.4
            )
            UIFeedbackRuntime.beep()
            onSessionStateChanged?()
            return
        default:
            HUDToastController.shared.show(
                message: "Failed to initialize scrolling capture",
                symbol: "exclamationmark.triangle"
            )
            UIFeedbackRuntime.beep()
            onSessionStateChanged?()
            return
        }

        let globalRect = geometry.localAppKitRectToGlobalAppKitRect(localAppKitRect)
        self.targetDisplayVisibleFrame = Self.visibleFrame(forDisplayID: geometry.displayID, fallbackRect: geometry.appKitFrame)
        self.previousAppPID = previousAppPID
        self.activeAlert = .none
        self.lastHUDUpdateTime = 0
        self.overloadAlertStickyUntil = 0

        sessionToken &+= 1
        let token = sessionToken

        let box = StitchSessionBox(
            engine: engine,
            workerQueue: stitchQueue,
            onFrameProcessed: { [weak self] outcome, progress in
                Task { @MainActor [weak self] in
                    self?.handleFrameOutcome(outcome, progress: progress, token: token)
                }
            }
        )
        self.stitchBox = box
        self.phase = .capturing

        let initialProgress = engine.currentProgress
        self.latestProgress = initialProgress

        let border = ScrollCaptureBorderWindow(captureGlobalRect: globalRect)
        UIFeedbackRuntime.orderFrontRegardless(border)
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

        let frameHandler: @Sendable (CGImage) -> Void = { [weak self] cgImage in
            let enqueueResult = box.backpressureQueue.enqueue(cgImage)
            if case .droppedOlder = enqueueResult {
                Task { @MainActor [weak self] in
                    self?.handleBackpressureOverload(token: token)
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
        guard phase == .capturing, let box = stitchBox else { return }

        phase = .finishing
        sessionToken &+= 1
        let token = sessionToken
        let samplerToStop = sampler
        let startTask = streamStartTask
        let targetVisible = targetDisplayVisibleFrame

        sampler = nil
        streamStartTask = nil
        stitchBox = nil
        finishingBox = box
        dismissCaptureChrome()
        overloadAlertStickyUntil = 0
        lastHUDUpdateTime = 0
        onSessionStateChanged?()

        startTask?.cancel()
        if let samplerToStop {
            Task {
                await samplerToStop.stop()
            }
        }

        let engineBox = box.engineBox
        box.backpressureQueue.finishAndDrain { [weak self] in
            let stitched = engineBox.engine.finalize()
            engineBox.engine.reset()
            malloc_zone_pressure_relief(nil, 0)

            Task { @MainActor [weak self] in
                guard let self, self.sessionToken == token, self.phase == .finishing else { return }
                self.finishingBox = nil
                guard let stitched else {
                    self.phase = .idle
                    HUDToastController.shared.show(
                        message: "Failed to stitch scrolling capture",
                        symbol: "exclamationmark.triangle"
                    )
                    UIFeedbackRuntime.beep()
                    self.restorePreviousAppIfPossible()
                    self.previousAppPID = nil
                    self.onSessionStateChanged?()
                    return
                }

                let editor = ScrollCaptureEditorWindow(
                    backingStore: stitched,
                    targetScreenFrame: targetVisible
                )
                editor.editorDelegate = self
                self.editorWindow = editor
                self.phase = .editing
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
        guard phase == .editing, let editor = editorWindow else { return false }
        editor.pinCurrentDocument()
        return true
    }

    public func cancelActiveSession(restorePreviousApp: Bool = true) {
        let wasActive = phase != .idle
        phase = .idle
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
            latestProgress = nil
            let engineBox = box.engineBox
            // Preemptive cancel discards pending frame immediately without waiting behind backlog.
            box.backpressureQueue.cancel()
            box.backpressureQueue.finishAndDrain {
                engineBox.engine.reset()
                malloc_zone_pressure_relief(nil, 0)
            }
        }

        if let box = finishingBox {
            finishingBox = nil
            box.backpressureQueue.cancel()
        }

        dismissCaptureChrome()
        overloadAlertStickyUntil = 0
        lastHUDUpdateTime = 0

        if let editor = editorWindow {
            editorWindow = nil
            editor.closeAndTeardown(notifyDelegate: false)
        }

        if restorePreviousApp && wasActive {
            restorePreviousAppIfPossible()
        }
        previousAppPID = nil
        if wasActive {
            onSessionStateChanged?()
        }
    }

    // MARK: - Live Frame & Error Handling

    internal func beginTestingCaptureSession(initialProgress: ScrollStitchProgress) -> UInt64 {
        phase = .capturing
        sessionToken &+= 1
        latestProgress = initialProgress
        activeAlert = .none
        lastHUDUpdateTime = 0
        overloadAlertStickyUntil = 0
        return sessionToken
    }

    internal func handleBackpressureOverload(token: UInt64) {
        guard sessionToken == token, phase == .capturing, let progress = latestProgress else { return }
        overloadAlertStickyUntil = max(
            overloadAlertStickyUntil,
            nowProvider() + Self.overloadAlertMinDisplayDuration
        )
        activeAlert = .tooFast
        // Bypass regular 50 ms HUD throttle unconditionally so overload drop alerts are never swallowed.
        updateChrome(progress: progress, alert: .tooFast, force: true)
    }

    internal func handleFrameOutcome(
        _ outcome: ScrollFrameOutcome,
        progress: ScrollStitchProgress,
        token: UInt64
    ) {
        guard sessionToken == token, phase == .capturing else { return }
        latestProgress = progress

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
            let baseAlert: ScrollCaptureHUDAlert = progress.isNearLimit ? .nearLimit : .none
            let nextAlert: ScrollCaptureHUDAlert = (nowProvider() < overloadAlertStickyUntil)
                ? .tooFast
                : baseAlert
            activeAlert = nextAlert
            updateChrome(progress: progress, alert: nextAlert, force: false)

        case .reversed:
            activeAlert = .reverseScroll
            updateChrome(progress: progress, alert: .reverseScroll, force: true)

        case .tooFast:
            activeAlert = .tooFast
            updateChrome(progress: progress, alert: .tooFast, force: true)

        case .rejectedExceedsLimit:
            activeAlert = .reachedLimit
            updateChrome(progress: progress, alert: .reachedLimit, force: true)
            finishCapture(reachedLimit: true)

        case .unchanged, .ignoredInvalid:
            break
        }
    }

    private func handleStreamError(_ error: any Error, token: UInt64) {
        guard sessionToken == token, phase == .capturing else { return }
        if (error as? CaptureError) == .screenRecordingDenied {
            cancelActiveSession(restorePreviousApp: false)
            delegate?.scrollCaptureCoordinatorDidRequireScreenRecordingPermission(self)
            return
        }
        let detail = (error as? LocalizedError)?.errorDescription ?? "Scrolling capture interrupted."
        HUDToastController.shared.show(message: detail, symbol: "exclamationmark.triangle", duration: 2.2)
        finishCapture(reachedLimit: false)
    }

    private func updateChrome(
        progress: ScrollStitchProgress,
        alert: ScrollCaptureHUDAlert,
        force: Bool
    ) {
        let now = nowProvider()
        if !force && (now - lastHUDUpdateTime) < 0.05 {
            return
        }
        lastHUDUpdateTime = now
        borderWindow?.updateAlert(alert)
        hudPanel?.update(progress: progress, alert: alert)
        onChromeUpdatedForTesting?(progress, alert)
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
        if editorWindow === window {
            editorWindow = nil
            phase = .idle
        }
        restorePreviousAppIfPossible()
        previousAppPID = nil
        delegate?.scrollCaptureCoordinator(self, didCopyImage: backing)
        onSessionStateChanged?()
    }

    func scrollEditor(_ window: ScrollCaptureEditorWindow, didSaveImage backing: ImageBackingStore) {
        if editorWindow === window {
            editorWindow = nil
            phase = .idle
        }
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
        if editorWindow === window {
            editorWindow = nil
            phase = .idle
        }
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
        phase = .idle
        restorePreviousAppIfPossible()
        previousAppPID = nil
        onSessionStateChanged?()
    }
}
