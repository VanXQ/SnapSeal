import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel
@testable import PinBoard

private func makePinBacking(width: Int = 400, height: Int = 200, scale: CGFloat = 2.0) -> ImageBackingStore {
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return ImageBackingStore(cgImage: ctx.makeImage()!, scaleFactor: scale)
}

@Test func zoomClampsAndAnchorsAroundCursorPoint() {
    var store = PinBoardStore()
    let backing = makePinBacking(width: 400, height: 200, scale: 2.0) // 200x100 logical
    let item = store.addPin(backingStore: backing, initialOrigin: CGPoint(x: 100, y: 100))

    // Anchor at window center (200, 150) in global coords, zoom from 1.0 -> 2.0
    let zoomed = store.adjustZoom(id: item.id, factor: 2.0, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(zoomed.zoom == 2.0)
    #expect(zoomed.lastFrameOnScreen == CGRect(x: 0, y: 50, width: 400, height: 200))

    // Extreme upper clamp 5.0
    let maxZoomed = store.adjustZoom(id: item.id, factor: 10.0, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(maxZoomed.zoom == PinItem.maxZoom)

    // Extreme lower clamp 0.05
    let minZoomed = store.adjustZoom(id: item.id, factor: 0.001, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(minZoomed.zoom == PinItem.minZoom)
}

@Test func opacityClampsBetween15And100Percent() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(), initialOrigin: .zero)

    #expect(store.adjustOpacity(id: item.id, delta: -2.0)?.opacity == PinItem.minOpacity)
    #expect(store.adjustOpacity(id: item.id, delta: 2.0)?.opacity == PinItem.maxOpacity)
}

@Test func collapseShrinksTo48PtBadgeAndRestoresPreviousExpandedFrame() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(width: 400, height: 200, scale: 2.0), initialOrigin: CGPoint(x: 100, y: 200))

    let collapsed = store.toggleCollapse(id: item.id)!
    #expect(collapsed.isCollapsed == true)
    #expect(collapsed.lastFrameOnScreen == CGRect(x: 100, y: 252, width: 48, height: 48))

    let restored = store.toggleCollapse(id: item.id)!
    #expect(restored.isCollapsed == false)
    #expect(restored.lastFrameOnScreen == CGRect(x: 100, y: 200, width: 200, height: 100))
}

@Test func clickThroughTogglesAndRestoresAllAtOnce() {
    var store = PinBoardStore()
    let a = store.addPin(backingStore: makePinBacking(), initialOrigin: .zero)
    let b = store.addPin(backingStore: makePinBacking(), initialOrigin: CGPoint(x: 50, y: 50))

    #expect(store.toggleClickThrough(id: a.id)?.isClickThrough == true)
    #expect(store.toggleClickThrough(id: b.id)?.isClickThrough == true)

    let restoredIDs = store.restoreAllClickThrough()
    #expect(Set(restoredIDs) == Set([a.id, b.id]))
    #expect(store.pin(for: a.id)?.isClickThrough == false)
    #expect(store.pin(for: b.id)?.isClickThrough == false)
}

@Test func recentlyClosedQueueCapsAt10AndReopensLIFO() {
    var store = PinBoardStore(maxClosedHistory: 10)
    var ids: [UUID] = []
    for i in 0..<12 {
        let p = store.addPin(backingStore: makePinBacking(), initialOrigin: CGPoint(x: CGFloat(i), y: 0))
        ids.append(p.id)
        store.closePin(id: p.id)
    }

    #expect(store.activePins.isEmpty)
    #expect(store.closedHistoryCount == 10)

    var reopenedIDs: [UUID] = []
    while let reopened = store.reopenLastClosed() {
        reopenedIDs.append(reopened.id)
    }

    #expect(reopenedIDs == Array(ids[2...11].reversed()))
    #expect(reopenedIDs.first == ids[11])
    #expect(reopenedIDs.last == ids[2])
    #expect(store.closedHistoryCount == 0)
    #expect(store.activePins.count == 10)
    #expect(store.reopenLastClosed() == nil)
}

@Test func evictedClosedPinsDeallocateBackingStores() {
    var store = PinBoardStore(maxClosedHistory: 10)
    weak var firstBacking: ImageBackingStore?
    weak var secondBacking: ImageBackingStore?
    weak var keptBacking: ImageBackingStore?

    for i in 0..<12 {
        let backing = makePinBacking()
        if i == 0 { firstBacking = backing }
        if i == 1 { secondBacking = backing }
        if i == 2 { keptBacking = backing }
        let pin = store.addPin(backingStore: backing, initialOrigin: .zero)
        store.closePin(id: pin.id)
    }

    #expect(firstBacking == nil)
    #expect(secondBacking == nil)
    #expect(keptBacking != nil)
}

@Test func extremeZoomOutEnforces16PtFloorWithoutInflatingSmallPins() {
    var store = PinBoardStore()

    // Normal 200x100 logical pin shrinks no smaller than 16x16 pt.
    let normal = store.addPin(backingStore: makePinBacking(width: 400, height: 200, scale: 2.0), initialOrigin: CGPoint(x: 100, y: 100))
    let shrunkNormal = store.adjustZoom(id: normal.id, factor: 0.001, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(shrunkNormal.zoom == PinItem.minZoom)
    #expect(shrunkNormal.lastFrameOnScreen.width == 16.0)
    #expect(shrunkNormal.lastFrameOnScreen.height == 16.0)

    // Tiny 10x10 logical pin (20x20 @ 2x) must NOT inflate to 16x16 pt on zoom-out.
    let tiny = store.addPin(backingStore: makePinBacking(width: 20, height: 20, scale: 2.0), initialOrigin: CGPoint(x: 50, y: 50))
    let shrunkTiny = store.adjustZoom(id: tiny.id, factor: 0.001, anchorGlobalPoint: CGPoint(x: 55, y: 55))!
    #expect(shrunkTiny.zoom == PinItem.minZoom)
    #expect(shrunkTiny.lastFrameOnScreen.width == 10.0)
    #expect(shrunkTiny.lastFrameOnScreen.height == 10.0)
}

@Test func addPinFallsBackToBackingStoreSizeWhenCustomDocumentSizeIsInvalid() {
    var store = PinBoardStore()
    let backing = makePinBacking(width: 400, height: 200, scale: 2.0)

    let zeroDoc = CanvasDocument(baseImageSize: .zero, baseScaleFactor: 2.0)
    let fromZero = store.addPin(backingStore: backing, document: zeroDoc, initialOrigin: CGPoint(x: 10, y: 20))
    #expect(fromZero.baseLogicalSize == CGSize(width: 200, height: 100))
    #expect(fromZero.lastFrameOnScreen == CGRect(x: 10, y: 20, width: 200, height: 100))

    let nanDoc = CanvasDocument(baseImageSize: CGSize(width: CGFloat.nan, height: 100), baseScaleFactor: 2.0)
    let fromNaN = store.addPin(backingStore: backing, document: nanDoc, initialOrigin: CGPoint(x: 5, y: 5))
    #expect(fromNaN.baseLogicalSize == CGSize(width: 200, height: 100))
    #expect(fromNaN.lastFrameOnScreen == CGRect(x: 5, y: 5, width: 200, height: 100))
}

@Test func zoomingCollapsedPinReturnsNilAndLeavesStateUnchanged() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(width: 400, height: 200, scale: 2.0), initialOrigin: CGPoint(x: 100, y: 200))
    let collapsed = store.toggleCollapse(id: item.id)!

    let result = store.adjustZoom(id: item.id, factor: 2.0, anchorGlobalPoint: CGPoint(x: 124, y: 276))
    #expect(result == nil)
    #expect(store.pin(for: item.id)?.zoom == 1.0)
    #expect(store.pin(for: item.id)?.lastFrameOnScreen == collapsed.lastFrameOnScreen)
}

@Test func nonFiniteOrNonPositiveZoomAndOpacityInputsDoNotCorruptState() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(width: 400, height: 200, scale: 2.0), initialOrigin: CGPoint(x: 10, y: 20))
    let originalFrame = item.lastFrameOnScreen

    #expect(store.adjustZoom(id: item.id, factor: 0, anchorGlobalPoint: CGPoint(x: 50, y: 50)) == nil)
    #expect(store.adjustZoom(id: item.id, factor: -1.5, anchorGlobalPoint: CGPoint(x: 50, y: 50)) == nil)
    #expect(store.adjustZoom(id: item.id, factor: .nan, anchorGlobalPoint: CGPoint(x: 50, y: 50)) == nil)
    #expect(store.adjustZoom(id: item.id, factor: .infinity, anchorGlobalPoint: CGPoint(x: 50, y: 50)) == nil)
    #expect(store.adjustZoom(id: item.id, factor: 1.5, anchorGlobalPoint: CGPoint(x: CGFloat.nan, y: 50)) == nil)
    #expect(store.adjustZoom(id: item.id, factor: 1.5, anchorGlobalPoint: CGPoint(x: 50, y: CGFloat.infinity)) == nil)

    #expect(store.adjustOpacity(id: item.id, delta: .nan) == nil)
    #expect(store.adjustOpacity(id: item.id, delta: .infinity) == nil)
    #expect(store.adjustOpacity(id: item.id, delta: -.infinity) == nil)

    let after = store.pin(for: item.id)!
    #expect(after.zoom == 1.0)
    #expect(after.opacity == 1.0)
    #expect(after.lastFrameOnScreen == originalFrame)
}

@Test func closingClickThroughPinResetsClickThroughWhenReopened() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(), initialOrigin: .zero)
    #expect(store.toggleClickThrough(id: item.id)?.isClickThrough == true)

    store.closePin(id: item.id)
    let reopened = store.reopenLastClosed()
    #expect(reopened?.id == item.id)
    #expect(reopened?.isClickThrough == false)
    #expect(store.pin(for: item.id)?.isClickThrough == false)
}

@Test func addPinPopulatesMatchingCanvasDocumentAndUpdateFrameValidatesInput() {
    var store = PinBoardStore()
    let backing = makePinBacking(width: 400, height: 200, scale: 2.0)
    let item = store.addPin(backingStore: backing, initialOrigin: CGPoint(x: 30, y: 40))

    #expect(item.document.baseImageSize == CGSize(width: 400, height: 200))
    #expect(item.document.baseScaleFactor == 2.0)
    #expect(item.baseLogicalSize == CGSize(width: 200, height: 100))

    let moved = store.updateFrame(id: item.id, frame: CGRect(x: 80, y: 90, width: 200, height: 100))
    #expect(moved?.lastFrameOnScreen == CGRect(x: 80, y: 90, width: 200, height: 100))

    #expect(store.updateFrame(id: item.id, frame: CGRect(x: CGFloat.nan, y: 0, width: 200, height: 100)) == nil)
    #expect(store.updateFrame(id: item.id, frame: CGRect(x: 0, y: 0, width: 0, height: 100)) == nil)
    #expect(store.pin(for: item.id)?.lastFrameOnScreen == CGRect(x: 80, y: 90, width: 200, height: 100))
}

@Test func movingCollapsedBadgePreservesNewTopLeftAnchorOnExpand() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(width: 400, height: 200, scale: 2.0), initialOrigin: CGPoint(x: 100, y: 200))

    let collapsed = store.toggleCollapse(id: item.id)!
    #expect(collapsed.lastFrameOnScreen == CGRect(x: 100, y: 252, width: 48, height: 48))

    // Drag collapsed 48x48 badge to a new location (top-left is now x=400, maxY=548).
    let movedBadge = store.updateFrame(id: item.id, frame: CGRect(x: 400, y: 500, width: 48, height: 48))!
    #expect(movedBadge.lastFrameOnScreen == CGRect(x: 400, y: 500, width: 48, height: 48))

    // Expanding anchors top-left at (400, 548) -> origin (400, 448), size (200, 100).
    let expanded = store.toggleCollapse(id: item.id)!
    #expect(expanded.isCollapsed == false)
    #expect(expanded.lastFrameOnScreen == CGRect(x: 400, y: 448, width: 200, height: 100))
}

@Test func pinBaseLogicalSizeAndInitialFrameDeriveFromDocument() {
    var store = PinBoardStore()
    let backing = makePinBacking(width: 400, height: 200, scale: 2.0)
    let customDoc = CanvasDocument(baseImageSize: CGSize(width: 600, height: 300), baseScaleFactor: 2.0)

    let item = store.addPin(backingStore: backing, document: customDoc, initialOrigin: CGPoint(x: 20, y: 30))
    #expect(item.baseLogicalSize == CGSize(width: 300, height: 150))
    #expect(item.lastFrameOnScreen == CGRect(x: 20, y: 30, width: 300, height: 150))
}
