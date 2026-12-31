import AppKit
import CanvasModel
import CoreGraphics
import Foundation
import QuartzCore

public enum HighRiskExportAction: Sendable, Equatable {
    case copy
    case save
}

public enum HighRiskGuardReason: Sendable, Equatable {
    case uncoveredSecrets(count: Int)
    case scanPending
    case scanFailed
    case scanCancelled
    case scanUnverified

    /// Unverified, pending, failed, or cancelled scans MUST NOT offer a silent bypass.
    public var allowsProceedWithoutRedacting: Bool {
        if case .uncoveredSecrets = self {
            return true
        }
        return false
    }
}

public struct HighRiskGuardPrompt: Sendable, Equatable {
    public let uncoveredHighRiskCount: Int
    public let pendingAction: HighRiskExportAction
    public let reason: HighRiskGuardReason

    public init(
        uncoveredHighRiskCount: Int,
        pendingAction: HighRiskExportAction,
        reason: HighRiskGuardReason? = nil
    ) {
        let safeCount = max(0, uncoveredHighRiskCount)
        self.uncoveredHighRiskCount = safeCount
        self.pendingAction = pendingAction
        self.reason = reason ?? .uncoveredSecrets(count: safeCount)
    }

    public init(
        uncoveredHighRiskCount: Int,
        pendingAction: HighRiskExportAction,
        scanFailed: Bool
    ) {
        let safeCount = max(0, uncoveredHighRiskCount)
        self.uncoveredHighRiskCount = safeCount
        self.pendingAction = pendingAction
        self.reason = scanFailed ? .scanFailed : .uncoveredSecrets(count: safeCount)
    }

    public var scanFailed: Bool {
        if case .scanFailed = reason {
            return true
        }
        return false
    }
}

/// Immutable snapshot of all toolbar controls synchronized between `AnnotationCanvasView`
/// and `FloatingToolbarPanel`.
public struct AnnotationToolbarState: Sendable, Equatable {
    public var activeTool: AnnotationTool
    public var selectedPayloadKind: AnnotationTool?
    public var strokeColor: RGBAColor
    public var lineWidth: CGFloat
    public var filled: Bool
    public var textCapsuleBackground: Bool
    public var redactionStyle: RedactionStyle
    public var canUndo: Bool
    public var canRedo: Bool
    public var mode: AnnotationCanvasMode
    public var allowsScrollCapture: Bool
    public var isScanningRedactions: Bool
    public var didRedactionScanFail: Bool
    public var uncoveredRedactionCount: Int
    public var uncoveredHighRiskCount: Int
    public var isHighlightingUncoveredCandidates: Bool
    public var highRiskGuardPrompt: HighRiskGuardPrompt?

    public init(
        activeTool: AnnotationTool = .rectangle,
        selectedPayloadKind: AnnotationTool? = nil,
        strokeColor: RGBAColor = AnnotationStyle.defaultAnnotation.strokeColor,
        lineWidth: CGFloat = 4.0,
        filled: Bool = false,
        textCapsuleBackground: Bool = false,
        redactionStyle: RedactionStyle = .smartFill,
        canUndo: Bool = false,
        canRedo: Bool = false,
        mode: AnnotationCanvasMode,
        allowsScrollCapture: Bool = false,
        isScanningRedactions: Bool = false,
        didRedactionScanFail: Bool = false,
        uncoveredRedactionCount: Int = 0,
        uncoveredHighRiskCount: Int = 0,
        isHighlightingUncoveredCandidates: Bool = false,
        highRiskGuardPrompt: HighRiskGuardPrompt? = nil
    ) {
        self.activeTool = activeTool
        self.selectedPayloadKind = selectedPayloadKind
        self.strokeColor = strokeColor
        self.lineWidth = lineWidth
        self.filled = filled
        self.textCapsuleBackground = textCapsuleBackground
        self.redactionStyle = redactionStyle
        self.canUndo = canUndo
        self.canRedo = canRedo
        self.mode = mode
        self.allowsScrollCapture = allowsScrollCapture
        self.isScanningRedactions = isScanningRedactions
        self.didRedactionScanFail = didRedactionScanFail
        self.uncoveredRedactionCount = max(0, uncoveredRedactionCount)
        self.uncoveredHighRiskCount = max(0, uncoveredHighRiskCount)
        self.isHighlightingUncoveredCandidates = isHighlightingUncoveredCandidates
        self.highRiskGuardPrompt = highRiskGuardPrompt
    }
}

@MainActor
public protocol FloatingToolbarPanelDelegate: AnyObject {
    func toolbarDidSelectTool(_ tool: AnnotationTool)
    func toolbarDidSelectColor(_ color: RGBAColor)
    func toolbarDidSelectLineWidth(_ width: CGFloat)
    func toolbarDidToggleFilled()
    func toolbarDidToggleTextCapsule()
    func toolbarDidSelectRedactionStyle(_ style: RedactionStyle)
    func toolbarDidRequestUndo()
    func toolbarDidRequestRedo()
    func toolbarDidRequestSmartRedact()
    func toolbarDidRequestOCR()
    func toolbarDidRequestScrollCapture()
    func toolbarDidConfirmRedactAndProceed()
    func toolbarDidConfirmProceedWithoutRedacting()
    func toolbarDidCancelHighRiskGuard()
    func toolbarDidRequestPin()
    func toolbarDidRequestSave()
    func toolbarDidRequestCopy()
    func toolbarDidRequestFinish()
}

@MainActor
public extension FloatingToolbarPanelDelegate {
    func toolbarDidRequestSmartRedact() {}
    func toolbarDidRequestOCR() {}
    func toolbarDidRequestScrollCapture() {}
    func toolbarDidConfirmRedactAndProceed() {}
    func toolbarDidConfirmProceedWithoutRedacting() {}
    func toolbarDidCancelHighRiskGuard() {}
}

/// Non-activating translucent floating capsule toolbar shared between capture selection editing
/// and in-place pin editing. Built with pure AppKit so clicking buttons never steals keyboard
/// focus from `AnnotationCanvasView` and zero SwiftUI/AttributeGraph overhead is incurred.
@MainActor
public final class FloatingToolbarPanel: NSPanel {
    public nonisolated static let defaultAnchorGap: CGFloat = 10.0
    public nonisolated static let screenEdgeMargin: CGFloat = 8.0

    public weak var toolbarDelegate: (any FloatingToolbarPanelDelegate)?

    private let toolbarContentView: FloatingToolbarContentView
    private var currentState: AnnotationToolbarState
    private var lastAnchorGlobalRect: CGRect?

    public init(mode: AnnotationCanvasMode, initialState: AnnotationToolbarState) {
        var resolvedState = initialState
        resolvedState.mode = mode
        self.currentState = resolvedState
        self.toolbarContentView = FloatingToolbarContentView(initialState: resolvedState)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 40),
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
        level = Self.windowLevel(for: mode)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        wireContentCallbacks()
        configureContentView()
    }

    override public var canBecomeKey: Bool { false }
    override public var canBecomeMain: Bool { false }

    public func update(state: AnnotationToolbarState) {
        let previous = currentState
        currentState = state
        toolbarContentView.apply(state: state)

        // Contextual controls, redaction badge counts, or the high-risk confirmation bar
        // may change panel width or height.
        let needsRelayout =
            previous.activeTool != state.activeTool
            || previous.selectedPayloadKind != state.selectedPayloadKind
            || previous.mode != state.mode
            || previous.allowsScrollCapture != state.allowsScrollCapture
            || previous.isScanningRedactions != state.isScanningRedactions
            || previous.didRedactionScanFail != state.didRedactionScanFail
            || previous.uncoveredRedactionCount != state.uncoveredRedactionCount
            || previous.uncoveredHighRiskCount != state.uncoveredHighRiskCount
            || previous.isHighlightingUncoveredCandidates != state.isHighlightingUncoveredCandidates
            || previous.highRiskGuardPrompt != state.highRiskGuardPrompt

        if needsRelayout,
           let anchor = lastAnchorGlobalRect,
           isVisible {
            position(near: anchor)
        }
    }

    public func position(near anchorGlobalRect: CGRect) {
        lastAnchorGlobalRect = anchorGlobalRect
        let fittingSize = computeFittingPanelSize()
        let visibleFrame = Self.targetScreenVisibleFrame(for: anchorGlobalRect)
        let targetFrame = Self.computeAnchoredFrame(
            panelSize: fittingSize,
            anchorGlobalRect: anchorGlobalRect,
            screenVisibleFrame: visibleFrame
        )
        setFrame(targetFrame, display: true)
        invalidateShadow()
    }

    public func dismiss() {
        lastAnchorGlobalRect = nil
        toolbarDelegate = nil
        orderOut(nil)
        close()
    }

    /// Computes the ideal global AppKit frame anchored below `anchorGlobalRect` with `gap`,
    /// flipping above if the bottom clips off `screenVisibleFrame`, and clamping horizontally
    /// inside `screenVisibleFrame` (including negative-origin secondary displays).
    public nonisolated static func computeAnchoredFrame(
        panelSize: CGSize,
        anchorGlobalRect: CGRect,
        screenVisibleFrame: CGRect,
        gap: CGFloat = defaultAnchorGap,
        edgeMargin: CGFloat = screenEdgeMargin
    ) -> CGRect {
        let anchor = sanitizeRect(anchorGlobalRect)
        let visible = sanitizeRect(screenVisibleFrame)
        let safeGap = gap.isFinite ? max(0, gap) : defaultAnchorGap
        let safeMargin = edgeMargin.isFinite ? max(0, edgeMargin) : screenEdgeMargin
        let width = panelSize.width.isFinite ? max(1, panelSize.width) : 1
        let height = panelSize.height.isFinite ? max(1, panelSize.height) : 1

        // Horizontal centering + clamping within screen visible frame
        let idealX = anchor.midX - (width * 0.5)
        let minAllowedX = visible.minX + safeMargin
        let maxAllowedX = visible.maxX - safeMargin - width
        let clampedX: CGFloat
        if minAllowedX <= maxAllowedX {
            clampedX = min(maxAllowedX, max(minAllowedX, idealX))
        } else {
            clampedX = visible.minX
        }

        // Vertical placement: prefer below anchor; flip above if bottom edge clips
        let belowY = anchor.minY - safeGap - height
        let aboveY = anchor.maxY + safeGap
        let minAllowedY = visible.minY + safeMargin
        let maxAllowedY = visible.maxY - safeMargin - height

        let resolvedY: CGFloat
        if belowY >= minAllowedY {
            resolvedY = minAllowedY <= maxAllowedY ? min(maxAllowedY, belowY) : belowY
        } else if aboveY >= minAllowedY, aboveY + height <= visible.maxY - safeMargin {
            resolvedY = aboveY
        } else if minAllowedY <= maxAllowedY {
            resolvedY = min(maxAllowedY, max(minAllowedY, belowY))
        } else {
            resolvedY = visible.minY
        }

        return CGRect(x: clampedX.rounded(), y: resolvedY.rounded(), width: width, height: height)
    }

    /// Returns the window level elevated by +1 above the corresponding host window
    /// so clicking the canvas never buries the floating toolbar behind it.
    public nonisolated static func windowLevel(for mode: AnnotationCanvasMode) -> NSWindow.Level {
        switch mode {
        case .captureSelection:
            return NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        case .pinEditing:
            return NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        }
    }

    // MARK: - Private Setup & Layout

    private func wireContentCallbacks() {
        toolbarContentView.onSelectTool = { [weak self] tool in
            self?.toolbarDelegate?.toolbarDidSelectTool(tool)
        }
        toolbarContentView.onSelectColor = { [weak self] color in
            self?.toolbarDelegate?.toolbarDidSelectColor(color)
        }
        toolbarContentView.onSelectLineWidth = { [weak self] width in
            self?.toolbarDelegate?.toolbarDidSelectLineWidth(width)
        }
        toolbarContentView.onToggleFilled = { [weak self] in
            self?.toolbarDelegate?.toolbarDidToggleFilled()
        }
        toolbarContentView.onToggleTextCapsule = { [weak self] in
            self?.toolbarDelegate?.toolbarDidToggleTextCapsule()
        }
        toolbarContentView.onSelectRedactionStyle = { [weak self] style in
            self?.toolbarDelegate?.toolbarDidSelectRedactionStyle(style)
        }
        toolbarContentView.onUndo = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestUndo()
        }
        toolbarContentView.onRedo = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestRedo()
        }
        toolbarContentView.onSmartRedact = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestSmartRedact()
        }
        toolbarContentView.onOCR = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestOCR()
        }
        toolbarContentView.onScrollCapture = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestScrollCapture()
        }
        toolbarContentView.onConfirmRedactAndProceed = { [weak self] in
            self?.toolbarDelegate?.toolbarDidConfirmRedactAndProceed()
        }
        toolbarContentView.onConfirmProceedWithoutRedacting = { [weak self] in
            self?.toolbarDelegate?.toolbarDidConfirmProceedWithoutRedacting()
        }
        toolbarContentView.onCancelHighRiskGuard = { [weak self] in
            self?.toolbarDelegate?.toolbarDidCancelHighRiskGuard()
        }
        toolbarContentView.onPin = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestPin()
        }
        toolbarContentView.onSave = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestSave()
        }
        toolbarContentView.onCopy = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestCopy()
        }
        toolbarContentView.onFinish = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestFinish()
        }
    }

    private func configureContentView() {
        toolbarContentView.translatesAutoresizingMaskIntoConstraints = true
        toolbarContentView.autoresizingMask = [.width, .height]
        contentView = toolbarContentView
        let initialSize = computeFittingPanelSize()
        setContentSize(initialSize)
    }

    private func computeFittingPanelSize() -> CGSize {
        toolbarContentView.computeFittingSize()
    }

    private static func targetScreenVisibleFrame(for anchorGlobalRect: CGRect) -> CGRect {
        let anchor = sanitizeRect(anchorGlobalRect)
        let center = CGPoint(x: anchor.midX, y: anchor.midY)

        if let containing = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return containing.visibleFrame
        }

        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let intersection = screen.frame.intersection(anchor)
            if !intersection.isNull {
                let area = intersection.width * intersection.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = screen
                }
            }
        }
        if let bestScreen {
            return bestScreen.visibleFrame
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

// MARK: - First-Mouse Pure AppKit Controls

@MainActor
internal class FirstMouseVisualEffectView: NSVisualEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
internal class FirstMouseToolbarButton: NSButton {
    var onPress: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        focusRingType = .none
        title = ""
        wantsLayer = true
        if let buttonCell = cell as? NSButtonCell {
            buttonCell.highlightsBy = []
        }
        target = self
        action = #selector(handlePress)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isEnabled else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    @objc private func handlePress() {
        onPress?()
    }
}

@MainActor
private final class ToolbarIconButton: FirstMouseToolbarButton {
    private static let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)

    private var currentSymbol: String = ""
    private var currentIsActive: Bool = false
    private var currentIsAccentAction: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26)
        ])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func configure(
        symbol: String,
        isActive: Bool,
        isEnabled: Bool,
        isAccentAction: Bool,
        tooltip: String
    ) {
        if currentSymbol != symbol {
            currentSymbol = symbol
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) {
                image = img.withSymbolConfiguration(Self.symbolConfig) ?? img
            } else {
                image = nil
            }
        }
        currentIsActive = isActive
        currentIsAccentAction = isAccentAction
        self.isEnabled = isEnabled
        alphaValue = isEnabled ? 1.0 : 0.35
        toolTip = tooltip
        applyColors()
    }

    private func applyColors() {
        let highlighted = currentIsActive || currentIsAccentAction
        contentTintColor = highlighted ? .white : .labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = highlighted
                ? NSColor.controlAccentColor.cgColor
                : NSColor.clear.cgColor
        }
    }
}

@MainActor
private final class ColorSwatchButton: FirstMouseToolbarButton {
    let swatchColor: RGBAColor
    private let dotLayer = CALayer()
    private let ringLayer = CALayer()
    private var isSelectedSwatch: Bool = false

    init(color: RGBAColor) {
        self.swatchColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: 18, height: 22))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 18),
            heightAnchor.constraint(equalToConstant: 22)
        ])

        dotLayer.frame = CGRect(x: 3, y: 5, width: 12, height: 12)
        dotLayer.cornerRadius = 6
        dotLayer.borderWidth = 0.75
        dotLayer.backgroundColor = NSColor(
            srgbRed: color.red,
            green: color.green,
            blue: color.blue,
            alpha: color.alpha
        ).cgColor
        layer?.addSublayer(dotLayer)

        ringLayer.frame = CGRect(x: 0.5, y: 2.5, width: 17, height: 17)
        ringLayer.cornerRadius = 8.5
        ringLayer.borderWidth = 1.75
        ringLayer.backgroundColor = NSColor.clear.cgColor
        ringLayer.isHidden = true
        layer?.addSublayer(ringLayer)

        applyDynamicColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicColors()
    }

    func setSelected(_ selected: Bool) {
        isSelectedSwatch = selected
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.isHidden = !selected
        CATransaction.commit()
        applyDynamicColors()
    }

    private func applyDynamicColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dotLayer.borderColor = NSColor.labelColor.withAlphaComponent(0.28).cgColor
            ringLayer.borderColor = NSColor.controlAccentColor.cgColor
            ringLayer.isHidden = !isSelectedSwatch
            CATransaction.commit()
        }
    }
}

@MainActor
private final class LineWidthButton: FirstMouseToolbarButton {
    let lineWidthValue: CGFloat
    private let dotSize: CGFloat
    private let dotLayer = CALayer()
    private var isSelectedWidth: Bool = false

    init(width: CGFloat, dotSize: CGFloat, tooltip: String) {
        self.lineWidthValue = width
        self.dotSize = dotSize
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 26))
        toolTip = tooltip
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 26)
        ])

        dotLayer.frame = CGRect(
            x: (22.0 - dotSize) * 0.5,
            y: (26.0 - dotSize) * 0.5,
            width: dotSize,
            height: dotSize
        )
        dotLayer.cornerRadius = dotSize * 0.5
        layer?.addSublayer(dotLayer)
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func setSelected(_ selected: Bool) {
        isSelectedWidth = selected
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = isSelectedWidth
                ? NSColor.controlAccentColor.cgColor
                : NSColor.clear.cgColor
            dotLayer.backgroundColor = isSelectedWidth
                ? NSColor.white.cgColor
                : NSColor.labelColor.withAlphaComponent(0.85).cgColor
            CATransaction.commit()
        }
    }
}

@MainActor
private final class ToolbarPillButton: FirstMouseToolbarButton {
    enum FillStyle {
        case clear
        case accent
        case subtle
    }

    private let textLabel = NSTextField(labelWithString: "")
    private let isCapsule: Bool
    private let fixedCornerRadius: CGFloat
    private var fillStyle: FillStyle = .clear
    private var labelColor: NSColor = .labelColor

    init(
        horizontalPadding: CGFloat,
        verticalPadding: CGFloat,
        isCapsule: Bool = false,
        cornerRadius: CGFloat = 5
    ) {
        self.isCapsule = isCapsule
        self.fixedCornerRadius = cornerRadius
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true

        textLabel.alignment = .center
        textLabel.lineBreakMode = .byClipping
        textLabel.maximumNumberOfLines = 1
        textLabel.usesSingleLineMode = true
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        textLabel.setContentHuggingPriority(.required, for: .horizontal)
        textLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(textLabel)

        NSLayoutConstraint.activate([
            textLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPadding),
            textLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPadding),
            textLabel.topAnchor.constraint(equalTo: topAnchor, constant: verticalPadding),
            textLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalPadding)
        ])
    }

    override func layout() {
        super.layout()
        if isCapsule {
            layer?.cornerRadius = bounds.height * 0.5
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func configure(
        title: String,
        font: NSFont,
        textColor: NSColor,
        fillStyle: FillStyle
    ) {
        textLabel.stringValue = title
        textLabel.font = font
        self.labelColor = textColor
        self.fillStyle = fillStyle
        applyColors()
        invalidateIntrinsicContentSize()
    }

    private func applyColors() {
        textLabel.textColor = labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch fillStyle {
            case .clear:
                layer?.backgroundColor = NSColor.clear.cgColor
            case .accent:
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            case .subtle:
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            }
        }
        if !isCapsule {
            layer?.cornerRadius = fixedCornerRadius
        }
    }
}

@MainActor
private final class SmartRedactButton: FirstMouseToolbarButton {
    private static let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)

    private let stackView = NSStackView()
    private let iconView = NSImageView()
    private let countLabel = NSTextField(labelWithString: "")
    private let scanDotView = NSView()
    private var leadingConstraint: NSLayoutConstraint?
    private var trailingConstraint: NSLayoutConstraint?

    private var currentCount: Int = 0
    private var currentHighCount: Int = 0
    private var currentIsScanning: Bool = false
    private var currentDidScanFail: Bool = false
    private var currentIsHighlighting: Bool = false
    private var currentSymbolName: String = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 6
        layer?.masksToBounds = true

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 3
        stackView.detachesHiddenViews = true
        stackView.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        countLabel.lineBreakMode = .byClipping
        countLabel.maximumNumberOfLines = 1
        countLabel.usesSingleLineMode = true
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.isHidden = true

        scanDotView.wantsLayer = true
        scanDotView.layer?.cornerRadius = 2.0
        scanDotView.translatesAutoresizingMaskIntoConstraints = false
        scanDotView.isHidden = true
        NSLayoutConstraint.activate([
            scanDotView.widthAnchor.constraint(equalToConstant: 4),
            scanDotView.heightAnchor.constraint(equalToConstant: 4)
        ])

        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(countLabel)
        stackView.addArrangedSubview(scanDotView)
        addSubview(stackView)

        let leading = stackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5)
        let trailing = stackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5)
        self.leadingConstraint = leading
        self.trailingConstraint = trailing

        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            leading,
            trailing
        ])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func configure(
        uncoveredCount: Int,
        highRiskCount: Int,
        isScanning: Bool,
        didScanFail: Bool,
        isHighlighting: Bool
    ) {
        currentCount = uncoveredCount
        currentHighCount = highRiskCount
        currentIsScanning = isScanning
        currentDidScanFail = didScanFail
        currentIsHighlighting = isHighlighting

        let symbol: String
        if didScanFail && uncoveredCount == 0 {
            symbol = "exclamationmark.shield.fill"
        } else if uncoveredCount > 0 {
            symbol = "lock.shield.fill"
        } else {
            symbol = "lock.shield"
        }
        if currentSymbolName != symbol {
            currentSymbolName = symbol
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Smart Redact") {
                iconView.image = img.withSymbolConfiguration(Self.symbolConfig) ?? img
            }
        }

        if uncoveredCount > 0 {
            countLabel.stringValue = "\(uncoveredCount)"
            countLabel.isHidden = false
            scanDotView.isHidden = true
            leadingConstraint?.constant = 6
            trailingConstraint?.constant = -6
        } else {
            countLabel.stringValue = ""
            countLabel.isHidden = true
            scanDotView.isHidden = !isScanning
            leadingConstraint?.constant = 5
            trailingConstraint?.constant = -5
        }

        if didScanFail && uncoveredCount == 0 {
            toolTip = "Redaction scan failed — click or press R to retry"
        } else if uncoveredCount > 0 {
            toolTip = "Smart Redact — \(uncoveredCount) detected (R)"
        } else if isScanning {
            toolTip = "Scanning for sensitive text… (R)"
        } else {
            toolTip = "Smart Redact (R)"
        }

        applyAppearance()
        invalidateIntrinsicContentSize()
    }

    private func applyAppearance() {
        let badgeTint: NSColor = (currentHighCount > 0 || currentDidScanFail) ? .systemRed : .systemOrange

        let foreground: NSColor
        let background: NSColor
        if currentIsHighlighting {
            foreground = .white
            background = currentCount > 0 ? badgeTint : .controlAccentColor
        } else if currentCount > 0 || currentDidScanFail {
            foreground = badgeTint
            background = badgeTint.withAlphaComponent(0.14)
        } else {
            foreground = NSColor.labelColor.withAlphaComponent(currentIsScanning ? 0.55 : 1.0)
            background = .clear
        }

        iconView.contentTintColor = foreground
        countLabel.textColor = foreground
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = background.cgColor
            scanDotView.layer?.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.75).cgColor
        }
    }
}

// MARK: - Pure AppKit Floating Toolbar Content View

@MainActor
internal final class FloatingToolbarContentView: FirstMouseVisualEffectView {
    private static let lineWidthChoices: [(width: CGFloat, dotSize: CGFloat, label: String)] = [
        (2.0, 5.0, "Thin (2pt)"),
        (4.0, 8.0, "Medium (4pt)"),
        (7.0, 11.0, "Thick (7pt)")
    ]

    private static let fixedToolSpecs: [(tool: AnnotationTool, symbol: String, tooltip: String)] = [
        (.select, "cursorarrow", "Select (1)"),
        (.rectangle, "rectangle", "Rectangle (2)"),
        (.ellipse, "circle", "Ellipse (3)"),
        (.arrow, "arrow.up.right", "Arrow (4)"),
        (.stepBadge, "1.circle", "Step Badge (5)"),
        (.highlighter, "highlighter", "Highlighter (6)"),
        (.text, "textformat", "Text (7)")
    ]

    var onSelectTool: ((AnnotationTool) -> Void)?
    var onSelectColor: ((RGBAColor) -> Void)?
    var onSelectLineWidth: ((CGFloat) -> Void)?
    var onToggleFilled: (() -> Void)?
    var onToggleTextCapsule: (() -> Void)?
    var onSelectRedactionStyle: ((RedactionStyle) -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onSmartRedact: (() -> Void)?
    var onOCR: (() -> Void)?
    var onScrollCapture: (() -> Void)?
    var onConfirmRedactAndProceed: (() -> Void)?
    var onConfirmProceedWithoutRedacting: (() -> Void)?
    var onCancelHighRiskGuard: (() -> Void)?
    var onPin: (() -> Void)?
    var onSave: (() -> Void)?
    var onCopy: (() -> Void)?
    var onFinish: (() -> Void)?

    private var toolbarState: AnnotationToolbarState

    private let rootStack = NSStackView()

    // High-risk confirmation bar
    private let highRiskGuardContainer = NSView()
    private let highRiskWarningIcon = NSImageView()
    private let highRiskWarningLabel = NSTextField(labelWithString: "")
    private let redactAndProceedButton = ToolbarPillButton(horizontalPadding: 9, verticalPadding: 4, isCapsule: true)
    private let proceedAnywayButton = ToolbarPillButton(horizontalPadding: 8, verticalPadding: 4, isCapsule: true)
    private let cancelGuardButton = ToolbarPillButton(horizontalPadding: 6, verticalPadding: 4, isCapsule: false, cornerRadius: 5)
    private let highRiskDivider = NSView()

    // Main row
    private let toolbarRow = NSStackView()
    private var toolButtons: [AnnotationTool: ToolbarIconButton] = [:]
    private let spotlightLoupeButton = ToolbarIconButton(frame: .zero)
    private let redactionToolButton = ToolbarIconButton(frame: .zero)

    private var colorSwatchButtons: [ColorSwatchButton] = []
    private var lineWidthButtons: [LineWidthButton] = []

    // Contextual controls
    private let fillToggleButton = ToolbarIconButton(frame: .zero)
    private let capsuleToggleButton = ToolbarIconButton(frame: .zero)
    private let redactionStyleContainer = NSView()
    private var redactionStyleButtons: [(style: RedactionStyle, title: String, button: ToolbarPillButton)] = []

    // History, smart tools, actions
    private let undoButton = ToolbarIconButton(frame: .zero)
    private let redoButton = ToolbarIconButton(frame: .zero)
    private let smartRedactButton = SmartRedactButton(frame: .zero)
    private let ocrButton = ToolbarIconButton(frame: .zero)
    private let scrollCaptureButton = ToolbarIconButton(frame: .zero)
    private let pinButton = ToolbarIconButton(frame: .zero)
    private let saveButton = ToolbarIconButton(frame: .zero)
    private let copyButton = ToolbarIconButton(frame: .zero)
    private let doneButton = ToolbarIconButton(frame: .zero)

    private var verticalDividers: [NSView] = []

    // Test-inspection accessors (internal)
    internal var isHighRiskGuardVisible: Bool { !highRiskGuardContainer.isHidden }
    internal var isFillToggleVisible: Bool { !fillToggleButton.isHidden }
    internal var isCapsuleToggleVisible: Bool { !capsuleToggleButton.isHidden }
    internal var isRedactionStylePickerVisible: Bool { !redactionStyleContainer.isHidden }
    internal var isPinButtonVisible: Bool { !pinButton.isHidden }
    internal var isScrollCaptureButtonVisible: Bool { !scrollCaptureButton.isHidden }
    internal var isDoneButtonVisible: Bool { !doneButton.isHidden }
    internal var isUndoEnabled: Bool { undoButton.isEnabled }
    internal var isRedoEnabled: Bool { redoButton.isEnabled }

    init(initialState: AnnotationToolbarState) {
        self.toolbarState = initialState
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        configureViewHierarchy()
        apply(state: initialState)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicLayerColors()
    }

    func apply(state: AnnotationToolbarState) {
        self.toolbarState = state

        // 1. High-risk confirmation bar
        if let prompt = state.highRiskGuardPrompt {
            let showPrimary: Bool
            let primaryTitle: String
            switch prompt.reason {
            case .uncoveredSecrets(let count):
                let noun = count == 1 ? "secret" : "secrets"
                highRiskWarningLabel.stringValue = "Detected \(count) unredacted \(noun)"
                primaryTitle = prompt.pendingAction == .copy ? "Redact & Copy (⏎)" : "Redact & Save (⏎)"
                showPrimary = true
            case .scanPending:
                highRiskWarningLabel.stringValue = "Redaction scan in progress — export blocked"
                primaryTitle = "Scanning…"
                showPrimary = false
            case .scanFailed:
                highRiskWarningLabel.stringValue = "Redaction scan failed — retry before export"
                primaryTitle = "Retry Scan (⏎)"
                showPrimary = true
            case .scanCancelled:
                highRiskWarningLabel.stringValue = "Redaction scan cancelled — retry before export"
                primaryTitle = "Retry Scan (⏎)"
                showPrimary = true
            case .scanUnverified:
                highRiskWarningLabel.stringValue = "Redaction scan required before export"
                primaryTitle = "Scan Now (⏎)"
                showPrimary = true
            }

            let secondaryTitle = prompt.pendingAction == .copy ? "Copy Anyway (⇧⏎)" : "Save Anyway (⇧⏎)"

            redactAndProceedButton.configure(
                title: primaryTitle,
                font: .systemFont(ofSize: 11, weight: .semibold),
                textColor: .white,
                fillStyle: .accent
            )
            redactAndProceedButton.isHidden = !showPrimary

            proceedAnywayButton.configure(
                title: secondaryTitle,
                font: .systemFont(ofSize: 11, weight: .medium),
                textColor: .labelColor,
                fillStyle: .subtle
            )
            proceedAnywayButton.isHidden = !prompt.reason.allowsProceedWithoutRedacting

            cancelGuardButton.configure(
                title: "Cancel (Esc)",
                font: .systemFont(ofSize: 11, weight: .medium),
                textColor: .secondaryLabelColor,
                fillStyle: .clear
            )
            highRiskGuardContainer.isHidden = false
            highRiskDivider.isHidden = false
        } else {
            highRiskGuardContainer.isHidden = true
            highRiskDivider.isHidden = true
        }

        // 2. Tool buttons 1-9
        for spec in Self.fixedToolSpecs {
            toolButtons[spec.tool]?.configure(
                symbol: spec.symbol,
                isActive: state.activeTool == spec.tool,
                isEnabled: true,
                isAccentAction: false,
                tooltip: spec.tooltip
            )
        }

        let isLoupe = state.activeTool == .loupe
        let isSpotlightOrLoupe = state.activeTool == .spotlight || isLoupe
        spotlightLoupeButton.configure(
            symbol: isLoupe ? "plus.magnifyingglass" : "flashlight.on.fill",
            isActive: isSpotlightOrLoupe,
            isEnabled: true,
            isAccentAction: false,
            tooltip: isLoupe ? "Loupe — press 8 for Spotlight (8)" : "Spotlight — press 8 for Loupe (8)"
        )

        redactionToolButton.configure(
            symbol: "eye.slash",
            isActive: state.activeTool == .redaction,
            isEnabled: true,
            isAccentAction: false,
            tooltip: "Redaction (9)"
        )

        // 3. Color swatches & line widths
        for swatch in colorSwatchButtons {
            swatch.setSelected(state.strokeColor == swatch.swatchColor)
        }
        for widthButton in lineWidthButtons {
            widthButton.setSelected(abs(state.lineWidth - widthButton.lineWidthValue) < 0.75)
        }

        // 4. Contextual controls (visibility toggled via isHidden — zero view rebuild churn)
        let contextualTool = state.selectedPayloadKind ?? state.activeTool
        switch contextualTool {
        case .rectangle, .ellipse:
            fillToggleButton.configure(
                symbol: state.filled ? "square.fill" : "square",
                isActive: state.filled,
                isEnabled: true,
                isAccentAction: false,
                tooltip: "Toggle Fill"
            )
            fillToggleButton.isHidden = false
            capsuleToggleButton.isHidden = true
            redactionStyleContainer.isHidden = true

        case .text:
            capsuleToggleButton.configure(
                symbol: state.textCapsuleBackground ? "capsule.fill" : "capsule",
                isActive: state.textCapsuleBackground,
                isEnabled: true,
                isAccentAction: false,
                tooltip: "Toggle Text Capsule"
            )
            fillToggleButton.isHidden = true
            capsuleToggleButton.isHidden = false
            redactionStyleContainer.isHidden = true

        case .redaction:
            for entry in redactionStyleButtons {
                let selected = (state.redactionStyle == entry.style)
                entry.button.configure(
                    title: entry.title,
                    font: .systemFont(ofSize: 11, weight: selected ? .semibold : .medium),
                    textColor: selected ? .white : .labelColor,
                    fillStyle: selected ? .accent : .clear
                )
            }
            fillToggleButton.isHidden = true
            capsuleToggleButton.isHidden = true
            redactionStyleContainer.isHidden = false

        default:
            fillToggleButton.isHidden = true
            capsuleToggleButton.isHidden = true
            redactionStyleContainer.isHidden = true
        }

        // 5. History
        undoButton.configure(
            symbol: "arrow.uturn.backward",
            isActive: false,
            isEnabled: state.canUndo,
            isAccentAction: false,
            tooltip: "Undo (⌘Z)"
        )
        redoButton.configure(
            symbol: "arrow.uturn.forward",
            isActive: false,
            isEnabled: state.canRedo,
            isAccentAction: false,
            tooltip: "Redo (⇧⌘Z)"
        )

        // 6. Smart Redact & OCR
        smartRedactButton.configure(
            uncoveredCount: state.uncoveredRedactionCount,
            highRiskCount: state.uncoveredHighRiskCount,
            isScanning: state.isScanningRedactions,
            didScanFail: state.didRedactionScanFail,
            isHighlighting: state.isHighlightingUncoveredCandidates
        )
        ocrButton.configure(
            symbol: "text.viewfinder",
            isActive: false,
            isEnabled: true,
            isAccentAction: false,
            tooltip: "Extract Text via OCR (O)"
        )
        scrollCaptureButton.configure(
            symbol: "arrow.up.and.down.text.horizontal",
            isActive: false,
            isEnabled: true,
            isAccentAction: false,
            tooltip: "Scrolling Capture (L)"
        )
        scrollCaptureButton.isHidden = !(state.allowsScrollCapture && state.mode == .captureSelection)

        // 7. Actions
        pinButton.configure(
            symbol: "pin",
            isActive: false,
            isEnabled: true,
            isAccentAction: false,
            tooltip: "Pin to Screen (T)"
        )
        pinButton.isHidden = (state.mode != .captureSelection)

        saveButton.configure(
            symbol: "square.and.arrow.down",
            isActive: false,
            isEnabled: true,
            isAccentAction: false,
            tooltip: "Save PNG (⌘S)"
        )

        copyButton.configure(
            symbol: "doc.on.doc",
            isActive: false,
            isEnabled: true,
            isAccentAction: state.mode == .captureSelection,
            tooltip: state.mode == .captureSelection ? "Copy (⌘C / Return)" : "Copy (⌘C)"
        )

        doneButton.configure(
            symbol: "checkmark.circle.fill",
            isActive: false,
            isEnabled: true,
            isAccentAction: true,
            tooltip: "Done (E / Return)"
        )
        doneButton.isHidden = (state.mode != .pinEditing)

        invalidateIntrinsicContentSize()
    }

    func computeFittingSize() -> CGSize {
        layoutSubtreeIfNeeded()
        let size = rootStack.fittingSize
        let width = (size.width.isFinite && size.width > 10) ? ceil(size.width) : 640
        let height = (size.height.isFinite && size.height > 10) ? ceil(size.height) : 40
        return CGSize(width: width, height: height)
    }

    // MARK: - Test Helper Trigger

    internal func simulateSpotlightLoupeClick() {
        spotlightLoupeButton.performClick(nil)
    }

    // MARK: - View Hierarchy Setup

    private func configureViewHierarchy() {
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 0
        rootStack.detachesHiddenViews = true
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        buildHighRiskGuardRow()
        buildMainToolbarRow()
        applyDynamicLayerColors()
    }

    private func buildHighRiskGuardRow() {
        highRiskGuardContainer.wantsLayer = true
        highRiskGuardContainer.translatesAutoresizingMaskIntoConstraints = false
        highRiskGuardContainer.isHidden = true

        let guardStack = NSStackView()
        guardStack.orientation = .horizontal
        guardStack.alignment = .centerY
        guardStack.spacing = 8
        guardStack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        guardStack.translatesAutoresizingMaskIntoConstraints = false

        let warnConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        if let icon = NSImage(systemSymbolName: "exclamationmark.shield.fill", accessibilityDescription: "Warning") {
            highRiskWarningIcon.image = icon.withSymbolConfiguration(warnConfig) ?? icon
        }
        highRiskWarningIcon.contentTintColor = .systemRed
        highRiskWarningIcon.setContentHuggingPriority(.required, for: .horizontal)
        highRiskWarningIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        highRiskWarningLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        highRiskWarningLabel.textColor = .labelColor
        highRiskWarningLabel.lineBreakMode = .byTruncatingTail
        highRiskWarningLabel.maximumNumberOfLines = 1
        highRiskWarningLabel.usesSingleLineMode = true
        highRiskWarningLabel.setContentHuggingPriority(.required, for: .horizontal)
        highRiskWarningLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 4).isActive = true

        redactAndProceedButton.onPress = { [weak self] in
            self?.onConfirmRedactAndProceed?()
        }
        proceedAnywayButton.onPress = { [weak self] in
            self?.onConfirmProceedWithoutRedacting?()
        }
        cancelGuardButton.onPress = { [weak self] in
            self?.onCancelHighRiskGuard?()
        }

        guardStack.addArrangedSubview(highRiskWarningIcon)
        guardStack.addArrangedSubview(highRiskWarningLabel)
        guardStack.addArrangedSubview(spacer)
        guardStack.addArrangedSubview(redactAndProceedButton)
        guardStack.addArrangedSubview(proceedAnywayButton)
        guardStack.addArrangedSubview(cancelGuardButton)
        highRiskGuardContainer.addSubview(guardStack)

        NSLayoutConstraint.activate([
            guardStack.leadingAnchor.constraint(equalTo: highRiskGuardContainer.leadingAnchor),
            guardStack.trailingAnchor.constraint(equalTo: highRiskGuardContainer.trailingAnchor),
            guardStack.topAnchor.constraint(equalTo: highRiskGuardContainer.topAnchor),
            guardStack.bottomAnchor.constraint(equalTo: highRiskGuardContainer.bottomAnchor)
        ])

        highRiskDivider.wantsLayer = true
        highRiskDivider.translatesAutoresizingMaskIntoConstraints = false
        highRiskDivider.isHidden = true
        highRiskDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        rootStack.addArrangedSubview(highRiskGuardContainer)
        rootStack.addArrangedSubview(highRiskDivider)

        NSLayoutConstraint.activate([
            highRiskGuardContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            highRiskDivider.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])
    }

    private func buildMainToolbarRow() {
        toolbarRow.orientation = .horizontal
        toolbarRow.alignment = .centerY
        toolbarRow.spacing = 4
        toolbarRow.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        toolbarRow.detachesHiddenViews = true
        toolbarRow.translatesAutoresizingMaskIntoConstraints = false

        // 1. Tool buttons (1-9)
        let toolStack = makeHorizontalStack(spacing: 2)
        for spec in Self.fixedToolSpecs {
            let button = ToolbarIconButton(frame: .zero)
            let tool = spec.tool
            button.onPress = { [weak self] in
                self?.onSelectTool?(tool)
            }
            toolButtons[tool] = button
            toolStack.addArrangedSubview(button)
        }

        spotlightLoupeButton.onPress = { [weak self] in
            guard let self else { return }
            if let next = AnnotationTool.fromShortcutDigit(8, currentTool: self.toolbarState.activeTool) {
                self.onSelectTool?(next)
            }
        }
        toolStack.addArrangedSubview(spotlightLoupeButton)

        redactionToolButton.onPress = { [weak self] in
            self?.onSelectTool?(.redaction)
        }
        toolStack.addArrangedSubview(redactionToolButton)

        // 2. Style controls (8 colors + 3 line widths)
        let styleStack = makeHorizontalStack(spacing: 5)
        let colorStack = makeHorizontalStack(spacing: 4)
        for color in RGBAColor.defaultPalette {
            let swatch = ColorSwatchButton(color: color)
            swatch.onPress = { [weak self] in
                self?.onSelectColor?(color)
            }
            colorSwatchButtons.append(swatch)
            colorStack.addArrangedSubview(swatch)
        }
        let widthStack = makeHorizontalStack(spacing: 2)
        for choice in Self.lineWidthChoices {
            let btn = LineWidthButton(width: choice.width, dotSize: choice.dotSize, tooltip: choice.label)
            let width = choice.width
            btn.onPress = { [weak self] in
                self?.onSelectLineWidth?(width)
            }
            lineWidthButtons.append(btn)
            widthStack.addArrangedSubview(btn)
        }
        styleStack.addArrangedSubview(colorStack)
        styleStack.addArrangedSubview(widthStack)

        // 3. Contextual controls
        fillToggleButton.onPress = { [weak self] in
            self?.onToggleFilled?()
        }
        capsuleToggleButton.onPress = { [weak self] in
            self?.onToggleTextCapsule?()
        }

        redactionStyleContainer.wantsLayer = true
        redactionStyleContainer.layer?.cornerRadius = 7
        redactionStyleContainer.layer?.masksToBounds = true
        redactionStyleContainer.translatesAutoresizingMaskIntoConstraints = false
        let redactionPillsStack = makeHorizontalStack(spacing: 2)
        redactionPillsStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        let styleSpecs: [(RedactionStyle, String)] = [
            (.smartFill, "Smart"),
            (.pixelate, "Mosaic"),
            (.blur, "Blur")
        ]
        for (style, title) in styleSpecs {
            let pill = ToolbarPillButton(horizontalPadding: 6, verticalPadding: 3, isCapsule: false, cornerRadius: 5)
            pill.onPress = { [weak self] in
                self?.onSelectRedactionStyle?(style)
            }
            redactionStyleButtons.append((style: style, title: title, button: pill))
            redactionPillsStack.addArrangedSubview(pill)
        }
        redactionStyleContainer.addSubview(redactionPillsStack)
        NSLayoutConstraint.activate([
            redactionPillsStack.leadingAnchor.constraint(equalTo: redactionStyleContainer.leadingAnchor),
            redactionPillsStack.trailingAnchor.constraint(equalTo: redactionStyleContainer.trailingAnchor),
            redactionPillsStack.topAnchor.constraint(equalTo: redactionStyleContainer.topAnchor),
            redactionPillsStack.bottomAnchor.constraint(equalTo: redactionStyleContainer.bottomAnchor)
        ])

        // 4. History
        let historyStack = makeHorizontalStack(spacing: 2)
        undoButton.onPress = { [weak self] in
            self?.onUndo?()
        }
        redoButton.onPress = { [weak self] in
            self?.onRedo?()
        }
        historyStack.addArrangedSubview(undoButton)
        historyStack.addArrangedSubview(redoButton)

        // 5. Smart tools
        let smartToolsStack = makeHorizontalStack(spacing: 2)
        smartRedactButton.onPress = { [weak self] in
            self?.onSmartRedact?()
        }
        ocrButton.onPress = { [weak self] in
            self?.onOCR?()
        }
        scrollCaptureButton.onPress = { [weak self] in
            self?.onScrollCapture?()
        }
        smartToolsStack.addArrangedSubview(smartRedactButton)
        smartToolsStack.addArrangedSubview(ocrButton)
        smartToolsStack.addArrangedSubview(scrollCaptureButton)

        // 6. Actions
        let actionsStack = makeHorizontalStack(spacing: 2)
        pinButton.onPress = { [weak self] in
            self?.onPin?()
        }
        saveButton.onPress = { [weak self] in
            self?.onSave?()
        }
        copyButton.onPress = { [weak self] in
            self?.onCopy?()
        }
        doneButton.onPress = { [weak self] in
            self?.onFinish?()
        }
        actionsStack.addArrangedSubview(pinButton)
        actionsStack.addArrangedSubview(saveButton)
        actionsStack.addArrangedSubview(copyButton)
        actionsStack.addArrangedSubview(doneButton)

        toolbarRow.addArrangedSubview(toolStack)
        toolbarRow.addArrangedSubview(makeVerticalDivider())
        toolbarRow.addArrangedSubview(styleStack)
        toolbarRow.addArrangedSubview(fillToggleButton)
        toolbarRow.addArrangedSubview(capsuleToggleButton)
        toolbarRow.addArrangedSubview(redactionStyleContainer)
        toolbarRow.addArrangedSubview(makeVerticalDivider())
        toolbarRow.addArrangedSubview(historyStack)
        toolbarRow.addArrangedSubview(makeVerticalDivider())
        toolbarRow.addArrangedSubview(smartToolsStack)
        toolbarRow.addArrangedSubview(makeVerticalDivider())
        toolbarRow.addArrangedSubview(actionsStack)

        rootStack.addArrangedSubview(toolbarRow)
    }

    private func makeHorizontalStack(spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private func makeVerticalDivider() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let line = NSView()
        line.wantsLayer = true
        line.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(line)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 5),
            container.heightAnchor.constraint(equalToConstant: 18),
            line.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            line.topAnchor.constraint(equalTo: container.topAnchor),
            line.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            line.widthAnchor.constraint(equalToConstant: 1)
        ])
        verticalDividers.append(line)
        return container
    }

    private func applyDynamicLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
            highRiskGuardContainer.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.11).cgColor
            highRiskDivider.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
            redactionStyleContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            let dividerColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
            for line in verticalDividers {
                line.layer?.backgroundColor = dividerColor
            }
        }
    }
}
