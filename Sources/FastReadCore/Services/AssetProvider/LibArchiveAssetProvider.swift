import CLibArchive
import Foundation

public final class LibArchiveAssetProvider: AssetProvider, @unchecked Sendable {
    public let rootURL: URL
    public let entries: [AssetEntry]
    public let comicInfo: ComicInfo?

    private let limits: ZIPSecurityLimits
    private let sortedArchiveInfos: [LibArchiveEntryInfo]
    private let imageInfoByRawOrderIndex: [Int: LibArchiveEntryInfo]
    private let indexByID: [String: Int]
    private let rawCache = NSCache<NSString, NSData>()
    private let lock = NSLock()
    private let sourceFileSize: UInt64
    private let sourceModificationTimestamp: TimeInterval
    private let sourceFileNumber: UInt64?

    private var streamArchive: OpaquePointer?
    private var streamCursorRawIndex: Int = 0
    private var cumulativeExtractedBytes: UInt64 = 0
    private var extractedUniquePaths = Set<String>()

    private static let nearbyPrefetchWindow = 4
    private static let nearbyPrefetchMaxBytes: UInt64 = 8 * 1024 * 1024

    public convenience init(url: URL, limits: ZIPSecurityLimits = .default) throws {
        try self.init(url: url, scanLimits: limits, runtimeLimits: limits)
    }

    internal init(url: URL, scanLimits: ZIPSecurityLimits, runtimeLimits: ZIPSecurityLimits) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
        self.sourceFileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        self.sourceModificationTimestamp = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        self.sourceFileNumber = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value

        let scan = try LibArchiveReader.scan(url: resolved, limits: scanLimits)

        var imageInfos = scan.entries.filter { entry in
            !entry.isDirectory
                && !SupportedImageFormats.shouldIgnoreEntryPath(entry.path)
                && SupportedImageFormats.isImagePath(entry.path)
        }
        imageInfos = NaturalSort.sorted(imageInfos, by: \.path)

        guard !imageInfos.isEmpty else {
            throw DocumentError.corruptedArchive("No supported images found in archive '\(resolved.lastPathComponent)'")
        }

        self.rootURL = resolved
        self.limits = runtimeLimits
        self.sortedArchiveInfos = imageInfos
        self.imageInfoByRawOrderIndex = Dictionary(uniqueKeysWithValues: imageInfos.map { ($0.rawOrderIndex, $0) })
        self.entries = imageInfos.map { AssetEntry(relativePath: $0.path, byteSize: $0.byteSize) }
        self.comicInfo = scan.comicInfoData.flatMap { ComicInfo.parse(data: $0) }

        var map: [String: Int] = [:]
        map.reserveCapacity(imageInfos.count)
        for (idx, item) in imageInfos.enumerated() {
            map[item.path] = idx
        }
        self.indexByID = map

        rawCache.totalCostLimit = 128 * 1024 * 1024
        rawCache.countLimit = 96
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
            try verifySourceUnchangedLocked()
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
                    let cap = entryReadLimitLocked(for: target.path)
                    let data = try LibArchiveReader.readCurrentEntryData(
                        archive: archive,
                        maxBytes: cap,
                        entryPath: target.path
                    )
                    recordExtractedBytesLocked(UInt64(data.count), for: target.path)
                    rawCache.setObject(data as NSData, forKey: target.path as NSString, cost: max(1, data.count))
                    return data
                } catch {
                    resetStreamLocked()
                    throw error
                }
            }

            // Cache small nearby image entries passed while advancing forward (helps solid RAR/7z archives).
            if currentIdx < target.rawOrderIndex,
               target.rawOrderIndex - currentIdx <= Self.nearbyPrefetchWindow,
               archive_entry_size_is_set(entry) != 0,
               let nearby = imageInfoByRawOrderIndex[currentIdx],
               nearby.byteSize > 0,
               rawCache.object(forKey: nearby.path as NSString) == nil,
               nearby.byteSize <= Self.nearbyPrefetchMaxBytes,
               remainingTotalBudgetLocked() >= Self.nearbyPrefetchMaxBytes,
               let validatedPath = try? ZIPArchive.validateAndNormalizeArchivePath(rawPath),
               validatedPath == nearby.path {
                let cap = min(Self.nearbyPrefetchMaxBytes, entryReadLimitLocked(for: nearby.path))
                if let data = try? LibArchiveReader.readCurrentEntryData(
                    archive: archive,
                    maxBytes: cap,
                    entryPath: nearby.path
                ) {
                    recordExtractedBytesLocked(UInt64(data.count), for: nearby.path)
                    rawCache.setObject(data as NSData, forKey: nearby.path as NSString, cost: max(1, data.count))
                    continue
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

    private func verifySourceUnchangedLocked() throws {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: rootURL.path) else {
            throw DocumentError.corruptedArchive("The archive has changed on disk. Reopen the document.")
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fileNumber = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        guard size == sourceFileSize,
              mtime == sourceModificationTimestamp,
              fileNumber == sourceFileNumber else {
            throw DocumentError.corruptedArchive("The archive has changed on disk. Reopen the document.")
        }
    }

    private func remainingTotalBudgetLocked() -> UInt64 {
        cumulativeExtractedBytes >= limits.maxTotalUncompressedSize
            ? 0
            : (limits.maxTotalUncompressedSize - cumulativeExtractedBytes)
    }

    private func entryReadLimitLocked(for path: String) -> UInt64 {
        if extractedUniquePaths.contains(path) {
            return limits.maxUncompressedEntrySize
        }
        return min(limits.maxUncompressedEntrySize, remainingTotalBudgetLocked())
    }

    private func recordExtractedBytesLocked(_ count: UInt64, for path: String) {
        if extractedUniquePaths.insert(path).inserted {
            let (sum, overflow) = cumulativeExtractedBytes.addingReportingOverflow(count)
            cumulativeExtractedBytes = overflow ? UInt64.max : sum
        }
    }

    private func resetStreamLocked() {
        if let streamArchive {
            LibArchiveReader.closeAndFree(streamArchive)
            self.streamArchive = nil
        }
        streamCursorRawIndex = 0
    }
}
