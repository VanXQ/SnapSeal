import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation

@MainActor
public protocol CaptureSessionCoordinatorDelegate: AnyObject {
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyImage backing: ImageBackingStore)
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didSaveImage backing: ImageBackingStore)
    func captureCoordinator(
        _ coordinator: CaptureSessionCoordinator,
        didPinImage backing: ImageBackingStore,
        globalFrame: CGRect
    )
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyHexColor hex: String)
    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator)
}

@MainActor
public final class CaptureSessionCoordinator: CaptureOverlayViewDelegate {
    public weak var delegate: (any CaptureSessionCoordinatorDelegate)?

    private let captureService: DisplayCaptureService
    private var overlayWindows: [CaptureOverlayWindow] = []
    private weak var activeOverlayView: CaptureOverlayView?
    private var captureTask: Task<Void, Never>?
    private var sessionToken: UInt64 = 0

    public init(captureService: DisplayCaptureService = DisplayCaptureService()) {
        self.captureService = captureService
    }

    public var isCapturing: Bool {
        !overlayWindows.isEmpty
    }

    public func startCaptureSession() {
        let excludedIDs = Set(
            overlayWindows.compactMap { window -> CGWindowID? in
                let num = window.windowNumber
                return num > 0 ? CGWindowID(num) : nil
            }
        )

        if isCapturing || captureTask != nil {
            cancelCaptureSession()
        }

        guard DisplayCaptureService.hasScreenRecordingPermission() else {
            delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            return
        }

        sessionToken &+= 1
        let token = sessionToken
        let service = captureService

        captureTask = Task { @MainActor [weak self] in
            do {
                let snapshot = try await service.captureAllDisplays(excludingOverlayWindowIDs: excludedIDs)
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.presentOverlays(from: snapshot)
            } catch is CancellationError {
                // Cancelled or superseded capture session; no overlay should be presented.
            } catch CaptureError.screenRecordingDenied {
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
                self.delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            } catch {
                guard let self, !Task.isCancelled, self.sessionToken == token else { return }
                self.captureTask = nil
            }
        }
    }

    @discardableResult
    public func pinActiveSelectionIfPossible() -> Bool {
        guard isCapturing else { return false }
        let candidateView = activeOverlayView ?? overlayWindows.first?.overlayView
        guard let view = candidateView,
              let (backing, globalFrame) = view.currentCroppedSelection() else {
            return false
        }
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didPinImage: backing, globalFrame: globalFrame)
        return true
    }

    public func cancelCaptureSession() {
        sessionToken &+= 1
        captureTask?.cancel()
        captureTask = nil

        let windowsToClose = overlayWindows
        overlayWindows.removeAll()
        activeOverlayView = nil

        for window in windowsToClose {
            window.overlayView.delegate = nil
            window.orderOut(nil)
            window.close()
        }
    }

    // MARK: - Overlay Presentation

    private func presentOverlays(from snapshot: CaptureSnapshot) {
        if !overlayWindows.isEmpty {
            let staleWindows = overlayWindows
            overlayWindows.removeAll()
            activeOverlayView = nil
            for window in staleWindows {
                window.overlayView.delegate = nil
                window.orderOut(nil)
                window.close()
            }
        }

        let windows = snapshot.frames.map { frame -> CaptureOverlayWindow in
            let window = CaptureOverlayWindow(
                frameData: frame,
                snapEngine: snapshot.snapEngine,
                accessibilityEnabled: snapshot.accessibilityEnabled
            )
            window.overlayView.delegate = self
            return window
        }
        guard !windows.isEmpty else { return }

        overlayWindows = windows

        for window in windows {
            window.orderFrontRegardless()
        }

        let mouseGlobal = NSEvent.mouseLocation
        let targetWindow = windows.first {
            $0.overlayView.frameData.geometry.appKitFrame.contains(mouseGlobal)
        } ?? windows[0]

        NSApp?.activate(ignoringOtherApps: true)
        targetWindow.makeKeyAndOrderFront(nil)
        targetWindow.makeFirstResponder(targetWindow.overlayView)
        activeOverlayView = targetWindow.overlayView
        targetWindow.overlayView.setActive(true, initialGlobalMouseLocation: mouseGlobal)
    }

    // MARK: - CaptureOverlayViewDelegate

    func overlayViewDidBecomeActive(_ view: CaptureOverlayView) {
        if activeOverlayView === view {
            if !view.isActiveOverlay {
                view.setActive(true, initialGlobalMouseLocation: NSEvent.mouseLocation)
            }
            return
        }

        if let previous = activeOverlayView {
            previous.setActive(false, initialGlobalMouseLocation: nil)
        }

        activeOverlayView = view
        view.setActive(true, initialGlobalMouseLocation: nil)

        if let window = view.window {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(view)
        }
    }

    func overlayView(_ view: CaptureOverlayView, didCompleteCopy backing: ImageBackingStore) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didCopyImage: backing)
    }

    func overlayView(_ view: CaptureOverlayView, didCompleteSave backing: ImageBackingStore) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didSaveImage: backing)
    }

    func overlayView(_ view: CaptureOverlayView, didCompletePin backing: ImageBackingStore, globalFrame: CGRect) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didPinImage: backing, globalFrame: globalFrame)
    }

    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didCopyHexColor: hex)
    }

    func overlayViewDidCancel(_ view: CaptureOverlayView) {
        cancelCaptureSession()
    }
}
