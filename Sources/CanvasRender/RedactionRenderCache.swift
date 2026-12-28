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
    private struct Storage: Sendable {
        var smartFillColors: [RedactionCacheKey: RGBAColor] = [:]
        var smartFillOrder: [RedactionCacheKey] = []
        var filteredImages: [RedactionCacheKey: CGImage] = [:]
        var filteredImageOrder: [RedactionCacheKey] = []
        var hitCount: Int = 0
        var missCount: Int = 0
    }

    public let maxEntries: Int
    private let lock = OSAllocatedUnfairLock(initialState: Storage())

    public init(maxEntries: Int = 64) {
        self.maxEntries = max(1, maxEntries)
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
        lock.withLock { storage in
            if storage.filteredImages[key] != nil {
                storage.filteredImages[key] = image
                Self.touch(key, in: &storage.filteredImageOrder)
                return
            }
            while storage.filteredImages.count >= maxEntries, !storage.filteredImageOrder.isEmpty {
                let oldest = storage.filteredImageOrder.removeFirst()
                storage.filteredImages.removeValue(forKey: oldest)
            }
            storage.filteredImages[key] = image
            storage.filteredImageOrder.append(key)
        }
    }

    public func clear() {
        lock.withLock { storage in
            storage.smartFillColors.removeAll()
            storage.smartFillOrder.removeAll()
            storage.filteredImages.removeAll()
            storage.filteredImageOrder.removeAll()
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

    private static func touch(_ key: RedactionCacheKey, in order: inout [RedactionCacheKey]) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }
}
