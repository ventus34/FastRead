import CoreGraphics
@testable import FastReadCore
import Foundation
import ImageIO
import Testing

@Suite("Export Pipeline & Spread Composition Tests")
struct ExportTests {
    @Test("Export Original writes exact SHA-256 bytes for JPEG without recompression")
    func exportOriginalLosslessJPEG() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "OrigExport")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 200, height: 300, red: 25, green: 140, blue: 220)
        let originalJPEG = try TestFixtures.encodeJPEG(img, quality: 0.87)
        let expectedSHA = TestFixtures.sha256Hex(originalJPEG)

        let cbzURL = dir.appendingPathComponent("comic.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "page_001.jpg", data: originalJPEG)
        ], to: cbzURL)

        let engine = try ImageDocumentEngine(url: cbzURL)
        let extracted = try await engine.rawData(at: 0)
        let destURL = dir.appendingPathComponent("exported_page_001.jpg")
        try ExportService.exportOriginalBytes(extracted, to: destURL, sourceDocumentURL: cbzURL)

        let exportedSHA = try TestFixtures.fileSHA256(destURL)
        #expect(exportedSHA == expectedSHA)
    }

    @Test("Spread composition combines two 1600x2400 pages into 3200x2400 with exact LTR/RTL pixel order")
    func spreadCompositionDimensionsAndDirectionPixels() throws {
        let redPage = try TestFixtures.makeSolidCGImage(width: 1600, height: 2400, red: 240, green: 20, blue: 20)
        let bluePage = try TestFixtures.makeSolidCGImage(width: 1600, height: 2400, red: 20, green: 40, blue: 240)

        let spread = PageSpread.pair(first: 0, second: 1) // 0=red, 1=blue

        // LTR: visual [0, 1] -> left=red, right=blue
        let ltrIndices = spread.visualIndices(direction: .leftToRight)
        let ltrImgs = [redPage, bluePage]
        let ltrOut = try SpreadCompositor.composite(
            left: ltrImgs[ltrIndices[0]],
            right: ltrImgs[ltrIndices[1]],
            options: SpreadCompositionOptions(gutterPixels: 0, scalingMode: .preserveSourceResolution)
        )
        #expect(ltrOut.width == 3200)
        #expect(ltrOut.height == 2400)
        let ltrLeftPx = TestFixtures.pixelRGBA(of: ltrOut, x: 100, y: 100)
        let ltrRightPx = TestFixtures.pixelRGBA(of: ltrOut, x: 2000, y: 100)
        #expect(ltrLeftPx.r > 200 && ltrLeftPx.b < 60)
        #expect(ltrRightPx.b > 200 && ltrRightPx.r < 60)

        // RTL: visual [1, 0] -> left=blue, right=red
        let rtlIndices = spread.visualIndices(direction: .rightToLeft)
        let rtlOut = try SpreadCompositor.composite(
            left: ltrImgs[rtlIndices[0]],
            right: ltrImgs[rtlIndices[1]],
            options: SpreadCompositionOptions(gutterPixels: 0, scalingMode: .preserveSourceResolution)
        )
        #expect(rtlOut.width == 3200)
        #expect(rtlOut.height == 2400)
        let rtlLeftPx = TestFixtures.pixelRGBA(of: rtlOut, x: 100, y: 100)
        let rtlRightPx = TestFixtures.pixelRGBA(of: rtlOut, x: 2000, y: 100)
        #expect(rtlLeftPx.b > 200 && rtlLeftPx.r < 60)
        #expect(rtlRightPx.r > 200 && rtlRightPx.b < 60)
    }

    @Test("Spread composition supports mixed sizes, scaling modes, alignment, gutter, and edge crop")
    func spreadMixedSizesCropAndGutter() throws {
        let tall = try TestFixtures.makeSolidCGImage(width: 400, height: 800, red: 10, green: 200, blue: 10)
        let short = try TestFixtures.makeSolidCGImage(width: 300, height: 400, red: 200, green: 200, blue: 10)

        // Preserve resolution + 40px gutter + bottom alignment + crop 20px left on tall
        let comp1 = try SpreadCompositor.composite(
            left: tall,
            right: short,
            options: SpreadCompositionOptions(
                gutterPixels: 40,
                scalingMode: .preserveSourceResolution,
                alignment: .bottom,
                backgroundColor: .black,
                leftCrop: EdgeInsetsPx(top: 0, left: 20, bottom: 0, right: 0)
            )
        )
        #expect(comp1.width == (400 - 20) + 40 + 300)
        #expect(comp1.height == 800)

        // Match larger height (800) preserves 300:400 aspect -> right becomes 600x800
        let comp2 = try SpreadCompositor.composite(
            left: tall,
            right: short,
            options: SpreadCompositionOptions(gutterPixels: 0, scalingMode: .matchMaxHeight)
        )
        #expect(comp2.width == 400 + 600)
        #expect(comp2.height == 800)
    }

    @Test("Export refuses to overwrite open source file or folder, and formats naming cleanly")
    func exportGuardAndNaming() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ExportGuard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("manga.cbz")
        try Data("source".utf8).write(to: src)

        #expect(throws: DocumentError.exportDestinationConflictsWithSource(src.standardizedFileURL.resolvingSymlinksInPath().path)) {
            try ExportService.exportOriginalBytes(Data("new".utf8), to: src, sourceDocumentURL: src)
        }

        #expect(ExportNaming.singlePageFilename(bookTitle: "My Book: Vol 1", oneBasedPage: 42, fileExtension: "jpg") == "My_Book__Vol_1_p0042.jpg")
        #expect(ExportNaming.spreadFilename(bookTitle: "Book Name", logicalFirstOneBased: 42, logicalSecondOneBased: 43, fileExtension: "png") == "Book_Name_p0042-0043.png")
        #expect(ExportNaming.illustrationFilename(bookTitle: "Book Name", oneBasedIndex: 7, fileExtension: "png") == "Book_Name_illustration_007.png")
        let sanitizedDotNewline = ExportNaming.singlePageFilename(bookTitle: "..hack//SIGN\nVol 1", oneBasedPage: 1, fileExtension: "png")
        #expect(!sanitizedDotNewline.hasPrefix("."))
        #expect(!sanitizedDotNewline.contains("\n"))
    }

    @Test("Batch export supports cancellation")
    func batchExportCancellation() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "BatchCancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let task = Task<[URL], Error> {
            try await ExportService.batchExport(itemCount: 100, destinationDirectory: dir) { idx, folder in
                try await Task.sleep(for: .milliseconds(20))
                let out = folder.appendingPathComponent("item_\(idx).txt")
                try Data("x".utf8).write(to: out)
                return out
            }
        }
        try await Task.sleep(for: .milliseconds(35))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("Concurrent batch exports reserve distinct names and preserve existing files")
    func concurrentBatchExportsPreserveEachFile() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ConcurrentExport")
        defer { try? FileManager.default.removeItem(at: dir) }

        let filename = "Same_Title_p0001.png"
        let existing = dir.appendingPathComponent(filename)
        let existingContents = Data([255])
        try existingContents.write(to: existing)
        let items = (0..<16).map { Data([UInt8($0)]) }

        let exported = try await withThrowingTaskGroup(of: [URL].self) { group in
            for data in items {
                group.addTask {
                    try await ExportService.batchExport(itemCount: 1, destinationDirectory: dir) { _, folder in
                        try ExportService.exportNewFile(data, named: filename, in: folder)
                    }
                }
            }
            var outputs: [URL] = []
            for try await batch in group { outputs.append(contentsOf: batch) }
            return outputs
        }

        #expect(Set(exported).count == items.count)
        #expect(try Set(exported.map { try Data(contentsOf: $0) }) == Set(items))
        #expect(try Data(contentsOf: existing) == existingContents)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == items.count + 1)
    }

    @Test("Export rejects writing into open source folder even with differing case spelling")
    func exportGuardBlocksCaseInsensitiveSourceFolder() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ExportCaseGuard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcFolder = dir.appendingPathComponent("MangaFolder", isDirectory: true)
        let subFolder = srcFolder.appendingPathComponent("Ch1", isDirectory: true)
        try FileManager.default.createDirectory(at: subFolder, withIntermediateDirectories: true)
        let img = try TestFixtures.makeSolidCGImage(width: 40, height: 40, red: 10, green: 20, blue: 30)
        try TestFixtures.encodePNG(img).write(to: subFolder.appendingPathComponent("01.png"))

        let caseVariantDest = dir
            .appendingPathComponent("MANGAFOLDER", isDirectory: true)
            .appendingPathComponent("new_export.png")

        #expect {
            try ExportService.exportOriginalBytes(Data([1, 2, 3]), to: caseVariantDest, sourceDocumentURL: srcFolder)
        } throws: { error in
            if case DocumentError.exportDestinationConflictsWithSource = error { return true }
            return false
        }
        #expect(!FileManager.default.fileExists(atPath: srcFolder.appendingPathComponent("new_export.png").path))
    }

    @Test("Cancelled single-file export throws CancellationError before writing file")
    func cancelledSingleExportWritesNothing() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "CancelSingle")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dest = dir.appendingPathComponent("should_not_exist.png")
        let img = try TestFixtures.makeSolidCGImage(width: 50, height: 50, red: 100, green: 100, blue: 100)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try ExportService.exportRenderedImage(img, format: .png, to: dest)
        }

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test("PageRangeParser validates and formats page ranges cleanly")
    func pageRangeParsingAndFormatting() throws {
        #expect(try PageRangeParser.parse("1-3, 5, 2-4", totalPages: 10) == [0, 1, 2, 3, 4])
        #expect(PageRangeParser.format([0, 1, 2, 4, 6, 7]) == "1-3, 5, 7-8")
        #expect(throws: (any Error).self) {
            _ = try PageRangeParser.parse("5-2", totalPages: 10)
        }
        #expect(throws: (any Error).self) {
            _ = try PageRangeParser.parse("11", totalPages: 10)
        }
    }

    @Test("DocumentSubsetExporter exports lossless subset CBZ and vector subset PDF")
    @MainActor
    func subsetCBZAndPDFExport() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "SubsetExport")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = try TestFixtures.makeSolidCGImage(width: 100, height: 150, red: 220, green: 20, blue: 20)
        let jpg1 = try TestFixtures.encodeJPEG(img1, quality: 0.9)
        let img2 = try TestFixtures.makeSolidCGImage(width: 100, height: 150, red: 20, green: 220, blue: 20)
        let jpg2 = try TestFixtures.encodeJPEG(img2, quality: 0.9)

        let cbzURL = dir.appendingPathComponent("src.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "01.jpg", data: jpg1),
            .init(path: "02.jpg", data: jpg2)
        ], to: cbzURL)

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: cbzURL, stateStore: store)

        let outCBZ = dir.appendingPathComponent("subset.cbz")
        try await DocumentSubsetExporter.exportSubsetCBZ(
            pageIndices: [1],
            sourceURL: cbzURL,
            destinationURL: outCBZ,
            format: .png,
            jpegQuality: 0.9,
            preferOriginal: true,
            originalPayload: { idx in try await session.originalExportPayload(forPage: idx) },
            renderPage: { idx in try await session.renderExportImage(forPage: idx) }
        )
        let subsetProvider = try CBZAssetProvider(cbzURL: outCBZ)
        #expect(subsetProvider.entries.count == 1)
        #expect(try subsetProvider.readRawData(at: 0) == jpg2)

        let outPDF = dir.appendingPathComponent("subset.pdf")
        try await DocumentSubsetExporter.exportSubsetPDF(
            pageIndices: [0, 1],
            engine: session.engine,
            sourceURL: cbzURL,
            destinationURL: outPDF,
            renderPage: { idx in try await session.renderExportImage(forPage: idx) }
        )
        let pdfCheck = try PDFDocumentEngine(url: outPDF)
        #expect(await pdfCheck.pageCount == 2)
    }

    @Test("AnnotationExporter formats highlights and bookmarks to Markdown")
    func annotationMarkdownExport() {
        let meta = DocumentMetadata(title: "Test Book", author: "Author", series: "Series", volume: "2", format: .epubReflowable)
        let ann = BookAnnotation(
            locator: .epub(resourceHref: "ch1.xhtml", anchor: nil, textOffset: 10, progression: 0.5),
            quote: "Important line",
            note: "My thought",
            color: .yellow,
            chapterTitle: "Chapter 1"
        )
        let bm = BookBookmark(title: "Key Spot", note: "Revisit", locator: .pdf(pageIndex: 3, verticalFraction: nil))
        let md = AnnotationExporter.exportMarkdown(metadata: meta, annotations: [ann], bookmarks: [bm])
        #expect(md.contains("# Test Book"))
        #expect(md.contains("**Author:** Author"))
        #expect(md.contains("> Important line"))
        #expect(md.contains("My thought"))
        #expect(md.contains("- **Key Spot** (Page 4) — Revisit"))
    }

    @Test("SpreadCompositor rejects huge insets safely, ExportNaming truncates long titles, and runCancellable propagates cancellation")
    func compositorNamingAndCancellationPropagation() async throws {
        let img = try TestFixtures.makeSolidCGImage(width: 40, height: 40, red: 100, green: 100, blue: 100)
        #expect(throws: (any Error).self) {
            _ = try SpreadCompositor.crop(img, insets: EdgeInsetsPx(top: 0, left: Int.max, bottom: 0, right: 0))
        }
        let layout = SpreadCompositor.computeLayout(
            leftSize: CGSize(width: 100, height: 100),
            rightSize: CGSize(width: 100, height: 100),
            options: SpreadCompositionOptions(gutterPixels: Int.max)
        )
        #expect(layout.canvasWidth > 0)

        let longTitle = String(repeating: "A", count: 400)
        let sanitized = ExportNaming.sanitizeBookTitle(longTitle)
        #expect(sanitized.utf8.count <= 120)

        let nanBM = BookBookmark(title: "Nan", locator: .epub(resourceHref: "ch1.xhtml", anchor: nil, textOffset: nil, progression: .nan))
        let md = AnnotationExporter.exportMarkdown(
            metadata: DocumentMetadata(title: "T", format: .epubReflowable),
            annotations: [],
            bookmarks: [nanBM]
        )
        #expect(md.contains("Nan"))

        let task = Task {
            try await ExportService.runCancellable {
                try Task.checkCancellation()
                return 42
            }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("exportSubsetCBZ with requireOriginal throws when original payload is missing")
    @MainActor
    func subsetCBZRequireOriginalThrows() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "SubsetRequireOrig")
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("src.pdf")
        try TestFixtures.makeSyntheticPDF(to: src)
        let dest = dir.appendingPathComponent("out.cbz")

        await #expect {
            try await DocumentSubsetExporter.exportSubsetCBZ(
                pageIndices: [0],
                sourceURL: src,
                destinationURL: dest,
                format: .png,
                jpegQuality: 0.9,
                preferOriginal: true,
                requireOriginal: true,
                originalPayload: { _ in nil },
                renderPage: { _ in
                    try TestFixtures.makeSolidCGImage(width: 20, height: 20, red: 255, green: 0, blue: 0)
                }
            )
        } throws: { error in
            if case DocumentError.exportFailed = error { return true }
            return false
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test("canRenderSpreadExport checks both pages in mixed fixed-layout EPUB")
    @MainActor
    func mixedFixedEPUBSpreadExportEligibility() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "MixedFixedSpread")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = try TestFixtures.makeSolidCGImage(width: 200, height: 300, red: 180, green: 60, blue: 60)
        let img2 = try TestFixtures.makeSolidCGImage(width: 200, height: 300, red: 60, green: 180, blue: 60)
        let epubURL = dir.appendingPathComponent("mixed.epub")
        try TestFixtures.makeFixedLayoutRTLEPUB(
            to: epubURL,
            page1JPEG: try TestFixtures.encodeJPEG(img1),
            page2PNG: try TestFixtures.encodePNG(img2)
        )

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: epubURL, stateStore: store)
        #expect(session.canRenderExport(forPage: 0) == true)
        #expect(session.canRenderExport(forPage: 1) == false)
        #expect(session.canRenderSpreadExport(leftPageIndex: 0, rightPageIndex: 1) == false)
        #expect(session.canRenderSpreadExport(leftPageIndex: 0, rightPageIndex: 0) == true)
    }

    @Test("ImageEncoder preserves 16-bit depth for PNG exports")
    func imageEncoderPreserves16BitPNG() throws {
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        #if _endian(little)
        let byteOrder16 = CGBitmapInfo.byteOrder16Little.rawValue
        #else
        let byteOrder16 = CGBitmapInfo.byteOrder16Big.rawValue
        #endif
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | byteOrder16
        let ctx = try #require(CGContext(
            data: nil,
            width: 16,
            height: 16,
            bitsPerComponent: 16,
            bytesPerRow: 16 * 8,
            space: srgb,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let img16 = try #require(ctx.makeImage())
        #expect(img16.bitsPerComponent == 16)

        let pngData = try ImageEncoder.encode(img16, format: .png)
        let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.bitsPerComponent == 16)
    }
}
