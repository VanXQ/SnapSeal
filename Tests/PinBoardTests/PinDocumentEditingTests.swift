import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel
@testable import CanvasRender
@testable import PinBoard

private struct RGBA8: Equatable {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let a: UInt8
}

private func makeSolidBacking(
    width: Int = 200,
    height: Int = 120,
    scale: CGFloat = 2.0,
    red: CGFloat = 0.12,
    green: CGFloat = 0.36,
    blue: CGFloat = 0.84,
    alpha: CGFloat = 1.0
) -> ImageBackingStore {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )!
    ctx.setFillColor(red: red, green: green, blue: blue, alpha: alpha)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ImageBackingStore(cgImage: ctx.makeImage()!, scaleFactor: scale)
}

/// Samples a pixel at top-left image pixel coordinates `(x, y)` in sRGB RGBA8.
private func samplePixel(in image: CGImage, x: Int, y: Int) -> RGBA8 {
    let width = image.width
    let height = image.height
    precondition(x >= 0 && x < width && y >= 0 && y < height)

    let bytesPerRow = width * 4
    var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    buffer.withUnsafeMutableBytes { raw in
        let ctx = CGContext(
            data: raw.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    let offset = y * bytesPerRow + x * 4
    return RGBA8(
        r: buffer[offset],
        g: buffer[offset + 1],
        b: buffer[offset + 2],
        a: buffer[offset + 3]
    )
}

@Test func updateDocumentMutatesVectorItemsWithoutFlatteningBackingStore() throws {
    var store = PinBoardStore()
    let backing = makeSolidBacking(width: 200, height: 120, scale: 2.0)
    let originalCenterPixel = samplePixel(in: backing.cgImage, x: 100, y: 60)

    let pin = store.addPin(backingStore: backing, initialOrigin: CGPoint(x: 40, y: 80))
    #expect(pin.document.items.isEmpty)

    let rectAnnotation = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 40, y: 20, width: 120, height: 80), cornerRadius: 0),
        style: AnnotationStyle(strokeColor: .accentRed, lineWidth: 4.0, filled: true)
    )
    var editedDoc = pin.document
    editedDoc.items.append(rectAnnotation)

    let maybeUpdated = store.updateDocument(id: pin.id, document: editedDoc)
    let updated = try #require(maybeUpdated)
    #expect(updated.document.items == [rectAnnotation])
    #expect(updated.backingStore === backing)
    #expect(samplePixel(in: updated.backingStore.cgImage, x: 100, y: 60) == originalCenterPixel)

    // Removing the vector object restores empty items cleanly.
    var clearedDoc = updated.document
    clearedDoc.removeItem(id: rectAnnotation.id)
    let maybeRestored = store.updateDocument(id: pin.id, document: clearedDoc)
    let restored = try #require(maybeRestored)
    #expect(restored.document.items.isEmpty)
    #expect(restored.backingStore === backing)

    // Unknown ID is a safe no-op.
    let unknownUpdate = store.updateDocument(id: UUID(), document: clearedDoc)
    #expect(unknownUpdate == nil)
}

@Test func toggleEditingExpandsCollapsedPinAndDisablesClickThrough() throws {
    var store = PinBoardStore()
    let backing = makeSolidBacking(width: 400, height: 200, scale: 2.0) // 200x100 logical
    let pin = store.addPin(backingStore: backing, initialOrigin: CGPoint(x: 100, y: 200))

    // Collapse pin, then enable click-through.
    let maybeCollapsed = store.toggleCollapse(id: pin.id)
    let collapsed = try #require(maybeCollapsed)
    #expect(collapsed.isCollapsed == true)
    #expect(collapsed.lastFrameOnScreen == CGRect(x: 100, y: 252, width: 48, height: 48))

    let maybeClickThrough = store.toggleClickThrough(id: pin.id)
    let clickThrough = try #require(maybeClickThrough)
    #expect(clickThrough.isClickThrough == true)

    // Entering edit mode expands the pin and disables click-through.
    let maybeEditing = store.toggleEditing(id: pin.id)
    let editing = try #require(maybeEditing)
    #expect(editing.isEditing == true)
    #expect(editing.isCollapsed == false)
    #expect(editing.isClickThrough == false)
    #expect(editing.expandedFrameBeforeCollapse == nil)
    #expect(editing.lastFrameOnScreen == CGRect(x: 100, y: 200, width: 200, height: 100))

    // Toggling again exits edit mode cleanly.
    let maybeExited = store.toggleEditing(id: pin.id)
    let exited = try #require(maybeExited)
    #expect(exited.isEditing == false)
    #expect(exited.isCollapsed == false)
    #expect(exited.isClickThrough == false)

    // Unknown ID returns nil.
    let unknownToggle = store.toggleEditing(id: UUID())
    let unknownSet = store.setEditing(id: UUID(), isEditing: true)
    #expect(unknownToggle == nil)
    #expect(unknownSet == nil)
}

@Test func collapseClickThroughAndCloseNeverProduceImpossibleEditingState() throws {
    var store = PinBoardStore()
    let backing = makeSolidBacking(width: 400, height: 200, scale: 2.0)
    let pin = store.addPin(backingStore: backing, initialOrigin: CGPoint(x: 100, y: 200))

    // Enter edit mode, then collapse -> must exit editing so isEditing && isCollapsed is impossible.
    let entered = store.setEditing(id: pin.id, isEditing: true)
    #expect(entered?.isEditing == true)
    let maybeCollapsed = store.toggleCollapse(id: pin.id)
    let collapsed = try #require(maybeCollapsed)
    #expect(collapsed.isCollapsed == true)
    #expect(collapsed.isEditing == false)

    // Re-enter edit mode, then enable click-through -> must exit editing so isEditing && isClickThrough is impossible.
    let maybeEditingAgain = store.toggleEditing(id: pin.id)
    let editingAgain = try #require(maybeEditingAgain)
    #expect(editingAgain.isEditing == true)
    #expect(editingAgain.isCollapsed == false)

    let maybeClickThrough = store.toggleClickThrough(id: pin.id)
    let clickThrough = try #require(maybeClickThrough)
    #expect(clickThrough.isClickThrough == true)
    #expect(clickThrough.isEditing == false)

    // Re-enter edit mode with an annotation, then close & reopen -> isEditing resets to false while vector items survive.
    let maybeEditingBeforeClose = store.toggleEditing(id: pin.id)
    let editingBeforeClose = try #require(maybeEditingBeforeClose)
    #expect(editingBeforeClose.isEditing == true)
    let badge = AnnotationItem(
        payload: .stepBadge(center: CGPoint(x: 60, y: 60), tail: nil, number: 1),
        style: .defaultAnnotation
    )
    var doc = editingBeforeClose.document
    doc.items.append(badge)
    let maybeDocUpdated = store.updateDocument(id: pin.id, document: doc)
    _ = try #require(maybeDocUpdated)

    let maybeClosed = store.closePin(id: pin.id)
    let closed = try #require(maybeClosed)
    #expect(closed.isEditing == false)
    #expect(closed.document.items == [badge])

    let maybeReopened = store.reopenLastClosed()
    let reopened = try #require(maybeReopened)
    #expect(reopened.id == pin.id)
    #expect(reopened.isEditing == false)
    #expect(reopened.isClickThrough == false)
    #expect(reopened.document.items == [badge])
}

@Test func compositedBackingStoreRendersAnnotationsLosslesslyWithoutFlatteningBasePixels() throws {
    var store = PinBoardStore()
    let backing = makeSolidBacking(
        width: 200,
        height: 120,
        scale: 2.0,
        red: 0.10,
        green: 0.35,
        blue: 0.85,
        alpha: 1.0
    )
    let originalCenter = samplePixel(in: backing.cgImage, x: 100, y: 60)
    #expect(originalCenter.b > 180)
    #expect(originalCenter.r < 50)

    let pin = store.addPin(backingStore: backing, initialOrigin: .zero)

    // Add a solid filled red rectangle covering the center pixel (100, 60).
    let redRect = AnnotationItem(
        payload: .rectangle(rect: CGRect(x: 40, y: 20, width: 120, height: 80), cornerRadius: 0),
        style: AnnotationStyle(strokeColor: .accentRed, lineWidth: 4.0, filled: true)
    )
    var doc = pin.document
    doc.items.append(redRect)
    let maybeAnnotated = store.updateDocument(id: pin.id, document: doc)
    let annotatedPin = try #require(maybeAnnotated)

    // Exported composite must show red at center, while underlying backingStore stays original blue.
    let compositedWithRed = try PinBoardController.compositedBackingStore(for: annotatedPin)
    #expect(compositedWithRed.scaleFactor == backing.scaleFactor)
    #expect(compositedWithRed.cgImage.width == backing.cgImage.width)
    #expect(compositedWithRed.cgImage.height == backing.cgImage.height)

    let compositedCenter = samplePixel(in: compositedWithRed.cgImage, x: 100, y: 60)
    #expect(compositedCenter.r > 200)
    #expect(compositedCenter.b < 90)
    #expect(samplePixel(in: annotatedPin.backingStore.cgImage, x: 100, y: 60) == originalCenter)

    // Deleting the red rectangle and re-compositing restores exact original pixels 100% losslessly.
    var clearedDoc = annotatedPin.document
    clearedDoc.removeItem(id: redRect.id)
    let maybeCleared = store.updateDocument(id: pin.id, document: clearedDoc)
    let clearedPin = try #require(maybeCleared)

    let compositedRestored = try PinBoardController.compositedBackingStore(for: clearedPin)
    let restoredCenter = samplePixel(in: compositedRestored.cgImage, x: 100, y: 60)
    #expect(restoredCenter == originalCenter)
}

@Test func pinItemInitNormalizesImpossibleEditingState() {
    let backing = makeSolidBacking(width: 200, height: 120, scale: 2.0)
    let item = PinItem(
        backingStore: backing,
        isClickThrough: true,
        isCollapsed: true,
        isEditing: true,
        lastFrameOnScreen: CGRect(x: 10, y: 20, width: 100, height: 60),
        expandedFrameBeforeCollapse: CGRect(x: 10, y: 20, width: 100, height: 60)
    )

    #expect(item.isEditing == true)
    #expect(item.isCollapsed == false)
    #expect(item.isClickThrough == false)
    #expect(item.expandedFrameBeforeCollapse == nil)
}
