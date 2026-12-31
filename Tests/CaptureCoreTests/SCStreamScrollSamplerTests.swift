import CanvasModel
import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import CaptureCore

@Test func scrollSamplerValidatesPixelBufferLayoutAndRejectsOverflowOrOversizedFrames() throws {
    // Valid Retina 1600 x 1000 BGRA layout
    let valid = SCStreamScrollSampler.validatedFrameByteLayout(
        width: 1600,
        height: 1000,
        srcBytesPerRow: 1600 * 4
    )
    #expect(valid?.dstBytesPerRow == 6400)
    #expect(valid?.totalBytes == 6_400_000)
    #expect(valid?.requiredSrcBytes == 6_400_000)

    // Stride padding larger than width*4 is valid and computes exact last-byte source span:
    // (50 - 1) * 512 + 100 * 4 = 25_088 + 400 = 25_488
    let padded = SCStreamScrollSampler.validatedFrameByteLayout(
        width: 100,
        height: 50,
        srcBytesPerRow: 512,
        srcBufferDataSize: 25_488
    )
    #expect(padded?.dstBytesPerRow == 400)
    #expect(padded?.totalBytes == 20_000)
    #expect(padded?.requiredSrcBytes == 25_488)

    // Reject source buffer whose allocated extent is even 1 byte shorter than `(height - 1) * srcBytesPerRow + width * 4`
    #expect(
        SCStreamScrollSampler.validatedFrameByteLayout(
            width: 100,
            height: 50,
            srcBytesPerRow: 512,
            srcBufferDataSize: 25_487
        ) == nil
    )

    // Reject source-stride multiplication overflow `(height - 1) * srcBytesPerRow` and addition overflow
    #expect(
        SCStreamScrollSampler.validatedFrameByteLayout(
            width: 100,
            height: 3,
            srcBytesPerRow: Int.max / 2 + 1
        ) == nil
    )
    #expect(
        SCStreamScrollSampler.validatedFrameByteLayout(
            width: 100,
            height: 2,
            srcBytesPerRow: Int.max - 100
        ) == nil
    )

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

    // Real CoreVideo BGRA CVPixelBuffer extent passes strict source-span validation
    var maybeBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        120,
        80,
        kCVPixelFormatType_32BGRA,
        nil,
        &maybeBuffer
    )
    #expect(status == kCVReturnSuccess)
    let pixelBuffer = try #require(maybeBuffer)
    #expect(CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    let realLayout = SCStreamScrollSampler.validatedFrameByteLayout(
        width: CVPixelBufferGetWidth(pixelBuffer),
        height: CVPixelBufferGetHeight(pixelBuffer),
        srcBytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
        srcBufferDataSize: CVPixelBufferGetDataSize(pixelBuffer)
    )
    #expect(realLayout?.dstBytesPerRow == 480)
    #expect(realLayout?.totalBytes == 38_400)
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
