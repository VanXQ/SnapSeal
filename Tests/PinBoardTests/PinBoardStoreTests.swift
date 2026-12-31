import AppKit
import CoreGraphics
import Darwin
import Foundation
import os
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

    // Extreme lower clamp 0.05 on a pin large enough that 5% stays >= 16 pt on both axes (800x400 logical -> 40x20 pt)
    let largeBacking = makePinBacking(width: 1600, height: 800, scale: 2.0)
    let largeItem = store.addPin(backingStore: largeBacking, initialOrigin: CGPoint(x: 100, y: 100))
    let minZoomed = store.adjustZoom(id: largeItem.id, factor: 0.001, anchorGlobalPoint: CGPoint(x: 500, y: 300))!
    #expect(minZoomed.zoom == PinItem.minZoom)
    #expect(abs(minZoomed.lastFrameOnScreen.width - 40.0) < 1e-6)
    #expect(abs(minZoomed.lastFrameOnScreen.height - 20.0) < 1e-6)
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

@Test func evictedClosedPinsDeallocateBackingStores() throws {
    var store = PinBoardStore(maxClosedHistory: 10)
    weak var firstBacking: ImageBackingStore?
    weak var secondBacking: ImageBackingStore?
    weak var keptBacking: ImageBackingStore?
    weak var latestBacking: ImageBackingStore?

    let annotation = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 10, y: 12, width: 80, height: 40), cornerRadius: 4),
        style: AnnotationStyle(strokeColor: .accentBlue, lineWidth: 3.0, filled: false)
    )

    for i in 0..<12 {
        let backing = makePinBacking(width: 400, height: 200, scale: 2.0)
        if i == 0 { firstBacking = backing }
        if i == 1 { secondBacking = backing }
        if i == 2 { keptBacking = backing }
        if i == 11 { latestBacking = backing }
        var doc = CanvasDocument(baseImageSize: backing.pixelSize, baseScaleFactor: backing.scaleFactor)
        if i == 11 {
            doc.items = [annotation]
        }
        let pin = store.addPin(backingStore: backing, document: doc, initialOrigin: CGPoint(x: CGFloat(i * 10), y: 20))
        store.closePin(id: pin.id)
    }

    // All closed pins (both evicted and the 10 kept compressed entries) immediately release uncompressed backing stores.
    #expect(firstBacking == nil)
    #expect(secondBacking == nil)
    #expect(keptBacking == nil)
    #expect(latestBacking == nil)
    #expect(store.closedHistoryCount == 10)
    #expect(store.closedHistoryBytes > 0)

    // Reopening materializes the compressed PNG with exact dimensions, scale, and unflattened annotations.
    let maybeReopened = store.reopenLastClosed()
    let reopened = try #require(maybeReopened)
    #expect(reopened.backingStore.cgImage.width == 400)
    #expect(reopened.backingStore.cgImage.height == 200)
    #expect(reopened.backingStore.scaleFactor == 2.0)
    #expect(reopened.document.items == [annotation])
    #expect(reopened.lastFrameOnScreen == CGRect(x: 110, y: 20, width: 200, height: 100))
}

@Test func extremeZoomOutEnforces16PtFloorWithoutInflatingSmallPins() {
    var store = PinBoardStore()

    // Normal 200x100 logical pin shrinks proportionally to 32x16 pt (both axes >= 16 pt, 2:1 ratio preserved, zoom == 0.16).
    let normal = store.addPin(backingStore: makePinBacking(width: 400, height: 200, scale: 2.0), initialOrigin: CGPoint(x: 100, y: 100))
    let shrunkNormal = store.adjustZoom(id: normal.id, factor: 0.001, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(abs(shrunkNormal.zoom - 0.16) < 1e-6)
    #expect(abs(shrunkNormal.lastFrameOnScreen.width - 32.0) < 1e-6)
    #expect(abs(shrunkNormal.lastFrameOnScreen.height - 16.0) < 1e-6)

    // Zooming back in immediately grows on the very first step (zero dead-zone).
    let grownBack = store.adjustZoom(id: normal.id, factor: 1.1, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(grownBack.lastFrameOnScreen.width > shrunkNormal.lastFrameOnScreen.width)
    #expect(grownBack.lastFrameOnScreen.height > shrunkNormal.lastFrameOnScreen.height)

    // Tiny 10x10 logical pin (20x20 @ 2x) must NOT inflate to 16x16 pt on zoom-out.
    let tiny = store.addPin(backingStore: makePinBacking(width: 20, height: 20, scale: 2.0), initialOrigin: CGPoint(x: 50, y: 50))
    let shrunkTiny = store.adjustZoom(id: tiny.id, factor: 0.001, anchorGlobalPoint: CGPoint(x: 55, y: 55))!
    #expect(shrunkTiny.zoom == 1.0)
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

@Test func closedPinArchiveStoreEnforcesOwnerOnlyPermissionsAndCrossInstanceLosslessRestore() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealClosedPinArchivePerm-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let sessionA = ClosedPinArchiveStore(directoryURL: tempDir)
    let backing = makePinBacking(width: 320, height: 180, scale: 2.0)

    let items: [AnnotationItem] = [
        AnnotationItem(
            payload: .arrow(start: CGPoint(x: 10, y: 10), control: CGPoint(x: 40, y: 5), end: CGPoint(x: 100, y: 50)),
            style: AnnotationStyle(strokeColor: .accentOrange, lineWidth: 4.0, filled: false)
        ),
        AnnotationItem(
            payload: .stepBadge(center: CGPoint(x: 80, y: 90), tail: CGPoint(x: 110, y: 110), number: 1),
            style: .defaultAnnotation
        ),
        AnnotationItem(
            payload: .redaction(
                rect: CGRect(x: 20, y: 120, width: 120, height: 24),
                style: .smartFill,
                source: .auto(ruleID: "email-address"),
                severity: .medium
            ),
            style: .defaultAnnotation
        )
    ]
    let candidate = RedactionCandidate(
        ruleID: "email-address",
        label: "Email",
        matchedText: "owner@example.com",
        pixelRect: CGRect(x: 20, y: 120, width: 120, height: 24),
        severity: .medium
    )
    let doc = CanvasDocument(
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor,
        items: items,
        selectedItemID: items[0].id,
        redactionCandidates: [candidate]
    )
    let originalPin = PinItem(
        backingStore: backing,
        document: doc,
        zoom: 1.75,
        opacity: 0.72,
        isClickThrough: true,
        isCollapsed: true,
        isEditing: false,
        lastFrameOnScreen: CGRect(x: 120, y: 240, width: 48, height: 48),
        expandedFrameBeforeCollapse: CGRect(x: 120, y: 198, width: 280, height: 157.5)
    )

    let record = try #require(ClosedPinRecord.compress(from: originalPin))
    sessionA.push(record)

    // Verify owner-only 0700 directory and 0600 files.
    let dirAttrs = try FileManager.default.attributesOfItem(atPath: tempDir.path)
    let dirMode = try #require((dirAttrs[.posixPermissions] as? NSNumber)?.intValue)
    #expect((dirMode & 0o777) == 0o700)

    let files = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
    #expect(files.count == 2)
    for fileURL in files {
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileMode = try #require((fileAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((fileMode & 0o777) == 0o600)
    }

    // Fresh instance pointing at same directory (simulating Session 2 after Session 1 idle exit).
    let sessionB = ClosedPinArchiveStore(directoryURL: tempDir)
    #expect(sessionB.count() == 1)
    #expect(sessionB.totalStoredBytes() > 0)

    let popped = try #require(sessionB.popLatest())
    let restored = try #require(popped.materializePinItem())
    #expect(restored.id == originalPin.id)
    #expect(restored.backingStore.cgImage.width == 320)
    #expect(restored.backingStore.cgImage.height == 180)
    #expect(restored.backingStore.scaleFactor == 2.0)
    #expect(restored.document == doc)
    #expect(restored.zoom == 1.75)
    #expect(restored.opacity == 0.72)
    #expect(restored.isCollapsed == true)
    #expect(restored.isClickThrough == false)
    #expect(restored.isEditing == false)
    #expect(restored.lastFrameOnScreen == CGRect(x: 120, y: 240, width: 48, height: 48))
    #expect(restored.expandedFrameBeforeCollapse == CGRect(x: 120, y: 198, width: 280, height: 157.5))
    #expect(sessionB.count() == 0)
    #expect(sessionB.popLatest() == nil)
}

@Test func closedPinArchiveStoreEnforcesMaxEntriesMaxTotalBytesAndClearAll() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealClosedPinArchiveCaps-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // 1. Entry-count cap (10) with LIFO reopen order.
    let countStore = ClosedPinArchiveStore(directoryURL: tempDir, maxEntries: 10, maxTotalBytes: 32 * 1024 * 1024)
    var ids: [UUID] = []
    for i in 0..<12 {
        let pin = PinItem(
            backingStore: makePinBacking(width: 64, height: 64, scale: 2.0),
            lastFrameOnScreen: CGRect(x: CGFloat(i), y: 0, width: 32, height: 32)
        )
        ids.append(pin.id)
        let record = try #require(ClosedPinRecord.compress(from: pin))
        countStore.push(record)
    }

    #expect(countStore.count() == 10)
    var poppedIDs: [UUID] = []
    while let popped = countStore.popLatest() {
        poppedIDs.append(popped.id)
    }
    #expect(poppedIDs == Array(ids[2...11].reversed()))

    // 2. Measure one entry's stored size, then set maxTotalBytes to fit at most 2 entries.
    let samplePin = PinItem(
        backingStore: makePinBacking(width: 64, height: 64, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 32, height: 32)
    )
    let sampleRecord = try #require(ClosedPinRecord.compress(from: samplePin))
    countStore.push(sampleRecord)
    let singleEntryBytes = countStore.totalStoredBytes()
    #expect(singleEntryBytes > 0)
    countStore.clearAll()
    #expect(!FileManager.default.fileExists(atPath: tempDir.path))

    let byteCap = singleEntryBytes * 2 + 64
    let byteCappedStore = ClosedPinArchiveStore(directoryURL: tempDir, maxEntries: 10, maxTotalBytes: byteCap)
    var cappedIDs: [UUID] = []
    for i in 0..<4 {
        let pin = PinItem(
            backingStore: makePinBacking(width: 64, height: 64, scale: 2.0),
            lastFrameOnScreen: CGRect(x: CGFloat(i), y: 0, width: 32, height: 32)
        )
        cappedIDs.append(pin.id)
        byteCappedStore.push(try #require(ClosedPinRecord.compress(from: pin)))
    }

    #expect(byteCappedStore.count() == 2)
    #expect(byteCappedStore.totalStoredBytes() <= byteCap)

    // Oversized single entry (> maxTotalBytes) is dropped without wiping valid entries.
    let oversizedRecord = ClosedPinRecord(
        id: UUID(),
        pngData: Data(repeating: 0xAA, count: byteCap + 1024),
        scaleFactor: 2.0,
        document: CanvasDocument(baseImageSize: CGSize(width: 64, height: 64), baseScaleFactor: 2.0),
        zoom: 1.0,
        opacity: 1.0,
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 32, height: 32),
        expandedFrameBeforeCollapse: nil,
        isCollapsed: false
    )
    byteCappedStore.push(oversizedRecord)
    #expect(byteCappedStore.count() == 2)
    #expect(byteCappedStore.totalStoredBytes() <= byteCap)

    let newest = try #require(byteCappedStore.popLatest())
    let secondNewest = try #require(byteCappedStore.popLatest())
    #expect(newest.id == cappedIDs[3])
    #expect(secondNewest.id == cappedIDs[2])

    // 3. clearAll removes the directory completely.
    byteCappedStore.push(sampleRecord)
    #expect(FileManager.default.fileExists(atPath: tempDir.path))
    byteCappedStore.clearAll()
    #expect(!FileManager.default.fileExists(atPath: tempDir.path))
    #expect(byteCappedStore.count() == 0)
}

@Test func closedPinArchiveStoreAsyncPushDrainsBeforeImmediatePopAndCount() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealClosedPinArchiveAsync-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let archive = ClosedPinArchiveStore(directoryURL: tempDir)
    let pin = PinItem(
        backingStore: makePinBacking(width: 120, height: 80, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 15, y: 25, width: 60, height: 40)
    )

    archive.pushAsync(item: pin)

    // Immediately querying count() and popLatest() drains pending writes with zero race.
    #expect(archive.count() == 1)
    let popped = try #require(archive.popLatest())
    #expect(popped.id == pin.id)
    #expect(archive.count() == 0)
}

@Test func setZoomResetsToActualSizeAroundAnchorAndRejectsInvalidInputs() throws {
    var store = PinBoardStore()
    let backing = makePinBacking(width: 400, height: 200, scale: 2.0) // 200x100 logical
    let item = store.addPin(backingStore: backing, initialOrigin: CGPoint(x: 100, y: 100))
    let anchor = CGPoint(x: 200, y: 150)

    let maybeZoomed = store.adjustZoom(id: item.id, factor: 2.0, anchorGlobalPoint: anchor)
    let zoomed = try #require(maybeZoomed)
    #expect(zoomed.zoom == 2.0)
    #expect(zoomed.lastFrameOnScreen == CGRect(x: 0, y: 50, width: 400, height: 200))

    let maybeReset = store.setZoom(id: item.id, zoom: 1.0, anchorGlobalPoint: anchor)
    let reset = try #require(maybeReset)
    #expect(reset.zoom == 1.0)
    #expect(reset.lastFrameOnScreen == CGRect(x: 100, y: 100, width: 200, height: 100))

    // Rejects invalid target zooms and anchor coordinates without mutating state.
    #expect(store.setZoom(id: item.id, zoom: 0, anchorGlobalPoint: anchor) == nil)
    #expect(store.setZoom(id: item.id, zoom: -1.0, anchorGlobalPoint: anchor) == nil)
    #expect(store.setZoom(id: item.id, zoom: .nan, anchorGlobalPoint: anchor) == nil)
    #expect(store.setZoom(id: item.id, zoom: .infinity, anchorGlobalPoint: anchor) == nil)
    #expect(store.setZoom(id: item.id, zoom: 1.5, anchorGlobalPoint: CGPoint(x: CGFloat.nan, y: 10)) == nil)
    #expect(store.pin(for: item.id)?.zoom == 1.0)

    // Collapsed pins ignore setZoom.
    _ = store.toggleCollapse(id: item.id)
    #expect(store.setZoom(id: item.id, zoom: 2.0, anchorGlobalPoint: anchor) == nil)
}

@Test func magnificationGestureMathMapsPinchSymmetricallyAndRejectsNoise() throws {
    let zoomIn = try #require(PinZoomGestureMath.magnificationZoomFactor(magnification: 0.12))
    let zoomOut = try #require(PinZoomGestureMath.magnificationZoomFactor(magnification: -0.12))
    #expect(zoomIn > 1.0)
    #expect(zoomOut < 1.0)
    #expect(abs(zoomIn * zoomOut - 1.0) < 1e-6)

    // Clamps extreme single-event magnification spikes.
    let clampedUp = try #require(PinZoomGestureMath.magnificationZoomFactor(magnification: 10.0))
    let maxExpected = CGFloat(
        exp(Double(PinZoomGestureMath.maxMagnificationStep) * PinZoomGestureMath.magnificationSensitivity)
    )
    #expect(abs(clampedUp - maxExpected) < 1e-6)

    // Rejects cancelled, near-zero, and non-finite gestures.
    #expect(PinZoomGestureMath.magnificationZoomFactor(magnification: 0.2, isCancelled: true) == nil)
    #expect(PinZoomGestureMath.magnificationZoomFactor(magnification: 0.0) == nil)
    #expect(PinZoomGestureMath.magnificationZoomFactor(magnification: 0.00001) == nil)
    #expect(PinZoomGestureMath.magnificationZoomFactor(magnification: .nan) == nil)
    #expect(PinZoomGestureMath.magnificationZoomFactor(magnification: .infinity) == nil)
}

@Test func scrollGestureMathMapsScrollDirectionForMouseWheelAndTrackpad() throws {
    // Positive scroll delta (scroll up) -> Zoom IN
    #expect(
        PinZoomGestureMath.scrollAction(
            deltaX: 0,
            deltaY: 1.0,
            hasPreciseScrollingDeltas: false,
            shouldIgnoreMomentum: false,
            isOpacityModifierPressed: false
        ) == .zoom(factor: PinZoomGestureMath.discreteZoomStep)
    )

    // Negative scroll delta (scroll down) -> Zoom OUT
    #expect(
        PinZoomGestureMath.scrollAction(
            deltaX: 0,
            deltaY: -1.0,
            hasPreciseScrollingDeltas: false,
            shouldIgnoreMomentum: false,
            isOpacityModifierPressed: false
        ) == .zoom(factor: 1.0 / PinZoomGestureMath.discreteZoomStep)
    )

    // Precise scroll delta > 0 -> Zoom IN (> 1.0), < 0 -> Zoom OUT (< 1.0)
    let preciseUp = try #require(PinZoomGestureMath.scrollAction(
        deltaX: 0,
        deltaY: 10.0,
        hasPreciseScrollingDeltas: true,
        shouldIgnoreMomentum: false,
        isOpacityModifierPressed: false
    ))
    guard case .zoom(let upFactor) = preciseUp else {
        Issue.record("Expected zoom action for positive precise scroll")
        return
    }
    #expect(upFactor > 1.0)

    let preciseDown = try #require(PinZoomGestureMath.scrollAction(
        deltaX: 0,
        deltaY: -10.0,
        hasPreciseScrollingDeltas: true,
        shouldIgnoreMomentum: false,
        isOpacityModifierPressed: false
    ))
    guard case .zoom(let downFactor) = preciseDown else {
        Issue.record("Expected zoom action for negative precise scroll")
        return
    }
    #expect(downFactor < 1.0)
    #expect(abs(upFactor * downFactor - 1.0) < 1e-6)

    // Trackpad momentum phase is ignored so zoom stops cleanly when fingers lift.
    #expect(
        PinZoomGestureMath.scrollAction(
            deltaX: 0,
            deltaY: 10.0,
            hasPreciseScrollingDeltas: true,
            shouldIgnoreMomentum: true,
            isOpacityModifierPressed: false
        ) == nil
    )

    // Shift + vertical wheel converted to horizontal deltaX adjusts opacity consistently.
    #expect(
        PinZoomGestureMath.scrollAction(
            deltaX: 1.0,
            deltaY: 0.0,
            hasPreciseScrollingDeltas: false,
            shouldIgnoreMomentum: false,
            isOpacityModifierPressed: true
        ) == .opacity(delta: PinZoomGestureMath.discreteOpacityStep)
    )

    // Non-finite and negligible deltas are ignored safely.
    #expect(
        PinZoomGestureMath.scrollAction(
            deltaX: 0,
            deltaY: .nan,
            hasPreciseScrollingDeltas: true,
            shouldIgnoreMomentum: false,
            isOpacityModifierPressed: false
        ) == nil
    )
    #expect(
        PinZoomGestureMath.scrollAction(
            deltaX: 0,
            deltaY: 0.005,
            hasPreciseScrollingDeltas: true,
            shouldIgnoreMomentum: false,
            isOpacityModifierPressed: false
        ) == nil
    )
}

@Test func rawGestureCGEventExtractionReadsZoomDeltaAndIgnoresOtherGestures() throws {
    let gestureType = try #require(CGEventType(rawValue: 29))
    let hidTypeField = try #require(CGEventField(rawValue: 110))
    let zoomDeltaField = try #require(CGEventField(rawValue: 113))
    let phaseField = try #require(CGEventField(rawValue: 132))

    let zoomEvent = try #require(CGEvent(source: nil))
    zoomEvent.type = gestureType
    zoomEvent.setIntegerValueField(hidTypeField, value: 8)
    zoomEvent.setDoubleValueField(zoomDeltaField, value: 0.15)
    zoomEvent.setIntegerValueField(phaseField, value: Int64(NSEvent.Phase.changed.rawValue))

    let extracted = try #require(
        PinBoardController.extractRawGestureMagnification(typeRawValue: 29, cgEvent: zoomEvent)
    )
    #expect(abs(extracted.delta - 0.15) < 1e-5)
    #expect(extracted.isCancelled == false)

    // Cancelled phase is flagged cleanly.
    zoomEvent.setIntegerValueField(phaseField, value: Int64(NSEvent.Phase.cancelled.rawValue))
    let cancelled = try #require(
        PinBoardController.extractRawGestureMagnification(typeRawValue: 29, cgEvent: zoomEvent)
    )
    #expect(cancelled.isCancelled == true)

    // Non-zoom HID gesture subtype (e.g. rotation = 5) is ignored.
    zoomEvent.setIntegerValueField(hidTypeField, value: 5)
    #expect(PinBoardController.extractRawGestureMagnification(typeRawValue: 29, cgEvent: zoomEvent) == nil)

    // Non-gesture event type is ignored.
    #expect(PinBoardController.extractRawGestureMagnification(typeRawValue: 22, cgEvent: zoomEvent) == nil)
}

@Test func scrollMomentumFilterSuppressesLongTrackpadCoastsWithoutBlockingSmoothScrollMice() {
    var filter = PinScrollMomentumFilter()

    // Third-party smooth-scroll mouse sending momentumPhase without prior touch phase passes through.
    #expect(
        filter.shouldIgnoreMomentum(
            hasPreciseScrollingDeltas: true,
            hasTouchPhase: false,
            hasMomentumPhase: true,
            momentumEndedOrCancelled: false,
            timestamp: 10.0
        ) == false
    )

    // Real trackpad gesture ends at t=20.0, then coasts for 1.8s (well past 0.75s).
    #expect(
        filter.shouldIgnoreMomentum(
            hasPreciseScrollingDeltas: true,
            hasTouchPhase: true,
            hasMomentumPhase: false,
            momentumEndedOrCancelled: false,
            timestamp: 20.0
        ) == false
    )
    for t in [20.02, 20.25, 20.55, 20.85, 21.15, 21.45, 21.75] {
        #expect(
            filter.shouldIgnoreMomentum(
                hasPreciseScrollingDeltas: true,
                hasTouchPhase: false,
                hasMomentumPhase: true,
                momentumEndedOrCancelled: false,
                timestamp: t
            ) == true
        )
    }
    // Final momentum .ended is also ignored and closes the coast session.
    #expect(
        filter.shouldIgnoreMomentum(
            hasPreciseScrollingDeltas: true,
            hasTouchPhase: false,
            hasMomentumPhase: true,
            momentumEndedOrCancelled: true,
            timestamp: 21.80
        ) == true
    )

    // Subsequent unrelated smooth-scroll mouse event after coast ends passes through.
    #expect(
        filter.shouldIgnoreMomentum(
            hasPreciseScrollingDeltas: true,
            hasTouchPhase: false,
            hasMomentumPhase: true,
            momentumEndedOrCancelled: false,
            timestamp: 25.0
        ) == false
    )
}

@Test func zoomEventDeduplicatorTracksEventKindsIndependentlyAcrossInterleavedEvents() {
    var dedup = ZoomEventDeduplicator()

    // CGEventTap handles magnify at T1=100.0
    #expect(dedup.isDuplicate(kind: .magnify, timestamp: 100.0) == false)
    dedup.recordHandled(kind: .magnify, timestamp: 100.0)

    // Interleaved scrollWheel arrives at T2=100.002 and is handled.
    #expect(dedup.isDuplicate(kind: .scrollWheel, timestamp: 100.002) == false)
    dedup.recordHandled(kind: .scrollWheel, timestamp: 100.002)

    // AppKit delivers the same magnify event at T1=100.0 -> MUST still be recognized as duplicate!
    #expect(dedup.isDuplicate(kind: .magnify, timestamp: 100.0) == true)
    #expect(dedup.isDuplicate(kind: .magnify, timestamp: 100.008) == false)

    // Reset clears all tracked kinds.
    dedup.reset()
    #expect(dedup.isDuplicate(kind: .magnify, timestamp: 100.0) == false)
    #expect(dedup.isDuplicate(kind: .scrollWheel, timestamp: 100.002) == false)
}

@Test func closedPinArchiveStorePersistsAndRetriesFailedDeletionsAcrossPermissionLockedDirectory() throws {
    let fm = FileManager.default
    let parentDir = fm.temporaryDirectory
        .appendingPathComponent("SnapSealArchiveRetryPerm-\(UUID().uuidString)", isDirectory: true)
    let archiveDir = parentDir.appendingPathComponent("archive", isDirectory: true)
    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = archiveDir.withUnsafeFileSystemRepresentation { path in
            path.map { chmod($0, 0o700) } ?? 0
        }
        try? fm.removeItem(at: parentDir)
    }

    let recordedFailures = OSAllocatedUnfairLock<[(url: URL, context: String)]>(initialState: [])
    let recordFailure: ClosedPinArchiveStore.DeletionFailureHandler = { url, context, _ in
        recordedFailures.withLock { $0.append((url, context)) }
    }

    // 1. Push a closed pin, then lock archiveDir to 0500 so reads succeed while unlinks fail with EACCES.
    let store1 = ClosedPinArchiveStore(directoryURL: archiveDir, onDeletionFailure: recordFailure)
    let pin1 = PinItem(
        backingStore: makePinBacking(width: 64, height: 64, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 10, y: 10, width: 32, height: 32)
    )
    store1.push(try #require(ClosedPinRecord.compress(from: pin1)))
    #expect(try fm.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil).count == 2)

    let lockStatus = archiveDir.withUnsafeFileSystemRepresentation { path in
        path.map { chmod($0, 0o500) } ?? -1
    }
    #expect(lockStatus == 0)

    let popped = try #require(store1.popLatest())
    #expect(popped.id == pin1.id)

    let popContexts = recordedFailures.withLock { Set($0.map(\.context)) }
    #expect(popContexts.contains("popPNG"))
    #expect(popContexts.contains("popJSON"))
    #expect(store1.pendingDeletionPaths().count == 2)
    #expect(store1.count() == 0)
    #expect(fm.fileExists(atPath: store1.pendingDeletionsURL.path))

    let manifestAttrs = try fm.attributesOfItem(atPath: store1.pendingDeletionsURL.path)
    let manifestMode = try #require((manifestAttrs[.posixPermissions] as? NSNumber)?.intValue)
    #expect((manifestMode & 0o777) == 0o600)

    // 2. Restart while still 0500: startup retry explicitly records failure and retains pending queue.
    recordedFailures.withLock { $0.removeAll() }
    let storeWhileLocked = ClosedPinArchiveStore(directoryURL: archiveDir, onDeletionFailure: recordFailure)
    let lockedRetryContexts = recordedFailures.withLock { $0.map(\.context) }
    #expect(lockedRetryContexts.count == 2)
    #expect(lockedRetryContexts.allSatisfy { $0 == "retryPendingDelete" })
    #expect(storeWhileLocked.pendingDeletionPaths().count == 2)
    #expect(storeWhileLocked.count() == 0)
    #expect(storeWhileLocked.popLatest() == nil)

    // 3. Restore 0700 permissions and re-initialize: startup drains pending queue with zero residue.
    let unlockStatus = archiveDir.withUnsafeFileSystemRepresentation { path in
        path.map { chmod($0, 0o700) } ?? -1
    }
    #expect(unlockStatus == 0)

    recordedFailures.withLock { $0.removeAll() }
    let storeAfterUnlock = ClosedPinArchiveStore(directoryURL: archiveDir, onDeletionFailure: recordFailure)
    #expect(recordedFailures.withLock { $0.isEmpty })
    #expect(storeAfterUnlock.pendingDeletionPaths().isEmpty)
    #expect(!fm.fileExists(atPath: storeAfterUnlock.pendingDeletionsURL.path))
    #expect(try fm.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil).isEmpty)

    // 4. Repeat with clearAll() while locked at 0500, then verify next startup removes archiveDir completely.
    let pin2 = PinItem(
        backingStore: makePinBacking(width: 64, height: 64, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 20, y: 20, width: 32, height: 32)
    )
    storeAfterUnlock.push(try #require(ClosedPinRecord.compress(from: pin2)))
    #expect(archiveDir.withUnsafeFileSystemRepresentation { $0.map { chmod($0, 0o500) } ?? -1 } == 0)

    storeAfterUnlock.clearAll()
    let clearContexts = recordedFailures.withLock { Set($0.map(\.context)) }
    #expect(clearContexts.contains("clearAll"))
    #expect(storeAfterUnlock.pendingDeletionPaths().count == 1)
    #expect(storeAfterUnlock.count() == 0)
    #expect(fm.fileExists(atPath: storeAfterUnlock.pendingDeletionsURL.path))

    #expect(archiveDir.withUnsafeFileSystemRepresentation { $0.map { chmod($0, 0o700) } ?? -1 } == 0)
    recordedFailures.withLock { $0.removeAll() }
    let storeAfterClearRetry = ClosedPinArchiveStore(directoryURL: archiveDir, onDeletionFailure: recordFailure)
    #expect(recordedFailures.withLock { $0.isEmpty })
    #expect(storeAfterClearRetry.pendingDeletionPaths().isEmpty)
    #expect(!fm.fileExists(atPath: archiveDir.path))
    #expect(!fm.fileExists(atPath: storeAfterClearRetry.pendingDeletionsURL.path))
}

@Test func closedPinArchiveStoreTracksEvictionFailuresIgnoresNoSuchFileAndPrunesOutOfScopeManifestPaths() throws {
    let fm = FileManager.default
    let parentDir = fm.temporaryDirectory
        .appendingPathComponent("SnapSealArchiveInjected-\(UUID().uuidString)", isDirectory: true)
    let archiveDir = parentDir.appendingPathComponent("archive", isDirectory: true)
    let externalDecoy = parentDir.appendingPathComponent("outside-decoy.txt", isDirectory: false)
    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try Data("keep-me".utf8).write(to: externalDecoy)
    defer { try? fm.removeItem(at: parentDir) }

    let pin1 = PinItem(
        backingStore: makePinBacking(width: 48, height: 48, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 24, height: 24)
    )
    let pin2 = PinItem(
        backingStore: makePinBacking(width: 48, height: 48, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 4, y: 4, width: 24, height: 24)
    )
    let pin1ID = pin1.id.uuidString

    let removerMode = OSAllocatedUnfairLock<String>(initialState: "fail-pin1")
    let failures = OSAllocatedUnfairLock<[(url: URL, context: String)]>(initialState: [])

    let injectedRemover: ClosedPinArchiveStore.ItemRemover = { url in
        let mode = removerMode.withLock { $0 }
        if mode == "fail-pin1", url.lastPathComponent.contains(pin1ID) {
            throw POSIXError(.EACCES)
        }
        if mode == "no-such-file" {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)
        }
        try FileManager.default.removeItem(at: url)
    }

    let store = ClosedPinArchiveStore(
        directoryURL: archiveDir,
        maxEntries: 1,
        itemRemover: injectedRemover,
        onDeletionFailure: { url, context, _ in
            failures.withLock { $0.append((url, context)) }
        }
    )

    store.push(try #require(ClosedPinRecord.compress(from: pin1)))
    store.push(try #require(ClosedPinRecord.compress(from: pin2)))

    let evictionContexts = failures.withLock { Set($0.map(\.context)) }
    #expect(evictionContexts == Set(["evictPNG", "evictJSON"]))
    #expect(store.pendingDeletionPaths().count == 2)
    #expect(store.count() == 1)

    // Inject an out-of-scope path into the persisted manifest and verify it is pruned without touching it.
    let existingPending = store.pendingDeletionPaths()
    let tamperedManifest = existingPending + [externalDecoy.path]
    try JSONEncoder().encode(tamperedManifest).write(to: store.pendingDeletionsURL, options: .atomic)

    // Restart with normal removal enabled: pin1 residue is purged, pin2 remains, decoy is untouched.
    failures.withLock { $0.removeAll() }
    let recovered = ClosedPinArchiveStore(
        directoryURL: archiveDir,
        maxEntries: 1,
        onDeletionFailure: { url, context, _ in
            failures.withLock { $0.append((url, context)) }
        }
    )
    #expect(failures.withLock { $0.isEmpty })
    #expect(recovered.pendingDeletionPaths().isEmpty)
    #expect(!fm.fileExists(atPath: recovered.pendingDeletionsURL.path))
    #expect(fm.fileExists(atPath: externalDecoy.path))
    #expect(recovered.count() == 1)

    let remainingFiles = try fm.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil)
    #expect(remainingFiles.count == 2)
    #expect(remainingFiles.allSatisfy { !$0.lastPathComponent.contains(pin1ID) })

    // Verify NSFileNoSuchFileError is ignored silently (not recorded as a deletion failure).
    removerMode.withLock { $0 = "no-such-file" }
    let noSuchFileStore = ClosedPinArchiveStore(
        directoryURL: archiveDir,
        maxEntries: 1,
        itemRemover: injectedRemover,
        onDeletionFailure: { url, context, _ in
            failures.withLock { $0.append((url, context)) }
        }
    )
    let poppedPin2 = try #require(noSuchFileStore.popLatest())
    #expect(poppedPin2.id == pin2.id)
    #expect(failures.withLock { $0.isEmpty })
    #expect(noSuchFileStore.pendingDeletionPaths().isEmpty)
}

@Test func clampedInitialZoomKeepsNormalPinsAtOneAndFitsTallScrollingPinsWithinScreenHeight() {
    let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)

    // Standard screenshot fits inside 80% height -> zoom stays 1.0.
    #expect(
        PinBoardController.clampedInitialZoom(
            forLogicalSize: CGSize(width: 600, height: 500),
            screenVisibleFrame: screen
        ) == 1.0
    )

    // Tall 800 x 6000 pt scrolling capture clamps so displayed height <= 80% of 875 (700 pt).
    let tallZoom = PinBoardController.clampedInitialZoom(
        forLogicalSize: CGSize(width: 800, height: 6000),
        screenVisibleFrame: screen
    )
    #expect(tallZoom >= PinItem.minZoom && tallZoom < 1.0)
    #expect(abs(6000 * tallZoom - 700.0) < 1e-6)
}

@Test func closedPinArchiveStoreCrossInstanceFlockPreventsSidecarLossAndCorruptionUnderConcurrency() throws {
    let fm = FileManager.default
    let parentDir = fm.temporaryDirectory
        .appendingPathComponent("SnapSealArchiveFlockConcurrency-\(UUID().uuidString)", isDirectory: true)
    let archiveDir = parentDir.appendingPathComponent("archive", isDirectory: true)
    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: parentDir) }

    let blockRemovals = OSAllocatedUnfairLock<Bool>(initialState: true)
    let protectedIDs = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    let sharedRemover: ClosedPinArchiveStore.ItemRemover = { url in
        let shouldBlock = blockRemovals.withLock { $0 }
        if shouldBlock {
            let name = url.lastPathComponent
            let isProtected = protectedIDs.withLock { ids in
                ids.contains { name.contains($0) }
            }
            if isProtected {
                throw POSIXError(.EACCES)
            }
        }
        try FileManager.default.removeItem(at: url)
    }

    let storeA = ClosedPinArchiveStore(
        directoryURL: archiveDir,
        maxEntries: 1,
        itemRemover: sharedRemover
    )
    let storeB = ClosedPinArchiveStore(
        directoryURL: archiveDir,
        maxEntries: 1,
        itemRemover: sharedRemover
    )

    #expect(storeA.pendingDeletionsURL == storeB.pendingDeletionsURL)
    #expect(storeA.pendingDeletionsLockURL == storeB.pendingDeletionsLockURL)
    #expect(fm.fileExists(atPath: storeA.pendingDeletionsLockURL.path))
    let lockAttrs = try fm.attributesOfItem(atPath: storeA.pendingDeletionsLockURL.path)
    let lockMode = try #require((lockAttrs[.posixPermissions] as? NSNumber)?.intValue)
    #expect((lockMode & 0o777) == 0o600)

    // Pre-build 10 compressed records per instance whose deletions fail while `blockRemovals == true`.
    let perInstanceCount = 10
    var recordsA: [ClosedPinRecord] = []
    var recordsB: [ClosedPinRecord] = []
    for i in 0..<perInstanceCount {
        let pinA = PinItem(
            backingStore: makePinBacking(width: 32, height: 32, scale: 2.0),
            lastFrameOnScreen: CGRect(x: CGFloat(i), y: 0, width: 16, height: 16)
        )
        let pinB = PinItem(
            backingStore: makePinBacking(width: 32, height: 32, scale: 2.0),
            lastFrameOnScreen: CGRect(x: 100 + CGFloat(i), y: 0, width: 16, height: 16)
        )
        protectedIDs.withLock {
            $0.insert(pinA.id.uuidString)
            $0.insert(pinB.id.uuidString)
        }
        recordsA.append(try #require(ClosedPinRecord.compress(from: pinA)))
        recordsB.append(try #require(ClosedPinRecord.compress(from: pinB)))
    }

    let finalSurvivorRecord = try #require(
        ClosedPinRecord.compress(
            from: PinItem(
                backingStore: makePinBacking(width: 32, height: 32, scale: 2.0),
                lastFrameOnScreen: CGRect(x: 200, y: 0, width: 16, height: 16)
            )
        )
    )

    let workerA = DispatchQueue(label: "com.snapseal.test.flock.a")
    let workerB = DispatchQueue(label: "com.snapseal.test.flock.b")
    let workerReader = DispatchQueue(label: "com.snapseal.test.flock.reader")
    let group = DispatchGroup()
    let readErrorCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let jsonCorruptCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    let successfulManifestReads = OSAllocatedUnfairLock<Int>(initialState: 0)
    let inFlightManifestReads = OSAllocatedUnfairLock<Int>(initialState: 0)
    let writesFinished = OSAllocatedUnfairLock<Bool>(initialState: false)
    let stopReader = OSAllocatedUnfairLock<Bool>(initialState: false)
    let manifestURL = storeA.pendingDeletionsURL

    // Synchronization barriers ensure workerA, workerB, and concurrent reader/retry truly interleave,
    // and guarantee at least one valid manifest read occurs DURING active concurrent writes.
    let readyGroup = DispatchGroup()
    let startSignalA = DispatchSemaphore(value: 0)
    let startSignalB = DispatchSemaphore(value: 0)
    let startSignalReader = DispatchSemaphore(value: 0)
    let observedInFlightRead = DispatchSemaphore(value: 0)
    let signaledInFlightRead = OSAllocatedUnfairLock<Bool>(initialState: false)

    readyGroup.enter()
    group.enter()
    workerReader.async {
        defer { group.leave() }
        readyGroup.leave()
        startSignalReader.wait()
        while !stopReader.withLock({ $0 }) {
            do {
                let data = try Data(contentsOf: manifestURL)
                do {
                    _ = try JSONDecoder().decode([String].self, from: data)
                    successfulManifestReads.withLock { $0 += 1 }
                    if !writesFinished.withLock({ $0 }) {
                        inFlightManifestReads.withLock { $0 += 1 }
                        let shouldSignal = signaledInFlightRead.withLock { already -> Bool in
                            guard !already else { return false }
                            already = true
                            return true
                        }
                        if shouldSignal {
                            observedInFlightRead.signal()
                        }
                    }
                } catch {
                    jsonCorruptCount.withLock { $0 += 1 }
                }
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                // Manifest has not been created yet before the first failed eviction.
            } catch let error as POSIXError where error.code == .ENOENT {
                // Manifest absent prior to first failed eviction.
            } catch {
                readErrorCount.withLock { $0 += 1 }
            }
            _ = storeA.retryPendingDeletions()
        }
    }

    let batchRecordsA = recordsA
    let batchRecordsB = recordsB
    let batchGroup = DispatchGroup()
    readyGroup.enter()
    batchGroup.enter()
    workerA.async {
        defer { batchGroup.leave() }
        readyGroup.leave()
        startSignalA.wait()
        for (index, record) in batchRecordsA.enumerated() {
            storeA.push(record)
            // After triggering the first eviction, synchronize with the concurrent reader so
            // at least one valid manifest read deterministically happens while writes are in flight.
            if index == 1 {
                _ = observedInFlightRead.wait(timeout: .now() + 2.0)
            }
        }
    }

    readyGroup.enter()
    batchGroup.enter()
    workerB.async {
        defer { batchGroup.leave() }
        readyGroup.leave()
        startSignalB.wait()
        for record in batchRecordsB {
            storeB.push(record)
        }
    }

    // Release all three workers simultaneously to maximize lock contention and interleaving.
    readyGroup.wait()
    startSignalReader.signal()
    startSignalA.signal()
    startSignalB.signal()

    batchGroup.wait()
    // Push one unprotected final record so all 20 protected records from both instances have been evicted.
    storeA.push(finalSurvivorRecord)
    writesFinished.withLock { $0 = true }
    stopReader.withLock { $0 = true }
    group.wait()

    // Zero read errors, zero torn/corrupt JSON decodes, and verified concurrent manifest sampling > 0 during active writes.
    #expect(readErrorCount.withLock { $0 } == 0)
    #expect(jsonCorruptCount.withLock { $0 } == 0)
    #expect(successfulManifestReads.withLock { $0 } > 0)
    #expect(inFlightManifestReads.withLock { $0 } > 0)

    // All 20 protected records (2 files each = 40 paths) MUST be tracked in the shared sidecar with zero loss.
    let expectedProtectedCount = perInstanceCount * 2 * 2
    let pendingFromA = Set(storeA.pendingDeletionPaths())
    let pendingFromB = Set(storeB.pendingDeletionPaths())
    #expect(pendingFromA == pendingFromB)
    #expect(pendingFromA.count == expectedProtectedCount)

    let persistedData = try Data(contentsOf: manifestURL)
    let persistedPaths = try JSONDecoder().decode([String].self, from: persistedData)
    #expect(Set(persistedPaths) == pendingFromA)

    let allProtectedIDs = protectedIDs.withLock { $0 }
    for id in allProtectedIDs {
        let matches = pendingFromA.filter { $0.contains(id) }
        #expect(matches.count == 2, "Expected both PNG and JSON tracked for evicted pin \(id)")
    }

    // Unblock deletions and verify cross-instance drain clears all 40 residue files and removes the manifest.
    blockRemovals.withLock { $0 = false }
    let remaining = storeB.retryPendingDeletions()
    #expect(remaining == 0)
    #expect(storeA.pendingDeletionPaths().isEmpty)
    #expect(!fm.fileExists(atPath: manifestURL.path))

    let remainingArchiveFiles = try fm.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil)
    #expect(remainingArchiveFiles.count == 2)
    #expect(remainingArchiveFiles.allSatisfy { $0.lastPathComponent.contains(finalSurvivorRecord.id.uuidString) })
}

@Test func closedPinArchiveStoreLockFailureIsFailClosedCorruptManifestPreservedAndPopValidatesBeforeDelete() throws {
    let fm = FileManager.default
    let rootDir = fm.temporaryDirectory
        .appendingPathComponent("SnapSealArchiveFailClosed-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: rootDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        // Restore writable permissions on any locked subdirs before cleanup.
        let subdirs = (try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil)) ?? []
        for sub in subdirs {
            _ = sub.withUnsafeFileSystemRepresentation { path in
                path.map { chmod($0, 0o700) } ?? 0
            }
        }
        try? fm.removeItem(at: rootDir)
    }

    let samplePin = PinItem(
        backingStore: makePinBacking(width: 48, height: 48, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 0, y: 0, width: 24, height: 24)
    )
    let sampleRecord = try #require(ClosedPinRecord.compress(from: samplePin))

    // 1. Symlink at lock file path -> `O_NOFOLLOW` fails closed, decoy untouched, `body` NEVER runs!
    let symlinkParent = rootDir.appendingPathComponent("symlink-case", isDirectory: true)
    let symlinkArchive = symlinkParent.appendingPathComponent("archive", isDirectory: true)
    let decoyTarget = rootDir.appendingPathComponent("decoy-target.txt", isDirectory: false)
    try fm.createDirectory(at: symlinkParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let decoyBytes = Data("do-not-touch".utf8)
    try decoyBytes.write(to: decoyTarget)
    let symlinkLockURL = ClosedPinArchiveStore.defaultPendingDeletionsLockURL(
        for: ClosedPinArchiveStore.defaultPendingDeletionsURL(for: symlinkArchive)
    )
    try fm.createSymbolicLink(at: symlinkLockURL, withDestinationURL: decoyTarget)

    let symlinkFailures = OSAllocatedUnfairLock<[String]>(initialState: [])
    let symlinkStore = ClosedPinArchiveStore(
        directoryURL: symlinkArchive,
        onDeletionFailure: { _, context, _ in
            symlinkFailures.withLock { $0.append(context) }
        }
    )
    symlinkStore.push(sampleRecord)
    #expect(symlinkStore.popLatest() == nil)
    symlinkStore.clearAll()
    #expect(symlinkFailures.withLock { $0.contains("openPendingDeletionsLock") })
    #expect(!fm.fileExists(atPath: symlinkArchive.path))
    #expect(try Data(contentsOf: decoyTarget) == decoyBytes)

    // 2. Unwritable parent directory (0500) -> lock open fails closed, `body` NEVER runs!
    let readOnlyParent = rootDir.appendingPathComponent("ro-parent", isDirectory: true)
    let readOnlyArchive = readOnlyParent.appendingPathComponent("archive", isDirectory: true)
    try fm.createDirectory(at: readOnlyParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    #expect(readOnlyParent.withUnsafeFileSystemRepresentation { $0.map { chmod($0, 0o500) } ?? -1 } == 0)

    let roFailures = OSAllocatedUnfairLock<[String]>(initialState: [])
    let roStore = ClosedPinArchiveStore(
        directoryURL: readOnlyArchive,
        onDeletionFailure: { _, context, _ in
            roFailures.withLock { $0.append(context) }
        }
    )
    roStore.push(sampleRecord)
    #expect(roFailures.withLock { $0.contains("openPendingDeletionsLock") })
    #expect(!fm.fileExists(atPath: readOnlyArchive.path))
    #expect(readOnlyParent.withUnsafeFileSystemRepresentation { $0.map { chmod($0, 0o700) } ?? -1 } == 0)

    // 3. Corrupt `.pending-deletes.json` MUST preserve raw on-disk bytes across retry, new delete failure, and clearAll.
    let corruptParent = rootDir.appendingPathComponent("corrupt-manifest", isDirectory: true)
    let corruptArchive = corruptParent.appendingPathComponent("archive", isDirectory: true)
    try fm.createDirectory(at: corruptParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let failAllDeletes = OSAllocatedUnfairLock<Bool>(initialState: false)
    let corruptFailures = OSAllocatedUnfairLock<[String]>(initialState: [])
    let corruptStore = ClosedPinArchiveStore(
        directoryURL: corruptArchive,
        itemRemover: { url in
            if failAllDeletes.withLock({ $0 }) {
                throw POSIXError(.EACCES)
            }
            try FileManager.default.removeItem(at: url)
        },
        onDeletionFailure: { _, context, _ in
            corruptFailures.withLock { $0.append(context) }
        }
    )
    corruptStore.push(sampleRecord)

    let corruptBytes = Data("{corrupt-pending-deletes-raw-bytes".utf8)
    try corruptBytes.write(to: corruptStore.pendingDeletionsURL, options: .atomic)

    // Trigger retry, a new deletion failure on popLatest, and clearAll while manifest is corrupt.
    failAllDeletes.withLock { $0 = true }
    _ = corruptStore.retryPendingDeletions()
    _ = corruptStore.popLatest()
    corruptStore.clearAll()

    let observedCorruptContexts = corruptFailures.withLock { Set($0) }
    #expect(observedCorruptContexts.contains("decodePendingDeletionsManifest"))
    #expect(observedCorruptContexts.contains("popPNG"))
    #expect(fm.fileExists(atPath: corruptStore.pendingDeletionsURL.path))
    #expect(try Data(contentsOf: corruptStore.pendingDeletionsURL) == corruptBytes)

    // 4. `popLatest` MUST validate read & decode BEFORE deleting on-disk PNG/JSON.
    let badEntryParent = rootDir.appendingPathComponent("bad-entry", isDirectory: true)
    let badEntryArchive = badEntryParent.appendingPathComponent("archive", isDirectory: true)
    try fm.createDirectory(at: badEntryParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let badEntryFailures = OSAllocatedUnfairLock<[String]>(initialState: [])
    let badEntryStore = ClosedPinArchiveStore(
        directoryURL: badEntryArchive,
        onDeletionFailure: { _, context, _ in
            badEntryFailures.withLock { $0.append(context) }
        }
    )
    badEntryStore.push(sampleRecord)
    let archiveFilesBefore = try fm.contentsOfDirectory(at: badEntryArchive, includingPropertiesForKeys: nil)
    let jsonFile = try #require(archiveFilesBefore.first { $0.pathExtension == "json" })
    let pngFile = try #require(archiveFilesBefore.first { $0.pathExtension == "png" })
    try Data("not-valid-metadata-json".utf8).write(to: jsonFile, options: .atomic)

    #expect(badEntryStore.popLatest() == nil)
    #expect(badEntryFailures.withLock { $0.contains("popDecodeJSON") })
    #expect(fm.fileExists(atPath: pngFile.path))
    #expect(fm.fileExists(atPath: jsonFile.path))

    // 5. `popLatest` MUST decode and validate PNG via ImageIO BEFORE deleting PNG/JSON:
    //    both truncated PNG bytes AND non-empty bogus bytes with valid JSON MUST preserve both files byte-for-byte.
    let badPNGParent = rootDir.appendingPathComponent("bad-png-entry", isDirectory: true)
    let badPNGArchive = badPNGParent.appendingPathComponent("archive", isDirectory: true)
    try fm.createDirectory(at: badPNGParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let badPNGFailures = OSAllocatedUnfairLock<[String]>(initialState: [])
    let badPNGStore = ClosedPinArchiveStore(
        directoryURL: badPNGArchive,
        onDeletionFailure: { _, context, _ in
            badPNGFailures.withLock { $0.append(context) }
        }
    )
    badPNGStore.push(sampleRecord)
    let badPNGFiles = try fm.contentsOfDirectory(at: badPNGArchive, includingPropertiesForKeys: nil)
    let validJSONFile = try #require(badPNGFiles.first { $0.pathExtension == "json" })
    let targetPNGFile = try #require(badPNGFiles.first { $0.pathExtension == "png" })
    let originalJSONBytes = try Data(contentsOf: validJSONFile)
    let originalPNGBytes = try Data(contentsOf: targetPNGFile)

    // 5a. Truncated real PNG + valid JSON -> rejected via ImageIO, both files preserved byte-for-byte.
    let truncatedPNGBytes = Data(originalPNGBytes.prefix(max(16, originalPNGBytes.count / 2)))
    try truncatedPNGBytes.write(to: targetPNGFile, options: .atomic)
    #expect(badPNGStore.popLatest() == nil)
    #expect(badPNGFailures.withLock { $0.contains("popInvalidPNG") })
    #expect(try Data(contentsOf: targetPNGFile) == truncatedPNGBytes)
    #expect(try Data(contentsOf: validJSONFile) == originalJSONBytes)

    // 5b. Non-empty non-PNG bytes + valid JSON -> rejected via ImageIO, both files preserved byte-for-byte.
    badPNGFailures.withLock { $0.removeAll() }
    let bogusPNGBytes = Data("not-a-valid-png-payload-12345".utf8)
    try bogusPNGBytes.write(to: targetPNGFile, options: .atomic)
    #expect(badPNGStore.popLatest() == nil)
    #expect(badPNGFailures.withLock { $0.contains("popInvalidPNG") })
    #expect(try Data(contentsOf: targetPNGFile) == bogusPNGBytes)
    #expect(try Data(contentsOf: validJSONFile) == originalJSONBytes)
}
