import CoreGraphics
import CryptoKit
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
    private var cachedIllustrationItems: [IllustrationItem]?
    private var illustrationItemByID: [String: IllustrationItem] = [:]
    private let illustrationDataCache = NSCache<NSString, NSData>()
    let sourceIdentity: DocumentIdentity
    private let sourceFileNumber: UInt64?
    private var extractionTask: Task<[IllustrationItem], Error>?
    private var extractionID: UUID?
    private var extractionWaiters: Set<UUID> = []

    public init(
        url: URL,
        password: String? = nil,
        cache: ImageCache = ImageCache(),
        identity precomputedIdentity: DocumentIdentity? = nil
    ) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            throw DocumentError.fileNotFound(resolved.path)
        }
        let identity = try precomputedIdentity ?? DocumentIdentity.compute(for: resolved)
        let fileNumber = try Self.fileNumber(at: resolved)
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

        self.sourceIdentity = identity
        self.sourceFileNumber = fileNumber
        self.url = resolved
        self.document = pdf
        self.password = password
        self.cache = cache
        self.pageCount = pdf.pageCount

        let attrs = pdf.documentAttributes ?? [:]
        let attrTitle = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        if let attrTitle, !attrTitle.isEmpty {
            title = attrTitle
        } else {
            title = resolved.deletingPathExtension().lastPathComponent
        }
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
        illustrationDataCache.totalCostLimit = 64 * 1024 * 1024
        illustrationDataCache.countLimit = 64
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

    public func detectWidePages() async -> Set<Int> {
        var wide = Set<Int>()
        for idx in 0..<pageCount {
            if Task.isCancelled { return wide }
            if let sz = try? pageSizePoints(at: idx), sz.height > 0, (sz.width / sz.height) >= 1.2 {
                wide.insert(idx)
            }
            if idx & 3 == 3 {
                await Task.yield()
            }
        }
        return wide
    }

    public func computeUniformWhiteMarginCropRect(sampleIndices: [Int]) async -> CGRect? {
        var unionRect: CGRect?
        for idx in sampleIndices where idx >= 0 && idx < pageCount {
            if Task.isCancelled { return nil }
            guard let img = try? renderPage(at: idx, dpi: 72) else { continue }
            let rect = await Task.detached(priority: .utility) {
                ImageDecoder.detectWhiteMarginCropRect(for: img)
            }.value
            if Task.isCancelled { return nil }
            unionRect = unionRect.map { $0.union(rect) } ?? rect
        }
        return unionRect?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// Lightweight cover thumbnail helper reusing the shared CoreGraphics PDF renderer.
    public static func renderCoverThumbnail(url: URL, maxPixelSize: Int) -> CGImage? {
        guard let pdf = PDFDocument(url: url),
              !pdf.isLocked,
              let page = pdf.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let rotation = ((page.rotation % 360) + 360) % 360
        let sizePt = (rotation == 90 || rotation == 270)
            ? CGSize(width: bounds.height, height: bounds.width)
            : bounds.size
        let maxPt = max(1.0, max(sizePt.width, sizePt.height))
        let scale = Double(max(32, maxPixelSize)) / maxPt
        let pixelW = max(1, Int((sizePt.width * scale).rounded()))
        let pixelH = max(1, Int((sizePt.height * scale).rounded()))
        guard (try? ImageDecoder.validateDimensions(width: pixelW, height: pixelH)) != nil else { return nil }
        return try? draw(page: page, pixelWidth: pixelW, pixelHeight: pixelH, scale: scale, backgroundColor: .white)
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

    public func search(query: String, maxResults: Int = 200) async -> [SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxResults > 0 else { return [] }

        struct RangeKey: Hashable {
            let pageIndex: Int
            let location: Int
            let length: Int
        }
        struct HitKey: Hashable {
            let pageIndex: Int
            let ranges: [RangeKey]
            let xBits: UInt64
            let yBits: UInt64
            let wBits: UInt64
            let hBits: UInt64
            let text: String
        }

        var results: [SearchResult] = []
        var cursor: PDFSelection?
        var seenHits = Set<HitKey>()

        while results.count < maxResults {
            if Task.isCancelled { break }
            guard let selection = document.findString(trimmed, fromSelection: cursor, withOptions: [.caseInsensitive]) else {
                break
            }
            guard let page = selection.pages.first else {
                if selection === cursor { break }
                cursor = selection
                continue
            }
            let pageIdx = document.index(for: page)
            guard pageIdx != NSNotFound else {
                if selection === cursor { break }
                cursor = selection
                continue
            }

            var rangeKeys: [RangeKey] = []
            for p in selection.pages {
                let pIdx = document.index(for: p)
                guard pIdx != NSNotFound else { continue }
                let count = selection.numberOfTextRanges(on: p)
                for i in 0..<count {
                    let r = selection.range(at: i, on: p)
                    rangeKeys.append(RangeKey(pageIndex: pIdx, location: r.location, length: r.length))
                }
            }

            let rawBounds = selection.bounds(for: page)
            let useBoundsFallback = rangeKeys.isEmpty
            let hitKey = HitKey(
                pageIndex: pageIdx,
                ranges: rangeKeys,
                xBits: useBoundsFallback ? Double(rawBounds.origin.x).bitPattern : 0,
                yBits: useBoundsFallback ? Double(rawBounds.origin.y).bitPattern : 0,
                wBits: useBoundsFallback ? Double(rawBounds.size.width).bitPattern : 0,
                hBits: useBoundsFallback ? Double(rawBounds.size.height).bitPattern : 0,
                text: selection.string ?? ""
            )
            // Guard against PDFKit findString returning the same match repeatedly on quirky ligatures/text.
            if !seenHits.insert(hitKey).inserted {
                break
            }
            cursor = selection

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
            if results.count % 10 == 0 {
                await Task.yield()
            }
        }
        return results
    }

    // MARK: - Embedded Illustrations Extraction

    public func illustrations(
        hideSmallOrnaments: Bool = false,
        hideDuplicates: Bool = false
    ) async throws -> [IllustrationItem] {
        let items = try await ensureExtractedIllustrationItems()
        return IllustrationFilter.filter(
            items,
            hideSmallOrnaments: hideSmallOrnaments,
            hideDuplicates: hideDuplicates
        )
    }

    public func rawIllustrationData(id: String) async throws -> Data {
        try Task.checkCancellation()
        if let cached = illustrationDataCache.object(forKey: id as NSString) {
            return cached as Data
        }
        _ = try await ensureExtractedIllustrationItems()
        guard let item = illustrationItemByID[id] else {
            throw DocumentError.missingResource(id)
        }
        if let cached = illustrationDataCache.object(forKey: id as NSString) {
            return cached as Data
        }
        let pdfURL = url
        let pdfPassword = password
        let pageIndex = item.pageIndex
        let identity = sourceIdentity
        let fileNumber = sourceFileNumber
        let extracted = try await BackgroundWork.runCancellable {
            guard try Self.sourceMatches(url: pdfURL, identity: identity, fileNumber: fileNumber) else {
                throw DocumentError.exportFailed("The PDF has changed. Reopen the document.")
            }
            return PDFImageExtractor.extractImageData(fromPDFAt: pdfURL, password: pdfPassword, pageIndex: pageIndex, id: id)
        }
        try Task.checkCancellation()
        guard let extracted,
              SHA256.hash(data: extracted).map({ String(format: "%02x", $0) }).joined() == item.sha256 else {
            throw DocumentError.exportFailed("The PDF illustration has changed or is unavailable. Reopen the document.")
        }
        illustrationDataCache.setObject(extracted as NSData, forKey: id as NSString, cost: max(1, extracted.count))
        return extracted
    }

    public func decodedIllustration(id: String) async throws -> CGImage {
        try Task.checkCancellation()
        let key = "pdf-ill-img:\(url.path)#\(id)"
        if let cached = cache.fullImage(forKey: key) {
            return cached
        }
        let raw = try await rawIllustrationData(id: id)
        let image = try ImageDecoder.decodeImage(data: raw)
        cache.setFullImage(image, forKey: key)
        return image
    }

    public func illustrationThumbnail(id: String, maxPixelSize: Int) async throws -> CGImage {
        try Task.checkCancellation()
        let key = "pdf-ill-thumb:\(url.path)#\(id)@\(maxPixelSize)"
        if let cached = cache.thumbnail(forKey: key) {
            return cached
        }
        let raw = try await rawIllustrationData(id: id)
        let thumb = try ImageDecoder.decodeThumbnail(data: raw, maxPixelSize: maxPixelSize)
        cache.setThumbnail(thumb, forKey: key)
        return thumb
    }

    private func ensureExtractedIllustrationItems() async throws -> [IllustrationItem] {
        try Task.checkCancellation()
        if let cachedIllustrationItems { return cachedIllustrationItems }

        let task: Task<[IllustrationItem], Error>
        let scanID: UUID
        if let existing = extractionTask, let id = extractionID {
            task = existing
            scanID = id
        } else {
            let pdfURL = url
            let pdfPassword = password
            let identity = sourceIdentity
            let fileNumber = sourceFileNumber
            task = Task.detached(priority: .userInitiated) {
                guard try Self.sourceMatches(url: pdfURL, identity: identity, fileNumber: fileNumber, verifyFingerprint: true) else {
                    throw DocumentError.corruptedDocument("The PDF has changed. Reopen the document to browse illustrations.")
                }
                let items = PDFImageExtractor.extractIllustrationItems(fromPDFAt: pdfURL, password: pdfPassword)
                try Task.checkCancellation()
                guard try Self.sourceMatches(url: pdfURL, identity: identity, fileNumber: fileNumber, verifyFingerprint: true) else {
                    throw DocumentError.corruptedDocument("The PDF changed while scanning illustrations. Reopen the document.")
                }
                return items
            }
            scanID = UUID()
            extractionTask = task
            extractionID = scanID
        }

        let waiter = UUID()
        extractionWaiters.insert(waiter)
        defer { removeExtractionWaiter(waiter, scanID: scanID) }
        let items = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.removeExtractionWaiter(waiter, scanID: scanID) }
        }
        try Task.checkCancellation()
        if extractionID == scanID, cachedIllustrationItems == nil {
            cachedIllustrationItems = items
            illustrationItemByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        }
        return cachedIllustrationItems ?? items
    }

    private static func fileNumber(at url: URL) throws -> UInt64? {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    private static func sourceMatches(
        url: URL, identity: DocumentIdentity, fileNumber: UInt64?, verifyFingerprint: Bool = false
    ) throws -> Bool {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.uint64Value == identity.fileSize,
              (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 == identity.modificationTimestamp,
              (attributes[.systemFileNumber] as? NSNumber)?.uint64Value == fileNumber else { return false }
        if verifyFingerprint {
            return identity.matchesContent(of: try DocumentIdentity.compute(for: url))
        }
        // On individual image reads the indexed SHA-256 is checked after decoding.
        return true
    }

    private func removeExtractionWaiter(_ waiter: UUID, scanID: UUID) {
        guard extractionID == scanID, extractionWaiters.remove(waiter) != nil else { return }
        if extractionWaiters.isEmpty {
            extractionTask?.cancel()
            extractionTask = nil
            extractionID = nil
        }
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
        try Task.checkCancellation()
        guard outDoc.write(to: destinationURL) else {
            throw DocumentError.exportFailed("Unable to write subset PDF")
        }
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
        var visited: Set<ObjectIdentifier> = [ObjectIdentifier(root)]
        return convertOutlineChildren(root, in: pdf, pathPrefix: "root", depth: 0, visited: &visited)
    }

    private static func convertOutlineChildren(
        _ outline: PDFOutline,
        in pdf: PDFDocument,
        pathPrefix: String,
        depth: Int,
        visited: inout Set<ObjectIdentifier>
    ) -> [TOCItem] {
        guard depth < 64 else { return [] }
        var items: [TOCItem] = []
        for idx in 0..<outline.numberOfChildren {
            guard let child = outline.child(at: idx) else { continue }
            let oid = ObjectIdentifier(child)
            guard visited.insert(oid).inserted else { continue }
            defer { visited.remove(oid) }
            let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var pageIdx = 0
            let destPage = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
            if let page = destPage {
                let resolved = pdf.index(for: page)
                if resolved != NSNotFound { pageIdx = resolved }
            }
            let nodePath = "\(pathPrefix)-\(idx)"
            let children = convertOutlineChildren(child, in: pdf, pathPrefix: nodePath, depth: depth + 1, visited: &visited)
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
