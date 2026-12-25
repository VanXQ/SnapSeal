import AppKit
import ApplicationServices
import CanvasModel
import CoreGraphics
import Foundation
import ScreenCaptureKit

public struct CapturedDisplayFrame: Sendable {
    public let geometry: DisplayGeometry
    public let backingStore: ImageBackingStore

    public init(geometry: DisplayGeometry, backingStore: ImageBackingStore) {
        self.geometry = geometry
        self.backingStore = backingStore
    }
}

public struct CaptureSnapshot: Sendable {
    public let frames: [CapturedDisplayFrame]
    public let snapEngine: WindowSnapEngine
    public let accessibilityEnabled: Bool

    public init(
        frames: [CapturedDisplayFrame],
        snapEngine: WindowSnapEngine,
        accessibilityEnabled: Bool
    ) {
        self.frames = frames
        self.snapEngine = snapEngine
        self.accessibilityEnabled = accessibilityEnabled
    }
}

public enum CaptureError: Error, LocalizedError, Sendable, Equatable {
    case screenRecordingDenied
    case noDisplaysFound
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            return "Screen Recording permission is required to capture your displays."
        case .noDisplaysFound:
            return "No active displays were detected."
        case .captureFailed(let reason):
            return "Screen capture failed: \(reason)"
        }
    }
}

/// Wraps freshly-constructed, immutable ScreenCaptureKit inputs for a single display so
/// per-display captures can run concurrently without sharing mutable state under Swift 6.
private struct DisplayCaptureRequest: @unchecked Sendable {
    let index: Int
    let geometry: DisplayGeometry
    let filter: SCContentFilter
    let configuration: SCStreamConfiguration
}

public struct DisplayCaptureService: Sendable {
    public init() {}

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @MainActor
    public static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    public static func currentDisplayGeometries() -> [DisplayGeometry] {
        let screens = NSScreen.screens
        guard let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first else {
            return []
        }
        let primaryHeight = primary.frame.height
        return screens.compactMap { screen in
            guard let idNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return DisplayGeometry(
                displayID: CGDirectDisplayID(idNumber.uint32Value),
                appKitFrame: screen.frame,
                scaleFactor: screen.backingScaleFactor,
                primaryDisplayHeight: primaryHeight
            )
        }
    }

    internal static func mapCaptureError(_ error: Error) -> Error {
        if error is CancellationError || error is CaptureError {
            return error
        }
        if let scError = error as? SCStreamError, scError.code == .userDeclined {
            return CaptureError.screenRecordingDenied
        }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue {
            return CaptureError.screenRecordingDenied
        }
        return CaptureError.captureFailed(error.localizedDescription)
    }

    /// Captures all connected displays at native HiDPI resolution concurrently, excluding only SnapSeal overlay windows
    /// so desktop pin panels remain visible in the frozen frame.
    public func captureAllDisplays(excludingOverlayWindowIDs excludedIDs: Set<CGWindowID>) async throws -> CaptureSnapshot {
        guard Self.hasScreenRecordingPermission() else {
            throw CaptureError.screenRecordingDenied
        }

        let geometries = await MainActor.run { Self.currentDisplayGeometries() }
        guard !geometries.isEmpty else {
            throw CaptureError.noDisplaysFound
        }

        let snapEngine = WindowSnapEngine.snapshotVisibleWindows(excluding: excludedIDs)
        let axEnabled = AXIsProcessTrusted()

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw Self.mapCaptureError(error)
        }

        let scDisplaysByID = Dictionary(
            shareable.displays.map { ($0.displayID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let excludedSCWindows = shareable.windows.filter { excludedIDs.contains($0.windowID) }

        let requests: [DisplayCaptureRequest] = geometries.enumerated().compactMap { index, geometry in
            guard let scDisplay = scDisplaysByID[geometry.displayID] else { return nil }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
            let config = SCStreamConfiguration()
            config.width = max(1, Int(geometry.pixelSize.width))
            config.height = max(1, Int(geometry.pixelSize.height))
            config.captureResolution = .best
            config.scalesToFit = false
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            return DisplayCaptureRequest(
                index: index,
                geometry: geometry,
                filter: filter,
                configuration: config
            )
        }

        var indexedFrames: [(Int, CapturedDisplayFrame)] = []
        indexedFrames.reserveCapacity(requests.count)

        do {
            try await withThrowingTaskGroup(of: (Int, CapturedDisplayFrame).self) { group in
                for request in requests {
                    group.addTask {
                        let cgImage = try await SCScreenshotManager.captureImage(
                            contentFilter: request.filter,
                            configuration: request.configuration
                        )
                        // Derive true scale factor from captured physical pixels vs AppKit logical points
                        let actualScale = max(1.0, CGFloat(cgImage.width) / max(1.0, request.geometry.appKitFrame.width))
                        let normalizedGeometry = DisplayGeometry(
                            displayID: request.geometry.displayID,
                            appKitFrame: request.geometry.appKitFrame,
                            scaleFactor: actualScale,
                            primaryDisplayHeight: request.geometry.primaryDisplayHeight
                        )
                        let backing = ImageBackingStore(cgImage: cgImage, scaleFactor: actualScale)
                        return (request.index, CapturedDisplayFrame(geometry: normalizedGeometry, backingStore: backing))
                    }
                }

                for try await item in group {
                    indexedFrames.append(item)
                }
            }
        } catch {
            throw Self.mapCaptureError(error)
        }

        let frames = indexedFrames.sorted { $0.0 < $1.0 }.map(\.1)
        guard !frames.isEmpty else {
            throw CaptureError.noDisplaysFound
        }

        return CaptureSnapshot(
            frames: frames,
            snapEngine: snapEngine,
            accessibilityEnabled: axEnabled
        )
    }
}
