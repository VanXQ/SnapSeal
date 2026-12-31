import AppKit
import CanvasModel
import CanvasRender
import CaptureCore
import Darwin
import Foundation
import QuartzCore
import RedactionCore
import SessionIPC

/// Unified native AppKit Settings window for headless SnapSeal:
/// consolidates General/Startup, Screen Recording permission, Pin recovery actions,
/// Smart Redaction rules & diagnostics, and Quit SnapSeal into a single on-demand
/// window that is completely destroyed on close.
@MainActor
final class SnapSealSettingsWindow: NSWindow, NSWindowDelegate {
    var onDidClose: (() -> Void)?
    var onToggleAutoCopy: ((Bool) -> Void)?
    var onToggleLaunchAtLogin: (() -> Void)?
    var onRequestRefreshHostSettings: (() -> Void)?
    var onReopenLastClosedPin: (() -> Void)?
    var onRestoreAllClickThrough: (() -> Void)?
    var onRequestQuitApp: (() -> Void)?

    private static let styleSegments: [RedactionStyle] = [.smartFill, .pixelate, .blur]
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    private let configStore: RedactionConfigStore
    private var hasShownOnce = false
    private var hostSettings: HostSettingsState
    private var sessionSnapshot: SessionStateSnapshot

    // General & Permission controls
    private let autoCopyCheckbox = NSButton(
        checkboxWithTitle: "Auto-copy immediately after capture release (hold ⌘ to edit)",
        target: nil,
        action: nil
    )
    private let launchAtLoginCheckbox = NSButton(
        checkboxWithTitle: "Launch at Login",
        target: nil,
        action: nil
    )
    private let permissionStatusLabel = NSTextField(labelWithString: "")
    private let promptPermissionButton = NSButton(title: "Grant…", target: nil, action: nil)
    private let openPermissionSettingsButton = NSButton(title: "Open Settings", target: nil, action: nil)

    // Pin recovery controls
    private let reopenPinButton = NSButton(title: "Reopen Last Closed Pin", target: nil, action: nil)
    private let restoreClickThroughButton = NSButton(title: "Restore Click-Through Pins", target: nil, action: nil)

    // Smart Redaction controls
    private let styleControl = NSSegmentedControl(
        labels: ["Smart Fill", "Mosaic", "Blur"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let copyGuardCheckbox = NSButton(
        checkboxWithTitle: "Warn before copying or saving unredacted high-risk secrets",
        target: nil,
        action: nil
    )
    private let configPathLabel = NSTextField(labelWithString: "")
    private let diagnosticsScrollView = NSScrollView()
    private let diagnosticsTextView = NSTextView()

    init(
        hostSettings: HostSettingsState,
        sessionSnapshot: SessionStateSnapshot,
        configStore: RedactionConfigStore = .shared
    ) {
        self.hostSettings = hostSettings
        self.sessionSnapshot = sessionSnapshot
        self.configStore = configStore

        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 540, height: 530),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        title = "SnapSeal Settings"
        isReleasedWhenClosed = false
        level = .floating
        delegate = self

        setupContent()
        applyHostSettings(hostSettings)
        applySessionSnapshot(sessionSnapshot)
        refreshPermissionStatus()
        refreshRedactionState(forceReload: false)
        center()
    }

    func showAndFocus(hostSettings: HostSettingsState, sessionSnapshot: SessionStateSnapshot) {
        applyHostSettings(hostSettings)
        applySessionSnapshot(sessionSnapshot)
        refreshPermissionStatus()
        refreshRedactionState(forceReload: true)
        if !hasShownOnce || !isVisible {
            center()
            hasShownOnce = true
        }
        UIFeedbackRuntime.activateApp()
        UIFeedbackRuntime.makeKeyAndOrderFront(self)
    }

    func updateHostSettings(_ hostSettings: HostSettingsState) {
        applyHostSettings(hostSettings)
    }

    func updateSessionSnapshot(_ snapshot: SessionStateSnapshot) {
        applySessionSnapshot(snapshot)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isKeyWindow, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection(Self.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == .command {
            if key == "w" {
                close()
                return true
            }
            if key == "q" {
                onRequestQuitApp?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        refreshPermissionStatus()
        refreshRedactionState(forceReload: true)
        onRequestRefreshHostSettings?()
    }

    func windowWillClose(_ notification: Notification) {
        delegate = nil
        contentView = nil
        onToggleAutoCopy = nil
        onToggleLaunchAtLogin = nil
        onRequestRefreshHostSettings = nil
        onReopenLastClosedPin = nil
        onRestoreAllClickThrough = nil
        onRequestQuitApp = nil
        CATransaction.flush()
        malloc_zone_pressure_relief(nil, 0)
        let callback = onDidClose
        onDidClose = nil
        callback?()
    }

    // MARK: - Layout

    private func setupContent() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 530))

        // Header
        let headerTitle = NSTextField(labelWithString: "SnapSeal")
        headerTitle.font = NSFont.boldSystemFont(ofSize: 15)
        headerTitle.textColor = .labelColor
        headerTitle.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        let headerBadge = NSTextField(labelWithString: "Background Mode · ⌥C Capture · ⌥V Pin")
        headerBadge.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        headerBadge.textColor = .secondaryLabelColor
        headerBadge.alignment = .right

        let headerRow = NSStackView(views: [headerTitle, headerBadge])
        headerRow.orientation = .horizontal
        headerRow.alignment = .firstBaseline
        headerRow.distribution = .fill
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Section 1: General & Permissions
        let generalHeader = makeSectionHeader("General & Permissions")

        autoCopyCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        autoCopyCheckbox.target = self
        autoCopyCheckbox.action = #selector(autoCopyToggled(_:))
        autoCopyCheckbox.translatesAutoresizingMaskIntoConstraints = false

        launchAtLoginCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        launchAtLoginCheckbox.allowsMixedState = true
        launchAtLoginCheckbox.target = self
        launchAtLoginCheckbox.action = #selector(launchAtLoginToggled(_:))
        launchAtLoginCheckbox.translatesAutoresizingMaskIntoConstraints = false

        let permissionPrefix = NSTextField(labelWithString: "Screen Recording:")
        permissionPrefix.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        permissionPrefix.textColor = .labelColor
        permissionPrefix.setContentHuggingPriority(.required, for: .horizontal)

        permissionStatusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        permissionStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        promptPermissionButton.bezelStyle = .rounded
        promptPermissionButton.target = self
        promptPermissionButton.action = #selector(promptPermissionClicked)
        promptPermissionButton.setContentHuggingPriority(.required, for: .horizontal)

        openPermissionSettingsButton.bezelStyle = .rounded
        openPermissionSettingsButton.target = self
        openPermissionSettingsButton.action = #selector(openPermissionSettingsClicked)
        openPermissionSettingsButton.setContentHuggingPriority(.required, for: .horizontal)

        let permissionRow = NSStackView(views: [
            permissionPrefix,
            permissionStatusLabel,
            promptPermissionButton,
            openPermissionSettingsButton
        ])
        permissionRow.orientation = .horizontal
        permissionRow.alignment = .centerY
        permissionRow.spacing = 8
        permissionRow.translatesAutoresizingMaskIntoConstraints = false

        let sep1 = makeHorizontalSeparator()

        // Section 2: Pin Actions
        let pinsHeader = makeSectionHeader("Desktop Pins")

        reopenPinButton.bezelStyle = .rounded
        reopenPinButton.target = self
        reopenPinButton.action = #selector(reopenPinClicked)
        reopenPinButton.setContentHuggingPriority(.required, for: .horizontal)

        restoreClickThroughButton.bezelStyle = .rounded
        restoreClickThroughButton.target = self
        restoreClickThroughButton.action = #selector(restoreClickThroughClicked)
        restoreClickThroughButton.setContentHuggingPriority(.required, for: .horizontal)

        let pinActionsRow = NSStackView(views: [reopenPinButton, restoreClickThroughButton])
        pinActionsRow.orientation = .horizontal
        pinActionsRow.alignment = .centerY
        pinActionsRow.spacing = 10
        pinActionsRow.translatesAutoresizingMaskIntoConstraints = false

        let sep2 = makeHorizontalSeparator()

        // Section 3: Smart Redaction & Rules
        let redactionHeader = makeSectionHeader("Smart Redaction & Offline Vision OCR")

        let styleLabel = NSTextField(labelWithString: "Default Redaction Style:")
        styleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        styleLabel.textColor = .labelColor
        styleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        styleControl.segmentStyle = .rounded
        styleControl.target = self
        styleControl.action = #selector(defaultStyleChanged(_:))

        let styleRow = NSStackView(views: [styleLabel, styleControl])
        styleRow.orientation = .horizontal
        styleRow.alignment = .centerY
        styleRow.spacing = 12
        styleRow.translatesAutoresizingMaskIntoConstraints = false

        copyGuardCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        copyGuardCheckbox.target = self
        copyGuardCheckbox.action = #selector(highRiskGuardToggled(_:))
        copyGuardCheckbox.translatesAutoresizingMaskIntoConstraints = false

        configPathLabel.stringValue = configStore.configURL.path
        configPathLabel.toolTip = configStore.configURL.path
        configPathLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        configPathLabel.textColor = .secondaryLabelColor
        configPathLabel.lineBreakMode = .byTruncatingMiddle
        configPathLabel.isSelectable = true
        configPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let openJSONButton = NSButton(title: "Open JSON…", target: self, action: #selector(openJSONClicked))
        openJSONButton.bezelStyle = .rounded
        openJSONButton.setContentHuggingPriority(.required, for: .horizontal)
        openJSONButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let reloadButton = NSButton(title: "Reload", target: self, action: #selector(reloadClicked))
        reloadButton.bezelStyle = .rounded
        reloadButton.setContentHuggingPriority(.required, for: .horizontal)
        reloadButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let configRow = NSStackView(views: [configPathLabel, openJSONButton, reloadButton])
        configRow.orientation = .horizontal
        configRow.alignment = .centerY
        configRow.spacing = 8
        configRow.translatesAutoresizingMaskIntoConstraints = false

        diagnosticsTextView.isEditable = false
        diagnosticsTextView.isSelectable = true
        diagnosticsTextView.drawsBackground = false
        diagnosticsTextView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        diagnosticsTextView.textColor = .labelColor
        diagnosticsTextView.textContainerInset = NSSize(width: 8, height: 8)
        diagnosticsTextView.isHorizontallyResizable = false
        diagnosticsTextView.isVerticallyResizable = true
        diagnosticsTextView.autoresizingMask = [.width]
        diagnosticsTextView.textContainer?.widthTracksTextView = true
        diagnosticsTextView.textContainer?.containerSize = NSSize(
            width: 500,
            height: CGFloat.greatestFiniteMagnitude
        )

        diagnosticsScrollView.documentView = diagnosticsTextView
        diagnosticsScrollView.borderType = .noBorder
        diagnosticsScrollView.hasVerticalScroller = true
        diagnosticsScrollView.hasHorizontalScroller = false
        diagnosticsScrollView.autohidesScrollers = true
        diagnosticsScrollView.drawsBackground = true
        diagnosticsScrollView.backgroundColor = .textBackgroundColor
        diagnosticsScrollView.wantsLayer = true
        diagnosticsScrollView.layer?.cornerRadius = 6
        diagnosticsScrollView.layer?.borderWidth = 1
        diagnosticsScrollView.layer?.borderColor = NSColor.separatorColor.cgColor
        diagnosticsScrollView.translatesAutoresizingMaskIntoConstraints = false

        let sep3 = makeHorizontalSeparator()

        // Footer
        let footerHint = NSTextField(
            labelWithString: "Tip: Re-open SnapSeal from Spotlight anytime to show Settings."
        )
        footerHint.font = NSFont.systemFont(ofSize: 11)
        footerHint.textColor = .secondaryLabelColor
        footerHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let quitButton = NSButton(title: "Quit SnapSeal", target: self, action: #selector(quitAppClicked))
        quitButton.bezelStyle = .rounded
        quitButton.setContentHuggingPriority(.required, for: .horizontal)
        quitButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let footerRow = NSStackView(views: [footerHint, quitButton])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.distribution = .fill
        footerRow.spacing = 12
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let subviews: [NSView] = [
            headerRow,
            generalHeader,
            autoCopyCheckbox,
            launchAtLoginCheckbox,
            permissionRow,
            sep1,
            pinsHeader,
            pinActionsRow,
            sep2,
            redactionHeader,
            styleRow,
            copyGuardCheckbox,
            configRow,
            diagnosticsScrollView,
            sep3,
            footerRow
        ]
        for view in subviews {
            container.addSubview(view)
        }

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 540),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 520),

            headerRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            headerRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            headerRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            generalHeader.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 14),
            generalHeader.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            generalHeader.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            autoCopyCheckbox.topAnchor.constraint(equalTo: generalHeader.bottomAnchor, constant: 8),
            autoCopyCheckbox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            autoCopyCheckbox.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            launchAtLoginCheckbox.topAnchor.constraint(equalTo: autoCopyCheckbox.bottomAnchor, constant: 8),
            launchAtLoginCheckbox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            launchAtLoginCheckbox.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            permissionRow.topAnchor.constraint(equalTo: launchAtLoginCheckbox.bottomAnchor, constant: 10),
            permissionRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            permissionRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            sep1.topAnchor.constraint(equalTo: permissionRow.bottomAnchor, constant: 14),
            sep1.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            sep1.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            pinsHeader.topAnchor.constraint(equalTo: sep1.bottomAnchor, constant: 12),
            pinsHeader.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            pinsHeader.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            pinActionsRow.topAnchor.constraint(equalTo: pinsHeader.bottomAnchor, constant: 8),
            pinActionsRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            pinActionsRow.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),

            sep2.topAnchor.constraint(equalTo: pinActionsRow.bottomAnchor, constant: 14),
            sep2.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            sep2.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            redactionHeader.topAnchor.constraint(equalTo: sep2.bottomAnchor, constant: 12),
            redactionHeader.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            redactionHeader.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            styleRow.topAnchor.constraint(equalTo: redactionHeader.bottomAnchor, constant: 8),
            styleRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            styleRow.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),

            copyGuardCheckbox.topAnchor.constraint(equalTo: styleRow.bottomAnchor, constant: 10),
            copyGuardCheckbox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            copyGuardCheckbox.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            configRow.topAnchor.constraint(equalTo: copyGuardCheckbox.bottomAnchor, constant: 10),
            configRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            configRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            diagnosticsScrollView.topAnchor.constraint(equalTo: configRow.bottomAnchor, constant: 10),
            diagnosticsScrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            diagnosticsScrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            diagnosticsScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 96),

            sep3.topAnchor.constraint(equalTo: diagnosticsScrollView.bottomAnchor, constant: 14),
            sep3.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            sep3.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            footerRow.topAnchor.constraint(equalTo: sep3.bottomAnchor, constant: 12),
            footerRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            footerRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            footerRow.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16)
        ])

        contentView = container
    }

    private func makeSectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func makeHorizontalSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    // MARK: - State Synchronization

    private func applyHostSettings(_ settings: HostSettingsState) {
        hostSettings = settings
        autoCopyCheckbox.state = settings.autoCopyOnSelection ? .on : .off

        switch settings.launchAtLogin {
        case .enabled:
            launchAtLoginCheckbox.title = "Launch at Login"
            launchAtLoginCheckbox.state = .on
        case .requiresApproval:
            launchAtLoginCheckbox.title = "Launch at Login (Approve in System Settings…)"
            launchAtLoginCheckbox.state = .mixed
        case .disabled:
            launchAtLoginCheckbox.title = "Launch at Login"
            launchAtLoginCheckbox.state = .off
        }
    }

    private func applySessionSnapshot(_ snapshot: SessionStateSnapshot) {
        sessionSnapshot = snapshot
        if snapshot.closedHistoryCount > 0 {
            reopenPinButton.title = "Reopen Last Closed Pin (\(snapshot.closedHistoryCount))"
            reopenPinButton.isEnabled = true
        } else {
            reopenPinButton.title = "Reopen Last Closed Pin"
            reopenPinButton.isEnabled = false
        }

        if snapshot.clickThroughPinCount > 0 {
            restoreClickThroughButton.title = "Restore Click-Through Pins (\(snapshot.clickThroughPinCount))"
            restoreClickThroughButton.isEnabled = true
        } else {
            restoreClickThroughButton.title = "Restore Click-Through Pins"
            restoreClickThroughButton.isEnabled = false
        }
    }

    private func refreshPermissionStatus() {
        let granted = DisplayCaptureService.hasScreenRecordingPermission()
        if granted {
            permissionStatusLabel.stringValue = "Granted ✓"
            permissionStatusLabel.textColor = .systemGreen
            promptPermissionButton.isHidden = true
        } else {
            permissionStatusLabel.stringValue = "Not yet granted"
            permissionStatusLabel.textColor = .systemOrange
            promptPermissionButton.isHidden = false
        }
    }

    private func refreshRedactionState(forceReload: Bool) {
        let result = forceReload ? configStore.reload() : configStore.currentResult()
        applyRedactionResult(result, transientError: nil)
    }

    private func applyRedactionResult(_ result: RedactionConfigLoadResult, transientError: String?) {
        if let segmentIndex = Self.styleSegments.firstIndex(of: result.config.defaultStyle) {
            styleControl.selectedSegment = segmentIndex
        } else {
            styleControl.selectedSegment = 0
        }

        copyGuardCheckbox.state = result.config.enableHighRiskCopyGuard ? .on : .off
        configPathLabel.stringValue = configStore.configURL.path
        configPathLabel.toolTip = configStore.configURL.path

        var lines: [String] = []
        lines.append(
            "Built-in rules active · \(result.validCustomRules.count) custom rule(s) · \(result.config.effectiveAllowlist.count) allowlist entries"
        )

        if let transientError, !transientError.isEmpty {
            lines.append("⚠️ \(transientError)")
        }

        if result.warnings.isEmpty {
            if transientError == nil {
                lines.append("Status: ✓ All rules loaded cleanly (100% offline, zero network access).")
            }
        } else {
            for warning in result.warnings {
                lines.append("⚠️ \(warning)")
            }
        }

        diagnosticsTextView.string = lines.joined(separator: "\n")
    }

    // MARK: - Actions

    @objc
    private func autoCopyToggled(_ sender: NSButton) {
        let enabled = sender.state == .on
        hostSettings = HostSettingsState(
            autoCopyOnSelection: enabled,
            launchAtLogin: hostSettings.launchAtLogin
        )
        onToggleAutoCopy?(enabled)
    }

    @objc
    private func launchAtLoginToggled(_ sender: NSButton) {
        // Keep checkbox displaying confirmed Host state until Host replies with `.updateHostSettings`.
        applyHostSettings(hostSettings)
        onToggleLaunchAtLogin?()
    }

    @objc
    private func promptPermissionClicked() {
        _ = DisplayCaptureService.requestScreenRecordingPermission()
        refreshPermissionStatus()
    }

    @objc
    private func openPermissionSettingsClicked() {
        DisplayCaptureService.openScreenRecordingSettings()
    }

    @objc
    private func reopenPinClicked() {
        onReopenLastClosedPin?()
    }

    @objc
    private func restoreClickThroughClicked() {
        onRestoreAllClickThrough?()
    }

    @objc
    private func defaultStyleChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard Self.styleSegments.indices.contains(index) else { return }
        let selectedStyle = Self.styleSegments[index]

        do {
            let updated = try configStore.updateSettings(defaultStyle: selectedStyle)
            applyRedactionResult(updated, transientError: nil)
        } catch {
            let current = configStore.reload()
            applyRedactionResult(current, transientError: error.localizedDescription)
            UIFeedbackRuntime.beep()
        }
    }

    @objc
    private func highRiskGuardToggled(_ sender: NSButton) {
        let enabled = sender.state == .on

        do {
            let updated = try configStore.updateSettings(enableHighRiskCopyGuard: enabled)
            applyRedactionResult(updated, transientError: nil)
        } catch {
            let current = configStore.reload()
            applyRedactionResult(current, transientError: error.localizedDescription)
            UIFeedbackRuntime.beep()
        }
    }

    @objc
    private func openJSONClicked() {
        do {
            let url = try configStore.ensureConfigFileExists()
            refreshRedactionState(forceReload: true)
            NSWorkspace.shared.open(url)
        } catch {
            let current = configStore.reload()
            applyRedactionResult(current, transientError: error.localizedDescription)
            UIFeedbackRuntime.beep()
        }
    }

    @objc
    private func reloadClicked() {
        refreshRedactionState(forceReload: true)
    }

    @objc
    private func quitAppClicked() {
        onRequestQuitApp?()
    }
}
