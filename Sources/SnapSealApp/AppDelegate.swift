import AppKit
import CanvasModel
import CanvasRender
import CaptureCore
import CoreGraphics
import Foundation
import PinBoard

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, StatusBarControllerDelegate, CaptureSessionCoordinatorDelegate {
    private let captureCoordinator = CaptureSessionCoordinator()
    private let pinBoardController = PinBoardController()
    private var statusBarController: StatusBarController?
    private var hotKeyManager: CarbonHotKeyManager?
    private lazy var permissionGuide = PermissionGuideWindow()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        captureCoordinator.delegate = self

        let statusBar = StatusBarController()
        statusBar.delegate = self
        statusBarController = statusBar

        let hotKeys = CarbonHotKeyManager { [weak self] action in
            self?.handleGlobalHotKey(action)
        }
        hotKeys.registerDefaults()
        hotKeyManager = hotKeys
    }

    func applicationWillTerminate(_ notification: Notification) {
        captureCoordinator.cancelCaptureSession()
        hotKeyManager?.unregisterAll()
    }

    private func handleGlobalHotKey(_ action: GlobalHotKeyAction) {
        switch action {
        case .capture:
            captureCoordinator.startCaptureSession()
        case .pin:
            if captureCoordinator.isCapturing {
                _ = captureCoordinator.pinActiveSelectionIfPossible()
            } else {
                _ = pinBoardController.pinFromPasteboard()
            }
        }
    }

    // MARK: - StatusBarControllerDelegate

    func statusBarDidRequestCapture() {
        captureCoordinator.startCaptureSession()
    }

    func statusBarDidRequestPinClipboard() {
        _ = pinBoardController.pinFromPasteboard()
    }

    func statusBarDidRequestReopenLastClosedPin() {
        _ = pinBoardController.reopenLastClosed()
    }

    func statusBarDidRequestRestoreAllClickThrough() {
        pinBoardController.restoreAllClickThrough()
    }

    func statusBarDidRequestOpenPermissionGuide() {
        permissionGuide.showAndFocus()
    }

    func statusBarCanReopenClosedPin() -> Bool {
        pinBoardController.canReopenClosedPin
    }

    func statusBarClickThroughCount() -> Int {
        pinBoardController.clickThroughPinCount
    }

    // MARK: - CaptureSessionCoordinatorDelegate

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyImage backing: ImageBackingStore) {
        PinBoardController.copyImageToPasteboard(backing)
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didSaveImage backing: ImageBackingStore) {
        if PinBoardController.saveImageToDesktopPNG(backing) == nil {
            NSSound.beep()
        }
    }

    func captureCoordinator(
        _ coordinator: CaptureSessionCoordinator,
        didPinImage backing: ImageBackingStore,
        globalFrame: CGRect
    ) {
        let document = CanvasDocument(
            baseImageSize: backing.pixelSize,
            baseScaleFactor: backing.scaleFactor
        )
        pinBoardController.pin(backingStore: backing, document: document, atGlobalFrame: globalFrame)
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyHexColor hex: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(hex, forType: .string)
    }

    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator) {
        permissionGuide.showAndFocus()
    }
}
