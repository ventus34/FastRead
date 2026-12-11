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
}
