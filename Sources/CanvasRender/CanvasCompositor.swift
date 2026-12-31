import Accelerate
import CanvasModel
import CoreGraphics
import CoreText
import Foundation

/// Explicit errors thrown by `CanvasCompositor` so failed compositing or redaction passes
/// never silently fall back to returning an unredacted base image.
public enum CanvasCompositorError: Error, LocalizedError, Sendable, Equatable {
    case invalidImageDimensions(width: Int, height: Int)
    case contextCreationFailed
    case redactionFilterFailed(style: RedactionStyle)
    case outputImageCreationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidImageDimensions(let width, let height):
            return "Cannot composite image with invalid dimensions (\(width)x\(height))."
        case .contextCreationFailed:
            return "Failed to create offscreen graphics context; export blocked to prevent unredacted output."
        case .redactionFilterFailed(let style):
            return "Redaction filter (\(style.rawValue)) failed; export blocked to prevent leaking unredacted pixels."
        case .outputImageCreationFailed:
            return "Failed to generate composited output image; export blocked to prevent unredacted output."
        }
    }
}

/// Offscreen physical-pixel compositor rendering all 9 SnapSeal annotation tools
/// onto an `ImageBackingStore` in deterministic visual Z-order.
public enum CanvasCompositor {
    internal struct RenderHooks: Sendable {
        var makeContext: @Sendable (_ width: Int, _ height: Int) -> CGContext?
        var makeSmartFillColor: @Sendable (_ backingStore: ImageBackingStore, _ rect: CGRect) -> RGBAColor?
        var makePixelatedImage: @Sendable (_ backingStore: ImageBackingStore, _ clamped: PixelRect) -> CGImage?
        var makeBlurredImage: @Sendable (_ backingStore: ImageBackingStore, _ clamped: PixelRect) -> CGImage?
        var makeOutputImage: @Sendable (_ context: CGContext) -> CGImage?

        static let live = RenderHooks(
            makeContext: { width, height in
                CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CanvasCompositor.sRGBColorSpace,
                    bitmapInfo: CanvasCompositor.rgbaBitmapInfo
                )
            },
            makeSmartFillColor: { backingStore, rect in
                BackgroundColorSampler.sampleMedianBorderColor(in: backingStore, around: rect)
            },
            makePixelatedImage: { backingStore, clamped in
                CanvasCompositor.makePixelatedImage(from: backingStore, clamped: clamped)
            },
            makeBlurredImage: { backingStore, clamped in
                CanvasCompositor.makeBlurredImage(from: backingStore, clamped: clamped)
            },
            makeOutputImage: { context in
                context.makeImage()
            }
        )
    }

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let rgbaBitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    public static func render(
        document: CanvasDocument,
        backingStore: ImageBackingStore,
        redactionCache: RedactionRenderCache? = nil
    ) throws -> ImageBackingStore {
        try render(
            document: document,
            backingStore: backingStore,
            redactionCache: redactionCache,
            hooks: .live
        )
    }

    internal static func render(
        document: CanvasDocument,
        backingStore: ImageBackingStore,
        redactionCache: RedactionRenderCache? = nil,
        hooks: RenderHooks
    ) throws -> ImageBackingStore {
        guard !document.items.isEmpty else {
            return backingStore
        }

        let width = backingStore.cgImage.width
        let height = backingStore.cgImage.height
        guard width > 0, height > 0 else {
            throw CanvasCompositorError.invalidImageDimensions(width: width, height: height)
        }

        guard let context = hooks.makeContext(width, height) else {
            throw CanvasCompositorError.contextCreationFailed
        }

        let imageBounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let scale = max(1.0, backingStore.scaleFactor.isFinite ? backingStore.scaleFactor : 1.0)

        // Draw base image full-frame in native bottom-left CGContext coordinates.
        context.draw(backingStore.cgImage, in: imageBounds)

        // Flip once into SnapSeal top-left Image Pixel Space (1:1 physical pixels).
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)

        // Pass 1: Redactions (smartFill, pixelate, blur) — fail closed on any filter failure.
        for item in document.items {
            if case .redaction(let rect, let style, _, _) = item.payload {
                try drawRedaction(
                    rect: rect,
                    style: style,
                    backingStore: backingStore,
                    imageBounds: imageBounds,
                    scale: scale,
                    redactionCache: redactionCache,
                    hooks: hooks,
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

        // Pass 5: Loupes on top, magnifying a post-redaction snapshot so secrets never leak.
        // Extract only each loupe's local source rect directly from bitmap memory when available
        // to avoid copying a full 100 MiB scrolling canvas on every composite.
        let loupeItems = document.items.compactMap { item -> (CGPoint, CGPoint, CGFloat, CGFloat, AnnotationStyle)? in
            if case .loupe(let sourceCenter, let displayCenter, let radius, let magnification) = item.payload {
                return (sourceCenter, displayCenter, radius, magnification, item.style)
            }
            return nil
        }

        if !loupeItems.isEmpty {
            let fallbackSnapshot: CGImage?
            if context.data == nil {
                guard let fullSnapshot = hooks.makeOutputImage(context) else {
                    throw CanvasCompositorError.outputImageCreationFailed
                }
                fallbackSnapshot = fullSnapshot
            } else {
                fallbackSnapshot = nil
            }

            for (sourceCenter, displayCenter, radius, magnification, style) in loupeItems {
                drawLoupe(
                    sourceCenter: sourceCenter,
                    displayCenter: displayCenter,
                    radius: radius,
                    magnification: magnification,
                    style: style,
                    snapshot: fallbackSnapshot,
                    imageSize: backingStore.pixelSize,
                    scale: scale,
                    context: context
                )
            }
        }

        guard let outputImage = hooks.makeOutputImage(context) else {
            throw CanvasCompositorError.outputImageCreationFailed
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
        imageBounds: CGRect,
        scale: CGFloat,
        redactionCache: RedactionRenderCache?,
        hooks: RenderHooks,
        context: CGContext
    ) throws {
        guard let r = sanitizedNonEmptyRect(rect) else { return }
        guard r.intersects(imageBounds) else { return }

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
                if let cached = redactionCache.smartFillColor(for: key), cached.alpha >= 0.99 {
                    fillColor = cached
                } else {
                    guard let computed = hooks.makeSmartFillColor(backingStore, r),
                          computed.alpha >= 0.99 else {
                        throw CanvasCompositorError.redactionFilterFailed(style: .smartFill)
                    }
                    redactionCache.storeSmartFillColor(computed, for: key)
                    fillColor = computed
                }
            } else {
                guard let computed = hooks.makeSmartFillColor(backingStore, r),
                      computed.alpha >= 0.99 else {
                    throw CanvasCompositorError.redactionFilterFailed(style: .smartFill)
                }
                fillColor = computed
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
                throw CanvasCompositorError.redactionFilterFailed(style: .pixelate)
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
                guard let created = hooks.makePixelatedImage(backingStore, clamped) else {
                    throw CanvasCompositorError.redactionFilterFailed(style: .pixelate)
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
                throw CanvasCompositorError.redactionFilterFailed(style: .blur)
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
                guard let created = hooks.makeBlurredImage(backingStore, clamped) else {
                    throw CanvasCompositorError.redactionFilterFailed(style: .blur)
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

    private static func extractRGBA8888Buffer(from image: CGImage) -> (data: Data, width: Int, height: Int)? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, rowBytes > 0 else { return nil }
        let (totalBytes, totalOverflow) = rowBytes.multipliedReportingOverflow(by: height)
        guard !totalOverflow, totalBytes > 0 else { return nil }

        var data = Data(count: totalBytes)
        let drawn: Bool = data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: rowBytes,
                      space: sRGBColorSpace,
                      bitmapInfo: rgbaBitmapInfo
                  ) else {
                return false
            }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return (data, width, height)
    }

    private static func makeRGBA8888CGImage(from data: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let rowBytes = width * 4
        guard data.count >= rowBytes * height,
              let provider = CGDataProvider(data: data as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowBytes,
            space: sRGBColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: rgbaBitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func makePixelatedImage(
        from backingStore: ImageBackingStore,
        clamped: PixelRect
    ) -> CGImage? {
        guard let cropped = backingStore.cgImage.cropping(to: clamped.cgRect),
              var buffer = extractRGBA8888Buffer(from: cropped) else {
            return nil
        }

        let w = buffer.width
        let h = buffer.height
        let rowStride = w * 4
        let blockSize = max(6, min(18, Int((CGFloat(h) * 0.28).rounded())))

        buffer.data.withUnsafeMutableBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }

            var by = 0
            while by < h {
                let yEnd = min(by + blockSize, h)
                var bx = 0
                while bx < w {
                    let xEnd = min(bx + blockSize, w)
                    let count = (yEnd - by) * (xEnd - bx)
                    var sumR = 0
                    var sumG = 0
                    var sumB = 0
                    var sumA = 0

                    for y in by..<yEnd {
                        let rowStart = y * rowStride
                        var i = rowStart + bx * 4
                        let rowEnd = rowStart + xEnd * 4
                        while i < rowEnd {
                            sumR += Int(basePtr[i])
                            sumG += Int(basePtr[i + 1])
                            sumB += Int(basePtr[i + 2])
                            sumA += Int(basePtr[i + 3])
                            i += 4
                        }
                    }

                    let half = count / 2
                    let meanR = UInt8((sumR + half) / count)
                    let meanG = UInt8((sumG + half) / count)
                    let meanB = UInt8((sumB + half) / count)
                    let meanA = UInt8((sumA + half) / count)

                    for y in by..<yEnd {
                        let rowStart = y * rowStride
                        var i = rowStart + bx * 4
                        let rowEnd = rowStart + xEnd * 4
                        while i < rowEnd {
                            basePtr[i] = meanR
                            basePtr[i + 1] = meanG
                            basePtr[i + 2] = meanB
                            basePtr[i + 3] = meanA
                            i += 4
                        }
                    }

                    bx = xEnd
                }
                by = yEnd
            }
        }

        return makeRGBA8888CGImage(from: buffer.data, width: w, height: h)
    }

    private static func makeBlurredImage(
        from backingStore: ImageBackingStore,
        clamped: PixelRect
    ) -> CGImage? {
        let targetW = Int(clamped.width)
        let targetH = Int(clamped.height)
        let clampedX = Int(clamped.x)
        let clampedY = Int(clamped.y)
        guard targetW > 0, targetH > 0 else { return nil }

        let blurRadius = min(20.0, max(6.0, clamped.height * 0.32))
        let pad = Int(ceil(blurRadius * 3.0))
        let imgW = backingStore.cgImage.width
        let imgH = backingStore.cgImage.height

        let expMinX = max(0, clampedX - pad)
        let expMinY = max(0, clampedY - pad)
        let expMaxX = min(imgW, clampedX + targetW + pad)
        let expMaxY = min(imgH, clampedY + targetH + pad)
        let expW = expMaxX - expMinX
        let expH = expMaxY - expMinY
        guard expW >= 1, expH >= 1 else { return nil }

        let offsetX = clampedX - expMinX
        let offsetY = clampedY - expMinY
        guard offsetX >= 0, offsetY >= 0, offsetX + targetW <= expW, offsetY + targetH <= expH else {
            return nil
        }

        let expandedRect = CGRect(x: expMinX, y: expMinY, width: expW, height: expH)
        guard let expandedCrop = backingStore.cgImage.cropping(to: expandedRect),
              var bufA = extractRGBA8888Buffer(from: expandedCrop),
              bufA.width == expW, bufA.height == expH else {
            return nil
        }

        let rowBytes = expW * 4
        var bufB = Data(count: bufA.data.count)
        let kernelSize = UInt32(max(3, Int((blurRadius * 2.828).rounded()) | 1))
        let flags = vImage_Flags(kvImageEdgeExtend)
        let isFullMatch = (offsetX == 0 && offsetY == 0 && targetW == expW && targetH == expH)

        if isFullMatch {
            let convolveOK: Bool = bufA.data.withUnsafeMutableBytes { rawA in
                bufB.withUnsafeMutableBytes { rawB in
                    guard let ptrA = rawA.baseAddress, let ptrB = rawB.baseAddress else {
                        return false
                    }
                    var imgA = vImage_Buffer(
                        data: ptrA,
                        height: vImagePixelCount(expH),
                        width: vImagePixelCount(expW),
                        rowBytes: rowBytes
                    )
                    var imgB = vImage_Buffer(
                        data: ptrB,
                        height: vImagePixelCount(expH),
                        width: vImagePixelCount(expW),
                        rowBytes: rowBytes
                    )

                    let tempSize = vImageTentConvolve_ARGB8888(
                        &imgA,
                        &imgB,
                        nil,
                        0,
                        0,
                        kernelSize,
                        kernelSize,
                        nil,
                        flags | vImage_Flags(kvImageGetTempBufferSize)
                    )
                    guard tempSize >= 0 else { return false }

                    func runThreePasses(tempPtr: UnsafeMutableRawPointer?) -> Bool {
                        guard vImageTentConvolve_ARGB8888(
                            &imgA, &imgB, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                        ) == kvImageNoError else { return false }
                        guard vImageTentConvolve_ARGB8888(
                            &imgB, &imgA, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                        ) == kvImageNoError else { return false }
                        guard vImageTentConvolve_ARGB8888(
                            &imgA, &imgB, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                        ) == kvImageNoError else { return false }
                        return true
                    }

                    if tempSize > 0 {
                        var temp = [UInt8](repeating: 0, count: tempSize)
                        return temp.withUnsafeMutableBytes { rawTemp in
                            runThreePasses(tempPtr: rawTemp.baseAddress)
                        }
                    } else {
                        return runThreePasses(tempPtr: nil)
                    }
                }
            }
            guard convolveOK else { return nil }
            return makeRGBA8888CGImage(from: bufB, width: targetW, height: targetH)
        }

        // Write Pass 3 directly into the exact target ROI buffer using native vImage ROI offsets,
        // skipping padded border convolution on Pass 3 and avoiding an extra row-copy + Data copy.
        let targetRowBytes = targetW * 4
        var outData = Data(count: targetRowBytes * targetH)
        let convolveOK: Bool = bufA.data.withUnsafeMutableBytes { rawA in
            bufB.withUnsafeMutableBytes { rawB in
                outData.withUnsafeMutableBytes { rawOut in
                    guard let ptrA = rawA.baseAddress,
                          let ptrB = rawB.baseAddress,
                          let ptrOut = rawOut.baseAddress else {
                        return false
                    }
                    var imgA = vImage_Buffer(
                        data: ptrA,
                        height: vImagePixelCount(expH),
                        width: vImagePixelCount(expW),
                        rowBytes: rowBytes
                    )
                    var imgB = vImage_Buffer(
                        data: ptrB,
                        height: vImagePixelCount(expH),
                        width: vImagePixelCount(expW),
                        rowBytes: rowBytes
                    )
                    var imgOut = vImage_Buffer(
                        data: ptrOut,
                        height: vImagePixelCount(targetH),
                        width: vImagePixelCount(targetW),
                        rowBytes: targetRowBytes
                    )

                    let tempSizeFull = vImageTentConvolve_ARGB8888(
                        &imgA,
                        &imgB,
                        nil,
                        0,
                        0,
                        kernelSize,
                        kernelSize,
                        nil,
                        flags | vImage_Flags(kvImageGetTempBufferSize)
                    )
                    let tempSizeROI = vImageTentConvolve_ARGB8888(
                        &imgA,
                        &imgOut,
                        nil,
                        vImagePixelCount(offsetX),
                        vImagePixelCount(offsetY),
                        kernelSize,
                        kernelSize,
                        nil,
                        flags | vImage_Flags(kvImageGetTempBufferSize)
                    )
                    guard tempSizeFull >= 0, tempSizeROI >= 0 else { return false }
                    let tempSize = max(tempSizeFull, tempSizeROI)

                    func runThreePasses(tempPtr: UnsafeMutableRawPointer?) -> Bool {
                        guard vImageTentConvolve_ARGB8888(
                            &imgA, &imgB, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                        ) == kvImageNoError else { return false }
                        guard vImageTentConvolve_ARGB8888(
                            &imgB, &imgA, tempPtr, 0, 0, kernelSize, kernelSize, nil, flags
                        ) == kvImageNoError else { return false }
                        guard vImageTentConvolve_ARGB8888(
                            &imgA,
                            &imgOut,
                            tempPtr,
                            vImagePixelCount(offsetX),
                            vImagePixelCount(offsetY),
                            kernelSize,
                            kernelSize,
                            nil,
                            flags
                        ) == kvImageNoError else { return false }
                        return true
                    }

                    if tempSize > 0 {
                        var temp = [UInt8](repeating: 0, count: tempSize)
                        return temp.withUnsafeMutableBytes { rawTemp in
                            runThreePasses(tempPtr: rawTemp.baseAddress)
                        }
                    } else {
                        return runThreePasses(tempPtr: nil)
                    }
                }
            }
        }

        guard convolveOK else { return nil }
        return makeRGBA8888CGImage(from: outData, width: targetW, height: targetH)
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
        snapshot: CGImage?,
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
           let croppedSnapshot = extractLocalSnapshot(
            from: context,
            fallbackSnapshot: snapshot,
            rect: clampedSource
           ) {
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

    private static func extractLocalSnapshot(
        from context: CGContext,
        fallbackSnapshot: CGImage?,
        rect: PixelRect
    ) -> CGImage? {
        if let fallbackSnapshot {
            return fallbackSnapshot.cropping(to: rect.cgRect)
        }
        guard let rawBase = context.data else {
            return nil
        }
        let ctxW = context.width
        let ctxH = context.height
        let srcBytesPerRow = context.bytesPerRow
        let x = Int(rect.x)
        let y = Int(rect.y)
        let w = Int(rect.width)
        let h = Int(rect.height)
        guard x >= 0, y >= 0, w > 0, h > 0,
              x + w <= ctxW, y + h <= ctxH,
              srcBytesPerRow >= ctxW * 4 else {
            return nil
        }

        let dstBytesPerRow = w * 4
        var croppedBytes = Data(count: dstBytesPerRow * h)
        croppedBytes.withUnsafeMutableBytes { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            for row in 0..<h {
                let srcRowPtr = rawBase.advanced(by: (y + row) * srcBytesPerRow + x * 4)
                let dstRowPtr = dstBase.advanced(by: row * dstBytesPerRow)
                memcpy(dstRowPtr, srcRowPtr, dstBytesPerRow)
            }
        }
        return makeRGBA8888CGImage(from: croppedBytes, width: w, height: h)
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
