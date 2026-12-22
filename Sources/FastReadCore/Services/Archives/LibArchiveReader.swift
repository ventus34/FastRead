import CLibArchive
import Foundation

public struct LibArchiveEntryInfo: Sendable, Equatable {
    public let path: String
    public let rawOrderIndex: Int
    public let byteSize: UInt64
    public let isDirectory: Bool
}

/// Hardened, read-only reader for CBR (RAR/RAR5) and CB7 (7-Zip) archives powered by macOS `libarchive.2`.
/// Validates path traversal, symlinks, encryption, entry counts, and decompressed payload size limits.
public enum LibArchiveReader {
    public struct ScanResult: Sendable {
        public let entries: [LibArchiveEntryInfo]
        public let comicInfoData: Data?
    }

    public static func scan(url: URL, limits: ZIPSecurityLimits = .default) throws -> ScanResult {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: resolved.path) else {
            throw DocumentError.fileNotFound(resolved.path)
        }

        let archive = try openReadArchive(path: resolved.path)
        defer { closeAndFree(archive) }

        var scanned: [LibArchiveEntryInfo] = []
        var seenPaths = Set<String>()
        var rawIndex = 0
        var totalDeclaredBytes: UInt64 = 0
        var comicInfoData: Data?
        let startedAt = Date()

        while true {
            if Date().timeIntervalSince(startedAt) > limits.maxScanDurationSeconds {
                throw DocumentError.resourceLimitExceeded(
                    "Archive scan exceeded time limit (\(Int(limits.maxScanDurationSeconds))s)"
                )
            }

            var entryPtr: OpaquePointer?
            let rc = archive_read_next_header(archive, &entryPtr)
            if rc == FR_ARCHIVE_EOF {
                break
            }
            guard rc == FR_ARCHIVE_OK || rc == FR_ARCHIVE_WARN else {
                let err = errorMessage(from: archive)
                if archive_read_has_encrypted_entries(archive) > 0 {
                    throw DocumentError.drmProtected("Encrypted archive: \(err)")
                }
                throw DocumentError.corruptedArchive("Unable to read archive header: \(err)")
            }
            guard let entry = entryPtr else { break }
            // Count every header (including directories and duplicate paths) against maxEntryCount.
            guard rawIndex < limits.maxEntryCount else {
                throw DocumentError.resourceLimitExceeded("Archive exceeds max entry limit (\(limits.maxEntryCount))")
            }


            if archive_read_has_encrypted_entries(archive) > 0 || archive_entry_is_encrypted(entry) > 0 {
                throw DocumentError.drmProtected("Archive contains encrypted entries")
            }

            let rawPath = entryPath(entry)
            let fileType = archive_entry_filetype(entry) & FR_AE_IFMT
            if fileType == FR_AE_IFLNK || archive_entry_symlink(entry) != nil {
                throw DocumentError.symlinkRejected(rawPath)
            }

            let isDir = (fileType == FR_AE_IFDIR) || rawPath.hasSuffix("/")
            let validatedPath = try ZIPArchive.validateAndNormalizeArchivePath(rawPath)
            let declaredSize = archive_entry_size_is_set(entry) != 0 ? max(Int64(0), archive_entry_size(entry)) : 0
            let byteSize = UInt64(declaredSize)

            if !isDir {
                guard !validatedPath.isEmpty else {
                    throw DocumentError.corruptedArchive("Archive contains entry with empty normalized path")
                }
                guard byteSize <= limits.maxUncompressedEntrySize else {
                    throw DocumentError.resourceLimitExceeded(
                        "Entry '\(validatedPath)' exceeds max size (\(byteSize) bytes)"
                    )
                }

                if seenPaths.insert(validatedPath).inserted {
                    let (nextTotal, overflow) = totalDeclaredBytes.addingReportingOverflow(byteSize)
                    if overflow || nextTotal > limits.maxTotalUncompressedSize {
                        throw DocumentError.resourceLimitExceeded(
                            "Archive total uncompressed size exceeds limit (\(limits.maxTotalUncompressedSize) bytes)"
                        )
                    }
                    totalDeclaredBytes = nextTotal
                    scanned.append(
                        LibArchiveEntryInfo(
                            path: validatedPath,
                            rawOrderIndex: rawIndex,
                            byteSize: byteSize,
                            isDirectory: false
                        )
                    )

                    if comicInfoData == nil, isComicInfoPath(validatedPath), byteSize <= 2 * 1024 * 1024 {
                        var readCompleted = false
                        do {
                            comicInfoData = try readCurrentEntryData(archive: archive, maxBytes: 2 * 1024 * 1024, entryPath: validatedPath)
                            readCompleted = true
                        } catch let error as DocumentError {
                            switch error {
                            case .drmProtected, .resourceLimitExceeded:
                                throw error
                            default:
                                break
                            }
                        }
                        if readCompleted {
                            rawIndex += 1
                            continue
                        }
                    }
                }
            }

            let skipRC = archive_read_data_skip(archive)
            if skipRC == FR_ARCHIVE_FATAL || skipRC == FR_ARCHIVE_FAILED {
                let err = errorMessage(from: archive)
                if archive_read_has_encrypted_entries(archive) > 0 {
                    throw DocumentError.drmProtected("Encrypted archive: \(err)")
                }
                throw DocumentError.corruptedArchive("Failed skipping archive entry '\(validatedPath)': \(err)")
            }
            rawIndex += 1
        }

        return ScanResult(entries: scanned, comicInfoData: comicInfoData)
    }

    static func openReadArchive(path: String) throws -> OpaquePointer {
        guard let a = archive_read_new() else {
            throw DocumentError.corruptedArchive("Failed to allocate libarchive reader")
        }
        // Only register RAR/RAR5/7-Zip formats (their internal codecs are decoded directly without wrapping filters).
        archive_read_support_format_rar(a)
        archive_read_support_format_rar5(a)
        archive_read_support_format_7zip(a)

        let rc = path.withCString { cPath in
            archive_read_open_filename(a, cPath, 65_536)
        }
        if rc != FR_ARCHIVE_OK && rc != FR_ARCHIVE_WARN {
            let msg = errorMessage(from: a)
            archive_read_free(a)
            throw DocumentError.corruptedArchive("Unable to open archive: \(msg)")
        }
        return a
    }

    static func closeAndFree(_ archive: OpaquePointer) {
        _ = archive_read_close(archive)
        _ = archive_read_free(archive)
    }

    static func readCurrentEntryData(
        archive: OpaquePointer,
        maxBytes: UInt64,
        entryPath: String
    ) throws -> Data {
        var result = Data()
        let chunkSize = 65_536
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while true {
            let n = buffer.withUnsafeMutableBytes { rawBuf in
                archive_read_data(archive, rawBuf.baseAddress, chunkSize)
            }
            if n == 0 {
                break
            }
            if n < 0 {
                let msg = errorMessage(from: archive)
                if archive_read_has_encrypted_entries(archive) > 0 {
                    throw DocumentError.drmProtected("Encrypted archive entry '\(entryPath)'")
                }
                throw DocumentError.corruptedArchive("Failed reading entry '\(entryPath)': \(msg)")
            }
            let newTotal = UInt64(result.count) + UInt64(n)
            guard newTotal <= maxBytes else {
                throw DocumentError.resourceLimitExceeded(
                    "Decompressed entry '\(entryPath)' exceeds max limit (\(maxBytes) bytes)"
                )
            }
            result.append(buffer, count: Int(n))
        }
        return result
    }

    static func entryPath(_ entry: OpaquePointer) -> String {
        if let utf8 = archive_entry_pathname_utf8(entry) {
            return String(cString: utf8)
        }
        if let raw = archive_entry_pathname(entry) {
            return String(cString: raw)
        }
        return ""
    }

    static func errorMessage(from archive: OpaquePointer) -> String {
        if let cStr = archive_error_string(archive) {
            return String(cString: cStr)
        }
        return "Unknown archive error"
    }

    private static func isComicInfoPath(_ normalizedPath: String) -> Bool {
        let components = normalizedPath.split(separator: "/")
        guard components.count <= 2, let last = components.last else { return false }
        return last.lowercased() == "comicinfo.xml"
    }
}
