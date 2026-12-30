import AppKit
import CanvasModel
import CoreGraphics
import Foundation
import QuartzCore

/// Lightweight pill view (~100x22 pt) rendering the active selection's physical pixel dimensions.
@MainActor
final class DimensionBadgeView: NSView {
    private static let horizontalPadding: CGFloat = 7
    private static let verticalPadding: CGFloat = 3
    private static let edgeMargin: CGFloat = 6

    private var labelText: String = ""
    private var attributedText = NSAttributedString()
    private var cachedTextSize: CGSize = .zero
    private var lastAppliedFrame: CGRect = .zero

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
            cachedTextSize = attributedText.size()
            needsDisplay = true
        }

        let badgeSize = CGSize(
            width: ceil(cachedTextSize.width) + Self.horizontalPadding * 2,
            height: ceil(cachedTextSize.height) + Self.verticalPadding * 2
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

        let nextFrame = CGRect(origin: CGPoint(x: round(originX), y: round(originY)), size: badgeSize)
        if lastAppliedFrame != nextFrame {
            lastAppliedFrame = nextFrame
            frame = nextFrame
        }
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

/// GPU-composited 136x132 pt pixel loupe backed purely by `CALayer.contentsRect` and static vector/text layers.
/// Zero CPU `draw(_:)` repaints or `CGImage.cropping(to:)` calls occur during cursor tracking.
@MainActor
final class PixelLoupeView: NSView {
    static let cardSize = CGSize(width: 136, height: 132)
    private static let previewHeight: CGFloat = 88
    private static let gridColumns: Int = 17
    private static let gridRows: Int = 11
    private static let cursorOffset: CGFloat = 20
    private static let edgeMargin: CGFloat = 10

    private var backingStore: ImageBackingStore?
    private var lastPixelX: Int?
    private var lastPixelY: Int?
    private var lastSampledColor: SampledPixelColor?
    private var lastPrimaryText: String?

    private let cardLayer = CALayer()
    private let previewContainerLayer = CALayer()
    private let magnifiedImageLayer = CALayer()
    private let crosshairLayer = CAShapeLayer()
    private let centerCellOuterLayer = CAShapeLayer()
    private let centerCellInnerLayer = CAShapeLayer()
    private let footerLayer = CALayer()
    private let dividerLayer = CALayer()
    private let swatchLayer = CALayer()
    private let primaryTextLayer = CATextLayer()
    private let hintTextLayer = CATextLayer()

    /// Computes the destination frame (inside non-flipped AppKit `previewBounds`) and normalized
    /// CoreAnimation `contentsRect` (bottom-left Y=0 -> image bottom, Y=1 -> image top) for an
    /// exact nearest-neighbor pixel grid centered on `(pixelX, pixelY)` without edge stretching.
    internal nonisolated static func computePreviewGeometry(
        pixelX: Int,
        pixelY: Int,
        imageWidth: Int,
        imageHeight: Int,
        previewBounds: CGRect,
        gridColumns: Int = 17,
        gridRows: Int = 11
    ) -> (destFrame: CGRect, contentsRect: CGRect)? {
        guard imageWidth > 0,
              imageHeight > 0,
              gridColumns > 0,
              gridRows > 0,
              previewBounds.width > 0,
              previewBounds.height > 0 else {
            return nil
        }

        let radiusX = gridColumns / 2
        let radiusY = gridRows / 2
        let srcMinX = max(0, pixelX - radiusX)
        let srcMaxX = min(imageWidth, pixelX + radiusX + 1)
        let srcMinY = max(0, pixelY - radiusY)
        let srcMaxY = min(imageHeight, pixelY + radiusY + 1)

        guard srcMaxX > srcMinX, srcMaxY > srcMinY else {
            return nil
        }

        let cellWidth = previewBounds.width / CGFloat(gridColumns)
        let cellHeight = previewBounds.height / CGFloat(gridRows)

        let colStart = srcMinX - (pixelX - radiusX)
        let colCount = srcMaxX - srcMinX
        let rowStartFromTop = srcMinY - (pixelY - radiusY)
        let rowEndFromTop = rowStartFromTop + (srcMaxY - srcMinY)

        let destX = previewBounds.minX + CGFloat(colStart) * cellWidth
        let destWidth = CGFloat(colCount) * cellWidth
        let destMaxY = previewBounds.maxY - CGFloat(rowStartFromTop) * cellHeight
        let destMinY = previewBounds.maxY - CGFloat(rowEndFromTop) * cellHeight
        let destFrame = CGRect(
            x: destX,
            y: destMinY,
            width: destWidth,
            height: destMaxY - destMinY
        )

        let invW = 1.0 / CGFloat(imageWidth)
        let invH = 1.0 / CGFloat(imageHeight)
        let contentsRect = CGRect(
            x: CGFloat(srcMinX) * invW,
            y: CGFloat(imageHeight - srcMaxY) * invH,
            width: CGFloat(srcMaxX - srcMinX) * invW,
            height: CGFloat(srcMaxY - srcMinY) * invH
        )

        return (destFrame: destFrame, contentsRect: contentsRect)
    }

    init(backingStore: ImageBackingStore) {
        self.backingStore = backingStore
        super.init(frame: CGRect(origin: .zero, size: Self.cardSize))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        isHidden = true
        configureLayerHierarchy(backingImage: backingStore.cgImage)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        primaryTextLayer.contentsScale = scale
        hintTextLayer.contentsScale = scale
        crosshairLayer.contentsScale = scale
        centerCellOuterLayer.contentsScale = scale
        centerCellInnerLayer.contentsScale = scale
        CATransaction.commit()
    }

    func teardown() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        magnifiedImageLayer.contents = nil
        magnifiedImageLayer.isHidden = true
        CATransaction.commit()

        backingStore = nil
        lastPixelX = nil
        lastPixelY = nil
        lastSampledColor = nil
        lastPrimaryText = nil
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

        let pixelChanged = (px != lastPixelX || py != lastPixelY)
        let resolvedColor = sampledColor
            ?? LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: px, y: py))
        let colorChanged = (resolvedColor != lastSampledColor)
        let hexString = resolvedColor?.hexString ?? "#000000"
        let nextPrimaryText = "\(px), \(py)  \(hexString)"
        let textChanged = (nextPrimaryText != lastPrimaryText)

        if pixelChanged || colorChanged || textChanged || isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            if pixelChanged {
                if let geom = Self.computePreviewGeometry(
                    pixelX: px,
                    pixelY: py,
                    imageWidth: imageWidth,
                    imageHeight: imageHeight,
                    previewBounds: previewContainerLayer.bounds,
                    gridColumns: Self.gridColumns,
                    gridRows: Self.gridRows
                ) {
                    magnifiedImageLayer.frame = geom.destFrame
                    magnifiedImageLayer.contentsRect = geom.contentsRect
                    magnifiedImageLayer.isHidden = false
                } else {
                    magnifiedImageLayer.isHidden = true
                }
                lastPixelX = px
                lastPixelY = py
            }

            if colorChanged || lastSampledColor == nil {
                if let resolvedColor {
                    swatchLayer.backgroundColor = NSColor(
                        srgbRed: CGFloat(resolvedColor.red) / 255.0,
                        green: CGFloat(resolvedColor.green) / 255.0,
                        blue: CGFloat(resolvedColor.blue) / 255.0,
                        alpha: 1.0
                    ).cgColor
                } else {
                    swatchLayer.backgroundColor = NSColor.black.cgColor
                }
                lastSampledColor = resolvedColor
            }

            if textChanged {
                primaryTextLayer.string = nextPrimaryText
                lastPrimaryText = nextPrimaryText
            }

            CATransaction.commit()
        }

        isHidden = false
    }

    private func configureLayerHierarchy(backingImage: CGImage) {
        guard let hostLayer = layer else { return }

        let cardW = Self.cardSize.width
        let cardH = Self.cardSize.height
        let previewH = Self.previewHeight
        let footerH = cardH - previewH
        let previewBounds = CGRect(x: 0, y: 0, width: cardW, height: previewH)
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        cardLayer.frame = CGRect(origin: .zero, size: Self.cardSize)
        cardLayer.cornerRadius = 8.0
        cardLayer.masksToBounds = true
        cardLayer.borderWidth = 1.0
        cardLayer.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        hostLayer.addSublayer(cardLayer)

        // Preview container (#141414 background + GPU-magnified image + static crosshair)
        previewContainerLayer.frame = CGRect(x: 0, y: footerH, width: cardW, height: previewH)
        previewContainerLayer.backgroundColor = NSColor(white: 0.08, alpha: 1.0).cgColor
        previewContainerLayer.masksToBounds = true
        cardLayer.addSublayer(previewContainerLayer)

        magnifiedImageLayer.frame = previewBounds
        magnifiedImageLayer.contents = backingImage
        magnifiedImageLayer.magnificationFilter = .nearest
        magnifiedImageLayer.minificationFilter = .nearest
        magnifiedImageLayer.contentsGravity = .resize
        previewContainerLayer.addSublayer(magnifiedImageLayer)

        let cellWidth = previewBounds.width / CGFloat(Self.gridColumns)
        let cellHeight = previewBounds.height / CGFloat(Self.gridRows)
        let radiusX = Self.gridColumns / 2
        let radiusY = Self.gridRows / 2
        let centerCell = CGRect(
            x: CGFloat(radiusX) * cellWidth,
            y: CGFloat(radiusY) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )

        let crosshairPath = CGMutablePath()
        crosshairPath.move(to: CGPoint(x: previewBounds.minX, y: centerCell.midY))
        crosshairPath.addLine(to: CGPoint(x: centerCell.minX, y: centerCell.midY))
        crosshairPath.move(to: CGPoint(x: centerCell.maxX, y: centerCell.midY))
        crosshairPath.addLine(to: CGPoint(x: previewBounds.maxX, y: centerCell.midY))
        crosshairPath.move(to: CGPoint(x: centerCell.midX, y: previewBounds.minY))
        crosshairPath.addLine(to: CGPoint(x: centerCell.midX, y: centerCell.minY))
        crosshairPath.move(to: CGPoint(x: centerCell.midX, y: centerCell.maxY))
        crosshairPath.addLine(to: CGPoint(x: centerCell.midX, y: previewBounds.maxY))

        crosshairLayer.frame = previewBounds
        crosshairLayer.path = crosshairPath
        crosshairLayer.fillColor = nil
        crosshairLayer.strokeColor = NSColor.cyan.withAlphaComponent(0.75).cgColor
        crosshairLayer.lineWidth = 1.0
        crosshairLayer.contentsScale = scale
        previewContainerLayer.addSublayer(crosshairLayer)

        centerCellOuterLayer.frame = previewBounds
        centerCellOuterLayer.path = CGPath(rect: centerCell.insetBy(dx: -0.5, dy: -0.5), transform: nil)
        centerCellOuterLayer.fillColor = nil
        centerCellOuterLayer.strokeColor = NSColor.black.withAlphaComponent(0.85).cgColor
        centerCellOuterLayer.lineWidth = 1.5
        centerCellOuterLayer.contentsScale = scale
        previewContainerLayer.addSublayer(centerCellOuterLayer)

        centerCellInnerLayer.frame = previewBounds
        centerCellInnerLayer.path = CGPath(rect: centerCell, transform: nil)
        centerCellInnerLayer.fillColor = nil
        centerCellInnerLayer.strokeColor = NSColor.white.cgColor
        centerCellInnerLayer.lineWidth = 1.0
        centerCellInnerLayer.contentsScale = scale
        previewContainerLayer.addSublayer(centerCellInnerLayer)

        // Footer panel
        footerLayer.frame = CGRect(x: 0, y: 0, width: cardW, height: footerH)
        footerLayer.backgroundColor = NSColor(white: 0.09, alpha: 0.92).cgColor
        cardLayer.addSublayer(footerLayer)

        dividerLayer.frame = CGRect(x: 0, y: footerH - 1.0, width: cardW, height: 1.0)
        dividerLayer.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        footerLayer.addSublayer(dividerLayer)

        let swatchRect = CGRect(x: 8, y: footerH - 17, width: 9, height: 9)
        swatchLayer.frame = swatchRect
        swatchLayer.backgroundColor = NSColor.black.cgColor
        swatchLayer.borderWidth = 0.75
        swatchLayer.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        footerLayer.addSublayer(swatchLayer)

        primaryTextLayer.frame = CGRect(x: swatchRect.maxX + 4, y: footerH - 19, width: cardW - swatchRect.maxX - 8, height: 13)
        primaryTextLayer.font = NSFont.monospacedSystemFont(ofSize: 9.0, weight: .semibold)
        primaryTextLayer.fontSize = 9.0
        primaryTextLayer.foregroundColor = NSColor.white.cgColor
        primaryTextLayer.alignmentMode = .left
        primaryTextLayer.truncationMode = .end
        primaryTextLayer.isWrapped = false
        primaryTextLayer.contentsScale = scale
        footerLayer.addSublayer(primaryTextLayer)

        hintTextLayer.frame = CGRect(x: 8, y: 6, width: cardW - 16, height: 12)
        hintTextLayer.font = NSFont.systemFont(ofSize: 8.5, weight: .medium)
        hintTextLayer.fontSize = 8.5
        hintTextLayer.foregroundColor = NSColor.white.withAlphaComponent(0.72).cgColor
        hintTextLayer.alignmentMode = .left
        hintTextLayer.isWrapped = false
        hintTextLayer.contentsScale = scale
        hintTextLayer.string = "C: Copy HEX  Tab: Snap"
        footerLayer.addSublayer(hintTextLayer)

        CATransaction.commit()
    }
}
