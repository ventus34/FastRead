import CoreGraphics
import CryptoKit
@testable import FastReadCore
import Foundation
import Testing

@Suite("Reliability regressions")
struct ReliabilityRegressionTests {
    @MainActor
    @Test("Previously saved large CBZ history migrates and new fingerprints still detect replacement")
    func fingerprintMigration() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("state.json")
        let store = ReadingStateStore(fileURL: storeURL)
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let png = try TestFixtures.encodePNG(TestFixtures.makeSolidCGImage(width: 20, height: 30, red: 2, green: 3, blue: 4))
        for padding in [200_000, 500_000] {
            let url = directory.appendingPathComponent("book-\(padding).cbz")
            func writeBook(_ paddingData: Data) throws {
                try DocumentSubsetExporter.buildStoredZIPData(entries: [
                    ("01.png", png), ("02.png", png), ("padding", paddingData)
                ]).write(to: url)
            }
            var paddingData = Data(repeating: 1, count: padding)
            try writeBook(paddingData)
            let data = try Data(contentsOf: url)
            let identity = try DocumentIdentity.compute(for: url)
            var hasher = SHA256()
            var size = UInt64(data.count).littleEndian
            withUnsafeBytes(of: &size) { hasher.update(bufferPointer: $0) }
            hasher.update(data: data.prefix(65_536))
            hasher.update(data: data.suffix(65_536))
            let legacy = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            #expect(identity.legacyContentFingerprint == legacy)
            #expect(identity.contentFingerprint != legacy)
            let locator = ReadingLocator.image(assetID: "02.png", fallbackIndex: 1)
            let old = DocumentReadingState(
                canonicalPath: identity.canonicalPath, title: "Old book", format: .cbz,
                fileSize: identity.fileSize, contentFingerprint: legacy, fingerprintVersion: 1,
                locator: locator, direction: .leftToRight, layout: .singlePage,
                bookmarks: [BookBookmark(title: "Keep me", locator: locator)],
                annotations: [BookAnnotation(locator: locator, quote: "", note: "Keep note")]
            )
            // Simulate prior database JSON without the newly introduced version field.
            var oldJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
            oldJSON.removeValue(forKey: "fingerprintVersion")
            let decoded = try JSONDecoder().decode(DocumentReadingState.self, from: JSONSerialization.data(withJSONObject: oldJSON))
            try await store.saveState(decoded)
            if padding == 500_000 {
                // Older content had already been archived after a replacement.
                var replacement = old
                replacement.contentFingerprint = "different-content"
                replacement.fingerprintVersion = 2
                replacement.bookmarks = []
                replacement.annotations = []
                try await store.saveState(replacement)
            }
            var session: ReaderSession? = try await ReaderSession.open(url: url, stateStore: store, preferences: preferences)
            #expect(session?.currentPageIndex == 1)
            #expect(session?.bookmarks.first?.title == "Keep me")
            #expect(session?.annotations.first?.note == "Keep note")
            #expect(await store.state(for: identity)?.fingerprintVersion == 2)
            #expect(await ReadingStateStore(fileURL: storeURL).state(for: identity)?.contentFingerprint == identity.contentFingerprint)
            session = nil

            paddingData[padding / 2] = 2
            try writeBook(paddingData)
            let replaced = try DocumentIdentity.compute(for: url)
            #expect(await store.state(for: replaced) == nil)
        }
    }

    @Test("Archived copies keep independent notes after replacement and saves")
    func archivedCopyIsolation() async throws {
        let dir = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("state.json")
        let store = ReadingStateStore(fileURL: url)
        let locator = ReadingLocator.pdf(pageIndex: 1, verticalFraction: nil)
        func state(_ path: String, _ fingerprint: String, _ title: String) -> DocumentReadingState {
            DocumentReadingState(canonicalPath: path, title: title, format: .pdf, fileSize: 123,
                                 contentFingerprint: fingerprint, locator: locator, direction: .leftToRight,
                                 layout: .singlePage, bookmarks: [BookBookmark(title: title, locator: locator)])
        }
        let a = state("/a.pdf", "original", "A")
        let b = state("/b.pdf", "original", "B")
        try await store.saveState(a)
        try await store.saveState(b)
        try await store.saveState(state(a.canonicalPath, "replacement", "Replacement A"))
        try await store.saveState(b)
        try await store.saveState(state(b.canonicalPath, "replacement", "Replacement B"))
        let reopened = ReadingStateStore(fileURL: url)
        for expected in [a, b] {
            let id = DocumentIdentity(canonicalPath: expected.canonicalPath, fileSize: expected.fileSize,
                                      modificationTimestamp: 0, contentFingerprint: expected.contentFingerprint)
            #expect(await reopened.state(for: id)?.bookmarks.first?.title == expected.title)
        }
    }

    @Test("PDF gallery rejects changed illustration payload after indexing")
    func pdfIllustrationReplacement() async throws {
        let dir = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("book.pdf")
        let replacement = dir.appendingPathComponent("new.pdf")
        let image = try TestFixtures.makeSolidCGImage(width: 100, height: 100, red: 230, green: 0, blue: 0)
        let changed = try TestFixtures.makeSolidCGImage(width: 100, height: 100, red: 0, green: 0, blue: 230)
        try TestFixtures.makePDFWithEmbeddedImage(to: original, image: image)
        try TestFixtures.makePDFWithEmbeddedImage(to: replacement, image: changed)
        let engine = try PDFDocumentEngine(url: original)
        let items = try await engine.illustrations()
        let item = try #require(items.first)
        _ = try FileManager.default.replaceItemAt(original, withItemAt: replacement)
        await #expect(throws: DocumentError.self) {
            _ = try await engine.rawIllustrationData(id: item.id)
        }
    }

    @Test("Cancelling PDF indexing does not cache partial metadata and other callers can retry")
    func pdfIndexCancellation() async throws {
        let dir = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("album.pdf")
        let image = try TestFixtures.makeSolidCGImage(width: 128, height: 128, red: 7, green: 8, blue: 9)
        var pageBox = CGRect(x: 0, y: 0, width: 128, height: 128)
        let context = try #require(CGContext(url as CFURL, mediaBox: &pageBox, nil))
        for _ in 0..<120 {
            context.beginPDFPage(nil)
            context.draw(image, in: pageBox)
            context.endPDFPage()
        }
        context.closePDF()
        let engine = try PDFDocumentEngine(url: url)
        let cancelled = Task { try await engine.illustrations() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        let items = try await engine.illustrations()
        #expect(items.count == 120)
        #expect(items.last?.pageIndex == 119)
        #expect(!items.isEmpty)
    }

    @Test("An archive with exactly the configured number of entries can open")
    func exactHeaderLimit() throws {
        let dir = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("book.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "1.png", data: Data([1])), .init(path: "2.png", data: Data([2]))
        ], to: url)
        #expect(try LibArchiveReader.scan(url: url, limits: ZIPSecurityLimits(maxEntryCount: 2)).entries.count == 2)
        #expect(throws: DocumentError.self) {
            _ = try LibArchiveReader.scan(url: url, limits: ZIPSecurityLimits(maxEntryCount: 1))
        }
    }

    @MainActor
    @Test("Final spread reports full progress and persists it")
    func finalSpreadProgress() async throws {
        let dir = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("book.cbz")
        let png = try TestFixtures.encodePNG(TestFixtures.makeSolidCGImage(width: 20, height: 30, red: 2, green: 3, blue: 4))
        try TestFixtures.buildZIP(items: [.init(path: "01.png", data: png), .init(path: "02.png", data: png)], to: url)
        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: url, stateStore: store,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        session.autoJoinSpreads = false
        session.coverIsStandalone = false
        session.layout = .doublePage
        #expect(session.isAtEndOfDocument)
        #expect(session.progressFraction == 1)
        session.direction = .rightToLeft
        #expect(session.progressFraction == 1)
        await session.persistNow()
        #expect(await store.savedProgress()[session.identity.canonicalPath] == 1)
    }

    @MainActor
    @Test("Reflowable EPUB rejects range export and returning from a supplemental resource preserves the locator")
    func epubRangeAndSupplementalNavigation() async throws {
        let dir = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("book.epub")
        let image = try TestFixtures.makeSolidCGImage(width: 20, height: 30, red: 2, green: 3, blue: 4)
        try TestFixtures.makeReflowableEPUB3(to: url, largeImgData: TestFixtures.encodeJPEG(image),
                                             smallOrnamentData: TestFixtures.encodePNG(image))
        let session = try await ReaderSession.open(url: url,
            stateStore: ReadingStateStore(fileURL: dir.appendingPathComponent("state.json")),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        #expect(!session.supportsRangeExport)
        #expect(throws: DocumentError.self) { try session.validateRangeExport([0, 1]) }
        let mixedURL = dir.appendingPathComponent("mixed.epub")
        try TestFixtures.makeFixedLayoutRTLEPUB(to: mixedURL, page1JPEG: TestFixtures.encodeJPEG(image),
                                                page2PNG: TestFixtures.encodePNG(image))
        let mixed = try await ReaderSession.open(url: mixedURL,
            stateStore: ReadingStateStore(fileURL: dir.appendingPathComponent("mixed-state.json")),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        #expect(mixed.supportsRangeExport)
        try mixed.validateRangeExport([0])
        #expect(throws: DocumentError.self) { try mixed.validateRangeExport([0, 1]) }
        #expect(!mixed.canRenderExport(forPage: 1))
        let original = session.currentLocator()
        session.openSupplementalEPUBResourceHandler = { path, anchor in
            #expect(path == "notes.xhtml")
            #expect(anchor == "note1")
            return true
        }
        #expect(session.followEPUBLink(to: "notes.xhtml", anchor: "note1"))
        session.isDisplayingSupplementalEPUBPage = true
        #expect(session.canGoBack)
        session.goBack()
        #expect(!session.isDisplayingSupplementalEPUBPage)
        #expect(session.currentLocator() == original)

        let search = Task { await session.performSearch("Witaj") }
        await Task.yield()
        session.cancelSearch()
        search.cancel()
        await search.value
        #expect(!session.isSearching)
        #expect(session.searchResults.isEmpty)
        #expect(session.presentedSearchResult == nil)
    }
}
