import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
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

@Test func verticallyOffsetNegativeYSecondaryDisplayMapsLocalToGlobalCorrectly() {
    let primaryHeight: CGFloat = 1296
    // Secondary display to the right and shifted downward by 200pt:
    // AppKit x in [2304, 3816], y in [-200, 782]
    // CG global y in [1296 - 782 = 514, 1296 - (-200) = 1496]
    let rightLowerDisplay = DisplayGeometry(
        displayID: 3,
        appKitFrame: CGRect(x: 2304, y: -200, width: 1512, height: 982),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    // Window on rightLowerDisplay spanning past bottom edge:
    // CG x in [2504, 3004], CG y in [1196, 1596] -> AppKit y in [-300, 100]
    let lowerWindow = WindowCandidate(
        windowID: 350,
        ownerPID: 710,
        ownerName: "Xcode",
        title: "Editor",
        cgBounds: CGRect(x: 2504, y: 1196, width: 500, height: 400),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(windows: [lowerWindow], excludedWindowIDs: [])
    // Local point (300, 150) -> AppKit global (2604, -50) -> CG global (2604, 1346) inside lowerWindow
    let snapped = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 300, y: 150),
        on: rightLowerDisplay,
        granularity: .window
    )
    // Clipped AppKit global: x in [2504, 3004], y in [-200, 100] (height 300)
    // Local on rightLowerDisplay (origin 2304, -200): x=200, y=0, width=500, height=300
    #expect(snapped == CGRect(x: 200, y: 0, width: 500, height: 300))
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

@Test func clippedIntersectionSmallerThanFourPointsFallsThroughToNextCandidateOrFullDisplay() {
    let primaryHeight: CGFloat = 1000
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    // Sliver overlaps display only in x in [0, 3] (width = 3 < 4)
    let tinySliver = WindowCandidate(
        windowID: 410,
        ownerPID: 810,
        ownerName: "OffscreenApp",
        title: "Sliver",
        cgBounds: CGRect(x: -197, y: 100, width: 200, height: 400),
        layer: 0,
        alpha: 1.0
    )
    let underlyingWindow = WindowCandidate(
        windowID: 411,
        ownerPID: 811,
        ownerName: "Terminal",
        title: "Main",
        cgBounds: CGRect(x: 0, y: 100, width: 500, height: 400),
        layer: 0,
        alpha: 1.0
    )

    // With an underlying window, falls through sliver to underlyingWindow
    let engineWithUnderlying = WindowSnapEngine(
        windows: [tinySliver, underlyingWindow],
        excludedWindowIDs: []
    )
    // Local point (1, 700) -> CG (1, 300) is inside both tinySliver and underlyingWindow
    let snappedToUnderlying = engineWithUnderlying.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 1, y: 700),
        on: display,
        granularity: .window
    )
    #expect(snappedToUnderlying == CGRect(x: 0, y: 1000 - 500, width: 500, height: 400))

    // Without an underlying window, falls through sliver to full display
    let engineSliverOnly = WindowSnapEngine(
        windows: [tinySliver],
        excludedWindowIDs: []
    )
    let snappedToFull = engineSliverOnly.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 1, y: 700),
        on: display,
        granularity: .window
    )
    #expect(snappedToFull == CGRect(x: 0, y: 0, width: 1600, height: 1000))
}

@Test func elementGranularityQueriesTargetWindowPIDSkipsOwnPIDAndFallsBackToWindow() {
    let primaryHeight: CGFloat = 1000
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    let ownPID = ProcessInfo.processInfo.processIdentifier
    let targetPID: pid_t = ownPID == 900 ? 901 : 900

    let ownPinWindow = WindowCandidate(
        windowID: 501,
        ownerPID: ownPID,
        ownerName: "SnapSeal",
        title: "SnapSealPin",
        cgBounds: CGRect(x: 50, y: 50, width: 100, height: 100),
        layer: 3,
        alpha: 1.0
    )
    let notesWindow = WindowCandidate(
        windowID: 502,
        ownerPID: targetPID,
        ownerName: "Notes",
        title: "Note",
        cgBounds: CGRect(x: 100, y: 100, width: 800, height: 600),
        layer: 0,
        alpha: 1.0
    )

    final class CallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [pid_t] = []

        func record(_ pid: pid_t) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(pid)
        }

        var queriedPIDs: [pid_t] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }
    let recorder = CallRecorder()

    let engine = WindowSnapEngine(
        windows: [ownPinWindow, notesWindow],
        excludedWindowIDs: [],
        accessibilityElementRectProvider: { cgPoint, pid in
            recorder.record(pid)
            if cgPoint.x < 300 {
                return CGRect(x: 150, y: 150, width: 120, height: 40)
            }
            if cgPoint.x < 450 {
                // Non-finite AX rect should be rejected and fall back to window rect
                return CGRect(x: CGFloat.nan, y: 150, width: 120, height: 40)
            }
            return nil
        }
    )

    // 1. Hovering own process pin window -> MUST skip AX (prevent self-IPC deadlock) and return pin window rect
    let ownHit = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 80, y: 920), // CG (80, 80)
        on: display,
        granularity: .element
    )
    #expect(ownHit == CGRect(x: 50, y: 1000 - 150, width: 100, height: 100))
    #expect(recorder.queriedPIDs.isEmpty)

    // 2. Hovering external Notes window near CG (200, 200) -> queries targetPID and returns AX element rect
    let axRect = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 200, y: 800),
        on: display,
        granularity: .element
    )
    #expect(axRect == CGRect(x: 150, y: 1000 - 190, width: 120, height: 40))
    #expect(recorder.queriedPIDs == [targetPID])

    // 3. Invalid (NaN) AX rect -> falls back cleanly to Notes window rect
    let invalidAXFallback = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 400, y: 700), // CG (400, 300)
        on: display,
        granularity: .element
    )
    #expect(invalidAXFallback == CGRect(x: 100, y: 1000 - 700, width: 800, height: 600))

    // 4. Nil AX result -> falls back cleanly to Notes window rect
    let nilAXFallback = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 500, y: 700), // CG (500, 300)
        on: display,
        granularity: .element
    )
    #expect(nilAXFallback == CGRect(x: 100, y: 1000 - 700, width: 800, height: 600))
    #expect(recorder.queriedPIDs == [targetPID, targetPID, targetPID])
}

@Test func elementGranularityClipsAccessibilityRectToNegativeOriginDisplayBounds() {
    let primaryHeight: CGFloat = 1296
    let leftDisplay = DisplayGeometry(
        displayID: 2,
        appKitFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
        scaleFactor: 1.0,
        primaryDisplayHeight: primaryHeight
    )

    let targetPID: pid_t = ProcessInfo.processInfo.processIdentifier == 777 ? 778 : 777
    let windowOnLeft = WindowCandidate(
        windowID: 550,
        ownerPID: targetPID,
        ownerName: "Browser",
        title: "Tab",
        cgBounds: CGRect(x: -500, y: 250, width: 700, height: 500),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(
        windows: [windowOnLeft],
        excludedWindowIDs: [],
        accessibilityElementRectProvider: { _, pid in
            #expect(pid == targetPID)
            // Spans across boundary from x = -200 to x = +100, CG y in [300, 500]
            return CGRect(x: -200, y: 300, width: 300, height: 200)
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

@Test func parseWindowCandidatesFiltersLayersAlphaSizeAndSystemOwners() {
    func makeRaw(
        id: UInt32,
        bounds: CGRect,
        layer: Int,
        alpha: Double = 1.0,
        ownerPID: Int32 = 123,
        ownerName: String = "App",
        title: String = "Doc"
    ) -> [String: Any] {
        [
            kCGWindowNumber as String: NSNumber(value: id),
            kCGWindowBounds as String: bounds.dictionaryRepresentation as NSDictionary,
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowAlpha as String: NSNumber(value: alpha),
            kCGWindowOwnerPID as String: NSNumber(value: ownerPID),
            kCGWindowOwnerName as String: ownerName,
            kCGWindowName as String: title
        ]
    }

    let validRect = CGRect(x: 10, y: 20, width: 300, height: 200)
    let rawList: [[String: Any]] = [
        // Kept: normal (0), floating pin (3), utility (19)
        makeRaw(id: 1, bounds: validRect, layer: Int(CGWindowLevelForKey(.normalWindow)), ownerName: "Terminal", title: "zsh"),
        makeRaw(id: 2, bounds: validRect, layer: Int(CGWindowLevelForKey(.floatingWindow)), ownerName: "SnapSeal", title: "Pin"),
        makeRaw(id: 3, bounds: validRect, layer: Int(CGWindowLevelForKey(.utilityWindow)), ownerName: "Palette", title: "Inspector"),
        // Skipped: too small (< 8x8)
        makeRaw(id: 4, bounds: CGRect(x: 0, y: 0, width: 7, height: 100), layer: 0),
        makeRaw(id: 5, bounds: CGRect(x: 0, y: 0, width: 100, height: 7), layer: 0),
        // Skipped: alpha <= 0.01
        makeRaw(id: 6, bounds: validRect, layer: 0, alpha: 0.01),
        makeRaw(id: 7, bounds: validRect, layer: 0, alpha: 0.0),
        // Skipped: system layers above utilityWindow (Dock=20, MainMenu=24, StatusBar=25, below normal)
        makeRaw(id: 8, bounds: validRect, layer: Int(CGWindowLevelForKey(.dockWindow)), ownerName: "Dock", title: "DockPanel"),
        makeRaw(id: 9, bounds: validRect, layer: Int(CGWindowLevelForKey(.mainMenuWindow)), ownerName: "MenuBar", title: "Menu"),
        makeRaw(id: 10, bounds: validRect, layer: Int(CGWindowLevelForKey(.statusWindow)), ownerName: "ControlCenter", title: "Status"),
        makeRaw(id: 11, bounds: validRect, layer: Int(CGWindowLevelForKey(.normalWindow)) - 1),
        // Skipped: Window Server & untitled Dock
        makeRaw(id: 12, bounds: validRect, layer: 0, ownerName: "Window Server", title: "Backstop"),
        makeRaw(id: 13, bounds: validRect, layer: 0, ownerName: "Dock", title: "")
    ]

    let parsed = WindowSnapEngine.parseWindowCandidates(from: rawList)
    #expect(parsed.map(\.windowID) == [1, 2, 3])
    #expect(parsed[0].ownerName == "Terminal")
    #expect(parsed[1].layer == Int(CGWindowLevelForKey(.floatingWindow)))
    #expect(parsed[2].layer == Int(CGWindowLevelForKey(.utilityWindow)))
}

@Test func displayCaptureServiceMapsCancellationUserDeclinedAndGenericErrors() {
    // Preserves CancellationError untouched
    let cancelled = DisplayCaptureService.mapCaptureError(CancellationError())
    #expect(cancelled is CancellationError)

    // Preserves CaptureError untouched
    let existing = DisplayCaptureService.mapCaptureError(CaptureError.noDisplaysFound)
    #expect(existing as? CaptureError == .noDisplaysFound)

    // Maps SCStreamError.userDeclined -> CaptureError.screenRecordingDenied
    let userDeclinedNSError = NSError(
        domain: SCStreamErrorDomain,
        code: SCStreamError.userDeclined.rawValue,
        userInfo: [NSLocalizedDescriptionKey: "User declined screen capture"]
    )
    let mappedDeclined = DisplayCaptureService.mapCaptureError(userDeclinedNSError)
    #expect(mappedDeclined as? CaptureError == .screenRecordingDenied)

    // Wraps other errors in CaptureError.captureFailed
    struct SampleFailure: LocalizedError {
        var errorDescription: String? { "Stream interrupted" }
    }
    let mappedOther = DisplayCaptureService.mapCaptureError(SampleFailure())
    #expect(mappedOther as? CaptureError == .captureFailed("Stream interrupted"))
}

@Test func resolveElementSnapRectAsyncQueriesExternalWindowOffMainSkipsOwnPIDAndRespectsCancellation() async {
    let primaryHeight: CGFloat = 1000
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    let ownPID = ProcessInfo.processInfo.processIdentifier
    let externalPID: pid_t = ownPID == 910 ? 911 : 910

    let ownWindow = WindowCandidate(
        windowID: 601,
        ownerPID: ownPID,
        ownerName: "SnapSeal",
        title: "Pin",
        cgBounds: CGRect(x: 40, y: 40, width: 100, height: 100),
        layer: 3,
        alpha: 1.0
    )
    let externalWindow = WindowCandidate(
        windowID: 602,
        ownerPID: externalPID,
        ownerName: "Xcode",
        title: "Editor",
        cgBounds: CGRect(x: 200, y: 150, width: 700, height: 500),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(
        windows: [ownWindow, externalWindow],
        excludedWindowIDs: [],
        accessibilityElementRectProvider: { _, pid in
            #expect(pid == externalPID)
            #expect(!Thread.isMainThread)
            return CGRect(x: 260, y: 210, width: 180, height: 44)
        }
    )

    // 1. Own PID window -> nil without calling AX provider
    let ownResult = await engine.resolveElementSnapRectAsync(
        forLocalPoint: CGPoint(x: 80, y: 920),
        on: display
    )
    #expect(ownResult == nil)

    // 2. External window -> clipped AppKit local rect resolved off main thread
    let externalResult = await engine.resolveElementSnapRectAsync(
        forLocalPoint: CGPoint(x: 300, y: 760),
        on: display
    )
    #expect(externalResult == CGRect(x: 260, y: 1000 - 254, width: 180, height: 44))

    // 3. Point outside all windows -> nil
    let emptyResult = await engine.resolveElementSnapRectAsync(
        forLocalPoint: CGPoint(x: 1500, y: 100),
        on: display
    )
    #expect(emptyResult == nil)

    // 4. Pre-cancelled task -> nil
    let cancelledTask = Task<CGRect?, Never> {
        withUnsafeCurrentTask { $0?.cancel() }
        return await engine.resolveElementSnapRectAsync(
            forLocalPoint: CGPoint(x: 300, y: 760),
            on: display
        )
    }
    #expect(await cancelledTask.value == nil)
}

@Test func displayCaptureServiceInvalidateDisplayCacheSmokeTest() {
    DisplayCaptureService.invalidateDisplayCache()
    #expect(DisplayCaptureService.isDisplayCachePopulated == false)
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    DisplayCaptureService.invalidateDisplayCache()
    #expect(DisplayCaptureService.isDisplayCachePopulated == false)
}

@Test func displayCacheExpiresAfterShortIdleTTLAndRefreshesOnHit() async throws {
    DisplayCaptureService.setDisplayCacheTTLForTesting(0.05)
    defer {
        DisplayCaptureService.setDisplayCacheTTLForTesting(60.0)
        DisplayCaptureService.invalidateDisplayCache()
    }

    // Use observeScreenParameters: false for TTL timing isolation from parallel tests posting global notifications.
    let cache = TimedDisplayCache<String>(idleTTLSeconds: 0.12, observeScreenParameters: false)
    #expect(cache.isPopulated == false)

    cache.store([1: "primary"])
    #expect(cache.isPopulated == true)
    #expect(cache.hasRetainedEntriesForTesting == true)

    // Access before TTL expires -> hit succeeds and extends idle deadline.
    try await Task.sleep(for: .milliseconds(50))
    let hit = cache.cachedValues(matching: [1])
    #expect(hit == [1: "primary"])
    #expect(cache.isPopulated == true)

    // Still alive ~100ms after initial store (~50ms after refresh).
    try await Task.sleep(for: .milliseconds(50))
    #expect(cache.isPopulated == true)

    // After exceeding idle TTL with no access, background reap clears stored entries.
    let deadline = ContinuousClock.now + .seconds(2)
    while cache.hasRetainedEntriesForTesting && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }

    #expect(cache.hasRetainedEntriesForTesting == false)
    #expect(cache.isPopulated == false)
    #expect(cache.cachedValues(matching: [1]) == nil)

    // Separate synchronous check: display parameter change notification invalidates immediately.
    let observingCache = TimedDisplayCache<String>(idleTTLSeconds: 60.0, observeScreenParameters: true)
    observingCache.store([1: "primary"])
    #expect(observingCache.isPopulated == true)
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    #expect(observingCache.hasRetainedEntriesForTesting == false)
    #expect(observingCache.isPopulated == false)
}
