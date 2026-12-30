import CanvasModel
import CoreGraphics
import Darwin
import Foundation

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
        guard let extracted = extractPremultipliedRGBABytes(from: cgImage, maxEdge: nil) else {
            return nil
        }
        return (extracted.data, extracted.bytesPerRow)
    }

    /// Extracts premultiplied sRGB RGBA8888 bytes in a single `CGContext` pass, optionally
    /// downscaling proportionally so the longest edge is at most `maxEdge` pixels.
    public static func extractPremultipliedRGBABytes(
        from cgImage: CGImage,
        maxEdge: CGFloat?
    ) -> (data: Data, width: Int, height: Int, bytesPerRow: Int)? {
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let targetWidth: Int
        let targetHeight: Int
        let needsDownscale: Bool
        let longest = max(srcWidth, srcHeight)
        if let maxEdge, maxEdge.isFinite, maxEdge > 0, CGFloat(longest) > maxEdge {
            let scale = maxEdge / CGFloat(longest)
            targetWidth = max(1, Int((CGFloat(srcWidth) * scale).rounded()))
            targetHeight = max(1, Int((CGFloat(srcHeight) * scale).rounded()))
            needsDownscale = (targetWidth != srcWidth || targetHeight != srcHeight)
        } else {
            targetWidth = srcWidth
            targetHeight = srcHeight
            needsDownscale = false
        }

        let (bytesPerRow, rowOverflow) = targetWidth.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow > 0 else { return nil }
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: targetHeight)
        guard !totalOverflow, totalBytes > 0, totalBytes <= maxPayloadBytes else { return nil }

        var data = Data(count: totalBytes)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let rendered: Bool = data.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: targetWidth,
                      height: targetHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            context.interpolationQuality = needsDownscale ? .high : .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            return true
        }

        guard rendered else { return nil }
        return (data, targetWidth, targetHeight, bytesPerRow)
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
