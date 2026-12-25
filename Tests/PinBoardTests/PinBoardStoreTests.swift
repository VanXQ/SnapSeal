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

    let reopenedLatest = store.reopenLastClosed()
    #expect(reopenedLatest?.id == ids[11])
    #expect(store.closedHistoryCount == 9)
    #expect(store.activePins.count == 1)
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
