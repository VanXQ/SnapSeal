import CoreGraphics
import CanvasModel
import Testing
@testable import CanvasRender

private func makeSRGBImage(
    width: Int,
    height: Int,
    pixelWriter: (_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8, UInt8)
) -> CGImage {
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
    return bytes.withUnsafeMutableBytes { buffer in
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
}

@Test func pixelSamplerReadsExactRGBAndHexFromCGImage() throws {
    // Row 0 in memory is top row (y = 0 in top-left Image Pixel Space)
    // Row height-1 in memory is bottom row (y = height - 1 in top-left Image Pixel Space)
    let image = makeSRGBImage(width: 4, height: 4) { x, y in
        if x == 0 && y == 0 {
            // Top-left: #3B82F6 (59, 130, 246)
            return (0x3B, 0x82, 0xF6, 0xFF)
        } else if x == 3 && y == 0 {
            // Top-right: #10B981 (16, 185, 129)
            return (0x10, 0xB9, 0x81, 0xFF)
        } else if x == 0 && y == 3 {
            // Bottom-left: #EF4444 (239, 68, 68)
            return (0xEF, 0x44, 0x44, 0xFF)
        } else if x == 3 && y == 3 {
            // Bottom-right: #F59E0B (245, 158, 11)
            return (0xF5, 0x9E, 0x0B, 0xFF)
        } else {
            // Interior: #1E293B (30, 41, 59)
            return (0x1E, 0x29, 0x3B, 0xFF)
        }
    }
    let backingStore = ImageBackingStore(cgImage: image, scaleFactor: 2.0)

    // Exact top-left pixel (#3B82F6)
    let topLeft = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 0, y: 0)))
    #expect(topLeft == SampledPixelColor(red: 0x3B, green: 0x82, blue: 0xF6))
    #expect(topLeft.hexString == "#3B82F6")

    // Distinct corners verify top-left Y=0 vs bottom Y=height-1 mapping
    let topRight = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 3.4, y: 0.2)))
    #expect(topRight.hexString == "#10B981")

    let bottomLeft = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 0.9, y: 3.1)))
    #expect(bottomLeft.hexString == "#EF4444")

    let bottomRight = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 3, y: 3)))
    #expect(bottomRight.hexString == "#F59E0B")

    let interior = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 1, y: 2)))
    #expect(interior.hexString == "#1E293B")

    // Out-of-bounds coordinates clamp safely to image edges without crashing
    let clampedTopLeft = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: -50, y: -100)))
    #expect(clampedTopLeft.hexString == "#3B82F6")

    let clampedBottomRight = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 9999, y: 9999)))
    #expect(clampedBottomRight.hexString == "#F59E0B")

    let extremePositive = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 1e30, y: 1e30)))
    #expect(extremePositive.hexString == "#F59E0B")

    let extremeNegative = try #require(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: -1e30, y: -1e30)))
    #expect(extremeNegative.hexString == "#3B82F6")

    // Non-finite coordinates return nil
    #expect(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: CGFloat.nan, y: 0)) == nil)
    #expect(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: 0, y: CGFloat.infinity)) == nil)
    #expect(LoupePixelSampler.sample(in: backingStore, atPixel: CGPoint(x: -CGFloat.infinity, y: 1)) == nil)
}

@Test func pixelSamplerHandlesDisplayP3ImageConsistentInSRGB() throws {
    let p3Space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    var bytes: [UInt8] = [
        0xFF, 0xFF, 0xFF, 0xFF, // (0,0) white
        0x00, 0x00, 0x00, 0xFF, // (1,0) black
        0xCC, 0x33, 0x33, 0xFF  // (2,0) chromatic Display P3 red (204, 51, 51)
    ]
    let p3Image = try bytes.withUnsafeMutableBytes { buffer -> CGImage in
        let context = try #require(CGContext(
            data: buffer.baseAddress,
            width: 3,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 12,
            space: p3Space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        return try #require(context.makeImage())
    }
    let store = ImageBackingStore(cgImage: p3Image, scaleFactor: 2.0)

    let white = try #require(LoupePixelSampler.sample(in: store, atPixel: CGPoint(x: 0, y: 0)))
    #expect(white.hexString == "#FFFFFF")

    let black = try #require(LoupePixelSampler.sample(in: store, atPixel: CGPoint(x: 1, y: 0)))
    #expect(black.hexString == "#000000")

    // Display P3 (204, 51, 51) is more saturated than sRGB (204, 51, 51), so sRGB conversion boosts red and lowers green/blue.
    let chromatic = try #require(LoupePixelSampler.sample(in: store, atPixel: CGPoint(x: 2, y: 0)))
    #expect(chromatic != SampledPixelColor(red: 0xCC, green: 0x33, blue: 0x33))
    #expect(chromatic.red > 0xCC)
    #expect(chromatic.green < 0x33)
    #expect(chromatic.blue < 0x33)
}

// MARK: - FastPixelSampler Parity Tests

private func makeCGImageFromBytes(
    width: Int,
    height: Int,
    bytes: [UInt8],
    colorSpace: CGColorSpace,
    bitmapInfo: CGBitmapInfo
) throws -> CGImage {
    let data = try #require(CFDataCreate(nil, bytes, bytes.count))
    let provider = try #require(CGDataProvider(data: data))
    return try #require(CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo,
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    ))
}

@Test func fastPixelSamplerMatchesReferenceOnBigEndianRGBASRGB() throws {
    let image = makeSRGBImage(width: 4, height: 3) { x, y in
        let r = UInt8((x * 60 + 15) & 0xFF)
        let g = UInt8((y * 80 + 25) & 0xFF)
        let b = UInt8(((x + y) * 35 + 10) & 0xFF)
        return (r, g, b, 0xFF)
    }
    let store = ImageBackingStore(cgImage: image, scaleFactor: 2.0)
    let fast = FastPixelSampler(backingStore: store)
    #expect(fast.usesDirectFastPath)

    for y in 0..<3 {
        for x in 0..<4 {
            let pt = CGPoint(x: Double(x) + 0.3, y: Double(y) + 0.7)
            let expected = try #require(LoupePixelSampler.sample(in: store, atPixel: pt))
            let actual = try #require(fast.sample(atPixel: pt))
            #expect(actual == expected)
        }
    }

    // Edge clamping and non-finite guards
    #expect(fast.sample(atPixel: CGPoint(x: -50, y: -50)) == LoupePixelSampler.sample(in: store, atPixel: CGPoint(x: -50, y: -50)))
    #expect(fast.sample(atPixel: CGPoint(x: 9999, y: 9999)) == LoupePixelSampler.sample(in: store, atPixel: CGPoint(x: 9999, y: 9999)))
    #expect(fast.sample(atPixel: CGPoint(x: CGFloat.nan, y: 0)) == nil)
    #expect(fast.sample(atPixel: CGPoint(x: 0, y: CGFloat.infinity)) == nil)
}

@Test func fastPixelSamplerMatchesReferenceOnLittleEndianBGRASRGB() throws {
    let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    // ScreenCaptureKit native 32BGRA memory layout: [B, G, R, A]
    let pixels: [(b: UInt8, g: UInt8, r: UInt8, a: UInt8)] = [
        (0xF6, 0x82, 0x3B, 0xFF), // #3B82F6
        (0x81, 0xB9, 0x10, 0xFF), // #10B981
        (0x44, 0x44, 0xEF, 0xFF), // #EF4444
        (0x0B, 0x9E, 0xF5, 0xFF)  // #F59E0B
    ]
    let bytes = pixels.flatMap { [$0.b, $0.g, $0.r, $0.a] }
    let bgraPremul = try makeCGImageFromBytes(
        width: 2,
        height: 2,
        bytes: bytes,
        colorSpace: srgb,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    )
    let store = ImageBackingStore(cgImage: bgraPremul, scaleFactor: 2.0)
    let fast = FastPixelSampler(backingStore: store)
    #expect(fast.usesDirectFastPath)

    for y in 0..<2 {
        for x in 0..<2 {
            let pt = CGPoint(x: x, y: y)
            let expected = try #require(LoupePixelSampler.sample(in: store, atPixel: pt))
            let actual = try #require(fast.sample(atPixel: pt))
            #expect(actual == expected)
        }
    }
    #expect(try #require(fast.sample(atPixel: CGPoint(x: 0, y: 0))).hexString == "#3B82F6")
    #expect(try #require(fast.sample(atPixel: CGPoint(x: 1, y: 0))).hexString == "#10B981")
    #expect(try #require(fast.sample(atPixel: CGPoint(x: 0, y: 1))).hexString == "#EF4444")
    #expect(try #require(fast.sample(atPixel: CGPoint(x: 1, y: 1))).hexString == "#F59E0B")
}

@Test func fastPixelSamplerMatchesReferenceOnPremultipliedSemiTransparentSRGB() throws {
    let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    // Valid premultiplied RGBA pixels spanning alpha = 0, 64, 128, 255
    let bytes: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, // (0,0) fully transparent
        0x20, 0x30, 0x40, 0x40, // (1,0) alpha = 64
        0x64, 0x32, 0x19, 0x80, // (0,1) alpha = 128
        0xDC, 0x5A, 0x28, 0xFF  // (1,1) opaque
    ]
    let image = try makeCGImageFromBytes(
        width: 2,
        height: 2,
        bytes: bytes,
        colorSpace: srgb,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    )
    let store = ImageBackingStore(cgImage: image, scaleFactor: 2.0)
    let fast = FastPixelSampler(backingStore: store)
    #expect(fast.usesDirectFastPath)

    for y in 0..<2 {
        for x in 0..<2 {
            let pt = CGPoint(x: x, y: y)
            let expected = try #require(LoupePixelSampler.sample(in: store, atPixel: pt))
            let actual = try #require(fast.sample(atPixel: pt))
            #expect(actual == expected)
        }
    }
}

@Test func fastPixelSamplerMatchesReferenceOnDisplayP3WideGamut() throws {
    let p3Space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let bytes: [UInt8] = [
        0xFF, 0xFF, 0xFF, 0xFF, // (0,0) white
        0x00, 0x00, 0x00, 0xFF, // (1,0) black
        0xCC, 0x33, 0x33, 0xFF, // (2,0) saturated Display P3 red
        0x22, 0xBB, 0x44, 0x80  // (3,0) semi-transparent Display P3 green (premul)
    ]
    let p3Image = try makeCGImageFromBytes(
        width: 4,
        height: 1,
        bytes: bytes,
        colorSpace: p3Space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    )
    let store = ImageBackingStore(cgImage: p3Image, scaleFactor: 2.0)
    let fast = FastPixelSampler(backingStore: store)
    #expect(!fast.usesDirectFastPath)

    // Sample repeatedly across pixels (including after opaque white -> semi-transparent) to verify
    // the reused 1x1 CGContext clears cleanly and matches LoupePixelSampler identically.
    for x in [0, 3, 2, 1, 3, 0] {
        let pt = CGPoint(x: x, y: 0)
        let expected = try #require(LoupePixelSampler.sample(in: store, atPixel: pt))
        let actual = try #require(fast.sample(atPixel: pt))
        #expect(actual == expected)
    }
}

// MARK: - PixelLoupeView GPU contentsRect Geometry Tests

@Test func loupePreviewGeometryCenterPixelFillsPreviewBoundsWithFlippedContentsRect() throws {
    let previewBounds = CGRect(x: 0, y: 0, width: 136, height: 88)
    let geom = try #require(
        PixelLoupeView.computePreviewGeometry(
            pixelX: 500,
            pixelY: 300,
            imageWidth: 1000,
            imageHeight: 600,
            previewBounds: previewBounds
        )
    )

    #expect(geom.destFrame == previewBounds)
    #expect(abs(geom.contentsRect.origin.x - (492.0 / 1000.0)) < 1e-9)
    #expect(abs(geom.contentsRect.origin.y - ((600.0 - 306.0) / 600.0)) < 1e-9)
    #expect(abs(geom.contentsRect.width - (17.0 / 1000.0)) < 1e-9)
    #expect(abs(geom.contentsRect.height - (11.0 / 600.0)) < 1e-9)
}

@Test func loupePreviewGeometryTopLeftCornerOffsetsDestFrameWithoutStretching() throws {
    let previewBounds = CGRect(x: 0, y: 0, width: 136, height: 88)
    let geom = try #require(
        PixelLoupeView.computePreviewGeometry(
            pixelX: 0,
            pixelY: 0,
            imageWidth: 1000,
            imageHeight: 600,
            previewBounds: previewBounds
        )
    )

    #expect(geom.contentsRect.minX == 0.0)
    #expect(abs(geom.contentsRect.maxY - 1.0) < 1e-9)
    #expect(abs(geom.contentsRect.width - (9.0 / 1000.0)) < 1e-9)
    #expect(abs(geom.contentsRect.height - (6.0 / 600.0)) < 1e-9)

    // 8 empty columns to the left (64pt), 5 empty rows above top edge (destMaxY = 48pt, destMinY = 0pt)
    #expect(geom.destFrame == CGRect(x: 64, y: 0, width: 72, height: 48))
}

@Test func loupePreviewGeometryBottomRightCornerClampsToBottomLeftOfContentsRect() throws {
    let previewBounds = CGRect(x: 0, y: 0, width: 136, height: 88)
    let geom = try #require(
        PixelLoupeView.computePreviewGeometry(
            pixelX: 999,
            pixelY: 599,
            imageWidth: 1000,
            imageHeight: 600,
            previewBounds: previewBounds
        )
    )

    #expect(abs(geom.contentsRect.maxX - 1.0) < 1e-9)
    #expect(geom.contentsRect.minY == 0.0)
    #expect(abs(geom.contentsRect.width - (9.0 / 1000.0)) < 1e-9)
    #expect(abs(geom.contentsRect.height - (6.0 / 600.0)) < 1e-9)

    // 9 visible columns on the left (0..72), 6 visible rows at the top (40..88)
    #expect(geom.destFrame == CGRect(x: 0, y: 40, width: 72, height: 48))
}
