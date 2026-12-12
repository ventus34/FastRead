import CoreGraphics
@testable import FastReadCore
import Foundation
import Testing

@Suite("Split manga spreads")
struct SplitSpreadTests {
    private func splitDrawing(offset: Int = 0) throws -> (CGImage, CGImage) {
        let context = try #require(CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
        context.setStrokeColor(gray: 0, alpha: 1)
        for (i, y) in [54, 100, 147, 262, 307, 415, 459, 509, 646, 765, 821].enumerated() {
            let slope = CGFloat(i % 5 - 2) * 55
            let middle = CGFloat(y + offset)
            context.setLineWidth(CGFloat(3 + i % 4 * 3))
            context.move(to: CGPoint(x: 150, y: middle - slope))
            context.addLine(to: CGPoint(x: 1050, y: middle + slope))
            context.strokePath()
        }
        let whole = try #require(context.makeImage())
        let left = try #require(whole.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 900)))
        let right = try #require(whole.cropping(to: CGRect(x: 600, y: 0, width: 600, height: 900)))
        return (left, right)
    }

    @Test("Seams match across JPEG compression, out-of-order loading and RTL reversal")
    func directionAndNoise() async throws {
        let (left, right) = try splitDrawing()
        let compressed = try ImageDecoder.decodeImage(data: TestFixtures.encodeJPEG(right, quality: 0.72))
        for direction in ReadingDirection.allCases {
            let detector = SplitSpreadDetector()
            let rtl = direction == .rightToLeft
            let initial = await detector.inspect(rtl ? left : compressed, at: 2, direction: direction)
            #expect(initial.candidates == [1])
            let result = await detector.inspect(rtl ? compressed : left, at: 1, direction: direction)
            #expect(result.matches[direction] == [1])
            #expect(result.matches[direction.toggled] == nil)
        }
    }

    @Test("Blank white and black margins, unrelated artwork and wide pages stay separate")
    func rejectsFalseMatches() async throws {
        let (left, right) = try splitDrawing()
        let (_, other) = try splitDrawing(offset: 21)
        let white = try TestFixtures.makeSolidCGImage(width: 600, height: 900, red: 255, green: 255, blue: 255)
        let black = try TestFixtures.makeSolidCGImage(width: 600, height: 900, red: 0, green: 0, blue: 0)
        let wide = try #require(left.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 450)))
        for (first, second) in [(white, white), (black, black), (left, other), (wide, right), (left, white)] {
            let detector = SplitSpreadDetector()
            _ = await detector.inspect(first, at: 0, direction: .leftToRight)
            let result = await detector.inspect(second, at: 1, direction: .leftToRight)
            #expect(result.matches.isEmpty)
        }
    }

    @Test("Matched pairs take priority over ordinary double-page pairing and respect standalone pages")
    func planning() {
        for layout in ReadingLayout.allCases {
            for cover in [false, true] {
                for shift in [false, true] {
                    let spreads = SpreadPlanner.plan(pageCount: 9, layout: layout, coverIsStandalone: cover,
                                                     pairingShift: shift, widePageIndices: [5],
                                                     joinedPairStarts: [0, 2, 4, 5, 6, 8])
                    #expect(spreads.flatMap(\.logicalIndices) == Array(0..<9))
                    #expect(spreads.contains(.single(5)))
                    if layout.isContinuousScroll {
                        #expect(spreads.count == 9)
                    } else {
                        let standalone = layout == .singlePage ? cover : cover != shift
                        #expect(spreads.first == (standalone ? .single(0) : .pair(first: 0, second: 1)))
                        #expect(spreads.contains(.pair(first: 2, second: 3)))
                        #expect(spreads.contains(.pair(first: 6, second: 7)))
                    }
                }
            }
        }
    }

    @Test("Single page navigation steps over both halves and restores the per-book opt-out")
    @MainActor func sessionNavigation() async throws {
        let folder = try TestFixtures.makeTempDir(prefix: "SplitSpreads")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (left, right) = try splitDrawing()
        let url = folder.appendingPathComponent("manga.cbz")
        let data = try TestFixtures.encodePNG(left)
        try TestFixtures.buildZIP(items: [
            .init(path: "1.png", data: data), .init(path: "2.png", data: TestFixtures.encodePNG(right)),
            .init(path: "3.png", data: data), .init(path: "4.png", data: data)
        ], to: url)
        let store = ReadingStateStore(fileURL: folder.appendingPathComponent("state.json"))
        let session = try await ReaderSession.open(url: url, stateStore: store)
        session.layout = .singlePage
        session.coverIsStandalone = true
        session.direction = .rightToLeft
        _ = await session.inspectSpreadEdges(left, at: 2)
        _ = await session.inspectSpreadEdges(right, at: 1)
        session.navigateSpatial(left: true)
        #expect(session.currentSpread == .pair(first: 1, second: 2))
        #expect(session.positionStatusLabel == "2–3 / 4")
        session.nextPage()
        #expect(session.currentPageIndex == 3)
        session.previousPage()
        #expect(session.currentPageIndex == 1)
        session.direction = .leftToRight
        #expect(session.currentSpread == .single(1))
        session.direction = .rightToLeft
        session.toggleWideSpreadOverride(for: 2)
        #expect(session.currentSpread == .single(1))
        session.toggleWideSpreadOverride(for: 2)
        #expect(session.currentSpread == .pair(first: 1, second: 2))
        session.autoJoinSpreads = false
        #expect(session.currentSpread == .single(1))
        await session.persistNow()
        let restored = try await ReaderSession.open(url: url, stateStore: store)
        #expect(!restored.autoJoinSpreads)
        #expect(restored.currentPageIndex == 1)
    }
}
