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
    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator)
}

@MainActor
public extension CaptureSessionCoordinatorDelegate {
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didRequestOCRFor backing: ImageBackingStore) {}
}

@MainActor
public final class CaptureSessionCoordinator: CaptureOverlayViewDelegate {
    public weak var delegate: (any CaptureSessionCoordinatorDelegate)?
    public var autoCopyOnSelection: Bool = true

    private let captureService: DisplayCaptureService
    private var overlayWindows: [CaptureOverlayWindow] = []
    private weak var activeOverlayView: CaptureOverlayView?
    private var captureTask: Task<Void, Never>?
    private var sessionToken: UInt64 = 0
    private var previousFrontmostApp: NSRunningApplication?
    private var pendingExcludedWindowIDs: Set<CGWindowID> = []

    public init(captureService: DisplayCaptureService = DisplayCaptureService()) {
        self.captureService = captureService
    }

    public var isCapturing: Bool {
        !overlayWindows.isEmpty
    }

    public func startCaptureSession() {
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

        guard DisplayCaptureService.hasScreenRecordingPermission() else {
            pendingExcludedWindowIDs.removeAll()
            restorePreviousFrontmostAppIfNeeded()
            delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            return
        }

        sessionToken &+= 1
        let token = sessionToken
        let service = captureService
        let excludedIDs = pendingExcludedWindowIDs

        captureTask = Task { @MainActor [weak self] in
            do {
                let snapshot = try await service.captureAllDisplays(excludingOverlayWindowIDs: excludedIDs)
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.pendingExcludedWindowIDs.removeAll()
                self.presentOverlays(from: snapshot)
            } catch is CancellationError {
                // Cancelled or superseded capture session; no overlay should be presented.
            } catch CaptureError.screenRecordingDenied {
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.pendingExcludedWindowIDs.removeAll()
                self.restorePreviousFrontmostAppIfNeeded()
                self.delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            } catch {
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.pendingExcludedWindowIDs.removeAll()
                self.restorePreviousFrontmostAppIfNeeded()
                NSSound.beep()
            }
        }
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
            restorePreviousFrontmostAppIfNeeded()
        }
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

    private func restorePreviousFrontmostAppIfNeeded() {
        guard let app = previousFrontmostApp else { return }
        previousFrontmostApp = nil
        if !app.isTerminated {
            _ = app.activate()
        }
    }

    // MARK: - Overlay Presentation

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
        guard !windows.isEmpty else { return }

        overlayWindows = windows

        let mouseGlobal = NSEvent.mouseLocation
        let targetWindow = selectTargetWindow(from: windows, forGlobalMouseLocation: mouseGlobal)

        if previousFrontmostApp == nil,
           let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousFrontmostApp = frontmost
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetWindow.overlayView.setActive(true, initialGlobalMouseLocation: mouseGlobal)
        for window in windows {
            window.displayIfNeeded()
            window.orderFrontRegardless()
        }
        NSApp?.activate(ignoringOtherApps: true)
        targetWindow.makeKeyAndOrderFront(nil)
        targetWindow.makeFirstResponder(targetWindow.overlayView)
        activeOverlayView = targetWindow.overlayView
        CATransaction.commit()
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

        if let window = view.window {
            window.makeKeyAndOrderFront(nil)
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

    func overlayViewDidCancel(_ view: CaptureOverlayView) {
        cancelCaptureSession(restorePreviousApp: true, clearPendingExcludedIDs: true)
    }
}
