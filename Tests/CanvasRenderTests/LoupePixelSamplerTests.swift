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
