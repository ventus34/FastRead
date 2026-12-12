import CoreGraphics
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

    @Test("Folder picker lists books in natural order even when cover images are present")
    func folderBooksIgnoreLooseImages() async throws {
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

        let books = try await DocumentLoader.books(inFolderAt: library)
        #expect(books.map(\.relativePath) == ["Series/Volume 2.epub", "Series/Volume 10.PDF"])
        #expect(books.map(\.title) == ["Volume 2", "Volume 10"])
        #expect(try await DocumentLoader.books(inFolderAt: outside).isEmpty)

        let images = parent.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let page = try TestFixtures.makeSolidCGImage(width: 20, height: 40, red: 0, green: 0, blue: 0)
        try TestFixtures.encodePNG(page).write(to: images.appendingPathComponent("1.png"))
        #expect(try await DocumentLoader.books(inFolderAt: images).isEmpty)
        #expect(try await DocumentLoader.open(url: images).metadata.format == .imageFolder)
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
}
