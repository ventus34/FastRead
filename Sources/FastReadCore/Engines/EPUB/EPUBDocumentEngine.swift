import CoreGraphics
import CryptoKit
import Foundation

public actor EPUBDocumentEngine {
    public let url: URL
    public let archive: ZIPArchive
    public let package: EPUBPackage
    public let metadata: DocumentMetadata
    public let cache: ImageCache

    private var cachedIllustrations: [IllustrationItem]?
    private var cachedIllustrationReferenceCount: Int?
    private var dimensionsCache: [Int: PixelDimensions] = [:]

    public init(url: URL, cache: ImageCache = ImageCache(), limits: ZIPSecurityLimits = .default) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let archive = try ZIPArchive(url: resolved, limits: limits)
        let fallbackTitle = resolved.deletingPathExtension().lastPathComponent
        let package = try EPUBParser.parse(archive: archive, fallbackTitle: fallbackTitle)

        self.url = resolved
        self.archive = archive
        self.package = package
        self.cache = cache

        let format: DocumentFormat = package.isFixedLayout ? .epubFixed : .epubReflowable
        let layout: ReadingLayout = .singlePage

        self.metadata = DocumentMetadata(
            title: package.title,
            author: package.author,
            language: package.language,
            format: format,
            pageCount: package.spine.count,
            defaultDirection: package.direction,
            defaultLayout: layout
        )
    }

    public nonisolated var spineCount: Int {
        package.spine.count
    }

    public nonisolated var toc: [TOCItem] {
        package.toc
    }

    public nonisolated var isFixedLayout: Bool {
        package.isFixedLayout
    }

    public nonisolated func spineHref(at index: Int) -> String? {
        guard package.spine.indices.contains(index) else { return nil }
        return package.spine[index].href
    }

    public nonisolated func spineIndex(forHref href: String) -> Int? {
        let normalized = ZIPArchive.normalizeLookupPath(href)
        return package.spine.firstIndex(where: { $0.href == normalized })
    }

    /// True if every spine page in a fixed-layout EPUB is a pure single-image page.
    public nonisolated var allFixedPagesArePureImages: Bool {
        package.isFixedLayout && package.spine.allSatisfy { $0.directImageAssetPath != nil }
    }

    public nonisolated func embeddedFonts() -> [String] {
        let fontExtensions: Set<String> = ["ttf", "otf", "woff", "woff2"]
        var names: [String] = []
        for item in package.manifestByID.values {
            let ext = (item.href as NSString).pathExtension.lowercased()
            if item.mediaType.lowercased().contains("font") || fontExtensions.contains(ext) {
                names.append((item.href as NSString).lastPathComponent)
            }
        }
        return names.sorted { NaturalSort.compare($0, $1) == .orderedAscending }
    }

    public func illustrationReferenceCount() -> Int {
        if let cachedIllustrations {
            return cachedIllustrations.count
        }
        if let cachedIllustrationReferenceCount {
            return cachedIllustrationReferenceCount
        }
        let count = EPUBIllustrationExtractor.countIllustrationReferences(package: package, archive: archive)
        cachedIllustrationReferenceCount = count
        return count
    }

    public func illustrations(
        hideSmallOrnaments: Bool = false,
        hideDuplicates: Bool = false
    ) -> [IllustrationItem] {
        let all: [IllustrationItem]
        if let cachedIllustrations {
            all = cachedIllustrations
        } else {
            let extracted = EPUBIllustrationExtractor.extractIllustrations(package: package, archive: archive)
            cachedIllustrations = extracted
            all = extracted
        }
        return EPUBIllustrationExtractor.filter(
            all,
            hideSmallOrnaments: hideSmallOrnaments,
            hideDuplicates: hideDuplicates
        )
    }

    /// Returns exact, untouched bytes of an image or asset inside the EPUB archive.
    public func rawAssetData(at archivePath: String) throws -> Data {
        let normalized = ZIPArchive.normalizeLookupPath(archivePath)
        guard let entry = archive.entry(for: normalized) else {
            throw DocumentError.missingResource(normalized)
        }
        return try archive.readEntryData(entry)
    }

    /// Serves a resource for WebKit (`fastread://`) with HTML/XHTML script stripping and font de-obfuscation enabled.
    public func webResource(at archivePath: String) throws -> (data: Data, mimeType: String) {
        let normalized = ZIPArchive.normalizeLookupPath(archivePath)
        guard let entry = archive.entry(for: normalized) else {
            throw DocumentError.missingResource(normalized)
        }
        var raw = try archive.readEntryData(entry)
        if let obfuscation = package.obfuscatedResources[entry.path],
           let uid = package.uniqueIdentifier {
            raw = Self.deobfuscateFont(raw, method: obfuscation, uniqueIdentifier: uid)
        }
        let manifestType = package.manifestByHref[entry.path]?.mediaType
        let mime = EPUBSanitizer.mimeType(forPath: entry.path, manifestType: manifestType)

        if mime == "application/xhtml+xml" || mime == "text/html" {
            let html = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .isoLatin1) ?? ""
            let sanitized = EPUBSanitizer.sanitizeHTML(html)
            return (Data(sanitized.utf8), mime)
        }
        return (raw, mime)
    }

    /// Extracts plain text of a targeted footnote/endnote element by `id` for inline popover preview.
    public func extractFootnoteText(archivePath: String, fragment: String) -> (title: String?, text: String)? {
        let normalized = ZIPArchive.normalizeLookupPath(archivePath)
        guard !fragment.isEmpty,
              let entry = archive.entry(for: normalized),
              let raw = try? archive.readEntryData(entry),
              let html = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .isoLatin1) else {
            return nil
        }

        let escapedID = NSRegularExpression.escapedPattern(for: fragment)
        let openPattern = #"(?is)<([a-z0-9:_-]+)\b[^>]*\b(?:id|name)\s*=\s*(["'])"# + escapedID + #"\2[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: openPattern, options: []),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
              let tagRange = Range(match.range(at: 1), in: html),
              let fullOpenRange = Range(match.range, in: html) else {
            return nil
        }

        let tagName = String(html[tagRange])
        if html[fullOpenRange].hasSuffix("/>") {
            return nil
        }

        let slice = Self.extractBalancedElementSlice(html: html, tagName: tagName, afterOpenTag: fullOpenRange.upperBound)
        let plain = EPUBSanitizer.extractPlainText(fromHTML: slice)
        guard !plain.isEmpty else { return nil }
        let title = buildTOCTitleMap()[normalized]
        return (title: title, text: plain)
    }

    private static func extractBalancedElementSlice(html: String, tagName: String, afterOpenTag: String.Index) -> String {
        let escapedTag = NSRegularExpression.escapedPattern(for: tagName)
        let tokenPattern = "(?is)</?\(escapedTag)\\b[^>]*>"
        guard let regex = try? NSRegularExpression(pattern: tokenPattern, options: []) else {
            return String(html[afterOpenTag...].prefix(1200))
        }
        let searchRange = NSRange(afterOpenTag..<html.endIndex, in: html)
        var depth = 1
        var endIndex = html.endIndex
        for m in regex.matches(in: html, range: searchRange) {
            guard let r = Range(m.range, in: html) else { continue }
            let token = html[r]
            if token.hasPrefix("</") {
                depth -= 1
                if depth == 0 {
                    endIndex = r.lowerBound
                    break
                }
            } else if !token.hasSuffix("/>") {
                depth += 1
            }
        }
        return String(html[afterOpenTag..<endIndex])
    }

    public static func deobfuscateFont(
        _ data: Data,
        method: EPUBFontObfuscation,
        uniqueIdentifier: String
    ) -> Data {
        let key: [UInt8]
        let prefixLength: Int
        switch method {
        case .idpf:
            let stripped = uniqueIdentifier.components(separatedBy: .whitespacesAndNewlines).joined()
            key = Array(Insecure.SHA1.hash(data: Data(stripped.utf8)))
            prefixLength = 1040
        case .adobe:
            var cleaned = uniqueIdentifier
                .replacingOccurrences(of: "urn:uuid:", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "-", with: "")
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if cleaned.count > 32 {
                cleaned = String(cleaned.prefix(32))
            }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(16)
            var idx = cleaned.startIndex
            while bytes.count < 16, let next = cleaned.index(idx, offsetBy: 2, limitedBy: cleaned.endIndex) {
                if let byte = UInt8(cleaned[idx..<next], radix: 16) {
                    bytes.append(byte)
                }
                idx = next
            }
            guard !bytes.isEmpty else { return data }
            key = bytes
            prefixLength = 1024
        }

        guard !key.isEmpty else { return data }
        var out = data
        let count = min(prefixLength, out.count)
        for i in 0..<count {
            out[i] ^= key[i % key.count]
        }
        return out
    }

    /// Extracts original image bytes for a fixed-layout spine page ONLY if that page is a pure single-image page.
    /// Complex XHTML/SVG pages return `nil` so callers do not confuse composite pages with a single image asset.
    public func directOriginalImage(forSpineIndex index: Int) throws -> (data: Data, archivePath: String, fileExtension: String)? {
        guard package.spine.indices.contains(index),
              let assetPath = package.spine[index].directImageAssetPath else {
            return nil
        }
        let data = try rawAssetData(at: assetPath)
        let ext = (assetPath as NSString).pathExtension.lowercased()
        return (data, assetPath, ext)
    }

    public func decodedFixedImage(atSpineIndex index: Int) throws -> CGImage? {
        guard package.spine.indices.contains(index),
              let assetPath = package.spine[index].directImageAssetPath else {
            return nil
        }
        return try decodedIllustration(at: assetPath)
    }

    public func prefetchFixedImageIfNeeded(atSpineIndex index: Int) {
        guard package.spine.indices.contains(index),
              let assetPath = package.spine[index].directImageAssetPath else {
            return
        }
        let key = "epub-img:\(url.path)#\(assetPath)"
        if cache.fullImage(forKey: key) != nil { return }
        if let raw = try? rawAssetData(at: assetPath),
           let image = try? ImageDecoder.decodeImage(data: raw) {
            cache.setFullImage(image, forKey: key)
        }
    }

    public func fixedImageDimensions(atSpineIndex index: Int) -> PixelDimensions? {
        if let cached = dimensionsCache[index] {
            return cached
        }
        guard package.spine.indices.contains(index),
              let assetPath = package.spine[index].directImageAssetPath,
              let raw = try? rawAssetData(at: assetPath),
              let dims = try? ImageDecoder.readImageSize(data: raw) else {
            return nil
        }
        dimensionsCache[index] = dims
        return dims
    }

    public func decodedIllustration(at archivePath: String) throws -> CGImage {
        try Task.checkCancellation()
        let key = "epub-img:\(url.path)#\(archivePath)"
        if let cached = cache.fullImage(forKey: key) {
            return cached
        }
        let raw = try rawAssetData(at: archivePath)
        let image = try ImageDecoder.decodeImage(data: raw)
        cache.setFullImage(image, forKey: key)
        return image
    }

    public func fixedImageThumbnail(atSpineIndex index: Int, maxPixelSize: Int = 240) throws -> CGImage? {
        guard package.spine.indices.contains(index),
              let assetPath = package.spine[index].directImageAssetPath else {
            return nil
        }
        return try illustrationThumbnail(at: assetPath, maxPixelSize: maxPixelSize)
    }

    public func illustrationThumbnail(at archivePath: String, maxPixelSize: Int) throws -> CGImage {
        try Task.checkCancellation()
        let key = "epub-thumb:\(url.path)#\(archivePath)@\(maxPixelSize)"
        if let cached = cache.thumbnail(forKey: key) {
            return cached
        }
        let raw = try rawAssetData(at: archivePath)
        let thumb = try ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize)
        cache.setThumbnail(thumb, forKey: key)
        return thumb
    }

    public func detectWideFixedPages() -> Set<Int> {
        var wide = Set<Int>()
        for item in package.spine where item.layoutMode == .prePaginated {
            if Task.isCancelled { return wide }
            if let assetPath = item.directImageAssetPath {
                if let cached = dimensionsCache[item.index] {
                    if cached.isWideSpread { wide.insert(item.index) }
                } else if let raw = try? rawAssetData(at: assetPath),
                          let dims = try? ImageDecoder.readImageSize(data: raw) {
                    dimensionsCache[item.index] = dims
                    if dims.isWideSpread { wide.insert(item.index) }
                }
            }
        }
        return wide
    }

    /// Full-text Unicode-aware search across all spine documents.
    public func search(query: String, maxResults: Int = 200) -> [SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxResults > 0 else { return [] }

        let chapterTitleByHref = buildTOCTitleMap()
        var results: [SearchResult] = []

        for spineItem in package.spine {
            if Task.isCancelled { break }
            guard let entry = archive.entry(for: spineItem.href),
                  let data = try? archive.readEntryData(entry),
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                continue
            }

            let plain = EPUBSanitizer.extractPlainText(fromHTML: html)
            guard !plain.isEmpty else { continue }

            let textLength = plain.utf16.count
            var occurrences: [Data: Int] = [:]
            var searchStart = plain.startIndex
            while let range = plain.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<plain.endIndex) {
                if Task.isCancelled { return results }
                let match = String(plain[range])
                let literal = Data(match.utf8)
                let occurrence = occurrences[literal, default: 0]
                occurrences[literal] = occurrence + 1
                let offset = plain.utf16.distance(from: plain.utf16.startIndex, to: range.lowerBound)
                let progression = Double(offset) / Double(textLength)
                let sStart = plain.index(range.lowerBound, offsetBy: -35, limitedBy: plain.startIndex) ?? plain.startIndex
                let sEnd = plain.index(range.upperBound, offsetBy: 55, limitedBy: plain.endIndex) ?? plain.endIndex
                let snippet = String(plain[sStart..<sEnd])
                let title = chapterTitleByHref[spineItem.href] ?? "Section \(spineItem.index + 1)"

                results.append(
                    SearchResult(
                        title: title,
                        snippet: snippet,
                        locator: .epub(
                            resourceHref: spineItem.href,
                            anchor: nil,
                            textOffset: nil,
                            progression: progression
                        ),
                        epubMatch: EPUBSearchMatch(text: match, occurrence: occurrence)
                    )
                )
                if results.count >= maxResults {
                    return results
                }
                searchStart = range.upperBound
            }
        }
        return results
    }

    private func buildTOCTitleMap() -> [String: String] {
        var map: [String: String] = [:]
        func walk(_ list: [TOCItem]) {
            for item in list {
                if case .epub(let href, _, _, _) = item.locator, map[href] == nil {
                    map[href] = item.title
                }
                walk(item.children)
            }
        }
        walk(package.toc)
        return map
    }
}
