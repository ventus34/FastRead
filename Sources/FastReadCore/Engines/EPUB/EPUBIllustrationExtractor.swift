import CryptoKit
import Foundation

public enum EPUBIllustrationExtractor {
    private struct CachedAssetMetadata {
        let dimensions: PixelDimensions
        let byteSize: UInt64
        let sha256: String
    }

    /// Lightweight count of referenced illustration occurrences across the spine without reading or hashing image payloads.
    public static func countIllustrationReferences(package: EPUBPackage, archive: ZIPArchive) -> Int {
        var count = 0
        for spineItem in package.spine {
            if SupportedImageFormats.isImagePath(spineItem.href),
               archive.entry(for: spineItem.href) != nil {
                count += 1
                continue
            }
            guard let entry = archive.entry(for: spineItem.href),
                  let data = try? archive.readEntryData(entry),
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                continue
            }
            for ref in EPUBParser.extractImageReferences(fromHTML: html) {
                if let resolved = EPUBSanitizer.resolvePath(ref, relativeTo: spineItem.href),
                   SupportedImageFormats.isImagePath(resolved),
                   archive.entry(for: resolved) != nil {
                    count += 1
                }
            }
        }
        return count
    }

    /// Scans spine XHTML documents in reading order to collect all referenced image assets
    /// with dimensions, SHA-256 hash, and chapter context, without recompressing or decoding pixels.
    public static func extractIllustrations(package: EPUBPackage, archive: ZIPArchive) -> [IllustrationItem] {
        var results: [IllustrationItem] = []
        var occurrenceCounter = 0
        var assetMetaByPath: [String: CachedAssetMetadata] = [:]

        let chapterTitleByHref = buildChapterTitleLookup(from: package.toc)

        for spineItem in package.spine {
            if SupportedImageFormats.isImagePath(spineItem.href),
               let entry = archive.entry(for: spineItem.href) {
                occurrenceCounter += 1
                if let item = buildItem(
                    archivePath: entry.path,
                    entry: entry,
                    archive: archive,
                    chapterIndex: spineItem.index,
                    chapterTitle: chapterTitleByHref[spineItem.href] ?? "Section \(spineItem.index + 1)",
                    occurrenceIndex: occurrenceCounter,
                    chapterHref: spineItem.href,
                    assetMetaCache: &assetMetaByPath
                ) {
                    results.append(item)
                }
                continue
            }

            guard let entry = archive.entry(for: spineItem.href),
                  let data = try? archive.readEntryData(entry),
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                continue
            }

            let refs = EPUBParser.extractImageReferences(fromHTML: html)
            let chapterTitle = chapterTitleByHref[spineItem.href] ?? "Section \(spineItem.index + 1)"

            for ref in refs {
                guard let resolved = EPUBSanitizer.resolvePath(ref, relativeTo: spineItem.href),
                      SupportedImageFormats.isImagePath(resolved),
                      let imgEntry = archive.entry(for: resolved) else {
                    continue
                }
                occurrenceCounter += 1
                if let item = buildItem(
                    archivePath: imgEntry.path,
                    entry: imgEntry,
                    archive: archive,
                    chapterIndex: spineItem.index,
                    chapterTitle: chapterTitle,
                    occurrenceIndex: occurrenceCounter,
                    chapterHref: spineItem.href,
                    assetMetaCache: &assetMetaByPath
                ) {
                    results.append(item)
                }
            }
        }

        return results
    }

    public static func filter(
        _ items: [IllustrationItem],
        hideSmallOrnaments: Bool,
        hideDuplicates: Bool
    ) -> [IllustrationItem] {
        var seenHashes = Set<String>()
        var output: [IllustrationItem] = []

        for item in items {
            if hideSmallOrnaments && item.isSmallOrnament {
                continue
            }
            if hideDuplicates {
                if seenHashes.contains(item.sha256) {
                    continue
                }
                seenHashes.insert(item.sha256)
            }
            output.append(item)
        }
        return output
    }

    private static func buildItem(
        archivePath: String,
        entry: ZIPEntry,
        archive: ZIPArchive,
        chapterIndex: Int,
        chapterTitle: String,
        occurrenceIndex: Int,
        chapterHref: String,
        assetMetaCache: inout [String: CachedAssetMetadata]
    ) -> IllustrationItem? {
        let meta: CachedAssetMetadata
        if let cached = assetMetaCache[archivePath] {
            meta = cached
        } else {
            guard let raw = try? archive.readEntryData(entry) else { return nil }
            let dims = (try? ImageDecoder.readImageSize(data: raw)) ?? PixelDimensions(width: 0, height: 0)
            let hash = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
            let computed = CachedAssetMetadata(dimensions: dims, byteSize: UInt64(raw.count), sha256: hash)
            assetMetaCache[archivePath] = computed
            meta = computed
        }

        let filename = (archivePath as NSString).lastPathComponent
        let ext = (archivePath as NSString).pathExtension.lowercased()

        return IllustrationItem(
            id: "\(occurrenceIndex):\(archivePath)",
            archivePath: archivePath,
            filename: filename,
            fileExtension: ext,
            chapterIndex: chapterIndex,
            chapterTitle: chapterTitle,
            occurrenceIndex: occurrenceIndex,
            pixelWidth: meta.dimensions.width,
            pixelHeight: meta.dimensions.height,
            byteSize: meta.byteSize,
            sha256: meta.sha256,
            locator: .epub(resourceHref: chapterHref, anchor: nil, textOffset: nil, progression: nil)
        )
    }

    private static func buildChapterTitleLookup(from items: [TOCItem]) -> [String: String] {
        var map: [String: String] = [:]
        func walk(_ list: [TOCItem]) {
            for item in list {
                if case .epub(let href, _, _, _) = item.locator, map[href] == nil {
                    map[href] = item.title
                }
                walk(item.children)
            }
        }
        walk(items)
        return map
    }
}
