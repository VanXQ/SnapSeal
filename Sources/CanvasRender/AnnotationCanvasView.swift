import AppKit
import CanvasModel
import CoreGraphics
import Foundation
import QuartzCore
import RedactionCore

public enum AnnotationCanvasMode: Sendable, Equatable {
    case captureSelection
    case pinEditing
}

@MainActor
public protocol AnnotationCanvasViewDelegate: AnyObject {
    func annotationCanvas(_ view: AnnotationCanvasView, didUpdateDocument document: CanvasDocument)
    func annotationCanvas(_ view: AnnotationCanvasView, didChangeToolbarState state: AnnotationToolbarState)
    func annotationCanvasDidRequestCopy(_ view: AnnotationCanvasView)
    func annotationCanvasDidRequestSave(_ view: AnnotationCanvasView)
    func annotationCanvasDidRequestPin(_ view: AnnotationCanvasView)
    func annotationCanvasDidRequestFinish(_ view: AnnotationCanvasView)
    func annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView)
    func annotationCanvasDidRequestScrollCapture(_ view: AnnotationCanvasView)
}

@MainActor
public extension AnnotationCanvasViewDelegate {
    func annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView) {}
    func annotationCanvasDidRequestScrollCapture(_ view: AnnotationCanvasView) {}
}

/// Shared interactive vector annotation canvas used in both capture selection editing
/// and in-place pin editing. Maintains a cached composited `CGImage` keyed by rendered
/// `AnnotationItem` snapshots and overlays crisp vector selection chrome and handles.
@MainActor
public final class AnnotationCanvasView: NSView {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let handleHitTolerancePt: CGFloat = 10.0
    private static let itemHitTolerancePt: CGFloat = 8.0
    private static let defaultTextLogicalFontSize: CGFloat = 18.0
    internal static let tileStripHeightPx: Int = 4096

    public typealias RedactionScanner = @Sendable (ImageBackingStore, RedactionConfig) async throws -> [RedactionCandidate]
    public typealias RedactionConfigProvider = @MainActor () -> RedactionConfig
    public typealias FeedbackBeep = @MainActor () -> Void
    internal typealias ImageCompositor = @Sendable (CanvasDocument, ImageBackingStore, RedactionRenderCache?) throws -> ImageBackingStore

    public let backingStore: ImageBackingStore
    public let mode: AnnotationCanvasMode
    public let allowsScrollCapture: Bool
    public weak var delegate: (any AnnotationCanvasViewDelegate)?

    private let redactionConfigProvider: RedactionConfigProvider
    private let redactionScanner: RedactionScanner
    private let feedbackBeep: FeedbackBeep
    private let compositor: ImageCompositor
    private var redactionScanTask: Task<Void, Never>?
    private var activeScanGeneration: UInt64 = 0
    private var isTornDown: Bool = false

    public var redactionScanState: RedactionScanState {
        document.redactionScanState
    }

    public var isScanningRedactions: Bool {
        document.redactionScanState.isPending
    }

    public var didRedactionScanFail: Bool {
        document.redactionScanState.isFailed || document.redactionScanState.isCancelled
    }

    public private(set) var isHighlightingUncoveredCandidates: Bool = false
    public private(set) var highRiskGuardPrompt: HighRiskGuardPrompt?

    private var undoStack: CanvasUndoStack
    private var activeTool: AnnotationTool
    private var activeStyle: AnnotationStyle
    private var textCapsuleBackground: Bool = false
    private var activeRedactionStyle: RedactionStyle

    internal let redactionCache = RedactionRenderCache()
    private let baseImageLayer = CALayer()
    private var baseTileLayers: [CALayer] = []
    private var displayedBaseImage: CGImage?
    private let foregroundView: AnnotationForegroundView
    private var cachedCompositeImage: CGImage?
    private var cachedRenderedItems: [AnnotationItem]?
    internal private(set) var baseCompositeRenderCount: Int = 0
    internal var baseTileLayerCountForTesting: Int { baseTileLayers.count }
    private var interaction: InteractionState = .idle
    private var activeTextSession: InlineTextSession?

    public var document: CanvasDocument {
        undoStack.current
    }

    public var canUndo: Bool {
        undoStack.canUndo
    }

    public var canRedo: Bool {
        undoStack.canRedo
    }

    public var isEditingText: Bool {
        activeTextSession != nil
    }

    public var toolbarState: AnnotationToolbarState {
        let uncovered = document.uncoveredCandidates()
        let uncoveredHigh = uncovered.reduce(0) { $0 + ($1.severity == .high ? 1 : 0) }
        return AnnotationToolbarState(
            activeTool: activeTool,
            selectedPayloadKind: activeTool == .select ? currentSelectedPayloadKind : nil,
            strokeColor: activeStyle.strokeColor,
            lineWidth: activeStyle.lineWidth,
            filled: activeStyle.filled,
            textCapsuleBackground: textCapsuleBackground,
            redactionStyle: activeRedactionStyle,
            canUndo: canUndo,
            canRedo: canRedo,
            mode: mode,
            allowsScrollCapture: allowsScrollCapture,
            isScanningRedactions: isScanningRedactions,
            didRedactionScanFail: didRedactionScanFail,
            uncoveredRedactionCount: uncovered.count,
            uncoveredHighRiskCount: uncoveredHigh,
            isHighlightingUncoveredCandidates: isHighlightingUncoveredCandidates,
            highRiskGuardPrompt: highRiskGuardPrompt
        )
    }

    public convenience init(
        frame: CGRect,
        backingStore: ImageBackingStore,
        document: CanvasDocument,
        mode: AnnotationCanvasMode,
        allowsScrollCapture: Bool = false,
        redactionConfigProvider: @escaping RedactionConfigProvider = { RedactionConfigStore.shared.currentResult().config },
        redactionScanner: @escaping RedactionScanner = { backing, config in
            try await VisionOCRService.scanRedactionCandidates(in: backing, config: config)
        },
        feedbackBeep: @escaping FeedbackBeep = { UIFeedbackRuntime.beep() },
        autoStartRedactionScan: Bool = true
    ) {
        self.init(
            frame: frame,
            backingStore: backingStore,
            document: document,
            mode: mode,
            allowsScrollCapture: allowsScrollCapture,
            redactionConfigProvider: redactionConfigProvider,
            redactionScanner: redactionScanner,
            feedbackBeep: feedbackBeep,
            compositor: { doc, backing, cache in
                try CanvasCompositor.render(document: doc, backingStore: backing, redactionCache: cache)
            },
            autoStartRedactionScan: autoStartRedactionScan
        )
    }

    internal init(
        frame: CGRect,
        backingStore: ImageBackingStore,
        document: CanvasDocument,
        mode: AnnotationCanvasMode,
        allowsScrollCapture: Bool = false,
        redactionConfigProvider: @escaping RedactionConfigProvider = { RedactionConfigStore.shared.currentResult().config },
        redactionScanner: @escaping RedactionScanner = { backing, config in
            try await VisionOCRService.scanRedactionCandidates(in: backing, config: config)
        },
        feedbackBeep: @escaping FeedbackBeep = { UIFeedbackRuntime.beep() },
        compositor: @escaping ImageCompositor,
        autoStartRedactionScan: Bool = true
    ) {
        self.backingStore = backingStore
        self.mode = mode
        self.allowsScrollCapture = allowsScrollCapture
        self.redactionConfigProvider = redactionConfigProvider
        self.redactionScanner = redactionScanner
        self.feedbackBeep = feedbackBeep
        self.compositor = compositor
        self.undoStack = CanvasUndoStack(initial: document)
        self.activeScanGeneration = document.redactionScanState.generation
        self.activeTool = document.items.isEmpty ? .rectangle : .select
        self.activeStyle = AnnotationStyle(strokeColor: .accentRed, lineWidth: 4.0, filled: false)
        self.activeRedactionStyle = redactionConfigProvider().defaultStyle
        self.foregroundView = AnnotationForegroundView(frame: CGRect(origin: .zero, size: frame.size))
        super.init(frame: frame)

        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayerHierarchy()

        if let selectedID = document.selectedItemID,
           let selected = document.items.first(where: { $0.id == selectedID }) {
            syncStyleState(from: selected)
        }

        refreshDisplay()

        let shouldAutoScan: Bool
        switch document.redactionScanState {
        case .unverified, .pending, .cancelled:
            shouldAutoScan = true
        case .failed:
            shouldAutoScan = false
        case .succeeded(let boundID, _):
            shouldAutoScan = (boundID != document.id)
        }
        if autoStartRedactionScan && shouldAutoScan {
            startBackgroundRedactionScan()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override public var acceptsFirstResponder: Bool { true }
    override public var isOpaque: Bool { true }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public func resetCursorRects() {
        super.resetCursorRects()
        let cursor: NSCursor
        switch activeTool {
        case .select:
            cursor = .arrow
        case .text:
            cursor = .iBeam
        default:
            cursor = .crosshair
        }
        addCursorRect(bounds, cursor: cursor)
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseImageLayer.frame = bounds
        layoutBaseTileLayersLocked()
        CATransaction.commit()
        foregroundView.frame = bounds
    }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseImageLayer.frame = bounds
        layoutBaseTileLayersLocked()
        CATransaction.commit()
        foregroundView.frame = bounds
        foregroundView.invalidateForBoundsChange()
        if activeTextSession != nil {
            updateActiveTextEditorGeometryAndStyle()
        }
    }

    private func configureLayerHierarchy() {
        guard let hostLayer = layer else { return }
        hostLayer.isOpaque = true

        baseImageLayer.frame = bounds
        baseImageLayer.isOpaque = true
        baseImageLayer.contentsGravity = .resize
        baseImageLayer.contentsScale = backingStore.scaleFactor
        baseImageLayer.magnificationFilter = .trilinear
        baseImageLayer.minificationFilter = .trilinear
        baseImageLayer.zPosition = -1
        hostLayer.addSublayer(baseImageLayer)

        foregroundView.autoresizingMask = [.width, .height]
        addSubview(foregroundView)
    }

    // MARK: - Public Toolbar & Host Controls

    public func selectTool(_ tool: AnnotationTool) {
        if isEditingText && tool != .text {
            commitActiveTextIfNeeded()
        }
        activeTool = tool
        window?.invalidateCursorRects(for: self)
        notifyToolbarStateChanged()
    }

    public func setColor(_ color: RGBAColor) {
        activeStyle.strokeColor = color
        if isEditingText {
            updateActiveTextEditorGeometryAndStyle()
            notifyToolbarStateChanged()
            return
        }
        mutateSelectedItem { item in
            guard item.style.strokeColor != color else { return false }
            item.style.strokeColor = color
            return true
        }
    }

    public func setLineWidth(_ width: CGFloat) {
        activeStyle.lineWidth = width
        let clampedWidth = activeStyle.lineWidth
        let scaleFactor = max(1.0, document.baseScaleFactor)

        if isEditingText {
            notifyToolbarStateChanged()
            return
        }

        mutateSelectedItem { item in
            var changed = false
            if item.style.lineWidth != clampedWidth {
                item.style.lineWidth = clampedWidth
                changed = true
            }
            if case .highlighter(let points, let currentWidth) = item.payload {
                let targetWidth = highlighterStrokeWidthPx(scaleFactor: scaleFactor)
                if currentWidth != targetWidth {
                    item.payload = .highlighter(points: points, width: targetWidth)
                    changed = true
                }
            }
            return changed
        }
    }

    public func toggleFilled() {
        if isEditingText {
            activeStyle.filled.toggle()
            notifyToolbarStateChanged()
            return
        }

        if let selectedID = document.selectedItemID,
           let index = document.items.firstIndex(where: { $0.id == selectedID }),
           isFillable(document.items[index].payload) {
            var next = document
            let newFilled = !next.items[index].style.filled
            next.items[index].style.filled = newFilled
            activeStyle.filled = newFilled
            commitDocument(next)
            return
        }

        activeStyle.filled.toggle()
        notifyToolbarStateChanged()
    }

    public func toggleTextCapsule() {
        if isEditingText {
            textCapsuleBackground.toggle()
            updateActiveTextEditorGeometryAndStyle()
            notifyToolbarStateChanged()
            return
        }

        if let selectedID = document.selectedItemID,
           let index = document.items.firstIndex(where: { $0.id == selectedID }),
           case .text(let origin, let content, let fontSize, let capsuleBackground) = document.items[index].payload {
            var next = document
            let newCapsule = !capsuleBackground
            textCapsuleBackground = newCapsule
            next.items[index].payload = .text(
                origin: origin,
                content: content,
                fontSize: fontSize,
                capsuleBackground: newCapsule
            )
            commitDocument(next)
            return
        }

        textCapsuleBackground.toggle()
        notifyToolbarStateChanged()
    }

    public func setRedactionStyle(_ style: RedactionStyle) {
        activeRedactionStyle = style
        if isEditingText {
            notifyToolbarStateChanged()
            return
        }

        if let selectedID = document.selectedItemID,
           let index = document.items.firstIndex(where: { $0.id == selectedID }),
           case .redaction(let rect, let currentStyle, let source, let severity) = document.items[index].payload {
            if currentStyle != style {
                var next = document
                next.items[index].payload = .redaction(
                    rect: rect,
                    style: style,
                    source: source,
                    severity: severity
                )
                commitDocument(next)
                return
            }
        }

        notifyToolbarStateChanged()
    }

    public func undo() {
        commitActiveTextIfNeeded()
        interaction = .idle
        guard undoStack.undo() != nil else { return }
        highRiskGuardPrompt = nil
        if isHighlightingUncoveredCandidates && document.uncoveredCandidates().isEmpty {
            isHighlightingUncoveredCandidates = false
        }
        if let selectedID = document.selectedItemID,
           let selected = document.items.first(where: { $0.id == selectedID }) {
            syncStyleState(from: selected)
        }
        refreshDisplay()
        notifyDocumentAndToolbarChanged()
    }

    public func redo() {
        commitActiveTextIfNeeded()
        interaction = .idle
        guard undoStack.redo() != nil else { return }
        highRiskGuardPrompt = nil
        if isHighlightingUncoveredCandidates && document.uncoveredCandidates().isEmpty {
            isHighlightingUncoveredCandidates = false
        }
        if let selectedID = document.selectedItemID,
           let selected = document.items.first(where: { $0.id == selectedID }) {
            syncStyleState(from: selected)
        }
        refreshDisplay()
        notifyDocumentAndToolbarChanged()
    }

    // MARK: - Smart Redaction & High-Risk Copy/Save Guard

    public func startBackgroundRedactionScan() {
        guard !isTornDown else { return }
        redactionScanTask?.cancel()
        activeScanGeneration = max(activeScanGeneration, document.redactionScanState.generation) &+ 1
        let generation = activeScanGeneration
        let documentID = document.id
        let backing = backingStore
        let config = redactionConfigProvider()
        let scanner = redactionScanner

        undoStack.updateRedactionScanState(.pending(documentID: documentID, generation: generation))
        if let existingPrompt = highRiskGuardPrompt {
            highRiskGuardPrompt = HighRiskGuardPrompt(
                uncoveredHighRiskCount: document.uncoveredHighRiskCandidates().count,
                pendingAction: existingPrompt.pendingAction,
                reason: .scanPending
            )
            isHighlightingUncoveredCandidates = false
        }
        notifyDocumentAndToolbarChanged()

        redactionScanTask = Task { @MainActor [weak self] in
            do {
                let candidates = try await scanner(backing, config)
                guard let self,
                      !self.isTornDown,
                      !Task.isCancelled,
                      self.activeScanGeneration == generation,
                      self.document.id == documentID else {
                    return
                }
                self.redactionScanTask = nil
                self.undoStack.updateRedactionCandidates(
                    candidates,
                    scanState: .succeeded(documentID: documentID, generation: generation)
                )
                if let prompt = self.highRiskGuardPrompt, !prompt.reason.allowsProceedWithoutRedacting {
                    self.highRiskGuardPrompt = nil
                }
                if self.isHighlightingUncoveredCandidates, self.document.uncoveredCandidates().isEmpty {
                    self.isHighlightingUncoveredCandidates = false
                }
                if self.isHighlightingUncoveredCandidates {
                    self.refreshDisplay()
                }
                self.notifyDocumentAndToolbarChanged()
            } catch is CancellationError {
                guard let self,
                      !self.isTornDown,
                      self.activeScanGeneration == generation,
                      self.document.id == documentID else {
                    return
                }
                self.redactionScanTask = nil
                self.undoStack.updateRedactionScanState(.cancelled(documentID: documentID, generation: generation))
                if let prompt = self.highRiskGuardPrompt, !prompt.reason.allowsProceedWithoutRedacting {
                    self.highRiskGuardPrompt = HighRiskGuardPrompt(
                        uncoveredHighRiskCount: self.document.uncoveredHighRiskCandidates().count,
                        pendingAction: prompt.pendingAction,
                        reason: .scanCancelled
                    )
                }
                self.notifyDocumentAndToolbarChanged()
            } catch {
                guard let self,
                      !self.isTornDown,
                      self.activeScanGeneration == generation,
                      self.document.id == documentID else {
                    return
                }
                self.redactionScanTask = nil
                self.undoStack.updateRedactionScanState(
                    .failed(documentID: documentID, generation: generation, reason: error.localizedDescription)
                )
                if let prompt = self.highRiskGuardPrompt {
                    self.highRiskGuardPrompt = HighRiskGuardPrompt(
                        uncoveredHighRiskCount: self.document.uncoveredHighRiskCandidates().count,
                        pendingAction: prompt.pendingAction,
                        reason: .scanFailed
                    )
                    self.isHighlightingUncoveredCandidates = false
                }
                self.notifyDocumentAndToolbarChanged()
            }
        }
    }

    public func cancelBackgroundRedactionScan() {
        guard !isTornDown else { return }
        let wasPending = document.redactionScanState.isPending || redactionScanTask != nil
        redactionScanTask?.cancel()
        redactionScanTask = nil
        guard wasPending else { return }
        undoStack.updateRedactionScanState(
            .cancelled(documentID: document.id, generation: activeScanGeneration)
        )
        if let prompt = highRiskGuardPrompt, !prompt.reason.allowsProceedWithoutRedacting {
            highRiskGuardPrompt = HighRiskGuardPrompt(
                uncoveredHighRiskCount: document.uncoveredHighRiskCandidates().count,
                pendingAction: prompt.pendingAction,
                reason: .scanCancelled
            )
        }
        notifyDocumentAndToolbarChanged()
    }

    public func handleSmartRedactShortcut() {
        if !document.redactionScanState.isVerifiedSucceeded(
            forDocumentID: document.id,
            generation: activeScanGeneration
        ) {
            if !isScanningRedactions {
                startBackgroundRedactionScan()
            }
            return
        }
        let uncovered = document.uncoveredCandidates()
        if uncovered.isEmpty {
            if isHighlightingUncoveredCandidates {
                isHighlightingUncoveredCandidates = false
                refreshDisplay()
                notifyToolbarStateChanged()
            }
            return
        }

        let hasAutoRedaction = document.items.contains { item in
            if case .redaction(_, _, .auto, _) = item.payload {
                return true
            }
            return false
        }

        if !hasAutoRedaction || highRiskGuardPrompt != nil {
            _ = applySmartRedaction(forceApply: true)
        } else {
            isHighlightingUncoveredCandidates.toggle()
            refreshDisplay()
            notifyToolbarStateChanged()
        }
    }

    @discardableResult
    public func applySmartRedaction(forceApply: Bool = true) -> Int {
        commitActiveTextIfNeeded()
        var next = document
        let added = next.applyRedactionCandidates(style: activeRedactionStyle)
        if added > 0 {
            highRiskGuardPrompt = nil
            isHighlightingUncoveredCandidates = false
            commitDocument(next)
            return added
        }
        if !forceApply, isHighlightingUncoveredCandidates {
            isHighlightingUncoveredCandidates = false
            refreshDisplay()
            notifyToolbarStateChanged()
        }
        return 0
    }

    public func requestGuardedCopy() {
        requestGuardedExport(action: .copy)
    }

    public func requestGuardedSave() {
        requestGuardedExport(action: .save)
    }

    public func confirmRedactAndProceed() {
        guard let prompt = highRiskGuardPrompt else { return }
        commitActiveTextIfNeeded()

        switch prompt.reason {
        case .scanPending:
            // Scan still running — refuse export until the current generation finishes.
            feedbackBeep()
            return

        case .scanFailed, .scanCancelled, .scanUnverified:
            startBackgroundRedactionScan()
            refreshDisplay()
            return

        case .uncoveredSecrets:
            highRiskGuardPrompt = nil
            isHighlightingUncoveredCandidates = false
            var next = document
            let added = next.applyRedactionCandidates(style: activeRedactionStyle)
            if added > 0 {
                commitDocument(next)
            } else {
                refreshDisplay()
                notifyToolbarStateChanged()
            }
            dispatchExport(prompt.pendingAction, allowConfirmedUncoveredSecrets: false)
        }
    }

    public func confirmProceedWithoutRedacting() {
        guard let prompt = highRiskGuardPrompt else { return }
        commitActiveTextIfNeeded()

        // Fail-closed: never permit Shift+Return bypass for pending/failed/cancelled/unverified scans.
        guard prompt.reason.allowsProceedWithoutRedacting,
              document.redactionScanState.isVerifiedSucceeded(
                forDocumentID: document.id,
                generation: activeScanGeneration
              ) else {
            feedbackBeep()
            return
        }

        highRiskGuardPrompt = nil
        isHighlightingUncoveredCandidates = false
        refreshDisplay()
        notifyToolbarStateChanged()
        dispatchExport(prompt.pendingAction, allowConfirmedUncoveredSecrets: true)
    }

    public func cancelHighRiskGuard() {
        guard highRiskGuardPrompt != nil else { return }
        highRiskGuardPrompt = nil
        isHighlightingUncoveredCandidates = false
        refreshDisplay()
        notifyToolbarStateChanged()
    }

    private func requestGuardedExport(action: HighRiskExportAction) {
        commitActiveTextIfNeeded()
        let config = redactionConfigProvider()
        let decision = document.evaluateRedactionExportGuard(
            guardEnabled: config.enableHighRiskCopyGuard,
            expectedGeneration: activeScanGeneration
        )
        if case .block(let blockReason) = decision {
            let guardReason: HighRiskGuardReason
            let highlightCandidates: Bool
            switch blockReason {
            case .uncoveredHighRisk(let count):
                guardReason = .uncoveredSecrets(count: count)
                highlightCandidates = true
            case .scanPending:
                guardReason = .scanPending
                highlightCandidates = false
            case .scanFailed:
                guardReason = .scanFailed
                highlightCandidates = false
            case .scanCancelled:
                guardReason = .scanCancelled
                highlightCandidates = false
            case .scanUnverified:
                guardReason = .scanUnverified
                highlightCandidates = false
            }
            highRiskGuardPrompt = HighRiskGuardPrompt(
                uncoveredHighRiskCount: document.uncoveredHighRiskCandidates().count,
                pendingAction: action,
                reason: guardReason
            )
            isHighlightingUncoveredCandidates = highlightCandidates
            refreshDisplay()
            notifyToolbarStateChanged()
            return
        }

        let hadPrompt = highRiskGuardPrompt != nil
        highRiskGuardPrompt = nil
        if hadPrompt {
            refreshDisplay()
            notifyToolbarStateChanged()
        }
        dispatchExport(action, allowConfirmedUncoveredSecrets: false)
    }

    private func dispatchExport(
        _ action: HighRiskExportAction,
        allowConfirmedUncoveredSecrets: Bool
    ) {
        // Final fail-closed dispatch lock: only allow verified current-generation `.succeeded`
        // documents (or guard-disabled configs) to reach copy/save delegates.
        let config = redactionConfigProvider()
        let decision = document.evaluateRedactionExportGuard(
            guardEnabled: config.enableHighRiskCopyGuard,
            expectedGeneration: activeScanGeneration
        )
        switch decision {
        case .allow:
            break
        case .block(.uncoveredHighRisk) where allowConfirmedUncoveredSecrets:
            guard document.redactionScanState.isVerifiedSucceeded(
                forDocumentID: document.id,
                generation: activeScanGeneration
            ) else {
                return
            }
        case .block:
            return
        }

        switch action {
        case .copy:
            delegate?.annotationCanvasDidRequestCopy(self)
        case .save:
            delegate?.annotationCanvasDidRequestSave(self)
        }
    }

    public func deleteSelectedItem() {
        commitActiveTextIfNeeded()
        interaction = .idle
        guard let selectedID = document.selectedItemID else { return }
        var next = document
        next.removeItem(id: selectedID)
        commitDocument(next)
    }

    public func commitActiveTextIfNeeded() {
        guard let session = activeTextSession else { return }
        let rawText = session.textView.string
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        // When placing a brand-new text item near the right/bottom edge, `updateActiveTextEditorGeometryAndStyle`
        // clamps `textView.frame` inside `bounds` so the user sees it cleanly. Commit using that clamped top-left
        // origin so the rendered text does not jump off-edge on Return.
        var committedOriginPixel = session.originPixel
        if session.editingItemID == nil,
           bounds.width > 0,
           bounds.height > 0,
           session.textView.frame.width > 0,
           session.textView.frame.height > 0 {
            let viewport = ViewportTransform(imagePixelSize: backingStore.pixelSize, viewBounds: bounds)
            let rawTopLeftView = viewport.pixelPointToViewPoint(session.originPixel)
            let clampedTopLeftView = CGPoint(
                x: session.textView.frame.minX,
                y: session.textView.frame.maxY
            )
            if abs(clampedTopLeftView.x - rawTopLeftView.x) > 0.5
                || abs(clampedTopLeftView.y - rawTopLeftView.y) > 0.5 {
                committedOriginPixel = viewport.viewPointToPixelPoint(clampedTopLeftView)
            }
        }

        teardownTextSession(restoreFirstResponder: true)

        if let editingID = session.editingItemID {
            var next = document
            if trimmed.isEmpty {
                next.removeItem(id: editingID)
            } else if let idx = next.items.firstIndex(where: { $0.id == editingID }) {
                next.items[idx].payload = .text(
                    origin: session.originPixel,
                    content: rawText,
                    fontSize: session.fontSizePx,
                    capsuleBackground: textCapsuleBackground
                )
                next.items[idx].style = activeStyle
                next.selectedItemID = editingID
            }
            if next != document {
                commitDocument(next)
            } else {
                refreshDisplay()
            }
        } else if !trimmed.isEmpty {
            let newItem = AnnotationItem(
                payload: .text(
                    origin: committedOriginPixel,
                    content: rawText,
                    fontSize: session.fontSizePx,
                    capsuleBackground: textCapsuleBackground
                ),
                style: activeStyle
            )
            var next = document
            next.items.append(newItem)
            next.selectedItemID = newItem.id
            commitDocument(next)
        } else {
            refreshDisplay()
        }
    }

    @discardableResult
    public func cancelActiveTextIfNeeded() -> Bool {
        guard activeTextSession != nil else { return false }
        teardownTextSession(restoreFirstResponder: true)
        refreshDisplay()
        return true
    }

    public func compositedBackingStore() throws -> ImageBackingStore {
        commitActiveTextIfNeeded()
        return try compositor(document, backingStore, redactionCache)
    }

    public func teardown() {
        isTornDown = true
        redactionScanTask?.cancel()
        redactionScanTask = nil
        highRiskGuardPrompt = nil
        isHighlightingUncoveredCandidates = false
        teardownTextSession(restoreFirstResponder: false)
        interaction = .idle
        redactionCache.clear()
        cachedCompositeImage = nil
        cachedRenderedItems = nil
        displayedBaseImage = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseImageLayer.contents = nil
        for tile in baseTileLayers {
            tile.contents = nil
            tile.removeFromSuperlayer()
        }
        baseTileLayers.removeAll()
        CATransaction.commit()
        foregroundView.update(state: .empty)
        delegate = nil
    }

    // MARK: - Layered 120Hz Rendering & Composite Cache

    /// Determines whether an actively created or dragged item can be rendered directly on
    /// the lightweight transparent foreground overlay without re-compositing the base image.
    internal nonisolated static func canUseFastForegroundOverlay(
        activeItem: AnnotationItem,
        inDocumentItems items: [AnnotationItem],
        isNewDraft: Bool,
        scaleFactor: CGFloat
    ) -> Bool {
        guard isFastOverlayEligiblePayload(activeItem.payload) else {
            return false
        }

        // Pass 5 (loupe) magnifies Pass 4 items underneath it, so any loupe requires full compositing.
        for item in items {
            if case .loupe = item.payload {
                return false
            }
        }

        if isNewDraft {
            return true
        }

        guard let activeIndex = items.firstIndex(where: { $0.id == activeItem.id }) else {
            return false
        }

        let safeScale = max(1.0, scaleFactor.isFinite ? scaleFactor : 1.0)
        let activeRect = expandedPass4PixelBounds(for: activeItem, scaleFactor: safeScale)

        let upperSlice = items[(activeIndex + 1)...]
        for upper in upperSlice where isFastOverlayEligiblePayload(upper.payload) {
            let upperRect = expandedPass4PixelBounds(for: upper, scaleFactor: safeScale)
            if activeRect.intersects(upperRect) {
                return false
            }
        }

        return true
    }

    private nonisolated static func isFastOverlayEligiblePayload(_ payload: AnnotationPayload) -> Bool {
        switch payload {
        case .rectangle, .ellipse, .arrow, .stepBadge, .text:
            return true
        case .redaction, .highlighter, .spotlight, .loupe:
            return false
        }
    }

    private nonisolated static func expandedPass4PixelBounds(
        for item: AnnotationItem,
        scaleFactor: CGFloat
    ) -> CGRect {
        let base = CanvasHitTesting.boundingPixelRect(of: item, scaleFactor: scaleFactor)
        let strokePx = max(1.0, item.style.lineWidth.isFinite ? item.style.lineWidth : 4.0) * scaleFactor
        let margin = max(strokePx * 3.5, 16.0 * scaleFactor)
        return base.insetBy(dx: -margin, dy: -margin)
    }

    private func refreshDisplay() {
        var baseDocItems = document.items
        if let editingID = activeTextSession?.editingItemID {
            baseDocItems.removeAll { $0.id == editingID }
        }

        let baseItems: [AnnotationItem]
        let overlayItem: AnnotationItem?
        let chromeItem: AnnotationItem?

        switch interaction {
        case .idle:
            baseItems = baseDocItems
            overlayItem = nil
            chromeItem = activeSelectedItemForChrome(from: baseDocItems)

        case .creatingDraft(_, _, let draftItem):
            if Self.canUseFastForegroundOverlay(
                activeItem: draftItem,
                inDocumentItems: baseDocItems,
                isNewDraft: true,
                scaleFactor: document.baseScaleFactor
            ) {
                baseItems = baseDocItems
                overlayItem = draftItem
            } else {
                baseItems = baseDocItems + [draftItem]
                overlayItem = nil
            }
            chromeItem = nil

        case .draggingItem(let itemID, _, _, let currentItem, let moved),
             .draggingHandle(let itemID, _, _, let currentItem, let moved):
            if !moved {
                // Unmoved click: keep base layer intact with zero recomposite.
                baseItems = baseDocItems
                overlayItem = nil
                chromeItem = activeSelectedItemForChrome(from: baseDocItems)
            } else if Self.canUseFastForegroundOverlay(
                activeItem: currentItem,
                inDocumentItems: baseDocItems,
                isNewDraft: false,
                scaleFactor: document.baseScaleFactor
            ) {
                baseItems = baseDocItems.filter { $0.id != itemID }
                overlayItem = currentItem
                chromeItem = (document.selectedItemID == itemID)
                    ? currentItem
                    : activeSelectedItemForChrome(from: baseDocItems)
            } else {
                var replaced = baseDocItems
                if let idx = replaced.firstIndex(where: { $0.id == itemID }) {
                    replaced[idx] = currentItem
                }
                baseItems = replaced
                overlayItem = nil
                chromeItem = activeSelectedItemForChrome(from: replaced)
            }
        }

        let isTransientRedactionDrag: Bool
        switch interaction {
        case .creatingDraft(_, _, let draftItem):
            if case .redaction = draftItem.payload {
                isTransientRedactionDrag = true
            } else {
                isTransientRedactionDrag = false
            }
        case .draggingItem(_, _, _, let currentItem, let moved),
             .draggingHandle(_, _, _, let currentItem, let moved):
            if moved, case .redaction = currentItem.payload {
                isTransientRedactionDrag = true
            } else {
                isTransientRedactionDrag = false
            }
        case .idle:
            isTransientRedactionDrag = false
        }

        let compositeImage = resolveCompositeImage(
            for: baseItems,
            readOnlyRedactionCache: isTransientRedactionDrag
        )
        updateBaseImagePresentation(compositeImage)

        let highlightedCandidates = isHighlightingUncoveredCandidates ? document.uncoveredCandidates() : []
        let foregroundState = ForegroundRenderState(
            imagePixelSize: backingStore.pixelSize,
            scaleFactor: max(1.0, document.baseScaleFactor),
            overlayItem: overlayItem,
            chromeItem: chromeItem,
            uncoveredCandidates: highlightedCandidates
        )
        foregroundView.update(state: foregroundState)
    }

    private func updateBaseImagePresentation(_ image: CGImage?) {
        guard displayedBaseImage !== image else {
            return
        }
        displayedBaseImage = image

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        guard let image else {
            for tile in baseTileLayers {
                tile.contents = nil
                tile.removeFromSuperlayer()
            }
            baseTileLayers.removeAll()
            baseImageLayer.contents = nil
            baseImageLayer.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1.0).cgColor
            CATransaction.commit()
            return
        }

        baseImageLayer.backgroundColor = nil

        if image.height <= Self.tileStripHeightPx {
            if !baseTileLayers.isEmpty {
                for tile in baseTileLayers {
                    tile.contents = nil
                    tile.removeFromSuperlayer()
                }
                baseTileLayers.removeAll()
            }
            baseImageLayer.contents = image
            CATransaction.commit()
            return
        }

        // Split tall scrolling images into vertical <= 4096 px GPU tile strips so CoreAnimation
        // uploads compact textures and stays responsive at 120 Hz.
        baseImageLayer.contents = nil
        let stripHeight = Self.tileStripHeightPx
        let stripCount = (image.height + stripHeight - 1) / stripHeight

        while baseTileLayers.count < stripCount {
            let tile = CALayer()
            tile.isOpaque = true
            tile.contentsGravity = .resize
            tile.contentsScale = backingStore.scaleFactor
            tile.magnificationFilter = .trilinear
            tile.minificationFilter = .trilinear
            baseImageLayer.addSublayer(tile)
            baseTileLayers.append(tile)
        }
        while baseTileLayers.count > stripCount {
            let extra = baseTileLayers.removeLast()
            extra.contents = nil
            extra.removeFromSuperlayer()
        }

        for idx in 0..<stripCount {
            let yPx = idx * stripHeight
            let hPx = min(stripHeight, image.height - yPx)
            let cropRect = CGRect(x: 0, y: yPx, width: image.width, height: hPx)
            baseTileLayers[idx].contents = image.cropping(to: cropRect)
        }

        layoutBaseTileLayersLocked()
        CATransaction.commit()
    }

    private func layoutBaseTileLayersLocked() {
        guard !baseTileLayers.isEmpty,
              let image = displayedBaseImage,
              image.height > 0,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }
        let stripHeight = Self.tileStripHeightPx
        let scaleY = bounds.height / CGFloat(image.height)
        for (idx, tile) in baseTileLayers.enumerated() {
            let yPx = idx * stripHeight
            let hPx = min(stripHeight, image.height - yPx)
            let tileViewH = CGFloat(hPx) * scaleY
            let tileViewY = bounds.height - CGFloat(yPx + hPx) * scaleY
            tile.frame = CGRect(x: 0, y: tileViewY, width: bounds.width, height: tileViewH)
        }
    }

    private func resolveCompositeImage(
        for items: [AnnotationItem],
        readOnlyRedactionCache: Bool = false
    ) -> CGImage? {
        if items.isEmpty {
            cachedCompositeImage = nil
            cachedRenderedItems = []
            return backingStore.cgImage
        }

        if let cached = cachedCompositeImage, cachedRenderedItems == items {
            return cached
        }

        let transientDocument = CanvasDocument(
            id: document.id,
            baseImageSize: document.baseImageSize,
            baseScaleFactor: document.baseScaleFactor,
            items: items
        )
        baseCompositeRenderCount += 1
        do {
            let rendered: ImageBackingStore
            if readOnlyRedactionCache {
                rendered = try redactionCache.performReadOnly {
                    try compositor(transientDocument, backingStore, redactionCache)
                }
            } else {
                rendered = try compositor(transientDocument, backingStore, redactionCache)
            }
            cachedCompositeImage = rendered.cgImage
            cachedRenderedItems = items
            return rendered.cgImage
        } catch {
            // Fail closed: never expose raw unredacted backing pixels on compositing failure.
            cachedCompositeImage = nil
            cachedRenderedItems = nil
            return nil
        }
    }

    private func activeSelectedItemForChrome(from renderItems: [AnnotationItem]) -> AnnotationItem? {
        guard let selectedID = document.selectedItemID else { return nil }
        if activeTextSession?.editingItemID == selectedID {
            return nil
        }
        return renderItems.first { $0.id == selectedID }
    }

    // MARK: - Pointer Interaction

    override public func mouseDown(with event: NSEvent) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        let wasEditingText = isEditingText
        commitActiveTextIfNeeded()
        window?.makeFirstResponder(self)
        if wasEditingText {
            return
        }

        let viewPoint = convert(event.locationInWindow, from: nil)
        let viewport = currentViewport()
        let pixelPoint = clampToImage(viewport.viewPointToPixelPoint(viewPoint))
        let avgScale = max(1.0, viewport.averagePixelsPerViewPoint)
        let scaleFactor = max(1.0, document.baseScaleFactor)

        // Allow grabbing any visible handle on the currently selected item immediately
        // (e.g., bending a newly drawn arrow via its midpoint handle without switching tools).
        if let (itemID, handle) = CanvasHitTesting.hitTestHandle(
            in: document,
            atPixelPoint: pixelPoint,
            tolerancePx: Self.handleHitTolerancePt * avgScale
        ), let item = document.items.first(where: { $0.id == itemID }) {
            interaction = .draggingHandle(
                itemID: itemID,
                handle: handle,
                originalItem: item,
                currentItem: item,
                moved: false
            )
            return
        }

        switch activeTool {
        case .select:
            handleSelectMouseDown(
                at: pixelPoint,
                clickCount: event.clickCount,
                tolerancePx: Self.itemHitTolerancePt * avgScale
            )

        case .rectangle:
            let rect = CGRect(origin: pixelPoint, size: .zero)
            let draft = AnnotationItem(
                payload: .rectangle(rect: rect, cornerRadius: 0),
                style: activeStyle
            )
            beginDraft(tool: .rectangle, anchorPixel: pixelPoint, draft: draft)

        case .ellipse:
            let rect = CGRect(origin: pixelPoint, size: .zero)
            let draft = AnnotationItem(
                payload: .ellipse(rect: rect),
                style: activeStyle
            )
            beginDraft(tool: .ellipse, anchorPixel: pixelPoint, draft: draft)

        case .spotlight:
            let rect = CGRect(origin: pixelPoint, size: .zero)
            let draft = AnnotationItem(
                payload: .spotlight(rect: rect, dimOpacity: 0.6),
                style: activeStyle
            )
            beginDraft(tool: .spotlight, anchorPixel: pixelPoint, draft: draft)

        case .redaction:
            let rect = CGRect(origin: pixelPoint, size: .zero)
            let draft = AnnotationItem(
                payload: .redaction(
                    rect: rect,
                    style: activeRedactionStyle,
                    source: .manual,
                    severity: .user
                ),
                style: activeStyle
            )
            beginDraft(tool: .redaction, anchorPixel: pixelPoint, draft: draft)

        case .arrow:
            let draft = AnnotationItem(
                payload: .arrow(start: pixelPoint, control: nil, end: pixelPoint),
                style: activeStyle
            )
            beginDraft(tool: .arrow, anchorPixel: pixelPoint, draft: draft)

        case .stepBadge:
            let number = document.nextStepBadgeNumber()
            let draft = AnnotationItem(
                payload: .stepBadge(center: pixelPoint, tail: nil, number: number),
                style: activeStyle
            )
            beginDraft(tool: .stepBadge, anchorPixel: pixelPoint, draft: draft)

        case .highlighter:
            let widthPx = highlighterStrokeWidthPx(scaleFactor: scaleFactor)
            let draft = AnnotationItem(
                payload: .highlighter(points: [pixelPoint], width: widthPx),
                style: activeStyle
            )
            beginDraft(tool: .highlighter, anchorPixel: pixelPoint, draft: draft)

        case .text:
            beginNewTextSession(atPixelPoint: pixelPoint)

        case .loupe:
            let defaultRadius = 64.0 * scaleFactor
            let draft = AnnotationItem(
                payload: .loupe(
                    sourceCenter: pixelPoint,
                    displayCenter: pixelPoint,
                    radius: defaultRadius,
                    magnification: 2.0
                ),
                style: activeStyle
            )
            beginDraft(tool: .loupe, anchorPixel: pixelPoint, draft: draft)
        }
    }

    override public func mouseDragged(with event: NSEvent) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        let viewPoint = convert(event.locationInWindow, from: nil)
        let viewport = currentViewport()
        let pixelPoint = clampToImage(viewport.viewPointToPixelPoint(viewPoint))

        switch interaction {
        case .idle:
            return

        case .draggingItem(let itemID, let startPixel, let originalItem, _, let wasMoved):
            let delta = CGPoint(x: pixelPoint.x - startPixel.x, y: pixelPoint.y - startPixel.y)
            let moved = wasMoved || hypot(delta.x, delta.y) >= 1.0
            let updated = CanvasHitTesting.translate(originalItem, by: delta)
            interaction = .draggingItem(
                itemID: itemID,
                startPixel: startPixel,
                originalItem: originalItem,
                currentItem: updated,
                moved: moved
            )
            refreshDisplay()

        case .draggingHandle(let itemID, let handle, let originalItem, _, let wasMoved):
            let updated = CanvasHitTesting.applyHandleDrag(
                originalItem,
                handle: handle,
                to: pixelPoint,
                imageBounds: backingStore.pixelSize
            )
            let moved = wasMoved || updated != originalItem
            interaction = .draggingHandle(
                itemID: itemID,
                handle: handle,
                originalItem: originalItem,
                currentItem: updated,
                moved: moved
            )
            refreshDisplay()

        case .creatingDraft(let tool, let anchorPixel, var draft):
            updateDraft(
                &draft,
                tool: tool,
                anchorPixel: anchorPixel,
                currentPixel: pixelPoint,
                shiftPressed: event.modifierFlags.contains(.shift)
            )
            interaction = .creatingDraft(tool: tool, anchorPixel: anchorPixel, draftItem: draft)
            refreshDisplay()
        }
    }

    override public func mouseUp(with event: NSEvent) {
        guard bounds.width > 0, bounds.height > 0 else {
            interaction = .idle
            return
        }

        let viewPoint = convert(event.locationInWindow, from: nil)
        let viewport = currentViewport()
        let pixelPoint = clampToImage(viewport.viewPointToPixelPoint(viewPoint))

        let finishedInteraction = interaction
        interaction = .idle

        switch finishedInteraction {
        case .idle:
            return

        case .draggingItem(let itemID, _, let originalItem, let currentItem, let moved):
            guard moved, currentItem != originalItem,
                  let idx = document.items.firstIndex(where: { $0.id == itemID }) else {
                refreshDisplay()
                return
            }
            var next = document
            next.items[idx] = currentItem
            next.selectedItemID = itemID
            commitDocument(next)

        case .draggingHandle(let itemID, _, let originalItem, let currentItem, let moved):
            guard moved, currentItem != originalItem,
                  let idx = document.items.firstIndex(where: { $0.id == itemID }) else {
                refreshDisplay()
                return
            }
            var next = document
            next.items[idx] = currentItem
            next.selectedItemID = itemID
            commitDocument(next)

        case .creatingDraft(let tool, let anchorPixel, var draft):
            updateDraft(
                &draft,
                tool: tool,
                anchorPixel: anchorPixel,
                currentPixel: pixelPoint,
                shiftPressed: event.modifierFlags.contains(.shift)
            )
            commitDraftIfValid(draft, tool: tool, anchorPixel: anchorPixel)
        }
    }

    // MARK: - Keyboard Shortcuts

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isEditingText,
              window?.isKeyWindow == true,
              window?.firstResponder === self,
              event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }

        let modifiers = event.modifierFlags.intersection(Self.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()

        if modifiers == .command {
            switch key {
            case "z":
                undo()
                return true
            case "c":
                requestGuardedCopy()
                return true
            case "s":
                requestGuardedSave()
                return true
            default:
                break
            }
        } else if modifiers == [.command, .shift], key == "z" {
            redo()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    override public func cancelOperation(_ sender: Any?) {
        if highRiskGuardPrompt != nil {
            cancelHighRiskGuard()
            return
        }
        if cancelActiveTextIfNeeded() {
            return
        }
        delegate?.annotationCanvasDidRequestFinish(self)
    }

    override public func keyDown(with event: NSEvent) {
        if handleKeyEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    @discardableResult
    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        if isEditingText {
            return false
        }

        let modifiers = event.modifierFlags.intersection(Self.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()

        if highRiskGuardPrompt != nil {
            switch event.keyCode {
            case 53: // Esc
                cancelHighRiskGuard()
                return true
            case 36 where modifiers.isEmpty, 76 where modifiers.isEmpty: // Return / keypad Enter
                confirmRedactAndProceed()
                return true
            case 36 where modifiers == .shift, 76 where modifiers == .shift: // ⇧Return / ⇧Enter
                confirmProceedWithoutRedacting()
                return true
            default:
                break
            }
        }

        switch event.keyCode {
        case 53: // Esc
            if cancelActiveTextIfNeeded() {
                return true
            }
            delegate?.annotationCanvasDidRequestFinish(self)
            return true

        case 51 where modifiers.isEmpty, 117 where modifiers.isEmpty: // Delete / Forward Delete
            deleteSelectedItem()
            return true

        case 36 where modifiers.isEmpty, 76 where modifiers.isEmpty: // Return / keypad Enter
            switch mode {
            case .pinEditing:
                commitActiveTextIfNeeded()
                delegate?.annotationCanvasDidRequestFinish(self)
            case .captureSelection:
                requestGuardedCopy()
            }
            return true

        default:
            break
        }

        if modifiers == .command {
            switch key {
            case "z":
                undo()
                return true
            case "c":
                requestGuardedCopy()
                return true
            case "s":
                requestGuardedSave()
                return true
            default:
                return false
            }
        }

        if modifiers == [.command, .shift], key == "z" {
            redo()
            return true
        }

        if modifiers.isEmpty, let key, key.count == 1 {
            if let digit = Int(key), (1...9).contains(digit),
               let tool = AnnotationTool.fromShortcutDigit(digit, currentTool: activeTool) {
                selectTool(tool)
                return true
            }
            if key == "r" {
                handleSmartRedactShortcut()
                return true
            }
            if key == "o" {
                commitActiveTextIfNeeded()
                delegate?.annotationCanvasDidRequestOCR(self)
                return true
            }
            if key == "t", mode == .captureSelection {
                commitActiveTextIfNeeded()
                delegate?.annotationCanvasDidRequestPin(self)
                return true
            }
            if key == "l", mode == .captureSelection, allowsScrollCapture {
                commitActiveTextIfNeeded()
                delegate?.annotationCanvasDidRequestScrollCapture(self)
                return true
            }
            if key == "e", mode == .pinEditing {
                commitActiveTextIfNeeded()
                delegate?.annotationCanvasDidRequestFinish(self)
                return true
            }
        }

        return false
    }

    // MARK: - Selection & Draft Helpers

    private func handleSelectMouseDown(at pixelPoint: CGPoint, clickCount: Int, tolerancePx: CGFloat) {
        if let hitID = CanvasHitTesting.hitTestItem(
            in: document,
            atPixelPoint: pixelPoint,
            tolerancePx: tolerancePx
        ), let item = document.items.first(where: { $0.id == hitID }) {
            selectItemWithoutHistory(hitID)
            if clickCount == 2, case .text = item.payload {
                beginEditingExistingTextItem(item)
                return
            }
            interaction = .draggingItem(
                itemID: hitID,
                startPixel: pixelPoint,
                originalItem: item,
                currentItem: item,
                moved: false
            )
        } else if document.selectedItemID != nil {
            selectItemWithoutHistory(nil)
        }
    }

    private func selectItemWithoutHistory(_ itemID: UUID?) {
        guard document.selectedItemID != itemID else { return }
        var updated = document
        updated.selectedItemID = itemID
        undoStack.replaceCurrentWithoutHistory(updated)
        if let itemID, let selected = updated.items.first(where: { $0.id == itemID }) {
            syncStyleState(from: selected)
        }
        refreshDisplay()
        notifyDocumentAndToolbarChanged()
    }

    private func beginDraft(tool: AnnotationTool, anchorPixel: CGPoint, draft: AnnotationItem) {
        if document.selectedItemID != nil {
            var deselected = document
            deselected.selectedItemID = nil
            undoStack.replaceCurrentWithoutHistory(deselected)
        }
        interaction = .creatingDraft(tool: tool, anchorPixel: anchorPixel, draftItem: draft)
        refreshDisplay()
    }

    private func updateDraft(
        _ draft: inout AnnotationItem,
        tool: AnnotationTool,
        anchorPixel: CGPoint,
        currentPixel: CGPoint,
        shiftPressed: Bool
    ) {
        let scaleFactor = max(1.0, document.baseScaleFactor)

        switch tool {
        case .rectangle:
            let rect = standardizedRect(from: anchorPixel, to: currentPixel)
            draft.payload = .rectangle(rect: rect, cornerRadius: 0)

        case .ellipse:
            let rect = standardizedRect(from: anchorPixel, to: currentPixel)
            draft.payload = .ellipse(rect: rect)

        case .spotlight:
            let rect = standardizedRect(from: anchorPixel, to: currentPixel)
            draft.payload = .spotlight(rect: rect, dimOpacity: 0.6)

        case .redaction:
            let rect = standardizedRect(from: anchorPixel, to: currentPixel)
            draft.payload = .redaction(
                rect: rect,
                style: activeRedactionStyle,
                source: .manual,
                severity: .user
            )

        case .arrow:
            draft.payload = .arrow(start: anchorPixel, control: nil, end: currentPixel)

        case .stepBadge:
            if case .stepBadge(_, _, let number) = draft.payload {
                let badgeRadius = CanvasHitTesting.stepBadgeRadius(scaleFactor: scaleFactor)
                let dist = hypot(currentPixel.x - anchorPixel.x, currentPixel.y - anchorPixel.y)
                let tail: CGPoint? = dist >= (badgeRadius * 1.1) ? currentPixel : nil
                draft.payload = .stepBadge(center: anchorPixel, tail: tail, number: number)
            }

        case .highlighter:
            if case .highlighter(var points, let width) = draft.payload {
                if shiftPressed {
                    let constrained = CGPoint(x: currentPixel.x, y: anchorPixel.y)
                    points = [anchorPixel, constrained]
                } else {
                    let minSpacing = max(1.5, 1.5 * scaleFactor)
                    if let last = points.last {
                        if hypot(currentPixel.x - last.x, currentPixel.y - last.y) >= minSpacing {
                            points.append(currentPixel)
                        }
                    } else {
                        points = [anchorPixel, currentPixel]
                    }
                }
                draft.payload = .highlighter(points: points, width: width)
            }

        case .loupe:
            let dist = hypot(currentPixel.x - anchorPixel.x, currentPixel.y - anchorPixel.y)
            let dragThreshold = 8.0 * scaleFactor
            let defaultRadius = 64.0 * scaleFactor
            let resolvedDisplayCenter = dist >= dragThreshold ? currentPixel : anchorPixel
            draft.payload = .loupe(
                sourceCenter: anchorPixel,
                displayCenter: resolvedDisplayCenter,
                radius: defaultRadius,
                magnification: 2.0
            )

        case .select, .text:
            break
        }
    }

    private func commitDraftIfValid(_ draft: AnnotationItem, tool: AnnotationTool, anchorPixel: CGPoint) {
        switch tool {
        case .rectangle, .ellipse, .spotlight, .redaction:
            let rect: CGRect
            switch draft.payload {
            case .rectangle(let r, _),
                 .ellipse(let r),
                 .spotlight(let r, _),
                 .redaction(let r, _, _, _):
                rect = r.standardized
            default:
                return
            }
            guard rect.width >= 4.0, rect.height >= 4.0 else {
                refreshDisplay()
                return
            }
            var next = document
            next.items.append(draft)
            next.selectedItemID = draft.id
            commitDocument(next)

        case .arrow:
            guard case .arrow(let start, _, let end) = draft.payload,
                  hypot(end.x - start.x, end.y - start.y) >= 6.0 else {
                refreshDisplay()
                return
            }
            var next = document
            next.items.append(draft)
            next.selectedItemID = draft.id
            commitDocument(next)

        case .stepBadge:
            var tail: CGPoint?
            if case .stepBadge(_, let resolvedTail, _) = draft.payload {
                tail = resolvedTail
            }
            var next = document
            next.appendStepBadge(center: anchorPixel, tail: tail, style: activeStyle)
            commitDocument(next)

        case .highlighter:
            guard case .highlighter(let points, _) = draft.payload, !points.isEmpty else {
                refreshDisplay()
                return
            }
            var next = document
            next.items.append(draft)
            next.selectedItemID = draft.id
            commitDocument(next)

        case .loupe:
            var next = document
            next.items.append(draft)
            next.selectedItemID = draft.id
            commitDocument(next)

        case .select, .text:
            refreshDisplay()
        }
    }

    // MARK: - Inline Text Editor

    private func beginNewTextSession(atPixelPoint pixelPoint: CGPoint) {
        let scaleFactor = max(1.0, document.baseScaleFactor)
        let fontSizePx = Self.defaultTextLogicalFontSize * scaleFactor
        startTextSession(
            editingItemID: nil,
            originPixel: pixelPoint,
            initialText: "",
            fontSizePx: fontSizePx
        )
    }

    private func beginEditingExistingTextItem(_ item: AnnotationItem) {
        guard case .text(let origin, let content, let fontSize, let capsuleBackground) = item.payload else {
            return
        }
        activeStyle = item.style
        textCapsuleBackground = capsuleBackground
        notifyToolbarStateChanged()

        startTextSession(
            editingItemID: item.id,
            originPixel: origin,
            initialText: content,
            fontSizePx: fontSize
        )
    }

    private func startTextSession(
        editingItemID: UUID?,
        originPixel: CGPoint,
        initialText: String,
        fontSizePx: CGFloat
    ) {
        teardownTextSession(restoreFirstResponder: false)

        let textView = InlineAnnotationTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        textView.string = initialText
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainerInset = NSSize(width: 4, height: 2)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.wantsLayer = true

        textView.onCommit = { [weak self] in
            self?.commitActiveTextIfNeeded()
        }
        textView.onCancel = { [weak self] in
            _ = self?.cancelActiveTextIfNeeded()
        }
        textView.onTextChange = { [weak self] in
            self?.updateActiveTextEditorGeometryAndStyle()
        }

        activeTextSession = InlineTextSession(
            editingItemID: editingItemID,
            originPixel: originPixel,
            fontSizePx: fontSizePx,
            textView: textView
        )

        addSubview(textView, positioned: .above, relativeTo: foregroundView)
        updateActiveTextEditorGeometryAndStyle()
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: initialText.utf16.count, length: 0))
        refreshDisplay()
    }

    private func updateActiveTextEditorGeometryAndStyle() {
        guard let session = activeTextSession else { return }
        let textView = session.textView
        let viewport = currentViewport()
        let displayFontSize = max(8.0, session.fontSizePx / max(0.25, viewport.scaleY))
        let font = NSFont.systemFont(ofSize: displayFontSize)
        textView.font = font

        let fgColor: NSColor
        if textCapsuleBackground {
            let c = activeStyle.strokeColor
            let luminance = 0.2126 * c.red + 0.7152 * c.green + 0.0722 * c.blue
            fgColor = luminance > 0.72 ? .black : .white
            textView.drawsBackground = true
            textView.backgroundColor = NSColor(cgColor: c.cgColor) ?? .systemRed
            textView.layer?.cornerRadius = min(displayFontSize * 0.4, 8.0)
            textView.layer?.borderWidth = 0
        } else {
            fgColor = NSColor(cgColor: activeStyle.strokeColor.cgColor) ?? .systemRed
            textView.drawsBackground = false
            textView.backgroundColor = .clear
            textView.layer?.cornerRadius = 4.0
            textView.layer?.borderWidth = 1.0
            textView.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.75).cgColor
        }

        textView.textColor = fgColor
        textView.insertionPointColor = fgColor

        let padX: CGFloat = textCapsuleBackground ? displayFontSize * 0.45 : 4.0
        let padY: CGFloat = textCapsuleBackground ? displayFontSize * 0.25 : 2.0
        textView.textContainerInset = NSSize(width: padX, height: padY)

        if let layoutManager = textView.layoutManager,
           let textContainer = textView.textContainer {
            layoutManager.ensureLayout(for: textContainer)
            let used = layoutManager.usedRect(for: textContainer)
            let minWidth = max(64.0, displayFontSize * 3.0)
            let minHeight = max(displayFontSize * 1.35, used.height) + padY * 2.0
            let rawWidth = max(minWidth, ceil(used.width) + padX * 2.0 + 10.0)
            let rawHeight = max(minHeight, ceil(used.height) + padY * 2.0)

            let topLeftView = viewport.pixelPointToViewPoint(session.originPixel)
            let maxWidth = max(40.0, bounds.maxX - topLeftView.x)
            let finalWidth = min(rawWidth, maxWidth)
            let clampedX = min(max(bounds.minX, topLeftView.x), max(bounds.minX, bounds.maxX - finalWidth))
            let unclampedY = topLeftView.y - rawHeight
            let clampedY = min(max(bounds.minY, unclampedY), max(bounds.minY, bounds.maxY - rawHeight))

            textView.frame = CGRect(
                x: clampedX,
                y: clampedY,
                width: finalWidth,
                height: rawHeight
            )
        }
    }

    private func teardownTextSession(restoreFirstResponder: Bool) {
        guard let session = activeTextSession else { return }
        activeTextSession = nil
        session.textView.onCommit = nil
        session.textView.onCancel = nil
        session.textView.onTextChange = nil
        session.textView.removeFromSuperview()
        if restoreFirstResponder {
            window?.makeFirstResponder(self)
        }
    }

    // MARK: - Document & State Synchronization

    private func mutateSelectedItem(_ mutate: (inout AnnotationItem) -> Bool) {
        guard let selectedID = document.selectedItemID,
              let index = document.items.firstIndex(where: { $0.id == selectedID }) else {
            notifyToolbarStateChanged()
            return
        }

        var next = document
        if mutate(&next.items[index]) {
            commitDocument(next)
        } else {
            notifyToolbarStateChanged()
        }
    }

    private func commitDocument(_ next: CanvasDocument) {
        highRiskGuardPrompt = nil
        undoStack.commit(next)
        if isHighlightingUncoveredCandidates && document.uncoveredCandidates().isEmpty {
            isHighlightingUncoveredCandidates = false
        }
        refreshDisplay()
        notifyDocumentAndToolbarChanged()
    }

    private func notifyDocumentAndToolbarChanged() {
        delegate?.annotationCanvas(self, didUpdateDocument: document)
        delegate?.annotationCanvas(self, didChangeToolbarState: toolbarState)
    }

    private func notifyToolbarStateChanged() {
        delegate?.annotationCanvas(self, didChangeToolbarState: toolbarState)
    }

    private func syncStyleState(from item: AnnotationItem) {
        activeStyle = item.style
        switch item.payload {
        case .text(_, _, _, let capsuleBackground):
            textCapsuleBackground = capsuleBackground
        case .redaction(_, let style, _, _):
            activeRedactionStyle = style
        default:
            break
        }
    }

    // MARK: - Geometry Utilities

    private func currentViewport() -> ViewportTransform {
        ViewportTransform(imagePixelSize: backingStore.pixelSize, viewBounds: bounds)
    }

    private func clampToImage(_ pixelPoint: CGPoint) -> CGPoint {
        let size = backingStore.pixelSize
        return CGPoint(
            x: min(max(0, pixelPoint.x.isFinite ? pixelPoint.x : 0), max(0, size.width)),
            y: min(max(0, pixelPoint.y.isFinite ? pixelPoint.y : 0), max(0, size.height))
        )
    }

    private func standardizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }

    private func highlighterStrokeWidthPx(scaleFactor: CGFloat) -> CGFloat {
        max(12.0, activeStyle.lineWidth * 4.0) * scaleFactor
    }

    private var currentSelectedPayloadKind: AnnotationTool? {
        guard let selectedID = document.selectedItemID,
              let item = document.items.first(where: { $0.id == selectedID }) else {
            return nil
        }
        switch item.payload {
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .arrow: return .arrow
        case .stepBadge: return .stepBadge
        case .highlighter: return .highlighter
        case .text: return .text
        case .spotlight: return .spotlight
        case .loupe: return .loupe
        case .redaction: return .redaction
        }
    }

    private func isFillable(_ payload: AnnotationPayload) -> Bool {
        switch payload {
        case .rectangle, .ellipse:
            return true
        default:
            return false
        }
    }
}

// MARK: - Lightweight Dynamic Foreground Overlay

private struct ForegroundRenderState: Equatable {
    static let empty = ForegroundRenderState(
        imagePixelSize: .zero,
        scaleFactor: 1.0,
        overlayItem: nil,
        chromeItem: nil,
        uncoveredCandidates: []
    )

    let imagePixelSize: CGSize
    let scaleFactor: CGFloat
    let overlayItem: AnnotationItem?
    let chromeItem: AnnotationItem?
    let uncoveredCandidates: [RedactionCandidate]

    var isEmpty: Bool {
        overlayItem == nil && chromeItem == nil && uncoveredCandidates.isEmpty
    }
}

@MainActor
private final class AnnotationForegroundView: NSView {
    private static let handleDiameterPt: CGFloat = 8.0

    private var state: ForegroundRenderState = .empty
    private var lastDirtyRect: CGRect = .null

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func invalidateForBoundsChange() {
        guard !state.isEmpty else {
            lastDirtyRect = .null
            isHidden = true
            return
        }
        isHidden = false
        lastDirtyRect = computeDirtyRect(for: state)
        needsDisplay = true
    }

    func update(state nextState: ForegroundRenderState) {
        if nextState.isEmpty {
            let wasEmpty = state.isEmpty
            state = nextState
            lastDirtyRect = .null
            isHidden = true
            if !wasEmpty {
                needsDisplay = false
            }
            return
        }

        if !isHidden && state == nextState {
            return
        }

        let previousDirty = lastDirtyRect
        state = nextState
        let nextDirty = computeDirtyRect(for: nextState)
        lastDirtyRect = nextDirty

        if isHidden {
            isHidden = false
            // Force one full redraw on hidden -> visible so any stale pixels left in
            // the retained layer backing store from before hiding are cleanly cleared.
            needsDisplay = true
            return
        }

        let combined: CGRect
        if previousDirty.isNull || previousDirty.isEmpty {
            combined = nextDirty
        } else if nextDirty.isNull || nextDirty.isEmpty {
            combined = previousDirty
        } else {
            combined = previousDirty.union(nextDirty)
        }

        let clipped = combined.intersection(bounds)
        if clipped.isNull || clipped.isEmpty {
            needsDisplay = true
        } else {
            setNeedsDisplay(clipped)
        }
    }

    private func computeDirtyRect(for renderState: ForegroundRenderState) -> CGRect {
        guard bounds.width > 0,
              bounds.height > 0,
              renderState.imagePixelSize.width > 0,
              renderState.imagePixelSize.height > 0 else {
            return bounds
        }

        let viewport = ViewportTransform(
            imagePixelSize: renderState.imagePixelSize,
            viewBounds: bounds
        )
        let viewZoom = max(
            1.0,
            max(
                bounds.width / renderState.imagePixelSize.width,
                bounds.height / renderState.imagePixelSize.height
            ) * max(1.0, renderState.scaleFactor)
        )
        var dirty = CGRect.null

        func includeItem(_ item: AnnotationItem) {
            let pixelBounds = CanvasHitTesting.boundingPixelRect(
                of: item,
                scaleFactor: renderState.scaleFactor
            )
            let viewRect = viewport.pixelRectToViewRect(pixelBounds).standardized
            let basePad = max(24.0, item.style.lineWidth * 4.5 * viewZoom + Self.handleDiameterPt * 2.0)
            let extraX: CGFloat
            let extraY: CGFloat
            if case .text = item.payload {
                // `textBoundingRect` uses a character-count heuristic; expand generously for wide glyphs (e.g. bold W/M/emoji).
                extraX = max(basePad, viewRect.width * 0.5)
                extraY = max(basePad, viewRect.height * 0.3)
            } else {
                extraX = basePad
                extraY = basePad
            }
            let expanded = viewRect.insetBy(dx: -extraX, dy: -extraY)
            dirty = dirty.isNull ? expanded : dirty.union(expanded)
        }

        if let overlayItem = renderState.overlayItem {
            includeItem(overlayItem)
        }
        if let chromeItem = renderState.chromeItem {
            includeItem(chromeItem)
        }
        for candidate in renderState.uncoveredCandidates {
            let viewRect = viewport.pixelRectToViewRect(candidate.pixelRect).standardized
            let expanded = viewRect.insetBy(dx: -6.0, dy: -6.0)
            dirty = dirty.isNull ? expanded : dirty.union(expanded)
        }

        return dirty.isNull ? .null : dirty.intersection(bounds)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }

        if let overlayItem = state.overlayItem,
           state.imagePixelSize.width > 0,
           state.imagePixelSize.height > 0 {
            let scaleX = bounds.width / state.imagePixelSize.width
            let scaleY = bounds.height / state.imagePixelSize.height
            context.saveGState()
            context.translateBy(x: bounds.minX, y: bounds.maxY)
            context.scaleBy(x: scaleX, y: -scaleY)
            CanvasCompositor.drawVectorPayload(overlayItem, scale: state.scaleFactor, in: context)
            context.restoreGState()
        }

        let viewport = ViewportTransform(imagePixelSize: state.imagePixelSize, viewBounds: bounds)

        if !state.uncoveredCandidates.isEmpty {
            drawUncoveredCandidateHighlights(
                candidates: state.uncoveredCandidates,
                viewport: viewport,
                in: context
            )
        }

        if let chromeItem = state.chromeItem {
            drawSelectionChrome(
                for: chromeItem,
                scaleFactor: state.scaleFactor,
                viewport: viewport,
                in: context
            )
        }
    }

    private func drawUncoveredCandidateHighlights(
        candidates: [RedactionCandidate],
        viewport: ViewportTransform,
        in context: CGContext
    ) {
        context.saveGState()
        for candidate in candidates {
            let viewRect = viewport.pixelRectToViewRect(candidate.pixelRect).standardized
            guard viewRect.width > 0.5, viewRect.height > 0.5 else { continue }
            let tintColor: NSColor = candidate.severity == .high ? .systemRed : .systemOrange

            context.setFillColor(tintColor.withAlphaComponent(0.12).cgColor)
            context.fill(viewRect)

            context.setStrokeColor(tintColor.withAlphaComponent(0.92).cgColor)
            context.setLineWidth(1.75)
            context.setLineDash(phase: 0, lengths: [5.0, 3.0])
            context.stroke(viewRect)
        }
        context.restoreGState()
    }

    private func drawSelectionChrome(
        for item: AnnotationItem,
        scaleFactor: CGFloat,
        viewport: ViewportTransform,
        in context: CGContext
    ) {
        let pixelBounds = CanvasHitTesting.boundingPixelRect(
            of: item,
            scaleFactor: scaleFactor
        )
        let viewRect = viewport.pixelRectToViewRect(pixelBounds)
        let expandedRect = viewRect.insetBy(dx: -2.0, dy: -2.0)

        context.saveGState()

        // Dashed white + blue bounding rectangle for high contrast on any background
        if expandedRect.width > 0.5 || expandedRect.height > 0.5 {
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            context.setLineWidth(1.5)
            context.setLineDash(phase: 0, lengths: [])
            context.stroke(expandedRect)

            context.setStrokeColor(NSColor.systemBlue.cgColor)
            context.setLineWidth(1.25)
            context.setLineDash(phase: 0, lengths: [4.0, 3.0])
            context.stroke(expandedRect)
        }

        // Subtle guide lines for bendable arrow control handle
        if case .arrow(let start, let control, let end) = item.payload {
            let controlPixel = control ?? CGPoint(
                x: (start.x + end.x) * 0.5,
                y: (start.y + end.y) * 0.5
            )
            let startPt = viewport.pixelPointToViewPoint(start)
            let controlPt = viewport.pixelPointToViewPoint(controlPixel)
            let endPt = viewport.pixelPointToViewPoint(end)

            context.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.55).cgColor)
            context.setLineWidth(1.0)
            context.setLineDash(phase: 0, lengths: [3.0, 3.0])
            context.beginPath()
            context.move(to: startPt)
            context.addLine(to: controlPt)
            context.addLine(to: endPt)
            context.strokePath()
        }

        // 8pt white-filled blue-stroked circular handles
        let handles = CanvasHitTesting.handles(for: item, scaleFactor: scaleFactor)
        let radius = Self.handleDiameterPt * 0.5
        context.setLineDash(phase: 0, lengths: [])
        for (_, pixelPoint) in handles {
            let center = viewport.pixelPointToViewPoint(pixelPoint)
            let circleRect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: Self.handleDiameterPt,
                height: Self.handleDiameterPt
            )
            context.setFillColor(NSColor.white.cgColor)
            context.fillEllipse(in: circleRect)
            context.setStrokeColor(NSColor.systemBlue.cgColor)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: circleRect)
        }

        context.restoreGState()
    }
}

// MARK: - Internal Interaction & Text Session Types

private enum InteractionState {
    case idle
    case draggingItem(
        itemID: UUID,
        startPixel: CGPoint,
        originalItem: AnnotationItem,
        currentItem: AnnotationItem,
        moved: Bool
    )
    case draggingHandle(
        itemID: UUID,
        handle: AnnotationHandle,
        originalItem: AnnotationItem,
        currentItem: AnnotationItem,
        moved: Bool
    )
    case creatingDraft(
        tool: AnnotationTool,
        anchorPixel: CGPoint,
        draftItem: AnnotationItem
    )
}

@MainActor
private struct InlineTextSession {
    let editingItemID: UUID?
    let originPixel: CGPoint
    let fontSizePx: CGFloat
    let textView: InlineAnnotationTextView
}

@MainActor
private final class InlineAnnotationTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTextChange: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        if hasMarkedText() {
            super.cancelOperation(sender)
            return
        }
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            switch event.keyCode {
            case 53: // Esc
                onCancel?()
                return
            case 36, 76: // Return / keypad Enter
                if !event.modifierFlags.contains(.shift) {
                    onCommit?()
                    return
                }
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        onTextChange?()
    }
}
