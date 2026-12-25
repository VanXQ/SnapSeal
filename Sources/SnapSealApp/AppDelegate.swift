import AppKit
import CanvasModel
import CanvasRender
import CaptureCore
import CoreGraphics
import Foundation
import PinBoard
import RedactionCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, StatusBarControllerDelegate, CaptureSessionCoordinatorDelegate {
    private static let autoCopyDefaultsKey = "autoCopyOnSelection"

    private let captureCoordinator = CaptureSessionCoordinator()
    private let pinBoardController = PinBoardController()
    private var statusBarController: StatusBarController?
    private var hotKeyManager: CarbonHotKeyManager?
    private lazy var permissionGuide = PermissionGuideWindow()
    private lazy var redactionSettingsWindow = RedactionSettingsWindow()
    private var captureOCRTask: Task<Void, Never>?
    private var captureOCRToken: UInt64 = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        VisionOCRService.configureWorkerExecutableURL(Bundle.main.executableURL, idleTimeoutSeconds: 45)
        UserDefaults.standard.register(defaults: [Self.autoCopyDefaultsKey: true])
        captureCoordinator.autoCopyOnSelection = UserDefaults.standard.bool(forKey: Self.autoCopyDefaultsKey)
        captureCoordinator.delegate = self

        pinBoardController.onShowHUDMessage = { message, symbol in
            HUDToastController.shared.show(message: message, symbol: symbol)
        }

        let statusBar = StatusBarController()
        statusBar.delegate = self
        statusBarController = statusBar

        let hotKeys = CarbonHotKeyManager { [weak self] action in
            self?.handleGlobalHotKey(action)
        }
        hotKeys.registerDefaults()
        hotKeyManager = hotKeys
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        DisplayCaptureService.invalidateDisplayCache()
    }

    func applicationWillTerminate(_ notification: Notification) {
        VisionOCRService.shutdownWorker()
        PinBoardController.flushPendingPasteboardIfNeeded()
        captureOCRToken &+= 1
        captureOCRTask?.cancel()
        captureOCRTask = nil
        HUDToastController.shared.dismiss()
        captureCoordinator.cancelCaptureSession()
        pinBoardController.invalidateAll()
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

    func statusBarDidRequestToggleAutoCopyOnSelection() {
        let next = !captureCoordinator.autoCopyOnSelection
        captureCoordinator.autoCopyOnSelection = next
        UserDefaults.standard.set(next, forKey: Self.autoCopyDefaultsKey)
    }

    func statusBarAutoCopyOnSelectionEnabled() -> Bool {
        captureCoordinator.autoCopyOnSelection
    }

    func statusBarDidRequestReopenLastClosedPin() {
        _ = pinBoardController.reopenLastClosed()
    }

    func statusBarDidRequestRestoreAllClickThrough() {
        pinBoardController.restoreAllClickThrough()
    }

    func statusBarHighRiskCopyGuardEnabled() -> Bool {
        RedactionConfigStore.shared.currentResult().config.enableHighRiskCopyGuard
    }

    func statusBarDidRequestToggleHighRiskCopyGuard() {
        let current = RedactionConfigStore.shared.currentResult().config.enableHighRiskCopyGuard
        do {
            _ = try RedactionConfigStore.shared.updateSettings(enableHighRiskCopyGuard: !current)
        } catch {
            redactionSettingsWindow.showAndFocus()
            NSSound.beep()
        }
    }

    func statusBarDidRequestOpenRedactionSettings() {
        redactionSettingsWindow.showAndFocus()
    }

    func statusBarLaunchAtLoginState() -> LaunchAtLoginState {
        LaunchAtLoginManager.currentState()
    }

    func statusBarDidRequestToggleLaunchAtLogin() {
        do {
            let state = try LaunchAtLoginManager.toggle()
            switch state {
            case .enabled:
                HUDToastController.shared.show(
                    message: "Launch at Login enabled",
                    symbol: "checkmark.circle"
                )
            case .disabled:
                HUDToastController.shared.show(
                    message: "Launch at Login disabled",
                    symbol: "minus.circle"
                )
            case .requiresApproval:
                LaunchAtLoginManager.openSystemSettings()
                HUDToastController.shared.show(
                    message: "Approve SnapSeal in Login Items",
                    symbol: "gear"
                )
            }
        } catch {
            HUDToastController.shared.show(
                message: "Unable to update Launch at Login",
                symbol: "exclamationmark.triangle"
            )
            NSSound.beep()
        }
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
        PinBoardController.copyImageToPasteboardDeferred(backing)
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didSaveImage backing: ImageBackingStore) {
        PinBoardController.saveImageToDesktopPNGAsync(backing) { savedURL in
            if savedURL == nil {
                NSSound.beep()
            }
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
                // Superseded or cancelled capture OCR request.
            } catch {
                guard let self, !Task.isCancelled, self.captureOCRToken == token else { return }
                self.captureOCRTask = nil
                HUDToastController.shared.show(
                    message: "OCR failed",
                    symbol: "exclamationmark.triangle"
                )
                NSSound.beep()
            }
        }
    }

    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator) {
        permissionGuide.showAndFocus()
    }
}
