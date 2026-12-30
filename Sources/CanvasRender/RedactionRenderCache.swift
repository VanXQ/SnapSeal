import CanvasModel
import CoreGraphics
import Foundation
import os

/// Integer-quantized cache key for a redaction effect evaluated against a single `ImageBackingStore`.
public struct RedactionCacheKey: Hashable, Sendable {
    public let minX: Int
    public let minY: Int
    public let width: Int
    public let height: Int
    public let style: RedactionStyle

    public init(minX: Int, minY: Int, width: Int, height: Int, style: RedactionStyle) {
        self.minX = minX
        self.minY = minY
        self.width = width
        self.height = height
        self.style = style
    }
}

/// Thread-safe, bounded per-canvas cache for redaction computations
/// (`BackgroundColorSampler.medianBorderColor`, CPU block-mean mosaic, 3-pass `vImageTentConvolve_ARGB8888` blur).
/// Must be scoped to a single immutable `ImageBackingStore` and cleared on teardown.
public final class RedactionRenderCache: Sendable {
    public static let defaultMaxFilteredImageBytes: Int = 32 * 1024 * 1024

    private struct Storage: Sendable {
        var smartFillColors: [RedactionCacheKey: RGBAColor] = [:]
        var smartFillOrder: [RedactionCacheKey] = []
        var filteredImages: [RedactionCacheKey: CGImage] = [:]
        var filteredImageBytes: [RedactionCacheKey: Int] = [:]
        var filteredImageOrder: [RedactionCacheKey] = []
        var totalFilteredImageBytes: Int = 0
        var readOnlyDepth: Int = 0
        var hitCount: Int = 0
        var missCount: Int = 0
    }

    public let maxEntries: Int
    public let maxFilteredImageBytes: Int
    private let lock = OSAllocatedUnfairLock(initialState: Storage())

    public init(
        maxEntries: Int = 64,
        maxFilteredImageBytes: Int = RedactionRenderCache.defaultMaxFilteredImageBytes
    ) {
        self.maxEntries = max(1, maxEntries)
        self.maxFilteredImageBytes = max(1, maxFilteredImageBytes)
    }

    /// Executes `body` allowing cache reads while suppressing cache writes
    /// (prevents transient 120 Hz drag frames from evicting committed redactions or bloating RAM).
    internal func performReadOnly<T>(_ body: () throws -> T) rethrows -> T {
        lock.withLock { $0.readOnlyDepth += 1 }
        defer {
            lock.withLock { $0.readOnlyDepth = max(0, $0.readOnlyDepth - 1) }
        }
        return try body()
    }

    public func smartFillColor(for key: RedactionCacheKey) -> RGBAColor? {
        lock.withLock { storage in
            if let color = storage.smartFillColors[key] {
                storage.hitCount += 1
                Self.touch(key, in: &storage.smartFillOrder)
                return color
            }
            storage.missCount += 1
            return nil
        }
    }

    public func storeSmartFillColor(_ color: RGBAColor, for key: RedactionCacheKey) {
        lock.withLock { storage in
            guard storage.readOnlyDepth == 0 else { return }
            if storage.smartFillColors[key] != nil {
                storage.smartFillColors[key] = color
                Self.touch(key, in: &storage.smartFillOrder)
                return
            }
            while storage.smartFillColors.count >= maxEntries, !storage.smartFillOrder.isEmpty {
                let oldest = storage.smartFillOrder.removeFirst()
                storage.smartFillColors.removeValue(forKey: oldest)
            }
            storage.smartFillColors[key] = color
            storage.smartFillOrder.append(key)
        }
    }

    public func filteredImage(for key: RedactionCacheKey) -> CGImage? {
        lock.withLock { storage in
            if let image = storage.filteredImages[key] {
                storage.hitCount += 1
                Self.touch(key, in: &storage.filteredImageOrder)
                return image
            }
            storage.missCount += 1
            return nil
        }
    }

    public func storeFilteredImage(_ image: CGImage, for key: RedactionCacheKey) {
        let imageBytes = Self.estimatedByteSize(of: image)
        guard imageBytes > 0, imageBytes <= maxFilteredImageBytes else {
            return
        }

        lock.withLock { storage in
            guard storage.readOnlyDepth == 0 else { return }
            if let existingBytes = storage.filteredImageBytes[key] {
                storage.totalFilteredImageBytes = max(0, storage.totalFilteredImageBytes - existingBytes)
                storage.filteredImages.removeValue(forKey: key)
                storage.filteredImageBytes.removeValue(forKey: key)
                if let idx = storage.filteredImageOrder.firstIndex(of: key) {
                    storage.filteredImageOrder.remove(at: idx)
                }
            }

            while (storage.filteredImages.count >= maxEntries
                   || storage.totalFilteredImageBytes + imageBytes > maxFilteredImageBytes),
                  !storage.filteredImageOrder.isEmpty {
                let oldest = storage.filteredImageOrder.removeFirst()
                storage.filteredImages.removeValue(forKey: oldest)
                if let evictedBytes = storage.filteredImageBytes.removeValue(forKey: oldest) {
                    storage.totalFilteredImageBytes = max(0, storage.totalFilteredImageBytes - evictedBytes)
                }
            }

            storage.filteredImages[key] = image
            storage.filteredImageBytes[key] = imageBytes
            storage.filteredImageOrder.append(key)
            storage.totalFilteredImageBytes += imageBytes
        }
    }

    public func clear() {
        lock.withLock { storage in
            storage.smartFillColors.removeAll()
            storage.smartFillOrder.removeAll()
            storage.filteredImages.removeAll()
            storage.filteredImageBytes.removeAll()
            storage.filteredImageOrder.removeAll()
            storage.totalFilteredImageBytes = 0
        }
    }

    internal var cacheHitCount: Int {
        lock.withLock { $0.hitCount }
    }

    internal var cacheMissCount: Int {
        lock.withLock { $0.missCount }
    }

    internal var cachedSmartFillCount: Int {
        lock.withLock { $0.smartFillColors.count }
    }

    internal var cachedFilteredImageCount: Int {
        lock.withLock { $0.filteredImages.count }
    }

    internal var cachedFilteredImageBytes: Int {
        lock.withLock { $0.totalFilteredImageBytes }
    }

    private static func estimatedByteSize(of image: CGImage) -> Int {
        let minRow = image.width.multipliedReportingOverflow(by: 4)
        let rowBytes = minRow.overflow ? image.bytesPerRow : max(image.bytesPerRow, minRow.partialValue)
        let total = rowBytes.multipliedReportingOverflow(by: image.height)
        return total.overflow ? Int.max : max(0, total.partialValue)
    }

    private static func touch(_ key: RedactionCacheKey, in order: inout [RedactionCacheKey]) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }
}
