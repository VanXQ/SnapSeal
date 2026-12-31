import AppKit
import CanvasRender
import CaptureCore
import Darwin
import Foundation
import QuartzCore

/// Floating guide window explaining SnapSeal's Screen Recording permission requirement.
@MainActor
final class PermissionGuideWindow: NSWindow, NSWindowDelegate {
    var onDidClose: (() -> Void)?

    private let statusLabel = NSTextField(labelWithString: "")

    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 420, height: 190),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        title = "Screen Recording Permission"
        isReleasedWhenClosed = false
        level = .floating
        delegate = self
        setupContent()
        refreshPermissionStatus()
        center()
    }

    func windowWillClose(_ notification: Notification) {
        delegate = nil
        contentView = nil
        CATransaction.flush()
        malloc_zone_pressure_relief(nil, 0)
        let callback = onDidClose
        onDidClose = nil
        callback?()
    }

    override func becomeKey() {
        super.becomeKey()
        refreshPermissionStatus()
    }

    func showAndFocus() {
        refreshPermissionStatus()
        if !isVisible {
            center()
        }
        UIFeedbackRuntime.activateApp()
        UIFeedbackRuntime.makeKeyAndOrderFront(self)
    }

    private func setupContent() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 190))

        let titleLabel = NSTextField(labelWithString: "Screen Recording Permission Required")
        titleLabel.font = NSFont.boldSystemFont(ofSize: 14)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let bodyLabel = NSTextField(
            wrappingLabelWithString: "SnapSeal only requests Screen Recording permission to capture frozen frames across your displays. All processing stays local on your Mac with zero network access or telemetry."
        )
        bodyLabel.font = NSFont.systemFont(ofSize: 12.5)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.maximumNumberOfLines = 0
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let promptButton = NSButton(
            title: "Prompt Permission",
            target: self,
            action: #selector(promptPermissionClicked)
        )
        promptButton.bezelStyle = .rounded
        promptButton.translatesAutoresizingMaskIntoConstraints = false

        let settingsButton = NSButton(
            title: "Open System Settings",
            target: self,
            action: #selector(openSystemSettingsClicked)
        )
        settingsButton.bezelStyle = .rounded
        settingsButton.keyEquivalent = "\r"
        settingsButton.translatesAutoresizingMaskIntoConstraints = false

        let buttonRow = NSStackView(views: [promptButton, settingsButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(titleLabel)
        container.addSubview(bodyLabel)
        container.addSubview(statusLabel)
        container.addSubview(buttonRow)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 420),

            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            bodyLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 10),
            bodyLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            bodyLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            statusLabel.topAnchor.constraint(equalTo: bodyLabel.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            buttonRow.topAnchor.constraint(greaterThanOrEqualTo: statusLabel.bottomAnchor, constant: 16),
            buttonRow.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20),
            buttonRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            buttonRow.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16)
        ])

        contentView = container
    }

    private func refreshPermissionStatus() {
        if DisplayCaptureService.hasScreenRecordingPermission() {
            statusLabel.stringValue = "Status: Screen Recording Granted ✓"
            statusLabel.textColor = .systemGreen
        } else {
            statusLabel.stringValue = "Status: Not yet granted"
            statusLabel.textColor = .secondaryLabelColor
        }
    }

    @objc
    private func promptPermissionClicked() {
        _ = DisplayCaptureService.requestScreenRecordingPermission()
        refreshPermissionStatus()
    }

    @objc
    private func openSystemSettingsClicked() {
        DisplayCaptureService.openScreenRecordingSettings()
    }
}
