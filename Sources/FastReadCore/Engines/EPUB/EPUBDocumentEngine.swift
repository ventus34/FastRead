import CoreGraphics
import CryptoKit
import Foundation

public actor EPUBDocumentEngine {
    public let url: URL
    public let archive: ZIPArchive
    public let package: EPUBPackage
    public let metadata: DocumentMetadata
    public let cache: ImageCache

    private static let maxPlainTextCacheEntries = 64
    private var cachedIllustrations: [IllustrationItem]?
    private var cachedIllustrationReferenceCount: Int?
    private var dimensionsCache: [Int: PixelDimensions] = [:]
    private var plainTextCache: [String: String] = [:]
    private var plainTextCacheOrder: [String] = []
    private lazy var tocTitleByHref: [String: String] = Self.buildTOCTitleMap(from: package.toc)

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
        return NaturalSort.sorted(names, by: { $0 })
    }

    public func illustrationReferenceCount() async -> Int {
        if let cachedIllustrations {
            return cachedIllustrations.count
        }
        if let cachedIllustrationReferenceCount {
            return cachedIllustrationReferenceCount
        }
        let pkg = package
        let zip = archive
        // Scan off the actor executor so webResource/search remain responsive.
        let count = await Task.detached(priority: .utility) {
            EPUBIllustrationExtractor.countIllustrationReferences(package: pkg, archive: zip)
        }.value
        cachedIllustrationReferenceCount = count
        return count
    }

    public func illustrations(
        hideSmallOrnaments: Bool = false,
        hideDuplicates: Bool = false
    ) async -> [IllustrationItem] {
        let all: [IllustrationItem]
        if let cachedIllustrations {
            all = cachedIllustrations
        } else {
            let pkg = package
            let zip = archive
            let extracted = await Task.detached(priority: .userInitiated) {
                EPUBIllustrationExtractor.extractIllustrations(package: pkg, archive: zip)
            }.value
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
        if let obfuscation = package.obfuscatedResources[entry.path.lowercased()],
           let uid = package.uniqueIdentifier {
            raw = Self.deobfuscateFont(raw, method: obfuscation, uniqueIdentifier: uid)
        }
        let manifestType = package.manifestByHref[entry.path]?.mediaType
        let mime = EPUBSanitizer.mimeType(forPath: entry.path, manifestType: manifestType)
        let baseMIME = EPUBSanitizer.baseMIMEType(mime)

        if baseMIME == "application/xhtml+xml" || baseMIME == "text/html" || baseMIME == "image/svg+xml" {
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
              let rawHTML = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .isoLatin1) else {
            return nil
        }

        let html = EPUBSanitizer.stripCommentsAndActiveBlocks(fromHTML: rawHTML)
        guard let match = Self.findOpeningTag(in: html, matchingID: fragment) else {
            return nil
        }

        let slice = Self.extractBalancedElementSlice(html: html, tagName: match.tagName, afterOpenTag: match.afterOpenTag)
        let plain = EPUBSanitizer.extractPlainText(fromHTML: slice)
        guard !plain.isEmpty else { return nil }
        return (title: tocTitleByHref[normalized], text: plain)
    }

    private static func isASCIIAlpha(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122)
    }

    private static func isTagNameChar(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = s.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 58 || v == 95 || v == 45
    }

    /// Skips comments, CDATA, processing instructions, and declarations starting at `lt`.
    private static func skipMarkupNonTag(in html: String, from lt: String.Index) -> String.Index? {
        let end = html.endIndex
        let rest = html[lt..<end]
        if rest.hasPrefix("<!--") {
            let searchFrom = html.index(lt, offsetBy: 4)
            return html.range(of: "-->", range: searchFrom..<end)?.upperBound ?? end
        }
        if rest.hasPrefix("<![CDATA[") {
            let searchFrom = html.index(lt, offsetBy: 9)
            return html.range(of: "]]>", range: searchFrom..<end)?.upperBound ?? end
        }
        if rest.hasPrefix("<?") {
            let searchFrom = html.index(lt, offsetBy: 2)
            return html.range(of: "?>", range: searchFrom..<end)?.upperBound ?? end
        }
        if rest.hasPrefix("<!") {
            let searchFrom = html.index(lt, offsetBy: 2)
            if let gt = html[searchFrom..<end].firstIndex(of: ">") {
                return html.index(after: gt)
            }
            return end
        }
        return nil
    }

    /// Linear, quote-aware search for the opening tag whose `id` or `name` attribute equals `fragment`.
    private static func findOpeningTag(in html: String, matchingID fragment: String) -> (tagName: String, afterOpenTag: String.Index)? {
        var idx = html.startIndex
        let end = html.endIndex

        while idx < end {
            guard let lt = html[idx..<end].firstIndex(of: "<") else { return nil }
            if let next = skipMarkupNonTag(in: html, from: lt) {
                idx = next
                continue
            }

            let afterLT = html.index(after: lt)
            guard afterLT < end, isASCIIAlpha(html[afterLT]) else {
                idx = afterLT
                continue
            }

            var cursor = afterLT
            while cursor < end && isTagNameChar(html[cursor]) {
                cursor = html.index(after: cursor)
            }
            let tagName = String(html[afterLT..<cursor])

            var matchedID = false
            var selfClosing = false
            var afterOpenTag: String.Index?

            while cursor < end {
                let ch = html[cursor]
                if ch == ">" {
                    afterOpenTag = html.index(after: cursor)
                    break
                }
                if ch == "/" {
                    let next = html.index(after: cursor)
                    if next < end && html[next] == ">" {
                        selfClosing = true
                        afterOpenTag = html.index(after: next)
                        break
                    }
                    cursor = next
                    continue
                }
                if ch.isWhitespace {
                    cursor = html.index(after: cursor)
                    continue
                }

                let attrNameStart = cursor
                while cursor < end {
                    let c = html[cursor]
                    if c.isWhitespace || c == "=" || c == ">" || c == "/" || c == "\"" || c == "'" { break }
                    cursor = html.index(after: cursor)
                }
                if cursor == attrNameStart {
                    cursor = html.index(after: cursor)
                    continue
                }
                let attrLower = html[attrNameStart..<cursor].lowercased()

                var wsCursor = cursor
                while wsCursor < end && html[wsCursor].isWhitespace {
                    wsCursor = html.index(after: wsCursor)
                }
                guard wsCursor < end && html[wsCursor] == "=" else {
                    cursor = wsCursor
                    continue
                }

                var valCursor = html.index(after: wsCursor)
                while valCursor < end && html[valCursor].isWhitespace {
                    valCursor = html.index(after: valCursor)
                }
                let rawValue: String
                if valCursor < end && (html[valCursor] == "\"" || html[valCursor] == "'") {
                    let q = html[valCursor]
                    let vStart = html.index(after: valCursor)
                    var vEnd = vStart
                    while vEnd < end && html[vEnd] != q {
                        vEnd = html.index(after: vEnd)
                    }
                    rawValue = String(html[vStart..<vEnd])
                    cursor = vEnd < end ? html.index(after: vEnd) : end
                } else {
                    let vStart = valCursor
                    var vEnd = vStart
                    while vEnd < end {
                        let vc = html[vEnd]
                        if vc.isWhitespace || vc == ">" { break }
                        if vc == "/" {
                            let afterSlash = html.index(after: vEnd)
                            if afterSlash < end && html[afterSlash] == ">" { break }
                        }
                        vEnd = html.index(after: vEnd)
                    }
                    rawValue = String(html[vStart..<vEnd])
                    cursor = vEnd
                }

                if (attrLower == "id" || attrLower == "name") &&
                    (rawValue == fragment || EPUBSanitizer.decodeBasicEntities(rawValue) == fragment) {
                    matchedID = true
                }
            }

            guard let afterOpenTag else { return nil }
            if matchedID {
                return selfClosing ? nil : (tagName: tagName, afterOpenTag: afterOpenTag)
            }
            idx = afterOpenTag
        }
        return nil
    }

    /// Scans forward respecting quotes, markup blocks, and bare `<` in prose so tag balancing stays accurate.
    private static func extractBalancedElementSlice(html: String, tagName: String, afterOpenTag: String.Index) -> String {
        let targetLower = tagName.lowercased()
        var idx = afterOpenTag
        let end = html.endIndex
        var depth = 1

        while idx < end {
            guard let lt = html[idx..<end].firstIndex(of: "<") else { break }
            if let next = skipMarkupNonTag(in: html, from: lt) {
                idx = next
                continue
            }
            let rest = html[lt..<end]
            let isClosing = rest.hasPrefix("</")
            let nameStart = html.index(lt, offsetBy: isClosing ? 2 : 1)
            guard nameStart < end, isASCIIAlpha(html[nameStart]) else {
                idx = html.index(after: lt)
                continue
            }
            var nameEnd = nameStart
            while nameEnd < end {
                let ch = html[nameEnd]
                if ch.isWhitespace || ch == ">" || ch == "/" { break }
                nameEnd = html.index(after: nameEnd)
            }
            let scannedTag = html[nameStart..<nameEnd].lowercased()

            var cursor = nameEnd
            var activeQuote: Character?
            var prevNonWS: Character = " "
            var gtIndex: String.Index?
            while cursor < end {
                let ch = html[cursor]
                if let q = activeQuote {
                    if ch == q { activeQuote = nil }
                } else if ch == "\"" || ch == "'" {
                    activeQuote = ch
                } else if ch == ">" {
                    gtIndex = cursor
                    break
                }
                if !ch.isWhitespace { prevNonWS = ch }
                cursor = html.index(after: cursor)
            }
            guard let gt = gtIndex else { break }
            if scannedTag == targetLower {
                if isClosing {
                    depth -= 1
                    if depth == 0 {
                        return String(html[afterOpenTag..<lt])
                    }
                } else if prevNonWS != "/" {
                    depth += 1
                }
            }
            idx = html.index(after: gt)
        }
        return String(html[afterOpenTag...].prefix(2000))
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
                guard let byte = UInt8(cleaned[idx..<next], radix: 16) else {
                    return data
                }
                bytes.append(byte)
                idx = next
            }
            guard bytes.count == 16 else { return data }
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

        let chapterTitleMap = tocTitleByHref
        var results: [SearchResult] = []

        for spineItem in package.spine {
            if Task.isCancelled { break }
            let plain: String
            if let cached = plainTextCache[spineItem.href] {
                plain = cached
            } else {
                guard let entry = archive.entry(for: spineItem.href),
                      let data = try? archive.readEntryData(entry),
                      let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    continue
                }
                let extracted = EPUBSanitizer.extractPlainText(fromHTML: EPUBSanitizer.sanitizeHTML(html))
                plainTextCache[spineItem.href] = extracted
                plainTextCacheOrder.removeAll { $0 == spineItem.href }
                plainTextCacheOrder.append(spineItem.href)
                while plainTextCacheOrder.count > Self.maxPlainTextCacheEntries {
                    let evicted = plainTextCacheOrder.removeFirst()
                    plainTextCache.removeValue(forKey: evicted)
                }
                plain = extracted
            }
            guard !plain.isEmpty else { continue }

            let textLength = plain.utf16.count
            var occurrences: [Data: Int] = [:]
            var searchStart = plain.startIndex
            var runningUTF16Offset = 0
            while let range = plain.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<plain.endIndex) {
                if Task.isCancelled { return results }
                let match = String(plain[range])
                let literal = Data(match.utf8)
                let occurrence = occurrences[literal, default: 0]
                occurrences[literal] = occurrence + 1
                runningUTF16Offset += plain.utf16.distance(from: searchStart, to: range.lowerBound)
                let progression = Double(runningUTF16Offset) / Double(textLength)
                runningUTF16Offset += plain.utf16.distance(from: range.lowerBound, to: range.upperBound)
                let sStart = plain.index(range.lowerBound, offsetBy: -35, limitedBy: plain.startIndex) ?? plain.startIndex
                let sEnd = plain.index(range.upperBound, offsetBy: 55, limitedBy: plain.endIndex) ?? plain.endIndex
                let snippet = String(plain[sStart..<sEnd])
                let title = chapterTitleMap[spineItem.href] ?? "Section \(spineItem.index + 1)"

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

    private static func buildTOCTitleMap(from toc: [TOCItem]) -> [String: String] {
        var map: [String: String] = [:]
        func walk(_ list: [TOCItem]) {
            for item in list {
                if case .epub(let href, _, _, _) = item.locator, map[href] == nil {
                    map[href] = item.title
                }
                walk(item.children)
            }
        }
        walk(toc)
        return map
    }
}
