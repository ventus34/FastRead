import CoreGraphics
import Foundation

public actor ImageDocumentEngine {
    public let metadata: DocumentMetadata
    public let provider: AssetProvider
    public let cache: ImageCache

    private var dimensionsCache: [Int: PixelDimensions] = [:]
    private var widePageIndicesCache: Set<Int>?

    public init(
        url: URL,
        cache: ImageCache = ImageCache(),
        preScannedFolderImages: [FolderAssetProvider.ScannedImage]? = nil
    ) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw DocumentError.fileNotFound(resolved.path)
        }

        let provider: AssetProvider
        let format: DocumentFormat
        if isDir.boolValue {
            provider = try FolderAssetProvider(folderURL: resolved, preScanned: preScannedFolderImages)
            format = .imageFolder
        } else {
            provider = try CBZAssetProvider(cbzURL: resolved)
            format = .cbz
        }

        self.provider = provider
        self.cache = cache
        let title = resolved.deletingPathExtension().lastPathComponent
        self.metadata = DocumentMetadata(
            title: title.isEmpty ? resolved.lastPathComponent : title,
            format: format,
            pageCount: provider.entries.count,
            defaultDirection: .leftToRight,
            defaultLayout: .singlePage
        )
    }

    public nonisolated var pageCount: Int {
        provider.entries.count
    }

    public nonisolated func entry(at index: Int) -> AssetEntry? {
        guard provider.entries.indices.contains(index) else { return nil }
        return provider.entries[index]
    }

    public nonisolated func locator(forPage index: Int) -> ReadingLocator {
        let safeIdx = max(0, min(max(0, pageCount - 1), index))
        let assetID = entry(at: safeIdx)?.relativePath ?? ""
        return .image(assetID: assetID, fallbackIndex: safeIdx)
    }

    public nonisolated func resolvePageIndex(for locator: ReadingLocator) -> Int {
        switch locator {
        case .image(let assetID, let fallbackIndex):
            if let matched = provider.entries.firstIndex(where: { $0.relativePath == assetID }) {
                return matched
            }
            return max(0, min(max(0, pageCount - 1), fallbackIndex))
        default:
            return 0
        }
    }

    public func rawData(at index: Int) throws -> Data {
        try provider.readRawData(at: index)
    }

    public func dimensions(at index: Int) throws -> PixelDimensions {
        if let cached = dimensionsCache[index] {
            return cached
        }
        let raw = try provider.readRawData(at: index)
        let dims = try ImageDecoder.readImageSize(data: raw)
        dimensionsCache[index] = dims
        return dims
    }

    public func isWideSpread(at index: Int) -> Bool {
        (try? dimensions(at: index).isWideSpread) ?? false
    }

    /// Scans image headers lazily (without full decoding) to identify wide double-page spreads.
    public func detectWidePages() -> Set<Int> {
        if let widePageIndicesCache {
            return widePageIndicesCache
        }
        var wide = Set<Int>()
        for idx in 0..<pageCount {
            if let dims = try? dimensions(at: idx), dims.isWideSpread {
                wide.insert(idx)
            }
        }
        widePageIndicesCache = wide
        return wide
    }

    public func decodedImage(at index: Int) throws -> CGImage {
        let key = "full:\(provider.rootURL.path)#\(index)"
        if let cached = cache.fullImage(forKey: key) {
            return cached
        }
        let raw = try provider.readRawData(at: index)
        let image = try ImageDecoder.decodeImage(data: raw)
        cache.setFullImage(image, forKey: key)
        return image
    }

    public func thumbnail(at index: Int, maxPixelSize: Int = 240) throws -> CGImage {
        let key = "thumb:\(provider.rootURL.path)#\(index)@\(maxPixelSize)"
        if let cached = cache.thumbnail(forKey: key) {
            return cached
        }
        let raw = try provider.readRawData(at: index)
        let thumb = try ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize)
        cache.setThumbnail(thumb, forKey: key)
        return thumb
    }

    public func prefetchImageIfNeeded(at index: Int) {
        let key = "full:\(provider.rootURL.path)#\(index)"
        if cache.fullImage(forKey: key) != nil { return }
        if let raw = try? provider.readRawData(at: index),
           let image = try? ImageDecoder.decodeImage(data: raw) {
            cache.setFullImage(image, forKey: key)
        }
    }
}
