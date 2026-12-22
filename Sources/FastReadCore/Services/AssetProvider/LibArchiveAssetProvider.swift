import CLibArchive
import Foundation

public final class LibArchiveAssetProvider: AssetProvider, @unchecked Sendable {
    public let rootURL: URL
    public let entries: [AssetEntry]
    public let comicInfo: ComicInfo?

    private let limits: ZIPSecurityLimits
    private let sortedArchiveInfos: [LibArchiveEntryInfo]
    private let indexByID: [String: Int]
    private let rawCache = NSCache<NSString, NSData>()
    private let lock = NSLock()

    private var streamArchive: OpaquePointer?
    private var streamCursorRawIndex: Int = 0

    public init(url: URL, limits: ZIPSecurityLimits = .default) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let scan = try LibArchiveReader.scan(url: resolved, limits: limits)

        var imageInfos = scan.entries.filter { entry in
            !entry.isDirectory
                && !SupportedImageFormats.shouldIgnoreEntryPath(entry.path)
                && SupportedImageFormats.isImagePath(entry.path)
        }
        imageInfos.sort { NaturalSort.compare($0.path, $1.path) == .orderedAscending }

        guard !imageInfos.isEmpty else {
            throw DocumentError.corruptedArchive("No supported images found in archive '\(resolved.lastPathComponent)'")
        }

        self.rootURL = resolved
        self.limits = limits
        self.sortedArchiveInfos = imageInfos
        self.entries = imageInfos.map { AssetEntry(relativePath: $0.path, byteSize: $0.byteSize) }
        self.comicInfo = scan.comicInfoData.flatMap { ComicInfo.parse(data: $0) }

        var map: [String: Int] = [:]
        map.reserveCapacity(imageInfos.count)
        for (idx, item) in imageInfos.enumerated() {
            map[item.path] = idx
        }
        self.indexByID = map

        rawCache.totalCostLimit = 64 * 1024 * 1024
        rawCache.countLimit = 64
    }

    deinit {
        lock.lock()
        if let streamArchive {
            LibArchiveReader.closeAndFree(streamArchive)
            self.streamArchive = nil
        }
        lock.unlock()
    }

    public func readRawData(at index: Int) throws -> Data {
        guard sortedArchiveInfos.indices.contains(index) else {
            throw DocumentError.missingResource("Page index \(index)")
        }
        let target = sortedArchiveInfos[index]
        if let cached = rawCache.object(forKey: target.path as NSString) {
            return cached as Data
        }

        lock.lock()
        defer { lock.unlock() }

        if let cached = rawCache.object(forKey: target.path as NSString) {
            return cached as Data
        }

        if streamArchive == nil || target.rawOrderIndex < streamCursorRawIndex {
            resetStreamLocked()
            streamArchive = try LibArchiveReader.openReadArchive(path: rootURL.path)
            streamCursorRawIndex = 0
        }

        guard let archive = streamArchive else {
            throw DocumentError.corruptedArchive("Archive stream unavailable")
        }

        while true {
            var entryPtr: OpaquePointer?
            let rc = archive_read_next_header(archive, &entryPtr)
            if rc == FR_ARCHIVE_EOF {
                resetStreamLocked()
                throw DocumentError.missingResource(target.path)
            }
            guard rc == FR_ARCHIVE_OK || rc == FR_ARCHIVE_WARN else {
                let err = LibArchiveReader.errorMessage(from: archive)
                resetStreamLocked()
                throw DocumentError.corruptedArchive("Failed reading archive entry '\(target.path)': \(err)")
            }
            guard let entry = entryPtr else {
                resetStreamLocked()
                throw DocumentError.missingResource(target.path)
            }

            let currentIdx = streamCursorRawIndex
            streamCursorRawIndex += 1

            let rawPath = LibArchiveReader.entryPath(entry)
            let fileType = archive_entry_filetype(entry) & FR_AE_IFMT
            if fileType == FR_AE_IFLNK || archive_entry_symlink(entry) != nil {
                resetStreamLocked()
                throw DocumentError.symlinkRejected(rawPath)
            }
            if archive_read_has_encrypted_entries(archive) > 0 || archive_entry_is_encrypted(entry) > 0 {
                resetStreamLocked()
                throw DocumentError.drmProtected("Encrypted entry '\(rawPath)'")
            }

            if currentIdx == target.rawOrderIndex {
                let validatedPath: String
                do {
                    validatedPath = try ZIPArchive.validateAndNormalizeArchivePath(rawPath)
                } catch {
                    resetStreamLocked()
                    throw error
                }
                guard validatedPath == target.path else {
                    resetStreamLocked()
                    throw DocumentError.corruptedArchive(
                        "Archive entry mismatch at index \(currentIdx): expected '\(target.path)', found '\(validatedPath)'"
                    )
                }
                do {
                    let data = try LibArchiveReader.readCurrentEntryData(
                        archive: archive,
                        maxBytes: limits.maxUncompressedEntrySize,
                        entryPath: target.path
                    )
                    rawCache.setObject(data as NSData, forKey: target.path as NSString, cost: max(1, data.count))
                    return data
                } catch {
                    resetStreamLocked()
                    throw error
                }
            }

            let skipRC = archive_read_data_skip(archive)
            if skipRC == FR_ARCHIVE_FATAL || skipRC == FR_ARCHIVE_FAILED {
                let err = LibArchiveReader.errorMessage(from: archive)
                resetStreamLocked()
                throw DocumentError.corruptedArchive("Failed skipping archive entry: \(err)")
            }
        }
    }

    public func readRawData(forAssetID assetID: String) throws -> Data {
        guard let idx = indexByID[assetID] else {
            throw DocumentError.missingResource(assetID)
        }
        return try readRawData(at: idx)
    }

    private func resetStreamLocked() {
        if let streamArchive {
            LibArchiveReader.closeAndFree(streamArchive)
            self.streamArchive = nil
        }
        streamCursorRawIndex = 0
    }
}
