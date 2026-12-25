import CanvasModel
import CoreGraphics
import Foundation

public struct SampledPixelColor: Sendable, Equatable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }
}

/// Samples exact sRGB pixel values from an `ImageBackingStore` in top-left Image Pixel Space.
public enum LoupePixelSampler {
    public static func sample(
        in backingStore: ImageBackingStore,
        atPixel pixelPoint: CGPoint
    ) -> SampledPixelColor? {
        guard pixelPoint.x.isFinite, pixelPoint.y.isFinite else {
            return nil
        }

        let maxW = backingStore.cgImage.width
        let maxH = backingStore.cgImage.height
        guard maxW > 0, maxH > 0 else {
            return nil
        }

        // Clamp in CGFloat space first to prevent Int overflow on extreme finite coordinates.
        let clampedX = Int(min(max(0, floor(pixelPoint.x)), CGFloat(maxW - 1)))
        let clampedY = Int(min(max(0, floor(pixelPoint.y)), CGFloat(maxH - 1)))

        let cropRect = CGRect(x: clampedX, y: clampedY, width: 1, height: 1)
        guard let pixelImage = backingStore.cgImage.cropping(to: cropRect) else {
            return nil
        }

        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        return pixel.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: 1,
                      height: 1,
                      bitsPerComponent: 8,
                      bytesPerRow: 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return nil
            }

            context.interpolationQuality = .none
            context.draw(pixelImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return SampledPixelColor(red: buffer[0], green: buffer[1], blue: buffer[2])
        }
    }
}
