import CoreGraphics
import Foundation

extension ReaderSession {
    // MARK: - Export Data Providers & Technical Inspector

    public func canExportOriginal(forPage pageIndex: Int) -> Bool {
        switch engine {
        case .image:
            return true
        case .pdf:
            return false
        case .epub(let epub):
            guard epub.package.spine.indices.contains(pageIndex) else { return false }
            return epub.package.spine[pageIndex].directImageAssetPath != nil
        }
    }

    public func originalFileExtension(forPage pageIndex: Int) -> String? {
        switch engine {
        case .image(let img):
            return img.entry(at: pageIndex)?.fileExtension
        case .pdf:
            return nil
        case .epub(let epub):
            guard epub.package.spine.indices.contains(pageIndex),
                  let path = epub.package.spine[pageIndex].directImageAssetPath else { return nil }
            let ext = (path as NSString).pathExtension.lowercased()
            return ext.isEmpty ? nil : ext
        }
    }

    public func originalExportPayload(forPage pageIndex: Int) async throws -> (data: Data, fileExtension: String)? {
        switch engine {
        case .image(let img):
            let data = try await img.rawData(at: pageIndex)
            let ext = img.entry(at: pageIndex)?.fileExtension ?? "png"
            return (data, ext)
        case .pdf:
            return nil
        case .epub(let epub):
            if let direct = try await epub.directOriginalImage(forSpineIndex: pageIndex) {
                return (direct.data, direct.fileExtension)
            }
            return nil
        }
    }

    public var supportsRangeExport: Bool {
        if case .epub(let epub) = engine {
            return metadata.format == .epubFixed && epub.package.spine.contains { $0.directImageAssetPath != nil }
        }
        return capabilities.supportsRenderedExport
    }

    public func validateRangeExport(_ pageIndices: [Int]) throws {
        guard !pageIndices.isEmpty,
              pageIndices.allSatisfy({ (0..<totalPages).contains($0) }) else {
            throw DocumentError.exportFailed("Invalid page range.")
        }
        guard supportsRangeExport else {
            throw DocumentError.exportFailed("This EPUB supports exporting only the visible reading area.")
        }
        if case .epub(let epub) = engine,
           let unavailable = pageIndices.first(where: { epub.package.spine[$0].directImageAssetPath == nil }) {
            throw DocumentError.exportFailed("Page \(unavailable + 1) requires a WebKit snapshot. Open it separately to export the visible area.")
        }
    }

    public func canRenderExport(forPage pageIndex: Int) -> Bool {
        guard capabilities.supportsRenderedExport, (0..<totalPages).contains(pageIndex) else { return false }
        if case .epub(let epub) = engine {
            return epub.package.spine[pageIndex].directImageAssetPath != nil
                || (pageIndex == activePageIndex && captureWebSnapshotHandler != nil && !isDisplayingSupplementalEPUBPage)
        }
        return true
    }

    public func canRenderSpreadExport(leftPageIndex: Int, rightPageIndex: Int) -> Bool {
        canRenderExport(forPage: leftPageIndex) && canRenderExport(forPage: rightPageIndex)
    }

    public func renderExportImage(
        forPage pageIndex: Int,
        pdfDPI: Double = 300,
        backgroundColor: RGBAColor = .white
    ) async throws -> CGImage {
        switch engine {
        case .image(let img):
            return try await img.decodedImage(at: pageIndex)
        case .pdf(let pdf):
            return try await pdf.renderPage(at: pageIndex, dpi: pdfDPI, backgroundColor: backgroundColor)
        case .epub(let epub):
            if let directImg = try await epub.decodedFixedImage(atSpineIndex: pageIndex) {
                return directImg
            }
            if pageIndex == activePageIndex, !isDisplayingSupplementalEPUBPage,
               let snapshotHandler = captureWebSnapshotHandler {
                return try await snapshotHandler()
            }
            throw DocumentError.exportFailed("Open this EPUB section in the reader before capturing a rendered snapshot.")
        }
    }

    public func inspectDocumentInfo() async -> DocumentTechnicalInfo {
        let pageIdx = activePageIndex
        var dimsText: String?
        var colorSpace: String?
        var codec: String?
        var pageByteSize: UInt64?
        var isWide: Bool?
        var epubVersion: String?
        var fonts: [String] = []

        switch engine {
        case .image(let img):
            if let entry = img.entry(at: pageIdx) {
                pageByteSize = entry.byteSize
                codec = entry.fileExtension.uppercased()
            }
            if let tech = await img.technicalInfo(at: pageIdx) {
                dimsText = "\(tech.dimensions.width) × \(tech.dimensions.height) px"
                colorSpace = tech.colorSpaceName
                if let techCodec = tech.codecName { codec = techCodec }
                isWide = tech.dimensions.isWideSpread || effectiveWidePages.contains(pageIdx)
            }
        case .pdf(let pdf):
            if let pt = try? await pdf.pageSizePoints(at: pageIdx) {
                let inchesW = String(format: "%.2f", pt.width / 72.0)
                let inchesH = String(format: "%.2f", pt.height / 72.0)
                dimsText = "\(Int(pt.width.rounded())) × \(Int(pt.height.rounded())) pt (\(inchesW)\" × \(inchesH)\")"
                isWide = (pt.height > 0 && pt.width / pt.height >= 1.2) || effectiveWidePages.contains(pageIdx)
            }
            codec = "PDF Vector / Embedded Streams"
            colorSpace = "PDF Device / ICC"
        case .epub(let epub):
            epubVersion = epub.package.epubVersion ?? "EPUB"
            fonts = epub.embeddedFonts()
            if let direct = try? await epub.directOriginalImage(forSpineIndex: pageIdx) {
                pageByteSize = UInt64(direct.data.count)
                codec = direct.fileExtension.uppercased()
                if let tech = ImageDecoder.inspectImageInfo(data: direct.data) {
                    dimsText = "\(tech.dimensions.width) × \(tech.dimensions.height) px"
                    isWide = tech.dimensions.isWideSpread || effectiveWidePages.contains(pageIdx)
                    colorSpace = tech.colorSpaceName
                }
            }
        }

        return DocumentTechnicalInfo(
            title: metadata.title,
            author: metadata.author,
            series: metadata.series,
            volume: metadata.volume,
            language: metadata.language,
            format: metadata.format,
            canonicalPath: identity.canonicalPath,
            fileSizeBytes: identity.fileSize,
            modificationTimestamp: identity.modificationTimestamp,
            pageCount: totalPages,
            currentPageLabel: positionStatusLabel,
            currentPageDimensions: dimsText,
            currentPageColorSpace: colorSpace,
            currentPageCodec: codec,
            currentPageByteSize: pageByteSize,
            isCurrentPageWide: isWide,
            epubVersion: epubVersion,
            epubEmbeddedFonts: fonts
        )
    }
}
