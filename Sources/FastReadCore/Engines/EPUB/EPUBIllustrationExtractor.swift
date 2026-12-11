import CryptoKit
import Foundation

public enum EPUBIllustrationExtractor {
    /// Scans spine XHTML documents in reading order to collect all referenced image assets
    /// with dimensions, SHA-256 hash, and chapter context, without recompressing or decoding pixels.
    public static func extractIllustrations(package: EPUBPackage, archive: ZIPArchive) -> [IllustrationItem] {
        var results: [IllustrationItem] = []
        var occurrenceCounter = 0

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
                    chapterHref: spineItem.href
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
                    chapterHref: spineItem.href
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
        chapterHref: String
    ) -> IllustrationItem? {
        guard let raw = try? archive.readEntryData(entry) else { return nil }
        let dims = (try? ImageDecoder.readImageSize(data: raw)) ?? PixelDimensions(width: 0, height: 0)
        let hash = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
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
            pixelWidth: dims.width,
            pixelHeight: dims.height,
            byteSize: UInt64(raw.count),
            sha256: hash,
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
