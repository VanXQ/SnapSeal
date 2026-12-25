import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

private func makePatternImage(
    width: Int,
    height: Int,
    colorSpace: CGColorSpace
) -> CGImage {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let offset = (y * width + x) * 4
            bytes[offset] = UInt8((x * 7 + y * 3) & 0xFF)
            bytes[offset + 1] = UInt8((x * 5 + y * 11 + 40) & 0xFF)
            bytes[offset + 2] = UInt8((x * 13 + y * 2 + 90) & 0xFF)
            bytes[offset + 3] = 0xFF
        }
    }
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

private func readRGBAPixels(of image: CGImage, in colorSpace: CGColorSpace) -> [UInt8] {
    let width = image.width
    let height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

@Test func smallCropDetachesDataProviderAndPreservesDisplayP3AndExactPixels() throws {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let parentImage = makePatternImage(width: 400, height: 300, colorSpace: p3)
    let parentStore = ImageBackingStore(cgImage: parentImage, scaleFactor: 2.0)

    // 80x60 = 4,800 px = 4% of 120,000 px (< 75% threshold -> must materialize & detach).
    let cropRect = PixelRect(x: 50, y: 40, width: 80, height: 60)
    let croppedStore = try #require(parentStore.cropped(to: cropRect))

    #expect(croppedStore.cgImage.width == 80)
    #expect(croppedStore.cgImage.height == 60)
    #expect(croppedStore.scaleFactor == 2.0)
    #expect(croppedStore.cgImage.dataProvider !== parentStore.cgImage.dataProvider)
    #expect(croppedStore.cgImage.colorSpace?.name == CGColorSpace.displayP3)

    // Compare against raw CoreGraphics crop in the same Display P3 space for bit-exact RGBA parity.
    let referenceCrop = try #require(parentImage.cropping(to: cropRect.cgRect))
    let actualPixels = readRGBAPixels(of: croppedStore.cgImage, in: p3)
    let expectedPixels = readRGBAPixels(of: referenceCrop, in: p3)
    #expect(actualPixels == expectedPixels)
}

@Test func nearFullCropPreservesExactPixelsColorSpaceAndScaleFactor() throws {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let parentImage = makePatternImage(width: 200, height: 200, colorSpace: p3)
    let parentStore = ImageBackingStore(cgImage: parentImage, scaleFactor: 3.0)

    // 180x180 = 32,400 px = 81% of 40,000 px (>= 75% threshold -> zero-copy cropping).
    let cropRect = PixelRect(x: 10, y: 10, width: 180, height: 180)
    let croppedStore = try #require(parentStore.cropped(to: cropRect))

    #expect(croppedStore.cgImage.width == 180)
    #expect(croppedStore.cgImage.height == 180)
    #expect(croppedStore.scaleFactor == 3.0)
    #expect(croppedStore.cgImage.colorSpace?.name == CGColorSpace.displayP3)

    let referenceCrop = try #require(parentImage.cropping(to: cropRect.cgRect))
    #expect(readRGBAPixels(of: croppedStore.cgImage, in: p3) == readRGBAPixels(of: referenceCrop, in: p3))
}

@Test func nonRGBSmallCropFallsBackToSRGBAndDetachesCleanly() throws {
    let gray = CGColorSpaceCreateDeviceGray()
    let width = 200
    let height = 200
    var grayBytes = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
        for x in 0..<width {
            grayBytes[y * width + x] = UInt8((x + y) & 0xFF)
        }
    }
    let parentGrayImage = grayBytes.withUnsafeMutableBytes { buffer -> CGImage in
        let ctx = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: gray,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        return ctx.makeImage()!
    }

    let store = ImageBackingStore(cgImage: parentGrayImage, scaleFactor: 2.0)
    let cropped = try #require(store.cropped(to: PixelRect(x: 20, y: 20, width: 40, height: 40)))

    #expect(cropped.cgImage.width == 40)
    #expect(cropped.cgImage.height == 40)
    #expect(cropped.cgImage.dataProvider !== parentGrayImage.dataProvider)
    #expect(cropped.cgImage.colorSpace?.model == .rgb)
}
