import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

private func makeSyntheticImage(width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

@Test func multiDisplayCoordinateRoundTripAcrossMixedHiDPIAndNegativeOrigins() {
    let primaryHeight: CGFloat = 1296
    let displays = [
        DisplayGeometry(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 2304, height: 1296),
            scaleFactor: 2.0,
            primaryDisplayHeight: primaryHeight
        ),
        DisplayGeometry(
            displayID: 2,
            appKitFrame: CGRect(x: -1920, y: 120, width: 1920, height: 1080),
            scaleFactor: 1.0,
            primaryDisplayHeight: primaryHeight
        ),
        DisplayGeometry(
            displayID: 3,
            appKitFrame: CGRect(x: 2304, y: -200, width: 1512, height: 982),
            scaleFactor: 3.0,
            primaryDisplayHeight: primaryHeight
        )
    ]

    let localRects = [
        CGRect(x: 100.5, y: 200.25, width: 320, height: 180),
        CGRect(x: 10, y: 40, width: 640, height: 480),
        CGRect(x: 33.33, y: 77.67, width: 400, height: 250)
    ]

    for (display, localRect) in zip(displays, localRects) {
        let pixelRect = display.localAppKitRectToPixelRect(localRect)
        let roundTrippedLocal = display.pixelRectToLocalAppKitRect(pixelRect)

        #expect(abs(roundTrippedLocal.origin.x - localRect.origin.x) * display.scaleFactor < 0.5)
        #expect(abs(roundTrippedLocal.origin.y - localRect.origin.y) * display.scaleFactor < 0.5)
        #expect(abs(roundTrippedLocal.size.width - localRect.size.width) * display.scaleFactor < 0.5)
        #expect(abs(roundTrippedLocal.size.height - localRect.size.height) * display.scaleFactor < 0.5)

        let globalAppKit = display.localAppKitRectToGlobalAppKitRect(localRect)
        let cgGlobal = display.globalAppKitRectToCGGlobalRect(globalAppKit)
        let backToAppKit = display.cgGlobalRectToGlobalAppKitRect(cgGlobal)
        #expect(abs(backToAppKit.origin.x - globalAppKit.origin.x) < 0.001)
        #expect(abs(backToAppKit.origin.y - globalAppKit.origin.y) < 0.001)
        #expect(abs(backToAppKit.width - globalAppKit.width) < 0.001)
        #expect(abs(backToAppKit.height - globalAppKit.height) < 0.001)

        let backToLocal = display.globalAppKitRectToLocalAppKitRect(backToAppKit)
        #expect(abs(backToLocal.origin.x - localRect.origin.x) < 0.001)
        #expect(abs(backToLocal.origin.y - localRect.origin.y) < 0.001)
    }
}

@Test func topLeftPixelOriginMapsToTopOfDisplayInAppKit() {
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1000, height: 500),
        scaleFactor: 2.0,
        primaryDisplayHeight: 500
    )
    let topLeftLocal = CGRect(x: 0, y: 450, width: 100, height: 50)
    let pixelRect = display.localAppKitRectToPixelRect(topLeftLocal)
    #expect(pixelRect == PixelRect(x: 0, y: 0, width: 200, height: 100))
    #expect(display.localAppKitPointToPixelPoint(CGPoint(x: 10, y: 500)) == CGPoint(x: 20, y: 0))
    #expect(display.pixelSize == CGSize(width: 2000, height: 1000))
    #expect(display.cgGlobalFrame == CGRect(x: 0, y: 0, width: 1000, height: 500))
}

@Test func imageBackingStoreCroppingClampsToBoundsAndPreservesScale() throws {
    let store = ImageBackingStore(
        cgImage: makeSyntheticImage(width: 400, height: 200),
        scaleFactor: 2.0
    )
    let cropped = try #require(store.cropped(to: PixelRect(x: 350, y: 150, width: 100, height: 100)))
    #expect(cropped.pixelSize == CGSize(width: 50, height: 50))
    #expect(cropped.logicalSize == CGSize(width: 25, height: 25))
    #expect(cropped.scaleFactor == 2.0)

    #expect(store.cropped(to: PixelRect(x: 500, y: 500, width: 50, height: 50)) == nil)
    #expect(store.cropped(to: PixelRect(x: 10, y: 10, width: 0, height: 50)) == nil)
}

@Test func canvasDocumentMaintainsSingleSourceMetadata() {
    let doc = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    #expect(doc.logicalSize == CGSize(width: 400, height: 300))
    #expect(doc.items.isEmpty)
    #expect(doc.selectedItemID == nil)
    #expect(doc.redactionCandidates.isEmpty)

    let clampedDoc = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 0.0)
    #expect(clampedDoc.baseScaleFactor == 1.0)
    #expect(clampedDoc.logicalSize == CGSize(width: 800, height: 600))
}

@Test func secondaryDisplayCGGlobalFramesAndGlobalPointConversions() {
    let primaryHeight: CGFloat = 1296
    let leftDisplay = DisplayGeometry(
        displayID: 2,
        appKitFrame: CGRect(x: -1920, y: 120, width: 1920, height: 1080),
        scaleFactor: 1.0,
        primaryDisplayHeight: primaryHeight
    )
    let rightLowerDisplay = DisplayGeometry(
        displayID: 3,
        appKitFrame: CGRect(x: 2304, y: -200, width: 1512, height: 982),
        scaleFactor: 3.0,
        primaryDisplayHeight: primaryHeight
    )

    #expect(leftDisplay.cgGlobalFrame == CGRect(x: -1920, y: 96, width: 1920, height: 1080))
    #expect(rightLowerDisplay.cgGlobalFrame == CGRect(x: 2304, y: 514, width: 1512, height: 982))

    let cgPoint = CGPoint(x: -500, y: 200)
    let akPoint = leftDisplay.cgGlobalPointToGlobalAppKitPoint(cgPoint)
    #expect(akPoint == CGPoint(x: -500, y: 1096))
    #expect(leftDisplay.globalAppKitPointToCGGlobalPoint(akPoint) == cgPoint)

    let akLowerPoint = CGPoint(x: 2500, y: -150)
    let cgLowerPoint = rightLowerDisplay.globalAppKitPointToCGGlobalPoint(akLowerPoint)
    #expect(cgLowerPoint == CGPoint(x: 2500, y: 1446))
    #expect(rightLowerDisplay.cgGlobalPointToGlobalAppKitPoint(cgLowerPoint) == akLowerPoint)
}

@Test func pixelRectIntegralClampingHandlesEmptyNonFiniteNegativeAndUnstandardizedInputs() {
    let bounds = CGSize(width: 100, height: 80)

    // Fractional empty rects must return nil rather than expanding to 1px via floor/ceil.
    #expect(PixelRect(x: 10.5, y: 20, width: 0, height: 30).integralClamped(to: bounds) == nil)
    #expect(PixelRect(x: 10, y: 20.5, width: 30, height: 0).integralClamped(to: bounds) == nil)
    #expect(PixelRect(x: 10.5, y: 20.5, width: -5, height: 10).integralClamped(to: bounds) == nil)

    // Non-finite coordinates or bounds must return nil.
    #expect(PixelRect(x: .nan, y: 0, width: 10, height: 10).integralClamped(to: bounds) == nil)
    #expect(PixelRect(x: 0, y: .infinity, width: 10, height: 10).integralClamped(to: bounds) == nil)
    #expect(PixelRect(x: 0, y: 0, width: .infinity, height: 10).integralClamped(to: bounds) == nil)
    #expect(PixelRect(x: 0, y: 0, width: 10, height: 10).integralClamped(to: CGSize(width: CGFloat.nan, height: 80)) == nil)

    // Negative-origin partially overlapping rect clamps cleanly to image origin.
    #expect(
        PixelRect(x: -20, y: -10, width: 50, height: 40).integralClamped(to: bounds)
            == PixelRect(x: 0, y: 0, width: 30, height: 30)
    )

    // Non-integral bounds still yield strictly integral rects.
    #expect(
        PixelRect(x: 0, y: 0, width: 120, height: 90).integralClamped(to: CGSize(width: 100.7, height: 80.9))
            == PixelRect(x: 0, y: 0, width: 100, height: 80)
    )

    // Non-standardized CGRect input normalizes via PixelRect(cgRect:).
    let standardized = PixelRect(cgRect: CGRect(x: 100, y: 80, width: -40, height: -30))
    #expect(standardized == PixelRect(x: 60, y: 50, width: 40, height: 30))
}
