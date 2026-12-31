import AppKit
import CanvasModel
import CanvasRender
import CoreGraphics
import Foundation
import QuartzCore

internal enum PinScrollGestureAction: Equatable, Sendable {
    case zoom(factor: CGFloat)
    case opacity(delta: CGFloat)
}

internal struct PinScrollMomentumFilter: Sendable {
    static let initialMomentumWindowSeconds: TimeInterval = 0.75
    static let consecutiveMomentumGapSeconds: TimeInterval = 0.35

    private var lastTouchPhaseTimestamp: TimeInterval = -.greatestFiniteMagnitude
    private var isSuppressingMomentum: Bool = false
    private var lastMomentumTimestamp: TimeInterval = -.greatestFiniteMagnitude

    mutating func shouldIgnoreMomentum(
        hasPreciseScrollingDeltas: Bool,
        hasTouchPhase: Bool,
        hasMomentumPhase: Bool,
        momentumEndedOrCancelled: Bool,
        timestamp: TimeInterval
    ) -> Bool {
        guard hasPreciseScrollingDeltas, timestamp.isFinite else {
            isSuppressingMomentum = false
            return false
        }

        if hasTouchPhase {
            lastTouchPhaseTimestamp = timestamp
            isSuppressingMomentum = false
            return false
        }

        guard hasMomentumPhase else {
            isSuppressingMomentum = false
            return false
        }

        let followsTouchPhase = (timestamp - lastTouchPhaseTimestamp) >= 0
            && (timestamp - lastTouchPhaseTimestamp) < Self.initialMomentumWindowSeconds
        let continuesSuppressedCoast = isSuppressingMomentum
            && (timestamp - lastMomentumTimestamp) >= 0
            && (timestamp - lastMomentumTimestamp) < Self.consecutiveMomentumGapSeconds

        if followsTouchPhase || continuesSuppressedCoast {
            lastMomentumTimestamp = timestamp
            isSuppressingMomentum = !momentumEndedOrCancelled
            return true
        }

        isSuppressingMomentum = false
        return false
    }
}

internal enum PinZoomGestureMath {
    static let discreteZoomStep: CGFloat = 1.10
    static let discreteOpacityStep: CGFloat = 0.05
    static let keyboardZoomStep: CGFloat = 1.15
    static let magnificationSensitivity: Double = 1.35
    static let preciseZoomSensitivity: Double = 0.01
    static let preciseOpacitySensitivity: CGFloat = 0.004
    static let maxPreciseScrollDelta: CGFloat = 40.0
    static let maxMagnificationStep: CGFloat = 0.5
    static let magnificationThreshold: CGFloat = 0.0001
    static let scrollDeltaThreshold: CGFloat = 0.01

    static func magnificationZoomFactor(
        magnification: CGFloat,
        isCancelled: Bool = false
    ) -> CGFloat? {
        guard !isCancelled,
              magnification.isFinite,
              abs(magnification) > magnificationThreshold else {
            return nil
        }
        let clamped = min(maxMagnificationStep, max(-maxMagnificationStep, magnification))
        let factor = CGFloat(exp(Double(clamped) * magnificationSensitivity))
        guard factor.isFinite, factor > 0 else {
            return nil
        }
        return factor
    }

    static func scrollAction(
        deltaX: CGFloat,
        deltaY: CGFloat,
        hasPreciseScrollingDeltas: Bool,
        shouldIgnoreMomentum: Bool,
        isOpacityModifierPressed: Bool
    ) -> PinScrollGestureAction? {
        if hasPreciseScrollingDeltas, shouldIgnoreMomentum {
            return nil
        }

        // macOS converts Shift + vertical mouse wheel into horizontal scrollingDeltaX.
        let rawDelta: CGFloat
        if isOpacityModifierPressed && abs(deltaY) <= scrollDeltaThreshold {
            rawDelta = deltaX
        } else {
            rawDelta = deltaY
        }

        guard rawDelta.isFinite, abs(rawDelta) > scrollDeltaThreshold else {
            return nil
        }

        if hasPreciseScrollingDeltas {
            let clampedDelta = min(maxPreciseScrollDelta, max(-maxPreciseScrollDelta, rawDelta))
            if isOpacityModifierPressed {
                return .opacity(delta: clampedDelta * preciseOpacitySensitivity)
            }
            let factor = CGFloat(exp(Double(clampedDelta) * preciseZoomSensitivity))
            guard factor.isFinite, factor > 0 else {
                return nil
            }
            return .zoom(factor: factor)
        } else {
            if isOpacityModifierPressed {
                return .opacity(delta: rawDelta > 0 ? discreteOpacityStep : -discreteOpacityStep)
            }
            let factor = rawDelta > 0 ? discreteZoomStep : (1.0 / discreteZoomStep)
            return .zoom(factor: factor)
        }
    }
}

@MainActor
protocol PinPanelDelegate: AnyObject {
    func pinPanelDidMove(_ panel: PinPanel, to frame: CGRect)
    func pinPanel(_ panel: PinPanel, didScrollZoomBy factor: CGFloat, anchorGlobalPoint: CGPoint)
    func pinPanelDidResetZoom(_ panel: PinPanel, anchorGlobalPoint: CGPoint)
    func pinPanel(_ panel: PinPanel, didAdjustOpacityBy delta: CGFloat)
    func pinPanelDidToggleCollapse(_ panel: PinPanel)
    func pinPanelDidToggleClickThrough(_ panel: PinPanel)
    func pinPanelDidToggleEditing(_ panel: PinPanel)
    func pinPanel(_ panel: PinPanel, didUpdateDocument document: CanvasDocument)
    func pinPanelDidRequestCopy(_ panel: PinPanel)
    func pinPanelDidRequestSave(_ panel: PinPanel)
    func pinPanelDidConfirmGuardedCopy(_ panel: PinPanel)
    func pinPanelDidConfirmGuardedSave(_ panel: PinPanel)
    func pinPanelDidRequestOCR(_ panel: PinPanel)
    func pinPanelDidRequestClose(_ panel: PinPanel)
}

@MainActor
extension PinPanelDelegate {
    func pinPanelDidConfirmGuardedCopy(_ panel: PinPanel) {
        pinPanelDidRequestCopy(panel)
    }
    func pinPanelDidConfirmGuardedSave(_ panel: PinPanel) {
        pinPanelDidRequestSave(panel)
    }
}

/// Non-activating floating borderless panel that displays a pinned image across Spaces and full-screen apps.
@MainActor
final class PinPanel: NSPanel, AnnotationCanvasViewDelegate, FloatingToolbarPanelDelegate {
    let pinID: UUID
    weak var pinDelegate: (any PinPanelDelegate)?

    private let pinContentView: PinContentView
    private var annotationCanvasView: AnnotationCanvasView?
    private var toolbarPanel: FloatingToolbarPanel?
    private var lastLogicalSize: CGSize
    private var shadowInvalidationTask: Task<Void, Never>?
    private var hasAppliedInitialItem: Bool = false
    private var lastAppliedCollapsed: Bool = false
    private var lastAppliedEditing: Bool = false
    nonisolated(unsafe) private var backingObserver: (any NSObjectProtocol)?

    init(item: PinItem) {
        self.pinID = item.id
        self.lastLogicalSize = item.lastFrameOnScreen.standardized.size
        self.pinContentView = PinContentView(item: item)

        super.init(
            contentRect: item.lastFrameOnScreen.standardized,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        animationBehavior = .none
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true

        contentView = pinContentView
        apply(item: item)

        backingObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeBackingPropertiesNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleBackingPropertiesDidChange()
            }
        }
    }

    deinit {
        if let observer = backingObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var isCurrentlyEditing: Bool {
        annotationCanvasView != nil
    }

    func commitActiveInlineTextIfNeeded() {
        guard let canvasView = annotationCanvasView else { return }
        canvasView.commitActiveTextIfNeeded()
        pinDelegate?.pinPanel(self, didUpdateDocument: canvasView.document)
    }

    func restoreEditingFocusIfNeeded() {
        guard let canvasView = annotationCanvasView else { return }
        if !(firstResponder is NSTextView) {
            makeFirstResponder(canvasView)
        }
    }

    func requestCopyFromMenu() {
        if let canvasView = annotationCanvasView {
            canvasView.requestGuardedCopy()
        } else {
            pinDelegate?.pinPanelDidRequestCopy(self)
        }
    }

    func requestSaveFromMenu() {
        if let canvasView = annotationCanvasView {
            canvasView.requestGuardedSave()
        } else {
            pinDelegate?.pinPanelDidRequestSave(self)
        }
    }

    func triggerGuardedExportInEditor(action: HighRiskExportAction) {
        guard let canvasView = annotationCanvasView else { return }
        switch action {
        case .copy:
            canvasView.requestGuardedCopy()
        case .save:
            canvasView.requestGuardedSave()
        }
    }

    func requestOCRFromMenu() {
        commitActiveInlineTextIfNeeded()
        pinDelegate?.pinPanelDidRequestOCR(self)
    }

    func showZoomIndicator(zoom: CGFloat) {
        pinContentView.showZoomIndicator(zoom: zoom)
    }

    /// Lightweight 60–120 Hz fast path for pin zoom updates: skips edit-mode exit,
    /// deep document comparisons, and redundant layer style updates.
    func applyZoom(item: PinItem) {
        let targetFrame = item.lastFrameOnScreen.standardized
        if targetFrame.width.isFinite, targetFrame.height.isFinite,
           targetFrame.width > 0, targetFrame.height > 0 {
            lastLogicalSize = targetFrame.size
            setFrame(targetFrame, display: false)
        }
        pinContentView.updateZoomMetadata(item: item)
        pinContentView.showZoomIndicator(zoom: item.zoom)
        scheduleDebouncedShadowInvalidation()
    }

    /// Lightweight 60–120 Hz fast path for opacity updates: changes `alphaValue` only
    /// without resizing the window, re-syncing layers, or invalidating window shadow.
    func applyOpacity(item: PinItem) {
        alphaValue = item.opacity
        pinContentView.updateOpacityMetadata(item: item)
    }

    @discardableResult
    func handleScrollWheelEvent(_ event: NSEvent, anchorGlobalPoint: CGPoint = NSEvent.mouseLocation) -> Bool {
        pinContentView.handleScrollWheelEvent(event, anchorGlobalPoint: anchorGlobalPoint)
    }

    @discardableResult
    func handleMagnifyEvent(_ event: NSEvent, anchorGlobalPoint: CGPoint = NSEvent.mouseLocation) -> Bool {
        pinContentView.handleMagnifyEvent(event, anchorGlobalPoint: anchorGlobalPoint)
    }

    @discardableResult
    func handleSmartMagnifyEvent(_ event: NSEvent, anchorGlobalPoint: CGPoint = NSEvent.mouseLocation) -> Bool {
        pinContentView.handleSmartMagnifyEvent(event, anchorGlobalPoint: anchorGlobalPoint)
    }

    func apply(item: PinItem) {
        var effectiveItem = item

        let needsImmediateShadow = !hasAppliedInitialItem
            || (lastAppliedCollapsed != effectiveItem.isCollapsed)
            || (lastAppliedEditing != effectiveItem.isEditing)

        let targetFrame = item.lastFrameOnScreen.standardized
        if targetFrame.width.isFinite, targetFrame.height.isFinite,
           targetFrame.width > 0, targetFrame.height > 0 {
            lastLogicalSize = targetFrame.size
            if frame != targetFrame {
                setFrame(targetFrame, display: true)
            }
        }
        if alphaValue != item.opacity {
            alphaValue = item.opacity
        }
        if ignoresMouseEvents != item.isClickThrough {
            ignoresMouseEvents = item.isClickThrough
        }

        if effectiveItem.isEditing {
            pinContentView.update(item: effectiveItem)
            if annotationCanvasView == nil {
                enterEditMode(with: effectiveItem)
            } else {
                toolbarPanel?.position(near: frame)
            }
        } else {
            if let finalDocument = exitEditMode(commitAndSync: true) {
                effectiveItem.document = finalDocument
            }
            pinContentView.update(item: effectiveItem)
        }

        hasAppliedInitialItem = true
        lastAppliedCollapsed = effectiveItem.isCollapsed
        lastAppliedEditing = effectiveItem.isEditing

        if needsImmediateShadow {
            shadowInvalidationTask?.cancel()
            shadowInvalidationTask = nil
            invalidateShadow()
        } else {
            scheduleDebouncedShadowInvalidation()
        }
    }

    func invalidate() {
        shadowInvalidationTask?.cancel()
        shadowInvalidationTask = nil
        exitEditMode(commitAndSync: false)
        pinContentView.teardown()
        if let observer = backingObserver {
            NotificationCenter.default.removeObserver(observer)
            backingObserver = nil
        }
        pinDelegate = nil
    }

    private func scheduleDebouncedShadowInvalidation() {
        shadowInvalidationTask?.cancel()
        shadowInvalidationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            self.shadowInvalidationTask = nil
            self.invalidateShadow()
        }
    }

    private func enterEditMode(with item: PinItem) {
        let canvasView = AnnotationCanvasView(
            frame: pinContentView.bounds,
            backingStore: item.backingStore,
            document: item.document,
            mode: .pinEditing
        )
        canvasView.autoresizingMask = [.width, .height]
        canvasView.layer?.cornerRadius = 4.0
        canvasView.layer?.masksToBounds = true
        canvasView.layer?.borderWidth = 1.5
        canvasView.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        canvasView.delegate = self

        pinContentView.addSubview(canvasView)
        annotationCanvasView = canvasView

        let toolbar = FloatingToolbarPanel(mode: .pinEditing, initialState: canvasView.toolbarState)
        toolbar.toolbarDelegate = self
        toolbar.position(near: frame)
        UIFeedbackRuntime.orderFrontRegardless(toolbar)
        toolbarPanel = toolbar

        UIFeedbackRuntime.makeKeyAndOrderFront(self)
        makeFirstResponder(canvasView)
    }

    @discardableResult
    private func exitEditMode(commitAndSync: Bool) -> CanvasDocument? {
        guard annotationCanvasView != nil || toolbarPanel != nil else {
            return nil
        }

        var finalDocument: CanvasDocument?

        if let canvasView = annotationCanvasView {
            if commitAndSync {
                canvasView.commitActiveTextIfNeeded()
                finalDocument = canvasView.document
            }
            canvasView.teardown()
            canvasView.removeFromSuperview()
            annotationCanvasView = nil
        }

        if let toolbar = toolbarPanel {
            toolbar.dismiss()
            toolbarPanel = nil
        }

        if let finalDocument, commitAndSync {
            pinDelegate?.pinPanel(self, didUpdateDocument: finalDocument)
        }

        if commitAndSync {
            makeFirstResponder(pinContentView)
        }

        return finalDocument
    }

    private func handleBackingPropertiesDidChange() {
        if lastLogicalSize.width.isFinite,
           lastLogicalSize.height.isFinite,
           lastLogicalSize.width > 0,
           lastLogicalSize.height > 0 {
            let currentFrame = frame
            if abs(currentFrame.width - lastLogicalSize.width) > 0.5
                || abs(currentFrame.height - lastLogicalSize.height) > 0.5 {
                let preservedFrame = CGRect(origin: currentFrame.origin, size: lastLogicalSize)
                setFrame(preservedFrame, display: true)
                pinDelegate?.pinPanelDidMove(self, to: preservedFrame)
            }
        }
        toolbarPanel?.position(near: frame)
        pinContentView.syncBackingProperties()
        shadowInvalidationTask?.cancel()
        shadowInvalidationTask = nil
        invalidateShadow()
    }

    // MARK: - AnnotationCanvasViewDelegate

    func annotationCanvas(_ view: AnnotationCanvasView, didUpdateDocument document: CanvasDocument) {
        pinDelegate?.pinPanel(self, didUpdateDocument: document)
    }

    func annotationCanvas(_ view: AnnotationCanvasView, didChangeToolbarState state: AnnotationToolbarState) {
        toolbarPanel?.update(state: state)
    }

    func annotationCanvasDidRequestCopy(_ view: AnnotationCanvasView) {
        pinDelegate?.pinPanel(self, didUpdateDocument: view.document)
        pinDelegate?.pinPanelDidConfirmGuardedCopy(self)
    }

    func annotationCanvasDidRequestSave(_ view: AnnotationCanvasView) {
        pinDelegate?.pinPanel(self, didUpdateDocument: view.document)
        pinDelegate?.pinPanelDidConfirmGuardedSave(self)
    }

    func annotationCanvasDidRequestPin(_ view: AnnotationCanvasView) {
        // Already floating as a desktop pin.
    }

    func annotationCanvasDidRequestFinish(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        pinDelegate?.pinPanelDidToggleEditing(self)
    }

    func annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        view.commitActiveTextIfNeeded()
        pinDelegate?.pinPanel(self, didUpdateDocument: view.document)
        pinDelegate?.pinPanelDidRequestOCR(self)
    }

    // MARK: - FloatingToolbarPanelDelegate

    func toolbarDidSelectTool(_ tool: AnnotationTool) {
        annotationCanvasView?.selectTool(tool)
    }

    func toolbarDidSelectColor(_ color: RGBAColor) {
        annotationCanvasView?.setColor(color)
    }

    func toolbarDidSelectLineWidth(_ width: CGFloat) {
        annotationCanvasView?.setLineWidth(width)
    }

    func toolbarDidToggleFilled() {
        annotationCanvasView?.toggleFilled()
    }

    func toolbarDidToggleTextCapsule() {
        annotationCanvasView?.toggleTextCapsule()
    }

    func toolbarDidSelectRedactionStyle(_ style: RedactionStyle) {
        annotationCanvasView?.setRedactionStyle(style)
    }

    func toolbarDidRequestUndo() {
        annotationCanvasView?.undo()
    }

    func toolbarDidRequestRedo() {
        annotationCanvasView?.redo()
    }

    func toolbarDidRequestSmartRedact() {
        guard let canvasView = annotationCanvasView else { return }
        if canvasView.didRedactionScanFail || !canvasView.redactionScanState.isVerifiedSucceeded(forDocumentID: canvasView.document.id) {
            canvasView.handleSmartRedactShortcut()
        } else if !canvasView.document.uncoveredCandidates().isEmpty {
            _ = canvasView.applySmartRedaction(forceApply: true)
        } else {
            canvasView.handleSmartRedactShortcut()
        }
    }

    func toolbarDidRequestOCR() {
        if let view = annotationCanvasView {
            annotationCanvasDidRequestOCR(view)
        }
    }

    func toolbarDidConfirmRedactAndProceed() {
        annotationCanvasView?.confirmRedactAndProceed()
    }

    func toolbarDidConfirmProceedWithoutRedacting() {
        annotationCanvasView?.confirmProceedWithoutRedacting()
    }

    func toolbarDidCancelHighRiskGuard() {
        annotationCanvasView?.cancelHighRiskGuard()
    }

    func toolbarDidRequestPin() {
        // Already floating as a desktop pin.
    }

    func toolbarDidRequestSave() {
        requestSaveFromMenu()
    }

    func toolbarDidRequestCopy() {
        requestCopyFromMenu()
    }

    func toolbarDidRequestFinish() {
        guard annotationCanvasView != nil else { return }
        pinDelegate?.pinPanelDidToggleEditing(self)
    }
}

@MainActor
final class PinContentView: NSView {
    private static let chordModifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let zoomBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .semibold)
    private static let zoomBadgeHeight: CGFloat = 22.0
    private static let zoomBadgeInset: CGFloat = 8.0

    private var item: PinItem
    private var cachedCompositeImage: CGImage?
    private var cachedRenderedItems: [AnnotationItem]?
    private var dragStartMouseLocation: CGPoint?
    private var dragStartWindowOrigin: CGPoint?
    private var hoverTrackingArea: NSTrackingArea?
    private var zoomBadgeHideTask: Task<Void, Never>?
    private var zoomBadgeToken: UInt64 = 0
    private var zoomBadgeText: String = ""
    private var zoomBadgeMeasuredWidth: CGFloat = 0
    private var isZoomBadgeVisible: Bool = false
    private var momentumFilter = PinScrollMomentumFilter()

    private let clipLayer = CALayer()
    private let imageLayer = CALayer()
    private let borderLayer = CAShapeLayer()
    private let zoomBadgeLayer = CALayer()
    private let zoomBadgeTextLayer = CATextLayer()

    private var pinPanel: PinPanel? {
        window as? PinPanel
    }

    init(item: PinItem) {
        self.item = item
        super.init(frame: CGRect(origin: .zero, size: item.lastFrameOnScreen.standardized.size))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayerHierarchy()
        syncLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncLayerGeometry()
    }

    override func layout() {
        super.layout()
        syncLayerGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingProperties()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    func update(item: PinItem) {
        self.item = item
        if item.isEditing || item.document.items.isEmpty || cachedRenderedItems != item.document.items {
            cachedCompositeImage = nil
            cachedRenderedItems = nil
        }
        syncLayers()
    }

    func updateZoomMetadata(item: PinItem) {
        self.item = item
    }

    func updateOpacityMetadata(item: PinItem) {
        self.item = item
    }

    func syncBackingProperties() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.contentsScale = scale
        zoomBadgeLayer.contentsScale = scale
        zoomBadgeTextLayer.contentsScale = scale
        CATransaction.commit()
    }

    func showZoomIndicator(zoom: CGFloat) {
        guard !item.isEditing, !item.isCollapsed, zoom.isFinite, zoom > 0 else {
            hideZoomBadgeImmediately()
            return
        }

        let percent = max(1, Int((zoom * 100.0).rounded()))
        let nextText = "\(percent)%"
        if nextText != zoomBadgeText {
            zoomBadgeText = nextText
            zoomBadgeMeasuredWidth = ceil(
                (nextText as NSString).size(withAttributes: [.font: Self.zoomBadgeFont]).width
            )
        }
        isZoomBadgeVisible = true
        zoomBadgeToken &+= 1
        let token = zoomBadgeToken

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zoomBadgeLayer.removeAllAnimations()
        if zoomBadgeTextLayer.string as? String != zoomBadgeText {
            zoomBadgeTextLayer.string = zoomBadgeText
        }
        zoomBadgeLayer.opacity = 1.0
        applyZoomBadgeGeometryInCurrentTransaction()
        CATransaction.commit()

        zoomBadgeHideTask?.cancel()
        zoomBadgeHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, let self, self.zoomBadgeToken == token else { return }
            self.isZoomBadgeVisible = false
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.18)
            self.zoomBadgeLayer.opacity = 0.0
            CATransaction.commit()

            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, self.zoomBadgeToken == token, !self.isZoomBadgeVisible else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.zoomBadgeLayer.isHidden = true
            CATransaction.commit()
            self.zoomBadgeHideTask = nil
        }
    }

    private func hideZoomBadgeImmediately() {
        zoomBadgeToken &+= 1
        zoomBadgeHideTask?.cancel()
        zoomBadgeHideTask = nil
        isZoomBadgeVisible = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zoomBadgeLayer.removeAllAnimations()
        zoomBadgeLayer.opacity = 0.0
        zoomBadgeLayer.isHidden = true
        CATransaction.commit()
    }

    func teardown() {
        zoomBadgeToken &+= 1
        zoomBadgeHideTask?.cancel()
        zoomBadgeHideTask = nil
        isZoomBadgeVisible = false
        zoomBadgeText = ""
        cachedCompositeImage = nil
        cachedRenderedItems = nil
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
            hoverTrackingArea = nil
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        borderLayer.path = nil
        zoomBadgeTextLayer.string = nil
        zoomBadgeLayer.opacity = 0.0
        zoomBadgeLayer.isHidden = true
        CATransaction.commit()
    }

    private func configureLayerHierarchy() {
        guard let hostLayer = layer else { return }
        hostLayer.backgroundColor = NSColor.clear.cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        clipLayer.masksToBounds = true
        hostLayer.addSublayer(clipLayer)

        imageLayer.magnificationFilter = .trilinear
        imageLayer.minificationFilter = .trilinear
        imageLayer.contentsGravity = .resize
        clipLayer.addSublayer(imageLayer)

        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        borderLayer.fillColor = nil
        borderLayer.contentsScale = scale
        hostLayer.addSublayer(borderLayer)

        zoomBadgeLayer.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.78).cgColor
        zoomBadgeLayer.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        zoomBadgeLayer.borderWidth = 0.5
        zoomBadgeLayer.cornerRadius = 6.0
        zoomBadgeLayer.contentsScale = scale
        zoomBadgeLayer.opacity = 0.0
        zoomBadgeLayer.isHidden = true

        zoomBadgeTextLayer.font = Self.zoomBadgeFont
        zoomBadgeTextLayer.fontSize = Self.zoomBadgeFont.pointSize
        zoomBadgeTextLayer.foregroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
        zoomBadgeTextLayer.alignmentMode = .center
        zoomBadgeTextLayer.truncationMode = .none
        zoomBadgeTextLayer.contentsScale = scale
        zoomBadgeLayer.addSublayer(zoomBadgeTextLayer)
        hostLayer.addSublayer(zoomBadgeLayer)

        CATransaction.commit()
    }

    private func syncLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if item.isEditing {
            clipLayer.isHidden = true
            borderLayer.isHidden = true
            hideZoomBadgeImmediately()
        } else {
            if item.isCollapsed {
                hideZoomBadgeImmediately()
            }
            clipLayer.isHidden = false
            borderLayer.isHidden = false

            let cornerRadius: CGFloat = item.isCollapsed ? 10.0 : 4.0
            clipLayer.cornerRadius = cornerRadius
            imageLayer.contentsGravity = item.isCollapsed ? .resizeAspectFill : .resize

            let cgImage = resolvedDisplayImage()
            if imageLayer.contents as AnyObject? !== cgImage as AnyObject? {
                imageLayer.contents = cgImage
            }
            clipLayer.backgroundColor = cgImage == nil
                ? NSColor(calibratedWhite: 0.12, alpha: 1.0).cgColor
                : nil

            if item.isClickThrough {
                borderLayer.strokeColor = NSColor.systemOrange.withAlphaComponent(0.92).cgColor
                borderLayer.lineWidth = 2.0
                borderLayer.lineDashPattern = [6, 4]
            } else {
                borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.35).cgColor
                borderLayer.lineWidth = 1.0
                borderLayer.lineDashPattern = nil
            }
        }

        applyLayerGeometryInCurrentTransaction()
        CATransaction.commit()
    }

    private func syncLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyLayerGeometryInCurrentTransaction()
        CATransaction.commit()
    }

    private func applyLayerGeometryInCurrentTransaction() {
        let currentBounds = bounds
        clipLayer.frame = currentBounds
        imageLayer.frame = clipLayer.bounds
        borderLayer.frame = currentBounds

        guard !item.isEditing, currentBounds.width > 0, currentBounds.height > 0 else {
            borderLayer.path = nil
            return
        }

        let cornerRadius: CGFloat = item.isCollapsed ? 10.0 : 4.0
        let borderInset: CGFloat = item.isClickThrough ? 1.0 : 0.5
        let borderRect = currentBounds.insetBy(dx: borderInset, dy: borderInset)
        guard borderRect.width > 0, borderRect.height > 0 else {
            borderLayer.path = nil
            return
        }
        let borderRadius = max(0, cornerRadius - borderInset)
        borderLayer.path = CGPath(
            roundedRect: borderRect,
            cornerWidth: borderRadius,
            cornerHeight: borderRadius,
            transform: nil
        )
        applyZoomBadgeGeometryInCurrentTransaction()
    }

    private func applyZoomBadgeGeometryInCurrentTransaction() {
        guard isZoomBadgeVisible,
              !item.isEditing,
              !item.isCollapsed,
              !zoomBadgeText.isEmpty else {
            zoomBadgeLayer.isHidden = true
            return
        }

        let currentBounds = bounds
        let badgeWidth = max(38.0, zoomBadgeMeasuredWidth + 14.0)
        let badgeHeight = Self.zoomBadgeHeight
        let inset = Self.zoomBadgeInset

        guard currentBounds.width >= badgeWidth + inset * 2.0,
              currentBounds.height >= badgeHeight + inset * 2.0 else {
            zoomBadgeLayer.isHidden = true
            return
        }

        zoomBadgeLayer.isHidden = false
        zoomBadgeLayer.frame = CGRect(
            x: inset,
            y: currentBounds.height - badgeHeight - inset,
            width: badgeWidth,
            height: badgeHeight
        )
        let textHeight = ceil(Self.zoomBadgeFont.ascender - Self.zoomBadgeFont.descender)
        let textY = floor((badgeHeight - textHeight) * 0.5)
        zoomBadgeTextLayer.frame = CGRect(
            x: 0,
            y: textY,
            width: badgeWidth,
            height: textHeight
        )
    }

    private func resolvedDisplayImage() -> CGImage? {
        let items = item.document.items
        if items.isEmpty {
            cachedCompositeImage = nil
            cachedRenderedItems = nil
            return item.backingStore.cgImage
        }
        if let cached = cachedCompositeImage, cachedRenderedItems == items {
            return cached
        }
        do {
            let rendered = try CanvasCompositor.render(
                document: item.document,
                backingStore: item.backingStore
            )
            cachedCompositeImage = rendered.cgImage
            cachedRenderedItems = items
            return rendered.cgImage
        } catch {
            // Fail closed: never display unredacted base pixels if compositing fails.
            cachedCompositeImage = nil
            cachedRenderedItems = nil
            return nil
        }
    }

    // MARK: - Mouse & Scroll Events

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        let app: NSApplication? = NSApp
        guard !item.isClickThrough,
              !item.isEditing,
              let panel = pinPanel,
              let app,
              (app.keyWindow as? PinPanel)?.isCurrentlyEditing != true,
              (app.keyWindow == nil && app.isActive) || app.keyWindow is PinPanel else {
            return
        }
        panel.makeKey()
        panel.makeFirstResponder(self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel = pinPanel else { return }
        UIFeedbackRuntime.makeKeyAndOrderFront(panel)
        panel.makeFirstResponder(self)

        if event.modifierFlags.intersection(Self.chordModifierMask).contains(.control) {
            super.mouseDown(with: event)
            return
        }

        if event.clickCount == 2 {
            dragStartMouseLocation = nil
            dragStartWindowOrigin = nil
            panel.pinDelegate?.pinPanelDidToggleCollapse(panel)
            return
        }

        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = panel.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panel = pinPanel,
              let startMouse = dragStartMouseLocation,
              let startOrigin = dragStartWindowOrigin else {
            return
        }
        let currentMouse = NSEvent.mouseLocation
        let nextOrigin = CGPoint(
            x: startOrigin.x + (currentMouse.x - startMouse.x),
            y: startOrigin.y + (currentMouse.y - startMouse.y)
        )
        panel.setFrameOrigin(nextOrigin)
        panel.pinDelegate?.pinPanelDidMove(panel, to: panel.frame)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
    }

    override func scrollWheel(with event: NSEvent) {
        _ = handleScrollWheelEvent(event, anchorGlobalPoint: NSEvent.mouseLocation)
    }

    @discardableResult
    func handleScrollWheelEvent(_ event: NSEvent, anchorGlobalPoint: CGPoint) -> Bool {
        guard !item.isEditing, let panel = pinPanel else { return false }

        let isTrackpadMomentum = momentumFilter.shouldIgnoreMomentum(
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
            hasTouchPhase: !event.phase.isEmpty,
            hasMomentumPhase: !event.momentumPhase.isEmpty,
            momentumEndedOrCancelled: event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled),
            timestamp: event.timestamp
        )

        let modifiers = event.modifierFlags.intersection(Self.chordModifierMask)
        let isOpacityGesture = modifiers.contains(.command) || modifiers.contains(.shift)
        let effectiveDeltaX: CGFloat
        let effectiveDeltaY: CGFloat
        if !event.hasPreciseScrollingDeltas {
            effectiveDeltaX = abs(event.scrollingDeltaX) > PinZoomGestureMath.scrollDeltaThreshold
                ? event.scrollingDeltaX
                : event.deltaX
            effectiveDeltaY = abs(event.scrollingDeltaY) > PinZoomGestureMath.scrollDeltaThreshold
                ? event.scrollingDeltaY
                : event.deltaY
        } else {
            effectiveDeltaX = event.scrollingDeltaX
            effectiveDeltaY = event.scrollingDeltaY
        }

        guard let action = PinZoomGestureMath.scrollAction(
            deltaX: effectiveDeltaX,
            deltaY: effectiveDeltaY,
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
            shouldIgnoreMomentum: isTrackpadMomentum,
            isOpacityModifierPressed: isOpacityGesture
        ) else {
            return false
        }

        switch action {
        case .zoom(let factor):
            guard !item.isCollapsed else { return false }
            panel.pinDelegate?.pinPanel(
                panel,
                didScrollZoomBy: factor,
                anchorGlobalPoint: anchorGlobalPoint
            )
            return true
        case .opacity(let opacityDelta):
            panel.pinDelegate?.pinPanel(panel, didAdjustOpacityBy: opacityDelta)
            return true
        }
    }

    override func magnify(with event: NSEvent) {
        _ = handleMagnifyEvent(event, anchorGlobalPoint: NSEvent.mouseLocation)
    }

    @discardableResult
    func handleMagnifyEvent(_ event: NSEvent, anchorGlobalPoint: CGPoint) -> Bool {
        guard !item.isEditing, !item.isCollapsed, let panel = pinPanel else { return false }
        guard let factor = PinZoomGestureMath.magnificationZoomFactor(
            magnification: event.magnification,
            isCancelled: event.phase == .cancelled
        ) else {
            return false
        }
        panel.pinDelegate?.pinPanel(
            panel,
            didScrollZoomBy: factor,
            anchorGlobalPoint: anchorGlobalPoint
        )
        return true
    }

    override func smartMagnify(with event: NSEvent) {
        _ = handleSmartMagnifyEvent(event, anchorGlobalPoint: NSEvent.mouseLocation)
    }

    @discardableResult
    func handleSmartMagnifyEvent(_ event: NSEvent, anchorGlobalPoint: CGPoint) -> Bool {
        guard !item.isEditing, !item.isCollapsed, let panel = pinPanel else { return false }
        panel.pinDelegate?.pinPanelDidResetZoom(panel, anchorGlobalPoint: anchorGlobalPoint)
        return true
    }

    // MARK: - Keyboard Events

    private func centerGlobalPoint(of panel: PinPanel) -> CGPoint {
        CGPoint(x: panel.frame.midX, y: panel.frame.midY)
    }

    private func handleZoomShortcut(chars: String, modifiers: NSEvent.ModifierFlags, panel: PinPanel) -> Bool {
        guard !item.isEditing, !item.isCollapsed else { return false }
        let isPlainOrCommand = modifiers.isEmpty || modifiers == .command
        let isZoomInShortcut = (chars == "=" || chars == "+")
            && (isPlainOrCommand || modifiers == .shift || modifiers == [.command, .shift])
        if isZoomInShortcut {
            panel.pinDelegate?.pinPanel(
                panel,
                didScrollZoomBy: PinZoomGestureMath.keyboardZoomStep,
                anchorGlobalPoint: centerGlobalPoint(of: panel)
            )
            return true
        }
        if (chars == "-" || chars == "_") && isPlainOrCommand {
            panel.pinDelegate?.pinPanel(
                panel,
                didScrollZoomBy: 1.0 / PinZoomGestureMath.keyboardZoomStep,
                anchorGlobalPoint: centerGlobalPoint(of: panel)
            )
            return true
        }
        if chars == "0" && isPlainOrCommand {
            panel.pinDelegate?.pinPanelDidResetZoom(panel, anchorGlobalPoint: centerGlobalPoint(of: panel))
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !item.isEditing,
              let panel = pinPanel,
              panel.isKeyWindow,
              event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection(Self.chordModifierMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command {
            if chars == "c" {
                panel.pinDelegate?.pinPanelDidRequestCopy(panel)
                return true
            }
            if chars == "s" {
                panel.pinDelegate?.pinPanelDidRequestSave(panel)
                return true
            }
        }
        if modifiers.contains(.command), handleZoomShortcut(chars: chars, modifiers: modifiers, panel: panel) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !item.isEditing, let panel = pinPanel else {
            super.keyDown(with: event)
            return
        }
        let modifiers = event.modifierFlags.intersection(Self.chordModifierMask)

        if event.keyCode == 53, modifiers.isEmpty {
            panel.pinDelegate?.pinPanelDidRequestClose(panel)
            return
        }

        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command {
            if chars == "c" {
                panel.pinDelegate?.pinPanelDidRequestCopy(panel)
                return
            }
            if chars == "s" {
                panel.pinDelegate?.pinPanelDidRequestSave(panel)
                return
            }
        } else if modifiers.isEmpty, chars == "e" {
            panel.pinDelegate?.pinPanelDidToggleEditing(panel)
            return
        } else if modifiers.isEmpty, chars == "o" {
            panel.pinDelegate?.pinPanelDidRequestOCR(panel)
            return
        } else if modifiers.isEmpty, chars == "x" {
            panel.pinDelegate?.pinPanelDidToggleClickThrough(panel)
            return
        }

        if handleZoomShortcut(chars: chars, modifiers: modifiers, panel: panel) {
            return
        }

        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        guard !item.isEditing, let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidRequestClose(panel)
    }

    // MARK: - Context Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        if let panel = pinPanel {
            UIFeedbackRuntime.makeKeyAndOrderFront(panel)
            if !item.isEditing {
                panel.makeFirstResponder(self)
            }
        }
        return buildContextMenu()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let panel = pinPanel else { return }
        UIFeedbackRuntime.makeKeyAndOrderFront(panel)
        if !item.isEditing {
            panel.makeFirstResponder(self)
        }
        NSMenu.popUpContextMenu(buildContextMenu(), with: event, for: self)
        if item.isEditing {
            panel.restoreEditingFocusIfNeeded()
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: "Pin Actions")
        menu.autoenablesItems = false

        let editItem = NSMenuItem(
            title: item.isEditing ? "Finish Editing (E)" : "Edit Annotations (E)",
            action: #selector(handleToggleEditingMenuAction(_:)),
            keyEquivalent: "e"
        )
        editItem.keyEquivalentModifierMask = []
        editItem.target = self
        menu.addItem(editItem)

        let ocrItem = NSMenuItem(
            title: "Extract Text (OCR) (O)",
            action: #selector(handleOCRMenuAction(_:)),
            keyEquivalent: "o"
        )
        ocrItem.keyEquivalentModifierMask = []
        ocrItem.target = self
        menu.addItem(ocrItem)

        menu.addItem(.separator())

        let copyItem = NSMenuItem(
            title: "Copy Image",
            action: #selector(handleCopyMenuAction(_:)),
            keyEquivalent: "c"
        )
        copyItem.keyEquivalentModifierMask = [.command]
        copyItem.target = self
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(
            title: "Save PNG",
            action: #selector(handleSaveMenuAction(_:)),
            keyEquivalent: "s"
        )
        saveItem.keyEquivalentModifierMask = [.command]
        saveItem.target = self
        menu.addItem(saveItem)

        menu.addItem(.separator())

        let resetZoomItem = NSMenuItem(
            title: "Actual Size (100%)",
            action: #selector(handleResetZoomMenuAction(_:)),
            keyEquivalent: "0"
        )
        resetZoomItem.keyEquivalentModifierMask = [.command]
        resetZoomItem.target = self
        resetZoomItem.isEnabled = !item.isCollapsed && !item.isEditing && abs(item.zoom - 1.0) > 0.005
        menu.addItem(resetZoomItem)

        let collapseItem = NSMenuItem(
            title: item.isCollapsed ? "Expand" : "Collapse",
            action: #selector(handleToggleCollapseMenuAction(_:)),
            keyEquivalent: ""
        )
        collapseItem.target = self
        menu.addItem(collapseItem)

        let clickThroughItem = NSMenuItem(
            title: item.isClickThrough ? "Disable Click-Through" : "Enable Click-Through",
            action: #selector(handleToggleClickThroughMenuAction(_:)),
            keyEquivalent: "x"
        )
        clickThroughItem.keyEquivalentModifierMask = []
        clickThroughItem.target = self
        menu.addItem(clickThroughItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(
            title: "Close Pin",
            action: #selector(handleCloseMenuAction(_:)),
            keyEquivalent: "\u{1b}"
        )
        closeItem.keyEquivalentModifierMask = []
        closeItem.target = self
        menu.addItem(closeItem)

        return menu
    }

    @objc private func handleToggleEditingMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidToggleEditing(panel)
    }

    @objc private func handleOCRMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.requestOCRFromMenu()
    }

    @objc private func handleCopyMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.requestCopyFromMenu()
    }

    @objc private func handleSaveMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.requestSaveFromMenu()
    }

    @objc private func handleToggleCollapseMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidToggleCollapse(panel)
    }

    @objc private func handleResetZoomMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidResetZoom(panel, anchorGlobalPoint: centerGlobalPoint(of: panel))
    }

    @objc private func handleToggleClickThroughMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidToggleClickThrough(panel)
    }

    @objc private func handleCloseMenuAction(_ sender: Any?) {
        guard let panel = pinPanel else { return }
        panel.pinDelegate?.pinPanelDidRequestClose(panel)
    }
}
