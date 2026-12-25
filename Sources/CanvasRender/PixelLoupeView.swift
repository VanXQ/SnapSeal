import AppKit
import CanvasModel
import CoreGraphics
import Foundation

/// Lightweight pill view (~100x22 pt) rendering the active selection's physical pixel dimensions.
@MainActor
final class DimensionBadgeView: NSView {
    private static let horizontalPadding: CGFloat = 7
    private static let verticalPadding: CGFloat = 3
    private static let edgeMargin: CGFloat = 6

    private var labelText: String = ""
    private var attributedText = NSAttributedString()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func update(for rect: CGRect, geometry: DisplayGeometry, containerBounds: CGRect) {
        let pixelRect = geometry.localAppKitRectToPixelRect(rect)
        let pixelWidth = max(1, Int(round(pixelRect.width)))
        let pixelHeight = max(1, Int(round(pixelRect.height)))
        let nextText = "\(pixelWidth) × \(pixelHeight) px"

        if nextText != labelText {
            labelText = nextText
            attributedText = NSAttributedString(
                string: nextText,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.white
                ]
            )
            needsDisplay = true
        }

        let textSize = attributedText.size()
        let badgeSize = CGSize(
            width: ceil(textSize.width) + Self.horizontalPadding * 2,
            height: ceil(textSize.height) + Self.verticalPadding * 2
        )

        let margin = Self.edgeMargin
        var originX = rect.minX
        var originY = rect.maxY + margin
        if originY + badgeSize.height > containerBounds.maxY - margin {
            originY = rect.maxY - badgeSize.height - margin
            originX = rect.minX + margin
        }

        let maxX = max(containerBounds.minX + margin, containerBounds.maxX - badgeSize.width - margin)
        let maxY = max(containerBounds.minY + margin, containerBounds.maxY - badgeSize.height - margin)
        originX = min(max(originX, containerBounds.minX + margin), maxX)
        originY = min(max(originY, containerBounds.minY + margin), maxY)

        frame = CGRect(origin: CGPoint(x: round(originX), y: round(originY)), size: badgeSize)
        isHidden = false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let pillPath = CGPath(roundedRect: bounds, cornerWidth: 4, cornerHeight: 4, transform: nil)

        context.saveGState()
        context.addPath(pillPath)
        context.setFillColor(NSColor(white: 0.08, alpha: 0.84).cgColor)
        context.fillPath()

        context.addPath(pillPath)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        context.setLineWidth(0.75)
        context.strokePath()
        context.restoreGState()

        attributedText.draw(at: CGPoint(x: Self.horizontalPadding, y: Self.verticalPadding))
    }
}

/// Lightweight 136x132 pt loupe view so mouse movement only repaints a tiny tile instead of a full 5K display.
@MainActor
final class PixelLoupeView: NSView {
    static let cardSize = CGSize(width: 136, height: 132)
    private static let previewHeight: CGFloat = 88
    private static let gridColumns: Int = 17
    private static let gridRows: Int = 11
    private static let cursorOffset: CGFloat = 20
    private static let edgeMargin: CGFloat = 10

    private var backingStore: ImageBackingStore?
    private var pixelX: Int = 0
    private var pixelY: Int = 0
    private var sampledColor: SampledPixelColor?

    init(backingStore: ImageBackingStore) {
        self.backingStore = backingStore
        super.init(frame: CGRect(origin: .zero, size: Self.cardSize))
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

    func teardown() {
        backingStore = nil
        sampledColor = nil
        isHidden = true
    }

    func update(
        cursorLocalPoint cursor: CGPoint,
        geometry: DisplayGeometry,
        sampledColor: SampledPixelColor?,
        containerBounds: CGRect
    ) {
        guard let backingStore else {
            isHidden = true
            return
        }
        let imageWidth = backingStore.cgImage.width
        let imageHeight = backingStore.cgImage.height
        guard imageWidth > 0, imageHeight > 0 else {
            isHidden = true
            return
        }

        let pixelPoint = geometry.localAppKitPointToPixelPoint(cursor)
        guard pixelPoint.x.isFinite, pixelPoint.y.isFinite else {
            isHidden = true
            return
        }

        let px = Int(min(max(0, floor(pixelPoint.x)), CGFloat(imageWidth - 1)))
        let py = Int(min(max(0, floor(pixelPoint.y)), CGFloat(imageHeight - 1)))

        let cardSize = Self.cardSize
        let margin = Self.edgeMargin
        var cardX = cursor.x + Self.cursorOffset
        if cardX + cardSize.width > containerBounds.maxX - margin {
            cardX = cursor.x - cardSize.width - Self.cursorOffset
        }
        var cardY = cursor.y - cardSize.height - Self.cursorOffset
        if cardY < containerBounds.minY + margin {
            cardY = cursor.y + Self.cursorOffset
        }

        let maxCardX = max(containerBounds.minX + margin, containerBounds.maxX - cardSize.width - margin)
        let maxCardY = max(containerBounds.minY + margin, containerBounds.maxY - cardSize.height - margin)
        cardX = min(max(cardX, containerBounds.minX + margin), maxCardX)
        cardY = min(max(cardY, containerBounds.minY + margin), maxCardY)

        frame = CGRect(origin: CGPoint(x: round(cardX), y: round(cardY)), size: cardSize)

        let contentChanged = (px != pixelX || py != pixelY || sampledColor != self.sampledColor || isHidden)
        pixelX = px
        pixelY = py
        self.sampledColor = sampledColor
        isHidden = false

        if contentChanged {
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty,
              let backingStore,
              let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        let backingImage = backingStore.cgImage
        let imageWidth = backingImage.width
        let imageHeight = backingImage.height
        guard imageWidth > 0, imageHeight > 0 else { return }

        let cardRect = bounds
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        let previewRect = CGRect(
            x: cardRect.minX,
            y: cardRect.maxY - Self.previewHeight,
            width: cardRect.width,
            height: Self.previewHeight
        )
        let footerRect = CGRect(
            x: cardRect.minX,
            y: cardRect.minY,
            width: cardRect.width,
            height: cardRect.height - Self.previewHeight
        )

        context.saveGState()
        context.addPath(cardPath)
        context.clip()

        context.setFillColor(NSColor(white: 0.08, alpha: 1.0).cgColor)
        context.fill(previewRect)

        // Exact 17x11 square pixel grid (8x8 pt per cell) without stretching edge pixels
        let gridColumns = Self.gridColumns
        let gridRows = Self.gridRows
        let radiusX = gridColumns / 2
        let radiusY = gridRows / 2
        let srcMinX = max(0, pixelX - radiusX)
        let srcMaxX = min(imageWidth, pixelX + radiusX + 1)
        let srcMinY = max(0, pixelY - radiusY)
        let srcMaxY = min(imageHeight, pixelY + radiusY + 1)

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
                let colStart = srcMinX - (pixelX - radiusX)
                let colCount = srcMaxX - srcMinX
                let rowStartFromTop = srcMinY - (pixelY - radiusY)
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

        let sampled = sampledColor
            ?? LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: pixelX, y: pixelY))
        let hexString = sampled?.hexString ?? "#000000"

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

        let primaryLine = NSAttributedString(
            string: "\(pixelX), \(pixelY)  \(hexString)",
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

        context.saveGState()
        context.addPath(cardPath)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
        context.setLineWidth(1.0)
        context.strokePath()
        context.restoreGState()
    }
}
