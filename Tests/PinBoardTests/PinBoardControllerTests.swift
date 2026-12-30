import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import CanvasModel
@testable import PinBoard

private func makeTestImage(
    width: Int = 320,
    height: Int = 180,
    scale: CGFloat = 2.0
) -> ImageBackingStore {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ImageBackingStore(cgImage: ctx.makeImage()!, scaleFactor: scale)
}

@MainActor
@Test func encodePNGProducesValidPNGWithExactDimensionsAndRetinaDPI() throws {
    let backing = makeTestImage(width: 320, height: 180, scale: 2.0)
    let pngData = try #require(PinBoardController.encodePNG(backing.cgImage, scaleFactor: 2.0))
    #expect(!pngData.isEmpty)

    // Verify PNG magic signature.
    let expectedSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    #expect(Array(pngData.prefix(8)) == expectedSignature)

    let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
    let decodedImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decodedImage.width == 320)
    #expect(decodedImage.height == 180)

    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    let dpiWidth = try #require((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue)
    let dpiHeight = try #require((properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue)
    #expect(abs(dpiWidth - 144.0) < 0.1)
    #expect(abs(dpiHeight - 144.0) < 0.1)
}

@MainActor
@Test func pasteboardImageRoundTripPreservesDimensionsAndRetinaScale() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let original = makeTestImage(width: 400, height: 240, scale: 2.0)
    PinBoardController.copyImageToPasteboard(original, pasteboard: pasteboard)

    let extracted = try #require(PinBoardController.extractImageBacking(from: pasteboard))
    #expect(extracted.cgImage.width == 400)
    #expect(extracted.cgImage.height == 240)
    #expect(extracted.scaleFactor == 2.0)
    #expect(extracted.logicalSize == CGSize(width: 200, height: 120))
}

@MainActor
@Test func pasteboardTextDoesNotExtractAsImageAndRendersViaRenderer() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    pasteboard.clearContents()
    pasteboard.setString("#3366FF", forType: .string)

    #expect(PinBoardController.extractImageBacking(from: pasteboard) == nil)
    let text = try #require(pasteboard.string(forType: .string))
    #expect(text == "#3366FF")

    let rendered = try #require(ClipboardContentRenderer.renderTextOrColorCard(text, darkMode: false))
    #expect(rendered.scaleFactor == ClipboardContentRenderer.retinaScale)
    #expect(rendered.cgImage.width > 0)
    #expect(rendered.cgImage.height > 0)
}

@MainActor
@Test func saveImageToDesktopPNGWritesUniqueTimestampedFilesWithoutOverwriting() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealPinBoardTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone.current
    let fixedDate = try #require(calendar.date(from: DateComponents(
        year: 2026,
        month: 12,
        day: 25,
        hour: 14,
        minute: 30,
        second: 45
    )))

    let firstBacking = makeTestImage(width: 200, height: 120, scale: 2.0)
    let secondBacking = makeTestImage(width: 300, height: 160, scale: 2.0)
    let thirdBacking = makeTestImage(width: 100, height: 100, scale: 1.0)

    let firstURL = try #require(PinBoardController.saveImageToDesktopPNG(
        firstBacking,
        directory: tempDir,
        date: fixedDate
    ))
    let secondURL = try #require(PinBoardController.saveImageToDesktopPNG(
        secondBacking,
        directory: tempDir,
        date: fixedDate
    ))
    let thirdURL = try #require(PinBoardController.saveImageToDesktopPNG(
        thirdBacking,
        directory: tempDir,
        date: fixedDate
    ))

    #expect(firstURL.lastPathComponent == "SnapSeal_20261225_143045.png")
    #expect(secondURL.lastPathComponent == "SnapSeal_20261225_143045-2.png")
    #expect(thirdURL.lastPathComponent == "SnapSeal_20261225_143045-3.png")

    // Verify first file was not overwritten by second save.
    let firstData = try Data(contentsOf: firstURL)
    let firstSource = try #require(CGImageSourceCreateWithData(firstData as CFData, nil))
    let firstDecoded = try #require(CGImageSourceCreateImageAtIndex(firstSource, 0, nil))
    #expect(firstDecoded.width == 200)
    #expect(firstDecoded.height == 120)

    let secondData = try Data(contentsOf: secondURL)
    let secondSource = try #require(CGImageSourceCreateWithData(secondData as CFData, nil))
    let secondDecoded = try #require(CGImageSourceCreateImageAtIndex(secondSource, 0, nil))
    #expect(secondDecoded.width == 300)
    #expect(secondDecoded.height == 160)
}

@MainActor
@Test func pasteboardTIFFExtractionDerivesRetinaScaleFactor() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let backing = makeTestImage(width: 240, height: 120, scale: 2.0)
    let rep = NSBitmapImageRep(cgImage: backing.cgImage)
    rep.size = CGSize(width: 120, height: 60) // 2x logical size
    let tiffData = try #require(rep.tiffRepresentation)

    pasteboard.clearContents()
    pasteboard.setData(tiffData, forType: .tiff)

    let extracted = try #require(PinBoardController.extractImageBacking(from: pasteboard))
    #expect(extracted.cgImage.width == 240)
    #expect(extracted.cgImage.height == 120)
    #expect(extracted.scaleFactor == 2.0)
    #expect(extracted.logicalSize == CGSize(width: 120, height: 60))
}

@MainActor
@Test func pinFromEmptyOrWhitespacePasteboardReturnsFalseHeadlessly() {
    let controller = PinBoardController()
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    pasteboard.clearContents()
    #expect(controller.pinFromPasteboard(pasteboard) == false)
    #expect(controller.activePinCount == 0)

    pasteboard.clearContents()
    pasteboard.setString("   \n\t  ", forType: .string)
    #expect(controller.pinFromPasteboard(pasteboard) == false)
    #expect(controller.activePinCount == 0)
    #expect(controller.canReopenClosedPin == false)
    #expect(controller.clickThroughPinCount == 0)
}

@MainActor
@Test func makeUniqueScreenshotURLSkipsExistingCollisions() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealUniqueNameTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone.current
    let fixedDate = try #require(calendar.date(from: DateComponents(
        year: 2026,
        month: 1,
        day: 9,
        hour: 8,
        minute: 5,
        second: 3
    )))

    let first = PinBoardController.makeUniqueScreenshotURL(in: tempDir, date: fixedDate)
    #expect(first.lastPathComponent == "SnapSeal_20260109_080503.png")

    FileManager.default.createFile(atPath: first.path, contents: Data())
    let second = PinBoardController.makeUniqueScreenshotURL(in: tempDir, date: fixedDate)
    #expect(second.lastPathComponent == "SnapSeal_20260109_080503-2.png")

    FileManager.default.createFile(atPath: second.path, contents: Data())
    let third = PinBoardController.makeUniqueScreenshotURL(in: tempDir, date: fixedDate)
    #expect(third.lastPathComponent == "SnapSeal_20260109_080503-3.png")
}

@MainActor
@Test func encodePNGHandles1x3xAndInvalidScaleFactorsSafely() throws {
    let backing = makeTestImage(width: 120, height: 80, scale: 1.0)

    let cases: [(scale: CGFloat, expectedDPI: Double)] = [
        (1.0, 72.0),
        (3.0, 216.0),
        (0.0, 72.0),
        (-2.5, 72.0),
        (.nan, 72.0),
        (.infinity, 72.0)
    ]

    for testCase in cases {
        let pngData = try #require(PinBoardController.encodePNG(backing.cgImage, scaleFactor: testCase.scale))
        let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let dpiWidth = try #require((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue)
        let dpiHeight = try #require((properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue)
        #expect(abs(dpiWidth - testCase.expectedDPI) < 0.2)
        #expect(abs(dpiHeight - testCase.expectedDPI) < 0.2)
    }
}

@MainActor
@Test func corruptPNGPasteboardDataFallsBackToValidTIFF() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let backing = makeTestImage(width: 200, height: 100, scale: 2.0)
    let rep = NSBitmapImageRep(cgImage: backing.cgImage)
    rep.size = CGSize(width: 100, height: 50)
    let tiffData = try #require(rep.tiffRepresentation)

    pasteboard.clearContents()
    pasteboard.declareTypes([.png, .tiff], owner: nil)
    pasteboard.setData(Data([0x00, 0x01, 0x02, 0x03]), forType: .png)
    pasteboard.setData(tiffData, forType: .tiff)

    let extracted = try #require(PinBoardController.extractImageBacking(from: pasteboard))
    #expect(extracted.cgImage.width == 200)
    #expect(extracted.cgImage.height == 100)
    #expect(extracted.scaleFactor == 2.0)
}

@MainActor
@Test func saveImageToDesktopPNGReturnsNilWhenDestinationIsRegularFile() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealFileCollisionTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let regularFileURL = tempDir.appendingPathComponent("not-a-directory.txt", isDirectory: false)
    let sentinel = Data("keep-me".utf8)
    try sentinel.write(to: regularFileURL)

    let backing = makeTestImage(width: 64, height: 64, scale: 2.0)
    let result = PinBoardController.saveImageToDesktopPNG(backing, directory: regularFileURL)
    #expect(result == nil)
    #expect(try Data(contentsOf: regularFileURL) == sentinel)
}

@MainActor
@Test func copyImageToPasteboardReplacesPreviousContentWithRetinaPNG() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    pasteboard.clearContents()
    pasteboard.setString("old text", forType: .string)

    let backing = makeTestImage(width: 180, height: 90, scale: 3.0)
    PinBoardController.copyImageToPasteboard(backing, pasteboard: pasteboard)

    #expect(pasteboard.string(forType: .string) == nil)
    let pngData = try #require(pasteboard.data(forType: .png))
    #expect(!pngData.isEmpty)

    let extracted = try #require(PinBoardController.extractImageBacking(from: pasteboard))
    #expect(extracted.cgImage.width == 180)
    #expect(extracted.cgImage.height == 90)
    #expect(extracted.scaleFactor == 3.0)
}

@MainActor
@Test func encodeUncompressedTIFFProducesValidRetinaTIFF() throws {
    let backing = makeTestImage(width: 260, height: 140, scale: 2.0)
    let tiffData = try #require(PinBoardController.encodeUncompressedTIFF(backing.cgImage, scaleFactor: 2.0))
    #expect(!tiffData.isEmpty)

    let source = try #require(CGImageSourceCreateWithData(tiffData as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width == 260)
    #expect(decoded.height == 140)

    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    let dpiWidth = try #require((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue)
    let dpiHeight = try #require((properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue)
    #expect(abs(dpiWidth - 144.0) < 0.2)
    #expect(abs(dpiHeight - 144.0) < 0.2)

    let tiffDict = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
    let compression = try #require((tiffDict[kCGImagePropertyTIFFCompression] as? NSNumber)?.intValue)
    #expect(compression == 1)
}

@MainActor
@Test func deferredPasteboardDeliversRetinaPNGAndTIFFAndFlushesCleanly() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
        PinBoardController.pasteboardPromiseController.cancelPending(for: pasteboard)
        pasteboard.releaseGlobally()
    }

    let original = makeTestImage(width: 360, height: 200, scale: 2.0)
    PinBoardController.copyImageToPasteboardDeferred(original, pasteboard: pasteboard)
    #expect(PinBoardController.pasteboardPromiseController.hasPendingEntry(for: pasteboard) == true)

    // Reading TIFF delivers valid Retina TIFF immediately via provider.
    let tiffData = try #require(pasteboard.data(forType: .tiff))
    let tiffSource = try #require(CGImageSourceCreateWithData(tiffData as CFData, nil))
    let tiffImage = try #require(CGImageSourceCreateImageAtIndex(tiffSource, 0, nil))
    #expect(tiffImage.width == 360)
    #expect(tiffImage.height == 200)

    // Reading PNG resolves the background-pre-encoded Retina PNG seamlessly.
    let pngData = try #require(pasteboard.data(forType: .png))
    let expectedSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    #expect(Array(pngData.prefix(8)) == expectedSignature)

    let extracted = try #require(PinBoardController.extractImageBacking(from: pasteboard))
    #expect(extracted.cgImage.width == 360)
    #expect(extracted.cgImage.height == 200)
    #expect(extracted.scaleFactor == 2.0)

    // Register a second deferred copy and verify flushPendingPasteboardIfNeeded materializes concrete PNG.
    let second = makeTestImage(width: 240, height: 120, scale: 3.0)
    PinBoardController.copyImageToPasteboardDeferred(second, pasteboard: pasteboard)
    #expect(PinBoardController.pasteboardPromiseController.hasPendingEntry(for: pasteboard) == true)

    PinBoardController.flushPendingPasteboardIfNeeded(pasteboard: pasteboard)
    #expect(PinBoardController.pasteboardPromiseController.hasPendingEntry(for: pasteboard) == false)

    let flushedExtracted = try #require(PinBoardController.extractImageBacking(from: pasteboard))
    #expect(flushedExtracted.cgImage.width == 240)
    #expect(flushedExtracted.cgImage.height == 120)
    #expect(flushedExtracted.scaleFactor == 3.0)
}

@MainActor
@Test func flushPendingPasteboardSkipsWhenClipboardWasReplacedExternally() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
        PinBoardController.pasteboardPromiseController.cancelPending(for: pasteboard)
        pasteboard.releaseGlobally()
    }

    let original = makeTestImage(width: 160, height: 90, scale: 2.0)
    PinBoardController.copyImageToPasteboardDeferred(original, pasteboard: pasteboard)

    // Simulate another app overwriting the clipboard before termination.
    pasteboard.clearContents()
    pasteboard.setString("external-clipboard-value", forType: .string)

    PinBoardController.flushPendingPasteboardIfNeeded(pasteboard: pasteboard)
    #expect(PinBoardController.pasteboardPromiseController.hasPendingEntry(for: pasteboard) == false)
    #expect(pasteboard.string(forType: .string) == "external-clipboard-value")
}

@MainActor
@Test func saveImageToDesktopPNGAsyncSavesNonOverwritingPNGOffMainThread() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealAsyncSaveTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone.current
    let fixedDate = try #require(calendar.date(from: DateComponents(
        year: 2026,
        month: 12,
        day: 25,
        hour: 15,
        minute: 10,
        second: 20
    )))

    let backing = makeTestImage(width: 220, height: 110, scale: 2.0)

    let firstURL: URL? = await withCheckedContinuation { continuation in
        PinBoardController.saveImageToDesktopPNGAsync(backing, directory: tempDir, date: fixedDate) { url in
            continuation.resume(returning: url)
        }
    }
    let secondURL: URL? = await withCheckedContinuation { continuation in
        PinBoardController.saveImageToDesktopPNGAsync(backing, directory: tempDir, date: fixedDate) { url in
            continuation.resume(returning: url)
        }
    }

    let url1 = try #require(firstURL)
    let url2 = try #require(secondURL)
    #expect(url1.lastPathComponent == "SnapSeal_20261225_151020.png")
    #expect(url2.lastPathComponent == "SnapSeal_20261225_151020-2.png")

    let data = try Data(contentsOf: url1)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width == 220)
    #expect(decoded.height == 110)
}

@MainActor
@Test func deferredBoxReleasesBackingImmediatelyAfterPreEncodeAndStillServesTIFF() throws {
    weak var weakBacking: ImageBackingStore?
    let box: DeferredImageEncodingBox = {
        let backing = makeTestImage(width: 320, height: 180, scale: 2.0)
        weakBacking = backing
        return DeferredImageEncodingBox(backing: backing)
    }()

    #expect(box.hasRetainedBacking == true)
    #expect(weakBacking != nil)

    box.runBackgroundPreEncode()

    #expect(box.hasRetainedBacking == false)
    #expect(weakBacking == nil)

    // TIFF must still be served by decoding the cached PNG on demand with exact Retina DPI.
    let tiffData = try #require(box.encodeTIFFDataSynchronously())
    #expect(!tiffData.isEmpty)

    let source = try #require(CGImageSourceCreateWithData(tiffData as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width == 320)
    #expect(decoded.height == 180)

    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    let dpiWidth = try #require((properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue)
    let dpiHeight = try #require((properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue)
    #expect(abs(dpiWidth - 144.0) < 0.2)
    #expect(abs(dpiHeight - 144.0) < 0.2)

    let tiffDict = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
    let compression = try #require((tiffDict[kCGImagePropertyTIFFCompression] as? NSNumber)?.intValue)
    #expect(compression == 1)

    box.invalidate()
}

@MainActor
@Test func autoCommitMaterializesConcretePNGAndClearsPendingEntry() async throws {
    let controller = PasteboardImagePromiseController(autoCommitDelaySeconds: 0.05)
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
        controller.cancelPending(for: pasteboard)
        pasteboard.releaseGlobally()
    }

    weak var weakBacking: ImageBackingStore?
    do {
        let backing = makeTestImage(width: 300, height: 160, scale: 2.0)
        weakBacking = backing
        controller.copyImageDeferred(backing, pasteboard: pasteboard)
    }

    #expect(controller.hasPendingEntry(for: pasteboard) == true)
    #expect(controller.hasActivePreEncodeOrPending == true)

    let deadline = ContinuousClock.now + .seconds(2)
    while controller.hasPendingEntry(for: pasteboard) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }

    #expect(controller.hasPendingEntry(for: pasteboard) == false)
    #expect(controller.hasActivePreEncodeOrPending == false)
    #expect(weakBacking == nil)

    let extracted = try #require(PinBoardController.extractImageBacking(from: pasteboard))
    #expect(extracted.cgImage.width == 300)
    #expect(extracted.cgImage.height == 160)
    #expect(extracted.scaleFactor == 2.0)
}

@MainActor
@Test func autoCommitDropsEntryWithoutOverwritingExternallyReplacedClipboard() async throws {
    let controller = PasteboardImagePromiseController(autoCommitDelaySeconds: 0.05)
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
        controller.cancelPending(for: pasteboard)
        pasteboard.releaseGlobally()
    }

    let backing = makeTestImage(width: 160, height: 90, scale: 2.0)
    controller.copyImageDeferred(backing, pasteboard: pasteboard)
    #expect(controller.hasPendingEntry(for: pasteboard) == true)

    pasteboard.clearContents()
    pasteboard.setString("external-override", forType: .string)

    let deadline = ContinuousClock.now + .seconds(2)
    while controller.hasPendingEntry(for: pasteboard) && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }

    #expect(controller.hasPendingEntry(for: pasteboard) == false)
    #expect(pasteboard.string(forType: .string) == "external-override")
}

@MainActor
@Test func pinBoardControllerReadsArchiveStoreCountAndDrainsInFlightArchivesHeadlessly() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnapSealControllerArchiveTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let archiveStore = ClosedPinArchiveStore(directoryURL: tempDir)
    let controller = PinBoardController(closedPinArchiveStore: archiveStore)

    #expect(controller.closedHistoryCount == 0)
    #expect(controller.canReopenClosedPin == false)
    #expect(controller.hasInFlightBackgroundWork == false)

    let pin = PinItem(
        backingStore: makeTestImage(width: 160, height: 90, scale: 2.0),
        lastFrameOnScreen: CGRect(x: 10, y: 20, width: 80, height: 45)
    )
    archiveStore.pushAsync(item: pin)
    await controller.waitForInFlightArchives()

    #expect(controller.closedHistoryCount == 1)
    #expect(controller.canReopenClosedPin == true)
    #expect(controller.hasInFlightBackgroundWork == false)
}

@MainActor
@Test func defaultPinBoardControllerClosesAndReopensLosslesslyInMemoryWithZeroTempFiles() throws {
    let tempRoot = FileManager.default.temporaryDirectory
    func closedPinTempEntries() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        return Set(names.filter { $0.hasPrefix("com.vanxq.SnapSeal-closed-pins-") })
    }

    let beforeTempEntries = closedPinTempEntries()

    // Default initializer MUST use bounded in-memory history with zero disk archiving.
    let controller = PinBoardController()
    let backing = makeTestImage(width: 320, height: 180, scale: 2.0)
    let annotation = AnnotationItem(
        payload: .redaction(
            rect: CGRect(x: 20, y: 30, width: 100, height: 32),
            style: .smartFill,
            source: .manual,
            severity: .user
        ),
        style: .defaultAnnotation
    )
    var doc = CanvasDocument(baseImageSize: backing.pixelSize, baseScaleFactor: backing.scaleFactor)
    doc.items = [annotation]

    let pinID = controller.pin(
        backingStore: backing,
        document: doc,
        atGlobalFrame: CGRect(x: 40, y: 60, width: 160, height: 90)
    )
    #expect(controller.activePinCount == 1)
    #expect(controller.closedHistoryCount == 0)

    let closed = try #require(controller.closePin(id: pinID))
    #expect(closed.id == pinID)
    #expect(controller.activePinCount == 0)
    #expect(controller.closedHistoryCount == 1)
    #expect(controller.canReopenClosedPin == true)
    #expect(controller.closedHistoryBytes > 0)

    // Verify ZERO closed-pin temp directories or files were created on disk.
    let afterCloseTempEntries = closedPinTempEntries()
    #expect(afterCloseTempEntries.subtracting(beforeTempEntries).isEmpty)

    // Reopen restores full dimensions, scale, and unflattened vector annotations purely from memory.
    #expect(controller.reopenLastClosed() == true)
    #expect(controller.activePinCount == 1)
    #expect(controller.closedHistoryCount == 0)
    #expect(controller.canReopenClosedPin == false)

    let reopened = try #require(controller.pin(for: pinID))
    #expect(reopened.backingStore.cgImage.width == 320)
    #expect(reopened.backingStore.cgImage.height == 180)
    #expect(reopened.backingStore.scaleFactor == 2.0)
    #expect(reopened.document.items == [annotation])

    // Closing more than maxClosedHistory (3) enforces in-memory cap with zero disk writes.
    let bounded = PinBoardController(maxClosedHistory: 3)
    var createdIDs: [UUID] = []
    for i in 0..<5 {
        let id = bounded.pin(
            backingStore: makeTestImage(width: 80, height: 60, scale: 2.0),
            atGlobalFrame: CGRect(x: CGFloat(i * 10), y: 20, width: 40, height: 30)
        )
        createdIDs.append(id)
        bounded.closePin(id: id)
    }
    #expect(bounded.closedHistoryCount == 3)
    #expect(closedPinTempEntries().subtracting(beforeTempEntries).isEmpty)
    #expect(bounded.reopenLastClosed() == true)
    #expect(bounded.pin(for: createdIDs[4]) != nil)
    #expect(bounded.closedHistoryCount == 2)
}

@MainActor
@Test func pinContentViewBlocksKeyDownAndCancelOperationWhileEditing() throws {
    final class RecordingPinPanelDelegate: PinPanelDelegate {
        var saveCount = 0
        var copyCount = 0
        var closeCount = 0
        var clickThroughCount = 0
        var zoomCount = 0
        var resetZoomCount = 0

        func pinPanelDidMove(_ panel: PinPanel, to frame: CGRect) {}
        func pinPanel(_ panel: PinPanel, didScrollZoomBy factor: CGFloat, anchorGlobalPoint: CGPoint) { zoomCount += 1 }
        func pinPanelDidResetZoom(_ panel: PinPanel, anchorGlobalPoint: CGPoint) { resetZoomCount += 1 }
        func pinPanel(_ panel: PinPanel, didAdjustOpacityBy delta: CGFloat) {}
        func pinPanelDidToggleCollapse(_ panel: PinPanel) {}
        func pinPanelDidToggleClickThrough(_ panel: PinPanel) { clickThroughCount += 1 }
        func pinPanelDidToggleEditing(_ panel: PinPanel) {}
        func pinPanel(_ panel: PinPanel, didUpdateDocument document: CanvasDocument) {}
        func pinPanelDidRequestCopy(_ panel: PinPanel) { copyCount += 1 }
        func pinPanelDidRequestSave(_ panel: PinPanel) { saveCount += 1 }
        func pinPanelDidRequestOCR(_ panel: PinPanel) {}
        func pinPanelDidRequestClose(_ panel: PinPanel) { closeCount += 1 }
    }

    let backing = makeTestImage(width: 240, height: 140, scale: 2.0)
    let highRiskCandidate = RedactionCandidate(
        ruleID: "kv-secret",
        label: "Credential",
        matchedText: "secret-fixture-value",
        pixelRect: CGRect(x: 20, y: 20, width: 120, height: 24),
        severity: .high
    )
    let doc = CanvasDocument(
        baseImageSize: backing.pixelSize,
        baseScaleFactor: backing.scaleFactor,
        redactionCandidates: [highRiskCandidate]
    )
    let editingItem = PinItem(
        backingStore: backing,
        document: doc,
        isEditing: true,
        lastFrameOnScreen: CGRect(x: 50, y: 50, width: 120, height: 70)
    )

    let panel = PinPanel(item: editingItem)
    let delegate = RecordingPinPanelDelegate()
    panel.pinDelegate = delegate
    defer { panel.invalidate() }

    let contentView = try #require(panel.contentView as? PinContentView)

    let cmdS = try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command],
        timestamp: 0, windowNumber: 0, context: nil,
        characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1
    ))
    let keyX = try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: 0, context: nil,
        characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7
    ))
    let keyPlus = try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: 0, context: nil,
        characters: "=", charactersIgnoringModifiers: "=", isARepeat: false, keyCode: 24
    ))
    let keyEsc = try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: 0, context: nil,
        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
    ))

    contentView.keyDown(with: cmdS)
    contentView.keyDown(with: keyX)
    contentView.keyDown(with: keyPlus)
    contentView.keyDown(with: keyEsc)
    contentView.cancelOperation(nil)

    #expect(delegate.saveCount == 0)
    #expect(delegate.copyCount == 0)
    #expect(delegate.clickThroughCount == 0)
    #expect(delegate.zoomCount == 0)
    #expect(delegate.resetZoomCount == 0)
    #expect(delegate.closeCount == 0)
}

@MainActor
@Test func asyncBackgroundPinCloseSupportsImmediateReopenAndDrainsCleanly() async throws {
    let controller = PinBoardController()
    var stateChangeCount = 0
    controller.onStateDidChange = { stateChangeCount += 1 }

    let id1 = controller.pin(backingStore: makeTestImage(width: 200, height: 120, scale: 2.0))
    let id2 = controller.pin(backingStore: makeTestImage(width: 220, height: 130, scale: 2.0))
    let changesBeforeClose = stateChangeCount

    // Close id1 in background -> immediately updates counts & notifies state change.
    #expect(controller.closePin(id: id1, compressInBackground: true)?.id == id1)
    #expect(controller.activePinCount == 1)
    #expect(controller.closedHistoryCount == 1)
    #expect(stateChangeCount > changesBeforeClose)

    // Drain background compression -> stored compressed bytes in memory, zero disk writes.
    await controller.waitForInFlightArchives()
    #expect(controller.hasInFlightBackgroundWork == false)
    #expect(controller.closedHistoryCount == 1)
    #expect(controller.closedHistoryBytes > 0)

    // Close id2 in background and reopen immediately (before waiting for background encode).
    #expect(controller.closePin(id: id2, compressInBackground: true)?.id == id2)
    #expect(controller.closedHistoryCount == 2)
    #expect(controller.reopenLastClosed() == true)
    #expect(controller.pin(for: id2) != nil)
    #expect(controller.closedHistoryCount == 1)

    await controller.waitForInFlightArchives()
    // Reopened id2 must not be re-added when its background compression finishes.
    #expect(controller.closedHistoryCount == 1)
    #expect(controller.reopenLastClosed() == true)
    #expect(controller.pin(for: id1) != nil)
    #expect(controller.closedHistoryCount == 0)
}

@MainActor
@Test func runOCRForPinClearsInFlightStateOnUnsupersededCancellationError() async throws {
    let controller = PinBoardController()
    let pinID = controller.pin(backingStore: makeTestImage(width: 120, height: 80, scale: 2.0))
    let item = try #require(controller.pin(for: pinID))

    var completionResult: Bool?
    await withCheckedContinuation { continuation in
        controller.runOCRForPin(
            item,
            ocrRecognizer: { _ in
                throw CancellationError()
            },
            onComplete: { succeeded in
                completionResult = succeeded
                continuation.resume()
            }
        )
    }

    #expect(completionResult == false)
    #expect(controller.hasInFlightBackgroundWork == false)
}
