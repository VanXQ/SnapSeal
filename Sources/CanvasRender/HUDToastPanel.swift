import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

/// Lightweight non-activating auto-dismissing HUD pill toast for OCR, HEX color,
/// and smart-redaction feedback. Safe to invoke in headless test environments.
@MainActor
public final class HUDToastController {
    public static let shared = HUDToastController()

    public nonisolated static let defaultTopInset: CGFloat = 48.0
    public nonisolated static let defaultEdgeMargin: CGFloat = 12.0

    public var onVisibilityChanged: (@MainActor () -> Void)?

    private var panel: HUDToastPanel?
    private var dismissTask: Task<Void, Never>?

    public var isVisible: Bool {
        panel?.isVisible == true
    }

    private init() {}

    public func show(
        message: String,
        symbol: String? = nil,
        near globalPoint: CGPoint? = nil,
        duration: TimeInterval = 1.5
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let app: NSApplication? = NSApp
        guard app != nil else { return }

        dismissTask?.cancel()
        dismissTask = nil

        let toastPanel = panel ?? HUDToastPanel()
        panel = toastPanel

        toastPanel.update(message: trimmed, symbol: symbol)

        let anchorPoint = globalPoint ?? NSEvent.mouseLocation
        let visibleFrame = Self.targetScreenVisibleFrame(for: anchorPoint)
        let fittingSize = toastPanel.computeFittingSize()
        let targetFrame = Self.computeToastFrame(
            panelSize: fittingSize,
            screenVisibleFrame: visibleFrame
        )
        toastPanel.setFrame(targetFrame, display: true)
        toastPanel.updateCornerRadius(targetFrame.height * 0.5)
        toastPanel.invalidateShadow()
        UIFeedbackRuntime.orderFrontRegardless(toastPanel)
        onVisibilityChanged?()

        let effectiveDuration = (duration.isFinite && duration > 0) ? duration : 1.5
        let nanoseconds = UInt64(min(effectiveDuration, 30.0) * 1_000_000_000)
        dismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    public func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        if let existing = panel {
            existing.orderOut(nil)
            existing.contentView = nil
            existing.close()
            panel = nil
            CATransaction.flush()
            malloc_zone_pressure_relief(nil, 0)
            onVisibilityChanged?()
        }
    }

    /// Computes a top-center pill toast frame clamped safely within `screenVisibleFrame`
    /// (including negative-origin secondary monitors).
    public nonisolated static func computeToastFrame(
        panelSize: CGSize,
        screenVisibleFrame: CGRect,
        topInset: CGFloat = defaultTopInset,
        edgeMargin: CGFloat = defaultEdgeMargin
    ) -> CGRect {
        let visible = sanitizeRect(screenVisibleFrame)
        let width = panelSize.width.isFinite ? max(1, panelSize.width) : 1
        let height = panelSize.height.isFinite ? max(1, panelSize.height) : 1
        let safeTopInset = topInset.isFinite ? max(0, topInset) : defaultTopInset
        let safeMargin = edgeMargin.isFinite ? max(0, edgeMargin) : defaultEdgeMargin

        let idealX = visible.midX - (width * 0.5)
        let minAllowedX = visible.minX + safeMargin
        let maxAllowedX = visible.maxX - safeMargin - width
        let clampedX: CGFloat
        if minAllowedX <= maxAllowedX {
            clampedX = min(maxAllowedX, max(minAllowedX, idealX))
        } else {
            clampedX = visible.minX
        }

        let idealY = visible.maxY - safeTopInset - height
        let minAllowedY = visible.minY + safeMargin
        let maxAllowedY = visible.maxY - safeMargin - height
        let clampedY: CGFloat
        if minAllowedY <= maxAllowedY {
            clampedY = min(maxAllowedY, max(minAllowedY, idealY))
        } else {
            clampedY = visible.minY
        }

        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: width, height: height)
    }

    private static func targetScreenVisibleFrame(for globalPoint: CGPoint) -> CGRect {
        if globalPoint.x.isFinite, globalPoint.y.isFinite,
           let containing = NSScreen.screens.first(where: { $0.frame.contains(globalPoint) }) {
            return containing.visibleFrame
        }
        if let main = NSScreen.main {
            return main.visibleFrame
        }
        if let first = NSScreen.screens.first {
            return first.visibleFrame
        }
        return CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private nonisolated static func sanitizeRect(_ rect: CGRect) -> CGRect {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return .zero
        }
        return rect.standardized
    }
}

// MARK: - Pure AppKit Pill Content View

@MainActor
internal final class HUDToastContentView: NSVisualEffectView {
    private static let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)

    private let stackView = NSStackView()
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")

    internal var isIconVisible: Bool {
        !iconView.isHidden
    }

    internal var displayedMessage: String {
        messageLabel.stringValue
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicBorderColor()
    }

    func update(message: String, symbol: String?) {
        messageLabel.stringValue = message

        if let symbol, !symbol.isEmpty,
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            iconView.image = image.withSymbolConfiguration(Self.symbolConfiguration) ?? image
            iconView.isHidden = false
        } else {
            iconView.image = nil
            iconView.isHidden = true
        }

        invalidateIntrinsicContentSize()
    }

    func computeFittingSize() -> CGSize {
        layoutSubtreeIfNeeded()
        let size = stackView.fittingSize
        let width = (size.width.isFinite && size.width > 10) ? ceil(size.width) : 180
        let height = (size.height.isFinite && size.height > 10) ? ceil(size.height) : 34
        return CGSize(width: width, height: height)
    }

    func updateCornerRadius(_ radius: CGFloat) {
        layer?.cornerRadius = max(8, radius)
    }

    private func configure() {
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 17
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        applyDynamicBorderColor()

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 6
        stackView.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        stackView.detachesHiddenViews = true
        stackView.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = .labelColor
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconView.isHidden = true

        messageLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.maximumNumberOfLines = 1
        messageLabel.usesSingleLineMode = true
        messageLabel.setContentHuggingPriority(.required, for: .horizontal)
        messageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(messageLabel)
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    private func applyDynamicBorderColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
        }
    }
}

// MARK: - Non-Activating Pill Panel

@MainActor
private final class HUDToastPanel: NSPanel {
    private let toastContentView: HUDToastContentView

    init() {
        self.toastContentView = HUDToastContentView(frame: NSRect(x: 0, y: 0, width: 180, height: 34))

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: 34),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        animationBehavior = .none
        isFloatingPanel = true
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        toastContentView.translatesAutoresizingMaskIntoConstraints = true
        toastContentView.autoresizingMask = [.width, .height]
        contentView = toastContentView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(message: String, symbol: String?) {
        toastContentView.update(message: message, symbol: symbol)
    }

    func computeFittingSize() -> CGSize {
        toastContentView.computeFittingSize()
    }

    func updateCornerRadius(_ radius: CGFloat) {
        toastContentView.updateCornerRadius(radius)
    }
}
