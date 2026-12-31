import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation
import QuartzCore

@MainActor
protocol CaptureOverlayViewDelegate: AnyObject {
    func overlayViewDidRequestHoverActivation(_ view: CaptureOverlayView)
    func overlayViewDidRequestPointerActivation(_ view: CaptureOverlayView)
    func overlayView(_ view: CaptureOverlayView, didCompleteCopy backing: ImageBackingStore)
    func overlayView(_ view: CaptureOverlayView, didCompleteSave backing: ImageBackingStore)
    func overlayView(
        _ view: CaptureOverlayView,
        didCompletePin backing: ImageBackingStore,
        document: CanvasDocument,
        globalFrame: CGRect
    )
    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String)
    func overlayView(_ view: CaptureOverlayView, didRequestOCR backing: ImageBackingStore)
    func overlayView(
        _ view: CaptureOverlayView,
        didRequestScrollCaptureFor localSelectionRect: CGRect,
        geometry: DisplayGeometry,
        initialFrame: ImageBackingStore
    )
    func overlayView(_ view: CaptureOverlayView, didFailCompositing error: any Error, action: String)
    func overlayViewDidCancel(_ view: CaptureOverlayView)
}

@MainActor
extension CaptureOverlayViewDelegate {
    func overlayView(_ view: CaptureOverlayView, didRequestOCR backing: ImageBackingStore) {}
    func overlayView(
        _ view: CaptureOverlayView,
        didRequestScrollCaptureFor localSelectionRect: CGRect,
        geometry: DisplayGeometry,
        initialFrame: ImageBackingStore
    ) {}
    func overlayView(_ view: CaptureOverlayView, didFailCompositing error: any Error, action: String) {}
}

/// Zero-copy layered overlay view: hosts the frozen display CGImage directly on a static CALayer
/// and renders dim mask, selection border, handles, dimension badge, and pixel loupe as lightweight
/// vector/tile layers so mouse movement never allocates or repaints a full-screen 5K backing store.
@MainActor
final class CaptureOverlayView: NSView, AnnotationCanvasViewDelegate, FloatingToolbarPanelDelegate {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let handleSize: CGFloat = 7

    let frameData: CapturedDisplayFrame
    let snapEngine: WindowSnapEngine
    let accessibilityEnabled: Bool
    let autoCopyOnSelection: Bool
    private(set) var state: OverlaySelectionState
    private(set) var currentSampledColor: SampledPixelColor?
    private(set) var isActiveOverlay: Bool = false
    private(set) var annotationCanvasView: AnnotationCanvasView?
    private var toolbarPanel: FloatingToolbarPanel?
    private var trackingAreaRef: NSTrackingArea?
    private var axHoverTask: Task<Void, Never>?
    private var lastAXQueryPoint: CGPoint?
    weak var delegate: (any CaptureOverlayViewDelegate)?

    var auxiliaryWindowID: CGWindowID? {
        guard let num = toolbarPanel?.windowNumber, num > 0 else { return nil }
        return CGWindowID(num)
    }

    internal nonisolated static func shouldAutoCopyOnRelease(
        autoCopyOnSelection: Bool,
        wasCreatingSelection: Bool,
        phaseAfterUp: SelectionPhase,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        autoCopyOnSelection
            && wasCreatingSelection
            && phaseAfterUp == .selected
            && !modifierFlags.contains(.command)
    }

    private let backgroundLayer = CALayer()
    private let dimMaskLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    private let dimensionBadgeView = DimensionBadgeView(frame: .zero)
    private let loupeView: PixelLoupeView
    private var pixelSampler: FastPixelSampler?
    private var lastVisualBounds: CGRect = .zero
    private var lastVisualActiveRect: CGRect?
    private var lastVisualPhase: SelectionPhase?
    private var lastHasAnnotationCanvas: Bool = false

    internal var shapeLayerContentsScaleForTesting: CGFloat {
        dimMaskLayer.contentsScale
    }

    internal private(set) var shapePathRebuildCountForTesting: Int = 0

    init(
        frameData: CapturedDisplayFrame,
        snapEngine: WindowSnapEngine,
        accessibilityEnabled: Bool,
        autoCopyOnSelection: Bool = true
    ) {
        let localBounds = CGRect(origin: .zero, size: frameData.geometry.appKitFrame.size)
        self.frameData = frameData
        self.snapEngine = snapEngine
        self.accessibilityEnabled = accessibilityEnabled
        self.autoCopyOnSelection = autoCopyOnSelection
        self.state = OverlaySelectionState(displayBounds: localBounds)
        self.loupeView = PixelLoupeView(backingStore: frameData.backingStore)
        self.pixelSampler = FastPixelSampler(backingStore: frameData.backingStore)
        super.init(frame: localBounds)

        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayerHierarchy(bounds: localBounds)
        updateVisualLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncShapeLayerContentsScale()
    }

    private func syncShapeLayerContentsScale() {
        let scale = max(1.0, window?.backingScaleFactor ?? frameData.backingStore.scaleFactor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimMaskLayer.contentsScale = scale
        borderLayer.contentsScale = scale
        handlesLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func configureLayerHierarchy(bounds: CGRect) {
        guard let hostLayer = layer else { return }
        hostLayer.isOpaque = true
        let scale = max(1.0, frameData.backingStore.scaleFactor)

        backgroundLayer.frame = bounds
        backgroundLayer.isOpaque = true
        backgroundLayer.contents = frameData.backingStore.cgImage
        backgroundLayer.contentsScale = scale
        backgroundLayer.contentsGravity = .resize
        backgroundLayer.magnificationFilter = .nearest
        backgroundLayer.minificationFilter = .nearest
        backgroundLayer.zPosition = -4
        hostLayer.addSublayer(backgroundLayer)

        dimMaskLayer.frame = bounds
        dimMaskLayer.contentsScale = scale
        dimMaskLayer.fillRule = .evenOdd
        dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(0.38).cgColor
        dimMaskLayer.zPosition = -3
        hostLayer.addSublayer(dimMaskLayer)

        borderLayer.frame = bounds
        borderLayer.contentsScale = scale
        borderLayer.fillColor = nil
        borderLayer.zPosition = -2
        hostLayer.addSublayer(borderLayer)

        handlesLayer.frame = bounds
        handlesLayer.contentsScale = scale
        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.strokeColor = NSColor.systemBlue.cgColor
        handlesLayer.lineWidth = 1.25
        handlesLayer.zPosition = -1
        hostLayer.addSublayer(handlesLayer)

        dimensionBadgeView.isHidden = true
        addSubview(dimensionBadgeView)
        addSubview(loupeView)
    }

    func teardown() {
        cancelAXHoverTask()
        exitAnnotationEditing()
        delegate = nil
        lastVisualBounds = .zero
        lastVisualActiveRect = nil
        lastVisualPhase = nil
        lastHasAnnotationCanvas = false
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
            trackingAreaRef = nil
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundLayer.contents = nil
        dimMaskLayer.path = nil
        borderLayer.path = nil
        handlesLayer.path = nil
        CATransaction.commit()
        loupeView.teardown()
        pixelSampler = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    func setActive(_ active: Bool, initialGlobalMouseLocation: CGPoint?) {
        isActiveOverlay = active
        if active {
            window?.invalidateCursorRects(for: self)
            if let globalPoint = initialGlobalMouseLocation {
                let localPoint = CGPoint(
                    x: globalPoint.x - frameData.geometry.appKitFrame.origin.x,
                    y: globalPoint.y - frameData.geometry.appKitFrame.origin.y
                )
                if state.phase == .hovering {
                    refreshHover(at: localPoint)
                    return
                }
            }
            updateVisualLayers()
        } else {
            cancelAXHoverTask()
            if state.phase == .hovering {
                state.updateHover(point: state.cursorLocalPoint, snappedRect: .zero)
                currentSampledColor = nil
            }
            updateVisualLayers()
        }
    }

    func resetToHovering() {
        cancelAXHoverTask()
        exitAnnotationEditing()
        state = OverlaySelectionState(displayBounds: bounds)
        currentSampledColor = nil
        updateVisualLayers()
    }

    func currentCroppedSelection() -> (ImageBackingStore, CGRect)? {
        guard let localRect = state.selectionRect ?? state.activeHighlightRect,
              localRect.width >= 2,
              localRect.height >= 2 else {
            return nil
        }
        let pixelRect = frameData.geometry.localAppKitRectToPixelRect(localRect)
        guard let cropped = frameData.backingStore.cropped(to: pixelRect) else {
            return nil
        }
        let globalRect = frameData.geometry.localAppKitRectToGlobalAppKitRect(localRect)
        return (cropped, globalRect)
    }

    func currentCroppedSelectionWithDocument() -> (ImageBackingStore, CanvasDocument, CGRect)? {
        if let canvasView = annotationCanvasView {
            canvasView.commitActiveTextIfNeeded()
            let localRect = state.selectionRect ?? canvasView.frame
            let globalRect = frameData.geometry.localAppKitRectToGlobalAppKitRect(localRect)
            return (canvasView.backingStore, canvasView.document, globalRect)
        }
        guard let (backing, globalRect) = currentCroppedSelection() else {
            return nil
        }
        let document = CanvasDocument(
            baseImageSize: backing.pixelSize,
            baseScaleFactor: backing.scaleFactor
        )
        return (backing, document, globalRect)
    }

    internal func enterAnnotationEditing(
        for selectionRect: CGRect,
        initialCandidates: [RedactionCandidate] = [],
        redactionConfigProvider: AnnotationCanvasView.RedactionConfigProvider? = nil,
        compositor: AnnotationCanvasView.ImageCompositor? = nil,
        autoStartRedactionScan: Bool = true
    ) {
        exitAnnotationEditing()
        guard selectionRect.width >= 2, selectionRect.height >= 2 else {
            updateVisualLayers()
            return
        }
        let pixelRect = frameData.geometry.localAppKitRectToPixelRect(selectionRect)
        guard let cropped = frameData.backingStore.cropped(to: pixelRect) else {
            updateVisualLayers()
            return
        }

        let document = CanvasDocument(
            baseImageSize: cropped.pixelSize,
            baseScaleFactor: cropped.scaleFactor,
            redactionCandidates: initialCandidates
        )
        let resolvedCompositor: AnnotationCanvasView.ImageCompositor = compositor ?? { doc, backing, cache in
            try CanvasCompositor.render(document: doc, backingStore: backing, redactionCache: cache)
        }
        let canvasView: AnnotationCanvasView
        if let redactionConfigProvider {
            canvasView = AnnotationCanvasView(
                frame: selectionRect,
                backingStore: cropped,
                document: document,
                mode: .captureSelection,
                allowsScrollCapture: true,
                redactionConfigProvider: redactionConfigProvider,
                compositor: resolvedCompositor,
                autoStartRedactionScan: autoStartRedactionScan
            )
        } else {
            canvasView = AnnotationCanvasView(
                frame: selectionRect,
                backingStore: cropped,
                document: document,
                mode: .captureSelection,
                allowsScrollCapture: true,
                compositor: resolvedCompositor,
                autoStartRedactionScan: autoStartRedactionScan
            )
        }
        canvasView.layer?.borderWidth = 1.5
        canvasView.layer?.borderColor = NSColor.systemBlue.cgColor
        canvasView.delegate = self

        addSubview(canvasView, positioned: .below, relativeTo: dimensionBadgeView)
        annotationCanvasView = canvasView

        let app: NSApplication? = NSApp
        if app != nil {
            let toolbar = FloatingToolbarPanel(
                mode: .captureSelection,
                initialState: canvasView.toolbarState
            )
            toolbar.toolbarDelegate = self
            let globalRect = frameData.geometry.localAppKitRectToGlobalAppKitRect(selectionRect)
            toolbar.position(near: globalRect)
            UIFeedbackRuntime.orderFrontRegardless(toolbar)
            toolbarPanel = toolbar
        }

        window?.makeFirstResponder(canvasView)
        updateVisualLayers()
    }

    private func exitAnnotationEditing() {
        if let canvasView = annotationCanvasView {
            canvasView.teardown()
            canvasView.removeFromSuperview()
            annotationCanvasView = nil
        }
        if let toolbar = toolbarPanel {
            toolbar.dismiss()
            toolbarPanel = nil
        }
    }

    // MARK: - Layer Updates (Zero Full-Screen Repaints)

    private func updateVisualLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let activeRect = state.activeHighlightRect
        let hasCanvas = (annotationCanvasView != nil)
        let selectionVisualChanged = (lastVisualBounds != bounds)
            || (lastVisualActiveRect != activeRect)
            || (lastVisualPhase != state.phase)
            || (lastHasAnnotationCanvas != hasCanvas)

        if selectionVisualChanged {
            lastVisualBounds = bounds
            lastVisualActiveRect = activeRect
            lastVisualPhase = state.phase
            lastHasAnnotationCanvas = hasCanvas
            shapePathRebuildCountForTesting += 1

            // 1. Even-odd dim mask
            let maskPath = CGMutablePath()
            maskPath.addRect(bounds)
            if let activeRect, !activeRect.isEmpty {
                maskPath.addRect(activeRect)
            }
            dimMaskLayer.path = maskPath

            // 2. Highlight border, handles, and dimension badge
            if let activeRect, !activeRect.isEmpty {
                let isHovering = (state.phase == .hovering)
                let lineWidth: CGFloat = isHovering ? 2.5 : 1.5
                let inset = min(lineWidth * 0.5, activeRect.width * 0.5, activeRect.height * 0.5)
                borderLayer.strokeColor = (isHovering ? NSColor.cyan : NSColor.systemBlue).cgColor
                borderLayer.lineWidth = lineWidth
                borderLayer.path = CGPath(rect: activeRect.insetBy(dx: inset, dy: inset), transform: nil)

                switch state.phase {
                case .selected, .movingSelection, .resizingHandle:
                    if hasCanvas {
                        handlesLayer.path = nil
                    } else {
                        let half = Self.handleSize * 0.5
                        let handlePath = CGMutablePath()
                        for handle in SelectionHandle.allCases {
                            let center = state.handleCenter(for: handle, in: activeRect)
                            handlePath.addRect(CGRect(
                                x: center.x - half,
                                y: center.y - half,
                                width: Self.handleSize,
                                height: Self.handleSize
                            ))
                        }
                        handlesLayer.path = handlePath
                    }
                case .hovering, .draggingFreeform:
                    handlesLayer.path = nil
                }

                dimensionBadgeView.update(
                    for: activeRect,
                    geometry: frameData.geometry,
                    containerBounds: bounds
                )
            } else {
                borderLayer.path = nil
                handlesLayer.path = nil
                dimensionBadgeView.isHidden = true
            }
        }

        // 3. Lightweight 136x132 pixel loupe on active display only
        if isActiveOverlay && (state.phase == .hovering || state.phase == .draggingFreeform) {
            loupeView.update(
                cursorLocalPoint: state.cursorLocalPoint,
                geometry: frameData.geometry,
                sampledColor: currentSampledColor,
                containerBounds: bounds
            )
        } else {
            loupeView.isHidden = true
        }

        CATransaction.commit()
    }

    // MARK: - Pointer Events

    override func mouseEntered(with event: NSEvent) {
        let point = localPoint(from: event)
        if !isActiveOverlay {
            delegate?.overlayViewDidRequestHoverActivation(self)
        }
        if isActiveOverlay && state.phase == .hovering {
            refreshHover(at: point)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let point = localPoint(from: event)
        if !isActiveOverlay {
            delegate?.overlayViewDidRequestHoverActivation(self)
        }
        if isActiveOverlay && state.phase == .hovering {
            refreshHover(at: point)
        }
    }

    override func mouseDown(with event: NSEvent) {
        cancelAXHoverTask()
        let point = localPoint(from: event)
        if !isActiveOverlay {
            delegate?.overlayViewDidRequestPointerActivation(self)
        }
        if let window {
            UIFeedbackRuntime.makeKeyAndOrderFront(window)
        }
        window?.makeFirstResponder(self)

        let wasEditingSelection = (annotationCanvasView != nil)
        if wasEditingSelection {
            exitAnnotationEditing()
            state = OverlaySelectionState(displayBounds: bounds)
        }

        if !wasEditingSelection,
           event.clickCount == 2,
           state.phase == .selected,
           let selection = state.selectionRect,
           selection.contains(point) {
            completeCopySelection()
            return
        }

        if !wasEditingSelection && state.phase == .hovering {
            let preserveRefinedElementRect: Bool
            if state.granularity == .element, state.activeHighlightRect != nil {
                let dx = point.x - state.cursorLocalPoint.x
                let dy = point.y - state.cursorLocalPoint.y
                preserveRefinedElementRect = (dx * dx + dy * dy) <= (6.0 * 6.0)
            } else {
                preserveRefinedElementRect = false
            }

            if !preserveRefinedElementRect {
                let immediateGranularity: SnapGranularity = (state.granularity == .element) ? .window : state.granularity
                let snapped = snapEngine.snapRectInLocalAppKit(
                    forLocalPoint: point,
                    on: frameData.geometry,
                    granularity: immediateGranularity
                )
                state.updateHover(point: point, snappedRect: snapped)
            }
        }

        state.beginPointerDown(at: point)
        sampleColor(at: state.cursorLocalPoint)
        updateVisualLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        let point = localPoint(from: event)
        state.continuePointerDrag(to: point)
        sampleColor(at: state.cursorLocalPoint)
        updateVisualLayers()
    }

    override func mouseUp(with event: NSEvent) {
        let point = localPoint(from: event)
        let wasCreatingSelection = (state.phase == .draggingFreeform)
        state.endPointerUp(at: point)
        if state.phase == .hovering {
            refreshHover(at: point)
        } else if Self.shouldAutoCopyOnRelease(
            autoCopyOnSelection: autoCopyOnSelection,
            wasCreatingSelection: wasCreatingSelection,
            phaseAfterUp: state.phase,
            modifierFlags: event.modifierFlags
        ) {
            completeCopySelection()
        } else {
            sampleColor(at: state.cursorLocalPoint)
            if state.phase == .selected, let selectionRect = state.selectionRect {
                enterAnnotationEditing(for: selectionRect)
            } else {
                updateVisualLayers()
            }
        }
    }

    // MARK: - Keyboard Events

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard annotationCanvasView == nil,
              isActiveOverlay,
              window?.isKeyWindow == true,
              event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection(Self.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()

        if modifiers == .command {
            if key == "c" {
                completeCopySelection()
                return true
            }
            if key == "s" {
                completeSaveSelection()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if annotationCanvasView?.highRiskGuardPrompt != nil {
            annotationCanvasView?.cancelHighRiskGuard()
            return
        }
        if annotationCanvasView?.cancelActiveTextIfNeeded() == true {
            return
        }
        delegate?.overlayViewDidCancel(self)
    }

    override func keyDown(with event: NSEvent) {
        if annotationCanvasView != nil {
            super.keyDown(with: event)
            return
        }

        let modifiers = event.modifierFlags.intersection(Self.relevantModifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()

        switch event.keyCode {
        case 53: // Esc
            delegate?.overlayViewDidCancel(self)
            return

        case 48 where modifiers.isEmpty: // Tab
            if state.phase == .hovering {
                state.cycleGranularity(accessibilityEnabled: accessibilityEnabled)
                refreshHover(at: state.cursorLocalPoint)
            }
            return

        case 36 where modifiers.isEmpty, 76 where modifiers.isEmpty: // Return / keypad Enter
            if let canvasView = annotationCanvasView {
                canvasView.requestGuardedCopy()
            } else {
                completeCopySelection()
            }
            return

        case 123 where modifiers.isEmpty || modifiers == .shift: // Left arrow
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            state.nudgeSelection(dx: -step, dy: 0)
            updateVisualLayers()
            return

        case 124 where modifiers.isEmpty || modifiers == .shift: // Right arrow
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            state.nudgeSelection(dx: step, dy: 0)
            updateVisualLayers()
            return

        case 125 where modifiers.isEmpty || modifiers == .shift: // Down arrow (AppKit Y upward)
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            state.nudgeSelection(dx: 0, dy: -step)
            updateVisualLayers()
            return

        case 126 where modifiers.isEmpty || modifiers == .shift: // Up arrow (AppKit Y upward)
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            state.nudgeSelection(dx: 0, dy: step)
            updateVisualLayers()
            return

        default:
            break
        }

        if modifiers == .command {
            if key == "c" {
                if let canvasView = annotationCanvasView {
                    canvasView.requestGuardedCopy()
                } else {
                    completeCopySelection()
                }
                return
            }
            if key == "s" {
                if let canvasView = annotationCanvasView {
                    canvasView.requestGuardedSave()
                } else {
                    completeSaveSelection()
                }
                return
            }
        } else if modifiers.isEmpty {
            if key == "c" {
                if let sampled = currentSampledColor {
                    delegate?.overlayView(self, didCopyHex: sampled.hexString)
                }
                return
            }
            if key == "o" {
                if let (backing, _) = currentCroppedSelection() {
                    delegate?.overlayView(self, didRequestOCR: backing)
                }
                return
            }
            if key == "t" {
                completePinSelection()
                return
            }
            if key == "l" {
                requestScrollCaptureSelection()
                return
            }
        }

        super.keyDown(with: event)
    }

    // MARK: - Helpers

    private func localPoint(from event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func cancelAXHoverTask() {
        axHoverTask?.cancel()
        axHoverTask = nil
    }

    private func refreshHover(at localPoint: CGPoint) {
        cancelAXHoverTask()

        // Always resolve window/full-display snap synchronously (< 0.1 ms) so mouse tracking never stalls.
        let immediateGranularity: SnapGranularity = (state.granularity == .element) ? .window : state.granularity
        let snapped = snapEngine.snapRectInLocalAppKit(
            forLocalPoint: localPoint,
            on: frameData.geometry,
            granularity: immediateGranularity
        )
        state.updateHover(point: localPoint, snappedRect: snapped)
        sampleColor(at: state.cursorLocalPoint)
        updateVisualLayers()

        guard state.granularity == .element, isActiveOverlay, state.phase == .hovering else {
            return
        }

        let queryPoint = localPoint
        let shouldSkipDebounce: Bool
        if let previousPoint = lastAXQueryPoint {
            let dx = queryPoint.x - previousPoint.x
            let dy = queryPoint.y - previousPoint.y
            shouldSkipDebounce = (dx * dx + dy * dy) > (64.0 * 64.0)
        } else {
            shouldSkipDebounce = true
        }

        let engine = snapEngine
        let geometry = frameData.geometry
        axHoverTask = Task { @MainActor [weak self] in
            if !shouldSkipDebounce {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard !Task.isCancelled, let self else { return }
            self.lastAXQueryPoint = queryPoint
            guard let axRect = await engine.resolveElementSnapRectAsync(
                forLocalPoint: queryPoint,
                on: geometry
            ) else {
                return
            }
            guard !Task.isCancelled,
                  self.isActiveOverlay,
                  self.state.phase == .hovering,
                  self.state.granularity == .element else {
                return
            }
            let currentPoint = self.state.cursorLocalPoint
            let dx = currentPoint.x - queryPoint.x
            let dy = currentPoint.y - queryPoint.y
            guard (dx * dx + dy * dy) <= (6.0 * 6.0) else {
                return
            }
            self.state.updateHover(point: currentPoint, snappedRect: axRect)
            self.updateVisualLayers()
        }
    }

    private func sampleColor(at localPoint: CGPoint) {
        let pixelPoint = frameData.geometry.localAppKitPointToPixelPoint(localPoint)
        currentSampledColor = pixelSampler?.sample(atPixel: pixelPoint)
    }

    private func completeCopySelection() {
        if let canvasView = annotationCanvasView {
            canvasView.commitActiveTextIfNeeded()
            do {
                let composited = try canvasView.compositedBackingStore()
                delegate?.overlayView(self, didCompleteCopy: composited)
            } catch {
                handleCompositingFailure(error, action: "copy")
            }
            return
        }
        guard let (backing, _) = currentCroppedSelection() else { return }
        delegate?.overlayView(self, didCompleteCopy: backing)
    }

    private func completeSaveSelection() {
        if let canvasView = annotationCanvasView {
            canvasView.commitActiveTextIfNeeded()
            do {
                let composited = try canvasView.compositedBackingStore()
                delegate?.overlayView(self, didCompleteSave: composited)
            } catch {
                handleCompositingFailure(error, action: "save")
            }
            return
        }
        guard let (backing, _) = currentCroppedSelection() else { return }
        delegate?.overlayView(self, didCompleteSave: backing)
    }

    private func completePinSelection() {
        guard let (backing, document, globalFrame) = currentCroppedSelectionWithDocument() else { return }
        delegate?.overlayView(self, didCompletePin: backing, document: document, globalFrame: globalFrame)
    }

    private func requestScrollCaptureSelection() {
        guard let localRect = state.selectionRect ?? state.activeHighlightRect,
              localRect.width >= 32,
              localRect.height >= 32 else {
            return
        }
        let pixelRect = frameData.geometry.localAppKitRectToPixelRect(localRect)
        guard let initialBacking = frameData.backingStore.cropped(to: pixelRect) else {
            return
        }
        delegate?.overlayView(
            self,
            didRequestScrollCaptureFor: localRect,
            geometry: frameData.geometry,
            initialFrame: initialBacking
        )
    }

    private func handleCompositingFailure(_ error: any Error, action: String) {
        delegate?.overlayView(self, didFailCompositing: error, action: action)
        let detail = (error as? LocalizedError)?.errorDescription
            ?? "Compositing failed; \(action) blocked."
        HUDToastController.shared.show(message: detail, symbol: "exclamationmark.triangle", duration: 2.5)
        UIFeedbackRuntime.beep()
    }

    // MARK: - AnnotationCanvasViewDelegate

    func annotationCanvas(_ view: AnnotationCanvasView, didUpdateDocument document: CanvasDocument) {
        // Document stays live inside AnnotationCanvasView until export or unflattened pin handoff.
    }

    func annotationCanvas(_ view: AnnotationCanvasView, didChangeToolbarState state: AnnotationToolbarState) {
        toolbarPanel?.update(state: state)
    }

    func annotationCanvasDidRequestCopy(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        completeCopySelection()
    }

    func annotationCanvasDidRequestSave(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        completeSaveSelection()
    }

    func annotationCanvasDidRequestPin(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        completePinSelection()
    }

    func annotationCanvasDidRequestFinish(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        delegate?.overlayViewDidCancel(self)
    }

    func annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        do {
            let composited = try view.compositedBackingStore()
            delegate?.overlayView(self, didRequestOCR: composited)
        } catch {
            handleCompositingFailure(error, action: "OCR")
        }
    }

    func annotationCanvasDidRequestScrollCapture(_ view: AnnotationCanvasView) {
        guard annotationCanvasView === view else { return }
        requestScrollCaptureSelection()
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
        if !canvasView.redactionScanState.isVerifiedSucceeded(forDocumentID: canvasView.document.id) {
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

    func toolbarDidRequestScrollCapture() {
        requestScrollCaptureSelection()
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
        completePinSelection()
    }

    func toolbarDidRequestSave() {
        if let canvasView = annotationCanvasView {
            canvasView.requestGuardedSave()
        } else {
            completeSaveSelection()
        }
    }

    func toolbarDidRequestCopy() {
        if let canvasView = annotationCanvasView {
            canvasView.requestGuardedCopy()
        } else {
            completeCopySelection()
        }
    }

    func toolbarDidRequestFinish() {
        delegate?.overlayViewDidCancel(self)
    }
}
