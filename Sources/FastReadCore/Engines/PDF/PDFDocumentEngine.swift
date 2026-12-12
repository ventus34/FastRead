import CoreGraphics
import Foundation
@preconcurrency import PDFKit

public actor PDFDocumentEngine {
    public let url: URL
    public let metadata: DocumentMetadata
    public let toc: [TOCItem]
    public let cache: ImageCache
    public let pageCount: Int

    private let document: PDFDocument
    private let password: String?
    private var cachedIllustrations: [ExtractedPDFImage]?
    private var illustrationByID: [String: ExtractedPDFImage] = [:]

    public init(url: URL, password: String? = nil, cache: ImageCache = ImageCache()) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            throw DocumentError.fileNotFound(resolved.path)
        }
        guard let pdf = PDFDocument(url: resolved) else {
            throw DocumentError.corruptedDocument("Unable to open PDF '\(resolved.lastPathComponent)'")
        }
        if pdf.isLocked {
            if let password, pdf.unlock(withPassword: password) {
                // Unlocked cleanly
            } else {
                throw DocumentError.passwordRequired(resolved.lastPathComponent)
            }
        }
        guard pdf.pageCount > 0 else {
            throw DocumentError.corruptedDocument("PDF contains zero pages")
        }

        self.url = resolved
        self.document = pdf
        self.password = password
        self.cache = cache
        self.pageCount = pdf.pageCount

        let attrs = pdf.documentAttributes ?? [:]
        let attrTitle = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (attrTitle?.isEmpty == false)
            ? attrTitle!
            : resolved.deletingPathExtension().lastPathComponent
        let author = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        self.metadata = DocumentMetadata(
            title: title,
            author: (author?.isEmpty == false) ? author : nil,
            format: .pdf,
            pageCount: pdf.pageCount,
            defaultDirection: .leftToRight,
            defaultLayout: .singlePage
        )

        self.toc = Self.extractOutline(from: pdf)
    }

    public func pageSizePoints(at index: Int) throws -> CGSize {
        guard let page = document.page(at: index) else {
            throw DocumentError.missingResource("PDF page \(index + 1)")
        }
        let bounds = page.bounds(for: .cropBox)
        let rotation = ((page.rotation % 360) + 360) % 360
        if rotation == 90 || rotation == 270 {
            return CGSize(width: bounds.height, height: bounds.width)
        }
        return bounds.size
    }

    public func detectWidePages() -> Set<Int> {
        var wide = Set<Int>()
        for idx in 0..<pageCount {
            if Task.isCancelled { return wide }
            if let sz = try? pageSizePoints(at: idx), sz.height > 0, (sz.width / sz.height) >= 1.2 {
                wide.insert(idx)
            }
        }
        return wide
    }

    public func computeUniformWhiteMarginCropRect(sampleIndices: [Int]) -> CGRect? {
        var unionRect: CGRect?
        for idx in sampleIndices where idx >= 0 && idx < pageCount {
            if Task.isCancelled { return nil }
            guard let img = try? renderPage(at: idx, dpi: 72) else { continue }
            let rect = ImageDecoder.detectWhiteMarginCropRect(for: img)
            unionRect = unionRect.map { $0.union(rect) } ?? rect
        }
        return unionRect?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// Renders a PDF page at an exact DPI (72 PDF points = 1 inch) into an sRGB `CGImage`.
    /// Example: a 612 x 792 pt US Letter page at 300 DPI produces exactly 2550 x 3300 px.
    public func renderPage(
        at index: Int,
        dpi: Double = 144.0,
        backgroundColor: RGBAColor = .white
    ) throws -> CGImage {
        guard let page = document.page(at: index) else {
            throw DocumentError.missingResource("PDF page \(index + 1)")
        }

        let safeDPI = max(18.0, min(1200.0, dpi))
        let scale = safeDPI / 72.0
        let sizePt = try pageSizePoints(at: index)
        let pixelW = max(1, Int((sizePt.width * scale).rounded()))
        let pixelH = max(1, Int((sizePt.height * scale).rounded()))
        try ImageDecoder.validateDimensions(width: pixelW, height: pixelH)

        let cacheKey = "pdf:\(url.path)#\(index)@dpi\(Int(safeDPI.rounded()))"
        if backgroundColor == .white, let cached = cache.fullImage(forKey: cacheKey) {
            return cached
        }

        let rendered = try Self.draw(
            page: page,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            scale: scale,
            backgroundColor: backgroundColor
        )

        if backgroundColor == .white {
            cache.setFullImage(rendered, forKey: cacheKey)
        }
        return rendered
    }

    public func renderPage(
        at index: Int,
        maxPixelSize: Int,
        backgroundColor: RGBAColor = .white
    ) throws -> CGImage {
        let sizePt = try pageSizePoints(at: index)
        let maxPt = max(1.0, max(sizePt.width, sizePt.height))
        let scale = Double(max(32, maxPixelSize)) / maxPt
        let dpi = scale * 72.0
        return try renderPage(at: index, dpi: dpi, backgroundColor: backgroundColor)
    }

    public func thumbnail(at index: Int, maxPixelSize: Int = 240) throws -> CGImage {
        let cacheKey = "pdfthumb:\(url.path)#\(index)@\(maxPixelSize)"
        if let cached = cache.thumbnail(forKey: cacheKey) {
            return cached
        }
        guard let page = document.page(at: index) else {
            throw DocumentError.missingResource("PDF page \(index + 1)")
        }
        let sizePt = try pageSizePoints(at: index)
        let maxPt = max(1.0, max(sizePt.width, sizePt.height))
        let scale = Double(max(32, maxPixelSize)) / maxPt
        let pixelW = max(1, Int((sizePt.width * scale).rounded()))
        let pixelH = max(1, Int((sizePt.height * scale).rounded()))
        let thumb = try Self.draw(
            page: page,
            pixelWidth: pixelW,
            pixelHeight: pixelH,
            scale: scale,
            backgroundColor: .white
        )
        cache.setThumbnail(thumb, forKey: cacheKey)
        return thumb
    }

    public func search(query: String, maxResults: Int = 200) -> [SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxResults > 0 else { return [] }

        var results: [SearchResult] = []
        var cursor: PDFSelection?

        while results.count < maxResults {
            if Task.isCancelled { break }
            guard let selection = document.findString(trimmed, fromSelection: cursor, withOptions: [.caseInsensitive]) else {
                break
            }
            cursor = selection
            guard let page = selection.pages.first else { continue }
            let pageIdx = document.index(for: page)
            guard pageIdx != NSNotFound else { continue }

            let snippet = Self.extractSelectionSnippet(selection: selection, page: page, fallbackMatch: trimmed)
            let rects = Self.highlightRects(for: selection, on: page)
            results.append(
                SearchResult(
                    title: "Page \(pageIdx + 1)",
                    snippet: snippet,
                    locator: .pdf(pageIndex: pageIdx, verticalFraction: rects.first.map { Double($0.midY) }),
                    pdfHighlightRects: rects
                )
            )
        }
        return results
    }

    // MARK: - Embedded Illustrations Extraction

    public func illustrations(
        hideSmallOrnaments: Bool = false,
        hideDuplicates: Bool = false
    ) -> [IllustrationItem] {
        let extracted = ensureExtractedIllustrations()
        return EPUBIllustrationExtractor.filter(
            extracted.map(\.item),
            hideSmallOrnaments: hideSmallOrnaments,
            hideDuplicates: hideDuplicates
        )
    }

    public func rawIllustrationData(id: String) throws -> Data {
        _ = ensureExtractedIllustrations()
        guard let found = illustrationByID[id] else {
            throw DocumentError.missingResource(id)
        }
        return found.data
    }

    public func decodedIllustration(id: String) throws -> CGImage {
        try Task.checkCancellation()
        let key = "pdf-ill-img:\(url.path)#\(id)"
        if let cached = cache.fullImage(forKey: key) {
            return cached
        }
        let raw = try rawIllustrationData(id: id)
        let image = try ImageDecoder.decodeImage(data: raw)
        cache.setFullImage(image, forKey: key)
        return image
    }

    public func illustrationThumbnail(id: String, maxPixelSize: Int) throws -> CGImage {
        try Task.checkCancellation()
        let key = "pdf-ill-thumb:\(url.path)#\(id)@\(maxPixelSize)"
        if let cached = cache.thumbnail(forKey: key) {
            return cached
        }
        let raw = try rawIllustrationData(id: id)
        let thumb = try ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize)
        cache.setThumbnail(thumb, forKey: key)
        return thumb
    }

    private func ensureExtractedIllustrations() -> [ExtractedPDFImage] {
        if let cachedIllustrations {
            return cachedIllustrations
        }
        let extracted = PDFImageExtractor.extractImages(fromPDFAt: url, password: password)
        if !Task.isCancelled {
            cachedIllustrations = extracted
            var map: [String: ExtractedPDFImage] = [:]
            map.reserveCapacity(extracted.count)
            for item in extracted {
                map[item.item.id] = item
            }
            illustrationByID = map
        }
        return extracted
    }

    /// Creates a vector-preserving copy of selected pages at `destinationURL`.
    public func exportSubsetPDF(pageIndices: [Int], to destinationURL: URL) throws {
        let outDoc = PDFDocument()
        for idx in pageIndices {
            try Task.checkCancellation()
            guard let page = document.page(at: idx),
                  let copyPage = page.copy() as? PDFPage else { continue }
            outDoc.insert(copyPage, at: outDoc.pageCount)
        }
        guard outDoc.pageCount > 0 else {
            throw DocumentError.exportFailed("No PDF pages available to export")
        }
        guard let data = outDoc.dataRepresentation() else {
            throw DocumentError.exportFailed("Unable to serialize subset PDF")
        }
        try data.write(to: destinationURL, options: .atomic)
    }

    private static func highlightRects(for selection: PDFSelection, on page: PDFPage) -> [CGRect] {
        let transform = page.transform(for: .cropBox)
        let cropBox = page.bounds(for: .cropBox).applying(transform)
        guard cropBox.width > 0, cropBox.height > 0 else { return [] }

        let lines = selection.selectionsByLine()
        return (lines.isEmpty ? [selection] : lines).compactMap { line in
            let bounds = line.bounds(for: page).applying(transform).intersection(cropBox)
            guard !bounds.isEmpty else { return nil }
            return CGRect(
                x: (bounds.minX - cropBox.minX) / cropBox.width,
                y: (cropBox.maxY - bounds.maxY) / cropBox.height,
                width: bounds.width / cropBox.width,
                height: bounds.height / cropBox.height
            )
        }
    }

    // MARK: - CoreGraphics Drawing

    private static func draw(
        page: PDFPage,
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double,
        backgroundColor: RGBAColor
    ) throws -> CGImage {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw DocumentError.corruptedDocument("Unable to create graphics context for PDF page")
        }

        ctx.interpolationQuality = .high
        ctx.setFillColor(
            red: backgroundColor.red,
            green: backgroundColor.green,
            blue: backgroundColor.blue,
            alpha: backgroundColor.alpha
        )
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        guard let image = ctx.makeImage() else {
            throw DocumentError.corruptedDocument("PDF page rendering produced no image")
        }
        return image
    }

    static func extractOutline(from pdf: PDFDocument) -> [TOCItem] {
        guard let root = pdf.outlineRoot else { return [] }
        return convertOutlineChildren(root, in: pdf, pathPrefix: "root")
    }

    private static func convertOutlineChildren(_ outline: PDFOutline, in pdf: PDFDocument, pathPrefix: String) -> [TOCItem] {
        var items: [TOCItem] = []
        for idx in 0..<outline.numberOfChildren {
            guard let child = outline.child(at: idx) else { continue }
            let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var pageIdx = 0
            let destPage = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
            if let page = destPage {
                let resolved = pdf.index(for: page)
                if resolved != NSNotFound { pageIdx = resolved }
            }
            let nodePath = "\(pathPrefix)-\(idx)"
            let children = convertOutlineChildren(child, in: pdf, pathPrefix: nodePath)
            items.append(
                TOCItem(
                    id: "pdf-toc-\(nodePath)-\(pageIdx)",
                    title: label.isEmpty ? "Page \(pageIdx + 1)" : label,
                    locator: .pdf(pageIndex: pageIdx, verticalFraction: nil),
                    children: children
                )
            )
        }
        return items
    }

    private static func extractSelectionSnippet(selection: PDFSelection, page: PDFPage, fallbackMatch: String) -> String {
        if let extended = selection.copy() as? PDFSelection {
            extended.extend(atStart: 35)
            extended.extend(atEnd: 55)
            if let rawText = extended.string {
                let normalized = rawText
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !normalized.isEmpty {
                    return normalized
                }
            }
        }
        let pageText = page.string ?? ""
        let matchText = selection.string ?? fallbackMatch
        return buildSnippet(pageText: pageText, match: matchText)
    }

    private static func buildSnippet(pageText: String, match: String) -> String {
        guard let range = pageText.range(of: match, options: .caseInsensitive) else {
            return String(pageText.prefix(100)).replacingOccurrences(of: "\n", with: " ")
        }
        let start = pageText.index(range.lowerBound, offsetBy: -35, limitedBy: pageText.startIndex) ?? pageText.startIndex
        let end = pageText.index(range.upperBound, offsetBy: 55, limitedBy: pageText.endIndex) ?? pageText.endIndex
        let raw = String(pageText[start..<end]).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
