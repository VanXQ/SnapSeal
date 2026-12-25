import CanvasModel
import CoreGraphics
import CoreImage
import CoreText
import Foundation

/// Thread-safe box around CoreImage's immutable, thread-safe `CIContext`.
private final class SendableCIContext: @unchecked Sendable {
    let context: CIContext

    init() {
        var options: [CIContextOption: Any] = [.cacheIntermediates: false]
        if let sRGB = CGColorSpace(name: CGColorSpace.sRGB) {
            options[.workingColorSpace] = sRGB
        }
        self.context = CIContext(options: options)
    }
}

/// Offscreen physical-pixel compositor rendering all 9 SnapSeal annotation tools
/// onto an `ImageBackingStore` in deterministic visual Z-order.
public enum CanvasCompositor {
    private static let sharedCIContext = SendableCIContext()
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public static func render(
        document: CanvasDocument,
        backingStore: ImageBackingStore,
        redactionCache: RedactionRenderCache? = nil
    ) -> ImageBackingStore {
        guard !document.items.isEmpty else {
            return backingStore
        }

        let width = backingStore.cgImage.width
        let height = backingStore.cgImage.height
        guard width > 0, height > 0 else {
            return backingStore
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return backingStore
        }

        let imageBounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let scale = max(1.0, backingStore.scaleFactor.isFinite ? backingStore.scaleFactor : 1.0)

        // Draw base image full-frame in native bottom-left CGContext coordinates.
        context.draw(backingStore.cgImage, in: imageBounds)

        // Flip once into SnapSeal top-left Image Pixel Space (1:1 physical pixels).
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)

        // Pass 1: Redactions (smartFill, pixelate, blur)
        for item in document.items {
            if case .redaction(let rect, let style, _, _) = item.payload {
                drawRedaction(
                    rect: rect,
                    style: style,
                    backingStore: backingStore,
                    scale: scale,
                    redactionCache: redactionCache,
                    context: context
                )
            }
        }

        // Pass 2: Highlighters (.multiply blend preserves underlying dark text)
        for item in document.items {
            if case .highlighter(let points, let width) = item.payload {
                drawHighlighter(
                    points: points,
                    width: width,
                    style: item.style,
                    context: context
                )
            }
        }

        // Pass 3: Spotlights (unified cutout across all spotlight rects without double-darkening)
        drawSpotlights(items: document.items, imageBounds: imageBounds, context: context)

        // Pass 4: Vector shapes, arrows, step badges, and text in document.items Z-order
        for item in document.items {
            switch item.payload {
            case .rectangle, .ellipse, .arrow, .stepBadge, .text:
                drawVectorPayload(item, scale: scale, in: context)

            case .redaction, .highlighter, .spotlight, .loupe:
                break
            }
        }

        // Pass 5: Loupes on top, magnifying a post-redaction snapshot so secrets never leak
        let loupeItems = document.items.compactMap { item -> (CGPoint, CGPoint, CGFloat, CGFloat, AnnotationStyle)? in
            if case .loupe(let sourceCenter, let displayCenter, let radius, let magnification) = item.payload {
                return (sourceCenter, displayCenter, radius, magnification, item.style)
            }
            return nil
        }

        if !loupeItems.isEmpty, let snapshot = context.makeImage() {
            for (sourceCenter, displayCenter, radius, magnification, style) in loupeItems {
                drawLoupe(
                    sourceCenter: sourceCenter,
                    displayCenter: displayCenter,
                    radius: radius,
                    magnification: magnification,
                    style: style,
                    snapshot: snapshot,
                    imageSize: backingStore.pixelSize,
                    scale: scale,
                    context: context
                )
            }
        }

        guard let outputImage = context.makeImage() else {
            return backingStore
        }
        return ImageBackingStore(cgImage: outputImage, scaleFactor: backingStore.scaleFactor)
    }

    // MARK: - Shared Vector Payload Rendering

    internal static func drawVectorPayload(
        _ item: AnnotationItem,
        scale: CGFloat,
        in context: CGContext
    ) {
        switch item.payload {
        case .rectangle(let rect, let cornerRadius):
            drawRectangle(
                rect: rect,
                cornerRadius: cornerRadius,
                style: item.style,
                scale: scale,
                context: context
            )

        case .ellipse(let rect):
            drawEllipse(
                rect: rect,
                style: item.style,
                scale: scale,
                context: context
            )

        case .arrow(let start, let control, let end):
            drawArrow(
                start: start,
                control: control,
                end: end,
                style: item.style,
                scale: scale,
                context: context
            )

        case .stepBadge(let center, let tail, let number):
            drawStepBadge(
                center: center,
                tail: tail,
                number: number,
                style: item.style,
                scale: scale,
                context: context
            )

        case .highlighter(let points, let width):
            drawHighlighter(
                points: points,
                width: width,
                style: item.style,
                context: context
            )

        case .text(let origin, let content, let fontSize, let capsuleBackground):
            drawText(
                origin: origin,
                content: content,
                fontSize: fontSize,
                capsuleBackground: capsuleBackground,
                style: item.style,
                scale: scale,
                context: context
            )

        case .redaction, .spotlight, .loupe:
            break
        }
    }

    // MARK: - Pass 1: Redactions

    private static func drawRedaction(
        rect: CGRect,
        style: RedactionStyle,
        backingStore: ImageBackingStore,
        scale: CGFloat,
        redactionCache: RedactionRenderCache?,
        context: CGContext
    ) {
        guard let r = sanitizedNonEmptyRect(rect) else { return }

        switch style {
        case .smartFill:
            let fillColor: RGBAColor
            if let redactionCache {
                let maxWFloat = CGFloat(backingStore.cgImage.width)
                let maxHFloat = CGFloat(backingStore.cgImage.height)
                let rectMinX = Int(min(max(0, floor(r.minX)), maxWFloat))
                let rectMinY = Int(min(max(0, floor(r.minY)), maxHFloat))
                let rectMaxX = Int(min(max(0, ceil(r.maxX)), maxWFloat))
                let rectMaxY = Int(min(max(0, ceil(r.maxY)), maxHFloat))
                let key = RedactionCacheKey(
                    minX: rectMinX,
                    minY: rectMinY,
                    width: max(0, rectMaxX - rectMinX),
                    height: max(0, rectMaxY - rectMinY),
                    style: .smartFill
                )
                if let cached = redactionCache.smartFillColor(for: key) {
                    fillColor = cached
                } else {
                    let computed = BackgroundColorSampler.medianBorderColor(in: backingStore, around: r)
                    redactionCache.storeSmartFillColor(computed, for: key)
                    fillColor = computed
                }
            } else {
                fillColor = BackgroundColorSampler.medianBorderColor(in: backingStore, around: r)
            }
            let cr = min(2.0 * scale, min(r.width, r.height) * 0.25)
            context.saveGState()
            let path = CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil)
            context.addPath(path)
            context.setFillColor(fillColor.cgColor)
            context.fillPath()
            context.restoreGState()

        case .pixelate:
            guard let clamped = PixelRect(cgRect: r).integralClamped(to: backingStore.pixelSize) else {
                return
            }
            let cacheKey = RedactionCacheKey(
                minX: Int(clamped.x),
                minY: Int(clamped.y),
                width: Int(clamped.width),
                height: Int(clamped.height),
                style: .pixelate
            )
            let filteredImage: CGImage
            if let cached = redactionCache?.filteredImage(for: cacheKey) {
                filteredImage = cached
            } else {
                guard let cropped = backingStore.cgImage.cropping(to: clamped.cgRect) else {
                    return
                }
                let ciInput = CIImage(cgImage: cropped)
                let extent = ciInput.extent
                let pixelScale = min(18.0, max(6.0, clamped.height * 0.28))

                guard let filter = CIFilter(name: "CIPixellate") else { return }
                filter.setValue(ciInput.clampedToExtent(), forKey: kCIInputImageKey)
                filter.setValue(pixelScale, forKey: kCIInputScaleKey)
                filter.setValue(CIVector(x: extent.midX, y: extent.midY), forKey: kCIInputCenterKey)

                guard let output = filter.outputImage?.cropped(to: extent),
                      let created = sharedCIContext.context.createCGImage(output, from: extent) else {
                    return
                }
                redactionCache?.storeFilteredImage(created, for: cacheKey)
                filteredImage = created
            }

            context.saveGState()
            context.clip(to: r)
            drawImageUpright(filteredImage, in: clamped.cgRect, context: context)
            context.restoreGState()

        case .blur:
            guard let clamped = PixelRect(cgRect: r).integralClamped(to: backingStore.pixelSize) else {
                return
            }
            let cacheKey = RedactionCacheKey(
                minX: Int(clamped.x),
                minY: Int(clamped.y),
                width: Int(clamped.width),
                height: Int(clamped.height),
                style: .blur
            )
            let blurredImage: CGImage
            if let cached = redactionCache?.filteredImage(for: cacheKey) {
                blurredImage = cached
            } else {
                let blurRadius = min(20.0, max(6.0, clamped.height * 0.32))
                let pad = ceil(blurRadius * 3.0)
                let imgW = backingStore.pixelSize.width
                let imgH = backingStore.pixelSize.height

                let expMinX = max(0, clamped.x - pad)
                let expMinY = max(0, clamped.y - pad)
                let expMaxX = min(imgW, clamped.x + clamped.width + pad)
                let expMaxY = min(imgH, clamped.y + clamped.height + pad)
                let expandedRect = CGRect(
                    x: expMinX,
                    y: expMinY,
                    width: expMaxX - expMinX,
                    height: expMaxY - expMinY
                )
                guard expandedRect.width >= 1, expandedRect.height >= 1,
                      let expandedCrop = backingStore.cgImage.cropping(to: expandedRect) else {
                    return
                }

                let ciInput = CIImage(cgImage: expandedCrop).clampedToExtent()
                guard let filter = CIFilter(name: "CIGaussianBlur") else { return }
                filter.setValue(ciInput, forKey: kCIInputImageKey)
                filter.setValue(blurRadius, forKey: kCIInputRadiusKey)

                // Convert top-left clamped rect into CIImage's bottom-left coordinate system.
                let ciTargetRect = CGRect(
                    x: clamped.x - expMinX,
                    y: expMaxY - (clamped.y + clamped.height),
                    width: clamped.width,
                    height: clamped.height
                )
                guard let output = filter.outputImage?.cropped(to: ciTargetRect),
                      let created = sharedCIContext.context.createCGImage(output, from: ciTargetRect) else {
                    return
                }
                redactionCache?.storeFilteredImage(created, for: cacheKey)
                blurredImage = created
            }

            context.saveGState()
            context.clip(to: r)
            drawImageUpright(blurredImage, in: clamped.cgRect, context: context)
            context.restoreGState()
        }
    }

    // MARK: - Pass 2: Highlighters

    private static func drawHighlighter(
        points: [CGPoint],
        width: CGFloat,
        style: AnnotationStyle,
        context: CGContext
    ) {
        let validPoints = points.filter(isFinitePoint)
        guard !validPoints.isEmpty else { return }

        let strokeWidth = max(1.0, width.isFinite ? width : 16.0)
        let color = RGBAColor(
            red: style.strokeColor.red,
            green: style.strokeColor.green,
            blue: style.strokeColor.blue,
            alpha: 0.55 * style.strokeColor.alpha
        )

        context.saveGState()
        context.setBlendMode(.multiply)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(strokeWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        context.beginPath()
        context.move(to: validPoints[0])
        if validPoints.count == 1 {
            context.addLine(to: validPoints[0])
        } else {
            for point in validPoints.dropFirst() {
                context.addLine(to: point)
            }
        }
        context.strokePath()
        context.restoreGState()
    }

    // MARK: - Pass 3: Spotlights

    private static func drawSpotlights(
        items: [AnnotationItem],
        imageBounds: CGRect,
        context: CGContext
    ) {
        var rects: [CGRect] = []
        var maxOpacity: CGFloat = 0

        for item in items {
            if case .spotlight(let rect, let dimOpacity) = item.payload,
               let r = sanitizedNonEmptyRect(rect) {
                rects.append(r)
                let finiteOpacity = dimOpacity.isFinite ? dimOpacity : 0.6
                maxOpacity = max(maxOpacity, finiteOpacity)
            }
        }
        guard !rects.isEmpty else { return }

        let effectiveOpacity = min(0.85, max(0.1, maxOpacity))

        // Transparency layer + .clear punches an exact union cutout even if spotlights overlap,
        // without double-darkening the exterior.
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(RGBAColor(red: 0, green: 0, blue: 0, alpha: effectiveOpacity).cgColor)
        context.fill(imageBounds)
        context.setBlendMode(.clear)
        for rect in rects {
            context.fill(rect)
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    // MARK: - Pass 4: Shapes, Arrows, Step Badges, Text

    private static func drawRectangle(
        rect: CGRect,
        cornerRadius: CGFloat,
        style: AnnotationStyle,
        scale: CGFloat,
        context: CGContext
    ) {
        guard let r = sanitizedNonEmptyRect(rect) else { return }
        let safeCR = cornerRadius.isFinite ? max(0, cornerRadius) : 0
        let clampedCR = min(safeCR, min(r.width, r.height) * 0.5)
        let path: CGPath = clampedCR > 0
            ? CGPath(roundedRect: r, cornerWidth: clampedCR, cornerHeight: clampedCR, transform: nil)
            : CGPath(rect: r, transform: nil)

        context.saveGState()
        context.addPath(path)
        if style.filled {
            context.setFillColor(style.strokeColor.cgColor)
            context.fillPath()
        } else {
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(style.lineWidth * scale)
            context.setLineJoin(.round)
            context.strokePath()
        }
        context.restoreGState()
    }

    private static func drawEllipse(
        rect: CGRect,
        style: AnnotationStyle,
        scale: CGFloat,
        context: CGContext
    ) {
        guard let r = sanitizedNonEmptyRect(rect) else { return }

        context.saveGState()
        if style.filled {
            context.setFillColor(style.strokeColor.cgColor)
            context.fillEllipse(in: r)
        } else {
            context.setStrokeColor(style.strokeColor.cgColor)
            context.setLineWidth(style.lineWidth * scale)
            context.strokeEllipse(in: r)
        }
        context.restoreGState()
    }

    private static func drawArrow(
        start: CGPoint,
        control: CGPoint?,
        end: CGPoint,
        style: AnnotationStyle,
        scale: CGFloat,
        context: CGContext
    ) {
        guard isFinitePoint(start), isFinitePoint(end) else { return }
        let validControl = control.flatMap { isFinitePoint($0) ? $0 : nil }
        let strokeW = style.lineWidth * scale

        var tanX: CGFloat
        var tanY: CGFloat
        if let c = validControl {
            tanX = end.x - c.x
            tanY = end.y - c.y
            if hypot(tanX, tanY) < 1e-4 {
                tanX = end.x - start.x
                tanY = end.y - start.y
            }
        } else {
            tanX = end.x - start.x
            tanY = end.y - start.y
        }

        let tanLen = hypot(tanX, tanY)
        let chordLen = hypot(end.x - start.x, end.y - start.y)

        context.saveGState()
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setFillColor(style.strokeColor.cgColor)
        context.setLineWidth(strokeW)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        if tanLen > 1e-4 {
            let ux = tanX / tanLen
            let uy = tanY / tanLen
            let desiredHeadLen = max(strokeW * 3.4, 12.0 * scale)
            let headLen = min(desiredHeadLen, max(strokeW * 1.8, max(chordLen, tanLen) * 0.7))
            let headHalfW = headLen * 0.44

            let trimLen = headLen * 0.65

            // Draw shaft (using exact De Casteljau sub-curve for Beziers so the curve shape never shifts)
            if let c = validControl {
                let tCut = quadraticBezierTrimParameter(
                    start: start,
                    control: c,
                    end: end,
                    trimDistance: trimLen
                )
                if tCut > 1e-4 {
                    let subControl = CGPoint(
                        x: start.x + tCut * (c.x - start.x),
                        y: start.y + tCut * (c.y - start.y)
                    )
                    let subEnd = evaluateQuadraticBezier(start, c, end, t: tCut)
                    context.beginPath()
                    context.move(to: start)
                    context.addQuadCurve(to: subEnd, control: subControl)
                    context.strokePath()
                }
            } else if chordLen > trimLen {
                let shaftEnd = CGPoint(
                    x: end.x - ux * trimLen,
                    y: end.y - uy * trimLen
                )
                context.beginPath()
                context.move(to: start)
                context.addLine(to: shaftEnd)
                context.strokePath()
            }

            // Draw crisp filled arrowhead aligned to end tangent
            let baseCenter = CGPoint(x: end.x - ux * headLen, y: end.y - uy * headLen)
            let notchCenter = CGPoint(x: end.x - ux * (headLen * 0.72), y: end.y - uy * (headLen * 0.72))
            let perpX = -uy
            let perpY = ux
            let leftWing = CGPoint(x: baseCenter.x + perpX * headHalfW, y: baseCenter.y + perpY * headHalfW)
            let rightWing = CGPoint(x: baseCenter.x - perpX * headHalfW, y: baseCenter.y - perpY * headHalfW)

            context.beginPath()
            context.move(to: end)
            context.addLine(to: leftWing)
            context.addLine(to: notchCenter)
            context.addLine(to: rightWing)
            context.closePath()
            context.fillPath()
        } else {
            // Degenerate zero-length arrow: skip arrowhead cleanly.
            context.beginPath()
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }

        context.restoreGState()
    }

    private static func drawStepBadge(
        center: CGPoint,
        tail: CGPoint?,
        number: Int,
        style: AnnotationStyle,
        scale: CGFloat,
        context: CGContext
    ) {
        guard isFinitePoint(center) else { return }
        let radius = CanvasHitTesting.stepBadgeRadius(scaleFactor: scale)

        context.saveGState()

        // Draw tapered pointer tail from circle perimeter to tail point if present
        if let tail, isFinitePoint(tail) {
            let dx = tail.x - center.x
            let dy = tail.y - center.y
            let dist = hypot(dx, dy)
            if dist > radius * 0.85 {
                let ux = dx / dist
                let uy = dy / dist
                let perpX = -uy
                let perpY = ux
                let baseCenter = CGPoint(x: center.x + ux * (radius * 0.55), y: center.y + uy * (radius * 0.55))
                let halfBase = radius * 0.46
                let p1 = CGPoint(x: baseCenter.x + perpX * halfBase, y: baseCenter.y + perpY * halfBase)
                let p2 = CGPoint(x: baseCenter.x - perpX * halfBase, y: baseCenter.y - perpY * halfBase)

                context.beginPath()
                context.move(to: p1)
                context.addLine(to: tail)
                context.addLine(to: p2)
                context.closePath()
                context.setFillColor(style.strokeColor.cgColor)
                context.fillPath()
            }
        }

        // Filled accent circle with crisp thin white outer stroke
        let circleRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        context.setFillColor(style.strokeColor.cgColor)
        context.fillEllipse(in: circleRect)

        context.setStrokeColor(RGBAColor.white.cgColor)
        context.setLineWidth(max(1.5, 1.5 * scale))
        context.strokeEllipse(in: circleRect)

        // Centered bold white number via CoreText
        let label = "\(number)"
        let fontSize = radius * (label.count >= 2 ? 0.95 : 1.15)
        let baseFont = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let boldFont = CTFontCreateCopyWithSymbolicTraits(baseFont, fontSize, nil, .boldTrait, .boldTrait)
            ?? baseFont

        let attributes: [CFString: Any] = [
            kCTFontAttributeName: boldFont,
            kCTForegroundColorAttributeName: RGBAColor.white.cgColor
        ]
        let attrString = NSAttributedString(
            string: label,
            attributes: attributes as [NSAttributedString.Key: Any]
        )
        let line = CTLineCreateWithAttributedString(attrString)
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)

        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: -glyphBounds.midX, y: -glyphBounds.midY)
        CTLineDraw(line, context)
        context.restoreGState()

        context.restoreGState()
    }

    private static func drawText(
        origin: CGPoint,
        content: String,
        fontSize: CGFloat,
        capsuleBackground: Bool,
        style: AnnotationStyle,
        scale: CGFloat,
        context: CGContext
    ) {
        guard isFinitePoint(origin), !content.isEmpty else { return }

        let effectiveFontSize = max(8.0, fontSize.isFinite ? fontSize : 16.0)
        let font = CTFontCreateUIFontForLanguage(.system, effectiveFontSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, effectiveFontSize, nil)

        let textColor: CGColor
        if capsuleBackground {
            let c = style.strokeColor
            let luminance = 0.2126 * c.red + 0.7152 * c.green + 0.0722 * c.blue
            textColor = luminance > 0.72 ? RGBAColor.black.cgColor : RGBAColor.white.cgColor
        } else {
            textColor = style.strokeColor.cgColor
        }

        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor
        ]
        let rawLines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let ctLines: [CTLine] = rawLines.map { lineText in
            let attr = NSAttributedString(
                string: lineText,
                attributes: attributes as [NSAttributedString.Key: Any]
            )
            return CTLineCreateWithAttributedString(attr)
        }

        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        let lineHeight = max(effectiveFontSize * 1.25, ceil(ascent + descent + leading))
        let maxLineWidth = ctLines.reduce(CGFloat(0)) { currentMax, line in
            max(currentMax, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        }

        let padX: CGFloat = capsuleBackground ? effectiveFontSize * 0.45 : 0
        let padY: CGFloat = capsuleBackground ? effectiveFontSize * 0.25 : 0

        context.saveGState()

        if capsuleBackground {
            let capsuleRect = CGRect(
                x: origin.x,
                y: origin.y,
                width: max(effectiveFontSize, maxLineWidth) + padX * 2,
                height: CGFloat(ctLines.count) * lineHeight + padY * 2
            )
            let cr = min(effectiveFontSize * 0.4, min(capsuleRect.width, capsuleRect.height) * 0.5)
            let path = CGPath(roundedRect: capsuleRect, cornerWidth: cr, cornerHeight: cr, transform: nil)
            context.addPath(path)
            context.setFillColor(style.strokeColor.cgColor)
            context.fillPath()
        } else {
            context.setShadow(
                offset: CGSize(width: 0, height: -1.0 * scale),
                blur: 2.5 * scale,
                color: CGColor(colorSpace: sRGBColorSpace, components: [0, 0, 0, 0.45])
            )
        }

        let verticalBaselineOffset = (lineHeight - (ascent + descent)) * 0.5 + ascent
        for (index, line) in ctLines.enumerated() {
            let lineTopY = origin.y + padY + CGFloat(index) * lineHeight
            let baselineY = lineTopY + verticalBaselineOffset

            context.saveGState()
            context.translateBy(x: origin.x + padX, y: baselineY)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.textPosition = .zero
            CTLineDraw(line, context)
            context.restoreGState()
        }

        context.restoreGState()
    }

    // MARK: - Pass 5: Loupes

    private static func drawLoupe(
        sourceCenter: CGPoint,
        displayCenter: CGPoint,
        radius: CGFloat,
        magnification: CGFloat,
        style: AnnotationStyle,
        snapshot: CGImage,
        imageSize: CGSize,
        scale: CGFloat,
        context: CGContext
    ) {
        guard isFinitePoint(sourceCenter), isFinitePoint(displayCenter) else { return }

        let displayR = min(
            CanvasHitTesting.maxLoupeRadiusPx,
            max(1.0, radius.isFinite ? radius : CanvasHitTesting.minLoupeRadiusPx)
        )
        let mag = max(1.0, magnification.isFinite ? magnification : 2.0)
        let sourceR = displayR / mag

        // 1. Subtle source indicator ring
        let sourceRect = CGRect(
            x: sourceCenter.x - sourceR,
            y: sourceCenter.y - sourceR,
            width: sourceR * 2,
            height: sourceR * 2
        )
        context.saveGState()
        context.setStrokeColor(RGBAColor(
            red: style.strokeColor.red,
            green: style.strokeColor.green,
            blue: style.strokeColor.blue,
            alpha: 0.75
        ).cgColor)
        context.setLineWidth(max(1.5, 1.5 * scale))
        context.strokeEllipse(in: sourceRect)

        // 2. Subtle connector line when display circle is separated from source ring
        let dx = displayCenter.x - sourceCenter.x
        let dy = displayCenter.y - sourceCenter.y
        let dist = hypot(dx, dy)
        if dist > displayR + sourceR {
            let ux = dx / dist
            let uy = dy / dist
            let lineStart = CGPoint(x: sourceCenter.x + ux * sourceR, y: sourceCenter.y + uy * sourceR)
            let lineEnd = CGPoint(x: displayCenter.x - ux * displayR, y: displayCenter.y - uy * displayR)
            context.beginPath()
            context.move(to: lineStart)
            context.addLine(to: lineEnd)
            context.strokePath()
        }
        context.restoreGState()

        let displayRect = CGRect(
            x: displayCenter.x - displayR,
            y: displayCenter.y - displayR,
            width: displayR * 2,
            height: displayR * 2
        )

        // 3. Soft drop shadow behind display circle
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -3.0 * scale),
            blur: 10.0 * scale,
            color: CGColor(colorSpace: sRGBColorSpace, components: [0, 0, 0, 0.35])
        )
        context.setFillColor(RGBAColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1.0).cgColor)
        context.fillEllipse(in: displayRect)
        context.restoreGState()

        // 4. Clipped magnified snapshot inside circular display area
        context.saveGState()
        context.addEllipse(in: displayRect)
        context.clip()

        let desiredSource = CGRect(
            x: sourceCenter.x - sourceR,
            y: sourceCenter.y - sourceR,
            width: sourceR * 2,
            height: sourceR * 2
        )
        if let clampedSource = PixelRect(cgRect: desiredSource).integralClamped(to: imageSize),
           let croppedSnapshot = snapshot.cropping(to: clampedSource.cgRect) {
            let destRect = CGRect(
                x: displayCenter.x + (clampedSource.x - sourceCenter.x) * mag,
                y: displayCenter.y + (clampedSource.y - sourceCenter.y) * mag,
                width: clampedSource.width * mag,
                height: clampedSource.height * mag
            )
            context.interpolationQuality = .high
            drawImageUpright(croppedSnapshot, in: destRect, context: context)
        }
        context.restoreGState()

        // 5. Crisp double hairline border (outer accent + inner white)
        context.saveGState()
        let outerWidth = max(2.0, 2.0 * scale)
        context.setStrokeColor(style.strokeColor.cgColor)
        context.setLineWidth(outerWidth)
        context.strokeEllipse(in: displayRect)

        let innerInset = outerWidth * 0.75
        let innerRect = displayRect.insetBy(dx: innerInset, dy: innerInset)
        if innerRect.width > 2, innerRect.height > 2 {
            context.setStrokeColor(RGBAColor.white.cgColor)
            context.setLineWidth(max(1.25, 1.25 * scale))
            context.strokeEllipse(in: innerRect)
        }
        context.restoreGState()
    }

    // MARK: - Helpers

    private static func evaluateQuadraticBezier(
        _ p0: CGPoint,
        _ p1: CGPoint,
        _ p2: CGPoint,
        t: CGFloat
    ) -> CGPoint {
        let u = 1.0 - t
        return CGPoint(
            x: (u * u * p0.x) + (2.0 * u * t * p1.x) + (t * t * p2.x),
            y: (u * u * p0.y) + (2.0 * u * t * p1.y) + (t * t * p2.y)
        )
    }

    /// Finds the largest parameter `t` in `[0, 1]` whose point on the quadratic Bezier
    /// is at least `trimDistance` away from `end`, so De Casteljau subdivision trims the
    /// shaft without distorting the curve's geometry.
    private static func quadraticBezierTrimParameter(
        start: CGPoint,
        control: CGPoint,
        end: CGPoint,
        trimDistance: CGFloat
    ) -> CGFloat {
        guard trimDistance > 0 else { return 1.0 }
        let steps = 32
        var hi: CGFloat = 1.0
        var lo: CGFloat = 0.0
        var foundBracket = false

        for step in 1...steps {
            let t = 1.0 - CGFloat(step) / CGFloat(steps)
            let p = evaluateQuadraticBezier(start, control, end, t: t)
            if hypot(p.x - end.x, p.y - end.y) >= trimDistance {
                lo = t
                hi = 1.0 - CGFloat(step - 1) / CGFloat(steps)
                foundBracket = true
                break
            }
        }
        guard foundBracket else { return 0.0 }

        for _ in 0..<8 {
            let mid = (lo + hi) * 0.5
            let p = evaluateQuadraticBezier(start, control, end, t: mid)
            if hypot(p.x - end.x, p.y - end.y) >= trimDistance {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func drawImageUpright(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        context.restoreGState()
    }

    private static func isFinitePoint(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
    }

    private static func sanitizedNonEmptyRect(_ rect: CGRect) -> CGRect? {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return nil
        }
        let r = rect.standardized
        guard r.width > 0, r.height > 0 else {
            return nil
        }
        return r
    }
}
