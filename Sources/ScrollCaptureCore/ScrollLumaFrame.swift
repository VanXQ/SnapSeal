import Accelerate
import CoreGraphics
import Foundation

/// Compact 8-bit grayscale representation of a viewport frame with 1:1 vertical pixel resolution
/// and precomputed `Accelerate/vDSP` 1D row mean + horizontal gradient signatures.
/// Horizontal matching strips outer margins to stay immune to overlay scrollbars.
internal struct ScrollLumaFrame: Sendable {
    let sourceWidth: Int
    let width: Int
    let height: Int
    let interiorMinX: Int
    let interiorWidth: Int
    let pixels: [UInt8]
    let rowMean: [Float]
    let rowGrad: [Float]

    private static let grayColorSpace = CGColorSpaceCreateDeviceGray()
    private static let maxLumaBytes: Int = 64 * 1024 * 1024

    init?(cgImage: CGImage) {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW >= 16, srcH >= 16 else { return nil }

        // Keep 1:1 vertical resolution for pixel-exact shift matching; downsample wide Retina frames
        // horizontally by 2x to keep matching under ~1-2 ms per frame.
        let matchW = srcW > 1024 ? max(512, srcW / 2) : srcW
        let (lumaCount, overflow) = matchW.multipliedReportingOverflow(by: srcH)
        guard !overflow, lumaCount > 0, lumaCount <= Self.maxLumaBytes else {
            return nil
        }
        var lumaBytes = [UInt8](repeating: 0, count: lumaCount)

        let drawn: Bool = lumaBytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: matchW,
                    height: srcH,
                    bitsPerComponent: 8,
                    bytesPerRow: matchW,
                    space: Self.grayColorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = matchW == srcW ? .none : .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: matchW, height: srcH))
            return true
        }
        guard drawn else { return nil }

        // Exclude outer margins (e.g., overlay scrollbars on the right edge) from matching.
        let margin: Int
        if matchW >= 48 {
            let scaledScrollbarMargin = srcW > matchW ? 12 : 16
            let percentMargin = Int((Double(matchW) * 0.03).rounded())
            margin = min(matchW / 6, max(scaledScrollbarMargin, percentMargin))
        } else {
            margin = 0
        }
        let interiorMinX = margin
        let interiorWidth = max(1, matchW - margin * 2)

        var rowMean = [Float](repeating: 0, count: srcH)
        var rowGrad = [Float](repeating: 0, count: srcH)
        var rowFloats = [Float](repeating: 0, count: interiorWidth)
        var diffScratch = [Float](repeating: 0, count: max(1, interiorWidth - 1))

        lumaBytes.withUnsafeBufferPointer { buf in
            guard let basePtr = buf.baseAddress else { return }
            let invWidth = 1.0 / Float(interiorWidth)
            let gradCount = interiorWidth - 1
            let invGradCount = gradCount > 0 ? (1.0 / Float(gradCount)) : 0

            for y in 0..<srcH {
                let rowPtr = basePtr.advanced(by: y * matchW + interiorMinX)
                vDSP_vfltu8(rowPtr, 1, &rowFloats, 1, vDSP_Length(interiorWidth))

                var sum: Float = 0
                vDSP_sve(rowFloats, 1, &sum, vDSP_Length(interiorWidth))
                rowMean[y] = sum * invWidth

                if gradCount > 0 {
                    rowFloats.withUnsafeBufferPointer { floatBuf in
                        guard let fBase = floatBuf.baseAddress else { return }
                        // diffScratch[x] = fBase[x + 1] - fBase[x]
                        vDSP_vsub(fBase, 1, fBase.advanced(by: 1), 1, &diffScratch, 1, vDSP_Length(gradCount))
                    }
                    vDSP_vabs(diffScratch, 1, &diffScratch, 1, vDSP_Length(gradCount))
                    var gradSum: Float = 0
                    vDSP_sve(diffScratch, 1, &gradSum, vDSP_Length(gradCount))
                    rowGrad[y] = gradSum * invGradCount
                }
            }
        }

        self.sourceWidth = srcW
        self.width = matchW
        self.height = srcH
        self.interiorMinX = interiorMinX
        self.interiorWidth = interiorWidth
        self.pixels = lumaBytes
        self.rowMean = rowMean
        self.rowGrad = rowGrad
    }

    /// Computes interior row mean absolute difference between row `yA` of `self` and row `yB` of `other`.
    func interiorRowMAD(
        row yA: Int,
        comparedTo other: ScrollLumaFrame,
        row yB: Int,
        scratchA: inout [Float],
        scratchB: inout [Float],
        scratchDiff: inout [Float]
    ) -> Float {
        let count = min(interiorWidth, other.interiorWidth)
        guard count > 0,
              yA >= 0, yA < height,
              yB >= 0, yB < other.height else {
            return 255.0
        }

        let offsetA = yA * width + interiorMinX
        let offsetB = yB * other.width + other.interiorMinX

        pixels.withUnsafeBufferPointer { bufA in
            other.pixels.withUnsafeBufferPointer { bufB in
                guard let ptrA = bufA.baseAddress?.advanced(by: offsetA),
                      let ptrB = bufB.baseAddress?.advanced(by: offsetB) else {
                    return
                }
                vDSP_vfltu8(ptrA, 1, &scratchA, 1, vDSP_Length(count))
                vDSP_vfltu8(ptrB, 1, &scratchB, 1, vDSP_Length(count))
            }
        }

        vDSP_vsub(scratchB, 1, scratchA, 1, &scratchDiff, 1, vDSP_Length(count))
        vDSP_vabs(scratchDiff, 1, &scratchDiff, 1, vDSP_Length(count))
        var sum: Float = 0
        vDSP_sve(scratchDiff, 1, &sum, vDSP_Length(count))
        return sum / Float(count)
    }
}
