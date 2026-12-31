import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import ScrollCaptureCore

internal enum ScrollCaptureHUDAlert: Equatable, Sendable {
    case none
    case tooFast
    case reverseScroll
    case nearLimit
    case reachedLimit
}

/// Click-through hollow border frame rendered strictly outside the scrolling capture region
/// (and excluded from `SCStream` via `excludingWindows`) so pointer/scroll events pass directly
/// into the target window with zero `CGEventTap`.
@MainActor
internal final class ScrollCaptureBorderWindow: NSPanel {
    private static let outerPadding: CGFloat = 3.0
    private static let borderWidth: CGFloat = 2.0

    private let borderLayer = CAShapeLayer()

    init(captureGlobalRect: CGRect) {
        let frame = captureGlobalRect.standardized.insetBy(
            dx: -Self.outerPadding,
            dy: -Self.outerPadding
        )
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        animationBehavior = .none
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let rootView = NSView(frame: CGRect(origin: .zero, size: frame.size))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor

        let inset = Self.borderWidth * 0.5
        let pathRect = rootView.bounds.insetBy(dx: inset, dy: inset)
        borderLayer.frame = rootView.bounds
        borderLayer.fillColor = nil
        borderLayer.lineWidth = Self.borderWidth
        borderLayer.lineDashPattern = [6, 4]
        borderLayer.path = CGPath(roundedRect: pathRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        borderLayer.strokeColor = NSColor.controlAccentColor.cgColor
        borderLayer.contentsScale = backingScaleFactor
        rootView.layer?.addSublayer(borderLayer)

        contentView = rootView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func updateAlert(_ alert: ScrollCaptureHUDAlert) {
        let color: NSColor
        switch alert {
        case .none:
            color = .controlAccentColor
        case .tooFast, .reverseScroll, .nearLimit:
            color = .systemOrange
        case .reachedLimit:
            color = .systemRed
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.strokeColor = color.cgColor
        CATransaction.commit()
    }

    func dismiss() {
        orderOut(nil)
        contentView = nil
        close()
    }
}

/// Non-activating translucent HUD capsule anchored outside the scrolling capture region.
/// Provides live height, cap progress, guidance warnings, and Done/Cancel controls with zero focus theft.
@MainActor
internal final class ScrollCaptureHUDPanel: NSPanel {
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?

    private let contentCapsule = ScrollCaptureHUDContentView()
    private var anchorGlobalRect: CGRect = .zero

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        animationBehavior = .none
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        contentCapsule.onDone = { [weak self] in
            self?.onDone?()
        }
        contentCapsule.onCancel = { [weak self] in
            self?.onCancel?()
        }
        contentCapsule.translatesAutoresizingMaskIntoConstraints = true
        contentCapsule.autoresizingMask = [.width, .height]
        contentView = contentCapsule
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func present(near captureGlobalRect: CGRect, progress: ScrollStitchProgress) {
        anchorGlobalRect = captureGlobalRect.standardized
        contentCapsule.update(progress: progress, alert: .none)
        reposition()
        UIFeedbackRuntime.orderFrontRegardless(self)
    }

    func update(progress: ScrollStitchProgress, alert: ScrollCaptureHUDAlert) {
        contentCapsule.update(progress: progress, alert: alert)
        reposition()
    }

    func dismiss() {
        onDone = nil
        onCancel = nil
        orderOut(nil)
        close()
    }

    private func reposition() {
        let fittingSize = contentCapsule.computeFittingSize()
        let visibleFrame = Self.screenVisibleFrame(for: anchorGlobalRect)
        let targetFrame = FloatingToolbarPanel.computeAnchoredFrame(
            panelSize: fittingSize,
            anchorGlobalRect: anchorGlobalRect,
            screenVisibleFrame: visibleFrame,
            gap: 12.0
        )
        setFrame(targetFrame, display: true)
        invalidateShadow()
    }

    private static func screenVisibleFrame(for rect: CGRect) -> CGRect {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return screen.visibleFrame
        }
        return (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

@MainActor
private final class ScrollCaptureHUDContentView: FirstMouseVisualEffectView {
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?

    private let stack = NSStackView()
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "Scroll down")
    private let progressTrack = NSView()
    private let progressFill = NSView()
    private var progressFillWidthConstraint: NSLayoutConstraint?
    private let doneButton = FirstMouseToolbarButton(frame: .zero)
    private let cancelButton = FirstMouseToolbarButton(frame: .zero)

    private var currentAlert: ScrollCaptureHUDAlert = .none

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 38))
        configureHierarchy()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func update(progress: ScrollStitchProgress, alert: ScrollCaptureHUDAlert) {
        currentAlert = alert
        let heightText = Self.formatPixels(progress.totalHeightPx)
        let maxText = Self.formatPixels(progress.maxHeightPx)

        switch alert {
        case .none:
            statusLabel.stringValue = "Scroll down · \(heightText) / \(maxText) px"
        case .tooFast:
            statusLabel.stringValue = "Too fast — slow down · \(heightText) px"
        case .reverseScroll:
            statusLabel.stringValue = "Scroll down (upward ignored) · \(heightText) px"
        case .nearLimit:
            let pct = Int((progress.progressFraction * 100.0).rounded())
            statusLabel.stringValue = "Near limit (\(pct)%) · \(heightText) px"
        case .reachedLimit:
            statusLabel.stringValue = "Limit reached · \(heightText) px"
        }

        let fraction = CGFloat(progress.progressFraction)
        progressFillWidthConstraint?.constant = max(4.0, 64.0 * fraction)
        applyAppearance()
        invalidateIntrinsicContentSize()
    }

    func computeFittingSize() -> CGSize {
        layoutSubtreeIfNeeded()
        let size = stack.fittingSize
        return CGSize(
            width: max(260, ceil(size.width)),
            height: max(36, ceil(size.height))
        )
    }

    private func configureHierarchy() {
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8)
        ])

        statusLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .labelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 1
        statusLabel.usesSingleLineMode = true
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        progressTrack.wantsLayer = true
        progressTrack.layer?.cornerRadius = 2
        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        progressFill.wantsLayer = true
        progressFill.layer?.cornerRadius = 2
        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.addSubview(progressFill)

        let fillWidth = progressFill.widthAnchor.constraint(equalToConstant: 6)
        progressFillWidthConstraint = fillWidth
        NSLayoutConstraint.activate([
            progressTrack.widthAnchor.constraint(equalToConstant: 64),
            progressTrack.heightAnchor.constraint(equalToConstant: 4),
            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
            fillWidth
        ])

        configurePillButton(doneButton, title: "Done (⌥C)", isAccent: true)
        doneButton.onPress = { [weak self] in
            self?.onDone?()
        }

        configurePillButton(cancelButton, title: "Cancel", isAccent: false)
        cancelButton.onPress = { [weak self] in
            self?.onCancel?()
        }

        stack.addArrangedSubview(statusDot)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(progressTrack)
        stack.addArrangedSubview(doneButton)
        stack.addArrangedSubview(cancelButton)

        applyAppearance()
    }

    private func configurePillButton(_ button: FirstMouseToolbarButton, title: String, isAccent: Bool) {
        button.title = title
        button.font = .systemFont(ofSize: 11.5, weight: isAccent ? .semibold : .medium)
        button.layer?.cornerRadius = 7
        button.layer?.masksToBounds = true
        button.translatesAutoresizingMaskIntoConstraints = false

        let textWidth = (title as NSString).size(withAttributes: [.font: button.font ?? NSFont.systemFont(ofSize: 11.5)]).width
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: ceil(textWidth) + 16),
            button.heightAnchor.constraint(equalToConstant: 24)
        ])
    }

    private func applyAppearance() {
        let dotColor: NSColor
        switch currentAlert {
        case .none:
            dotColor = .systemGreen
        case .tooFast, .reverseScroll, .nearLimit:
            dotColor = .systemOrange
        case .reachedLimit:
            dotColor = .systemRed
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
            statusDot.layer?.backgroundColor = dotColor.cgColor
            progressTrack.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
            progressFill.layer?.backgroundColor = dotColor.cgColor

            doneButton.contentTintColor = .white
            doneButton.attributedTitle = NSAttributedString(
                string: doneButton.title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                    .foregroundColor: NSColor.white
                ]
            )
            doneButton.layer?.backgroundColor = NSColor.controlAccentColor.cgColor

            cancelButton.attributedTitle = NSAttributedString(
                string: cancelButton.title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                    .foregroundColor: NSColor.labelColor
                ]
            )
            cancelButton.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
    }

    private static func formatPixels(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: max(0, value))) ?? "\(max(0, value))"
    }
}
