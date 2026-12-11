import CoreGraphics
import Foundation

private final class CachedCGImageBox: NSObject {
    let image: CGImage
    init(_ image: CGImage) {
        self.image = image
    }
}

public final class ImageCache: @unchecked Sendable {
    private let fullCache = NSCache<NSString, CachedCGImageBox>()
    private let thumbCache = NSCache<NSString, CachedCGImageBox>()

    public var fullMemoryBudgetBytes: Int { fullCache.totalCostLimit }
    public var thumbnailMemoryBudgetBytes: Int { thumbCache.totalCostLimit }

    public init(
        fullMemoryBudgetBytes: Int = 256 * 1024 * 1024,
        thumbnailMemoryBudgetBytes: Int = 64 * 1024 * 1024
    ) {
        fullCache.totalCostLimit = max(1024 * 1024, fullMemoryBudgetBytes)
        fullCache.countLimit = 48
        thumbCache.totalCostLimit = max(512 * 1024, thumbnailMemoryBudgetBytes)
        thumbCache.countLimit = 400
    }

    public func fullImage(forKey key: String) -> CGImage? {
        fullCache.object(forKey: key as NSString)?.image
    }

    public func setFullImage(_ image: CGImage, forKey key: String) {
        let cost = Self.bitmapByteCost(of: image)
        fullCache.setObject(CachedCGImageBox(image), forKey: key as NSString, cost: cost)
    }

    public func thumbnail(forKey key: String) -> CGImage? {
        thumbCache.object(forKey: key as NSString)?.image
    }

    public func setThumbnail(_ image: CGImage, forKey key: String) {
        let cost = Self.bitmapByteCost(of: image)
        thumbCache.setObject(CachedCGImageBox(image), forKey: key as NSString, cost: cost)
    }

    public func clearAll() {
        fullCache.removeAllObjects()
        thumbCache.removeAllObjects()
    }

    public static func bitmapByteCost(of image: CGImage) -> Int {
        max(1, image.bytesPerRow * image.height)
    }
}

public actor PrefetchCoordinator {
    private var activeTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    public init() {}

    public func schedulePrefetch(
        around centerIndex: Int,
        pageCount: Int,
        direction: ReadingDirection,
        radiusAhead: Int = 3,
        radiusBehind: Int = 1,
        loader: @escaping @Sendable (Int) async -> Void
    ) {
        activeTask?.cancel()
        generation &+= 1
        guard pageCount > 0 else { return }

        var targets: [Int] = []
        let forwardStep = 1
        for offset in 1...max(1, radiusAhead) {
            let idx = centerIndex + (offset * forwardStep)
            if idx >= 0 && idx < pageCount { targets.append(idx) }
        }
        for offset in 1...max(1, radiusBehind) {
            let idx = centerIndex - offset
            if idx >= 0 && idx < pageCount { targets.append(idx) }
        }
        _ = direction // logical index advances forward for both LTR and RTL

        activeTask = Task.detached(priority: .utility) {
            for idx in targets {
                if Task.isCancelled { return }
                await loader(idx)
            }
        }
    }

    public func cancelAll() {
        activeTask?.cancel()
        activeTask = nil
    }
}
