import AppKit
import CanvasModel
import Foundation
import RedactionCore

/// Lightweight native AppKit window for configuring SnapSeal's local offline smart-redaction
/// defaults, high-risk copy guard, and `~/.config/snapseal/redact-rules.json` rules file.
@MainActor
final class RedactionSettingsWindow: NSWindow, NSWindowDelegate {
    private static let styleSegments: [RedactionStyle] = [.smartFill, .pixelate, .blur]

    private let configStore: RedactionConfigStore
    private var hasShownOnce = false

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

    init(configStore: RedactionConfigStore = .shared) {
        self.configStore = configStore

        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 500, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        title = "SnapSeal Smart Redaction Settings"
        isReleasedWhenClosed = false
        level = .floating
        delegate = self

        setupContent()
        refreshState(forceReload: false)
        center()
    }

    func showAndFocus() {
        refreshState(forceReload: true)
        if !hasShownOnce || !isVisible {
            center()
            hasShownOnce = true
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        refreshState(forceReload: true)
    }

    // MARK: - Layout

    private func setupContent() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 360))

        let titleLabel = NSTextField(labelWithString: "Smart Redaction Settings")
        titleLabel.font = NSFont.boldSystemFont(ofSize: 14)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = NSTextField(
            wrappingLabelWithString: "Sensitive text detection runs 100% locally via Apple Vision with zero network access. Customize rules and allowlists in ~/.config/snapseal/redact-rules.json."
        )
        subtitleLabel.font = NSFont.systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 0
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let styleLabel = NSTextField(labelWithString: "Default Redaction Style:")
        styleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        styleLabel.textColor = .labelColor
        styleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        styleLabel.translatesAutoresizingMaskIntoConstraints = false

        styleControl.segmentStyle = .rounded
        styleControl.target = self
        styleControl.action = #selector(defaultStyleChanged(_:))
        styleControl.translatesAutoresizingMaskIntoConstraints = false

        let styleRow = NSStackView(views: [styleLabel, styleControl])
        styleRow.orientation = .horizontal
        styleRow.alignment = .centerY
        styleRow.distribution = .fill
        styleRow.spacing = 12
        styleRow.translatesAutoresizingMaskIntoConstraints = false

        copyGuardCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        copyGuardCheckbox.target = self
        copyGuardCheckbox.action = #selector(highRiskGuardToggled(_:))
        copyGuardCheckbox.translatesAutoresizingMaskIntoConstraints = false

        let configSectionLabel = NSTextField(labelWithString: "Rules Configuration File")
        configSectionLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        configSectionLabel.textColor = .secondaryLabelColor
        configSectionLabel.translatesAutoresizingMaskIntoConstraints = false

        configPathLabel.stringValue = configStore.configURL.path
        configPathLabel.toolTip = configStore.configURL.path
        configPathLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        configPathLabel.textColor = .secondaryLabelColor
        configPathLabel.lineBreakMode = .byTruncatingMiddle
        configPathLabel.isSelectable = true
        configPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        configPathLabel.translatesAutoresizingMaskIntoConstraints = false

        let openJSONButton = NSButton(
            title: "Open JSON…",
            target: self,
            action: #selector(openJSONClicked)
        )
        openJSONButton.bezelStyle = .rounded
        openJSONButton.setContentHuggingPriority(.required, for: .horizontal)
        openJSONButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        openJSONButton.translatesAutoresizingMaskIntoConstraints = false

        let reloadButton = NSButton(
            title: "Reload",
            target: self,
            action: #selector(reloadClicked)
        )
        reloadButton.bezelStyle = .rounded
        reloadButton.setContentHuggingPriority(.required, for: .horizontal)
        reloadButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        reloadButton.translatesAutoresizingMaskIntoConstraints = false

        let configRow = NSStackView(views: [configPathLabel, openJSONButton, reloadButton])
        configRow.orientation = .horizontal
        configRow.alignment = .centerY
        configRow.spacing = 8
        configRow.translatesAutoresizingMaskIntoConstraints = false

        diagnosticsTextView.isEditable = false
        diagnosticsTextView.isSelectable = true
        diagnosticsTextView.drawsBackground = false
        diagnosticsTextView.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        diagnosticsTextView.textColor = .labelColor
        diagnosticsTextView.textContainerInset = NSSize(width: 8, height: 8)
        diagnosticsTextView.isHorizontallyResizable = false
        diagnosticsTextView.isVerticallyResizable = true
        diagnosticsTextView.autoresizingMask = [.width]
        diagnosticsTextView.textContainer?.widthTracksTextView = true
        diagnosticsTextView.textContainer?.containerSize = NSSize(
            width: 460,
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

        container.addSubview(titleLabel)
        container.addSubview(subtitleLabel)
        container.addSubview(styleRow)
        container.addSubview(copyGuardCheckbox)
        container.addSubview(configSectionLabel)
        container.addSubview(configRow)
        container.addSubview(diagnosticsScrollView)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 500),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 360),

            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            subtitleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            subtitleLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            styleRow.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 16),
            styleRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            styleRow.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),

            copyGuardCheckbox.topAnchor.constraint(equalTo: styleRow.bottomAnchor, constant: 12),
            copyGuardCheckbox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            copyGuardCheckbox.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            configSectionLabel.topAnchor.constraint(equalTo: copyGuardCheckbox.bottomAnchor, constant: 18),
            configSectionLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            configSectionLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            configRow.topAnchor.constraint(equalTo: configSectionLabel.bottomAnchor, constant: 6),
            configRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            configRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            diagnosticsScrollView.topAnchor.constraint(equalTo: configRow.bottomAnchor, constant: 12),
            diagnosticsScrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            diagnosticsScrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            diagnosticsScrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18),
            diagnosticsScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 110)
        ])

        contentView = container
    }

    // MARK: - State Synchronization

    private func refreshState(forceReload: Bool) {
        let result = forceReload ? configStore.reload() : configStore.currentResult()
        apply(result: result, transientError: nil)
    }

    private func apply(result: RedactionConfigLoadResult, transientError: String?) {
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
                lines.append("Status: ✓ All rules loaded cleanly.")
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
    private func defaultStyleChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard Self.styleSegments.indices.contains(index) else { return }
        let selectedStyle = Self.styleSegments[index]

        do {
            let updated = try configStore.updateSettings(defaultStyle: selectedStyle)
            apply(result: updated, transientError: nil)
        } catch {
            let current = configStore.reload()
            apply(result: current, transientError: error.localizedDescription)
            NSSound.beep()
        }
    }

    @objc
    private func highRiskGuardToggled(_ sender: NSButton) {
        let enabled = sender.state == .on

        do {
            let updated = try configStore.updateSettings(enableHighRiskCopyGuard: enabled)
            apply(result: updated, transientError: nil)
        } catch {
            let current = configStore.reload()
            apply(result: current, transientError: error.localizedDescription)
            NSSound.beep()
        }
    }

    @objc
    private func openJSONClicked() {
        do {
            let url = try configStore.ensureConfigFileExists()
            refreshState(forceReload: true)
            NSWorkspace.shared.open(url)
        } catch {
            let current = configStore.reload()
            apply(result: current, transientError: error.localizedDescription)
            NSSound.beep()
        }
    }

    @objc
    private func reloadClicked() {
        refreshState(forceReload: true)
    }
}
