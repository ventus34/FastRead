import Foundation

public enum EPUBParser {
    private static let idpfFontAlgorithm = "http://www.idpf.org/2008/embedding"
    private static let adobeFontAlgorithm = "http://ns.adobe.com/pdf/enc#RC"
    private static let allowedFontObfuscationAlgorithms: Set<String> = [
        idpfFontAlgorithm,
        adobeFontAlgorithm
    ]

    public static func parse(archive: ZIPArchive, fallbackTitle: String) throws -> EPUBPackage {
        // 1. Check DRM via META-INF/encryption.xml
        var obfuscatedResources: [String: EPUBFontObfuscation] = [:]
        if let encEntry = archive.entry(for: "META-INF/encryption.xml") {
            let encData = try archive.readEntryData(encEntry)
            obfuscatedResources = try validateNoDRMAndCollectObfuscation(encryptionXMLData: encData)
        }

        // 2. Parse META-INF/container.xml
        guard let containerEntry = archive.entry(for: "META-INF/container.xml") else {
            throw DocumentError.corruptedDocument("EPUB missing META-INF/container.xml")
        }
        let containerData = try archive.readEntryData(containerEntry)
        let opfPathRaw = try parseContainerOPFPath(data: containerData)
        let opfPath = ZIPArchive.normalizeLookupPath(opfPathRaw)

        guard let opfEntry = archive.entry(for: opfPath) else {
            throw DocumentError.missingResource(opfPath)
        }
        let opfData = try archive.readEntryData(opfEntry)
        let opfParsed = try parseOPF(data: opfData, opfPath: opfPath, fallbackTitle: fallbackTitle)

        // 3. Parse TOC: prefer EPUB 3 Nav, fallback to EPUB 2 NCX
        var toc: [TOCItem] = []
        if let navItem = opfParsed.manifestByID.values.first(where: { $0.properties.contains("nav") }),
           let navEntry = archive.entry(for: navItem.href),
           let navData = try? archive.readEntryData(navEntry) {
            toc = parseEPUB3Nav(data: navData, navPath: navItem.href)
        }

        if toc.isEmpty {
            let ncxItem = opfParsed.ncxID.flatMap { opfParsed.manifestByID[$0] }
                ?? opfParsed.manifestByID.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" || $0.href.lowercased().hasSuffix(".ncx") })
            if let ncxItem,
               let ncxEntry = archive.entry(for: ncxItem.href),
               let ncxData = try? archive.readEntryData(ncxEntry) {
                toc = parseEPUB2NCX(data: ncxData, ncxPath: ncxItem.href)
            }
        }

        // 4. Inspect spine items (fixed-layout classification + pure single-image detection)
        var spine: [EPUBSpineItem] = []
        spine.reserveCapacity(opfParsed.spineRefs.count)

        for ref in opfParsed.spineRefs {
            guard let manifestItem = opfParsed.manifestByID[ref.idref] else { continue }
            let spineIndex = spine.count
            let itemLayout: EPUBLayoutMode
            if ref.properties.contains("rendition:layout-pre-paginated") {
                itemLayout = .prePaginated
            } else if ref.properties.contains("rendition:layout-reflowable") {
                itemLayout = .reflowable
            } else {
                itemLayout = opfParsed.defaultLayout
            }

            let spreadHint: EPUBPageSpreadHint
            if ref.properties.contains("page-spread-left") || ref.properties.contains("rendition:page-spread-left") {
                spreadHint = .left
            } else if ref.properties.contains("page-spread-right") || ref.properties.contains("rendition:page-spread-right") {
                spreadHint = .right
            } else if ref.properties.contains("rendition:page-spread-center") {
                spreadHint = .center
            } else {
                spreadHint = .unspecified
            }

            var directImageAssetPath: String?
            if itemLayout == .prePaginated {
                if SupportedImageFormats.isImagePath(manifestItem.href) {
                    directImageAssetPath = manifestItem.href
                } else if let xhtmlEntry = archive.entry(for: manifestItem.href),
                          let xhtmlData = try? archive.readEntryData(xhtmlEntry),
                          let xhtml = String(data: xhtmlData, encoding: .utf8) ?? String(data: xhtmlData, encoding: .isoLatin1) {
                    directImageAssetPath = detectSingleImagePageAsset(
                        xhtml: xhtml,
                        xhtmlPath: manifestItem.href,
                        archive: archive
                    )
                }
            }

            spine.append(
                EPUBSpineItem(
                    index: spineIndex,
                    idref: ref.idref,
                    href: manifestItem.href,
                    mediaType: manifestItem.mediaType,
                    linear: ref.linear,
                    layoutMode: itemLayout,
                    spreadHint: spreadHint,
                    directImageAssetPath: directImageAssetPath
                )
            )
        }

        guard !spine.isEmpty else {
            throw DocumentError.corruptedDocument("EPUB spine contains no readable items")
        }

        let fixedCount = spine.filter { $0.layoutMode == .prePaginated }.count
        let isFixedLayout = opfParsed.defaultLayout == .prePaginated || fixedCount == spine.count

        return EPUBPackage(
            opfPath: opfPath,
            title: opfParsed.title,
            author: opfParsed.author,
            language: opfParsed.language,
            uniqueIdentifier: opfParsed.uniqueIdentifier,
            epubVersion: opfParsed.epubVersion,
            direction: opfParsed.direction,
            defaultLayout: opfParsed.defaultLayout,
            isFixedLayout: isFixedLayout,
            coverHref: opfParsed.coverHref,
            manifestByID: opfParsed.manifestByID,
            manifestByHref: opfParsed.manifestByHref,
            spine: spine,
            toc: toc,
            obfuscatedResources: obfuscatedResources
        )
    }

    // MARK: - Single-Image Fixed-Layout Detection

    /// Returns the archive path of the single image if and only if the XHTML page represents
    /// a single standalone image (e.g. `<img>` or `<svg><image>`) with no visible text or multiple images.
    public static func detectSingleImagePageAsset(
        xhtml: String,
        xhtmlPath: String,
        archive: ZIPArchive
    ) -> String? {
        let delegate = SingleImagePageDelegate()
        let parser = makeSafeXMLParser(data: Data(xhtml.utf8))
        parser.delegate = delegate
        guard parser.parse(), let href = delegate.imageHref,
              !delegate.rejected,
              let resolved = EPUBSanitizer.resolvePath(href, relativeTo: xhtmlPath),
              SupportedImageFormats.isImagePath(resolved),
              let entry = archive.entry(for: resolved), !entry.isDirectory else {
            return nil
        }

        if !delegate.declaredSizes.isEmpty {
            guard let raw = try? archive.readEntryData(entry),
                  let intrinsic = try? ImageDecoder.readImageSize(data: raw),
                  delegate.declaredSizes.allSatisfy({ abs($0.width / $0.height - intrinsic.aspectRatio) < 0.001 }) else {
                return nil
            }
        }
        return resolved
    }

    private static let imgSrcRegex = try? NSRegularExpression(
        pattern: "(?is)<img\\b[^>]*?\\bsrc\\s*=\\s*([\"'])([^\"']+)\\1",
        options: []
    )
    private static let svgImageHrefRegex = try? NSRegularExpression(
        pattern: "(?is)<image\\b[^>]*?\\b(?:xlink:href|href)\\s*=\\s*([\"'])([^\"']+)\\1",
        options: []
    )

    public static func extractImageReferences(fromHTML html: String) -> [String] {
        let cleaned = EPUBSanitizer.stripCommentsAndActiveBlocks(fromHTML: html)
        let ns = cleaned as NSString
        var matchesWithPosition: [(location: Int, ref: String)] = []

        for regex in [Self.imgSrcRegex, Self.svgImageHrefRegex].compactMap({ $0 }) {
            let found = regex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
            for m in found where m.numberOfRanges >= 3 {
                let rawRef = ns.substring(with: m.range(at: 2))
                matchesWithPosition.append((m.range.location, EPUBSanitizer.decodeBasicEntities(rawRef)))
            }
        }

        matchesWithPosition.sort { $0.location < $1.location }
        return matchesWithPosition.map(\.ref)
    }

    // MARK: - XML Helpers (External Entities Strictly Disabled)

    private static func makeSafeXMLParser(data: Data) -> XMLParser {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        return parser
    }

    private static func validateNoDRMAndCollectObfuscation(encryptionXMLData: Data) throws -> [String: EPUBFontObfuscation] {
        let delegate = EncryptionXMLDelegate()
        let parser = makeSafeXMLParser(data: encryptionXMLData)
        parser.delegate = delegate
        guard parser.parse() else {
            throw DocumentError.corruptedDocument("Invalid META-INF/encryption.xml")
        }

        if delegate.hasUnclosedEncryptedData {
            throw DocumentError.drmProtected("Malformed encrypted EPUB payload")
        }

        var map: [String: EPUBFontObfuscation] = [:]
        for entry in delegate.entries {
            guard let alg = entry.algorithm else {
                throw DocumentError.drmProtected("Encrypted EPUB payload")
            }
            if !allowedFontObfuscationAlgorithms.contains(alg) {
                throw DocumentError.drmProtected("Unsupported encryption algorithm: \(alg)")
            }
            if let uri = entry.cipherURI {
                let normalized = ZIPArchive.normalizeLookupPath(uri.removingPercentEncoding ?? uri).lowercased()
                map[normalized] = (alg == adobeFontAlgorithm) ? .adobe : .idpf
            }
        }
        return map
    }

    private static func parseContainerOPFPath(data: Data) throws -> String {
        let delegate = ContainerXMLDelegate()
        let parser = makeSafeXMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), let path = delegate.fullPath, !path.isEmpty else {
            throw DocumentError.corruptedDocument("Invalid META-INF/container.xml")
        }
        return path
    }

    private struct OPFParsed {
        let title: String
        let author: String?
        let language: String?
        let uniqueIdentifier: String?
        let epubVersion: String?
        let direction: ReadingDirection
        let defaultLayout: EPUBLayoutMode
        let coverHref: String?
        let ncxID: String?
        let manifestByID: [String: EPUBManifestItem]
        let manifestByHref: [String: EPUBManifestItem]
        let spineRefs: [(idref: String, linear: Bool, properties: Set<String>)]
    }

    private static func parseOPF(data: Data, opfPath: String, fallbackTitle: String) throws -> OPFParsed {
        let delegate = OPFXMLDelegate(opfPath: opfPath)
        let parser = makeSafeXMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw DocumentError.corruptedDocument("Invalid OPF package document")
        }

        let title = delegate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = delegate.author.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = delegate.language.trimmingCharacters(in: .whitespacesAndNewlines)

        var coverHref = delegate.coverImageManifestHrefs.first
        if coverHref == nil, let coverID = delegate.coverMetaID {
            coverHref = delegate.manifestByID[coverID]?.href
        }

        return OPFParsed(
            title: title.isEmpty ? fallbackTitle : title,
            author: author.isEmpty ? nil : author,
            language: lang.isEmpty ? nil : lang,
            uniqueIdentifier: delegate.resolvedUniqueIdentifier,
            epubVersion: delegate.epubVersion,
            direction: delegate.direction,
            defaultLayout: delegate.defaultLayout,
            coverHref: coverHref,
            ncxID: delegate.ncxID,
            manifestByID: delegate.manifestByID,
            manifestByHref: delegate.manifestByHref,
            spineRefs: delegate.spineRefs
        )
    }

    private static func parseEPUB3Nav(data: Data, navPath: String) -> [TOCItem] {
        let delegate = EPUB3NavDelegate(navPath: navPath)
        let parser = makeSafeXMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.tocItems
    }

    private static func parseEPUB2NCX(data: Data, ncxPath: String) -> [TOCItem] {
        let delegate = EPUB2NCXDelegate(ncxPath: ncxPath)
        let parser = makeSafeXMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.tocItems
    }
}

// MARK: - XMLParser Delegates

private final class SingleImagePageDelegate: NSObject, XMLParserDelegate {
    private var elements: [String] = []
    private var svgCanvas: CGSize?
    private(set) var imageHref: String?
    private(set) var declaredSizes: [CGSize] = []
    private(set) var rejected = false

    func parser(
        _ parser: XMLParser,
        didStartElement name: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        let parent = elements.last
        let bodyContainers: Set<String> = ["body", "div", "figure", "p", "span"]
        let inBody = parent.map { bodyContainers.contains($0) } ?? false
        // A stylesheet, transform, clip or extra visual element requires rendering the XHTML/SVG.
        let allowed: Set<String>
        switch name {
        case "html" where parent == nil, "head" where parent == "html",
             "body" where parent == "html", "title" where parent == "head",
             "div" where inBody, "figure" where inBody, "p" where inBody, "span" where inBody:
            allowed = []
        case "meta" where parent == "head":
            allowed = ["name", "content", "charset", "property"]
            if attributes["name"]?.lowercased() == "viewport" {
                let viewport = attributes["content"] ?? ""
                guard let size = viewportSize(viewport) else { reject(parser); return }
                declaredSizes.append(size)
            }
        case "svg" where inBody || parent == nil:
            allowed = ["version", "viewBox", "width", "height"]
            if let viewBox = attributes["viewBox"] {
                let fields = viewBox.split { $0.isWhitespace || $0 == "," }
                guard fields.count == 4, Double(fields[0]) == 0, Double(fields[1]) == 0,
                      let size = size(String(fields[2]), String(fields[3])) else {
                    reject(parser)
                    return
                }
                svgCanvas = size
                declaredSizes.append(size)
            } else {
                svgCanvas = size(attributes["width"], attributes["height"])
            }
            if (attributes["width"] != nil || attributes["height"] != nil), !fillsViewport(attributes) {
                guard let outerSize = size(attributes["width"], attributes["height"]) else {
                    reject(parser)
                    return
                }
                declaredSizes.append(outerSize)
            }
        case "img" where inBody:
            allowed = ["src", "alt", "title", "width", "height"]
            guard imageHref == nil, let src = attributes["src"] else { reject(parser); return }
            imageHref = src
            if attributes["width"] != nil || attributes["height"] != nil {
                guard let size = size(attributes["width"], attributes["height"]) else {
                    reject(parser)
                    return
                }
                declaredSizes.append(size)
            }
        case "image" where parent == "svg":
            allowed = ["href", "xlink:href", "x", "y", "width", "height"]
            guard imageHref == nil, let href = attributes["href"] ?? attributes["xlink:href"],
                  number(attributes["x"] ?? "0") == 0, number(attributes["y"] ?? "0") == 0,
                  let canvas = svgCanvas,
                  fillsViewport(attributes) || size(attributes["width"], attributes["height"]) == canvas else {
                reject(parser)
                return
            }
            imageHref = href
        default:
            reject(parser)
            return
        }

        let common: Set<String> = ["id", "class", "xmlns", "lang", "xml:lang"]
        guard attributes.keys.allSatisfy({ allowed.contains($0) || common.contains($0) || $0.hasPrefix("xmlns:") }) else {
            reject(parser)
            return
        }
        elements.append(name)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "svg" { svgCanvas = nil }
        _ = elements.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements.last != "title", string.contains(where: { !$0.isWhitespace }) {
            reject(parser)
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        if target == "xml-stylesheet" { reject(parser) }
    }

    private func reject(_ parser: XMLParser) {
        rejected = true
        parser.abortParsing()
    }

    private func fillsViewport(_ attributes: [String: String]) -> Bool {
        attributes["width"] == "100%" && attributes["height"] == "100%"
    }

    private func viewportSize(_ content: String) -> CGSize? {
        var width: String?
        var height: String?
        for field in content.split(separator: ",") {
            let pair = field.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            if pair[0] == "width" { width = pair[1] }
            if pair[0] == "height" { height = pair[1] }
        }
        return size(width, height)
    }

    private func size(_ width: String?, _ height: String?) -> CGSize? {
        guard let w = number(width), let h = number(height), w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    private func number(_ string: String?) -> Double? {
        guard let string else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        let raw = trimmed.hasSuffix("px") ? String(trimmed.dropLast(2)) : trimmed
        guard let number = Double(raw), number.isFinite else { return nil }
        return number
    }
}

private final class EncryptionXMLDelegate: NSObject, XMLParserDelegate {
    struct Entry {
        var algorithm: String?
        var cipherURI: String?
    }

    var hasEncryptedData = false
    var entries: [Entry] = []
    private var currentEntry: Entry?

    var hasUnclosedEncryptedData: Bool {
        currentEntry != nil
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        switch local {
        case "encrypteddata":
            hasEncryptedData = true
            currentEntry = Entry()
        case "encryptionmethod":
            if let alg = attributeDict["Algorithm"], !alg.isEmpty {
                currentEntry?.algorithm = alg
            }
        case "cipherreference":
            if let uri = attributeDict["URI"], !uri.isEmpty {
                currentEntry?.cipherURI = uri
            }
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if local == "encrypteddata", let finished = currentEntry {
            entries.append(finished)
            currentEntry = nil
        }
    }
}

private final class ContainerXMLDelegate: NSObject, XMLParserDelegate {
    var fullPath: String?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if local == "rootfile", fullPath == nil, let path = attributeDict["full-path"] {
            fullPath = path
        }
    }
}

private final class OPFXMLDelegate: NSObject, XMLParserDelegate {
    let opfPath: String
    var title = ""
    var authors: [String] = []
    var author: String { authors.joined(separator: ", ") }
    var language = ""
    var epubVersion: String?
    var uniqueIdentifierAttr: String?
    var primaryIdentifier: String?
    var fallbackIdentifier: String?
    var direction: ReadingDirection = .leftToRight
    var defaultLayout: EPUBLayoutMode = .reflowable
    var coverMetaID: String?
    var coverImageManifestHrefs: [String] = []
    var ncxID: String?
    var manifestByID: [String: EPUBManifestItem] = [:]
    var manifestByHref: [String: EPUBManifestItem] = [:]
    var spineRefs: [(idref: String, linear: Bool, properties: Set<String>)] = []

    var resolvedUniqueIdentifier: String? {
        primaryIdentifier ?? fallbackIdentifier
    }

    private var elementStack: [String] = []
    private var activeMetadataTag: String?
    private var currentIdentifierID: String?
    private var currentMetaProperty: String?
    private var buffer = ""

    init(opfPath: String) {
        self.opfPath = opfPath
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        let inMetadata = elementStack.contains("metadata")
        elementStack.append(local)

        switch local {
        case "package":
            epubVersion = attributeDict["version"]
            uniqueIdentifierAttr = attributeDict["unique-identifier"]
        case "title", "creator", "language", "identifier":
            if inMetadata && activeMetadataTag == nil {
                activeMetadataTag = local
                currentIdentifierID = attributeDict["id"]
                buffer = ""
            }
        case "meta":
            currentMetaProperty = attributeDict["property"]?.lowercased()
            if inMetadata {
                activeMetadataTag = "meta"
                buffer = ""
            }
            if attributeDict["name"]?.lowercased() == "cover", let content = attributeDict["content"] {
                coverMetaID = content
            }
            if attributeDict["name"]?.lowercased() == "fixed-layout",
               attributeDict["content"]?.lowercased() == "true" {
                defaultLayout = .prePaginated
            }
        case "item":
            guard let id = attributeDict["id"],
                  let rawHref = attributeDict["href"],
                  let mediaType = attributeDict["media-type"],
                  let resolvedHref = EPUBSanitizer.resolvePath(rawHref, relativeTo: opfPath) else { return }
            let props = Set((attributeDict["properties"] ?? "").split(separator: " ").map(String.init))
            let item = EPUBManifestItem(
                id: id,
                href: resolvedHref,
                originalHref: rawHref,
                mediaType: mediaType,
                properties: props
            )
            manifestByID[id] = item
            manifestByHref[resolvedHref] = item
            if props.contains("cover-image") {
                coverImageManifestHrefs.append(resolvedHref)
            }
        case "spine":
            if let tocAttr = attributeDict["toc"], !tocAttr.isEmpty {
                ncxID = tocAttr
            }
            if attributeDict["page-progression-direction"]?.lowercased() == "rtl" {
                direction = .rightToLeft
            }
        case "itemref":
            guard let idref = attributeDict["idref"] else { return }
            let linear = attributeDict["linear"]?.lowercased() != "no"
            let props = Set((attributeDict["properties"] ?? "").split(separator: " ").map(String.init))
            spineRefs.append((idref: idref, linear: linear, properties: props))
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if activeMetadataTag != nil {
            buffer.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)

        if activeMetadataTag == local {
            switch local {
            case "title":
                if title.isEmpty && !text.isEmpty { title = text }
            case "creator":
                if !text.isEmpty && !authors.contains(text) { authors.append(text) }
            case "language":
                if language.isEmpty && !text.isEmpty { language = text }
            case "identifier":
                if !text.isEmpty {
                    if let uniqueIdentifierAttr, currentIdentifierID == uniqueIdentifierAttr {
                        primaryIdentifier = text
                    } else if fallbackIdentifier == nil {
                        fallbackIdentifier = text
                    }
                }
            case "meta":
                if currentMetaProperty == "rendition:layout", text.lowercased() == "pre-paginated" {
                    defaultLayout = .prePaginated
                }
                currentMetaProperty = nil
            default:
                break
            }
            activeMetadataTag = nil
            currentIdentifierID = nil
            buffer = ""
        }
        _ = elementStack.popLast()
    }
}

private final class EPUB3NavDelegate: NSObject, XMLParserDelegate {
    private let navPath: String
    private var inNav = false
    private var currentNavIsTOC = false
    private var navDepth = 0

    private final class PendingLI {
        var title: String = ""
        var href: String?
        var children: [TOCItem] = []
    }

    private var liStack: [PendingLI] = []
    private var anchorDepth = 0
    private var headingSpanDepth = 0
    private var textBuffer = ""
    private var counter = 0
    private var currentNavItems: [TOCItem] = []
    private var explicitTOCItems: [TOCItem] = []
    private var fallbackNavItems: [TOCItem] = []

    var tocItems: [TOCItem] {
        explicitTOCItems.isEmpty ? fallbackNavItems : explicitTOCItems
    }

    init(navPath: String) {
        self.navPath = navPath
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if local == "nav" {
            let epubType = (attributeDict["epub:type"] ?? attributeDict["role"] ?? "").lowercased()
            let isTOCType = epubType.split(whereSeparator: { $0.isWhitespace }).contains { $0 == "toc" || $0 == "doc-toc" }
            if !inNav {
                if isTOCType && explicitTOCItems.isEmpty {
                    inNav = true
                    currentNavIsTOC = true
                    currentNavItems = []
                    liStack = []
                    navDepth = 1
                    return
                } else if !isTOCType && explicitTOCItems.isEmpty && fallbackNavItems.isEmpty {
                    inNav = true
                    currentNavIsTOC = false
                    currentNavItems = []
                    liStack = []
                    navDepth = 1
                    return
                }
            } else {
                navDepth += 1
            }
        }

        guard inNav else { return }

        if local == "li" {
            liStack.append(PendingLI())
        } else if anchorDepth > 0 {
            if local == "a" {
                anchorDepth += 1
            }
        } else if headingSpanDepth > 0 {
            if local == "span" {
                headingSpanDepth += 1
            }
        } else if local == "a", let current = liStack.last, current.href == nil {
            current.href = attributeDict["href"]
            anchorDepth = 1
            textBuffer = ""
        } else if local == "span", let current = liStack.last, current.href == nil, current.title.isEmpty {
            headingSpanDepth = 1
            textBuffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if anchorDepth > 0 || headingSpanDepth > 0 {
            textBuffer.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        if inNav && local == "nav" {
            navDepth -= 1
            if navDepth <= 0 {
                if currentNavIsTOC {
                    explicitTOCItems = currentNavItems
                } else if fallbackNavItems.isEmpty {
                    fallbackNavItems = currentNavItems
                }
                inNav = false
                currentNavIsTOC = false
                currentNavItems = []
                liStack = []
            }
            return
        }
        guard inNav else { return }

        if local == "a", anchorDepth > 0 {
            anchorDepth -= 1
            if anchorDepth == 0 {
                let text = textBuffer
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, let current = liStack.last {
                    current.title = text
                }
                textBuffer = ""
            }
        } else if local == "span", headingSpanDepth > 0 {
            headingSpanDepth -= 1
            if headingSpanDepth == 0 {
                let text = textBuffer
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, let current = liStack.last, current.title.isEmpty {
                    current.title = text
                }
                textBuffer = ""
            }
        } else if local == "li", let finished = liStack.popLast() {
            let locator: ReadingLocator?
            if let raw = finished.href {
                let parts = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                let relPath = String(parts[0])
                let anchor: String?
                if parts.count > 1 {
                    let rawAnchor = String(parts[1])
                    anchor = rawAnchor.removingPercentEncoding ?? rawAnchor
                } else {
                    anchor = nil
                }
                if relPath.isEmpty {
                    locator = .epub(resourceHref: navPath, anchor: anchor, textOffset: nil, progression: nil)
                } else if let resolved = EPUBSanitizer.resolvePath(relPath, relativeTo: navPath) {
                    locator = .epub(resourceHref: resolved, anchor: anchor, textOffset: nil, progression: nil)
                } else {
                    locator = nil
                }
            } else {
                // Grouping span without an <a>: point to its first child rather than nav.xhtml.
                locator = finished.children.first?.locator
            }

            guard let resolvedLocator = locator else {
                // Skip unsafe/external or empty non-link TOC entries and promote any valid children.
                if let parent = liStack.last {
                    parent.children.append(contentsOf: finished.children)
                } else {
                    currentNavItems.append(contentsOf: finished.children)
                }
                return
            }

            counter += 1
            let hrefForID: String
            if case .epub(let h, _, _, _) = resolvedLocator {
                hrefForID = h
            } else {
                hrefForID = navPath
            }
            let item = TOCItem(
                id: "nav-\(counter)-\(hrefForID)",
                title: finished.title.isEmpty ? "Untitled" : finished.title,
                locator: resolvedLocator,
                children: finished.children
            )

            if let parent = liStack.last {
                parent.children.append(item)
            } else {
                currentNavItems.append(item)
            }
        }
    }
}

private final class EPUB2NCXDelegate: NSObject, XMLParserDelegate {
    private let ncxPath: String
    private final class PendingNavPoint {
        var id: String
        var title: String = ""
        var src: String?
        var children: [TOCItem] = []
        init(id: String) { self.id = id }
    }

    private var stack: [PendingNavPoint] = []
    private var inNavLabel = false
    private var inText = false
    private var textBuffer = ""
    private var counter = 0
    var tocItems: [TOCItem] = []

    init(ncxPath: String) {
        self.ncxPath = ncxPath
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        switch local {
        case "navpoint":
            stack.append(PendingNavPoint(id: attributeDict["id"] ?? UUID().uuidString))
        case "navlabel":
            inNavLabel = true
        case "text":
            if inNavLabel {
                inText = true
                textBuffer = ""
            }
        case "content":
            if let current = stack.last {
                current.src = attributeDict["src"]
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { textBuffer.append(string) }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        switch local {
        case "text":
            if inText {
                stack.last?.title = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                inText = false
                textBuffer = ""
            }
        case "navlabel":
            inNavLabel = false
        case "navpoint":
            guard let finished = stack.popLast() else { return }
            let raw = finished.src ?? ""
            let parts = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            let rel = String(parts[0])
            let anchor: String?
            if parts.count > 1 {
                let rawAnchor = String(parts[1])
                anchor = rawAnchor.removingPercentEncoding ?? rawAnchor
            } else {
                anchor = nil
            }
            guard let resolvedHref = EPUBSanitizer.resolvePath(rel, relativeTo: ncxPath) else {
                // Skip unsafe or external NCX targets instead of passing through raw relative paths.
                if let parent = stack.last {
                    parent.children.append(contentsOf: finished.children)
                } else {
                    tocItems.append(contentsOf: finished.children)
                }
                return
            }

            counter += 1
            let item = TOCItem(
                id: "ncx-\(counter)-\(finished.id)-\(resolvedHref)",
                title: finished.title.isEmpty ? "Untitled" : finished.title,
                locator: .epub(resourceHref: resolvedHref, anchor: anchor, textOffset: nil, progression: nil),
                children: finished.children
            )
            if let parent = stack.last {
                parent.children.append(item)
            } else {
                tocItems.append(item)
            }
        default:
            break
        }
    }
}
