import CoreGraphics
import Foundation

public actor ImageDocumentEngine {
    public let metadata: DocumentMetadata
    public let provider: AssetProvider
    public let cache: ImageCache
    public let toc: [TOCItem]
    public let comicInfo: ComicInfo?
    public let comicInfoWidePages: Set<Int>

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
        let comicInfo: ComicInfo?

        if isDir.boolValue {
            let folderProvider = try FolderAssetProvider(folderURL: resolved, preScanned: preScannedFolderImages)
            provider = folderProvider
            format = .imageFolder
            comicInfo = folderProvider.comicInfo
        } else {
            let ext = resolved.pathExtension.lowercased()
            switch ext {
            case "cbr", "rar":
                let libProvider = try LibArchiveAssetProvider(url: resolved)
                provider = libProvider
                format = .cbr
                comicInfo = libProvider.comicInfo
            case "cb7", "7z":
                let libProvider = try LibArchiveAssetProvider(url: resolved)
                provider = libProvider
                format = .cb7
                comicInfo = libProvider.comicInfo
            default:
                let cbzProvider = try CBZAssetProvider(cbzURL: resolved)
                provider = cbzProvider
                format = .cbz
                comicInfo = cbzProvider.comicInfo
            }
        }

        self.provider = provider
        self.cache = cache
        self.comicInfo = comicInfo

        let fallbackTitle = resolved.deletingPathExtension().lastPathComponent
        let title = (comicInfo?.title?.isEmpty == false)
            ? comicInfo!.title!
            : (fallbackTitle.isEmpty ? resolved.lastPathComponent : fallbackTitle)

        self.metadata = DocumentMetadata(
            title: title,
            author: comicInfo?.author,
            language: comicInfo?.language,
            series: comicInfo?.series,
            volume: comicInfo?.volume ?? comicInfo?.number,
            summary: comicInfo?.summary,
            format: format,
            pageCount: provider.entries.count,
            defaultDirection: comicInfo?.isMangaRTL == true ? .rightToLeft : .leftToRight,
            defaultLayout: .singlePage
        )

        let pageCount = provider.entries.count
        var validWide = Set<Int>()
        if let rawWide = comicInfo?.widePageIndices {
            for idx in rawWide where idx >= 0 && idx < pageCount {
                validWide.insert(idx)
            }
        }
        self.comicInfoWidePages = validWide

        var tocItems: [TOCItem] = []
        if let bookmarks = comicInfo?.bookmarks {
            for bm in bookmarks where bm.pageIndex >= 0 && bm.pageIndex < pageCount {
                let assetID = provider.entries[bm.pageIndex].relativePath
                tocItems.append(
                    TOCItem(
                        id: "comicinfo-\(bm.pageIndex)-\(bm.title)",
                        title: bm.title,
                        locator: .image(assetID: assetID, fallbackIndex: bm.pageIndex)
                    )
                )
            }
        }
        self.toc = tocItems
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
        let dims: PixelDimensions
        if let folderProvider = provider as? FolderAssetProvider,
           let fileURL = folderProvider.fileURL(at: index) {
            dims = try ImageDecoder.readImageSize(url: fileURL)
        } else {
            let raw = try provider.readRawData(at: index)
            dims = try ImageDecoder.readImageSize(data: raw)
        }
        dimensionsCache[index] = dims
        return dims
    }

    public func technicalInfo(at index: Int) -> ImageTechnicalInfo? {
        if let folderProvider = provider as? FolderAssetProvider,
           let fileURL = folderProvider.fileURL(at: index) {
            return ImageDecoder.inspectImageInfo(url: fileURL)
        }
        guard let raw = try? provider.readRawData(at: index) else { return nil }
        return ImageDecoder.inspectImageInfo(data: raw)
    }

    public func isWideSpread(at index: Int) -> Bool {
        if comicInfoWidePages.contains(index) { return true }
        return (try? dimensions(at: index).isWideSpread) ?? false
    }

    /// Scans image headers lazily (without full decoding) to identify wide double-page spreads.
    public func detectWidePages() -> Set<Int> {
        if let widePageIndicesCache {
            return widePageIndicesCache
        }
        var wide = comicInfoWidePages
        for idx in 0..<pageCount {
            if Task.isCancelled { return wide }
            if let dims = try? dimensions(at: idx), dims.isWideSpread {
                wide.insert(idx)
            }
        }
        if !Task.isCancelled {
            widePageIndicesCache = wide
        }
        return wide
    }

    public func computeUniformWhiteMarginCropRect(sampleIndices: [Int]) -> CGRect? {
        var unionRect: CGRect?
        for idx in sampleIndices where idx >= 0 && idx < pageCount {
            if Task.isCancelled { return nil }
            // Sample downscaled thumbnails to avoid decoding 12 full-res pages or evicting active reader images.
            guard let img = try? thumbnail(at: idx, maxPixelSize: 600) else { continue }
            let rect = ImageDecoder.detectWhiteMarginCropRect(for: img)
            unionRect = unionRect.map { $0.union(rect) } ?? rect
        }
        return unionRect?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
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
