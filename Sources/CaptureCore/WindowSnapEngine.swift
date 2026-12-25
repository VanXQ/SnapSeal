import ApplicationServices
import CanvasModel
import CoreGraphics
import Foundation

public struct WindowSnapEngine: Sendable {
    public let windows: [WindowCandidate]
    public let excludedWindowIDs: Set<CGWindowID>
    private let accessibilityElementRectProvider: (@Sendable (CGPoint, pid_t) -> CGRect?)?

    public init(windows: [WindowCandidate], excludedWindowIDs: Set<CGWindowID>) {
        self.windows = windows
        self.excludedWindowIDs = excludedWindowIDs
        self.accessibilityElementRectProvider = nil
    }

    internal init(
        windows: [WindowCandidate],
        excludedWindowIDs: Set<CGWindowID>,
        accessibilityElementRectProvider: (@Sendable (CGPoint, pid_t) -> CGRect?)?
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
        return WindowSnapEngine(
            windows: parseWindowCandidates(from: rawList),
            excludedWindowIDs: excludedWindowIDs
        )
    }

    internal static func parseWindowCandidates(from rawList: [[String: Any]]) -> [WindowCandidate] {
        let minLayer = Int(CGWindowLevelForKey(.normalWindow))
        let maxLayer = Int(CGWindowLevelForKey(.utilityWindow))

        var parsed: [WindowCandidate] = []
        parsed.reserveCapacity(rawList.count)

        for info in rawList {
            guard let idNumber = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rawBounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let bounds = rawBounds.standardized
            guard bounds.origin.x.isFinite, bounds.origin.y.isFinite,
                  bounds.width.isFinite, bounds.height.isFinite,
                  bounds.width >= 8, bounds.height >= 8 else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard alpha > 0.01 else { continue }
            // Retain normal windows (0), floating pin panels (3), modal panels (8), and utility windows (19);
            // exclude Dock (20), Main Menu (24), Status Bar (25), and higher system overlays.
            guard layer >= minLayer && layer <= maxLayer else { continue }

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

        return parsed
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

        for candidate in windows {
            guard !excludedWindowIDs.contains(candidate.windowID),
                  candidate.alpha > 0.01,
                  candidate.cgBounds.contains(cgPoint),
                  let windowLocalRect = clippedLocalRect(fromCGRect: candidate.cgBounds, on: display) else {
                continue
            }

            if granularity == .element,
               let axCGRect = resolveAccessibilityElementRect(at: cgPoint, ownerPID: candidate.ownerPID),
               let axLocalRect = clippedLocalRect(fromCGRect: axCGRect, on: display) {
                return axLocalRect
            }

            return windowLocalRect
        }

        return fullLocal
    }

    /// Resolves the sub-window Accessibility UI element bounding rect asynchronously off the main thread
    /// so hovering in `.element` granularity never stalls `@MainActor` with 50 ms AX IPC.
    public func resolveElementSnapRectAsync(
        forLocalPoint localPoint: CGPoint,
        on display: DisplayGeometry
    ) async -> CGRect? {
        let globalAppKitPoint = CGPoint(
            x: localPoint.x + display.appKitFrame.origin.x,
            y: localPoint.y + display.appKitFrame.origin.y
        )
        let cgPoint = display.globalAppKitPointToCGGlobalPoint(globalAppKitPoint)

        var matchedOwnerPID: pid_t?
        for candidate in windows {
            guard !excludedWindowIDs.contains(candidate.windowID),
                  candidate.alpha > 0.01,
                  candidate.cgBounds.contains(cgPoint),
                  clippedLocalRect(fromCGRect: candidate.cgBounds, on: display) != nil else {
                continue
            }
            matchedOwnerPID = candidate.ownerPID
            break
        }

        guard let ownerPID = matchedOwnerPID,
              ownerPID > 0,
              ownerPID != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }

        guard !Task.isCancelled else { return nil }

        let engine = self
        let detached = Task.detached(priority: .userInitiated) { () -> CGRect? in
            guard !Task.isCancelled else { return nil }
            guard let axCGRect = engine.resolveAccessibilityElementRect(at: cgPoint, ownerPID: ownerPID) else {
                return nil
            }
            return engine.clippedLocalRect(fromCGRect: axCGRect, on: display)
        }

        return await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    private func clippedLocalRect(fromCGRect cgRect: CGRect, on display: DisplayGeometry) -> CGRect? {
        guard cgRect.origin.x.isFinite, cgRect.origin.y.isFinite,
              cgRect.size.width.isFinite, cgRect.size.height.isFinite else {
            return nil
        }
        let globalAppKitRect = display.cgGlobalRectToGlobalAppKitRect(cgRect)
        let clipped = globalAppKitRect.intersection(display.appKitFrame)
        guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else {
            return nil
        }
        return display.globalAppKitRectToLocalAppKitRect(clipped)
    }

    private func resolveAccessibilityElementRect(at cgPoint: CGPoint, ownerPID: pid_t) -> CGRect? {
        guard ownerPID > 0, ownerPID != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        if let provider = accessibilityElementRectProvider {
            return provider(cgPoint, ownerPID)
        }
        guard AXIsProcessTrusted() else {
            return nil
        }
        return Self.systemAccessibilityElementRect(at: cgPoint, ownerPID: ownerPID)
    }

    private static func systemAccessibilityElementRect(at cgPoint: CGPoint, ownerPID: pid_t) -> CGRect? {
        let appElement = AXUIElementCreateApplication(ownerPID)
        AXUIElementSetMessagingTimeout(appElement, 0.05)

        var elementRef: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(appElement, Float(cgPoint.x), Float(cgPoint.y), &elementRef)
        guard status == .success, let element = elementRef else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.05)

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
              origin.x.isFinite, origin.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width >= 4, size.height >= 4 else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
