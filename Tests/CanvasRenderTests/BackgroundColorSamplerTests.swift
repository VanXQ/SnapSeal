import CanvasModel
import CoreGraphics
import Testing
@testable import CanvasRender

private func makeSolidAndPatchImage(
    width: Int,
    height: Int,
    pixelWriter: (_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8, UInt8)
) -> ImageBackingStore {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let (r, g, b, a) = pixelWriter(x, y)
            let offset = (y * width + x) * 4
            bytes[offset] = r
            bytes[offset + 1] = g
            bytes[offset + 2] = b
            bytes[offset + 3] = a
        }
    }
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let image = bytes.withUnsafeMutableBytes { buffer -> CGImage in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        return context.makeImage()!
    }
    return ImageBackingStore(cgImage: image, scaleFactor: 1.0)
}

@Test func medianBorderColorRecoversDarkBackgroundDespiteOutliers() {
    let innerRect = CGRect(x: 20, y: 20, width: 40, height: 20)
    let store = makeSolidAndPatchImage(width: 80, height: 60) { x, y in
        // Bright white inner secret region
        if x >= 20 && x < 60 && y >= 20 && y < 40 {
            return (0xFF, 0xFF, 0xFF, 0xFF)
        }
        // Anti-aliased bright outlier pixels directly adjacent to top border
        if y == 19 && (22...27).contains(x) {
            return (0xFF, 0xFF, 0xFF, 0xFF)
        }
        // #1E1E1E dark background
        return (0x1E, 0x1E, 0x1E, 0xFF)
    }

    let sampled = BackgroundColorSampler.medianBorderColor(in: store, around: innerRect)
    let r = Int((sampled.red * 255).rounded())
    let g = Int((sampled.green * 255).rounded())
    let b = Int((sampled.blue * 255).rounded())

    #expect(abs(r - 30) <= 2)
    #expect(abs(g - 30) <= 2)
    #expect(abs(b - 30) <= 2)
    #expect(sampled.alpha == 1.0)
}

@Test func medianBorderColorHandlesBorderTouchingAndFullImageFallback() {
    // 1. Top-left border-touching rect (0, 0, 40, 20): only right & bottom exterior strips exist.
    let cornerStore = makeSolidAndPatchImage(width: 80, height: 60) { x, y in
        if x < 40 && y < 20 {
            return (0xFF, 0xFF, 0xFF, 0xFF)
        }
        return (0x2A, 0x3B, 0x4C, 0xFF) // (42, 59, 76)
    }
    let cornerColor = BackgroundColorSampler.medianBorderColor(
        in: cornerStore,
        around: CGRect(x: 0, y: 0, width: 40, height: 20)
    )
    #expect(abs(Int((cornerColor.red * 255).rounded()) - 42) <= 2)
    #expect(abs(Int((cornerColor.green * 255).rounded()) - 59) <= 2)
    #expect(abs(Int((cornerColor.blue * 255).rounded()) - 76) <= 2)
    #expect(cornerColor.alpha == 1.0)

    // 2. Full-image rect (0, 0, 80, 60): no exterior pixels exist -> falls back to rect's outer edge.
    let fullStore = makeSolidAndPatchImage(width: 80, height: 60) { x, y in
        let isOuterEdge = x < 3 || x >= 77 || y < 3 || y >= 57
        if isOuterEdge {
            return (0x33, 0x44, 0x55, 0xFF) // (51, 68, 85)
        }
        return (0xFF, 0xFF, 0xFF, 0xFF)
    }
    let fullColor = BackgroundColorSampler.medianBorderColor(
        in: fullStore,
        around: CGRect(x: 0, y: 0, width: 80, height: 60)
    )
    #expect(abs(Int((fullColor.red * 255).rounded()) - 51) <= 2)
    #expect(abs(Int((fullColor.green * 255).rounded()) - 68) <= 2)
    #expect(abs(Int((fullColor.blue * 255).rounded()) - 85) <= 2)
    #expect(fullColor.alpha == 1.0)
}

@Test func medianBorderColorGuardsNonFiniteEmptyAndOutOfBoundsRects() {
    let store = makeSolidAndPatchImage(width: 40, height: 40) { _, _ in
        (0x20, 0x20, 0x20, 0xFF)
    }

    let degenerateRects: [CGRect] = [
        .zero,
        .null,
        .infinite,
        CGRect(x: 10, y: 10, width: 0, height: 20),
        CGRect(x: CGFloat.nan, y: 10, width: 20, height: 20),
        CGRect(x: 10, y: CGFloat.infinity, width: 20, height: 20),
        CGRect(x: 500, y: 500, width: 20, height: 20)
    ]

    for rect in degenerateRects {
        let color = BackgroundColorSampler.medianBorderColor(in: store, around: rect, ringThickness: 0)
        #expect(color.red.isFinite && color.red >= 0 && color.red <= 1)
        #expect(color.green.isFinite && color.green >= 0 && color.green <= 1)
        #expect(color.blue.isFinite && color.blue >= 0 && color.blue <= 1)
        #expect(color.alpha == 1.0)
    }
}
