import CoreGraphics
@testable import FastReadCore
import Foundation
@preconcurrency import PDFKit
import Testing

@Suite("PDF Engine Tests")
struct PDFEngineTests {
    @Test("PDF renders 612x792 pt page at 300 DPI to exact 2550x3300 px, extracts TOC and searches text")
    @MainActor
    func pdfRenderingTOCAndSearch() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "PDFTest")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfURL = dir.appendingPathComponent("sample.pdf")
        try TestFixtures.makeSyntheticPDF(to: pdfURL)

        let engine = try PDFDocumentEngine(url: pdfURL)
        let pageCount = await engine.pageCount
        let toc = await engine.toc
        #expect(pageCount == 2)
        try #require(toc.count == 2)
        #expect(toc[0].title == "Chapter One")
        #expect(toc[1].title == "Chapter Two")

        let rendered = try await engine.renderPage(at: 0, dpi: 300)
        #expect(rendered.width == 2550)
        #expect(rendered.height == 3300)

        let thumb = try await engine.thumbnail(at: 0, maxPixelSize: 200)
        #expect(max(thumb.width, thumb.height) <= 201)

        let results = await engine.search(query: "Alpha")
        try #require(results.count == 1)
        let hit = try #require(results.first?.pdfHighlightRects.first)
        #expect(results[0].locator == .pdf(pageIndex: 0, verticalFraction: Double(hit.midY)))

        // Spread export from two PDF pages at 150 DPI
        let p0 = try await engine.renderPage(at: 0, dpi: 150)
        let p1 = try await engine.renderPage(at: 1, dpi: 150)
        let spread = try SpreadCompositor.composite(left: p0, right: p1, options: SpreadCompositionOptions())
        #expect(spread.width == p0.width + p1.width)
        #expect(spread.height == p0.height)
    }

    @Test("Corrupted PDF yields controlled DocumentError")
    func corruptedPDFError() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "BadPDF")
        defer { try? FileManager.default.removeItem(at: dir) }

        let badURL = dir.appendingPathComponent("broken.pdf")
        try Data("NOT A REAL PDF".utf8).write(to: badURL)

        #expect {
            _ = try PDFDocumentEngine(url: badURL)
        } throws: { error in
            if case DocumentError.corruptedDocument = error { return true }
            return false
        }
    }

    @Test("PDF rotated 90 degrees with shifted CropBox renders full content without clipping")
    @MainActor
    func pdfRotatedShiftedCropBoxRendersFullContent() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "PDFRotCrop")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 400, height: 600)
        var cropBox = CGRect(x: 40, y: 60, width: 200, height: 300)
        guard let consumer = CGDataConsumer(data: pdfData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw DocumentError.corruptedDocument("Cannot create CGContext")
        }
        let cropData = withUnsafeBytes(of: &cropBox) {
            CFDataCreate(nil, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)!
        }
        ctx.beginPDFPage([kCGPDFContextCropBox: cropData] as CFDictionary)
        ctx.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)
        ctx.fill(cropBox)
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try #require(PDFDocument(data: pdfData as Data))
        let page = try #require(doc.page(at: 0))
        page.rotation = 90
        let pdfURL = dir.appendingPathComponent("rotated.pdf")
        doc.write(to: pdfURL)

        let engine = try PDFDocumentEngine(url: pdfURL)
        let rendered72 = try await engine.renderPage(at: 0, dpi: 72)
        #expect(rendered72.width == 300)
        #expect(rendered72.height == 200)

        let rendered300 = try await engine.renderPage(at: 0, dpi: 300)
        #expect(rendered300.width == 1250)
        #expect(rendered300.height == 833)

        // Verify pixels across all four quadrants + center are red, not clipped white
        let samplePoints = [
            (20, 20),
            (rendered300.width - 20, 20),
            (20, rendered300.height - 20),
            (rendered300.width - 20, rendered300.height - 20),
            (rendered300.width / 2, rendered300.height / 2)
        ]
        for (x, y) in samplePoints {
            let px = TestFixtures.pixelRGBA(of: rendered300, x: x, y: y)
            #expect(px.r > 200 && px.g < 60 && px.b < 60)
        }
    }

    @Test("PDF search locates and highlights separate occurrences on the same page")
    @MainActor
    func pdfSearchDistinctSnippetsPerOccurrence() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "PDFMultiHit")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = CGDataConsumer(data: pdfData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        ctx.beginPDFPage(nil)
        let lines = [
            ("First marker Needle appears near the opening sentence.", 700),
            ("Second marker Needle appears beside unique closing context.", 70)
        ]
        for (text, y) in lines {
            let attr = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            ctx.textPosition = CGPoint(x: 50, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        }
        ctx.endPDFPage()
        ctx.closePDF()

        let url = dir.appendingPathComponent("multi.pdf")
        try (pdfData as Data).write(to: url)

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: url, stateStore: store)
        session.layout = .continuous
        await session.performSearch("Needle")
        let hits = session.searchResults
        try #require(hits.count == 2)
        #expect(hits[0].snippet != hits[1].snippet)
        #expect(hits[0].snippet.contains("opening"))
        #expect(hits[1].snippet.contains("closing"))
        let top = try #require(hits[0].pdfHighlightRects.first)
        let bottom = try #require(hits[1].pdfHighlightRects.first)
        #expect(top.midY < 0.2)
        #expect(bottom.midY > 0.8)
        #expect(hits[0].locator != hits[1].locator)
        #expect(session.presentedSearchResult?.id == hits[0].id)
        #expect(session.currentLocator() == hits[0].locator)
        session.nextSearchResult()
        #expect(session.presentedSearchResult?.id == hits[1].id)
        #expect(session.currentLocator() == hits[1].locator)
        session.previousSearchResult()
        #expect(session.currentLocator() == hits[0].locator)
    }
}
