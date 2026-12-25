import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation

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

@MainActor
final class CaptureOverlayView: NSView {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let loupeCardSize = CGSize(width: 136, height: 132)
    private static let loupePreviewHeight: CGFloat = 88
    private static let loupeGridColumns: Int = 17
    private static let loupeGridRows: Int = 11
    private static let loupeCursorOffset: CGFloat = 20
    private static let loupeEdgeMargin: CGFloat = 10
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
        super.init(frame: localBounds)
        wantsLayer = true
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
            needsDisplay = true
        } else {
            if state.phase == .hovering {
                state.updateHover(point: state.cursorLocalPoint, snappedRect: .zero)
                currentSampledColor = nil
            }
            needsDisplay = true
        }
    }

    func resetToHovering() {
        state = OverlaySelectionState(displayBounds: bounds)
        currentSampledColor = nil
        needsDisplay = true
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

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }

        // 1. Frozen native-resolution display capture
        context.saveGState()
        context.interpolationQuality = .none
        context.draw(frameData.backingStore.cgImage, in: bounds)
        context.restoreGState()

        let activeRect = state.activeHighlightRect

        // 2. Dim mask outside active selection/hover highlight
        context.saveGState()
        context.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
        if let activeRect, !activeRect.isEmpty {
            let maskPath = CGMutablePath()
            maskPath.addRect(bounds)
            maskPath.addRect(activeRect)
            context.addPath(maskPath)
            context.fillPath(using: .evenOdd)
        } else {
            context.fill(bounds)
        }
        context.restoreGState()

        if let activeRect, !activeRect.isEmpty {
            // 3. Crisp highlight border
            drawHighlightBorder(for: activeRect, in: context)

            // 4. Eight resize handles when selected / moving / resizing
            switch state.phase {
            case .selected, .movingSelection, .resizingHandle:
                drawResizeHandles(for: activeRect, in: context)
            case .hovering, .draggingFreeform:
                break
            }

            // 5. Physical pixel dimension badge
            drawDimensionBadge(for: activeRect, in: context)
        }

        // 6. Pixel loupe on the active display during hovering / freeform drag
        if isActiveOverlay && (state.phase == .hovering || state.phase == .draggingFreeform) {
            drawPixelLoupe(in: context)
        }
    }

    private func drawHighlightBorder(for rect: CGRect, in context: CGContext) {
        let isHovering = state.phase == .hovering
        let lineWidth: CGFloat = isHovering ? 2.5 : 1.5
        let color: NSColor = isHovering ? .cyan : .systemBlue
        let inset = min(lineWidth * 0.5, rect.width * 0.5, rect.height * 0.5)
        let strokeRect = rect.insetBy(dx: inset, dy: inset)

        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.stroke(strokeRect)
        context.restoreGState()
    }

    private func drawResizeHandles(for rect: CGRect, in context: CGContext) {
        let half = Self.handleSize * 0.5
        context.saveGState()
        context.setFillColor(NSColor.white.cgColor)
        context.setStrokeColor(NSColor.systemBlue.cgColor)
        context.setLineWidth(1.25)

        for handle in SelectionHandle.allCases {
            let center = state.handleCenter(for: handle, in: rect)
            let handleRect = CGRect(
                x: center.x - half,
                y: center.y - half,
                width: Self.handleSize,
                height: Self.handleSize
            )
            context.fill(handleRect)
            context.stroke(handleRect)
        }
        context.restoreGState()
    }

    private func drawDimensionBadge(for rect: CGRect, in context: CGContext) {
        let pixelRect = frameData.geometry.localAppKitRectToPixelRect(rect)
        let pixelWidth = max(1, Int(round(pixelRect.width)))
        let pixelHeight = max(1, Int(round(pixelRect.height)))
        let text = "\(pixelWidth) × \(pixelHeight) px"

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let textSize = attributed.size()

        let hPad: CGFloat = 7
        let vPad: CGFloat = 3
        let badgeSize = CGSize(
            width: ceil(textSize.width) + hPad * 2,
            height: ceil(textSize.height) + vPad * 2
        )

        let margin: CGFloat = 6
        var originX = rect.minX
        var originY = rect.maxY + margin
        if originY + badgeSize.height > bounds.maxY - margin {
            originY = rect.maxY - badgeSize.height - margin
            originX = rect.minX + margin
        }

        let maxX = max(bounds.minX + margin, bounds.maxX - badgeSize.width - margin)
        let maxY = max(bounds.minY + margin, bounds.maxY - badgeSize.height - margin)
        originX = min(max(originX, bounds.minX + margin), maxX)
        originY = min(max(originY, bounds.minY + margin), maxY)

        let badgeRect = CGRect(origin: CGPoint(x: originX, y: originY), size: badgeSize)
        let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)

        context.saveGState()
        context.addPath(pillPath)
        context.setFillColor(NSColor(white: 0.08, alpha: 0.84).cgColor)
        context.fillPath()

        context.addPath(pillPath)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(0.75)
        context.strokePath()
        context.restoreGState()

        attributed.draw(at: CGPoint(x: badgeRect.minX + hPad, y: badgeRect.minY + vPad))
    }

    private func drawPixelLoupe(in context: CGContext) {
        let backingImage = frameData.backingStore.cgImage
        let imageWidth = backingImage.width
        let imageHeight = backingImage.height
        guard imageWidth > 0, imageHeight > 0 else { return }

        let cursor = state.cursorLocalPoint
        let pixelPoint = frameData.geometry.localAppKitPointToPixelPoint(cursor)
        guard pixelPoint.x.isFinite, pixelPoint.y.isFinite else { return }

        let px = Int(min(max(0, floor(pixelPoint.x)), CGFloat(imageWidth - 1)))
        let py = Int(min(max(0, floor(pixelPoint.y)), CGFloat(imageHeight - 1)))

        let cardSize = Self.loupeCardSize
        let margin = Self.loupeEdgeMargin
        var cardX = cursor.x + Self.loupeCursorOffset
        if cardX + cardSize.width > bounds.maxX - margin {
            cardX = cursor.x - cardSize.width - Self.loupeCursorOffset
        }
        var cardY = cursor.y - cardSize.height - Self.loupeCursorOffset
        if cardY < bounds.minY + margin {
            cardY = cursor.y + Self.loupeCursorOffset
        }

        let maxCardX = max(bounds.minX + margin, bounds.maxX - cardSize.width - margin)
        let maxCardY = max(bounds.minY + margin, bounds.maxY - cardSize.height - margin)
        cardX = min(max(cardX, bounds.minX + margin), maxCardX)
        cardY = min(max(cardY, bounds.minY + margin), maxCardY)

        let cardRect = CGRect(origin: CGPoint(x: round(cardX), y: round(cardY)), size: cardSize)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        let previewRect = CGRect(
            x: cardRect.minX,
            y: cardRect.maxY - Self.loupePreviewHeight,
            width: cardRect.width,
            height: Self.loupePreviewHeight
        )
        let footerRect = CGRect(
            x: cardRect.minX,
            y: cardRect.minY,
            width: cardRect.width,
            height: cardRect.height - Self.loupePreviewHeight
        )

        context.saveGState()
        context.addPath(cardPath)
        context.clip()

        // Dark background for preview area (visible outside display bounds at edges)
        context.setFillColor(NSColor(white: 0.08, alpha: 1.0).cgColor)
        context.fill(previewRect)

        // Exact 17x11 square pixel grid (8x8 pt per cell) without stretching edge pixels
        let gridColumns = Self.loupeGridColumns
        let gridRows = Self.loupeGridRows
        let radiusX = gridColumns / 2
        let radiusY = gridRows / 2
        let srcMinX = max(0, px - radiusX)
        let srcMaxX = min(imageWidth, px + radiusX + 1)
        let srcMinY = max(0, py - radiusY)
        let srcMaxY = min(imageHeight, py + radiusY + 1)

        let cellWidth = previewRect.width / CGFloat(gridColumns)
        let cellHeight = previewRect.height / CGFloat(gridRows)

        if srcMaxX > srcMinX && srcMaxY > srcMinY {
            let cropRect = CGRect(
                x: srcMinX,
                y: srcMinY,
                width: srcMaxX - srcMinX,
                height: srcMaxY - srcMinY
            )
            if let cropped = backingImage.cropping(to: cropRect) {
                let colStart = srcMinX - (px - radiusX)
                let colCount = srcMaxX - srcMinX
                let rowStartFromTop = srcMinY - (py - radiusY)
                let rowEndFromTop = rowStartFromTop + (srcMaxY - srcMinY)

                let destX = previewRect.minX + CGFloat(colStart) * cellWidth
                let destWidth = CGFloat(colCount) * cellWidth
                let destMaxY = previewRect.maxY - CGFloat(rowStartFromTop) * cellHeight
                let destMinY = previewRect.maxY - CGFloat(rowEndFromTop) * cellHeight
                let destRect = CGRect(
                    x: destX,
                    y: destMinY,
                    width: destWidth,
                    height: destMaxY - destMinY
                )

                context.saveGState()
                context.interpolationQuality = .none
                context.draw(cropped, in: destRect)
                context.restoreGState()
            }
        }

        // Crosshair centered on the sampled physical pixel cell
        let centerCell = CGRect(
            x: previewRect.minX + CGFloat(radiusX) * cellWidth,
            y: previewRect.minY + CGFloat(radiusY) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )
        context.setStrokeColor(NSColor.cyan.withAlphaComponent(0.75).cgColor)
        context.setLineWidth(1.0)
        context.beginPath()
        context.move(to: CGPoint(x: previewRect.minX, y: centerCell.midY))
        context.addLine(to: CGPoint(x: centerCell.minX, y: centerCell.midY))
        context.move(to: CGPoint(x: centerCell.maxX, y: centerCell.midY))
        context.addLine(to: CGPoint(x: previewRect.maxX, y: centerCell.midY))
        context.move(to: CGPoint(x: centerCell.midX, y: previewRect.minY))
        context.addLine(to: CGPoint(x: centerCell.midX, y: centerCell.minY))
        context.move(to: CGPoint(x: centerCell.midX, y: centerCell.maxY))
        context.addLine(to: CGPoint(x: centerCell.midX, y: previewRect.maxY))
        context.strokePath()

        context.setStrokeColor(NSColor.black.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(1.5)
        context.stroke(centerCell.insetBy(dx: -0.5, dy: -0.5))
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.0)
        context.stroke(centerCell)

        // Footer panel
        context.setFillColor(NSColor(white: 0.09, alpha: 0.92).cgColor)
        context.fill(footerRect)

        context.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        context.setLineWidth(1.0)
        context.beginPath()
        context.move(to: CGPoint(x: footerRect.minX, y: footerRect.maxY - 0.5))
        context.addLine(to: CGPoint(x: footerRect.maxX, y: footerRect.maxY - 0.5))
        context.strokePath()

        let sampled = currentSampledColor
            ?? LoupePixelSampler.sample(in: frameData.backingStore, atPixel: CGPoint(x: px, y: py))
        let hexString = sampled?.hexString ?? "#000000"

        // Color swatch
        let swatchRect = CGRect(x: footerRect.minX + 8, y: footerRect.maxY - 17, width: 9, height: 9)
        if let sampled {
            context.setFillColor(
                NSColor(
                    srgbRed: CGFloat(sampled.red) / 255.0,
                    green: CGFloat(sampled.green) / 255.0,
                    blue: CGFloat(sampled.blue) / 255.0,
                    alpha: 1.0
                ).cgColor
            )
        } else {
            context.setFillColor(NSColor.black.cgColor)
        }
        context.fill(swatchRect)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.45).cgColor)
        context.setLineWidth(0.75)
        context.stroke(swatchRect)

        // Footer text lines
        let primaryLine = NSAttributedString(
            string: "\(px), \(py)  \(hexString)",
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 9.0, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
        )
        primaryLine.draw(at: CGPoint(x: swatchRect.maxX + 4, y: footerRect.maxY - 19))

        let hintLine = NSAttributedString(
            string: "C: Copy HEX  Tab: Snap",
            attributes: [
                .font: NSFont.systemFont(ofSize: 8.5, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.72)
            ]
        )
        hintLine.draw(at: CGPoint(x: footerRect.minX + 8, y: footerRect.minY + 7))

        context.restoreGState()

        // Outer card border
        context.saveGState()
        context.addPath(cardPath)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
        context.setLineWidth(1.0)
        context.strokePath()
        context.restoreGState()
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
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = localPoint(from: event)
        state.continuePointerDrag(to: point)
        sampleColor(at: state.cursorLocalPoint)
        needsDisplay = true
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
            needsDisplay = true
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
            needsDisplay = true
            return

        case 124 where modifiers.isEmpty || modifiers == .shift: // Right arrow
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            state.nudgeSelection(dx: step, dy: 0)
            needsDisplay = true
            return

        case 125 where modifiers.isEmpty || modifiers == .shift: // Down arrow (AppKit Y upward)
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            state.nudgeSelection(dx: 0, dy: -step)
            needsDisplay = true
            return

        case 126 where modifiers.isEmpty || modifiers == .shift: // Up arrow (AppKit Y upward)
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            state.nudgeSelection(dx: 0, dy: step)
            needsDisplay = true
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
        needsDisplay = true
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
