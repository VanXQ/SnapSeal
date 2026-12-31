import CanvasModel
import CoreGraphics
import Foundation
import Testing
@testable import CaptureCore

@Test func scrollSamplerValidatesPixelBufferLayoutAndRejectsOverflowOrOversizedFrames() {
    // Valid Retina 1600 x 1000 BGRA layout
    let valid = SCStreamScrollSampler.validatedFrameByteLayout(
        width: 1600,
        height: 1000,
        srcBytesPerRow: 1600 * 4
    )
    #expect(valid?.dstBytesPerRow == 6400)
    #expect(valid?.totalBytes == 6_400_000)

    // Stride padding larger than width*4 is valid
    let padded = SCStreamScrollSampler.validatedFrameByteLayout(
        width: 100,
        height: 50,
        srcBytesPerRow: 512
    )
    #expect(padded?.dstBytesPerRow == 400)
    #expect(padded?.totalBytes == 20_000)

    // Reject invalid dimensions, insufficient stride, overflow, and > maxBytes
    #expect(SCStreamScrollSampler.validatedFrameByteLayout(width: 0, height: 100, srcBytesPerRow: 400) == nil)
    #expect(SCStreamScrollSampler.validatedFrameByteLayout(width: 100, height: -1, srcBytesPerRow: 400) == nil)
    #expect(SCStreamScrollSampler.validatedFrameByteLayout(width: 100, height: 50, srcBytesPerRow: 396) == nil)
    #expect(SCStreamScrollSampler.validatedFrameByteLayout(width: Int.max / 2, height: 2, srcBytesPerRow: Int.max) == nil)
    #expect(
        SCStreamScrollSampler.validatedFrameByteLayout(
            width: 5000,
            height: 6000,
            srcBytesPerRow: 5000 * 4,
            maxBytes: SCStreamScrollSampler.maxSingleFrameBytes
        ) == nil
    )
}

@Test func scrollSamplerStopIsIrreversibleEvenIfCalledBeforeStart() async throws {
    let sampler = SCStreamScrollSampler(expectedWidth: 400, expectedHeight: 300)
    await sampler.stop()

    let geometry = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        scaleFactor: 2.0,
        primaryDisplayHeight: 900
    )
    let config = SCStreamScrollSampler.Configuration(
        geometry: geometry,
        targetPixelRect: PixelRect(x: 0, y: 0, width: 400, height: 300),
        excludingWindowIDs: []
    )

    // Calling start() after stop() MUST be a clean no-op without throwing or reviving the stream.
    try await sampler.start(
        configuration: config,
        onFrame: { _ in Issue.record("Stopped sampler must never deliver frames") },
        onError: { _ in Issue.record("Stopped sampler must never emit errors") }
    )
}
