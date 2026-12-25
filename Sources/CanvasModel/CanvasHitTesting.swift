import CoreGraphics
import Foundation

/// Bidirectional coordinate transform between AppKit bottom-left View Space (logical points)
/// and SnapSeal top-left Image Pixel Space (physical pixels).
public struct ViewportTransform: Sendable, Equatable {
    public let imagePixelSize: CGSize
    public let viewBounds: CGRect

    public init(imagePixelSize: CGSize, viewBounds: CGRect) {
        self.imagePixelSize = CGSize(
            width: imagePixelSize.width.isFinite ? max(0, imagePixelSize.width) : 0,
            height: imagePixelSize.height.isFinite ? max(0, imagePixelSize.height) : 0
        )
        if viewBounds.isNull || viewBounds.isInfinite ||
            !viewBounds.origin.x.isFinite || !viewBounds.origin.y.isFinite ||
            !viewBounds.size.width.isFinite || !viewBounds.size.height.isFinite {
            self.viewBounds = .zero
        } else {
            self.viewBounds = viewBounds.standardized
        }
    }

    public var scaleX: CGFloat {
        imagePixelSize.width / max(1, viewBounds.width)
    }

    public var scaleY: CGFloat {
        imagePixelSize.height / max(1, viewBounds.height)
    }

    public var averagePixelsPerViewPoint: CGFloat {
        (scaleX + scaleY) * 0.5
    }

    public func viewPointToPixelPoint(_ viewPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: (viewPoint.x - viewBounds.minX) * scaleX,
            y: (viewBounds.maxY - viewPoint.y) * scaleY
        )
    }

    public func pixelPointToViewPoint(_ pixelPoint: CGPoint) -> CGPoint {
        let sx = scaleX > 0 ? scaleX : 1
        let sy = scaleY > 0 ? scaleY : 1
        return CGPoint(
            x: viewBounds.minX + (pixelPoint.x / sx),
            y: viewBounds.maxY - (pixelPoint.y / sy)
        )
    }

    public func viewRectToPixelRect(_ viewRect: CGRect) -> CGRect {
        let r = viewRect.standardized
        return CGRect(
            x: (r.minX - viewBounds.minX) * scaleX,
            y: (viewBounds.maxY - r.maxY) * scaleY,
            width: r.width * scaleX,
            height: r.height * scaleY
        )
    }

    public func pixelRectToViewRect(_ pixelRect: CGRect) -> CGRect {
        let r = pixelRect.standardized
        let sx = scaleX > 0 ? scaleX : 1
        let sy = scaleY > 0 ? scaleY : 1
        return CGRect(
            x: viewBounds.minX + (r.minX / sx),
            y: viewBounds.maxY - (r.maxY / sy),
            width: r.width / sx,
            height: r.height / sy
        )
    }
}

public enum AnnotationHandle: Sendable, Equatable, Hashable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case arrowStart
    case arrowControl
    case arrowEnd
    case badgeTail
    case loupeSource
    case loupeRadius
}

public enum CanvasHitTesting {
    public static let minimumRectDimensionPx: CGFloat = 8.0
    public static let minLoupeRadiusPx: CGFloat = 24.0
    public static let maxLoupeRadiusPx: CGFloat = 400.0

    private static let bezierHitSampleSegments = 32

    public static func boundingPixelRect(of item: AnnotationItem, scaleFactor: CGFloat) -> CGRect {
        let safeScale = max(1.0, scaleFactor.isFinite ? scaleFactor : 1.0)
        switch item.payload {
        case .rectangle(let rect, _):
            return rect.standardized

        case .ellipse(let rect):
            return rect.standardized

        case .arrow(let start, let control, let end):
            return arrowBoundingRect(start: start, control: control, end: end)

        case .stepBadge(let center, let tail, _):
            let r = stepBadgeRadius(scaleFactor: safeScale)
            var box = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            if let tail {
                box = box.union(CGRect(origin: tail, size: .zero))
            }
            return box

        case .highlighter(let points, let width):
            guard let first = points.first(where: { isFinitePoint($0) }) else {
                return .zero
            }
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for p in points where isFinitePoint(p) {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            let halfWidth = max(1.0, width.isFinite ? width : 1.0) * 0.5
            return CGRect(
                x: minX - halfWidth,
                y: minY - halfWidth,
                width: (maxX - minX) + halfWidth * 2,
                height: (maxY - minY) + halfWidth * 2
            )

        case .text(let origin, let content, let fontSize, let capsuleBackground):
            return textBoundingRect(
                origin: origin,
                content: content,
                fontSize: fontSize,
                capsuleBackground: capsuleBackground
            )

        case .spotlight(let rect, _):
            return rect.standardized

        case .loupe(let sourceCenter, let displayCenter, let radius, let magnification):
            let displayR = max(1.0, radius.isFinite ? radius : minLoupeRadiusPx)
            let sourceR = displayR / max(1.0, magnification.isFinite ? magnification : 1.0)
            let displayRect = CGRect(
                x: displayCenter.x - displayR,
                y: displayCenter.y - displayR,
                width: displayR * 2,
                height: displayR * 2
            )
            let sourceRect = CGRect(
                x: sourceCenter.x - sourceR,
                y: sourceCenter.y - sourceR,
                width: sourceR * 2,
                height: sourceR * 2
            )
            return displayRect.union(sourceRect)

        case .redaction(let rect, _, _, _):
            return rect.standardized
        }
    }

    public static func handles(for item: AnnotationItem, scaleFactor: CGFloat) -> [(AnnotationHandle, CGPoint)] {
        let safeScale = max(1.0, scaleFactor.isFinite ? scaleFactor : 1.0)
        switch item.payload {
        case .rectangle(let rect, _),
             .ellipse(let rect),
             .spotlight(let rect, _),
             .redaction(let rect, _, _, _):
            let r = rect.standardized
            return [
                (.topLeft, CGPoint(x: r.minX, y: r.minY)),
                (.topRight, CGPoint(x: r.maxX, y: r.minY)),
                (.bottomLeft, CGPoint(x: r.minX, y: r.maxY)),
                (.bottomRight, CGPoint(x: r.maxX, y: r.maxY))
            ]

        case .arrow(let start, let control, let end):
            let controlPoint = control ?? CGPoint(
                x: (start.x + end.x) * 0.5,
                y: (start.y + end.y) * 0.5
            )
            return [
                (.arrowStart, start),
                (.arrowControl, controlPoint),
                (.arrowEnd, end)
            ]

        case .stepBadge(let center, let tail, _):
            let handlePoint = tail ?? CGPoint(
                x: center.x + stepBadgeRadius(scaleFactor: safeScale),
                y: center.y
            )
            return [(.badgeTail, handlePoint)]

        case .loupe(let sourceCenter, let displayCenter, let radius, _):
            let safeRadius = max(1.0, radius.isFinite ? radius : minLoupeRadiusPx)
            return [
                (.loupeSource, sourceCenter),
                (.loupeRadius, CGPoint(x: displayCenter.x + safeRadius, y: displayCenter.y))
            ]

        case .highlighter, .text:
            return []
        }
    }

    public static func hitTestHandle(
        in document: CanvasDocument,
        atPixelPoint point: CGPoint,
        tolerancePx: CGFloat
    ) -> (UUID, AnnotationHandle)? {
        guard isFinitePoint(point),
              tolerancePx.isFinite,
              let selectedID = document.selectedItemID,
              let item = document.items.first(where: { $0.id == selectedID }) else {
            return nil
        }

        let tol = max(0, tolerancePx)
        var bestHandle: AnnotationHandle?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for (handle, handlePoint) in handles(for: item, scaleFactor: document.baseScaleFactor) {
            let dist = hypot(point.x - handlePoint.x, point.y - handlePoint.y)
            if dist <= tol, dist < bestDistance {
                bestDistance = dist
                bestHandle = handle
            }
        }

        guard let bestHandle else { return nil }
        return (selectedID, bestHandle)
    }

    public static func hitTestItem(
        in document: CanvasDocument,
        atPixelPoint point: CGPoint,
        tolerancePx: CGFloat
    ) -> UUID? {
        guard isFinitePoint(point), tolerancePx.isFinite else {
            return nil
        }
        let tol = max(0, tolerancePx)
        let scaleFactor = max(1.0, document.baseScaleFactor)

        for item in document.items.reversed() {
            if itemContains(item, pixelPoint: point, tolerancePx: tol, scaleFactor: scaleFactor) {
                return item.id
            }
        }
        return nil
    }

    public static func translate(_ item: AnnotationItem, by delta: CGPoint) -> AnnotationItem {
        guard isFinitePoint(delta) else {
            return item
        }
        var updated = item
        switch item.payload {
        case .rectangle(let rect, let cornerRadius):
            updated.payload = .rectangle(
                rect: rect.offsetBy(dx: delta.x, dy: delta.y),
                cornerRadius: cornerRadius
            )

        case .ellipse(let rect):
            updated.payload = .ellipse(rect: rect.offsetBy(dx: delta.x, dy: delta.y))

        case .arrow(let start, let control, let end):
            updated.payload = .arrow(
                start: offset(start, by: delta),
                control: control.map { offset($0, by: delta) },
                end: offset(end, by: delta)
            )

        case .stepBadge(let center, let tail, let number):
            updated.payload = .stepBadge(
                center: offset(center, by: delta),
                tail: tail.map { offset($0, by: delta) },
                number: number
            )

        case .highlighter(let points, let width):
            updated.payload = .highlighter(
                points: points.map { offset($0, by: delta) },
                width: width
            )

        case .text(let origin, let content, let fontSize, let capsuleBackground):
            updated.payload = .text(
                origin: offset(origin, by: delta),
                content: content,
                fontSize: fontSize,
                capsuleBackground: capsuleBackground
            )

        case .spotlight(let rect, let dimOpacity):
            updated.payload = .spotlight(
                rect: rect.offsetBy(dx: delta.x, dy: delta.y),
                dimOpacity: dimOpacity
            )

        case .loupe(let sourceCenter, let displayCenter, let radius, let magnification):
            updated.payload = .loupe(
                sourceCenter: offset(sourceCenter, by: delta),
                displayCenter: offset(displayCenter, by: delta),
                radius: radius,
                magnification: magnification
            )

        case .redaction(let rect, let style, let source, let severity):
            updated.payload = .redaction(
                rect: rect.offsetBy(dx: delta.x, dy: delta.y),
                style: style,
                source: source,
                severity: severity
            )
        }
        return updated
    }

    public static func applyHandleDrag(
        _ item: AnnotationItem,
        handle: AnnotationHandle,
        to pixelPoint: CGPoint,
        imageBounds: CGSize
    ) -> AnnotationItem {
        guard isFinitePoint(pixelPoint),
              imageBounds.width.isFinite,
              imageBounds.height.isFinite else {
            return item
        }

        let safeBounds = CGSize(
            width: max(0, imageBounds.width),
            height: max(0, imageBounds.height)
        )
        let clamped = clampPoint(pixelPoint, to: safeBounds)
        var updated = item

        switch item.payload {
        case .rectangle(let rect, let cornerRadius):
            if let resized = resizeRect(rect, handle: handle, to: clamped, imageBounds: safeBounds) {
                updated.payload = .rectangle(rect: resized, cornerRadius: cornerRadius)
            }

        case .ellipse(let rect):
            if let resized = resizeRect(rect, handle: handle, to: clamped, imageBounds: safeBounds) {
                updated.payload = .ellipse(rect: resized)
            }

        case .spotlight(let rect, let dimOpacity):
            if let resized = resizeRect(rect, handle: handle, to: clamped, imageBounds: safeBounds) {
                updated.payload = .spotlight(rect: resized, dimOpacity: dimOpacity)
            }

        case .redaction(let rect, let style, let source, let severity):
            if let resized = resizeRect(rect, handle: handle, to: clamped, imageBounds: safeBounds) {
                updated.payload = .redaction(rect: resized, style: style, source: source, severity: severity)
            }

        case .arrow(let start, let control, let end):
            switch handle {
            case .arrowStart:
                updated.payload = .arrow(start: clamped, control: control, end: end)
            case .arrowControl:
                updated.payload = .arrow(start: start, control: clamped, end: end)
            case .arrowEnd:
                updated.payload = .arrow(start: start, control: control, end: clamped)
            default:
                break
            }

        case .stepBadge(let center, _, let number):
            if handle == .badgeTail {
                updated.payload = .stepBadge(center: center, tail: clamped, number: number)
            }

        case .loupe(let sourceCenter, let displayCenter, let radius, let magnification):
            switch handle {
            case .loupeSource:
                updated.payload = .loupe(
                    sourceCenter: clamped,
                    displayCenter: displayCenter,
                    radius: radius,
                    magnification: magnification
                )
            case .loupeRadius:
                let rawDistance = hypot(pixelPoint.x - displayCenter.x, pixelPoint.y - displayCenter.y)
                let clampedRadius = min(maxLoupeRadiusPx, max(minLoupeRadiusPx, rawDistance))
                updated.payload = .loupe(
                    sourceCenter: sourceCenter,
                    displayCenter: displayCenter,
                    radius: clampedRadius,
                    magnification: magnification
                )
            default:
                break
            }

        case .highlighter, .text:
            break
        }

        return updated
    }

    // MARK: - Geometry Helpers

    private static func isFinitePoint(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
    }

    private static func offset(_ point: CGPoint, by delta: CGPoint) -> CGPoint {
        CGPoint(x: point.x + delta.x, y: point.y + delta.y)
    }

    private static func clampPoint(_ point: CGPoint, to bounds: CGSize) -> CGPoint {
        CGPoint(
            x: min(max(0, point.x), bounds.width),
            y: min(max(0, point.y), bounds.height)
        )
    }

    public static func stepBadgeRadius(scaleFactor: CGFloat) -> CGFloat {
        let safeScale = max(1.0, scaleFactor.isFinite ? scaleFactor : 1.0)
        return max(14.0 * safeScale, 16.0)
    }

    private static func textBoundingRect(
        origin: CGPoint,
        content: String,
        fontSize: CGFloat,
        capsuleBackground: Bool
    ) -> CGRect {
        let effectiveFont = max(8.0, fontSize.isFinite ? fontSize : 16.0)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        let lineCount = max(1, lines.count)
        let maxLineWidth: CGFloat = lines.reduce(effectiveFont * 1.2) { currentMax, line in
            let lineWidth = line.unicodeScalars.reduce(CGFloat(0)) { acc, scalar in
                let charFactor: CGFloat = scalar.value > 0x2E7F ? 1.0 : 0.62
                return acc + effectiveFont * charFactor
            }
            return max(currentMax, lineWidth)
        }

        let lineHeight = effectiveFont * 1.3
        let padX: CGFloat = capsuleBackground ? effectiveFont * 0.45 : 0
        let padY: CGFloat = capsuleBackground ? effectiveFont * 0.25 : 0
        return CGRect(
            x: origin.x,
            y: origin.y,
            width: maxLineWidth + padX * 2,
            height: CGFloat(lineCount) * lineHeight + padY * 2
        )
    }

    private static func arrowBoundingRect(
        start: CGPoint,
        control: CGPoint?,
        end: CGPoint
    ) -> CGRect {
        guard let control else {
            let minX = min(start.x, end.x)
            let minY = min(start.y, end.y)
            let maxX = max(start.x, end.x)
            let maxY = max(start.y, end.y)
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        var minX = min(start.x, end.x)
        var maxX = max(start.x, end.x)
        var minY = min(start.y, end.y)
        var maxY = max(start.y, end.y)

        let denomX = start.x - 2 * control.x + end.x
        if abs(denomX) > 1e-9 {
            let tx = (start.x - control.x) / denomX
            if tx > 0, tx < 1 {
                let xAtT = evaluateQuadraticBezier(start.x, control.x, end.x, t: tx)
                minX = min(minX, xAtT)
                maxX = max(maxX, xAtT)
            }
        }

        let denomY = start.y - 2 * control.y + end.y
        if abs(denomY) > 1e-9 {
            let ty = (start.y - control.y) / denomY
            if ty > 0, ty < 1 {
                let yAtT = evaluateQuadraticBezier(start.y, control.y, end.y, t: ty)
                minY = min(minY, yAtT)
                maxY = max(maxY, yAtT)
            }
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func evaluateQuadraticBezier(
        _ p0: CGFloat,
        _ p1: CGFloat,
        _ p2: CGFloat,
        t: CGFloat
    ) -> CGFloat {
        let u = 1 - t
        return (u * u * p0) + (2 * u * t * p1) + (t * t * p2)
    }

    private static func evaluateQuadraticBezierPoint(
        _ p0: CGPoint,
        _ p1: CGPoint,
        _ p2: CGPoint,
        t: CGFloat
    ) -> CGPoint {
        CGPoint(
            x: evaluateQuadraticBezier(p0.x, p1.x, p2.x, t: t),
            y: evaluateQuadraticBezier(p0.y, p1.y, p2.y, t: t)
        )
    }

    private static func distancePointToSegment(
        _ p: CGPoint,
        _ a: CGPoint,
        _ b: CGPoint
    ) -> CGFloat {
        let abX = b.x - a.x
        let abY = b.y - a.y
        let lengthSquared = abX * abX + abY * abY
        guard lengthSquared > 1e-9 else {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let apX = p.x - a.x
        let apY = p.y - a.y
        let t = min(1, max(0, (apX * abX + apY * abY) / lengthSquared))
        let projX = a.x + t * abX
        let projY = a.y + t * abY
        return hypot(p.x - projX, p.y - projY)
    }

    private static func itemContains(
        _ item: AnnotationItem,
        pixelPoint point: CGPoint,
        tolerancePx tol: CGFloat,
        scaleFactor: CGFloat
    ) -> Bool {
        let strokePx = item.style.lineWidth * scaleFactor

        switch item.payload {
        case .rectangle(let rect, _):
            let r = rect.standardized
            let edgeTol = max(tol, strokePx * 0.5)
            if item.style.filled {
                return r.insetBy(dx: -edgeTol, dy: -edgeTol).contains(point)
            }
            let topLeft = CGPoint(x: r.minX, y: r.minY)
            let topRight = CGPoint(x: r.maxX, y: r.minY)
            let bottomLeft = CGPoint(x: r.minX, y: r.maxY)
            let bottomRight = CGPoint(x: r.maxX, y: r.maxY)
            let dTop = distancePointToSegment(point, topLeft, topRight)
            let dBottom = distancePointToSegment(point, bottomLeft, bottomRight)
            let dLeft = distancePointToSegment(point, topLeft, bottomLeft)
            let dRight = distancePointToSegment(point, topRight, bottomRight)
            return min(min(dTop, dBottom), min(dLeft, dRight)) <= edgeTol

        case .ellipse(let rect):
            let r = rect.standardized
            let edgeTol = max(tol, strokePx * 0.5)
            let rx = r.width * 0.5
            let ry = r.height * 0.5
            let cx = r.midX
            let cy = r.midY

            if rx < 1e-3 || ry < 1e-3 {
                return distancePointToSegment(
                    point,
                    CGPoint(x: r.minX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY)
                ) <= edgeTol
            }

            let dx = point.x - cx
            let dy = point.y - cy
            let rxOut = rx + edgeTol
            let ryOut = ry + edgeTol
            let outerNorm = (dx * dx) / (rxOut * rxOut) + (dy * dy) / (ryOut * ryOut)
            guard outerNorm <= 1.0 else { return false }

            if item.style.filled {
                return true
            }

            let rxIn = rx - edgeTol
            let ryIn = ry - edgeTol
            if rxIn <= 0 || ryIn <= 0 {
                return true
            }
            let innerNorm = (dx * dx) / (rxIn * rxIn) + (dy * dy) / (ryIn * ryIn)
            return innerNorm >= 1.0

        case .arrow(let start, let control, let end):
            let arrowTol = max(tol, strokePx * 0.5 + 4.0)
            guard let control else {
                return distancePointToSegment(point, start, end) <= arrowTol
            }
            var prev = start
            for step in 1...bezierHitSampleSegments {
                let t = CGFloat(step) / CGFloat(bezierHitSampleSegments)
                let next = evaluateQuadraticBezierPoint(start, control, end, t: t)
                if distancePointToSegment(point, prev, next) <= arrowTol {
                    return true
                }
                prev = next
            }
            return false

        case .stepBadge(let center, let tail, _):
            let radius = stepBadgeRadius(scaleFactor: scaleFactor)
            if hypot(point.x - center.x, point.y - center.y) <= radius + tol {
                return true
            }
            if let tail {
                let tailTol = max(tol, strokePx * 0.5 + 4.0)
                return distancePointToSegment(point, center, tail) <= tailTol
            }
            return false

        case .highlighter(let points, let width):
            guard !points.isEmpty else { return false }
            let safeWidth = max(1.0, width.isFinite ? width : 1.0)
            let hitTol = max(tol, safeWidth * 0.5)
            if points.count == 1 {
                return hypot(point.x - points[0].x, point.y - points[0].y) <= hitTol
            }
            for i in 0..<(points.count - 1) {
                if distancePointToSegment(point, points[i], points[i + 1]) <= hitTol {
                    return true
                }
            }
            return false

        case .text(let origin, let content, let fontSize, let capsuleBackground):
            let bounds = textBoundingRect(
                origin: origin,
                content: content,
                fontSize: fontSize,
                capsuleBackground: capsuleBackground
            )
            return bounds.insetBy(dx: -tol, dy: -tol).contains(point)

        case .spotlight(let rect, _):
            return rect.standardized.insetBy(dx: -tol, dy: -tol).contains(point)

        case .loupe(let sourceCenter, let displayCenter, let radius, let magnification):
            let displayR = max(1.0, radius.isFinite ? radius : minLoupeRadiusPx)
            let sourceR = displayR / max(1.0, magnification.isFinite ? magnification : 1.0)
            let inDisplay = hypot(point.x - displayCenter.x, point.y - displayCenter.y) <= displayR + tol
            let inSource = hypot(point.x - sourceCenter.x, point.y - sourceCenter.y) <= sourceR + tol
            return inDisplay || inSource

        case .redaction(let rect, _, _, _):
            return rect.standardized.insetBy(dx: -tol * 0.5, dy: -tol * 0.5).contains(point)
        }
    }

    private static func resizeRect(
        _ rect: CGRect,
        handle: AnnotationHandle,
        to clampedPoint: CGPoint,
        imageBounds: CGSize
    ) -> CGRect? {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return nil
        }
        let r = rect.standardized
        let minW = min(minimumRectDimensionPx, imageBounds.width)
        let minH = min(minimumRectDimensionPx, imageBounds.height)

        switch handle {
        case .topLeft:
            let anchorMaxX = r.maxX
            let anchorMaxY = r.maxY
            let newMinX = max(0, min(clampedPoint.x, anchorMaxX - minW))
            let newMinY = max(0, min(clampedPoint.y, anchorMaxY - minH))
            return CGRect(
                x: newMinX,
                y: newMinY,
                width: max(minW, anchorMaxX - newMinX),
                height: max(minH, anchorMaxY - newMinY)
            )

        case .topRight:
            let anchorMinX = r.minX
            let anchorMaxY = r.maxY
            let newMaxX = min(imageBounds.width, max(clampedPoint.x, anchorMinX + minW))
            let newMinY = max(0, min(clampedPoint.y, anchorMaxY - minH))
            return CGRect(
                x: anchorMinX,
                y: newMinY,
                width: max(minW, newMaxX - anchorMinX),
                height: max(minH, anchorMaxY - newMinY)
            )

        case .bottomLeft:
            let anchorMaxX = r.maxX
            let anchorMinY = r.minY
            let newMinX = max(0, min(clampedPoint.x, anchorMaxX - minW))
            let newMaxY = min(imageBounds.height, max(clampedPoint.y, anchorMinY + minH))
            return CGRect(
                x: newMinX,
                y: anchorMinY,
                width: max(minW, anchorMaxX - newMinX),
                height: max(minH, newMaxY - anchorMinY)
            )

        case .bottomRight:
            let anchorMinX = r.minX
            let anchorMinY = r.minY
            let newMaxX = min(imageBounds.width, max(clampedPoint.x, anchorMinX + minW))
            let newMaxY = min(imageBounds.height, max(clampedPoint.y, anchorMinY + minH))
            return CGRect(
                x: anchorMinX,
                y: anchorMinY,
                width: max(minW, newMaxX - anchorMinX),
                height: max(minH, newMaxY - anchorMinY)
            )

        default:
            return nil
        }
    }
}
