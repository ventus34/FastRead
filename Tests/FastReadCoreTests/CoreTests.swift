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
}
