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

/// Zero-allocation high-frequency pixel sampler bound to a single `ImageBackingStore`.
///
/// - For standard 8-bpc 32-bpp sRGB images (big-endian RGBA/ARGB and little-endian BGRA/ABGR),
///   caches the backing `CFData` once and reads exact sRGB values in O(1) with zero allocations
///   and zero `CGContext` creation.
/// - For Display P3, wide-gamut, or non-standard pixel formats, lazily allocates a single reusable
///   4-byte pixel buffer and 1×1 sRGB `CGContext` (freed in `deinit`) to maintain exact color-space
///   conversion parity with `LoupePixelSampler.sample(in:atPixel:)`.
public final class FastPixelSampler {
    private enum ChannelLayout {
        case rgba
        case argb
        case bgra
        case abgr
    }

    private enum AlphaHandling {
        case opaque
        case premultiplied
        case straight
    }

    private struct DirectBuffer {
        let data: CFData
        let basePtr: UnsafePointer<UInt8>
        let length: Int
        let bytesPerRow: Int
        let layout: ChannelLayout
        let alphaHandling: AlphaHandling
    }

    private let backingStore: ImageBackingStore
    private let imageWidth: Int
    private let imageHeight: Int
    private let directBuffer: DirectBuffer?

    private var fallbackBuffer: UnsafeMutableRawPointer?
    private var fallbackContext: CGContext?

    internal var usesDirectFastPath: Bool {
        directBuffer != nil
    }

    public init(backingStore: ImageBackingStore) {
        self.backingStore = backingStore
        let cgImage = backingStore.cgImage
        self.imageWidth = cgImage.width
        self.imageHeight = cgImage.height
        self.directBuffer = Self.makeDirectBuffer(for: cgImage)
    }

    deinit {
        fallbackContext = nil
        fallbackBuffer?.deallocate()
        fallbackBuffer = nil
    }

    public func sample(atPixel pixelPoint: CGPoint) -> SampledPixelColor? {
        guard pixelPoint.x.isFinite, pixelPoint.y.isFinite else {
            return nil
        }
        guard imageWidth > 0, imageHeight > 0 else {
            return nil
        }

        let clampedX = Int(min(max(0, floor(pixelPoint.x)), CGFloat(imageWidth - 1)))
        let clampedY = Int(min(max(0, floor(pixelPoint.y)), CGFloat(imageHeight - 1)))

        if let direct = directBuffer {
            let offset = clampedY * direct.bytesPerRow + clampedX * 4
            if offset >= 0 && offset + 3 < direct.length {
                let ptr = direct.basePtr
                let r: UInt8
                let g: UInt8
                let b: UInt8
                let a: UInt8
                switch direct.layout {
                case .rgba:
                    r = ptr[offset]
                    g = ptr[offset + 1]
                    b = ptr[offset + 2]
                    a = ptr[offset + 3]
                case .argb:
                    a = ptr[offset]
                    r = ptr[offset + 1]
                    g = ptr[offset + 2]
                    b = ptr[offset + 3]
                case .bgra:
                    b = ptr[offset]
                    g = ptr[offset + 1]
                    r = ptr[offset + 2]
                    a = ptr[offset + 3]
                case .abgr:
                    a = ptr[offset]
                    b = ptr[offset + 1]
                    g = ptr[offset + 2]
                    r = ptr[offset + 3]
                }

                switch direct.alphaHandling {
                case .opaque:
                    return SampledPixelColor(red: r, green: g, blue: b)
                case .premultiplied:
                    if a == 0 {
                        return SampledPixelColor(red: 0, green: 0, blue: 0)
                    }
                    // Compositing valid premultiplied sRGB over opaque black (matching
                    // LoupePixelSampler's noneSkipLast sRGB target) yields exact (r, g, b).
                    if a == 255 || (r <= a && g <= a && b <= a) {
                        return SampledPixelColor(red: r, green: g, blue: b)
                    }
                case .straight:
                    if a == 255 {
                        return SampledPixelColor(red: r, green: g, blue: b)
                    }
                    if a == 0 {
                        return SampledPixelColor(red: 0, green: 0, blue: 0)
                    }
                }
            }
        }

        return sampleViaFallbackContext(clampedX: clampedX, clampedY: clampedY)
    }

    private func sampleViaFallbackContext(clampedX: Int, clampedY: Int) -> SampledPixelColor? {
        let cropRect = CGRect(x: clampedX, y: clampedY, width: 1, height: 1)
        guard let pixelImage = backingStore.cgImage.cropping(to: cropRect) else {
            return nil
        }

        guard let (buffer, context) = ensureFallbackContext() else {
            return nil
        }

        buffer.storeBytes(of: UInt32(0), as: UInt32.self)
        context.draw(pixelImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        return SampledPixelColor(red: bytes[0], green: bytes[1], blue: bytes[2])
    }

    private func ensureFallbackContext() -> (UnsafeMutableRawPointer, CGContext)? {
        if let buffer = fallbackBuffer, let context = fallbackContext {
            return (buffer, context)
        }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 4, alignment: 4)
        buffer.storeBytes(of: UInt32(0), as: UInt32.self)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: buffer,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            buffer.deallocate()
            return nil
        }

        context.interpolationQuality = .none
        fallbackBuffer = buffer
        fallbackContext = context
        return (buffer, context)
    }

    private static func makeDirectBuffer(for cgImage: CGImage) -> DirectBuffer? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }
        guard cgImage.colorSpace?.name == CGColorSpace.sRGB else { return nil }
        guard cgImage.bitsPerComponent == 8, cgImage.bitsPerPixel == 32 else { return nil }
        guard !cgImage.bitmapInfo.contains(.floatComponents) else { return nil }

        let byteOrder = cgImage.bitmapInfo.intersection(.byteOrderMask)
        let isLittleEndian: Bool
        switch byteOrder {
        case .byteOrder32Little:
            isLittleEndian = true
        case .byteOrder32Big, .byteOrderDefault:
            isLittleEndian = false
        default:
            return nil
        }

        let isAlphaFirst: Bool
        let alphaHandling: AlphaHandling
        switch cgImage.alphaInfo {
        case .noneSkipLast:
            isAlphaFirst = false
            alphaHandling = .opaque
        case .noneSkipFirst:
            isAlphaFirst = true
            alphaHandling = .opaque
        case .premultipliedLast:
            isAlphaFirst = false
            alphaHandling = .premultiplied
        case .premultipliedFirst:
            isAlphaFirst = true
            alphaHandling = .premultiplied
        case .last:
            isAlphaFirst = false
            alphaHandling = .straight
        case .first:
            isAlphaFirst = true
            alphaHandling = .straight
        default:
            return nil
        }

        let layout: ChannelLayout
        if isLittleEndian {
            layout = isAlphaFirst ? .bgra : .abgr
        } else {
            layout = isAlphaFirst ? .argb : .rgba
        }

        let bytesPerRow = cgImage.bytesPerRow
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow >= rowBytes else { return nil }

        let (prefixBytes, prefixOverflow) = (height - 1).multipliedReportingOverflow(by: bytesPerRow)
        guard !prefixOverflow else { return nil }
        let (requiredBytes, totalOverflow) = prefixBytes.addingReportingOverflow(rowBytes)
        guard !totalOverflow else { return nil }

        guard let cfData = cgImage.dataProvider?.data,
              let basePtr = CFDataGetBytePtr(cfData) else {
            return nil
        }
        let length = CFDataGetLength(cfData)
        guard length >= requiredBytes else { return nil }

        return DirectBuffer(
            data: cfData,
            basePtr: basePtr,
            length: length,
            bytesPerRow: bytesPerRow,
            layout: layout,
            alphaHandling: alphaHandling
        )
    }
}
