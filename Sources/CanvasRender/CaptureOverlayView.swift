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
    func overlayView(_ view: CaptureOverlayView, didCompletePin backing: ImageBackingStore, globalFrame: CGRect)
    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String)
    func overlayViewDidCancel(_ view: CaptureOverlayView)
}

/// Zero-copy layered overlay view: hosts the frozen display CGImage directly on a static CALayer
/// and renders dim mask, selection border, handles, dimension badge, and pixel loupe as lightweight
/// vector/tile layers so mouse movement never allocates or repaints a full-screen 5K backing store.
@MainActor
final class CaptureOverlayView: NSView {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let handleSize: CGFloat = 7

    let frameData: CapturedDisplayFrame
    let snapEngine: WindowSnapEngine
    let accessibilityEnabled: Bool
    let autoCopyOnSelection: Bool
    private(set) var state: OverlaySelectionState
    private(set) var currentSampledColor: SampledPixelColor?
    private(set) var isActiveOverlay: Bool = false
    private var trackingAreaRef: NSTrackingArea?
    weak var delegate: (any CaptureOverlayViewDelegate)?

    private let backgroundLayer = CALayer()
    private let dimMaskLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    private let dimensionBadgeView = DimensionBadgeView(frame: .zero)
    private let loupeView: PixelLoupeView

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

    private func configureLayerHierarchy(bounds: CGRect) {
        guard let hostLayer = layer else { return }
        hostLayer.isOpaque = true

        backgroundLayer.frame = bounds
        backgroundLayer.isOpaque = true
        backgroundLayer.contents = frameData.backingStore.cgImage
        backgroundLayer.contentsScale = frameData.backingStore.scaleFactor
        backgroundLayer.contentsGravity = .resize
        backgroundLayer.magnificationFilter = .nearest
        backgroundLayer.minificationFilter = .nearest
        backgroundLayer.zPosition = -4
        hostLayer.addSublayer(backgroundLayer)

        dimMaskLayer.frame = bounds
        dimMaskLayer.fillRule = .evenOdd
        dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(0.38).cgColor
        dimMaskLayer.zPosition = -3
        hostLayer.addSublayer(dimMaskLayer)

        borderLayer.frame = bounds
        borderLayer.fillColor = nil
        borderLayer.zPosition = -2
        hostLayer.addSublayer(borderLayer)

        handlesLayer.frame = bounds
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
        delegate = nil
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
            if state.phase == .hovering {
                state.updateHover(point: state.cursorLocalPoint, snappedRect: .zero)
                currentSampledColor = nil
            }
            updateVisualLayers()
        }
    }

    func resetToHovering() {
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

    // MARK: - Layer Updates (Zero Full-Screen Repaints)

    private func updateVisualLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let activeRect = state.activeHighlightRect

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
        let point = localPoint(from: event)
        if !isActiveOverlay {
            delegate?.overlayViewDidRequestPointerActivation(self)
        }
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)

        if event.clickCount == 2,
           state.phase == .selected,
           let selection = state.selectionRect,
           selection.contains(point) {
            completeCopySelection()
            return
        }

        if state.phase == .hovering {
            refreshHover(at: point)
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
        } else if autoCopyOnSelection && wasCreatingSelection && state.phase == .selected {
            completeCopySelection()
        } else {
            sampleColor(at: state.cursorLocalPoint)
            updateVisualLayers()
        }
    }

    // MARK: - Keyboard Events

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isActiveOverlay,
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
        delegate?.overlayViewDidCancel(self)
    }

    override func keyDown(with event: NSEvent) {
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
            completeCopySelection()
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
                completeCopySelection()
                return
            }
            if key == "s" {
                completeSaveSelection()
                return
            }
        } else if modifiers.isEmpty {
            if key == "c" {
                if let sampled = currentSampledColor {
                    delegate?.overlayView(self, didCopyHex: sampled.hexString)
                }
                return
            }
            if key == "t" {
                completePinSelection()
                return
            }
        }

        super.keyDown(with: event)
    }

    // MARK: - Helpers

    private func localPoint(from event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func refreshHover(at localPoint: CGPoint) {
        let snapped = snapEngine.snapRectInLocalAppKit(
            forLocalPoint: localPoint,
            on: frameData.geometry,
            granularity: state.granularity
        )
        state.updateHover(point: localPoint, snappedRect: snapped)
        sampleColor(at: state.cursorLocalPoint)
        updateVisualLayers()
    }

    private func sampleColor(at localPoint: CGPoint) {
        let pixelPoint = frameData.geometry.localAppKitPointToPixelPoint(localPoint)
        currentSampledColor = LoupePixelSampler.sample(
            in: frameData.backingStore,
            atPixel: pixelPoint
        )
    }

    private func completeCopySelection() {
        guard let (backing, _) = currentCroppedSelection() else { return }
        delegate?.overlayView(self, didCompleteCopy: backing)
    }

    private func completeSaveSelection() {
        guard let (backing, _) = currentCroppedSelection() else { return }
        delegate?.overlayView(self, didCompleteSave: backing)
    }

    private func completePinSelection() {
        guard let (backing, globalFrame) = currentCroppedSelection() else { return }
        delegate?.overlayView(self, didCompletePin: backing, globalFrame: globalFrame)
    }
}
