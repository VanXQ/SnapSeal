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

        let cropRect = CGRect(x: cropMinX, y: cropMinY, width: cropW, height: cropH)
        guard let croppedImage = backingStore.cgImage.cropping(to: cropRect) else {
            return nil
        }

        var bytes = [UInt8](repeating: 0, count: cropW * cropH * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        return bytes.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: cropW,
                      height: cropH,
                      bitsPerComponent: 8,
                      bytesPerRow: cropW * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return nil
            }

            context.interpolationQuality = .none
            context.draw(croppedImage, in: CGRect(x: 0, y: 0, width: cropW, height: cropH))

            var histR = [Int](repeating: 0, count: 256)
            var histG = [Int](repeating: 0, count: 256)
            var histB = [Int](repeating: 0, count: 256)
            var sampleCount = 0

            // Primary pass: sample strictly exterior border ring pixels around pixelRect.
            for localY in 0..<cropH {
                let globalY = cropMinY + localY
                let rowBase = localY * cropW * 4
                let yOutside = globalY < rectMinY || globalY >= rectMaxY
                for localX in 0..<cropW {
                    let globalX = cropMinX + localX
                    let xOutside = globalX < rectMinX || globalX >= rectMaxX
                    if xOutside || yOutside {
                        let offset = rowBase + localX * 4
                        histR[Int(buffer[offset])] += 1
                        histG[Int(buffer[offset + 1])] += 1
                        histB[Int(buffer[offset + 2])] += 1
                        sampleCount += 1
                    }
                }
            }

            // Fallback: if pixelRect spans the full image (no exterior ring), sample its own outer edge.
            if sampleCount == 0 {
                for localY in 0..<cropH {
                    let globalY = cropMinY + localY
                    let rowBase = localY * cropW * 4
                    let onVerticalEdge = globalY < rectMinY + ring || globalY >= rectMaxY - ring
                    for localX in 0..<cropW {
                        let globalX = cropMinX + localX
                        let onHorizontalEdge = globalX < rectMinX + ring || globalX >= rectMaxX - ring
                        if onVerticalEdge || onHorizontalEdge {
                            let offset = rowBase + localX * 4
                            histR[Int(buffer[offset])] += 1
                            histG[Int(buffer[offset + 1])] += 1
                            histB[Int(buffer[offset + 2])] += 1
                            sampleCount += 1
                        }
                    }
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
