@testable import FastReadCore
import Foundation
import Testing

@Suite("Archive & Folder Security Tests")
struct ArchiveSecurityTests {
    @Test("CBZ blocks path traversal entries like ../evil.jpg")
    func blocksPathTraversal() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipSec")
        defer { try? FileManager.default.removeItem(at: dir) }

        let badZip = dir.appendingPathComponent("traversal.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "../evil.jpg", data: Data([0xFF, 0xD8, 0xFF]))
        ], to: badZip)

        #expect(throws: DocumentError.pathTraversalDetected("../evil.jpg")) {
            _ = try ZIPArchive(url: badZip)
        }
    }

    @Test("CBZ blocks symlink entries")
    func blocksSymlinksInZip() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipSym")
        defer { try? FileManager.default.removeItem(at: dir) }

        let badZip = dir.appendingPathComponent("symlink.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "link.jpg", data: Data("/etc/passwd".utf8), isSymlink: true)
        ], to: badZip)

        #expect(throws: DocumentError.symlinkRejected("link.jpg")) {
            _ = try ZIPArchive(url: badZip)
        }
    }

    @Test("ZIP bomb exceeding max uncompressed limit or ratio is rejected safely")
    func blocksZipBomb() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipBomb")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Highly compressible 2 MB payload with strict 512 KB test limit
        let payload = Data(repeating: 0x41, count: 2 * 1024 * 1024)
        let bombZip = dir.appendingPathComponent("bomb.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "01.png", data: payload, deflate: true)
        ], to: bombZip)

        let strictLimits = ZIPSecurityLimits(
            maxEntryCount: 100,
            maxUncompressedEntrySize: 512 * 1024,
            maxCompressionRatio: 20.0,
            ratioCheckMinUncompressedBytes: 64 * 1024
        )

        #expect {
            _ = try ZIPArchive(url: bombZip, limits: strictLimits)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }
    }

    @Test("FolderAssetProvider blocks symlinks pointing outside folder root")
    func folderRejectsEscapingSymlink() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "FolderSec")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sub = dir.appendingPathComponent("manga", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let outsideFile = dir.appendingPathComponent("secret.jpg")
        try Data([1, 2, 3]).write(to: outsideFile)

        let link = sub.appendingPathComponent("01.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outsideFile)

        #expect {
            _ = try FolderAssetProvider(folderURL: sub)
        } throws: { error in
            if case DocumentError.symlinkRejected = error { return true }
            return false
        }
    }

    @Test("ZIP enforces maxEntryCount against actual parsed entries even when EOCD header lies")
    func zipEnforcesActualEntryCountLimit() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipLieEOCD")
        defer { try? FileManager.default.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("lying_eocd.cbz")
        let items = (1...5).map { idx in
            TestFixtures.ZIPBuildItem(path: "p\(idx).jpg", data: Data([0xFF, 0xD8, 0xFF, UInt8(idx)]))
        }
        try TestFixtures.buildZIP(items: items, to: zipURL)

        // Patch EOCD totalEntries (offset count-12 and count-14) to lie and claim only 1 entry
        var raw = try Data(contentsOf: zipURL)
        let eocdStart = raw.count - 22
        raw[eocdStart + 8] = 1
        raw[eocdStart + 9] = 0
        raw[eocdStart + 10] = 1
        raw[eocdStart + 11] = 0
        try raw.write(to: zipURL)

        let limits = ZIPSecurityLimits(maxEntryCount: 2)
        #expect {
            _ = try ZIPArchive(url: zipURL, limits: limits)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }
    }

    @Test("ZIP rejects central directory exceeding maxCentralDirectorySize before allocation")
    func zipRejectsOversizedCentralDirectory() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipBigCD")
        defer { try? FileManager.default.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("big_cd.cbz")
        let items = (1...4).map { idx in
            TestFixtures.ZIPBuildItem(path: "folder_name_\(idx)/page_\(idx).jpg", data: Data([1, 2, 3]))
        }
        try TestFixtures.buildZIP(items: items, to: zipURL)

        let tinyCDLimit = ZIPSecurityLimits(maxEntryCount: 100, maxCentralDirectorySize: 64)
        #expect {
            _ = try ZIPArchive(url: zipURL, limits: tinyCDLimit)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }
    }

    @Test("ZIP rejects encrypted entries with drmProtected and blocks oversized compressedSize")
    func zipRejectsEncryptedAndOversizedCompressedSize() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipEncComp")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Encrypted bit flag (bit 0 in Central Directory general purpose flags)
        let encURL = dir.appendingPathComponent("encrypted.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "01.jpg", data: Data([1, 2, 3, 4]))
        ], to: encURL)
        var encBytes = try Data(contentsOf: encURL)
        if let cdPos = encBytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound {
            encBytes[cdPos + 8] |= 0x01
        }
        try encBytes.write(to: encURL)

        #expect {
            _ = try ZIPArchive(url: encURL)
        } throws: { error in
            if case DocumentError.drmProtected = error { return true }
            return false
        }

        // 2. Entry claiming tiny uncompressedSize (4 bytes) but oversized compressedSize (2 MB > 64 KB limit)
        let bigCompURL = dir.appendingPathComponent("big_comp.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "01.jpg", data: Data([1, 2, 3, 4]))
        ], to: bigCompURL)
        var compBytes = try Data(contentsOf: bigCompURL)
        if let cdPos = compBytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound {
            // Patch compressedSize at cdPos + 20 to 2 MB (0x0020_0000)
            compBytes[cdPos + 20] = 0x00
            compBytes[cdPos + 21] = 0x00
            compBytes[cdPos + 22] = 0x20
            compBytes[cdPos + 23] = 0x00
        }
        try compBytes.write(to: bigCompURL)

        let tightLimits = ZIPSecurityLimits(
            maxUncompressedEntrySize: 16 * 1024,
            maxCompressedEntrySize: 32 * 1024
        )
        #expect {
            _ = try ZIPArchive(url: bigCompURL, limits: tightLimits)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }
    }

    @Test("CB7 (7-Zip via libarchive) reads sorted images and blocks traversal, symlinks, and oversized entries")
    func cb7ReadsAndEnforcesSecurityLimits() async throws {
        let dir = try TestFixtures.makeTempDir(prefix: "CB7Sec")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = try TestFixtures.makeSolidCGImage(width: 60, height: 90, red: 200, green: 50, blue: 50)
        let img2 = try TestFixtures.makeSolidCGImage(width: 60, height: 90, red: 50, green: 200, blue: 50)
        let comicXML = """
        <ComicInfo>
          <Title>7z Manga</Title>
          <Series>Test Series</Series>
          <Writer>Author One</Writer>
          <Manga>YesAndRightToLeft</Manga>
          <Pages>
            <Page Image="1" Type="DoublePage" Bookmark="Spread Chapter"/>
          </Pages>
        </ComicInfo>
        """
        let validCB7 = dir.appendingPathComponent("valid.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "10.png", data: try TestFixtures.encodePNG(img2)),
            .init(path: "2.png", data: try TestFixtures.encodePNG(img1)),
            .init(path: "ComicInfo.xml", data: Data(comicXML.utf8))
        ], to: validCB7)

        let loaded = try await DocumentLoader.open(url: validCB7)
        #expect(loaded.metadata.format == .cb7)
        #expect(loaded.metadata.title == "7z Manga")
        #expect(loaded.metadata.series == "Test Series")
        #expect(loaded.metadata.author == "Author One")
        #expect(loaded.metadata.defaultDirection == .rightToLeft)
        #expect(loaded.widePageIndices == [1])
        #expect(loaded.toc.first?.title == "Spread Chapter")
        if case .image(let engine) = loaded.engine {
            #expect(engine.entry(at: 0)?.relativePath == "2.png")
            #expect(engine.entry(at: 1)?.relativePath == "10.png")
        } else {
            Issue.record("Expected ImageDocumentEngine for CB7")
        }

        // Traversal blocked
        let travCB7 = dir.appendingPathComponent("trav.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "../evil.png", data: try TestFixtures.encodePNG(img1))
        ], to: travCB7)
        #expect(throws: DocumentError.pathTraversalDetected("../evil.png")) {
            _ = try LibArchiveAssetProvider(url: travCB7)
        }

        // Symlink blocked
        let symCB7 = dir.appendingPathComponent("sym.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "01.png", data: Data(), isSymlink: true)
        ], to: symCB7)
        #expect(throws: DocumentError.symlinkRejected("01.png")) {
            _ = try LibArchiveAssetProvider(url: symCB7)
        }

        // Size limit enforced
        let bigCB7 = dir.appendingPathComponent("big.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "01.png", data: Data(repeating: 0x55, count: 64 * 1024))
        ], to: bigCB7)
        let smallLimit = ZIPSecurityLimits(maxUncompressedEntrySize: 1024)
        #expect {
            _ = try LibArchiveAssetProvider(url: bigCB7, limits: smallLimit)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }
    }

    @Test("FolderAssetProvider ignores non-image external symlinks and deduplicates internal image symlinks")
    func folderNonImageAndInternalSymlinks() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "FolderSymEdge")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sub = dir.appendingPathComponent("book", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let outsideNote = dir.appendingPathComponent("notes.txt")
        try Data("outside note".utf8).write(to: outsideNote)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("notes.txt"), withDestinationURL: outsideNote)

        let img = try TestFixtures.makeSolidCGImage(width: 40, height: 60, red: 10, green: 20, blue: 30)
        let pageURL = sub.appendingPathComponent("01.png")
        try TestFixtures.encodePNG(img).write(to: pageURL)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("01_alias.png"), withDestinationURL: pageURL)

        let provider = try FolderAssetProvider(folderURL: sub)
        #expect(provider.entries.count == 1)
        #expect(provider.entries[0].relativePath == "01.png")
    }

    @Test("CBZ deduplicates duplicate normalized image paths and parses ComicInfo.xml")
    func cbzDeduplicationAndComicInfo() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "CBZDedup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 40, height: 60, red: 200, green: 100, blue: 50)
        let png = try TestFixtures.encodePNG(img)
        let cbzURL = dir.appendingPathComponent("dup.cbz")
        try TestFixtures.buildZIP(items: [
            .init(path: "./01.png", data: png),
            .init(path: "01.png", data: png),
            .init(path: "ComicInfo.xml", data: Data("<ComicInfo><Manga>Yes</Manga></ComicInfo>".utf8))
        ], to: cbzURL)

        let provider = try CBZAssetProvider(cbzURL: cbzURL)
        #expect(provider.entries.count == 1)
        #expect(provider.comicInfo?.isMangaRTL == true)
    }

    @Test("ZIP allows colon in POSIX filename, uses first-wins for duplicates, and allows high-ratio XML/XHTML")
    func zipColonDuplicatesAndTextRatio() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipEdge")
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(try ZIPArchive.validateAndNormalizeArchivePath("1: Cover.jpg") == "1: Cover.jpg")
        #expect(throws: DocumentError.pathTraversalDetected("C:\\evil.jpg")) {
            _ = try ZIPArchive.validateAndNormalizeArchivePath("C:\\evil.jpg")
        }

        let dupURL = dir.appendingPathComponent("dup_order.zip")
        try TestFixtures.buildZIP(items: [
            .init(path: "same.txt", data: Data("first".utf8)),
            .init(path: "same.txt", data: Data("second".utf8))
        ], to: dupURL)
        let dupZip = try ZIPArchive(url: dupURL)
        let entry = try #require(dupZip.entry(for: "same.txt"))
        #expect(try String(data: dupZip.readEntryData(entry), encoding: .utf8) == "first")

        // 1.5 MB compressible XHTML exceeds 100:1 image ratio but stays under text ratio limit (250:1)
        let chapterURL = dir.appendingPathComponent("chapter.zip")
        let html = Data(repeating: 0x20, count: 1_500_000)
        try TestFixtures.buildZIP(items: [
            .init(path: "ch1.xhtml", data: html, deflate: true)
        ], to: chapterURL)
        let limits = ZIPSecurityLimits(maxCompressionRatio: 50, maxTextCompressionRatio: 5000, ratioCheckMinUncompressedBytes: 1_048_576)
        let chapterZip = try ZIPArchive(url: chapterURL, limits: limits)
        let chEntry = try #require(chapterZip.entry(for: "ch1.xhtml"))
        #expect(try chapterZip.readEntryData(chEntry).count == html.count)
    }

    @Test("LibArchiveReader counts duplicate headers toward maxEntryCount and seeks stream safely")
    func libArchiveHeaderLimitAndStreamSeek() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "CB7Limits")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img = try TestFixtures.makeSolidCGImage(width: 24, height: 24, red: 20, green: 120, blue: 220)
        let png = try TestFixtures.encodePNG(img)

        // Duplicate entries must still count against maxEntryCount
        let dupCB7 = dir.appendingPathComponent("dups.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "01.png", data: png),
            .init(path: "01.png", data: png),
            .init(path: "01.png", data: png),
            .init(path: "02.png", data: png)
        ], to: dupCB7)
        let tightCount = ZIPSecurityLimits(maxEntryCount: 3)
        #expect {
            _ = try LibArchiveReader.scan(url: dupCB7, limits: tightCount)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }

        // Stream must reset and seek cleanly across forward and backward reads
        let mixedCB7 = dir.appendingPathComponent("mixed.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "01.png", data: png),
            .init(path: "02.png", data: png)
        ], to: mixedCB7)
        let provider = try LibArchiveAssetProvider(url: mixedCB7)
        #expect(try provider.readRawData(at: 0) == png)
        #expect(try provider.readRawData(at: 1) == png)
        #expect(try provider.readRawData(at: 0) == png)
    }

    @Test("ZIP rejects stored and deflate uncompressed size mismatches, respects UTF-8 gpFlag, and enforces scan duration")
    func zipSizeMismatchUTF8FlagAndScanDuration() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "ZipHardening")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Stored size mismatch
        let storedURL = dir.appendingPathComponent("stored_mismatch.zip")
        try TestFixtures.buildZIP(items: [
            .init(path: "a.bin", data: Data(repeating: 0x11, count: 16), deflate: false)
        ], to: storedURL)
        var storedBytes = try Data(contentsOf: storedURL)
        if let cdPos = storedBytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound {
            // uncompressedSize at cdPos + 24 -> claim 32 instead of 16
            storedBytes[cdPos + 24] = 32
        }
        try storedBytes.write(to: storedURL)
        let storedZip = try ZIPArchive(url: storedURL)
        let storedEntry = try #require(storedZip.entry(for: "a.bin"))
        #expect(throws: (any Error).self) {
            _ = try storedZip.readEntryData(storedEntry)
        }

        // 2. Deflate uncompressed size mismatch
        let deflateURL = dir.appendingPathComponent("deflate_mismatch.zip")
        try TestFixtures.buildZIP(items: [
            .init(path: "b.bin", data: Data(repeating: 0x22, count: 1024), deflate: true)
        ], to: deflateURL)
        var deflateBytes = try Data(contentsOf: deflateURL)
        if let cdPos = deflateBytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound {
            // uncompressedSize at cdPos + 24 -> claim 2048 instead of 1024
            deflateBytes[cdPos + 24] = 0x00
            deflateBytes[cdPos + 25] = 0x08
            deflateBytes[cdPos + 26] = 0x00
            deflateBytes[cdPos + 27] = 0x00
        }
        try deflateBytes.write(to: deflateURL)
        let deflateZip = try ZIPArchive(url: deflateURL)
        let deflateEntry = try #require(deflateZip.entry(for: "b.bin"))
        #expect(throws: (any Error).self) {
            _ = try deflateZip.readEntryData(deflateEntry)
        }

        // 3. UTF-8 general purpose flag (bit 11 = 0x0800) with invalid UTF-8 falls back to ISO-Latin-1
        let utf8URL = dir.appendingPathComponent("utf8_flag.zip")
        try TestFixtures.buildZIP(items: [
            .init(path: "cafx.txt", data: Data([1, 2, 3]))
        ], to: utf8URL)
        var utf8Bytes = try Data(contentsOf: utf8URL)
        if let cdPos = utf8Bytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))?.lowerBound {
            utf8Bytes[cdPos + 9] |= 0x08 // set bit 11 (UTF-8 flag)
            utf8Bytes[cdPos + 46 + 3] = 0xE9 // "café.txt" in Latin-1
        }
        try utf8Bytes.write(to: utf8URL)
        let utf8Zip = try ZIPArchive(url: utf8URL)
        #expect(utf8Zip.entries.first?.path == "café.txt")

        // 4. maxScanDurationSeconds enforced during central directory parsing (checked every 64 entries)
        let manyURL = dir.appendingPathComponent("many.zip")
        let manyItems = (0..<70).map { i in
            TestFixtures.ZIPBuildItem(path: "p\(i).jpg", data: Data([1, 2, 3]))
        }
        try TestFixtures.buildZIP(items: manyItems, to: manyURL)
        let zeroScanLimit = ZIPSecurityLimits(maxScanDurationSeconds: 0)
        #expect {
            _ = try ZIPArchive(url: manyURL, limits: zeroScanLimit)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }
    }

    @Test("LibArchiveAssetProvider detects replaced archive on stream rewind and enforces cumulative byte budget")
    func libArchiveDetectsReplacementAndCumulativeBudget() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "CB7Replace")
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = try TestFixtures.makeSolidCGImage(width: 40, height: 40, red: 255, green: 0, blue: 0)
        let img2 = try TestFixtures.makeSolidCGImage(width: 40, height: 40, red: 0, green: 255, blue: 0)
        let png1 = try TestFixtures.encodePNG(img1)
        let png2 = try TestFixtures.encodePNG(img2)

        // 1. Real stream rewind replacement detection:
        // Use 6 entries so reading index 5 skips index 0 outside nearbyPrefetchWindow (4), keeping index 0 uncached.
        let cb7URL = dir.appendingPathComponent("mutable.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "01.png", data: png1),
            .init(path: "02.png", data: png2),
            .init(path: "03.png", data: png1),
            .init(path: "04.png", data: png2),
            .init(path: "05.png", data: png1),
            .init(path: "06.png", data: png2)
        ], to: cb7URL)

        let provider = try LibArchiveAssetProvider(url: cb7URL)
        #expect(try provider.readRawData(at: 5) == png2)

        // Replace archive on disk after stream cursor is at the end (raw index 6)
        let replacementURL = dir.appendingPathComponent("replacement.cb7")
        try TestFixtures.buildCB7(items: [
            .init(path: "01.png", data: png2),
            .init(path: "02.png", data: png1),
            .init(path: "03.png", data: png2)
        ], to: replacementURL)
        try FileManager.default.removeItem(at: cb7URL)
        try FileManager.default.moveItem(at: replacementURL, to: cb7URL)

        #expect {
            _ = try provider.readRawData(at: 0)
        } throws: { error in
            if case DocumentError.corruptedArchive = error { return true }
            return false
        }

        // 2. Scan-time cumulative byte budget rejection
        let budgetCB7 = dir.appendingPathComponent("budget.cb7")
        let bigA = Data(repeating: 0xAA, count: 800)
        let bigB = Data(repeating: 0xBB, count: 800)
        try TestFixtures.buildCB7(items: [
            .init(path: "01.png", data: bigA),
            .init(path: "02.png", data: bigB)
        ], to: budgetCB7)
        let tightBudget = ZIPSecurityLimits(maxUncompressedEntrySize: 2000, maxTotalUncompressedSize: 1000)
        #expect {
            _ = try LibArchiveAssetProvider(url: budgetCB7, limits: tightBudget)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }

        // 3. Runtime cumulative decompression budget enforcement (bypassing scan-time limit)
        let runtimeProvider = try LibArchiveAssetProvider(
            url: budgetCB7,
            scanLimits: .default,
            runtimeLimits: tightBudget
        )
        #expect(try runtimeProvider.readRawData(at: 0) == bigA)
        #expect {
            _ = try runtimeProvider.readRawData(at: 1)
        } throws: { error in
            if case DocumentError.resourceLimitExceeded = error { return true }
            return false
        }
    }

    @Test("FolderAssetProvider finds ComicInfo.xml one subfolder deep and skips non-image files")
    func folderFindsNestedComicInfo() throws {
        let dir = try TestFixtures.makeTempDir(prefix: "FolderComicInfo")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("MangaRoot", isDirectory: true)
        let sub = root.appendingPathComponent("Volume1", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let img = try TestFixtures.makeSolidCGImage(width: 30, height: 40, red: 50, green: 100, blue: 150)
        try TestFixtures.encodePNG(img).write(to: sub.appendingPathComponent("01.png"))
        try Data("<ComicInfo><Title>Nested Vol 1</Title><Manga>Yes</Manga></ComicInfo>".utf8)
            .write(to: sub.appendingPathComponent("ComicInfo.xml"))
        try Data("readme".utf8).write(to: root.appendingPathComponent("notes.txt"))

        let provider = try FolderAssetProvider(folderURL: root)
        #expect(provider.entries.count == 1)
        #expect(provider.comicInfo?.title == "Nested Vol 1")
        #expect(provider.comicInfo?.isMangaRTL == true)
    }
}
