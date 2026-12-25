import CoreGraphics
import Foundation

public struct PixelRect: Sendable, Equatable, Hashable {
    public var x: CGFloat
    public var y: CGFloat
    public var width: CGFloat
    public var height: CGFloat

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(cgRect: CGRect) {
        let normalized = cgRect.standardized
        self.x = normalized.origin.x
        self.y = normalized.origin.y
        self.width = normalized.size.width
        self.height = normalized.size.height
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var isEmpty: Bool {
        width <= 0 || height <= 0
    }

    public func integralClamped(to bounds: CGSize) -> PixelRect? {
        guard !isEmpty,
              x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              bounds.width.isFinite, bounds.height.isFinite else {
            return nil
        }
        let maxW = max(0, floor(bounds.width))
        let maxH = max(0, floor(bounds.height))
        let minX = max(0, min(maxW, floor(x)))
        let minY = max(0, min(maxH, floor(y)))
        let maxX = max(minX, min(maxW, ceil(x + width)))
        let maxY = max(minY, min(maxH, ceil(y + height)))
        let w = maxX - minX
        let h = maxY - minY
        guard w >= 1, h >= 1 else { return nil }
        return PixelRect(x: minX, y: minY, width: w, height: h)
    }
}

/// Immutable, thread-safe wrapper around a physical-pixel CGImage.
public final class ImageBackingStore: Sendable {
    public let cgImage: CGImage
    public let scaleFactor: CGFloat

    public init(cgImage: CGImage, scaleFactor: CGFloat) {
        self.cgImage = cgImage
        self.scaleFactor = max(1.0, scaleFactor)
    }

    public var pixelSize: CGSize {
        CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
    }

    public var logicalSize: CGSize {
        CGSize(width: pixelSize.width / scaleFactor, height: pixelSize.height / scaleFactor)
    }

    /// Crops using top-left Image Pixel Space coordinates.
    /// When the cropped area is strictly less than 75% of the source image area,
    /// materializes the sub-image into a compact, independent `CGImage` so small
    /// crops do not retain the full-display backing buffer / `IOSurface`.
    public func cropped(to pixelRect: PixelRect) -> ImageBackingStore? {
        guard let clamped = pixelRect.integralClamped(to: pixelSize),
              let croppedImage = cgImage.cropping(to: clamped.cgRect) else {
            return nil
        }

        let sourceArea = Double(cgImage.width) * Double(cgImage.height)
        let croppedArea = Double(croppedImage.width) * Double(croppedImage.height)
        let resolvedImage: CGImage
        if sourceArea > 0, croppedArea < 0.75 * sourceArea {
            resolvedImage = Self.materializeDetachedImage(croppedImage)
        } else {
            resolvedImage = croppedImage
        }

        return ImageBackingStore(cgImage: resolvedImage, scaleFactor: scaleFactor)
    }

    private static func materializeDetachedImage(_ cropped: CGImage) -> CGImage {
        let width = cropped.width
        let height = cropped.height
        guard width > 0, height > 0 else { return cropped }

        let fallbackColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let candidateColorSpaces: [CGColorSpace]
        if let sourceSpace = cropped.colorSpace,
           sourceSpace.model == .rgb,
           sourceSpace.supportsOutput {
            candidateColorSpaces = [sourceSpace, fallbackColorSpace]
        } else {
            candidateColorSpaces = [fallbackColorSpace]
        }

        let preferredBitmapInfos: [UInt32] = [
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ]

        let drawRect = CGRect(x: 0, y: 0, width: width, height: height)
        for colorSpace in candidateColorSpaces {
            for bitmapInfo in preferredBitmapInfos {
                if let context = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) {
                    context.interpolationQuality = .none
                    context.draw(cropped, in: drawRect)
                    if let detached = context.makeImage() {
                        return detached
                    }
                }
            }
        }

        return cropped
    }
}
