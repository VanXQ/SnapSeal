import CanvasModel
import CoreGraphics
import Foundation

/// Samples robust per-channel median background colors around a target rectangle
/// in top-left Image Pixel Space for seamless Smart-Fill redactions.
public enum BackgroundColorSampler {
    private static let fallbackColor = RGBAColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1.0)

    public static func medianBorderColor(
        in backingStore: ImageBackingStore,
        around pixelRect: CGRect,
        ringThickness: Int = 3
    ) -> RGBAColor {
        sampleMedianBorderColor(in: backingStore, around: pixelRect, ringThickness: ringThickness)
            ?? fallbackColor
    }

    internal static func sampleMedianBorderColor(
        in backingStore: ImageBackingStore,
        around pixelRect: CGRect,
        ringThickness: Int = 3
    ) -> RGBAColor? {
        let imgW = backingStore.cgImage.width
        let imgH = backingStore.cgImage.height
        guard imgW > 0, imgH > 0,
              !pixelRect.isNull, !pixelRect.isInfinite,
              pixelRect.origin.x.isFinite, pixelRect.origin.y.isFinite,
              pixelRect.size.width.isFinite, pixelRect.size.height.isFinite else {
            return nil
        }

        let r = pixelRect.standardized
        guard r.width > 0, r.height > 0 else {
            return nil
        }

        let ring = min(4, max(2, ringThickness))
        let maxWFloat = CGFloat(imgW)
        let maxHFloat = CGFloat(imgH)

        // Clamp in CGFloat space first to prevent Int overflow on extreme coordinates.
        let rectMinX = Int(min(max(0, floor(r.minX)), maxWFloat))
        let rectMinY = Int(min(max(0, floor(r.minY)), maxHFloat))
        let rectMaxX = Int(min(max(0, ceil(r.maxX)), maxWFloat))
        let rectMaxY = Int(min(max(0, ceil(r.maxY)), maxHFloat))
        guard rectMaxX > rectMinX, rectMaxY > rectMinY else {
            return nil
        }

        let cropMinX = max(0, rectMinX - ring)
        let cropMinY = max(0, rectMinY - ring)
        let cropMaxX = min(imgW, rectMaxX + ring)
        let cropMaxY = min(imgH, rectMaxY + ring)
        let cropW = cropMaxX - cropMinX
        let cropH = cropMaxY - cropMinY
        guard cropW > 0, cropH > 0 else {
            return nil
        }

        // Partition the exterior ring into at most 4 disjoint thin strips (O(W+H) pixels instead of O(W*H)).
        var strips: [CGRect] = []
        strips.reserveCapacity(4)
        if rectMinY > cropMinY {
            strips.append(CGRect(x: cropMinX, y: cropMinY, width: cropW, height: rectMinY - cropMinY))
        }
        if cropMaxY > rectMaxY {
            strips.append(CGRect(x: cropMinX, y: rectMaxY, width: cropW, height: cropMaxY - rectMaxY))
        }
        let midH = rectMaxY - rectMinY
        if midH > 0 {
            if rectMinX > cropMinX {
                strips.append(CGRect(x: cropMinX, y: rectMinY, width: rectMinX - cropMinX, height: midH))
            }
            if cropMaxX > rectMaxX {
                strips.append(CGRect(x: rectMaxX, y: rectMinY, width: cropMaxX - rectMaxX, height: midH))
            }
        }

        // Fallback: if pixelRect spans the full image (no exterior ring), sample its own outer edge strips.
        if strips.isEmpty {
            let innerMinY = min(rectMaxY, rectMinY + ring)
            let innerMaxY = max(innerMinY, rectMaxY - ring)
            let innerMinX = min(rectMaxX, rectMinX + ring)
            let innerMaxX = max(innerMinX, rectMaxX - ring)
            let rectW = rectMaxX - rectMinX

            if innerMinY > rectMinY {
                strips.append(CGRect(x: rectMinX, y: rectMinY, width: rectW, height: innerMinY - rectMinY))
            }
            if rectMaxY > innerMaxY {
                strips.append(CGRect(x: rectMinX, y: innerMaxY, width: rectW, height: rectMaxY - innerMaxY))
            }
            let innerMidH = innerMaxY - innerMinY
            if innerMidH > 0 {
                if innerMinX > rectMinX {
                    strips.append(CGRect(x: rectMinX, y: innerMinY, width: innerMinX - rectMinX, height: innerMidH))
                }
                if rectMaxX > innerMaxX {
                    strips.append(CGRect(x: innerMaxX, y: innerMinY, width: rectMaxX - innerMaxX, height: innerMidH))
                }
            }
        }

        guard !strips.isEmpty else {
            return nil
        }

        let maxStripBytes = strips.reduce(0) { best, strip in
            max(best, Int(strip.width) * Int(strip.height) * 4)
        }
        guard maxStripBytes > 0 else {
            return nil
        }

        var scratch = [UInt8](repeating: 0, count: maxStripBytes)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        var histR = [Int](repeating: 0, count: 256)
        var histG = [Int](repeating: 0, count: 256)
        var histB = [Int](repeating: 0, count: 256)
        var sampleCount = 0

        let cgImage = backingStore.cgImage
        scratch.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            let pixels = baseAddress.assumingMemoryBound(to: UInt8.self)

            for strip in strips {
                let sw = Int(strip.width)
                let sh = Int(strip.height)
                guard sw > 0, sh > 0,
                      let stripImage = cgImage.cropping(to: strip),
                      let context = CGContext(
                          data: baseAddress,
                          width: sw,
                          height: sh,
                          bitsPerComponent: 8,
                          bytesPerRow: sw * 4,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo
                      ) else {
                    continue
                }
                context.interpolationQuality = .none
                context.draw(stripImage, in: CGRect(x: 0, y: 0, width: sw, height: sh))

                let pixelCount = sw * sh
                var offset = 0
                for _ in 0..<pixelCount {
                    histR[Int(pixels[offset])] += 1
                    histG[Int(pixels[offset + 1])] += 1
                    histB[Int(pixels[offset + 2])] += 1
                    offset += 4
                }
                sampleCount += pixelCount
            }
        }

        guard sampleCount > 0 else {
            return nil
        }

        let medR = histogramMedian(histR, count: sampleCount)
        let medG = histogramMedian(histG, count: sampleCount)
        let medB = histogramMedian(histB, count: sampleCount)
        return RGBAColor(red: medR / 255.0, green: medG / 255.0, blue: medB / 255.0, alpha: 1.0)
    }

    private static func histogramMedian(_ histogram: [Int], count: Int) -> CGFloat {
        let lowIndex = (count - 1) / 2
        let highIndex = count / 2
        var cumulative = 0
        var lowVal = 0
        var highVal = 0
        var foundLow = false

        for value in 0..<256 {
            cumulative += histogram[value]
            if !foundLow && cumulative > lowIndex {
                lowVal = value
                foundLow = true
            }
            if cumulative > highIndex {
                highVal = value
                break
            }
        }
        return (CGFloat(lowVal) + CGFloat(highVal)) * 0.5
    }
}
