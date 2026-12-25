import ApplicationServices
import CanvasModel
import CoreGraphics
import Foundation

public struct WindowSnapEngine: Sendable {
    public let windows: [WindowCandidate]
    public let excludedWindowIDs: Set<CGWindowID>
    private let accessibilityElementRectProvider: (@Sendable (CGPoint) -> CGRect?)?

    public init(windows: [WindowCandidate], excludedWindowIDs: Set<CGWindowID>) {
        self.windows = windows
        self.excludedWindowIDs = excludedWindowIDs
        self.accessibilityElementRectProvider = nil
    }

    internal init(
        windows: [WindowCandidate],
        excludedWindowIDs: Set<CGWindowID>,
        accessibilityElementRectProvider: (@Sendable (CGPoint) -> CGRect?)?
    ) {
        self.windows = windows
        self.excludedWindowIDs = excludedWindowIDs
        self.accessibilityElementRectProvider = accessibilityElementRectProvider
    }

    /// Snapshots visible on-screen windows in front-to-back Z-order (< 1 ms).
    public static func snapshotVisibleWindows(excluding excludedWindowIDs: Set<CGWindowID>) -> WindowSnapEngine {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return WindowSnapEngine(windows: [], excludedWindowIDs: excludedWindowIDs)
        }

        var parsed: [WindowCandidate] = []
        parsed.reserveCapacity(rawList.count)

        for info in rawList {
            guard let idNumber = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 8,
                  bounds.height >= 8 else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard alpha > 0.01 else { continue }
            // Keep normal app windows (0) and floating pin panels (<= 25), skip menu/status/cursor overlays above floating range
            guard layer >= 0 && layer <= 25 else { continue }

            let ownerPID = pid_t((info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0)
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (info[kCGWindowName as String] as? String) ?? ""
            if ownerName == "Window Server" || (ownerName == "Dock" && title.isEmpty) {
                continue
            }

            parsed.append(WindowCandidate(
                windowID: CGWindowID(idNumber),
                ownerPID: ownerPID,
                ownerName: ownerName,
                title: title,
                cgBounds: bounds,
                layer: layer,
                alpha: alpha
            ))
        }

        return WindowSnapEngine(windows: parsed, excludedWindowIDs: excludedWindowIDs)
    }

    public func snapRectInLocalAppKit(
        forLocalPoint localPoint: CGPoint,
        on display: DisplayGeometry,
        granularity: SnapGranularity
    ) -> CGRect {
        let fullLocal = CGRect(origin: .zero, size: display.appKitFrame.size)
        guard granularity != .fullDisplay else {
            return fullLocal
        }

        let globalAppKitPoint = CGPoint(
            x: localPoint.x + display.appKitFrame.origin.x,
            y: localPoint.y + display.appKitFrame.origin.y
        )
        let cgPoint = display.globalAppKitPointToCGGlobalPoint(globalAppKitPoint)

        if granularity == .element, let axCGRect = resolveAccessibilityElementRect(at: cgPoint) {
            let globalAppKitRect = display.cgGlobalRectToGlobalAppKitRect(axCGRect)
            let clipped = globalAppKitRect.intersection(display.appKitFrame)
            if !clipped.isNull, clipped.width >= 4, clipped.height >= 4 {
                return display.globalAppKitRectToLocalAppKitRect(clipped)
            }
        }

        for candidate in windows {
            guard !excludedWindowIDs.contains(candidate.windowID),
                  candidate.alpha > 0.01,
                  candidate.cgBounds.contains(cgPoint) else {
                continue
            }
            let globalAppKitRect = display.cgGlobalRectToGlobalAppKitRect(candidate.cgBounds)
            let clipped = globalAppKitRect.intersection(display.appKitFrame)
            if !clipped.isNull, clipped.width >= 4, clipped.height >= 4 {
                return display.globalAppKitRectToLocalAppKitRect(clipped)
            }
        }

        return fullLocal
    }

    private func resolveAccessibilityElementRect(at cgPoint: CGPoint) -> CGRect? {
        if let provider = accessibilityElementRectProvider {
            return provider(cgPoint)
        }
        guard AXIsProcessTrusted() else {
            return nil
        }
        return Self.systemAccessibilityElementRect(at: cgPoint)
    }

    private static func systemAccessibilityElementRect(at cgPoint: CGPoint) -> CGRect? {
        let systemWide = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(systemWide, Float(cgPoint.x), Float(cgPoint.y), &elementRef)
        guard status == .success, let element = elementRef else { return nil }

        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posAX = posValue,
              let sizeAX = sizeValue,
              CFGetTypeID(posAX) == AXValueGetTypeID(),
              CFGetTypeID(sizeAX) == AXValueGetTypeID() else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeAX as! AXValue, .cgSize, &size),
              size.width >= 4, size.height >= 4 else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
