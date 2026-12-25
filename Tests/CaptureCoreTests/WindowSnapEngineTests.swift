import CoreGraphics
import Testing
@testable import CanvasModel
@testable import CaptureCore

@Test func topMostWindowWinsAndOverlayWindowsAreIgnoredWhilePinsRemainCapturable() {
    let primaryHeight: CGFloat = 1296
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 2304, height: 1296),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    let overlayWindow = WindowCandidate(
        windowID: 100,
        ownerPID: 999,
        ownerName: "SnapSeal",
        title: "SnapSealOverlay",
        cgBounds: CGRect(x: 0, y: 0, width: 2304, height: 1296),
        layer: 1000,
        alpha: 1.0
    )
    let pinWindow = WindowCandidate(
        windowID: 101,
        ownerPID: 999,
        ownerName: "SnapSeal",
        title: "SnapSealPin",
        cgBounds: CGRect(x: 200, y: 200, width: 300, height: 200),
        layer: 3,
        alpha: 1.0
    )
    let editorWindow = WindowCandidate(
        windowID: 200,
        ownerPID: 500,
        ownerName: "Terminal",
        title: "zsh",
        cgBounds: CGRect(x: 100, y: 100, width: 800, height: 600),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(
        windows: [overlayWindow, pinWindow, editorWindow],
        excludedWindowIDs: [100]
    )

    // Point (250, 250) in CG global coords -> AppKit global (250, 1296 - 250 = 1046)
    let hitOnPin = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 250, y: 1046),
        on: display,
        granularity: .window
    )
    #expect(hitOnPin == CGRect(x: 200, y: 1296 - 400, width: 300, height: 200))

    // Point (700, 500) in CG global coords -> AppKit global (700, 796) hits Terminal window
    let hitOnTerminal = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 700, y: 796),
        on: display,
        granularity: .window
    )
    #expect(hitOnTerminal == CGRect(x: 100, y: 1296 - 700, width: 800, height: 600))
}

@Test func negativeOriginSecondaryDisplayWindowClipsToDisplayBounds() {
    let primaryHeight: CGFloat = 1296
    // Secondary display placed left of primary: AppKit x in [-1920, 0], y in [0, 1080]
    // In CG global coords: x in [-1920, 0], y in [1296 - 1080 = 216, 1296]
    let leftDisplay = DisplayGeometry(
        displayID: 2,
        appKitFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
        scaleFactor: 1.0,
        primaryDisplayHeight: primaryHeight
    )

    // Window spans partially across the boundary from x=-400 to x=+200, CG y in [316, 816]
    let spanningWindow = WindowCandidate(
        windowID: 300,
        ownerPID: 700,
        ownerName: "Safari",
        title: "Docs",
        cgBounds: CGRect(x: -400, y: 316, width: 600, height: 500),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(windows: [spanningWindow], excludedWindowIDs: [])
    // Local point on leftDisplay: x=1700 -> global x=-220; y=700 -> global y=700 -> CG y=596
    let snapped = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 1700, y: 700),
        on: leftDisplay,
        granularity: .window
    )
    // Clipped to leftDisplay: global AppKit x in [-400, 0], y in [1296-816=480, 1296-316=980]
    // Local on leftDisplay (origin -1920, 0): x=1520, y=480, width=400, height=500
    #expect(snapped == CGRect(x: 1520, y: 480, width: 400, height: 500))
}

@Test func fullDisplayGranularityReturnsEntireDisplayBounds() {
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        scaleFactor: 2.0,
        primaryDisplayHeight: 982
    )
    let engine = WindowSnapEngine(windows: [], excludedWindowIDs: [])
    let full = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 50, y: 50),
        on: display,
        granularity: .fullDisplay
    )
    #expect(full == CGRect(x: 0, y: 0, width: 1512, height: 982))
}

@Test func snapGranularityCyclesPredictablyWithAndWithoutAccessibility() {
    #expect(SnapGranularity.window.next(accessibilityEnabled: false) == .fullDisplay)
    #expect(SnapGranularity.fullDisplay.next(accessibilityEnabled: false) == .window)
    #expect(SnapGranularity.window.next(accessibilityEnabled: true) == .element)
    #expect(SnapGranularity.element.next(accessibilityEnabled: true) == .fullDisplay)
    #expect(SnapGranularity.fullDisplay.next(accessibilityEnabled: true) == .window)
}

@Test func transparentWindowsAreSkippedAndOutsidePointFallsBackToFullDisplay() {
    let primaryHeight: CGFloat = 1000
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    let invisibleWindow = WindowCandidate(
        windowID: 400,
        ownerPID: 800,
        ownerName: "Helper",
        title: "Invisible",
        cgBounds: CGRect(x: 100, y: 100, width: 400, height: 300),
        layer: 0,
        alpha: 0.0
    )
    let visibleWindow = WindowCandidate(
        windowID: 401,
        ownerPID: 801,
        ownerName: "Finder",
        title: "Desktop",
        cgBounds: CGRect(x: 150, y: 150, width: 300, height: 200),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(
        windows: [invisibleWindow, visibleWindow],
        excludedWindowIDs: []
    )

    // CG (200, 200) -> AppKit (200, 800): skips alpha 0.0 window, hits visibleWindow
    let hitVisible = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 200, y: 800),
        on: display,
        granularity: .window
    )
    #expect(hitVisible == CGRect(x: 150, y: 1000 - 350, width: 300, height: 200))

    // CG (1200, 800) -> AppKit (1200, 200): outside all windows -> falls back to full display
    let fallback = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 1200, y: 200),
        on: display,
        granularity: .window
    )
    #expect(fallback == CGRect(x: 0, y: 0, width: 1600, height: 1000))
}

@Test func elementGranularityUsesAccessibilityElementAndFallsBackToWindow() {
    let primaryHeight: CGFloat = 1000
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    let window = WindowCandidate(
        windowID: 500,
        ownerPID: 900,
        ownerName: "Notes",
        title: "Note",
        cgBounds: CGRect(x: 100, y: 100, width: 800, height: 600),
        layer: 0,
        alpha: 1.0
    )

    let engineWithAXHit = WindowSnapEngine(
        windows: [window],
        excludedWindowIDs: [],
        accessibilityElementRectProvider: { cgPoint in
            // Only return a sub-control rect when hovering near CG (200, 200)
            if cgPoint.x < 300 {
                return CGRect(x: 150, y: 150, width: 120, height: 40)
            }
            return nil
        }
    )

    // CG (200, 200) -> AppKit (200, 800) hits AX element
    let axRect = engineWithAXHit.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 200, y: 800),
        on: display,
        granularity: .element
    )
    #expect(axRect == CGRect(x: 150, y: 1000 - 190, width: 120, height: 40))

    // CG (500, 300) -> AppKit (500, 700) gets nil from AX -> falls back cleanly to window rect
    let fallbackToWindow = engineWithAXHit.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 500, y: 700),
        on: display,
        granularity: .element
    )
    #expect(fallbackToWindow == CGRect(x: 100, y: 1000 - 700, width: 800, height: 600))
}

@Test func elementGranularityClipsAccessibilityRectToNegativeOriginDisplayBounds() {
    let primaryHeight: CGFloat = 1296
    let leftDisplay = DisplayGeometry(
        displayID: 2,
        appKitFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
        scaleFactor: 1.0,
        primaryDisplayHeight: primaryHeight
    )

    let engine = WindowSnapEngine(
        windows: [],
        excludedWindowIDs: [],
        accessibilityElementRectProvider: { _ in
            // Spans across boundary from x = -200 to x = +100, CG y in [300, 500]
            CGRect(x: -200, y: 300, width: 300, height: 200)
        }
    )

    let snapped = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 1800, y: 900),
        on: leftDisplay,
        granularity: .element
    )
    // Clipped global AppKit: x in [-200, 0], y in [1296-500=796, 1296-300=996]
    // Local on leftDisplay (-1920, 0): x = 1720, y = 796, width = 200, height = 200
    #expect(snapped == CGRect(x: 1720, y: 796, width: 200, height: 200))
}
