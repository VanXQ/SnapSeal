import AppKit
import CaptureCore
import Foundation

@MainActor
protocol StatusBarControllerDelegate: AnyObject {
    func statusBarDidRequestCapture()
    func statusBarDidRequestPinClipboard()
    func statusBarDidRequestToggleAutoCopyOnSelection()
    func statusBarDidRequestReopenLastClosedPin()
    func statusBarDidRequestRestoreAllClickThrough()
    func statusBarDidRequestToggleHighRiskCopyGuard()
    func statusBarHighRiskCopyGuardEnabled() -> Bool
    func statusBarDidRequestOpenRedactionSettings()
    func statusBarLaunchAtLoginState() -> LaunchAtLoginState
    func statusBarDidRequestToggleLaunchAtLogin()
    func statusBarDidRequestOpenPermissionGuide()
    func statusBarAutoCopyOnSelectionEnabled() -> Bool
    func statusBarCanReopenClosedPin() -> Bool
    func statusBarClickThroughCount() -> Int
}

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    weak var delegate: (any StatusBarControllerDelegate)?

    private let statusItem: NSStatusItem
    private let menu: NSMenu
    private let captureItem: NSMenuItem
    private let pinClipboardItem: NSMenuItem
    private let autoCopyItem: NSMenuItem
    private let reopenLastClosedItem: NSMenuItem
    private let restoreClickThroughItem: NSMenuItem
    private let highRiskCopyGuardItem: NSMenuItem
    private let redactionSettingsItem: NSMenuItem
    private let launchAtLoginItem: NSMenuItem
    private let permissionItem: NSMenuItem
    private let quitItem: NSMenuItem

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu = NSMenu()
        menu.autoenablesItems = false

        captureItem = NSMenuItem(
            title: "Capture Screen (⌥C)",
            action: #selector(captureClicked),
            keyEquivalent: ""
        )
        pinClipboardItem = NSMenuItem(
            title: "Pin Clipboard (⌥V)",
            action: #selector(pinClipboardClicked),
            keyEquivalent: ""
        )
        autoCopyItem = NSMenuItem(
            title: "Auto-Copy After Capture",
            action: #selector(autoCopyToggled),
            keyEquivalent: ""
        )
        reopenLastClosedItem = NSMenuItem(
            title: "Reopen Last Closed Pin",
            action: #selector(reopenLastClosedClicked),
            keyEquivalent: "t"
        )
        reopenLastClosedItem.keyEquivalentModifierMask = [.command, .shift]

        restoreClickThroughItem = NSMenuItem(
            title: "Restore All Click-Through Pins",
            action: #selector(restoreClickThroughClicked),
            keyEquivalent: ""
        )
        highRiskCopyGuardItem = NSMenuItem(
            title: "High-Risk Secret Copy Guard",
            action: #selector(highRiskCopyGuardToggled),
            keyEquivalent: ""
        )
        redactionSettingsItem = NSMenuItem(
            title: "Redaction Rules & Settings…",
            action: #selector(redactionSettingsClicked),
            keyEquivalent: ""
        )
        launchAtLoginItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(launchAtLoginToggled),
            keyEquivalent: ""
        )
        permissionItem = NSMenuItem(
            title: "Grant Screen Recording Permission…",
            action: #selector(permissionGuideClicked),
            keyEquivalent: ""
        )
        quitItem = NSMenuItem(
            title: "Quit SnapSeal",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]

        super.init()

        if let button = statusItem.button {
            if let symbol = NSImage(
                systemSymbolName: "viewfinder.circle",
                accessibilityDescription: "SnapSeal"
            ) {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "S"
            }
            button.toolTip = "SnapSeal"
        }

        captureItem.target = self
        pinClipboardItem.target = self
        autoCopyItem.target = self
        reopenLastClosedItem.target = self
        restoreClickThroughItem.target = self
        highRiskCopyGuardItem.target = self
        redactionSettingsItem.target = self
        launchAtLoginItem.target = self
        permissionItem.target = self
        quitItem.target = NSApplication.shared

        captureItem.isEnabled = true
        pinClipboardItem.isEnabled = true
        autoCopyItem.isEnabled = true
        reopenLastClosedItem.isEnabled = false
        restoreClickThroughItem.isEnabled = false
        highRiskCopyGuardItem.isEnabled = true
        redactionSettingsItem.isEnabled = true
        launchAtLoginItem.isEnabled = true
        permissionItem.isEnabled = true
        quitItem.isEnabled = true

        menu.addItem(captureItem)
        menu.addItem(pinClipboardItem)
        menu.addItem(autoCopyItem)
        menu.addItem(.separator())
        menu.addItem(reopenLastClosedItem)
        menu.addItem(restoreClickThroughItem)
        menu.addItem(.separator())
        menu.addItem(highRiskCopyGuardItem)
        menu.addItem(redactionSettingsItem)
        menu.addItem(launchAtLoginItem)
        menu.addItem(permissionItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        let autoCopy = delegate?.statusBarAutoCopyOnSelectionEnabled() ?? true
        autoCopyItem.state = autoCopy ? .on : .off

        let canReopen = delegate?.statusBarCanReopenClosedPin() ?? false
        reopenLastClosedItem.isEnabled = canReopen

        let clickThroughCount = delegate?.statusBarClickThroughCount() ?? 0
        if clickThroughCount > 0 {
            restoreClickThroughItem.title = "Restore All Click-Through Pins (\(clickThroughCount))"
            restoreClickThroughItem.isEnabled = true
        } else {
            restoreClickThroughItem.title = "Restore All Click-Through Pins"
            restoreClickThroughItem.isEnabled = false
        }

        let highRiskGuard = delegate?.statusBarHighRiskCopyGuardEnabled() ?? true
        highRiskCopyGuardItem.state = highRiskGuard ? .on : .off

        let launchAtLoginState = delegate?.statusBarLaunchAtLoginState() ?? .disabled
        switch launchAtLoginState {
        case .enabled:
            launchAtLoginItem.title = "Launch at Login"
            launchAtLoginItem.state = .on
        case .requiresApproval:
            launchAtLoginItem.title = "Launch at Login (Approve in Settings…)"
            launchAtLoginItem.state = .mixed
        case .disabled:
            launchAtLoginItem.title = "Launch at Login"
            launchAtLoginItem.state = .off
        }

        if DisplayCaptureService.hasScreenRecordingPermission() {
            permissionItem.title = "Screen Recording: Granted ✓"
        } else {
            permissionItem.title = "Grant Screen Recording Permission…"
        }
    }

    // MARK: - Actions

    @objc
    private func captureClicked() {
        delegate?.statusBarDidRequestCapture()
    }

    @objc
    private func pinClipboardClicked() {
        delegate?.statusBarDidRequestPinClipboard()
    }

    @objc
    private func autoCopyToggled() {
        delegate?.statusBarDidRequestToggleAutoCopyOnSelection()
    }

    @objc
    private func reopenLastClosedClicked() {
        delegate?.statusBarDidRequestReopenLastClosedPin()
    }

    @objc
    private func restoreClickThroughClicked() {
        delegate?.statusBarDidRequestRestoreAllClickThrough()
    }

    @objc
    private func highRiskCopyGuardToggled() {
        delegate?.statusBarDidRequestToggleHighRiskCopyGuard()
    }

    @objc
    private func redactionSettingsClicked() {
        delegate?.statusBarDidRequestOpenRedactionSettings()
    }

    @objc
    private func launchAtLoginToggled() {
        delegate?.statusBarDidRequestToggleLaunchAtLogin()
    }

    @objc
    private func permissionGuideClicked() {
        delegate?.statusBarDidRequestOpenPermissionGuide()
    }
}
