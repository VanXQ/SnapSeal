import Accelerate
import CanvasModel
import CoreGraphics
import Foundation

/// Pure off-main vertical scrolling stitch engine built on `Accelerate/vDSP`.
///
/// Key invariants:
/// - Zero AppKit / ScreenCaptureKit dependencies (100% deterministic offline testing).
/// - Strictly rejects oversized initial frames rather than raising configured height/pixel caps.
/// - Dynamically detects and adapts sticky top headers & sticky bottom footers (including
///   footers that appear or disappear mid-scroll) without body ghosts.
/// - Rejects upward scroll / rubber-band bounce, over-speed jumps, and ambiguous periodic
///   repeating textures (including equal-score bidirectional ties) without corrupting state.
public final class ScrollStitchEngine {
    public let limits: ScrollCaptureLimits
    public let scaleFactor: CGFloat

    private var frameWidth: Int = 0
    private var frameHeight: Int = 0
    private var effectiveMaxHeightPx: Int = 0

    private var initialFrame: CGImage?
    private var referenceFrame: CGImage?
    private var referenceLuma: ScrollLumaFrame?

    private var hasCommittedFirstScroll: Bool = false
    private var lockedTopStickyPx: Int = 0
    private var activeBottomStickyPx: Int = 0

    private var headerStrip: CGImage?
    private var bodyStrips: [CGImage] = []
    private var bodyHeightPx: Int = 0
    private var latestFooterStrip: CGImage?

    private var framesAccepted: Int = 0
    private var reachedLimitFlag: Bool = false

    public init(
        scaleFactor: CGFloat = 2.0,
        limits: ScrollCaptureLimits = .default
    ) {
        self.scaleFactor = max(1.0, scaleFactor.isFinite ? scaleFactor : 1.0)
        self.limits = limits
    }

    public var currentProgress: ScrollStitchProgress {
        let total = totalStitchedHeightPx
        let maxH = max(effectiveMaxHeightPx, 0)
        let fraction = maxH > 0 ? (Double(total) / Double(maxH)) : 0
        return ScrollStitchProgress(
            widthPx: frameWidth,
            totalHeightPx: total,
            maxHeightPx: maxH,
            framesAccepted: framesAccepted,
            topStickyPx: lockedTopStickyPx,
            bottomStickyPx: activeBottomStickyPx,
            reachedLimit: reachedLimitFlag,
            isNearLimit: fraction >= limits.warningFraction
        )
    }

    public var totalStitchedHeightPx: Int {
        guard initialFrame != nil else { return 0 }
        if !hasCommittedFirstScroll {
            return frameHeight
        }
        return (headerStrip?.height ?? 0) + bodyHeightPx + (latestFooterStrip?.height ?? 0)
    }

    public func reset() {
        frameWidth = 0
        frameHeight = 0
        effectiveMaxHeightPx = 0
        initialFrame = nil
        referenceFrame = nil
        referenceLuma = nil
        hasCommittedFirstScroll = false
        lockedTopStickyPx = 0
        activeBottomStickyPx = 0
        headerStrip = nil
        bodyStrips.removeAll(keepingCapacity: false)
        bodyHeightPx = 0
        latestFooterStrip = nil
        framesAccepted = 0
        reachedLimitFlag = false
    }

    /// Feeds the next viewport `CGImage` (physical pixels) into the stitcher.
    @discardableResult
    public func appendFrame(_ image: CGImage) -> ScrollFrameOutcome {
        guard image.width >= 16, image.height >= 16 else {
            return .ignoredInvalid
        }

        if initialFrame == nil {
            let maxAllowedHeight = limits.effectiveMaxHeightPx(forWidth: image.width)
            guard !limits.exceedsLimits(width: image.width, height: image.height),
                  image.height <= maxAllowedHeight else {
                return .rejectedExceedsLimit(
                    widthPx: image.width,
                    heightPx: image.height,
                    maxHeightPx: maxAllowedHeight
                )
            }
            guard let luma = ScrollLumaFrame(cgImage: image) else {
                return .ignoredInvalid
            }
            frameWidth = image.width
            frameHeight = image.height
            effectiveMaxHeightPx = maxAllowedHeight
            initialFrame = image
            referenceFrame = image
            referenceLuma = luma
            framesAccepted = 1
            reachedLimitFlag = frameHeight >= effectiveMaxHeightPx
            return .initial(heightPx: frameHeight)
        }

        guard !reachedLimitFlag else {
            return .unchanged
        }

        guard image.width == frameWidth, image.height == frameHeight else {
            return .ignoredInvalid
        }

        guard let prevLuma = referenceLuma,
              let currLuma = ScrollLumaFrame(cgImage: image) else {
            return .ignoredInvalid
        }

        // 1. Check whether the viewport is effectively unchanged (tolerating a blinking caret / small spinner).
        if Self.isEffectivelyUnchanged(prev: prevLuma, curr: currLuma) {
            return .unchanged
        }

        // 2. Dynamically detect contiguous static top/bottom bands (sticky headers and footers).
        let (detectedTop, detectedBottom) = Self.detectStaticBands(
            prev: prevLuma,
            curr: currLuma,
            limits: limits
        )

        let maxSide = Int(Double(frameHeight) * limits.maxSingleSideStaticFraction)
        let effectiveDetectedBottom = min(maxSide, detectedBottom)
        let matchTop: Int
        let matchBottom: Int
        if !hasCommittedFirstScroll {
            matchTop = min(maxSide, detectedTop)
            matchBottom = effectiveDetectedBottom
        } else {
            // Sticky headers that dock later only tighten the top of the matching window.
            // During shift estimation, exclude both the previously active sticky footer (present
            // in `prevLuma`) and any newly detected sticky footer (present in `currLuma`) so a
            // disappearing footer in `prevLuma` never contaminates the live-body overlap window.
            // `commitForwardShift` still receives `effectiveDetectedBottom` so disappearing or
            // shrinking footers seamlessly reveal and append the previously occluded body rows.
            matchTop = min(maxSide, max(lockedTopStickyPx, detectedTop))
            matchBottom = min(maxSide, max(activeBottomStickyPx, effectiveDetectedBottom))
        }

        let bodyEnd = frameHeight - matchBottom
        let activeBodyHeight = bodyEnd - matchTop
        let minRequiredOverlap = max(
            limits.minOverlapPx,
            Int((Double(activeBodyHeight) * limits.minOverlapFraction).rounded())
        )
        guard activeBodyHeight > minRequiredOverlap + limits.minCommitDeltaPx else {
            return .tooFast
        }

        // 3. Coarse-to-fine vertical shift estimation inside [matchTop ..< bodyEnd).
        let shiftResult = Self.estimateVerticalShift(
            prev: prevLuma,
            curr: currLuma,
            matchTop: matchTop,
            bodyEnd: bodyEnd,
            minOverlapPx: minRequiredOverlap,
            minDeltaPx: limits.minCommitDeltaPx
        )

        switch shiftResult {
        case .unchanged:
            return .unchanged

        case .reversed(let dy):
            return .reversed(deltaY: dy)

        case .tooFast:
            return .tooFast

        case .forward(let dy):
            return commitForwardShift(
                dy: dy,
                currentImage: image,
                currentLuma: currLuma,
                matchTop: matchTop,
                detectedTopSticky: min(maxSide, detectedTop),
                detectedBottomSticky: effectiveDetectedBottom
            )
        }
    }

    /// Renders the accumulated strips into a single `ImageBackingStore` preserving RGB color space.
    public func finalize() -> ImageBackingStore? {
        guard let initialFrame else { return nil }

        let totalHeight = totalStitchedHeightPx
        guard frameWidth > 0,
              totalHeight > 0,
              !limits.exceedsLimits(width: frameWidth, height: totalHeight) else {
            return nil
        }

        if !hasCommittedFirstScroll || bodyStrips.isEmpty {
            return ImageBackingStore(cgImage: initialFrame, scaleFactor: scaleFactor)
        }

        let rowBytesCheck = frameWidth.multipliedReportingOverflow(by: 4)
        let totalBytesCheck = rowBytesCheck.overflow
            ? (partialValue: Int.max, overflow: true)
            : rowBytesCheck.partialValue.multipliedReportingOverflow(by: totalHeight)
        guard !rowBytesCheck.overflow, !totalBytesCheck.overflow else {
            return nil
        }

        let fallbackSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let candidateSpaces: [CGColorSpace]
        if let srcSpace = initialFrame.colorSpace,
           srcSpace.model == .rgb,
           srcSpace.supportsOutput {
            candidateSpaces = [srcSpace, fallbackSpace]
        } else {
            candidateSpaces = [fallbackSpace]
        }

        let bitmapInfos: [UInt32] = [
            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ]

        var context: CGContext?
        outer: for space in candidateSpaces {
            for info in bitmapInfos {
                if let ctx = CGContext(
                    data: nil,
                    width: frameWidth,
                    height: totalHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: space,
                    bitmapInfo: info
                ) {
                    context = ctx
                    break outer
                }
            }
        }

        guard let ctx = context else { return nil }
        ctx.interpolationQuality = .none

        // Draw strips top-to-bottom into bottom-left CGContext coordinates.
        var cursorTopY = 0
        if let header = headerStrip {
            let h = header.height
            ctx.draw(header, in: CGRect(x: 0, y: totalHeight - cursorTopY - h, width: frameWidth, height: h))
            cursorTopY += h
        }

        for strip in bodyStrips {
            let h = strip.height
            ctx.draw(strip, in: CGRect(x: 0, y: totalHeight - cursorTopY - h, width: frameWidth, height: h))
            cursorTopY += h
        }

        if let footer = latestFooterStrip {
            let h = footer.height
            ctx.draw(footer, in: CGRect(x: 0, y: totalHeight - cursorTopY - h, width: frameWidth, height: h))
        }

        guard let stitched = ctx.makeImage() else { return nil }
        return ImageBackingStore(cgImage: stitched, scaleFactor: scaleFactor)
    }

    // MARK: - Strip Commit (Dynamic Footer Adaptation)

    private func commitForwardShift(
        dy: Int,
        currentImage: CGImage,
        currentLuma: ScrollLumaFrame,
        matchTop: Int,
        detectedTopSticky: Int,
        detectedBottomSticky: Int
    ) -> ScrollFrameOutcome {
        guard dy > 0 else { return .unchanged }

        let newFooterStrip: CGImage?
        if detectedBottomSticky > 0 {
            newFooterStrip = cropVerticalStrip(
                from: currentImage,
                y: frameHeight - detectedBottomSticky,
                height: detectedBottomSticky
            )
        } else {
            newFooterStrip = nil
        }

        let desiredAppendStartY: Int
        let desiredAppendEndY = frameHeight - detectedBottomSticky

        if !hasCommittedFirstScroll {
            guard let frame0 = initialFrame else { return .ignoredInvalid }

            lockedTopStickyPx = detectedTopSticky
            activeBottomStickyPx = detectedBottomSticky

            if lockedTopStickyPx > 0 {
                headerStrip = cropVerticalStrip(from: frame0, y: 0, height: lockedTopStickyPx)
            }
            let initialBodyHeight = frameHeight - lockedTopStickyPx - activeBottomStickyPx
            guard initialBodyHeight > 0,
                  let initialBody = cropVerticalStrip(
                    from: frame0,
                    y: lockedTopStickyPx,
                    height: initialBodyHeight
                  ) else {
                return .ignoredInvalid
            }

            bodyStrips = [initialBody]
            bodyHeightPx = initialBody.height
            latestFooterStrip = newFooterStrip
            hasCommittedFirstScroll = true
            desiredAppendStartY = max(matchTop, desiredAppendEndY - dy)
        } else {
            let prevBottom = activeBottomStickyPx
            if detectedBottomSticky > prevBottom {
                // A sticky bottom bar appeared (or grew) between `prevFrame` and `currFrame`,
                // meaning the trailing `deltaB` rows already committed from `prevFrame` held that bar.
                let deltaB = detectedBottomSticky - prevBottom
                trimTrailingBodyRows(deltaB)
                desiredAppendStartY = max(matchTop, desiredAppendEndY - dy)
            } else if detectedBottomSticky < prevBottom {
                // A sticky bottom bar disappeared (or shrank): previously occluded rows
                // `[H - prevBottom ..< H - detectedBottomSticky)` are now live body content.
                desiredAppendStartY = max(matchTop, frameHeight - prevBottom - dy)
            } else {
                desiredAppendStartY = max(matchTop, desiredAppendEndY - dy)
            }
            activeBottomStickyPx = detectedBottomSticky
            latestFooterStrip = newFooterStrip
        }

        let rawAppendHeight = max(0, desiredAppendEndY - desiredAppendStartY)
        let currentTotal = totalStitchedHeightPx
        let remainingBudget = max(0, effectiveMaxHeightPx - currentTotal)
        let appendHeight = min(rawAppendHeight, remainingBudget)
        let hitLimit = (appendHeight < rawAppendHeight) || (currentTotal + appendHeight >= effectiveMaxHeightPx)

        if appendHeight > 0 {
            guard desiredAppendStartY >= 0,
                  desiredAppendStartY + appendHeight <= frameHeight,
                  let newStrip = cropVerticalStrip(
                    from: currentImage,
                    y: desiredAppendStartY,
                    height: appendHeight
                  ) else {
                return .ignoredInvalid
            }
            bodyStrips.append(newStrip)
            bodyHeightPx += newStrip.height
        }

        referenceFrame = currentImage
        referenceLuma = currentLuma
        framesAccepted += 1
        reachedLimitFlag = hitLimit

        return .appended(
            deltaY: appendHeight,
            totalHeightPx: totalStitchedHeightPx,
            reachedLimit: hitLimit
        )
    }

    private func trimTrailingBodyRows(_ rowsToTrim: Int) {
        var remaining = min(rowsToTrim, bodyHeightPx)
        while remaining > 0, let last = bodyStrips.popLast() {
            if last.height <= remaining {
                bodyHeightPx -= last.height
                remaining -= last.height
            } else {
                let keepHeight = last.height - remaining
                if let trimmed = cropVerticalStrip(from: last, y: 0, height: keepHeight) {
                    bodyStrips.append(trimmed)
                }
                bodyHeightPx -= remaining
                remaining = 0
            }
        }
        bodyHeightPx = max(0, bodyHeightPx)
    }

    private func cropVerticalStrip(from image: CGImage, y: Int, height: Int) -> CGImage? {
        guard y >= 0, height > 0, y + height <= image.height else { return nil }
        let rect = CGRect(x: 0, y: y, width: image.width, height: height)
        guard let sub = image.cropping(to: rect) else { return nil }
        // Detach small incremental strips so we do not retain full viewport CGImages indefinitely.
        if Double(height) < Double(image.height) * 0.75 {
            return Self.materializeStrip(sub)
        }
        return sub
    }

    private static func materializeStrip(_ cropped: CGImage) -> CGImage {
        let w = cropped.width
        let h = cropped.height
        guard w > 0, h > 0 else { return cropped }

        let fallbackSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let space = (cropped.colorSpace?.model == .rgb && cropped.colorSpace?.supportsOutput == true)
            ? (cropped.colorSpace ?? fallbackSpace)
            : fallbackSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        if let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: bitmapInfo
        ) {
            ctx.interpolationQuality = .none
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
            if let detached = ctx.makeImage() {
                return detached
            }
        }
        return cropped
    }

    // MARK: - Static Band & Shift Detection

    private enum ShiftEstimate {
        case unchanged
        case forward(Int)
        case reversed(Int)
        case tooFast
    }

    private static func isEffectivelyUnchanged(prev: ScrollLumaFrame, curr: ScrollLumaFrame) -> Bool {
        let h = min(prev.height, curr.height)
        guard h > 0 else { return true }

        let interiorW = min(prev.interiorWidth, curr.interiorWidth)
        guard interiorW > 0 else { return true }

        var scratchA = [Float](repeating: 0, count: interiorW)
        var scratchB = [Float](repeating: 0, count: interiorW)
        var scratchDiff = [Float](repeating: 0, count: interiorW)

        // Sample up to 240 rows evenly across the frame for fast standstill detection.
        let stride = max(1, h / 240)
        var totalMAD: Double = 0
        var changedRows = 0
        var sampledRows = 0

        var y = 0
        while y < h {
            let mad = prev.interiorRowMAD(
                row: y,
                comparedTo: curr,
                row: y,
                scratchA: &scratchA,
                scratchB: &scratchB,
                scratchDiff: &scratchDiff
            )
            totalMAD += Double(mad)
            if mad >= 4.0 {
                changedRows += 1
            }
            sampledRows += 1
            y += stride
        }

        guard sampledRows > 0 else { return true }
        let meanMAD = totalMAD / Double(sampledRows)
        let changedFraction = Double(changedRows) / Double(sampledRows)
        return meanMAD < 1.0 && changedFraction < 0.05
    }

    private static func detectStaticBands(
        prev: ScrollLumaFrame,
        curr: ScrollLumaFrame,
        limits: ScrollCaptureLimits
    ) -> (top: Int, bottom: Int) {
        let h = min(prev.height, curr.height)
        let interiorW = min(prev.interiorWidth, curr.interiorWidth)
        guard h >= 32, interiorW > 0 else { return (0, 0) }

        let maxSingle = Int(Double(h) * limits.maxSingleSideStaticFraction)
        let maxCombined = Int(Double(h) * limits.maxStaticBandFraction)
        let staticRowMADThreshold: Float = 2.5

        var scratchA = [Float](repeating: 0, count: interiorW)
        var scratchB = [Float](repeating: 0, count: interiorW)
        var scratchDiff = [Float](repeating: 0, count: interiorW)

        // Top contiguous static band
        var rawTop = 0
        while rawTop < maxSingle {
            let mad = prev.interiorRowMAD(
                row: rawTop,
                comparedTo: curr,
                row: rawTop,
                scratchA: &scratchA,
                scratchB: &scratchB,
                scratchDiff: &scratchDiff
            )
            if mad > staticRowMADThreshold {
                break
            }
            rawTop += 1
        }

        // Bottom contiguous static band
        var rawBottom = 0
        while rawBottom < maxSingle && (rawTop + rawBottom) < maxCombined {
            let y = h - 1 - rawBottom
            let mad = prev.interiorRowMAD(
                row: y,
                comparedTo: curr,
                row: y,
                scratchA: &scratchA,
                scratchB: &scratchB,
                scratchDiff: &scratchDiff
            )
            if mad > staticRowMADThreshold {
                break
            }
            rawBottom += 1
        }

        let top = hasTexturedContent(in: prev, startRow: 0, count: rawTop) && rawTop >= 8 ? rawTop : 0
        let bottom = hasTexturedContent(in: prev, startRow: h - rawBottom, count: rawBottom) && rawBottom >= 8
            ? rawBottom
            : 0

        if top + bottom > maxCombined {
            let clampedTop = min(top, maxCombined / 2)
            let clampedBottom = min(bottom, maxCombined - clampedTop)
            return (clampedTop, clampedBottom)
        }
        return (top, bottom)
    }

    private static func hasTexturedContent(in frame: ScrollLumaFrame, startRow: Int, count: Int) -> Bool {
        guard count > 0 else { return false }
        let endRow = min(frame.height, startRow + count)
        guard startRow >= 0, startRow < endRow else { return false }

        var minMean: Float = .greatestFiniteMagnitude
        var maxMean: Float = -.greatestFiniteMagnitude
        var maxGrad: Float = 0

        for y in startRow..<endRow {
            let m = frame.rowMean[y]
            let g = frame.rowGrad[y]
            if m < minMean { minMean = m }
            if m > maxMean { maxMean = m }
            if g > maxGrad { maxGrad = g }
        }
        return maxGrad >= 1.5 || (maxMean - minMean) >= 4.0
    }

    private struct CandidateScore {
        let dy: Int
        let trimmedMAD: Float
        let zncc: Float
        let isHighTexture: Bool
        let passed: Bool
    }

    private static func estimateVerticalShift(
        prev: ScrollLumaFrame,
        curr: ScrollLumaFrame,
        matchTop: Int,
        bodyEnd: Int,
        minOverlapPx: Int,
        minDeltaPx: Int
    ) -> ShiftEstimate {
        let bodyH = bodyEnd - matchTop
        let maxForwardDy = bodyH - minOverlapPx
        guard maxForwardDy >= minDeltaPx else { return .tooFast }

        // Stage 1: Coarse 1D row signature scan (mean + 1.5 * horizontal gradient).
        var forward1DScores: [(dy: Int, score: Float)] = []
        forward1DScores.reserveCapacity(maxForwardDy - minDeltaPx + 1)

        for dy in minDeltaPx...maxForwardDy {
            let score = score1DSignature(
                prev: prev,
                curr: curr,
                prevStart: matchTop + dy,
                currStart: matchTop,
                length: bodyH - dy
            )
            forward1DScores.append((dy, score))
        }

        let maxReverseDy = min(maxForwardDy, bodyH / 2)
        var reverse1DScores: [(dy: Int, score: Float)] = []
        if maxReverseDy >= minDeltaPx {
            reverse1DScores.reserveCapacity(maxReverseDy - minDeltaPx + 1)
            for absDy in minDeltaPx...maxReverseDy {
                let score = score1DSignature(
                    prev: prev,
                    curr: curr,
                    prevStart: matchTop,
                    currStart: matchTop + absDy,
                    length: bodyH - absDy
                )
                reverse1DScores.append((-absDy, score))
            }
        }

        let forwardCandidates = selectTopDistinctCandidates(from: forward1DScores, limit: 8, minSeparation: 4)
        let reverseCandidates = selectTopDistinctCandidates(from: reverse1DScores, limit: 4, minSeparation: 4)

        // Stage 2: Fine 2D interior verification (trimmed row MAD + ZNCC) with ±1 px refinement.
        let interiorW = min(prev.interiorWidth, curr.interiorWidth)
        var scratchA = [Float](repeating: 0, count: interiorW)
        var scratchB = [Float](repeating: 0, count: interiorW)
        var scratchDiff = [Float](repeating: 0, count: interiorW)

        var evaluatedForward: [CandidateScore] = []
        var visitedForward = Set<Int>()

        for baseDy in forwardCandidates {
            for delta in -1...1 {
                let candidateDy = baseDy + delta
                guard candidateDy >= minDeltaPx, candidateDy <= maxForwardDy,
                      visitedForward.insert(candidateDy).inserted else {
                    continue
                }
                let score = evaluate2DOverlap(
                    prev: prev,
                    curr: curr,
                    prevStart: matchTop + candidateDy,
                    currStart: matchTop,
                    overlapHeight: bodyH - candidateDy,
                    dy: candidateDy,
                    scratchA: &scratchA,
                    scratchB: &scratchB,
                    scratchDiff: &scratchDiff
                )
                evaluatedForward.append(score)
            }
        }

        var evaluatedReverse: [CandidateScore] = []
        var visitedReverse = Set<Int>()

        for baseNegDy in reverseCandidates {
            for delta in -1...1 {
                let candidateDy = baseNegDy + delta
                let absDy = -candidateDy
                guard absDy >= minDeltaPx, absDy <= maxReverseDy,
                      visitedReverse.insert(candidateDy).inserted else {
                    continue
                }
                let score = evaluate2DOverlap(
                    prev: prev,
                    curr: curr,
                    prevStart: matchTop,
                    currStart: matchTop + absDy,
                    overlapHeight: bodyH - absDy,
                    dy: candidateDy,
                    scratchA: &scratchA,
                    scratchB: &scratchB,
                    scratchDiff: &scratchDiff
                )
                evaluatedReverse.append(score)
            }
        }

        let bestForward = evaluatedForward
            .filter(\.passed)
            .min(by: isBetterCandidate)
        let bestReverse = evaluatedReverse
            .filter(\.passed)
            .min(by: isBetterCandidate)

        // Bidirectional equal-score ambiguity guard: if forward and reverse peaks both match
        // cleanly with nearly indistinguishable scores (e.g., periodic/symmetric texture), refuse to guess.
        if let rev = bestReverse, let fwd = bestForward {
            let madDiff = abs(rev.trimmedMAD - fwd.trimmedMAD)
            let znccDiff = abs(rev.zncc - fwd.zncc)
            if madDiff <= 0.75 && znccDiff <= 0.02 {
                return .tooFast
            }
            if rev.trimmedMAD + 0.5 < fwd.trimmedMAD {
                return .reversed(rev.dy)
            }
        } else if let rev = bestReverse {
            return .reversed(rev.dy)
        }

        guard let best = bestForward else {
            return .tooFast
        }

        // Unconditional periodic-texture ambiguity guard: even when `best.trimmedMAD == 0`
        // (perfect repeating grid/lines), reject whenever a distinct non-adjacent forward shift
        // also matches cleanly with nearly equal error.
        let competingForwardPeak = evaluatedForward.first { other in
            guard other.passed, abs(other.dy - best.dy) > 16 else { return false }
            let madClose = other.trimmedMAD <= best.trimmedMAD * 1.2 + 0.75
            let znccClose = !best.isHighTexture || (other.zncc >= best.zncc - 0.02)
            return madClose && znccClose
        }
        if competingForwardPeak != nil {
            return .tooFast
        }

        return .forward(best.dy)
    }

    private static func isBetterCandidate(_ lhs: CandidateScore, _ rhs: CandidateScore) -> Bool {
        if abs(lhs.trimmedMAD - rhs.trimmedMAD) > 0.25 {
            return lhs.trimmedMAD < rhs.trimmedMAD
        }
        if abs(lhs.zncc - rhs.zncc) > 0.005 {
            return lhs.zncc > rhs.zncc
        }
        return abs(lhs.dy) < abs(rhs.dy)
    }

    private static func score1DSignature(
        prev: ScrollLumaFrame,
        curr: ScrollLumaFrame,
        prevStart: Int,
        currStart: Int,
        length: Int
    ) -> Float {
        guard length > 0 else { return .greatestFiniteMagnitude }

        let step = length > 320 ? 2 : 1
        var accum: Float = 0
        var count = 0
        var i = 0
        while i < length {
            let dMean = abs(prev.rowMean[prevStart + i] - curr.rowMean[currStart + i])
            let dGrad = abs(prev.rowGrad[prevStart + i] - curr.rowGrad[currStart + i])
            accum += dMean + 1.5 * dGrad
            count += 1
            i += step
        }
        return count > 0 ? (accum / Float(count)) : .greatestFiniteMagnitude
    }

    private static func selectTopDistinctCandidates(
        from scores: [(dy: Int, score: Float)],
        limit: Int,
        minSeparation: Int
    ) -> [Int] {
        guard !scores.isEmpty, limit > 0 else { return [] }

        var localMinima: [(dy: Int, score: Float)] = []
        localMinima.reserveCapacity(scores.count / 3 + 2)

        for idx in 0..<scores.count {
            let s = scores[idx].score
            let leftOk = (idx == 0) || (s <= scores[idx - 1].score)
            let rightOk = (idx == scores.count - 1) || (s <= scores[idx + 1].score)
            if leftOk && rightOk {
                localMinima.append(scores[idx])
            }
        }

        let pool = localMinima.isEmpty ? scores : localMinima
        let sorted = pool.sorted { $0.score < $1.score }

        var chosen: [Int] = []
        chosen.reserveCapacity(limit)
        for item in sorted {
            if chosen.allSatisfy({ abs($0 - item.dy) >= minSeparation }) {
                chosen.append(item.dy)
                if chosen.count >= limit {
                    break
                }
            }
        }
        return chosen
    }

    private static func evaluate2DOverlap(
        prev: ScrollLumaFrame,
        curr: ScrollLumaFrame,
        prevStart: Int,
        currStart: Int,
        overlapHeight: Int,
        dy: Int,
        scratchA: inout [Float],
        scratchB: inout [Float],
        scratchDiff: inout [Float]
    ) -> CandidateScore {
        let interiorW = min(prev.interiorWidth, curr.interiorWidth)
        guard overlapHeight > 0, interiorW > 0 else {
            return CandidateScore(dy: dy, trimmedMAD: 255, zncc: -1, isHighTexture: false, passed: false)
        }

        let sampleIndices: [Int]
        if overlapHeight <= 200 {
            sampleIndices = Array(0..<overlapHeight)
        } else {
            var indices: [Int] = []
            indices.reserveCapacity(200)
            let seamRows = min(48, overlapHeight)
            let bodyRows = overlapHeight - seamRows
            let step = max(1, bodyRows / 152)
            var r = 0
            while r < bodyRows {
                indices.append(r)
                r += step
            }
            for sr in bodyRows..<overlapHeight {
                indices.append(sr)
            }
            sampleIndices = indices
        }

        var rowMADs = [Float]()
        rowMADs.reserveCapacity(sampleIndices.count)

        var sumA: Double = 0
        var sumB: Double = 0
        var sumA2: Double = 0
        var sumB2: Double = 0
        var sumAB: Double = 0
        var totalSamples: Double = 0

        let vLen = vDSP_Length(interiorW)

        prev.pixels.withUnsafeBufferPointer { bufA in
            curr.pixels.withUnsafeBufferPointer { bufB in
                guard let baseA = bufA.baseAddress, let baseB = bufB.baseAddress else { return }
                for r in sampleIndices {
                    let yA = prevStart + r
                    let yB = currStart + r
                    let ptrA = baseA.advanced(by: yA * prev.width + prev.interiorMinX)
                    let ptrB = baseB.advanced(by: yB * curr.width + curr.interiorMinX)

                    vDSP_vfltu8(ptrA, 1, &scratchA, 1, vLen)
                    vDSP_vfltu8(ptrB, 1, &scratchB, 1, vLen)

                    vDSP_vsub(scratchB, 1, scratchA, 1, &scratchDiff, 1, vLen)
                    vDSP_vabs(scratchDiff, 1, &scratchDiff, 1, vLen)

                    var rowDiffSum: Float = 0
                    vDSP_sve(scratchDiff, 1, &rowDiffSum, vLen)
                    rowMADs.append(rowDiffSum / Float(interiorW))

                    var sA: Float = 0
                    var sB: Float = 0
                    var sA2: Float = 0
                    var sB2: Float = 0
                    var sAB: Float = 0
                    vDSP_sve(scratchA, 1, &sA, vLen)
                    vDSP_sve(scratchB, 1, &sB, vLen)
                    vDSP_svesq(scratchA, 1, &sA2, vLen)
                    vDSP_svesq(scratchB, 1, &sB2, vLen)
                    vDSP_dotpr(scratchA, 1, scratchB, 1, &sAB, vLen)

                    sumA += Double(sA)
                    sumB += Double(sB)
                    sumA2 += Double(sA2)
                    sumB2 += Double(sB2)
                    sumAB += Double(sAB)
                    totalSamples += Double(interiorW)
                }
            }
        }

        guard !rowMADs.isEmpty, totalSamples > 0 else {
            return CandidateScore(dy: dy, trimmedMAD: 255, zncc: -1, isHighTexture: false, passed: false)
        }

        rowMADs.sort()
        let keepCount = max(1, Int(ceil(Double(rowMADs.count) * 0.90)))
        var trimmedSum: Float = 0
        for i in 0..<keepCount {
            trimmedSum += rowMADs[i]
        }
        let trimmedMAD = trimmedSum / Float(keepCount)

        let meanA = sumA / totalSamples
        let meanB = sumB / totalSamples
        let varA = max(0, (sumA2 / totalSamples) - meanA * meanA)
        let varB = max(0, (sumB2 / totalSamples) - meanB * meanB)
        let stdA = sqrt(varA)
        let stdB = sqrt(varB)
        let isHighTexture = stdA > 3.0 && stdB > 3.0

        let zncc: Float
        if stdA > 1e-3 && stdB > 1e-3 {
            let cov = (sumAB / totalSamples) - meanA * meanB
            zncc = Float(cov / (stdA * stdB))
        } else {
            zncc = trimmedMAD <= 2.0 ? 1.0 : 0.0
        }

        let passed: Bool
        if isHighTexture {
            passed = (trimmedMAD <= 8.0 && zncc >= 0.94) || (trimmedMAD <= 4.0 && zncc >= 0.90)
        } else {
            passed = trimmedMAD <= 2.5
        }

        return CandidateScore(
            dy: dy,
            trimmedMAD: trimmedMAD,
            zncc: zncc,
            isHighTexture: isHighTexture,
            passed: passed
        )
    }
}
