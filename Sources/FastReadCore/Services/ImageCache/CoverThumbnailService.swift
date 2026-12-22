import CoreGraphics
import CryptoKit
import Foundation
@preconcurrency import PDFKit

public actor CoverThumbnailService {
    public static let shared = CoverThumbnailService()

    private let cacheDirectory: URL
    private let memoryCache = NSCache<NSString, NSData>()
    private var inFlight: [String: Task<Data?, Never>] = [:]
    private let maxConcurrentExtractions = 4
    private var activeExtractions = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var writesSincePrune = 0

    public init(cacheDirectory: URL? = nil) {
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.cacheDirectory = caches
                .appendingPathComponent("FastRead", isDirectory: true)
                .appendingPathComponent("covers", isDirectory: true)
        }
        memoryCache.totalCostLimit = 48 * 1024 * 1024
        memoryCache.countLimit = 200
    }

    public func coverImageData(for url: URL, maxPixelSize: Int = 240) async -> Data? {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let cacheKey = await computeCacheKey(for: resolved, maxPixelSize: maxPixelSize) else {
            return nil
        }

        if let mem = memoryCache.object(forKey: cacheKey as NSString) {
            return mem as Data
        }

        let diskURL = cacheDirectory.appendingPathComponent("\(cacheKey).jpg")
        if let diskData = try? Data(contentsOf: diskURL), !diskData.isEmpty {
            memoryCache.setObject(diskData as NSData, forKey: cacheKey as NSString, cost: diskData.count)
            return diskData
        }

        if let existing = inFlight[cacheKey] {
            return await existing.value
        }

        let task = Task.detached(priority: .utility) { () -> Data? in
            await self.acquireSlot()
            defer { Task { await self.releaseSlot() } }
            guard let cg = Self.extractCoverCGImage(url: resolved, maxPixelSize: maxPixelSize) else {
                return nil
            }
            return try? ExportService.encodeImage(cg, format: .jpeg, jpegQuality: 0.84)
        }
        inFlight[cacheKey] = task
        let generated = await task.value
        inFlight.removeValue(forKey: cacheKey)

        if let generated, !generated.isEmpty {
            memoryCache.setObject(generated as NSData, forKey: cacheKey as NSString, cost: generated.count)
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? generated.write(to: diskURL, options: .atomic)
            writesSincePrune += 1
            if writesSincePrune >= 20 {
                writesSincePrune = 0
                pruneDiskCacheIfNeeded()
            }
        }
        return generated
    }

    private func acquireSlot() async {
        if activeExtractions < maxConcurrentExtractions {
            activeExtractions += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeExtractions = max(0, activeExtractions - 1)
        }
    }

    private func pruneDiskCacheIfNeeded(maxFiles: Int = 500, maxBytes: UInt64 = 100 * 1024 * 1024) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return
        }
        var items: [(url: URL, size: UInt64, date: Date)] = []
        var totalSize: UInt64 = 0
        for file in files where file.pathExtension == "jpg" {
            guard let vals = try? file.resourceValues(forKeys: Set(keys)), vals.isRegularFile == true else { continue }
            let sz = UInt64(max(0, vals.fileSize ?? 0))
            let dt = vals.contentModificationDate ?? .distantPast
            items.append((file, sz, dt))
            totalSize += sz
        }
        guard items.count > maxFiles || totalSize > maxBytes else { return }
        items.sort { $0.date < $1.date }
        var remainingCount = items.count
        var remainingBytes = totalSize
        for item in items {
            if remainingCount <= maxFiles && remainingBytes <= maxBytes { break }
            try? fm.removeItem(at: item.url)
            remainingCount -= 1
            remainingBytes = remainingBytes >= item.size ? (remainingBytes - item.size) : 0
        }
    }

    private func computeCacheKey(for resolved: URL, maxPixelSize: Int) async -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            return nil
        }
        if isDir.boolValue {
            return await Task.detached(priority: .utility) {
                Self.computeDirectoryCacheKey(for: resolved, maxPixelSize: maxPixelSize)
            }.value
        }
        return Self.computeRegularFileCacheKey(for: resolved, maxPixelSize: maxPixelSize)
    }

    private static func computeRegularFileCacheKey(for resolved: URL, maxPixelSize: Int) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path) else {
            return nil
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let raw = "\(resolved.path)|\(size)|\(mtime)|\(maxPixelSize)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func computeDirectoryCacheKey(for resolved: URL, maxPixelSize: Int) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path) else {
            return nil
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        var extra = ""
        if let scanned = try? FolderAssetProvider.scanImages(in: resolved),
           let first = scanned.first {
            extra = "|\(first.entry.relativePath)|\(first.entry.byteSize)|\(first.modificationTimestamp)"
        }
        let raw = "\(resolved.path)|\(size)|\(mtime)|\(maxPixelSize)\(extra)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func extractCoverCGImage(url: URL, maxPixelSize: Int) -> CGImage? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return nil
        }

        if isDir.boolValue {
            guard let provider = try? FolderAssetProvider(folderURL: url),
                  let raw = try? provider.readRawData(at: 0) else { return nil }
            return try? ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize)
        }

        switch url.pathExtension.lowercased() {
        case "cbz", "zip":
            guard let provider = try? CBZAssetProvider(cbzURL: url),
                  let raw = try? provider.readRawData(at: 0) else { return nil }
            return try? ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize)

        case "cbr", "rar", "cb7", "7z":
            guard let provider = try? LibArchiveAssetProvider(url: url),
                  let raw = try? provider.readRawData(at: 0) else { return nil }
            return try? ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize)

        case "pdf":
            guard let pdf = PDFDocument(url: url),
                  !pdf.isLocked,
                  let page = pdf.page(at: 0) else { return nil }
            let bounds = page.bounds(for: .cropBox)
            let rot = ((page.rotation % 360) + 360) % 360
            let sizePt = (rot == 90 || rot == 270)
                ? CGSize(width: bounds.height, height: bounds.width)
                : bounds.size
            let maxPt = max(1.0, max(sizePt.width, sizePt.height))
            let scale = Double(max(32, maxPixelSize)) / maxPt
            let pixelW = max(1, Int((sizePt.width * scale).rounded()))
            let pixelH = max(1, Int((sizePt.height * scale).rounded()))
            guard (try? ImageDecoder.validateDimensions(width: pixelW, height: pixelH)) != nil else { return nil }
            guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                    data: nil,
                    width: pixelW,
                    height: pixelH,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: srgb,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
            ctx.saveGState()
            ctx.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: ctx)
            ctx.restoreGState()
            return ctx.makeImage()

        case "epub":
            guard let epub = try? EPUBDocumentEngine(url: url) else { return nil }
            let pkg = epub.package
            if let coverHref = pkg.coverHref,
               let entry = epub.archive.entry(for: coverHref),
               let raw = try? epub.archive.readEntryData(entry),
               let thumb = try? ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize) {
                return thumb
            }
            for item in pkg.spine {
                if let path = item.directImageAssetPath,
                   let entry = epub.archive.entry(for: path),
                   let raw = try? epub.archive.readEntryData(entry),
                   let thumb = try? ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize) {
                    return thumb
                }
            }
            // Fallback: first image in manifest or first spine XHTML image ref
            for item in pkg.spine {
                if let entry = epub.archive.entry(for: item.href),
                   let data = try? epub.archive.readEntryData(entry),
                   let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                    for ref in EPUBParser.extractImageReferences(fromHTML: html) {
                        if let resolvedPath = EPUBSanitizer.resolvePath(ref, relativeTo: item.href),
                           let imgEntry = epub.archive.entry(for: resolvedPath),
                           let raw = try? epub.archive.readEntryData(imgEntry),
                           let thumb = try? ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize) {
                            return thumb
                        }
                    }
                }
            }
            return nil

        default:
            return nil
        }
    }
}
