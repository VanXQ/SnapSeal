import AppKit
import ApplicationServices
import CanvasModel
import CoreGraphics
import Foundation
import os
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

/// Wraps an immutable `SCDisplay` reference for thread-safe caching across captures under Swift 6.
private final class SCDisplayBox: @unchecked Sendable {
    let display: SCDisplay

    init(_ display: SCDisplay) {
        self.display = display
    }
}

/// Keeps the notification observer token alive for the lifetime of `SCDisplayCache.shared`.
private final class ScreenObserverTokenBox: @unchecked Sendable {
    let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }
}

/// Thread-safe cache of `SCDisplay` handles keyed by `CGDirectDisplayID`.
/// Eliminates the ~100-150 ms `SCShareableContent.excludingDesktopWindows` IPC on warm captures
/// when no overlay windows need to be excluded.
private final class SCDisplayCache: Sendable {
    static let shared = SCDisplayCache()

    private let lock = OSAllocatedUnfairLock<[CGDirectDisplayID: SCDisplayBox]?>(initialState: nil)
    private let screenObserver: ScreenObserverTokenBox

    private init() {
        let stateLock = lock
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { _ in
            stateLock.withLock { $0 = nil }
        }
        self.screenObserver = ScreenObserverTokenBox(token)
    }

    func cachedDisplays(matching displayIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID: SCDisplayBox]? {
        let requestedSet = Set(displayIDs)
        guard !requestedSet.isEmpty else { return nil }
        return lock.withLock { cached in
            guard let existing = cached else { return nil }
            if existing.count != requestedSet.count || !requestedSet.allSatisfy({ existing[$0] != nil }) {
                cached = nil
                return nil
            }
            return existing
        }
    }

    func store(_ displays: [SCDisplay]) {
        let map = Dictionary(
            displays.map { ($0.displayID, SCDisplayBox($0)) },
            uniquingKeysWith: { first, _ in first }
        )
        lock.withLock { $0 = map.isEmpty ? nil : map }
    }

    func invalidate() {
        lock.withLock { $0 = nil }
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

    /// Invalidates the cached `SCDisplay` map (for example, on display topology changes).
    public static func invalidateDisplayCache() {
        SCDisplayCache.shared.invalidate()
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
        try await captureDisplaysProgressively(
            excludingOverlayWindowIDs: excludedIDs,
            prioritizingDisplayID: nil,
            onDisplayCaptured: nil
        )
    }

    /// Captures all connected displays progressively, submitting `prioritizingDisplayID` first
    /// and invoking `onDisplayCaptured` as each display frame completes.
    public func captureDisplaysProgressively(
        excludingOverlayWindowIDs excludedIDs: Set<CGWindowID>,
        prioritizingDisplayID: CGDirectDisplayID? = nil,
        onDisplayCaptured: (@Sendable (CapturedDisplayFrame, WindowSnapEngine, Bool) async -> Void)? = nil
    ) async throws -> CaptureSnapshot {
        guard Self.hasScreenRecordingPermission() else {
            throw CaptureError.screenRecordingDenied
        }

        let geometries = await MainActor.run { Self.currentDisplayGeometries() }
        guard !geometries.isEmpty else {
            throw CaptureError.noDisplaysFound
        }

        let indexedGeometries = Array(geometries.enumerated())
        let orderedGeometries: [(offset: Int, element: DisplayGeometry)]
        if let prioritizingDisplayID {
            orderedGeometries = indexedGeometries.sorted { lhs, rhs in
                let lhsPriority = (lhs.element.displayID == prioritizingDisplayID)
                let rhsPriority = (rhs.element.displayID == prioritizingDisplayID)
                if lhsPriority != rhsPriority {
                    return lhsPriority
                }
                return lhs.offset < rhs.offset
            }
        } else {
            orderedGeometries = indexedGeometries
        }

        async let snapEngineTask = Self.snapshotWindowsOffMain(excluding: excludedIDs)
        async let axEnabledTask = Self.checkAccessibilityOffMain()
        async let displayResolutionTask = Self.resolveCaptureRequests(
            geometries: geometries,
            orderedGeometries: orderedGeometries,
            excludingOverlayWindowIDs: excludedIDs
        )

        let (usedCachedDisplays, requests) = try await displayResolutionTask
        let snapEngine = await snapEngineTask
        let axEnabled = await axEnabledTask

        var indexedFrames: [Int: CapturedDisplayFrame] = [:]
        indexedFrames.reserveCapacity(requests.count)

        do {
            try await withThrowingTaskGroup(of: (Int, CapturedDisplayFrame).self) { group in
                for request in requests {
                    group.addTask {
                        try await Self.captureSingleDisplay(request)
                    }
                }

                for try await (index, frame) in group {
                    try Task.checkCancellation()
                    indexedFrames[index] = frame
                    if let onDisplayCaptured {
                        await onDisplayCaptured(frame, snapEngine, axEnabled)
                    }
                }
            }
        } catch {
            let mapped = Self.mapCaptureError(error)
            let isRetryableStaleCacheError = usedCachedDisplays
                && !Task.isCancelled
                && !(mapped is CancellationError)
                && (mapped as? CaptureError) != .screenRecordingDenied

            guard isRetryableStaleCacheError else {
                throw mapped
            }

            SCDisplayCache.shared.invalidate()
            let freshShareable: SCShareableContent
            do {
                freshShareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            } catch {
                throw Self.mapCaptureError(error)
            }
            try Task.checkCancellation()
            SCDisplayCache.shared.store(freshShareable.displays)

            let freshDisplaysByID = Dictionary(
                freshShareable.displays.map { ($0.displayID, SCDisplayBox($0)) },
                uniquingKeysWith: { first, _ in first }
            )
            let remainingGeometries = orderedGeometries.filter { indexedFrames[$0.offset] == nil }
            let retryRequests = Self.buildRequests(
                orderedGeometries: remainingGeometries,
                scDisplaysByID: freshDisplaysByID,
                excludedSCWindows: []
            )

            do {
                try await withThrowingTaskGroup(of: (Int, CapturedDisplayFrame).self) { group in
                    for request in retryRequests {
                        group.addTask {
                            try await Self.captureSingleDisplay(request)
                        }
                    }

                    for try await (index, frame) in group {
                        try Task.checkCancellation()
                        indexedFrames[index] = frame
                        if let onDisplayCaptured {
                            await onDisplayCaptured(frame, snapEngine, axEnabled)
                        }
                    }
                }
            } catch {
                throw Self.mapCaptureError(error)
            }
        }

        let frames = indexedFrames.sorted { $0.key < $1.key }.map(\.value)
        guard !frames.isEmpty else {
            throw CaptureError.noDisplaysFound
        }

        return CaptureSnapshot(
            frames: frames,
            snapEngine: snapEngine,
            accessibilityEnabled: axEnabled
        )
    }

    // MARK: - Private Helpers

    private static func resolveCaptureRequests(
        geometries: [DisplayGeometry],
        orderedGeometries: [(offset: Int, element: DisplayGeometry)],
        excludingOverlayWindowIDs excludedIDs: Set<CGWindowID>
    ) async throws -> (usedCachedDisplays: Bool, requests: [DisplayCaptureRequest]) {
        if excludedIDs.isEmpty,
           let cachedDisplays = SCDisplayCache.shared.cachedDisplays(matching: geometries.map(\.displayID)) {
            return (
                true,
                buildRequests(
                    orderedGeometries: orderedGeometries,
                    scDisplaysByID: cachedDisplays,
                    excludedSCWindows: []
                )
            )
        }

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw mapCaptureError(error)
        }
        SCDisplayCache.shared.store(shareable.displays)
        let scDisplaysByID = Dictionary(
            shareable.displays.map { ($0.displayID, SCDisplayBox($0)) },
            uniquingKeysWith: { first, _ in first }
        )
        let excludedSCWindows = shareable.windows.filter { excludedIDs.contains($0.windowID) }
        return (
            false,
            buildRequests(
                orderedGeometries: orderedGeometries,
                scDisplaysByID: scDisplaysByID,
                excludedSCWindows: excludedSCWindows
            )
        )
    }

    private static func snapshotWindowsOffMain(excluding excludedIDs: Set<CGWindowID>) async -> WindowSnapEngine {
        WindowSnapEngine.snapshotVisibleWindows(excluding: excludedIDs)
    }

    private static func checkAccessibilityOffMain() async -> Bool {
        AXIsProcessTrusted()
    }

    private static func buildRequests(
        orderedGeometries: [(offset: Int, element: DisplayGeometry)],
        scDisplaysByID: [CGDirectDisplayID: SCDisplayBox],
        excludedSCWindows: [SCWindow]
    ) -> [DisplayCaptureRequest] {
        orderedGeometries.compactMap { index, geometry in
            guard let scDisplay = scDisplaysByID[geometry.displayID]?.display else { return nil }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
            let config = SCStreamConfiguration()
            config.width = max(1, Int(geometry.pixelSize.width))
            config.height = max(1, Int(geometry.pixelSize.height))
            config.captureResolution = .best
            config.scalesToFit = false
            config.showsCursor = false
            config.capturesAudio = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            return DisplayCaptureRequest(
                index: index,
                geometry: geometry,
                filter: filter,
                configuration: config
            )
        }
    }

    private static func captureSingleDisplay(_ request: DisplayCaptureRequest) async throws -> (Int, CapturedDisplayFrame) {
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
