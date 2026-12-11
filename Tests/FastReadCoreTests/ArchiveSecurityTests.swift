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
}
