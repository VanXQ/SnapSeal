import CanvasModel
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import ScreenCaptureKit

private final class SCStreamBox: @unchecked Sendable {
    let stream: SCStream

    init(_ stream: SCStream) {
        self.stream = stream
    }
}

/// Damage-driven ScreenCaptureKit region sampler for manual scrolling capture.
/// Captures only when pixels inside the target region change (zero CPU while paused),
/// excludes SnapSeal's own border/HUD windows, requires zero Accessibility permissions,
/// and copies pixel buffers immediately so IOSurfaces are never starved.
public final class SCStreamScrollSampler: NSObject, @unchecked Sendable {
    public struct Configuration: Sendable {
        public let geometry: DisplayGeometry
        public let targetPixelRect: PixelRect
        public let excludingWindowIDs: Set<CGWindowID>
        public let maxFramesPerSecond: Int

        public init(
            geometry: DisplayGeometry,
            targetPixelRect: PixelRect,
            excludingWindowIDs: Set<CGWindowID>,
            maxFramesPerSecond: Int = 20
        ) {
            self.geometry = geometry
            self.targetPixelRect = targetPixelRect
            self.excludingWindowIDs = excludingWindowIDs
            self.maxFramesPerSecond = max(5, min(60, maxFramesPerSecond))
        }

        /// Display-local top-left point rect expected by `SCStreamConfiguration.sourceRect`.
        public var scSourceRect: CGRect {
            let scale = max(1.0, geometry.scaleFactor)
            return CGRect(
                x: targetPixelRect.x / scale,
                y: targetPixelRect.y / scale,
                width: targetPixelRect.width / scale,
                height: targetPixelRect.height / scale
            )
        }
    }

    private struct State: Sendable {
        var streamBox: SCStreamBox?
        var isStopped: Bool = false
        var onFrame: (@Sendable (CGImage) -> Void)?
        var onError: (@Sendable (any Error) -> Void)?
    }

    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    private let sampleQueue = DispatchQueue(label: "com.snapseal.scroll-stream.samples", qos: .userInitiated)
    private let expectedWidth: Int
    private let expectedHeight: Int

    public init(expectedWidth: Int, expectedHeight: Int) {
        self.expectedWidth = max(16, expectedWidth)
        self.expectedHeight = max(16, expectedHeight)
        super.init()
    }

    public func start(
        configuration: Configuration,
        onFrame: @escaping @Sendable (CGImage) -> Void,
        onError: @escaping @Sendable (any Error) -> Void
    ) async throws {
        guard DisplayCaptureService.hasScreenRecordingPermission() else {
            throw CaptureError.screenRecordingDenied
        }

        stateLock.withLock { state in
            state.isStopped = false
            state.onFrame = onFrame
            state.onError = onError
        }

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw DisplayCaptureService.mapCaptureError(error)
        }

        let stillActive = stateLock.withLock { !$0.isStopped }
        guard stillActive else { return }

        guard let scDisplay = shareable.displays.first(where: { $0.displayID == configuration.geometry.displayID }) else {
            throw CaptureError.noDisplaysFound
        }

        let excludedWindows = shareable.windows.filter { configuration.excludingWindowIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)

        let streamConfig = SCStreamConfiguration()
        streamConfig.sourceRect = configuration.scSourceRect
        streamConfig.width = expectedWidth
        streamConfig.height = expectedHeight
        streamConfig.captureResolution = .best
        streamConfig.scalesToFit = false
        streamConfig.showsCursor = false
        streamConfig.capturesAudio = false
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.minimumFrameInterval = CMTime(
            value: 1,
            timescale: CMTimeScale(configuration.maxFramesPerSecond)
        )
        streamConfig.queueDepth = 3

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        let streamBox = SCStreamBox(stream)

        let installed = stateLock.withLock { state -> Bool in
            guard !state.isStopped else { return false }
            state.streamBox = streamBox
            return true
        }
        guard installed else {
            try? stream.removeStreamOutput(self, type: .screen)
            return
        }

        do {
            try await stream.startCapture()
        } catch {
            stateLock.withLock { state in
                state.streamBox = nil
                state.isStopped = true
            }
            throw DisplayCaptureService.mapCaptureError(error)
        }
    }

    public func stop() async {
        let boxToStop: SCStreamBox? = stateLock.withLock { state in
            state.isStopped = true
            state.onFrame = nil
            state.onError = nil
            let existing = state.streamBox
            state.streamBox = nil
            return existing
        }

        guard let streamToStop = boxToStop?.stream else { return }
        try? streamToStop.removeStreamOutput(self, type: .screen)
        try? await streamToStop.stopCapture()
    }

    // MARK: - Zero-CoreImage CVPixelBuffer Copy

    private static func makeOwnedCGImage(from sampleBuffer: CMSampleBuffer) -> CGImage? {
        guard sampleBuffer.isValid else { return nil }

        // Only process `.complete` frames containing updated rendered pixels.
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
           let firstAttachment = attachmentsArray.first,
           let rawStatus = firstAttachment[.status] as? Int,
           let status = SCFrameStatus(rawValue: rawStatus),
           status != .complete {
            return nil
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, srcBytesPerRow >= width * 4 else {
            return nil
        }

        let dstBytesPerRow = width * 4
        var copiedBytes = Data(count: dstBytesPerRow * height)
        copiedBytes.withUnsafeMutableBytes { dstBuffer in
            guard let dstBase = dstBuffer.baseAddress else { return }
            if srcBytesPerRow == dstBytesPerRow {
                memcpy(dstBase, baseAddress, dstBytesPerRow * height)
            } else {
                for row in 0..<height {
                    memcpy(
                        dstBase.advanced(by: row * dstBytesPerRow),
                        baseAddress.advanced(by: row * srcBytesPerRow),
                        dstBytesPerRow
                    )
                }
            }
        }

        let fallbackSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let colorSpace: CGColorSpace
        if let bufferSpace = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue(),
           bufferSpace.model == .rgb,
           bufferSpace.supportsOutput {
            colorSpace = bufferSpace
        } else {
            colorSpace = fallbackSpace
        }

        guard let provider = CGDataProvider(data: copiedBytes as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstBytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

extension SCStreamScrollSampler: SCStreamOutput, SCStreamDelegate {
    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        let frameHandler: (@Sendable (CGImage) -> Void)? = stateLock.withLock { state in
            guard !state.isStopped else { return nil }
            return state.onFrame
        }
        guard let frameHandler else { return }
        guard let cgImage = Self.makeOwnedCGImage(from: sampleBuffer) else { return }
        frameHandler(cgImage)
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let errorHandler: (@Sendable (any Error) -> Void)? = stateLock.withLock { state in
            guard !state.isStopped else { return nil }
            state.isStopped = true
            state.streamBox = nil
            let handler = state.onError
            state.onFrame = nil
            state.onError = nil
            return handler
        }
        errorHandler?(DisplayCaptureService.mapCaptureError(error))
    }
}
