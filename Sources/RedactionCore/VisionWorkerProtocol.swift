import CanvasModel
import CoreGraphics
import Darwin
import Foundation
import os

public enum VisionWorkerError: Error, LocalizedError, Sendable, Equatable {
    case endOfFile
    case invalidFrameLength(UInt32)
    case payloadTooLarge(Int)
    case ioError(Int32)
    case invalidImageData
    case workerFailed(String)
    case spawnFailed(String)

    public var errorDescription: String? {
        switch self {
        case .endOfFile:
            return "Vision worker pipe reached end of file."
        case .invalidFrameLength(let length):
            return "Invalid Vision worker frame length: \(length)."
        case .payloadTooLarge(let size):
            return "Vision worker payload exceeds maximum allowed size (\(size) bytes)."
        case .ioError(let code):
            return "Vision worker pipe I/O error (errno \(code))."
        case .invalidImageData:
            return "Failed to encode or reconstruct Vision worker image buffer."
        case .workerFailed(let message):
            return "Vision worker failed: \(message)"
        case .spawnFailed(let reason):
            return "Failed to launch Vision worker process: \(reason)"
        }
    }
}

public enum VisionWorkerOperation: String, Codable, Sendable, Equatable {
    case recognizeText
    case scanRedaction
}

public struct VisionWorkerRequestHeader: Codable, Sendable, Equatable {
    public let op: VisionWorkerOperation
    public let width: Int
    public let height: Int
    public let scaleFactor: Double
    public let bytesPerRow: Int
    public let config: RedactionConfig?
    public let byteLength: Int
    public let originalWidth: Int?
    public let originalHeight: Int?

    public init(
        op: VisionWorkerOperation,
        width: Int,
        height: Int,
        scaleFactor: Double,
        bytesPerRow: Int,
        config: RedactionConfig? = nil,
        byteLength: Int,
        originalWidth: Int? = nil,
        originalHeight: Int? = nil
    ) {
        self.op = op
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.bytesPerRow = bytesPerRow
        self.config = config
        self.byteLength = byteLength
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
    }
}

public struct RedactionCandidateDTO: Codable, Sendable, Equatable {
    public let id: UUID
    public let ruleID: String
    public let label: String
    public let matchedText: String
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let severity: RedactionSeverity

    public init(from candidate: RedactionCandidate) {
        self.id = candidate.id
        self.ruleID = candidate.ruleID
        self.label = candidate.label
        self.matchedText = candidate.matchedText
        self.x = Double(candidate.pixelRect.origin.x)
        self.y = Double(candidate.pixelRect.origin.y)
        self.width = Double(candidate.pixelRect.size.width)
        self.height = Double(candidate.pixelRect.size.height)
        self.severity = candidate.severity
    }

    public func toCandidate() -> RedactionCandidate {
        RedactionCandidate(
            id: id,
            ruleID: ruleID,
            label: label,
            matchedText: matchedText,
            pixelRect: CGRect(x: x, y: y, width: width, height: height),
            severity: severity
        )
    }
}

public struct VisionWorkerResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let error: String?
    public let ocrResult: OCRResult?
    public let candidates: [RedactionCandidateDTO]?

    public init(
        ok: Bool,
        error: String? = nil,
        ocrResult: OCRResult? = nil,
        candidates: [RedactionCandidateDTO]? = nil
    ) {
        self.ok = ok
        self.error = error
        self.ocrResult = ocrResult
        self.candidates = candidates
    }
}

public enum VisionWorkerCodec {
    public static let maxHeaderBytes: Int = 1 * 1024 * 1024
    public static let maxPayloadBytes: Int = 128 * 1024 * 1024

    public static func suppressSigPipe(on fd: Int32) {
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    // MARK: - Exact POSIX File-Descriptor I/O

    public static func writeAll(fd: Int32, data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { rawBuffer in
            try writeAll(fd: fd, buffer: rawBuffer)
        }
    }

    public static func writeAll(fd: Int32, buffer: UnsafeRawBufferPointer) throws {
        guard let baseAddress = buffer.baseAddress, !buffer.isEmpty else { return }
        var offset = 0
        while offset < buffer.count {
            let written = Darwin.write(fd, baseAddress.advanced(by: offset), buffer.count - offset)
            if written > 0 {
                offset += written
            } else if written == 0 {
                throw VisionWorkerError.endOfFile
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                throw VisionWorkerError.ioError(err)
            }
        }
    }

    public static func readExact(fd: Int32, count: Int) throws -> Data {
        guard count >= 0 else {
            throw VisionWorkerError.payloadTooLarge(count)
        }
        if count == 0 {
            return Data()
        }
        guard count <= maxPayloadBytes else {
            throw VisionWorkerError.payloadTooLarge(count)
        }

        var data = Data(count: count)
        try data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                let bytesRead = Darwin.read(fd, baseAddress.advanced(by: offset), count - offset)
                if bytesRead > 0 {
                    offset += bytesRead
                } else if bytesRead == 0 {
                    throw VisionWorkerError.endOfFile
                } else {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    throw VisionWorkerError.ioError(err)
                }
            }
        }
        return data
    }

    // MARK: - Binary Framing (4-Byte Big-Endian Header Length + JSON + Raw RGBA Payload)

    public static func writeRequestFrame(
        to fd: Int32,
        header: VisionWorkerRequestHeader,
        payload: Data
    ) throws {
        guard payload.count == header.byteLength else {
            throw VisionWorkerError.invalidImageData
        }
        guard payload.count <= maxPayloadBytes else {
            throw VisionWorkerError.payloadTooLarge(payload.count)
        }

        let headerData = try JSONEncoder().encode(header)
        guard !headerData.isEmpty, headerData.count <= maxHeaderBytes else {
            throw VisionWorkerError.invalidFrameLength(UInt32(truncatingIfNeeded: headerData.count))
        }

        var lengthBE = UInt32(headerData.count).bigEndian
        try withUnsafeBytes(of: &lengthBE) { lengthBuffer in
            try writeAll(fd: fd, buffer: lengthBuffer)
        }
        try writeAll(fd: fd, data: headerData)
        if !payload.isEmpty {
            try writeAll(fd: fd, data: payload)
        }
    }

    public static func readRequestFrame(from fd: Int32) throws -> (VisionWorkerRequestHeader, Data) {
        let lengthData = try readExact(fd: fd, count: 4)
        let headerLength = decodeBigEndianUInt32(lengthData)
        guard headerLength > 0, Int(headerLength) <= maxHeaderBytes else {
            throw VisionWorkerError.invalidFrameLength(headerLength)
        }

        let headerData = try readExact(fd: fd, count: Int(headerLength))
        let header = try JSONDecoder().decode(VisionWorkerRequestHeader.self, from: headerData)
        guard header.byteLength >= 0, header.byteLength <= maxPayloadBytes else {
            throw VisionWorkerError.payloadTooLarge(header.byteLength)
        }

        let payload = try readExact(fd: fd, count: header.byteLength)
        return (header, payload)
    }

    public static func writeResponseFrame(
        to fd: Int32,
        response: VisionWorkerResponse
    ) throws {
        let jsonData = try JSONEncoder().encode(response)
        guard !jsonData.isEmpty, jsonData.count <= maxPayloadBytes else {
            throw VisionWorkerError.invalidFrameLength(UInt32(truncatingIfNeeded: jsonData.count))
        }

        var lengthBE = UInt32(jsonData.count).bigEndian
        try withUnsafeBytes(of: &lengthBE) { lengthBuffer in
            try writeAll(fd: fd, buffer: lengthBuffer)
        }
        try writeAll(fd: fd, data: jsonData)
    }

    public static func readResponseFrame(from fd: Int32) throws -> VisionWorkerResponse {
        let lengthData = try readExact(fd: fd, count: 4)
        let payloadLength = decodeBigEndianUInt32(lengthData)
        guard payloadLength > 0, Int(payloadLength) <= maxPayloadBytes else {
            throw VisionWorkerError.invalidFrameLength(payloadLength)
        }

        let jsonData = try readExact(fd: fd, count: Int(payloadLength))
        return try JSONDecoder().decode(VisionWorkerResponse.self, from: jsonData)
    }

    // MARK: - Premultiplied RGBA8888 Pixel Serialization

    public static func extractPremultipliedRGBABytes(from cgImage: CGImage) -> (Data, bytesPerRow: Int)? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow > 0 else { return nil }
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !totalOverflow, totalBytes > 0, totalBytes <= maxPayloadBytes else { return nil }

        var data = Data(count: totalBytes)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            context.interpolationQuality = .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard rendered else { return nil }
        return (data, bytesPerRow)
    }

    public static func makeCGImage(
        from rgbaData: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let (minRowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow >= minRowBytes else { return nil }
        let (requiredBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !totalOverflow, requiredBytes > 0, rgbaData.count >= requiredBytes else { return nil }

        guard let provider = CGDataProvider(data: rgbaData as CFData) else {
            return nil
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func decodeBigEndianUInt32(_ data: Data) -> UInt32 {
        precondition(data.count == 4)
        let b0 = UInt32(data[data.startIndex]) << 24
        let b1 = UInt32(data[data.index(after: data.startIndex)]) << 16
        let b2 = UInt32(data[data.index(data.startIndex, offsetBy: 2)]) << 8
        let b3 = UInt32(data[data.index(data.startIndex, offsetBy: 3)])
        return b0 | b1 | b2 | b3
    }
}

/// Headless Vision worker server loop. Runs without initializing AppKit/WindowServer
/// and exits cleanly after `idleTimeoutSeconds` so macOS reclaims 100% of Espresso/ANE memory.
public enum VisionWorkerServer {
    public static func run(idleTimeoutSeconds: TimeInterval = 45) -> Int32 {
        Darwin.signal(SIGPIPE, SIG_IGN)
        VisionWorkerCodec.suppressSigPipe(on: STDOUT_FILENO)
        return run(
            inputFD: STDIN_FILENO,
            outputFD: STDOUT_FILENO,
            idleTimeoutSeconds: idleTimeoutSeconds
        )
    }

    internal static func run(
        inputFD: Int32,
        outputFD: Int32,
        idleTimeoutSeconds: TimeInterval
    ) -> Int32 {
        VisionWorkerCodec.suppressSigPipe(on: outputFD)

        let timeoutMs: Int32 = {
            if !idleTimeoutSeconds.isFinite || idleTimeoutSeconds <= 0 {
                return 0
            }
            let ms = idleTimeoutSeconds * 1000.0
            if ms >= Double(Int32.max) {
                return Int32.max
            }
            return max(1, Int32(ms.rounded()))
        }()

        while true {
            var pfd = pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, timeoutMs)
            if rc == 0 {
                // Idle timeout reached: exit cleanly so OS reclaims Vision/Espresso/ANE memory.
                return 0
            }
            if rc < 0 {
                if errno == EINTR {
                    continue
                }
                return 1
            }

            if (pfd.revents & Int16(POLLNVAL)) != 0 || (pfd.revents & Int16(POLLERR)) != 0 {
                return 0
            }
            if (pfd.revents & Int16(POLLIN)) == 0 && (pfd.revents & Int16(POLLHUP)) != 0 {
                return 0
            }

            let header: VisionWorkerRequestHeader
            let payload: Data
            do {
                (header, payload) = try VisionWorkerCodec.readRequestFrame(from: inputFD)
            } catch VisionWorkerError.endOfFile {
                return 0
            } catch {
                let response = VisionWorkerResponse(ok: false, error: error.localizedDescription)
                try? VisionWorkerCodec.writeResponseFrame(to: outputFD, response: response)
                return 1
            }

            let response: VisionWorkerResponse = autoreleasepool {
                processRequest(header: header, payload: payload)
            }

            do {
                try VisionWorkerCodec.writeResponseFrame(to: outputFD, response: response)
            } catch {
                return 0
            }
        }
    }

    private static func processRequest(
        header: VisionWorkerRequestHeader,
        payload: Data
    ) -> VisionWorkerResponse {
        guard let cgImage = VisionWorkerCodec.makeCGImage(
            from: payload,
            width: header.width,
            height: header.height,
            bytesPerRow: header.bytesPerRow
        ) else {
            return VisionWorkerResponse(ok: false, error: "Invalid image payload.")
        }

        let backingStore = ImageBackingStore(
            cgImage: cgImage,
            scaleFactor: CGFloat(max(1.0, header.scaleFactor))
        )

        switch header.op {
        case .recognizeText:
            let result = runBlocking {
                try await VisionOCRService.inProcessRecognizeText(in: backingStore)
            }
            switch result {
            case .success(let ocrResult):
                return VisionWorkerResponse(ok: true, ocrResult: ocrResult)
            case .failure(let error):
                return VisionWorkerResponse(ok: false, error: error.localizedDescription)
            }

        case .scanRedaction:
            let config = header.config ?? .default
            let targetSize: CGSize?
            if let origW = header.originalWidth, let origH = header.originalHeight, origW > 0, origH > 0 {
                targetSize = CGSize(width: CGFloat(origW), height: CGFloat(origH))
            } else {
                targetSize = nil
            }
            let result = runBlocking {
                try await VisionOCRService.inProcessScanRedactionCandidates(
                    in: backingStore,
                    config: config,
                    targetImageSize: targetSize
                )
            }
            switch result {
            case .success(let candidates):
                return VisionWorkerResponse(
                    ok: true,
                    candidates: candidates.map(RedactionCandidateDTO.init(from:))
                )
            case .failure(let error):
                return VisionWorkerResponse(ok: false, error: error.localizedDescription)
            }
        }
    }

    private static func runBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) -> Result<T, Error> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        Task {
            let outcome: Result<T, Error>
            do {
                outcome = .success(try await operation())
            } catch {
                outcome = .failure(error)
            }
            box.withLock { $0 = outcome }
            semaphore.signal()
        }
        semaphore.wait()
        return box.withLock { $0 } ?? .failure(VisionWorkerError.workerFailed("No result returned."))
    }
}
