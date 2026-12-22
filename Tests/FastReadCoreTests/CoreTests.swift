import AppKit
import CoreGraphics
import CoreText
@testable import FastReadCore
import Foundation
import Testing

@Suite("Core Models, Sorting, Spreads, and Persistence")
struct CoreTests {
    @Test("NaturalSort orders 1, 2, 10 and chapters numerically")
    func naturalSortOrdering() {
        let input = ["10.jpg", "2.jpg", "1.jpg", "ch10/page2.png", "ch2/page10.png", "ch2/page2.png"]
        let sorted = input.sorted { NaturalSort.compare($0, $1) == .orderedAscending }
        #expect(sorted == [
            "1.jpg",
            "2.jpg",
            "10.jpg",
            "ch2/page2.png",
            "ch2/page10.png",
            "ch10/page2.png"
        ])
    }

    @Test("SpreadPlanner preserves every page without loss or duplication across cover, shift, and wide pages")
    func spreadPlannerInvariants() {
        let widePages: Set<Int> = [4]
        for pageCount in [1, 2, 5, 6, 9] {
            for cover in [false, true] {
                for shift in [false, true] {
                    let spreads = SpreadPlanner.plan(
                        pageCount: pageCount,
                        layout: .doublePage,
                        coverIsStandalone: cover,
                        pairingShift: shift,
                        widePageIndices: widePages
                    )
                    let flattened = spreads.flatMap(\.logicalIndices)
                    #expect(flattened == Array(0..<pageCount))

                    for spread in spreads {
                        if spread.logicalIndices.contains(4) {
                            #expect(spread == .single(4))
                        }
                    }
                }
            }
        }
    }

    @Test("SpreadPlanner RTL vs LTR visual order and position preservation")
    func spreadVisualOrderAndPosition() {
        let spread = PageSpread.pair(first: 41, second: 42) // 1-based 42 and 43
        #expect(spread.visualIndices(direction: .leftToRight) == [41, 42])
        #expect(spread.visualIndices(direction: .rightToLeft) == [42, 41])
        #expect(spread.displayRangeLabel(totalPages: 286) == "42–43 / 286")

        let spreads = SpreadPlanner.plan(
            pageCount: 10,
            layout: .doublePage,
            coverIsStandalone: true,
            pairingShift: false,
            widePageIndices: []
        )
        let idxContaining5 = SpreadPlanner.spreadIndex(containingPage: 5, in: spreads)
        #expect(spreads[idxContaining5].contains(5))
    }

    @Test("ReadingStateStore persists state and discards stale locator when file at same path changes")
    func stateStorePersistenceAndReplacementGuard() async throws {
        let tempDir = try TestFixtures.makeTempDir(prefix: "StateTest")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("state.json")
        let docURL = tempDir.appendingPathComponent("book.cbz")
        try Data("version-one-content".utf8).write(to: docURL)

        let store = ReadingStateStore(fileURL: storeURL)
        let id1 = try DocumentIdentity.compute(for: docURL)
        let state = DocumentReadingState(
            canonicalPath: id1.canonicalPath,
            title: "Book",
            format: .cbz,
            fileSize: id1.fileSize,
            contentFingerprint: id1.contentFingerprint,
            locator: .image(assetID: "007.jpg", fallbackIndex: 6),
            direction: .rightToLeft,
            layout: .doublePage,
            bookmarks: [BookBookmark(title: "Page 7", locator: .image(assetID: "007.jpg", fallbackIndex: 6))]
        )
        try await store.saveState(state)

        let restored = await store.state(for: id1)
        #expect(restored?.direction == .rightToLeft)
        #expect(restored?.layout == .doublePage)
        #expect(restored?.locator == .image(assetID: "007.jpg", fallbackIndex: 6))

        // Replace file with a different book at the exact same path
        try Data("completely-different-book-content".utf8).write(to: docURL)
        let id2 = try DocumentIdentity.compute(for: docURL)
        let afterReplace = await store.state(for: id2)
        #expect(afterReplace == nil)
    }

    @Test("Non-destructive reading and export never mutate source file hash")
    func nonDestructiveSourceHash() async throws {
        let tempDir = try TestFixtures.makeTempDir(prefix: "NonDestructive")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let img1 = try TestFixtures.makeSolidCGImage(width: 100, height: 150, red: 200, green: 30, blue: 40)
        let jpgData = try TestFixtures.encodeJPEG(img1)
        let cbzURL = tempDir.appendingPathComponent("sample.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "01.jpg", data: jpgData),
            .init(path: "02.jpg", data: jpgData)
        ], to: cbzURL)

        let hashBefore = try TestFixtures.fileSHA256(cbzURL)
        let store = ReadingStateStore(fileURL: tempDir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: cbzURL, stateStore: store)
        await MainActor.run {
            session.toggleDoublePage()
            session.toggleReadingDirection()
            session.nextPage()
            session.toggleBookmark()
        }
        if let payload = try await session.originalExportPayload(forPage: 0) {
            let outURL = tempDir.appendingPathComponent("out.jpg")
            try ExportService.exportOriginalBytes(payload.data, to: outURL, sourceDocumentURL: cbzURL)
        }
        let hashAfter = try TestFixtures.fileSHA256(cbzURL)
        #expect(hashBefore == hashAfter)
    }

    @Test("ImageCache enforces memory cost budget and PrefetchCoordinator cancels cleanly")
    func imageCacheBudgetAndPrefetch() async throws {
        let budget = 2 * 1024 * 1024 // 2 MB budget
        let cache = ImageCache(fullMemoryBudgetBytes: budget, thumbnailMemoryBudgetBytes: budget)

        // Each 1000x1000 RGBA CGImage costs ~4 MB -> storing multiple images must evict older entries
        for i in 0..<4 {
            let img = try TestFixtures.makeSolidCGImage(width: 1000, height: 1000, red: UInt8(i * 40), green: 50, blue: 50)
            cache.setFullImage(img, forKey: "page-\(i)")
        }
        var residentCount = 0
        for i in 0..<4 {
            if cache.fullImage(forKey: "page-\(i)") != nil {
                residentCount += 1
            }
        }
        #expect(residentCount < 4)

        let prefetch = PrefetchCoordinator()
        await prefetch.schedulePrefetch(around: 2, pageCount: 10, direction: .leftToRight) { _ in }
        await prefetch.cancelAll()
    }

    @Test("Recursive folder fingerprint invalidates saved state when subfolder image changes")
    func folderSubdirectoryChangeInvalidatesIdentity() async throws {
        let tempDir = try TestFixtures.makeTempDir(prefix: "FolderSubIdentity")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mangaDir = tempDir.appendingPathComponent("MangaBook", isDirectory: true)
        let ch1 = mangaDir.appendingPathComponent("ch1", isDirectory: true)
        let ch2 = mangaDir.appendingPathComponent("ch2", isDirectory: true)
        try FileManager.default.createDirectory(at: ch1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ch2, withIntermediateDirectories: true)

        let img = try TestFixtures.makeSolidCGImage(width: 80, height: 120, red: 100, green: 150, blue: 200)
        let png = try TestFixtures.encodePNG(img)
        try png.write(to: ch1.appendingPathComponent("01.png"))

        let store = ReadingStateStore(fileURL: tempDir.appendingPathComponent("state.json"))
        let id1 = try DocumentIdentity.compute(for: mangaDir)
        let state = DocumentReadingState(
            canonicalPath: id1.canonicalPath,
            title: "MangaBook",
            format: .imageFolder,
            fileSize: id1.fileSize,
            contentFingerprint: id1.contentFingerprint,
            locator: .image(assetID: "ch1/01.png", fallbackIndex: 0),
            direction: .rightToLeft,
            layout: .singlePage
        )
        try await store.saveState(state)
        #expect(await store.state(for: id1) != nil)

        // Add image inside nested subfolder ch2
        try png.write(to: ch2.appendingPathComponent("02.png"))
        let id2 = try DocumentIdentity.compute(for: mangaDir)
        #expect(id2.contentFingerprint != id1.contentFingerprint)
        #expect(id2.fileSize > id1.fileSize)
        #expect(await store.state(for: id2) == nil)
    }

    @Test("Reading history salvages valid entries and preserves the original corrupt file")
    func readingStateRecoversValidEntries() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("reading-state.json")
        let store = ReadingStateStore(fileURL: file)
        func identity(_ title: String) -> DocumentIdentity {
            DocumentIdentity(canonicalPath: "/\(title).pdf", fileSize: 1, modificationTimestamp: 0,
                             contentFingerprint: title)
        }
        func state(_ title: String) -> DocumentReadingState {
            let id = identity(title)
            let locator = ReadingLocator.pdf(pageIndex: 2, verticalFraction: nil)
            return DocumentReadingState(
                canonicalPath: id.canonicalPath, title: title, format: .pdf,
                fileSize: id.fileSize, contentFingerprint: id.contentFingerprint,
                locator: locator, direction: .leftToRight, layout: .singlePage,
                bookmarks: [BookBookmark(title: "Chapter", locator: locator, createdAt: Date(timeIntervalSince1970: 0))]
            )
        }
        let valid = state("Keep")
        try await store.saveState(valid)
        try await store.saveState(state("Broken"))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var documents = try #require(json["documents"] as? [String: [String: Any]])
        documents["/Broken.pdf"]?["layout"] = "invalid"
        json["documents"] = documents
        let corrupt = try JSONSerialization.data(withJSONObject: json)
        try corrupt.write(to: file)

        let recoveringStore = ReadingStateStore(fileURL: file)
        #expect(await recoveringStore.state(for: identity("Keep"))?.bookmarks == valid.bookmarks)
        #expect(await recoveringStore.state(for: identity("Broken")) == nil)
        #expect(try Data(contentsOf: file) == corrupt)
        try await recoveringStore.saveState(state("New"))

        let backups = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("reading-state.recovery-") }
        let backup = try #require(backups.first)
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: backup) == corrupt)
        let reopened = ReadingStateStore(fileURL: file)
        #expect(await reopened.state(for: identity("Keep"))?.bookmarks == valid.bookmarks)
        #expect(await reopened.state(for: identity("New")) != nil)
        #expect(await reopened.recentDocuments().map(\.title) == ["New", "Broken", "Keep"])

        // An older app must not replace a database written by a future version.
        json["schemaVersion"] = 2
        let future = try JSONSerialization.data(withJSONObject: json)
        try future.write(to: file)
        let oldAppStore = ReadingStateStore(fileURL: file)
        await #expect(throws: (any Error).self) {
            try await oldAppStore.saveState(state("New"))
        }
        #expect(try Data(contentsOf: file) == future)
    }

    @Test("Folder picker reports both books and loose image pages in a mixed folder")
    func folderBooksAndLooseImages() async throws {
        let parent = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let library = parent.appendingPathComponent("Book Library", isDirectory: true)
        let series = library.appendingPathComponent("Series", isDirectory: true)
        try FileManager.default.createDirectory(at: series, withIntermediateDirectories: true)

        for file in ["Series/Volume 10.PDF", "Series/Volume 2.epub", "Cover.jpg", "Notes.txt", ".Hidden.epub"] {
            try Data().write(to: library.appendingPathComponent(file))
        }
        let outside = parent.appendingPathComponent("Outside.epub")
        try Data().write(to: outside)
        try FileManager.default.createSymbolicLink(at: library.appendingPathComponent("Alias.epub"), withDestinationURL: outside)

        let contents = try await DocumentLoader.folderContents(at: library)
        #expect(contents.books.map(\.relativePath) == ["Series/Volume 2.epub", "Series/Volume 10.PDF"])
        #expect(contents.books.map(\.title) == ["Volume 2", "Volume 10"])
        #expect(contents.hasImages)
        #expect(try await !DocumentLoader.folderContents(at: series).hasImages)
        #expect(try await DocumentLoader.books(inFolderAt: outside).isEmpty)

        let images = parent.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let page = try TestFixtures.makeSolidCGImage(width: 20, height: 40, red: 0, green: 0, blue: 0)
        try TestFixtures.encodePNG(page).write(to: images.appendingPathComponent("1.png"))
        #expect(try await DocumentLoader.books(inFolderAt: images).isEmpty)
        #expect(try await DocumentLoader.open(url: images).metadata.format == .imageFolder)

        try FileManager.default.removeItem(at: library.appendingPathComponent("Alias.epub"))
        try TestFixtures.encodePNG(page).write(to: series.appendingPathComponent("2.png"))
        let opened = try await DocumentLoader.open(url: library)
        #expect(opened.metadata.format == .imageFolder)
        #expect(opened.metadata.pageCount == 2)
    }

    @Test("ReaderSession scroll sync updates spread index without incrementing navigationRequestID")
    @MainActor
    func scrollSyncVsProgrammaticJump() async throws {
        let tempDir = try TestFixtures.makeTempDir(prefix: "ScrollSync")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let img = try TestFixtures.makeSolidCGImage(width: 100, height: 150, red: 50, green: 50, blue: 50)
        let jpg = try TestFixtures.encodeJPEG(img)
        let cbzURL = tempDir.appendingPathComponent("scroll.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "01.jpg", data: jpg),
            .init(path: "02.jpg", data: jpg),
            .init(path: "03.jpg", data: jpg),
            .init(path: "04.jpg", data: jpg)
        ], to: cbzURL)

        let store = ReadingStateStore(fileURL: tempDir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: cbzURL, stateStore: store)
        session.layout = .continuous
        let nav0 = session.navigationRequestID

        session.updateVisiblePageFromScroll(2)
        #expect(session.currentPageIndex == 2)
        #expect(session.currentSpreadIndex == 2)
        #expect(session.navigationRequestID == nav0)

        session.jumpToPage(0)
        #expect(session.currentPageIndex == 0)
        #expect(session.navigationRequestID == nav0 + 1)
    }

    @Test("NaturalSort normalizes NFD vs NFC Unicode, detectWhiteMarginCropRect trims borders, and typography scope reverts to global")
    @MainActor
    func unicodeNaturalSortMarginCropAndTypographyScope() async throws {
        // NFD (APFS decomposed) vs NFC (precomposed) Polish diacritics
        let nfd2 = "rozdział_2.jpg".decomposedStringWithCanonicalMapping
        let nfc10 = "rozdział_10.jpg".precomposedStringWithCanonicalMapping
        let nfd1 = "rozdział_1.jpg".decomposedStringWithCanonicalMapping
        let sorted = [nfc10, nfd2, nfd1].sorted { NaturalSort.compare($0, $1) == .orderedAscending }
        #expect(sorted == [nfd1, nfd2, nfc10])

        // White margin crop detection around centered dark box
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: 200,
            height: 200,
            bitsPerComponent: 8,
            bytesPerRow: 200 * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        ctx.setFillColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        ctx.fill(CGRect(x: 40, y: 50, width: 120, height: 100))
        let pageImg = ctx.makeImage()!
        let crop = ImageDecoder.detectWhiteMarginCropRect(for: pageImg)
        #expect(crop.origin.x > 0.15 && crop.origin.x < 0.25)
        #expect(crop.size.width > 0.55 && crop.size.width < 0.66)
        #expect(crop.size.height > 0.45 && crop.size.height < 0.56)

        // Switching usePerDocumentTypography from true back to false restores global typography
        let tempDir = try TestFixtures.makeTempDir(prefix: "TypoScope")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let globalFont = AppPreferences.shared.data.globalTypography.fontSize
        let cbzURL = tempDir.appendingPathComponent("t.cbz")
        let jpg = try TestFixtures.encodeJPEG(pageImg)
        try TestFixtures.buildZIP(items: [.init(path: "01.jpg", data: jpg)], to: cbzURL)
        let store = ReadingStateStore(fileURL: tempDir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: cbzURL, stateStore: store)
        session.usePerDocumentTypography = true
        session.typography.fontSize = 31
        #expect(session.typography.fontSize == 31)
        session.usePerDocumentTypography = false
        #expect(session.typography.fontSize == globalFont)
    }

    @Test("ReadingStateStore decodes legacy v1 JSON and enforces maxStoredDocuments cap")
    func legacyJSONDecodingAndStoreCap() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "StoreCap")
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyJSON = """
        {
          "schemaVersion": 1,
          "recentDocuments": [
            {
              "canonicalPath": "/legacy.pdf",
              "title": "Legacy",
              "format": "pdf",
              "lastOpenedAt": "2026-01-01T00:00:00Z"
            }
          ],
          "documents": {
            "/legacy.pdf": {
              "schemaVersion": 1,
              "canonicalPath": "/legacy.pdf",
              "title": "Legacy",
              "format": "pdf",
              "fileSize": 100,
              "contentFingerprint": "abc",
              "lastOpenedAt": "2026-01-01T00:00:00Z",
              "locator": { "pdf": { "pageIndex": 5 } },
              "direction": "leftToRight",
              "layout": "singlePage"
            }
          }
        }
        """
        let stateFile = dir.appendingPathComponent("state.json")
        try Data(legacyJSON.utf8).write(to: stateFile)

        let store = ReadingStateStore(fileURL: stateFile, maxRecentCount: 2, maxStoredDocuments: 3)
        let id = DocumentIdentity(canonicalPath: "/legacy.pdf", fileSize: 100, modificationTimestamp: 0, contentFingerprint: "abc")
        let restored = await store.state(for: id)
        #expect(restored?.locator == .pdf(pageIndex: 5, verticalFraction: nil))
        #expect(restored?.annotations == [])

        for i in 1...4 {
            let path = "/book-\(i).pdf"
            try await store.saveState(
                DocumentReadingState(
                    canonicalPath: path,
                    title: "Book \(i)",
                    format: .pdf,
                    fileSize: 1,
                    contentFingerprint: "f\(i)",
                    locator: .pdf(pageIndex: 0, verticalFraction: nil),
                    direction: .leftToRight,
                    layout: .singlePage
                )
            )
        }
        let recents = await store.recentDocuments()
        #expect(recents.count == 2)
        // Oldest unbookmarked non-recent entry should have been evicted under maxStoredDocuments = 3
        #expect(await store.state(forCanonicalPath: "/legacy.pdf") == nil)
    }

    @Test("ReaderSession supports history stack, webtoon layout, annotations, filters, and ReadingLocator equivalence")
    @MainActor
    func sessionHistoryAnnotationsAndWebtoon() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "SessionFeatures")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 100, height: 150, red: 40, green: 80, blue: 120)
        let jpg = try TestFixtures.encodeJPEG(img)
        let cbzURL = dir.appendingPathComponent("manga.cbz")
        try TestFixtures.buildZIP(items: (1...6).map { .init(path: "0\($0).jpg", data: jpg) }, to: cbzURL)

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: cbzURL, stateStore: store)

        session.jumpToPage(4)
        #expect(session.canGoBack == true)
        #expect(session.currentPageIndex == 4)
        session.goBack()
        #expect(session.currentPageIndex == 0)
        #expect(session.canGoForward == true)
        session.goForward()
        #expect(session.currentPageIndex == 4)

        session.layout = .webtoon
        #expect(session.zoomMode == .fitWidth)

        session.imageFilter = ImagePreviewFilter(colorMode: .sepia, brightness: 0.1, contrast: 1.2)
        #expect(!session.imageFilter.isIdentity)

        let note = session.addAnnotation(quote: "Cool panel", note: "Great shading", color: .blue)
        #expect(session.annotations.count == 1)
        session.updateAnnotation(note.id, note: "Updated note", color: .green)
        #expect(session.annotations.first?.color == .green)
        #expect(session.exportAnnotationsMarkdown().contains("Updated note"))
        session.removeAnnotation(note)
        #expect(session.annotations.isEmpty)

        let loc1 = ReadingLocator.epub(resourceHref: "ch1.xhtml", anchor: nil, textOffset: 100, progression: 0.2)
        let loc2 = ReadingLocator.epub(resourceHref: "ch1.xhtml", anchor: nil, textOffset: 110, progression: 0.21)
        #expect(loc1.isEquivalent(to: loc2))
    }

    @Test("CoverThumbnailService generates and caches cover thumbnails non-destructively")
    func coverThumbnailServiceCaches() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "CoverCache")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 300, height: 450, red: 120, green: 60, blue: 180)
        let cbzURL = dir.appendingPathComponent("cover.cbz")
        try TestFixtures.buildZIP(items: [.init(path: "01.jpg", data: try TestFixtures.encodeJPEG(img))], to: cbzURL)
        let hashBefore = try TestFixtures.fileSHA256(cbzURL)

        let service = CoverThumbnailService(cacheDirectory: dir.appendingPathComponent("cache", isDirectory: true))
        let data1 = await service.coverImageData(for: cbzURL, maxPixelSize: 120)
        let data2 = await service.coverImageData(for: cbzURL, maxPixelSize: 120)
        #expect(data1 != nil && data1 == data2)
        #expect(try TestFixtures.fileSHA256(cbzURL) == hashBefore)
    }

    @Test("ReadingStateStore never evicts annotated books and archives replaced files at same path")
    func stateStoreProtectsAnnotationsAndReplacedFiles() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "StateProtect")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeFile = dir.appendingPathComponent("state.json")
        let store = ReadingStateStore(fileURL: storeFile, maxRecentCount: 2, maxStoredDocuments: 2)

        // Create 4 books with bookmarks/annotations exceeding maxStoredDocuments = 2
        var ids: [DocumentIdentity] = []
        for i in 1...4 {
            let id = DocumentIdentity(canonicalPath: "/book\(i).cbz", fileSize: UInt64(100 + i), modificationTimestamp: 0, contentFingerprint: "fp-\(i)")
            ids.append(id)
            let loc = ReadingLocator.image(assetID: "01.jpg", fallbackIndex: 0)
            let state = DocumentReadingState(
                canonicalPath: id.canonicalPath,
                title: "Book \(i)",
                format: .cbz,
                fileSize: id.fileSize,
                contentFingerprint: id.contentFingerprint,
                locator: loc,
                direction: .rightToLeft,
                layout: .singlePage,
                bookmarks: [BookBookmark(title: "BM \(i)", locator: loc)],
                annotations: [BookAnnotation(locator: loc, quote: "Q\(i)", note: "N\(i)")]
            )
            try await store.saveState(state)
        }
        for id in ids {
            let loaded = await store.state(for: id)
            #expect(loaded != nil)
            #expect(loaded?.bookmarks.count == 1)
            #expect(loaded?.annotations.count == 1)
        }

        // Replace file at /book1.cbz with a completely different book; old annotations must be archived and recoverable
        let replacement = DocumentIdentity(canonicalPath: "/book1.cbz", fileSize: 999, modificationTimestamp: 1, contentFingerprint: "fp-replaced")
        let replacementState = DocumentReadingState(
            canonicalPath: replacement.canonicalPath,
            title: "Replaced Book",
            format: .cbz,
            fileSize: replacement.fileSize,
            contentFingerprint: replacement.contentFingerprint,
            locator: .image(assetID: "01.jpg", fallbackIndex: 0),
            direction: .leftToRight,
            layout: .singlePage
        )
        try await store.saveState(replacementState)
        #expect(await store.state(for: replacement)?.title == "Replaced Book")
        let restoredOriginal = await store.state(for: ids[0])
        #expect(restoredOriginal?.title == "Book 1")
        #expect(restoredOriginal?.annotations.first?.note == "N1")

        // Moving the original book to a new path still finds its state by content identity
        let movedOriginal = DocumentIdentity(canonicalPath: "/moved/book1.cbz", fileSize: ids[0].fileSize, modificationTimestamp: 0, contentFingerprint: ids[0].contentFingerprint)
        #expect(await store.state(for: movedOriginal)?.bookmarks.first?.title == "BM 1")
    }

    @Test("DocumentIdentity fingerprint detects changes in the middle of large files")
    func fingerprintDetectsMiddleModification() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "MidFP")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("large.cbz")
        var payload = Data(repeating: 0xAA, count: 600_000)
        try payload.write(to: fileURL)
        let idBefore = try DocumentIdentity.compute(for: fileURL)

        // Modify byte strictly in the middle while keeping file size, head, and tail identical
        payload[300_000] = 0x55
        try payload.write(to: fileURL)
        let idAfter = try DocumentIdentity.compute(for: fileURL)
        #expect(idBefore.fileSize == idAfter.fileSize)
        #expect(idBefore.contentFingerprint != idAfter.contentFingerprint)
    }

    @Test("ReaderSession synchronizes global typography across open sessions and handles unsupported extensions early")
    @MainActor
    func globalTypographySyncAndUnsupportedExtension() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "TypoSync")
        defer { try? FileManager.default.removeItem(at: dir) }

        let badFile = dir.appendingPathComponent("video.mp4")
        try Data([0, 1, 2, 3]).write(to: badFile)
        await #expect(throws: DocumentError.unsupportedFormat("mp4")) {
            _ = try await DocumentLoader.open(url: badFile)
        }

        let img = try TestFixtures.makeSolidCGImage(width: 40, height: 60, red: 20, green: 40, blue: 60)
        let jpg = try TestFixtures.encodeJPEG(img)
        let bookA = dir.appendingPathComponent("a.cbz")
        let bookB = dir.appendingPathComponent("b.cbz")
        try TestFixtures.buildZIP(items: [.init(path: "01.jpg", data: jpg), .init(path: "02.jpg", data: jpg)], to: bookA)
        try TestFixtures.buildZIP(items: [.init(path: "01.jpg", data: jpg), .init(path: "02.jpg", data: jpg)], to: bookB)

        let defaults = UserDefaults(suiteName: "FastReadTests.Sync.\(UUID().uuidString)")!
        let prefs = AppPreferences(defaults: defaults)
        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"))
        let sessionA = try await ReaderSession.open(url: bookA, stateStore: store, preferences: prefs)
        let sessionB = try await ReaderSession.open(url: bookB, stateStore: store, preferences: prefs)

        sessionA.typography.fontSize = 27
        sessionA.typography.theme = .sepia
        #expect(sessionB.typography.fontSize == 27)
        #expect(sessionB.typography.theme == .sepia)

        // toggleBookmark(forPage:) must not change currentPageIndex
        #expect(sessionA.currentPageIndex == 0)
        sessionA.toggleBookmark(forPage: 1)
        #expect(sessionA.currentPageIndex == 0)
        #expect(sessionA.bookmarks.count == 1)
    }

    @Test("NaturalSort uses locale-independent literal tie-breaking and decodes clamped ImagePreviewFilter")
    func naturalSortAndClampedModels() throws {
        #expect(NaturalSort.compare("a.png", "A.png") != .orderedSame)
        let badFilterJSON = Data(#"{"colorMode":"normal","brightness":99,"contrast":-5}"#.utf8)
        let decoded = try JSONDecoder().decode(ImagePreviewFilter.self, from: badFilterJSON)
        #expect(decoded.brightness == 0.5)
        #expect(decoded.contrast == 0.5)
        let badInsetsJSON = Data(#"{"top":-10,"left":5,"bottom":-1,"right":3}"#.utf8)
        let decodedInsets = try JSONDecoder().decode(EdgeInsetsPx.self, from: badInsetsJSON)
        #expect(decodedInsets == EdgeInsetsPx(top: 0, left: 5, bottom: 0, right: 3))
    }

    @Test("ReadingStateStore picks most recently opened entry when multiple paths share content identity")
    func stateStoreDeterministicMovedLookup() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "StateMoveDet")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ReadingStateStore(fileURL: dir.appendingPathComponent("state.json"), maxRecentCount: 10, maxStoredDocuments: 10)
        let sharedSize: UInt64 = 1234
        let sharedFP = "shared-fp-xyz"
        let loc = ReadingLocator.image(assetID: "01.jpg", fallbackIndex: 0)

        let older = DocumentReadingState(
            canonicalPath: "/path/a.cbz",
            title: "Old Copy",
            format: .cbz,
            fileSize: sharedSize,
            contentFingerprint: sharedFP,
            lastOpenedAt: Date(timeIntervalSince1970: 1_000),
            locator: loc,
            direction: .leftToRight,
            layout: .singlePage
        )
        let newer = DocumentReadingState(
            canonicalPath: "/path/b.cbz",
            title: "New Copy",
            format: .cbz,
            fileSize: sharedSize,
            contentFingerprint: sharedFP,
            lastOpenedAt: Date(timeIntervalSince1970: 2_000),
            locator: loc,
            direction: .rightToLeft,
            layout: .doublePage
        )
        try await store.saveState(older)
        try await store.saveState(newer)

        let moved = DocumentIdentity(canonicalPath: "/path/c.cbz", fileSize: sharedSize, modificationTimestamp: 0, contentFingerprint: sharedFP)
        for _ in 0..<5 {
            let loaded = await store.state(for: moved)
            #expect(loaded?.title == "New Copy")
            #expect(loaded?.canonicalPath == "/path/b.cbz")
        }
    }

    @Test("ReaderSession continuous keyboard scroll handler unregistration is owner-isolated")
    @MainActor
    func continuousKeyboardScrollHandlerOwnerIsolation() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ScrollOwner")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 40, height: 60, red: 10, green: 20, blue: 30)
        let jpg = try TestFixtures.encodeJPEG(img)
        let bookURL = dir.appendingPathComponent("book.cbz")
        try TestFixtures.buildZIP(items: [.init(path: "01.jpg", data: jpg)], to: bookURL)

        let defaults = UserDefaults(suiteName: "FastReadTests.Owner.\(UUID().uuidString)")!
        let session = try await ReaderSession.open(
            url: bookURL,
            stateStore: ReadingStateStore(fileURL: dir.appendingPathComponent("state.json")),
            preferences: AppPreferences(defaults: defaults)
        )

        let ownerA = UUID()
        let ownerB = UUID()
        var calls = ""
        session.registerContinuousKeyboardScrollHandler(ownerID: ownerA) { _, _ in
            calls += "A"
            return true
        }
        session.registerContinuousKeyboardScrollHandler(ownerID: ownerB) { _, _ in
            calls += "B"
            return true
        }
        // Unregistering stale ownerA must not clear ownerB
        session.unregisterContinuousKeyboardScrollHandler(ownerID: ownerA)
        #expect(session.continuousKeyboardScrollHandler?(1, false) == true)
        #expect(calls == "B")

        session.unregisterContinuousKeyboardScrollHandler(ownerID: ownerB)
        #expect(session.continuousKeyboardScrollHandler == nil)
    }

    @Test("NaturalSort.sorted matches NaturalSort.compare across Unicode and numeric segments")
    func naturalSortSortedMatchesCompare() {
        let input = [
            "ch10/page2.png",
            "rozdział_10.jpg".precomposedStringWithCanonicalMapping,
            "2.jpg",
            "ch2/page10.png",
            "rozdział_2.jpg".decomposedStringWithCanonicalMapping,
            "1.jpg",
            "a.png",
            "A.png",
            "ch2/page2.png"
        ]
        let expected = input.sorted { NaturalSort.compare($0, $1) == .orderedAscending }
        let actual = NaturalSort.sorted(input) { $0 }
        #expect(actual == expected)
    }

    @Test("AppPreferences recovers corrupt JSON preserving backup, protects future schemaVersion, and decodes legacy string lastExportFormat")
    @MainActor
    func appPreferencesRecoveryAndLegacyFormat() throws {
        let suite = "FastReadTests.Prefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let key = "com.fastread.preferences.v1"
        let backupKey = "com.fastread.preferences.v1.backup"

        // 1. Legacy JSON string lastExportFormat decodes into ExportImageFormat
        defaults.set(Data(#"{"schemaVersion":1,"lastExportFormat":"jpeg"}"#.utf8), forKey: key)
        let legacyPrefs = AppPreferences(defaults: defaults)
        #expect(legacyPrefs.data.lastExportFormat == .jpeg)
        #expect(legacyPrefs.didRecoverFromCorruptStorage == false)

        // 2. Corrupt JSON backs up existing bytes and preserves an existing backup under a timestamped key
        let originalBackup = Data("existing-backup".utf8)
        defaults.set(originalBackup, forKey: backupKey)
        let corrupt = Data("{not-valid-json".utf8)
        defaults.set(corrupt, forKey: key)
        let recovered = AppPreferences(defaults: defaults)
        #expect(recovered.didRecoverFromCorruptStorage == true)
        #expect(defaults.data(forKey: backupKey) == originalBackup)
        let extraBackups = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("\(backupKey).") }
        #expect(extraBackups.count == 1)

        // 3. Future schemaVersion must not be overwritten
        let future = Data(#"{"schemaVersion":99,"lastExportFormat":"tiff"}"#.utf8)
        defaults.set(future, forKey: key)
        let futurePrefs = AppPreferences(defaults: defaults)
        futurePrefs.data.lastExportGutter = 40
        futurePrefs.flushNow()
        #expect(defaults.data(forKey: key) == future)
    }

    @Test("ReadingStateStore.consumeRecoveryNotice returns notice once and next/previous search results do not flood backHistory")
    @MainActor
    func recoveryNoticeAndSearchHistory() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "RecoveryNotice")
        defer { try? FileManager.default.removeItem(at: dir) }

        let stateURL = dir.appendingPathComponent("state.json")
        try Data("{corrupt".utf8).write(to: stateURL)
        let store = ReadingStateStore(fileURL: stateURL)
        let firstNotice = await store.consumeRecoveryNotice()
        #expect(firstNotice != nil)
        let secondNotice = await store.consumeRecoveryNotice()
        #expect(secondNotice == nil)

        // Search stepping must not append one backHistory entry per match
        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 400, height: 600)
        let consumer = CGDataConsumer(data: pdfData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        for i in 1...3 {
            ctx.beginPDFPage(nil)
            let attr = NSAttributedString(string: "Page \(i) targetword", attributes: [.font: NSFont.systemFont(ofSize: 14)])
            ctx.textPosition = CGPoint(x: 40, y: 500)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let pdfURL = dir.appendingPathComponent("search_hist.pdf")
        try (pdfData as Data).write(to: pdfURL)

        let cleanStore = ReadingStateStore(fileURL: dir.appendingPathComponent("clean_state.json"))
        let session = try await ReaderSession.open(url: pdfURL, stateStore: cleanStore)
        let initialBackCount = session.backHistory.count
        await session.performSearch("targetword")
        try #require(session.searchResults.count == 3)
        let afterSearchCount = session.backHistory.count
        #expect(afterSearchCount <= initialBackCount + 1)
        session.nextSearchResult()
        session.nextSearchResult()
        session.previousSearchResult()
        #expect(session.backHistory.count == afterSearchCount)
    }

    @Test("CoverThumbnailService expires transient failures after TTL and retries once file is readable")
    func coverThumbnailServiceExpiresFailures() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "CoverTTL")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 48, height: 64, red: 40, green: 160, blue: 90)
        let jpg = try TestFixtures.encodeJPEG(img)
        let cbzURL = dir.appendingPathComponent("book.cbz")
        try TestFixtures.buildZIP(items: [.init(path: "01.jpg", data: jpg)], to: cbzURL)

        let cacheDir = dir.appendingPathComponent("covers", isDirectory: true)
        let service = CoverThumbnailService(cacheDirectory: cacheDir, failedRetryInterval: 0.05)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: cbzURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cbzURL.path) }

        let failedResult = await service.coverImageData(for: cbzURL, maxPixelSize: 120)
        #expect(failedResult == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cbzURL.path)
        // Still within TTL -> returns cached failure
        let stillCachedFailure = await service.coverImageData(for: cbzURL, maxPixelSize: 120)
        #expect(stillCachedFailure == nil)

        // Wait past TTL -> retries and succeeds
        try await Task.sleep(for: .milliseconds(90))
        let recovered = await service.coverImageData(for: cbzURL, maxPixelSize: 120)
        #expect(recovered != nil && !(recovered?.isEmpty ?? true))
    }
}
