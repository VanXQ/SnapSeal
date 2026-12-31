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

/// One-shot damage-driven ScreenCaptureKit region sampler for manual scrolling capture.
///
/// Key invariants:
/// - Strict one-shot irreversible lifecycle (`.idle -> .starting -> .running -> .stopped`):
///   calling `stop()` at any point permanently prevents late `start()` completions from reviving the stream.
/// - Explicit lock-return, dimension, stride, and overflow-safe byte-count checks on every `CVPixelBuffer`.
/// - Zero Accessibility permission, zero `CGEventTap`, zero `CoreImage`.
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

    private enum Lifecycle: Sendable {
        case idle
        case starting
        case running(SCStreamBox)
        case stopped // Terminal & irreversible
    }

    private struct State: Sendable {
        var lifecycle: Lifecycle = .idle
        var onFrame: (@Sendable (CGImage) -> Void)?
        var onError: (@Sendable (any Error) -> Void)?
    }

    /// Hard ceiling per raw copied frame (100,000,000 bytes = 25 MP RGBA8888).
    public static let maxSingleFrameBytes: Int = 100_000_000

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
        // One-shot transition: only `.idle -> .starting` is permitted; `.stopped` is irreversible.
        let enteredStarting = stateLock.withLock { state -> Bool in
            guard case .idle = state.lifecycle else {
                return false
            }
            state.lifecycle = .starting
            state.onFrame = onFrame
            state.onError = onError
            return true
        }
        guard enteredStarting else { return }

        guard DisplayCaptureService.hasScreenRecordingPermission() else {
            stateLock.withLock { state in
                state.lifecycle = .stopped
                state.onFrame = nil
                state.onError = nil
            }
            throw CaptureError.screenRecordingDenied
        }

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            stateLock.withLock { state in
                state.lifecycle = .stopped
                state.onFrame = nil
                state.onError = nil
            }
            throw DisplayCaptureService.mapCaptureError(error)
        }

        guard isStillStarting() else { return }

        guard let scDisplay = shareable.displays.first(where: { $0.displayID == configuration.geometry.displayID }) else {
            stateLock.withLock { state in
                state.lifecycle = .stopped
                state.onFrame = nil
                state.onError = nil
            }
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
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        } catch {
            stateLock.withLock { state in
                state.lifecycle = .stopped
                state.onFrame = nil
                state.onError = nil
            }
            throw DisplayCaptureService.mapCaptureError(error)
        }

        let streamBox = SCStreamBox(stream)
        let installed = stateLock.withLock { state -> Bool in
            guard case .starting = state.lifecycle else { return false }
            state.lifecycle = .running(streamBox)
            return true
        }
        guard installed else {
            try? stream.removeStreamOutput(self, type: .screen)
            return
        }

        do {
            try await stream.startCapture()
        } catch {
            try? stream.removeStreamOutput(self, type: .screen)
            stateLock.withLock { state in
                state.lifecycle = .stopped
                state.onFrame = nil
                state.onError = nil
            }
            throw DisplayCaptureService.mapCaptureError(error)
        }

        // Re-check after `startCapture()` resolves: if `stop()` raced while starting,
        // tear down the newly started stream immediately so nothing leaks in the background.
        let stoppedDuringStart = stateLock.withLock { state -> Bool in
            if case .stopped = state.lifecycle {
                return true
            }
            return false
        }
        if stoppedDuringStart {
            try? stream.removeStreamOutput(self, type: .screen)
            try? await stream.stopCapture()
        }
    }

    public func stop() async {
        let boxToStop: SCStreamBox? = stateLock.withLock { state in
            let existing: SCStreamBox?
            if case .running(let box) = state.lifecycle {
                existing = box
            } else {
                existing = nil
            }
            state.lifecycle = .stopped
            state.onFrame = nil
            state.onError = nil
            return existing
        }

        guard let streamToStop = boxToStop?.stream else { return }
        try? streamToStop.removeStreamOutput(self, type: .screen)
        try? await streamToStop.stopCapture()
    }

    private func isStillStarting() -> Bool {
        stateLock.withLock { state in
            if case .starting = state.lifecycle {
                return true
            }
            return false
        }
    }

    // MARK: - Zero-CoreImage Overflow-Safe CVPixelBuffer Copy

    internal static func validatedFrameByteLayout(
        width: Int,
        height: Int,
        srcBytesPerRow: Int,
        srcBufferDataSize: Int? = nil,
        maxBytes: Int = maxSingleFrameBytes
    ) -> (dstBytesPerRow: Int, totalBytes: Int, requiredSrcBytes: Int)? {
        guard width > 0, height > 0 else { return nil }
        let (dstBytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, dstBytesPerRow > 0, srcBytesPerRow >= dstBytesPerRow else {
            return nil
        }
        let (totalBytes, totalOverflow) = dstBytesPerRow.multipliedReportingOverflow(by: height)
        guard !totalOverflow, totalBytes > 0, totalBytes <= maxBytes else {
            return nil
        }
        // Verify source row-stride addressing `(height - 1) * srcBytesPerRow + width * 4`
        // cannot overflow and fits strictly within the source buffer's allocated byte extent.
        let (lastRowOffset, lastRowOverflow) = (height - 1).multipliedReportingOverflow(by: srcBytesPerRow)
        guard !lastRowOverflow else {
            return nil
        }
        let (requiredSrcBytes, requiredOverflow) = lastRowOffset.addingReportingOverflow(dstBytesPerRow)
        guard !requiredOverflow, requiredSrcBytes > 0 else {
            return nil
        }
        if let srcBufferDataSize {
            guard srcBufferDataSize >= requiredSrcBytes else {
                return nil
            }
        }
        return (dstBytesPerRow, totalBytes, requiredSrcBytes)
    }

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

        guard !CVPixelBufferIsPlanar(pixelBuffer) else {
            return nil
        }
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let srcBufferDataSize = CVPixelBufferGetDataSize(pixelBuffer)
        guard let layout = validatedFrameByteLayout(
            width: width,
            height: height,
            srcBytesPerRow: srcBytesPerRow,
            srcBufferDataSize: srcBufferDataSize
        ) else {
            return nil
        }

        var copiedBytes = Data(count: layout.totalBytes)
        copiedBytes.withUnsafeMutableBytes { dstBuffer in
            guard let dstBase = dstBuffer.baseAddress else { return }
            if srcBytesPerRow == layout.dstBytesPerRow {
                memcpy(dstBase, baseAddress, layout.totalBytes)
            } else {
                for row in 0..<height {
                    memcpy(
                        dstBase.advanced(by: row * layout.dstBytesPerRow),
                        baseAddress.advanced(by: row * srcBytesPerRow),
                        layout.dstBytesPerRow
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
            bytesPerRow: layout.dstBytesPerRow,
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
            guard case .running = state.lifecycle else { return nil }
            return state.onFrame
        }
        guard let frameHandler else { return }
        guard let cgImage = Self.makeOwnedCGImage(from: sampleBuffer) else { return }
        frameHandler(cgImage)
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let errorHandler: (@Sendable (any Error) -> Void)? = stateLock.withLock { state in
            guard case .running = state.lifecycle else { return nil }
            state.lifecycle = .stopped
            let handler = state.onError
            state.onFrame = nil
            state.onError = nil
            return handler
        }
        errorHandler?(DisplayCaptureService.mapCaptureError(error))
    }
}
