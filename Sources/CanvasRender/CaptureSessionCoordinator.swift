import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

@MainActor
public protocol CaptureSessionCoordinatorDelegate: AnyObject {
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyImage backing: ImageBackingStore)
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didSaveImage backing: ImageBackingStore)
    func captureCoordinator(
        _ coordinator: CaptureSessionCoordinator,
        didPinImage backing: ImageBackingStore,
        document: CanvasDocument,
        globalFrame: CGRect
    )
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyHexColor hex: String)
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didRequestOCRFor backing: ImageBackingStore)
    func captureCoordinator(
        _ coordinator: CaptureSessionCoordinator,
        didRequestScrollCapture geometry: DisplayGeometry,
        localAppKitRect: CGRect,
        initialFrame: ImageBackingStore,
        previousAppPID: pid_t?
    )
    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator)
}

@MainActor
public extension CaptureSessionCoordinatorDelegate {
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didRequestOCRFor backing: ImageBackingStore) {}
    func captureCoordinator(
        _ coordinator: CaptureSessionCoordinator,
        didRequestScrollCapture geometry: DisplayGeometry,
        localAppKitRect: CGRect,
        initialFrame: ImageBackingStore,
        previousAppPID: pid_t?
    ) {}
}

@MainActor
public final class CaptureSessionCoordinator: CaptureOverlayViewDelegate {
    public weak var delegate: (any CaptureSessionCoordinatorDelegate)?
    public var autoCopyOnSelection: Bool = true
    public var ignoredFrontmostPIDs: Set<pid_t> = []
    public var onSessionStateChanged: (@MainActor () -> Void)?

    private let captureService: DisplayCaptureService
    private var overlayWindows: [CaptureOverlayWindow] = []
    private weak var activeOverlayView: CaptureOverlayView?
    private var captureTask: Task<Void, Never>?
    private var sessionToken: UInt64 = 0
    private var previousFrontmostApp: NSRunningApplication?
    private var pendingFallbackPreviousAppPID: pid_t?
    private var pendingExcludedWindowIDs: Set<CGWindowID> = []

    public init(captureService: DisplayCaptureService = DisplayCaptureService()) {
        self.captureService = captureService
    }

    public var isCapturing: Bool {
        !overlayWindows.isEmpty
    }

    public var isCaptureActiveOrInFlight: Bool {
        !overlayWindows.isEmpty || captureTask != nil
    }

    public func startCaptureSession(fallbackPreviousAppPID: pid_t? = nil) {
        for window in overlayWindows {
            let num = window.windowNumber
            if num > 0 {
                pendingExcludedWindowIDs.insert(CGWindowID(num))
            }
            if let toolbarID = window.overlayView.auxiliaryWindowID {
                pendingExcludedWindowIDs.insert(toolbarID)
            }
        }

        if isCapturing || captureTask != nil {
            cancelCaptureSession(restorePreviousApp: false, clearPendingExcludedIDs: false)
        }

        pendingFallbackPreviousAppPID = fallbackPreviousAppPID

        guard DisplayCaptureService.hasScreenRecordingPermission() else {
            pendingExcludedWindowIDs.removeAll()
            pendingFallbackPreviousAppPID = nil
            restorePreviousFrontmostAppIfNeeded()
            onSessionStateChanged?()
            delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            return
        }

        sessionToken &+= 1
        let token = sessionToken
        let service = captureService
        let excludedIDs = pendingExcludedWindowIDs
        let prioritizingDisplayID = Self.displayIDContaining(point: NSEvent.mouseLocation)

        captureTask = Task { @MainActor [weak self] in
            do {
                let snapshot = try await service.captureDisplaysProgressively(
                    excludingOverlayWindowIDs: excludedIDs,
                    prioritizingDisplayID: prioritizingDisplayID
                ) { [weak self] frame, snapEngine, accessibilityEnabled in
                    await MainActor.run {
                        guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                        self.presentProgressiveOverlay(
                            frame: frame,
                            snapEngine: snapEngine,
                            accessibilityEnabled: accessibilityEnabled,
                            prioritizingDisplayID: prioritizingDisplayID
                        )
                    }
                }
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.pendingExcludedWindowIDs.removeAll()
                self.finalizeProgressiveOverlays(fallbackSnapshot: snapshot)
            } catch is CancellationError {
                // If cancellation originated inside the capture service rather than from a
                // superseding cancel/restart, clean up in-flight state so idle reaping isn't blocked.
                guard let self, self.sessionToken == token else { return }
                self.captureTask = nil
                self.pendingExcludedWindowIDs.removeAll()
                self.pendingFallbackPreviousAppPID = nil
                self.dismissOverlayWindows()
                self.restorePreviousFrontmostAppIfNeeded()
                self.onSessionStateChanged?()
            } catch CaptureError.screenRecordingDenied {
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.pendingExcludedWindowIDs.removeAll()
                self.pendingFallbackPreviousAppPID = nil
                self.dismissOverlayWindows()
                self.restorePreviousFrontmostAppIfNeeded()
                self.onSessionStateChanged?()
                self.delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            } catch {
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.pendingExcludedWindowIDs.removeAll()
                self.pendingFallbackPreviousAppPID = nil
                self.dismissOverlayWindows()
                self.restorePreviousFrontmostAppIfNeeded()
                self.onSessionStateChanged?()
                UIFeedbackRuntime.beep()
            }
        }
        onSessionStateChanged?()
    }

    @discardableResult
    public func pinActiveSelectionIfPossible() -> Bool {
        guard isCapturing else { return false }
        let candidateView = activeOverlayView ?? overlayWindows.first?.overlayView
        guard let view = candidateView,
              let (backing, document, globalFrame) = view.currentCroppedSelectionWithDocument() else {
            return false
        }
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
        delegate?.captureCoordinator(self, didPinImage: backing, document: document, globalFrame: globalFrame)
        return true
    }

    public func cancelCaptureSession() {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
    }

    // MARK: - Session Lifecycle Helpers

    private func cancelCaptureSession(
        restorePreviousApp: Bool,
        clearPendingExcludedIDs: Bool
    ) {
        sessionToken &+= 1
        captureTask?.cancel()
        captureTask = nil
        if clearPendingExcludedIDs {
            pendingExcludedWindowIDs.removeAll()
        }
        dismissOverlayWindows()
        if restorePreviousApp {
            pendingFallbackPreviousAppPID = nil
            restorePreviousFrontmostAppIfNeeded()
        }
        onSessionStateChanged?()
    }

    private func dismissOverlayWindows() {
        let windowsToClose = overlayWindows
        overlayWindows.removeAll()
        activeOverlayView = nil

        for window in windowsToClose {
            window.overlayView.teardown()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        if !windowsToClose.isEmpty {
            CATransaction.flush()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func recordPreviousFrontmostAppIfNeeded() {
        guard previousFrontmostApp == nil else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != selfPID,
           !ignoredFrontmostPIDs.contains(frontmost.processIdentifier) {
            previousFrontmostApp = frontmost
            return
        }
        if let fallbackPID = pendingFallbackPreviousAppPID,
           fallbackPID > 0,
           fallbackPID != selfPID,
           !ignoredFrontmostPIDs.contains(fallbackPID),
           let fallbackApp = NSRunningApplication(processIdentifier: fallbackPID) {
            previousFrontmostApp = fallbackApp
        }
    }

    private func restorePreviousFrontmostAppIfNeeded() {
        guard let app = previousFrontmostApp else { return }
        previousFrontmostApp = nil
        if !app.isTerminated {
            _ = app.activate()
        }
    }

    // MARK: - Overlay Presentation

    private static func displayIDContaining(point: CGPoint) -> CGDirectDisplayID? {
        let geometries = DisplayCaptureService.currentDisplayGeometries()
        guard !geometries.isEmpty else { return nil }
        if let containing = geometries.first(where: { $0.appKitFrame.contains(point) }) {
            return containing.displayID
        }
        return geometries.min { lhs, rhs in
            squaredDistance(from: point, to: lhs.appKitFrame) < squaredDistance(from: point, to: rhs.appKitFrame)
        }?.displayID
    }

    private func presentProgressiveOverlay(
        frame: CapturedDisplayFrame,
        snapEngine: WindowSnapEngine,
        accessibilityEnabled: Bool,
        prioritizingDisplayID: CGDirectDisplayID?
    ) {
        guard !overlayWindows.contains(where: { $0.overlayView.frameData.geometry.displayID == frame.geometry.displayID }) else {
            return
        }

        if overlayWindows.isEmpty {
            recordPreviousFrontmostAppIfNeeded()
        }

        let window = CaptureOverlayWindow(
            frameData: frame,
            snapEngine: snapEngine,
            accessibilityEnabled: accessibilityEnabled,
            autoCopyOnSelection: autoCopyOnSelection
        )
        window.overlayView.delegate = self
        overlayWindows.append(window)

        let shouldActivate = (activeOverlayView == nil)
            && (prioritizingDisplayID == nil || frame.geometry.displayID == prioritizingDisplayID)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if shouldActivate {
            let mouseGlobal = NSEvent.mouseLocation
            window.overlayView.setActive(true, initialGlobalMouseLocation: mouseGlobal)
            window.displayIfNeeded()
            UIFeedbackRuntime.orderFrontRegardless(window)
            UIFeedbackRuntime.activateApp()
            UIFeedbackRuntime.makeKeyAndOrderFront(window)
            window.makeFirstResponder(window.overlayView)
            activeOverlayView = window.overlayView
        } else {
            window.displayIfNeeded()
            UIFeedbackRuntime.orderFrontRegardless(window)
        }
        CATransaction.commit()
        onSessionStateChanged?()
    }

    private func finalizeProgressiveOverlays(fallbackSnapshot: CaptureSnapshot) {
        if overlayWindows.isEmpty {
            presentOverlays(from: fallbackSnapshot)
            return
        }
        if activeOverlayView == nil {
            let mouseGlobal = NSEvent.mouseLocation
            let targetWindow = selectTargetWindow(from: overlayWindows, forGlobalMouseLocation: mouseGlobal)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetWindow.overlayView.setActive(true, initialGlobalMouseLocation: mouseGlobal)
            UIFeedbackRuntime.activateApp()
            UIFeedbackRuntime.makeKeyAndOrderFront(targetWindow)
            targetWindow.makeFirstResponder(targetWindow.overlayView)
            activeOverlayView = targetWindow.overlayView
            CATransaction.commit()
        } else if NSApp?.isActive != true {
            UIFeedbackRuntime.activateApp()
        }
        onSessionStateChanged?()
    }

    private func presentOverlays(from snapshot: CaptureSnapshot) {
        dismissOverlayWindows()

        let windows = snapshot.frames.map { frame -> CaptureOverlayWindow in
            let window = CaptureOverlayWindow(
                frameData: frame,
                snapEngine: snapshot.snapEngine,
                accessibilityEnabled: snapshot.accessibilityEnabled,
                autoCopyOnSelection: autoCopyOnSelection
            )
            window.overlayView.delegate = self
            return window
        }
        guard !windows.isEmpty else {
            pendingFallbackPreviousAppPID = nil
            restorePreviousFrontmostAppIfNeeded()
            onSessionStateChanged?()
            return
        }

        overlayWindows = windows

        let mouseGlobal = NSEvent.mouseLocation
        let targetWindow = selectTargetWindow(from: windows, forGlobalMouseLocation: mouseGlobal)

        recordPreviousFrontmostAppIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetWindow.overlayView.setActive(true, initialGlobalMouseLocation: mouseGlobal)
        for window in windows {
            window.displayIfNeeded()
            UIFeedbackRuntime.orderFrontRegardless(window)
        }
        UIFeedbackRuntime.activateApp()
        UIFeedbackRuntime.makeKeyAndOrderFront(targetWindow)
        targetWindow.makeFirstResponder(targetWindow.overlayView)
        activeOverlayView = targetWindow.overlayView
        CATransaction.commit()
        onSessionStateChanged?()
    }

    private func selectTargetWindow(
        from windows: [CaptureOverlayWindow],
        forGlobalMouseLocation point: CGPoint
    ) -> CaptureOverlayWindow {
        if let containing = windows.first(where: {
            $0.overlayView.frameData.geometry.appKitFrame.contains(point)
        }) {
            return containing
        }
        return windows.min { lhs, rhs in
            Self.squaredDistance(from: point, to: lhs.overlayView.frameData.geometry.appKitFrame)
                < Self.squaredDistance(from: point, to: rhs.overlayView.frameData.geometry.appKitFrame)
        } ?? windows[0]
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0
        }

        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0
        }

        return dx * dx + dy * dy
    }

    private func activateOverlayView(_ view: CaptureOverlayView) {
        activeOverlayView = view
        view.setActive(true, initialGlobalMouseLocation: nil)

        if NSApp?.isActive != true {
            UIFeedbackRuntime.activateApp()
        }
        if let window = view.window {
            UIFeedbackRuntime.makeKeyAndOrderFront(window)
            window.makeFirstResponder(view)
        }
    }

    // MARK: - CaptureOverlayViewDelegate

    func overlayViewDidRequestHoverActivation(_ view: CaptureOverlayView) {
        if activeOverlayView === view {
            if !view.isActiveOverlay {
                view.setActive(true, initialGlobalMouseLocation: NSEvent.mouseLocation)
            }
            return
        }

        if let previous = activeOverlayView {
            guard previous.state.phase == .hovering else { return }
            previous.setActive(false, initialGlobalMouseLocation: nil)
        }

        activateOverlayView(view)
    }

    func overlayViewDidRequestPointerActivation(_ view: CaptureOverlayView) {
        if activeOverlayView === view {
            if !view.isActiveOverlay {
                view.setActive(true, initialGlobalMouseLocation: NSEvent.mouseLocation)
            }
            return
        }

        if let previous = activeOverlayView {
            previous.resetToHovering()
            previous.setActive(false, initialGlobalMouseLocation: nil)
        }

        activateOverlayView(view)
    }

    func overlayView(_ view: CaptureOverlayView, didCompleteCopy backing: ImageBackingStore) {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
        delegate?.captureCoordinator(self, didCopyImage: backing)
    }

    func overlayView(_ view: CaptureOverlayView, didCompleteSave backing: ImageBackingStore) {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
        delegate?.captureCoordinator(self, didSaveImage: backing)
    }

    func overlayView(
        _ view: CaptureOverlayView,
        didCompletePin backing: ImageBackingStore,
        document: CanvasDocument,
        globalFrame: CGRect
    ) {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
        delegate?.captureCoordinator(self, didPinImage: backing, document: document, globalFrame: globalFrame)
    }

    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String) {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
        delegate?.captureCoordinator(self, didCopyHexColor: hex)
    }

    func overlayView(_ view: CaptureOverlayView, didRequestOCR backing: ImageBackingStore) {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
        delegate?.captureCoordinator(self, didRequestOCRFor: backing)
    }

    func overlayView(
        _ view: CaptureOverlayView,
        didRequestScrollCaptureFor localSelectionRect: CGRect,
        geometry: DisplayGeometry,
        initialFrame: ImageBackingStore
    ) {
        let prevPID = previousFrontmostApp?.processIdentifier ?? pendingFallbackPreviousAppPID
        cancelCaptureSession(restorePreviousApp: false, clearPendingExcludedIDs: true)
        pendingFallbackPreviousAppPID = nil
        previousFrontmostApp = nil
        delegate?.captureCoordinator(
            self,
            didRequestScrollCapture: geometry,
            localAppKitRect: localSelectionRect,
            initialFrame: initialFrame,
            previousAppPID: prevPID
        )
    }

    func overlayViewDidCancel(_ view: CaptureOverlayView) {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
    }
}
