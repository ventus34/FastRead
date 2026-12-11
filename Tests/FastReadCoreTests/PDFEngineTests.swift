@testable import FastReadCore
import Foundation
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
        #expect(results.count == 1)
        #expect(results[0].locator == .pdf(pageIndex: 0, verticalFraction: nil))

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
}
