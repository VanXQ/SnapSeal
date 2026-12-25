import AppKit
import CanvasModel
import CoreGraphics
import Foundation
import SwiftUI

public enum HighRiskExportAction: Sendable, Equatable {
    case copy
    case save
}

public struct HighRiskGuardPrompt: Sendable, Equatable {
    public let uncoveredHighRiskCount: Int
    public let pendingAction: HighRiskExportAction

    public init(uncoveredHighRiskCount: Int, pendingAction: HighRiskExportAction) {
        self.uncoveredHighRiskCount = max(0, uncoveredHighRiskCount)
        self.pendingAction = pendingAction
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
    public var isScanningRedactions: Bool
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
        isScanningRedactions: Bool = false,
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
        self.isScanningRedactions = isScanningRedactions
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
    func toolbarDidConfirmRedactAndProceed() {}
    func toolbarDidConfirmProceedWithoutRedacting() {}
    func toolbarDidCancelHighRiskGuard() {}
}

/// Non-activating translucent floating capsule toolbar shared between capture selection editing
/// and in-place pin editing. Clicking buttons never steals keyboard focus from `AnnotationCanvasView`.
@MainActor
public final class FloatingToolbarPanel: NSPanel {
    public nonisolated static let defaultAnchorGap: CGFloat = 10.0
    public nonisolated static let screenEdgeMargin: CGFloat = 8.0

    public weak var toolbarDelegate: (any FloatingToolbarPanelDelegate)?

    private let viewModel: FloatingToolbarViewModel
    private let hostingView: FirstMouseHostingView<FloatingToolbarContentView>
    private let effectView: FirstMouseVisualEffectView
    private var lastAnchorGlobalRect: CGRect?

    public init(mode: AnnotationCanvasMode, initialState: AnnotationToolbarState) {
        var resolvedState = initialState
        resolvedState.mode = mode
        let model = FloatingToolbarViewModel(state: resolvedState)
        self.viewModel = model

        let content = FloatingToolbarContentView(viewModel: model)
        self.hostingView = FirstMouseHostingView(rootView: content)
        self.effectView = FirstMouseVisualEffectView(frame: .zero)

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

        model.onSelectTool = { [weak self] tool in
            self?.toolbarDelegate?.toolbarDidSelectTool(tool)
        }
        model.onSelectColor = { [weak self] color in
            self?.toolbarDelegate?.toolbarDidSelectColor(color)
        }
        model.onSelectLineWidth = { [weak self] width in
            self?.toolbarDelegate?.toolbarDidSelectLineWidth(width)
        }
        model.onToggleFilled = { [weak self] in
            self?.toolbarDelegate?.toolbarDidToggleFilled()
        }
        model.onToggleTextCapsule = { [weak self] in
            self?.toolbarDelegate?.toolbarDidToggleTextCapsule()
        }
        model.onSelectRedactionStyle = { [weak self] style in
            self?.toolbarDelegate?.toolbarDidSelectRedactionStyle(style)
        }
        model.onUndo = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestUndo()
        }
        model.onRedo = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestRedo()
        }
        model.onSmartRedact = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestSmartRedact()
        }
        model.onOCR = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestOCR()
        }
        model.onConfirmRedactAndProceed = { [weak self] in
            self?.toolbarDelegate?.toolbarDidConfirmRedactAndProceed()
        }
        model.onConfirmProceedWithoutRedacting = { [weak self] in
            self?.toolbarDelegate?.toolbarDidConfirmProceedWithoutRedacting()
        }
        model.onCancelHighRiskGuard = { [weak self] in
            self?.toolbarDelegate?.toolbarDidCancelHighRiskGuard()
        }
        model.onPin = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestPin()
        }
        model.onSave = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestSave()
        }
        model.onCopy = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestCopy()
        }
        model.onFinish = { [weak self] in
            self?.toolbarDelegate?.toolbarDidRequestFinish()
        }

        configureContentView()
    }

    override public var canBecomeKey: Bool { false }
    override public var canBecomeMain: Bool { false }

    public func update(state: AnnotationToolbarState) {
        let previous = viewModel.state
        viewModel.state = state

        // Contextual controls, redaction badge counts, or the high-risk confirmation bar
        // may change panel width or height.
        let needsRelayout =
            previous.activeTool != state.activeTool
            || previous.selectedPayloadKind != state.selectedPayloadKind
            || previous.mode != state.mode
            || previous.isScanningRedactions != state.isScanningRedactions
            || previous.uncoveredRedactionCount != state.uncoveredRedactionCount
            || previous.uncoveredHighRiskCount != state.uncoveredHighRiskCount
            || previous.isHighlightingUncoveredCandidates != state.isHighlightingUncoveredCandidates
            || previous.highRiskGuardPrompt != state.highRiskGuardPrompt

        if needsRelayout,
           let anchor = lastAnchorGlobalRect,
           isVisible {
            hostingView.invalidateIntrinsicContentSize()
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

    // MARK: - Private Setup & Layout

    private func configureContentView() {
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 12
        effectView.layer?.masksToBounds = true
        effectView.translatesAutoresizingMaskIntoConstraints = true
        effectView.autoresizingMask = [.width, .height]

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(hostingView)

        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: effectView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor)
        ])

        contentView = effectView
        let initialSize = computeFittingPanelSize()
        setContentSize(initialSize)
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

    private func computeFittingPanelSize() -> CGSize {
        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        let width = (size.width.isFinite && size.width > 10) ? ceil(size.width) : 640
        let height = (size.height.isFinite && size.height > 10) ? ceil(size.height) : 40
        return CGSize(width: width, height: height)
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

// MARK: - First-Mouse AppKit Wrappers

@MainActor
private final class FirstMouseVisualEffectView: NSVisualEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

// MARK: - SwiftUI ViewModel & Capsule View

@MainActor
private final class FloatingToolbarViewModel: ObservableObject {
    @Published var state: AnnotationToolbarState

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
    var onConfirmRedactAndProceed: (() -> Void)?
    var onConfirmProceedWithoutRedacting: (() -> Void)?
    var onCancelHighRiskGuard: (() -> Void)?
    var onPin: (() -> Void)?
    var onSave: (() -> Void)?
    var onCopy: (() -> Void)?
    var onFinish: (() -> Void)?

    init(state: AnnotationToolbarState) {
        self.state = state
    }
}

private struct FloatingToolbarContentView: View {
    private static let lineWidthChoices: [(width: CGFloat, dotSize: CGFloat, label: String)] = [
        (2.0, 5.0, "Thin (2pt)"),
        (4.0, 8.0, "Medium (4pt)"),
        (7.0, 11.0, "Thick (7pt)")
    ]

    @ObservedObject var viewModel: FloatingToolbarViewModel

    var body: some View {
        VStack(spacing: 0) {
            if let prompt = viewModel.state.highRiskGuardPrompt {
                highRiskGuardBar(prompt: prompt)
                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(height: 1)
            }

            HStack(spacing: 4) {
                toolButtonsSection
                toolbarDivider
                styleControlsSection
                contextualControlsSection
                toolbarDivider
                historySection
                toolbarDivider
                smartToolsSection
                toolbarDivider
                actionsSection
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .fixedSize()
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    private func highRiskGuardBar(prompt: HighRiskGuardPrompt) -> some View {
        let count = prompt.uncoveredHighRiskCount
        let noun = count == 1 ? "secret" : "secrets"
        let primaryTitle = prompt.pendingAction == .copy ? "Redact & Copy (⏎)" : "Redact & Save (⏎)"
        let secondaryTitle = prompt.pendingAction == .copy ? "Copy Anyway (⇧⏎)" : "Save Anyway (⇧⏎)"

        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.red)

            Text("Detected \(count) unredacted \(noun)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                viewModel.onConfirmRedactAndProceed?()
            } label: {
                Text(primaryTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.accentColor, in: Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                viewModel.onConfirmProceedWithoutRedacting?()
            } label: {
                Text(secondaryTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.10), in: Capsule(style: .continuous))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                viewModel.onCancelHighRiskGuard?()
            } label: {
                Text("Cancel (Esc)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.11))
    }

    private var smartToolsSection: some View {
        HStack(spacing: 2) {
            smartRedactButton

            ToolbarIconButton(
                systemImage: "text.viewfinder",
                isActive: false,
                isEnabled: true,
                isAccentAction: false,
                tooltip: "Extract Text via OCR (O)"
            ) {
                viewModel.onOCR?()
            }
        }
    }

    private var smartRedactButton: some View {
        let count = viewModel.state.uncoveredRedactionCount
        let highCount = viewModel.state.uncoveredHighRiskCount
        let isScanning = viewModel.state.isScanningRedactions
        let isHighlighting = viewModel.state.isHighlightingUncoveredCandidates

        let symbol = count > 0 ? "lock.shield.fill" : "lock.shield"
        let badgeTint: Color = highCount > 0 ? .red : .orange

        let foreground: Color
        let background: Color
        if isHighlighting {
            foreground = .white
            background = count > 0 ? badgeTint : Color.accentColor
        } else if count > 0 {
            foreground = badgeTint
            background = badgeTint.opacity(0.14)
        } else {
            foreground = Color.primary.opacity(isScanning ? 0.55 : 1.0)
            background = .clear
        }

        let tooltip: String
        if count > 0 {
            tooltip = "Smart Redact — \(count) detected (R)"
        } else if isScanning {
            tooltip = "Scanning for sensitive text… (R)"
        } else {
            tooltip = "Smart Redact (R)"
        }

        return Button {
            viewModel.onSmartRedact?()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, count > 0 ? 6 : 0)
            .frame(minWidth: 26, minHeight: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(background)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }

    // MARK: - Sections

    private var toolButtonsSection: some View {
        HStack(spacing: 2) {
            toolButton(tool: .select, symbol: "cursorarrow", tooltip: "Select (1)")
            toolButton(tool: .rectangle, symbol: "rectangle", tooltip: "Rectangle (2)")
            toolButton(tool: .ellipse, symbol: "circle", tooltip: "Ellipse (3)")
            toolButton(tool: .arrow, symbol: "arrow.up.right", tooltip: "Arrow (4)")
            toolButton(tool: .stepBadge, symbol: "1.circle", tooltip: "Step Badge (5)")
            toolButton(tool: .highlighter, symbol: "highlighter", tooltip: "Highlighter (6)")
            toolButton(tool: .text, symbol: "textformat", tooltip: "Text (7)")
            spotlightLoupeButton
            toolButton(tool: .redaction, symbol: "eye.slash", tooltip: "Redaction (9)")
        }
    }

    private var spotlightLoupeButton: some View {
        let isLoupe = viewModel.state.activeTool == .loupe
        let isActive = viewModel.state.activeTool == .spotlight || isLoupe
        let symbol = isLoupe ? "plus.magnifyingglass" : "flashlight.on.fill"
        let tooltip = isLoupe ? "Loupe — press 8 for Spotlight (8)" : "Spotlight — press 8 for Loupe (8)"

        return ToolbarIconButton(
            systemImage: symbol,
            isActive: isActive,
            isEnabled: true,
            isAccentAction: false,
            tooltip: tooltip
        ) {
            if let next = AnnotationTool.fromShortcutDigit(8, currentTool: viewModel.state.activeTool) {
                viewModel.onSelectTool?(next)
            }
        }
    }

    private var styleControlsSection: some View {
        HStack(spacing: 5) {
            HStack(spacing: 4) {
                ForEach(Array(RGBAColor.defaultPalette.enumerated()), id: \.offset) { _, color in
                    colorSwatchButton(color)
                }
            }

            HStack(spacing: 2) {
                ForEach(Self.lineWidthChoices, id: \.width) { choice in
                    lineWidthButton(width: choice.width, dotSize: choice.dotSize, tooltip: choice.label)
                }
            }
        }
    }

    @ViewBuilder
    private var contextualControlsSection: some View {
        let contextualTool = viewModel.state.selectedPayloadKind ?? viewModel.state.activeTool
        switch contextualTool {
        case .rectangle, .ellipse:
            ToolbarIconButton(
                systemImage: viewModel.state.filled ? "square.fill" : "square",
                isActive: viewModel.state.filled,
                isEnabled: true,
                isAccentAction: false,
                tooltip: "Toggle Fill"
            ) {
                viewModel.onToggleFilled?()
            }

        case .text:
            ToolbarIconButton(
                systemImage: viewModel.state.textCapsuleBackground ? "capsule.fill" : "capsule",
                isActive: viewModel.state.textCapsuleBackground,
                isEnabled: true,
                isAccentAction: false,
                tooltip: "Toggle Text Capsule"
            ) {
                viewModel.onToggleTextCapsule?()
            }

        case .redaction:
            HStack(spacing: 2) {
                redactionStylePill(.smartFill, title: "Smart")
                redactionStylePill(.pixelate, title: "Mosaic")
                redactionStylePill(.blur, title: "Blur")
            }
            .padding(2)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        default:
            EmptyView()
        }
    }

    private var historySection: some View {
        HStack(spacing: 2) {
            ToolbarIconButton(
                systemImage: "arrow.uturn.backward",
                isActive: false,
                isEnabled: viewModel.state.canUndo,
                isAccentAction: false,
                tooltip: "Undo (⌘Z)"
            ) {
                viewModel.onUndo?()
            }

            ToolbarIconButton(
                systemImage: "arrow.uturn.forward",
                isActive: false,
                isEnabled: viewModel.state.canRedo,
                isAccentAction: false,
                tooltip: "Redo (⇧⌘Z)"
            ) {
                viewModel.onRedo?()
            }
        }
    }

    private var actionsSection: some View {
        HStack(spacing: 2) {
            if viewModel.state.mode == .captureSelection {
                ToolbarIconButton(
                    systemImage: "pin",
                    isActive: false,
                    isEnabled: true,
                    isAccentAction: false,
                    tooltip: "Pin to Screen (T)"
                ) {
                    viewModel.onPin?()
                }
            }

            ToolbarIconButton(
                systemImage: "square.and.arrow.down",
                isActive: false,
                isEnabled: true,
                isAccentAction: false,
                tooltip: "Save PNG (⌘S)"
            ) {
                viewModel.onSave?()
            }

            ToolbarIconButton(
                systemImage: "doc.on.doc",
                isActive: false,
                isEnabled: true,
                isAccentAction: viewModel.state.mode == .captureSelection,
                tooltip: viewModel.state.mode == .captureSelection ? "Copy (⌘C / Return)" : "Copy (⌘C)"
            ) {
                viewModel.onCopy?()
            }

            if viewModel.state.mode == .pinEditing {
                ToolbarIconButton(
                    systemImage: "checkmark.circle.fill",
                    isActive: false,
                    isEnabled: true,
                    isAccentAction: true,
                    tooltip: "Done (E / Return)"
                ) {
                    viewModel.onFinish?()
                }
            }
        }
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.16))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 2)
    }

    // MARK: - Subcomponents

    private func toolButton(tool: AnnotationTool, symbol: String, tooltip: String) -> some View {
        ToolbarIconButton(
            systemImage: symbol,
            isActive: viewModel.state.activeTool == tool,
            isEnabled: true,
            isAccentAction: false,
            tooltip: tooltip
        ) {
            viewModel.onSelectTool?(tool)
        }
    }

    private func colorSwatchButton(_ color: RGBAColor) -> some View {
        let isSelected = viewModel.state.strokeColor == color
        let swatchColor = Color(red: color.red, green: color.green, blue: color.blue, opacity: color.alpha)

        return Button {
            viewModel.onSelectColor?(color)
        } label: {
            ZStack {
                Circle()
                    .fill(swatchColor)
                    .frame(width: 12, height: 12)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.28), lineWidth: 0.75)
                    )
                if isSelected {
                    Circle()
                        .strokeBorder(Color.accentColor, lineWidth: 1.75)
                        .frame(width: 17, height: 17)
                }
            }
            .frame(width: 18, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func lineWidthButton(width: CGFloat, dotSize: CGFloat, tooltip: String) -> some View {
        let isSelected = abs(viewModel.state.lineWidth - width) < 0.75

        return Button {
            viewModel.onSelectLineWidth?(width)
        } label: {
            Circle()
                .fill(isSelected ? Color.white : Color.primary.opacity(0.85))
                .frame(width: dotSize, height: dotSize)
                .frame(width: 22, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }

    private func redactionStylePill(_ style: RedactionStyle, title: String) -> some View {
        let isSelected = viewModel.state.redactionStyle == style

        return Button {
            viewModel.onSelectRedactionStyle?(style)
        } label: {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ToolbarIconButton: View {
    let systemImage: String
    let isActive: Bool
    let isEnabled: Bool
    let isAccentAction: Bool
    let tooltip: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(foregroundColor)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(backgroundColor)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.35)
        .help(tooltip)
    }

    private var foregroundColor: Color {
        if isActive || isAccentAction {
            return .white
        }
        return .primary
    }

    private var backgroundColor: Color {
        if isActive || isAccentAction {
            return .accentColor
        }
        return .clear
    }
}
