import Darwin
import Foundation
import zlib

public struct ZIPSecurityLimits: Sendable {
    public let maxEntryCount: Int
    public let maxCentralDirectorySize: UInt64
    public let maxUncompressedEntrySize: UInt64
    public let maxTotalUncompressedSize: UInt64
    public let maxCompressedEntrySize: UInt64
    public let maxCompressionRatio: Double
    public let maxTextCompressionRatio: Double
    public let ratioCheckMinUncompressedBytes: UInt64
    public let maxScanDurationSeconds: TimeInterval

    public init(
        maxEntryCount: Int = 50_000,
        maxCentralDirectorySize: UInt64 = 64 * 1024 * 1024,
        maxUncompressedEntrySize: UInt64 = 200 * 1024 * 1024,
        maxTotalUncompressedSize: UInt64 = 8 * 1024 * 1024 * 1024,
        maxCompressedEntrySize: UInt64? = nil,
        maxCompressionRatio: Double = 100.0,
        maxTextCompressionRatio: Double = 250.0,
        ratioCheckMinUncompressedBytes: UInt64 = 1_048_576,
        maxScanDurationSeconds: TimeInterval = 30.0
    ) {
        self.maxEntryCount = maxEntryCount
        self.maxCentralDirectorySize = maxCentralDirectorySize
        self.maxUncompressedEntrySize = maxUncompressedEntrySize
        self.maxTotalUncompressedSize = maxTotalUncompressedSize
        let defaultCompressedCap = maxUncompressedEntrySize.addingReportingOverflow(65_536).overflow
            ? UInt64(Int32.max)
            : (maxUncompressedEntrySize + 65_536)
        self.maxCompressedEntrySize = min(UInt64(Int32.max), maxCompressedEntrySize ?? defaultCompressedCap)
        self.maxCompressionRatio = maxCompressionRatio
        self.maxTextCompressionRatio = max(maxCompressionRatio, maxTextCompressionRatio)
        self.ratioCheckMinUncompressedBytes = ratioCheckMinUncompressedBytes
        self.maxScanDurationSeconds = max(0.0, maxScanDurationSeconds)
    }

    public func effectiveMaxCompressionRatio(forPath path: String) -> Double {
        let ext = (path as NSString).pathExtension.lowercased()
        let highlyCompressible: Set<String> = ["xhtml", "html", "htm", "xml", "opf", "ncx", "svg", "css", "txt", "json", "bmp", "tif", "tiff"]
        return highlyCompressible.contains(ext) ? maxTextCompressionRatio : maxCompressionRatio
    }

    public static let `default` = ZIPSecurityLimits()
}

public struct ZIPEntry: Sendable, Equatable {
    public let path: String
    public let compressionMethod: UInt16
    public let crc32: UInt32
    public let compressedSize: UInt64
    public let uncompressedSize: UInt64
    public let localHeaderOffset: UInt64
    public let isDirectory: Bool

    public init(
        path: String,
        compressionMethod: UInt16,
        crc32: UInt32,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        localHeaderOffset: UInt64,
        isDirectory: Bool
    ) {
        self.path = path
        self.compressionMethod = compressionMethod
        self.crc32 = crc32
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
        self.localHeaderOffset = localHeaderOffset
        self.isDirectory = isDirectory
    }
}

/// Hardened, read-only, zero-copy-index ZIP/ZIP64 archive reader using POSIX `pread` + `zlib`.
/// - Never writes to or modifies the source archive.
/// - Validates against path traversal, symlinks, ZIP bombs, oversized entries, and CRC-32 mismatches.
public final class ZIPArchive: @unchecked Sendable {
    public let url: URL
    public let fileSize: UInt64
    public let entries: [ZIPEntry]
    public let limits: ZIPSecurityLimits

    private let fd: Int32
    private let entryByPath: [String: ZIPEntry]
    private let entryByLowerPath: [String: ZIPEntry]

    public init(url: URL, limits: ZIPSecurityLimits = .default) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let descriptor = Darwin.open(resolved.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw DocumentError.fileNotFound(resolved.path)
        }

        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            Darwin.close(descriptor)
            throw DocumentError.corruptedArchive("Unable to stat archive \(resolved.lastPathComponent)")
        }

        let size = UInt64(max(0, st.st_size))
        self.url = resolved
        self.fd = descriptor
        self.fileSize = size
        self.limits = limits

        do {
            let parsedEntries = try Self.parseCentralDirectory(fd: descriptor, fileSize: size, limits: limits)
            self.entries = parsedEntries
            var exactMap: [String: ZIPEntry] = [:]
            var lowerMap: [String: ZIPEntry] = [:]
            exactMap.reserveCapacity(parsedEntries.count)
            lowerMap.reserveCapacity(parsedEntries.count)
            for entry in parsedEntries {
                // First-wins prevents ZIP duplicate-entry discrepancy attacks and matches CBZAssetProvider.
                if exactMap[entry.path] == nil {
                    exactMap[entry.path] = entry
                }
                let lower = entry.path.lowercased()
                if lowerMap[lower] == nil {
                    lowerMap[lower] = entry
                }
            }
            self.entryByPath = exactMap
            self.entryByLowerPath = lowerMap
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    deinit {
        Darwin.close(fd)
    }

    public func entry(for path: String) -> ZIPEntry? {
        let normalized = Self.normalizeLookupPath(path)
        if let exact = entryByPath[normalized] {
            return exact
        }
        return entryByLowerPath[normalized.lowercased()]
    }

    /// Finds an entry by filename (case-insensitive) at the archive root or inside a single top-level directory.
    public func entry(matchingFilenameCaseInsensitive filename: String) -> ZIPEntry? {
        let targetLower = filename.lowercased()
        if let rootMatch = entryByLowerPath[targetLower], !rootMatch.isDirectory {
            return rootMatch
        }
        return entries.first { entry in
            guard !entry.isDirectory,
                  !SupportedImageFormats.shouldIgnoreEntryPath(entry.path) else { return false }
            let components = entry.path.split(separator: "/")
            guard components.count <= 2, let last = components.last else { return false }
            return last.lowercased() == targetLower
        }
    }

    public func readEntryData(_ entry: ZIPEntry) throws -> Data {
        if entry.isDirectory {
            return Data()
        }
        guard entry.uncompressedSize <= limits.maxUncompressedEntrySize else {
            throw DocumentError.resourceLimitExceeded(
                "Entry '\(entry.path)' exceeds max size (\(entry.uncompressedSize) bytes)"
            )
        }
        guard entry.compressedSize <= limits.maxCompressedEntrySize else {
            throw DocumentError.resourceLimitExceeded(
                "Compressed entry '\(entry.path)' exceeds max size (\(entry.compressedSize) bytes)"
            )
        }

        // Read Local File Header (30 bytes)
        let lfh = try Self.preadBytes(fd: fd, offset: entry.localHeaderOffset, count: 30, fileSize: fileSize)
        guard lfh.readUInt32LE(at: 0) == 0x0403_4B50 else {
            throw DocumentError.corruptedArchive("Invalid local file header for '\(entry.path)'")
        }
        let lfhFlags = lfh.readUInt16LE(at: 6)
        if (lfhFlags & 0x0001) != 0 {
            throw DocumentError.drmProtected("Encrypted ZIP entry '\(entry.path)'")
        }

        let nameLen = UInt64(lfh.readUInt16LE(at: 26))
        let extraLen = UInt64(lfh.readUInt16LE(at: 28))
        let (step1, ov1) = entry.localHeaderOffset.addingReportingOverflow(30)
        let (step2, ov2) = step1.addingReportingOverflow(nameLen)
        let (dataOffset, ov3) = step2.addingReportingOverflow(extraLen)
        guard !ov1, !ov2, !ov3 else {
            throw DocumentError.corruptedArchive("Local file header offset overflow for '\(entry.path)'")
        }

        guard dataOffset <= fileSize, entry.compressedSize <= fileSize - dataOffset else {
            throw DocumentError.corruptedArchive("Entry '\(entry.path)' payload extends beyond archive end")
        }

        let compressedData = try Self.preadBytes(fd: fd, offset: dataOffset, count: Int(entry.compressedSize), fileSize: fileSize)
        let output: Data

        switch entry.compressionMethod {
        case 0: // Stored
            guard entry.compressedSize == entry.uncompressedSize else {
                throw DocumentError.corruptedArchive("Stored entry size mismatch for '\(entry.path)'")
            }
            guard UInt64(compressedData.count) <= limits.maxUncompressedEntrySize else {
                throw DocumentError.resourceLimitExceeded("Entry '\(entry.path)' exceeds size limit")
            }
            output = compressedData

        case 8: // Deflate
            output = try Self.inflateDeflate(
                compressedData,
                expectedUncompressedSize: entry.uncompressedSize,
                compressedSize: entry.compressedSize,
                entryPath: entry.path,
                limits: limits
            )
            guard UInt64(output.count) == entry.uncompressedSize else {
                throw DocumentError.corruptedArchive("Uncompressed size mismatch for '\(entry.path)'")
            }

        default:
            throw DocumentError.corruptedArchive("Unsupported ZIP compression method \(entry.compressionMethod) for '\(entry.path)'")
        }

        let computedCRC = CRC32.compute(output)

        guard computedCRC == entry.crc32 else {
            throw DocumentError.corruptedArchive("CRC-32 mismatch for '\(entry.path)'")
        }

        return output
    }

    // MARK: - Inflate with Strict Runtime Bomb Guard

    private static func inflateDeflate(
        _ compressed: Data,
        expectedUncompressedSize: UInt64,
        compressedSize: UInt64,
        entryPath: String,
        limits: ZIPSecurityLimits
    ) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw DocumentError.corruptedArchive("Failed to initialize zlib for '\(entryPath)'")
        }
        defer { inflateEnd(&stream) }

        var result = Data()
        if expectedUncompressedSize > 0 && expectedUncompressedSize <= 32 * 1024 * 1024 {
            result.reserveCapacity(Int(expectedUncompressedSize))
        }

        let chunkSize = 65_536
        var outBuffer = [UInt8](repeating: 0, count: chunkSize)

        try compressed.withUnsafeBytes { rawIn in
            guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else {
                // Empty compressed stream
                return
            }
            var inOffset = 0
            let maxInChunk = 64 * 1024 * 1024
            let initialChunk = min(maxInChunk, rawIn.count)
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inBase)
            stream.avail_in = uInt(initialChunk)
            inOffset = initialChunk

            while true {
                if stream.avail_in == 0 && inOffset < rawIn.count {
                    let nextChunk = min(maxInChunk, rawIn.count - inOffset)
                    stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inBase.advanced(by: inOffset))
                    stream.avail_in = uInt(nextChunk)
                    inOffset += nextChunk
                }

                let status: Int32 = outBuffer.withUnsafeMutableBytes { rawOut in
                    let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    let newTotal = UInt64(result.count) + UInt64(produced)
                    if newTotal > limits.maxUncompressedEntrySize {
                        throw DocumentError.resourceLimitExceeded(
                            "Decompressed entry '\(entryPath)' exceeds max limit (\(limits.maxUncompressedEntrySize) bytes)"
                        )
                    }
                    if newTotal >= limits.ratioCheckMinUncompressedBytes {
                        let denom = max(1.0, Double(compressedSize))
                        let ratio = Double(newTotal) / denom
                        let allowedRatio = limits.effectiveMaxCompressionRatio(forPath: entryPath)
                        if ratio > allowedRatio {
                            throw DocumentError.resourceLimitExceeded(
                                "Suspicious compression ratio (\(Int(ratio))x) in '\(entryPath)'"
                            )
                        }
                    }
                    result.append(outBuffer, count: produced)
                }

                if status == Z_STREAM_END {
                    break
                } else if status == Z_OK {
                    if stream.avail_in == 0 && inOffset >= rawIn.count && stream.avail_out > 0 {
                        throw DocumentError.corruptedArchive("Truncated deflate stream for '\(entryPath)'")
                    }
                } else {
                    throw DocumentError.corruptedArchive("Deflate error (\(status)) for '\(entryPath)'")
                }
            }
        }

        return result
    }

    // MARK: - Central Directory Parsing (ZIP + ZIP64)

    private static func parseCentralDirectory(
        fd: Int32,
        fileSize: UInt64,
        limits: ZIPSecurityLimits
    ) throws -> [ZIPEntry] {
        guard fileSize >= 22 else {
            throw DocumentError.corruptedArchive("File too small to be a ZIP archive")
        }

        let tailSize = Int(min(fileSize, 65_557))
        let tailOffset = fileSize - UInt64(tailSize)
        let tail = try preadBytes(fd: fd, offset: tailOffset, count: tailSize, fileSize: fileSize)

        var eocdLocalOffset: Int?
        var scan = tail.count - 22
        while scan >= 0 {
            if tail[scan] == 0x50,
               tail[scan + 1] == 0x4B,
               tail[scan + 2] == 0x05,
               tail[scan + 3] == 0x06 {
                let commentLen = Int(tail.readUInt16LE(at: scan + 20))
                if scan + 22 + commentLen == tail.count {
                    eocdLocalOffset = scan
                    break
                }
            }
            scan -= 1
        }

        guard let eocdIdx = eocdLocalOffset else {
            throw DocumentError.corruptedArchive("Missing End of Central Directory record")
        }

        let eocdAbsoluteOffset = tailOffset + UInt64(eocdIdx)
        let diskNumber = tail.readUInt16LE(at: eocdIdx + 4)
        let cdStartDisk = tail.readUInt16LE(at: eocdIdx + 6)
        if diskNumber != 0 || cdStartDisk != 0 {
            throw DocumentError.corruptedArchive("Multi-disk ZIP archives are not supported")
        }
        var totalEntries = UInt64(tail.readUInt16LE(at: eocdIdx + 10))
        var cdSize = UInt64(tail.readUInt32LE(at: eocdIdx + 12))
        var cdOffset = UInt64(tail.readUInt32LE(at: eocdIdx + 16))

        // Check ZIP64 Locator (20 bytes immediately preceding EOCD)
        if totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocdAbsoluteOffset >= 20 else {
                throw DocumentError.corruptedArchive("Invalid ZIP64 locator offset")
            }
            let locOffset = eocdAbsoluteOffset - 20
            let loc = try preadBytes(fd: fd, offset: locOffset, count: 20, fileSize: fileSize)
            guard loc.readUInt32LE(at: 0) == 0x0706_4B50 else {
                throw DocumentError.corruptedArchive("Missing ZIP64 End of Central Directory Locator")
            }
            let z64EOCDOffset = loc.readUInt64LE(at: 8)
            let z64 = try preadBytes(fd: fd, offset: z64EOCDOffset, count: 56, fileSize: fileSize)
            guard z64.readUInt32LE(at: 0) == 0x0606_4B50 else {
                throw DocumentError.corruptedArchive("Invalid ZIP64 End of Central Directory Record")
            }
            let z64Disk = z64.readUInt32LE(at: 16)
            let z64CDDisk = z64.readUInt32LE(at: 20)
            if z64Disk != 0 || z64CDDisk != 0 {
                throw DocumentError.corruptedArchive("Multi-disk ZIP64 archives are not supported")
            }
            totalEntries = z64.readUInt64LE(at: 32)
            cdSize = z64.readUInt64LE(at: 40)
            cdOffset = z64.readUInt64LE(at: 48)
        }

        guard totalEntries <= UInt64(limits.maxEntryCount) else {
            throw DocumentError.resourceLimitExceeded("Archive contains too many entries (\(totalEntries))")
        }
        guard cdSize <= limits.maxCentralDirectorySize else {
            throw DocumentError.resourceLimitExceeded(
                "Central directory size (\(cdSize) bytes) exceeds limit (\(limits.maxCentralDirectorySize) bytes)"
            )
        }
        guard cdOffset <= fileSize, cdSize <= fileSize - cdOffset else {
            throw DocumentError.corruptedArchive("Central directory extends beyond archive bounds")
        }

        let cdData = try preadBytes(fd: fd, offset: cdOffset, count: Int(cdSize), fileSize: fileSize)
        var cursor = 0
        var entries: [ZIPEntry] = []
        var totalDeclaredUncompressed: UInt64 = 0
        let startedAt = Date()
        entries.reserveCapacity(min(Int(totalEntries), 4_096))

        while cursor < cdData.count {
            if entries.count > 0 && entries.count & 63 == 0,
               Date().timeIntervalSince(startedAt) > limits.maxScanDurationSeconds {
                throw DocumentError.resourceLimitExceeded(
                    "Archive scan exceeded time limit (\(Int(limits.maxScanDurationSeconds))s)"
                )
            }
            guard entries.count < limits.maxEntryCount else {
                throw DocumentError.resourceLimitExceeded("Archive exceeds max entry limit (\(limits.maxEntryCount))")
            }
            guard cursor + 46 <= cdData.count else {
                throw DocumentError.corruptedArchive("Truncated central directory header")
            }
            guard cdData.readUInt32LE(at: cursor) == 0x0201_4B50 else {
                throw DocumentError.corruptedArchive("Invalid central directory signature")
            }

            let versionMadeBy = cdData.readUInt16LE(at: cursor + 4)
            let gpFlag = cdData.readUInt16LE(at: cursor + 8)
            let method = cdData.readUInt16LE(at: cursor + 10)
            let crc = cdData.readUInt32LE(at: cursor + 16)
            var compSize = UInt64(cdData.readUInt32LE(at: cursor + 20))
            var uncompSize = UInt64(cdData.readUInt32LE(at: cursor + 24))
            let nameLen = Int(cdData.readUInt16LE(at: cursor + 28))
            let extraLen = Int(cdData.readUInt16LE(at: cursor + 30))
            let commentLen = Int(cdData.readUInt16LE(at: cursor + 32))
            let externalAttrs = cdData.readUInt32LE(at: cursor + 38)
            var localOffset = UInt64(cdData.readUInt32LE(at: cursor + 42))

            let varStart = cursor + 46
            let varEnd = varStart + nameLen + extraLen + commentLen
            guard varEnd <= cdData.count else {
                throw DocumentError.corruptedArchive("Central directory entry overruns buffer")
            }

            let nameData = cdData.subdata(in: varStart..<(varStart + nameLen))
            let rawName = Self.decodeEntryName(nameData, isUTF8: (gpFlag & 0x0800) != 0)
            guard let rawName else {
                throw DocumentError.corruptedArchive("Unreadable entry filename")
            }

            // Parse ZIP64 extra field if needed and ensure sentinel values were actually resolved.
            if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                let extraSlice = cdData.subdata(in: (varStart + nameLen)..<(varStart + nameLen + extraLen))
                parseZIP64Extra(extraSlice, uncompressed: &uncompSize, compressed: &compSize, offset: &localOffset)
                if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                    throw DocumentError.corruptedArchive("Incomplete ZIP64 extra field for '\(rawName)'")
                }
            }

            if (gpFlag & 0x0001) != 0 {
                throw DocumentError.drmProtected("Encrypted ZIP entry '\(rawName)'")
            }

            // Reject symbolic links (Unix host OS 3 or OSX 19 with S_IFLNK 0o120000)
            let hostOS = versionMadeBy >> 8
            if hostOS == 3 || hostOS == 19 {
                let unixMode = (externalAttrs >> 16) & 0o170000
                if unixMode == 0o120000 {
                    throw DocumentError.symlinkRejected(rawName)
                }
            }

            let isDir = rawName.hasSuffix("/")
            let validatedPath = try validateAndNormalizeArchivePath(rawName)

            if !isDir {
                guard !validatedPath.isEmpty else {
                    throw DocumentError.corruptedArchive("Archive contains entry with empty normalized path")
                }
                guard uncompSize <= limits.maxUncompressedEntrySize else {
                    throw DocumentError.resourceLimitExceeded("Entry '\(validatedPath)' exceeds max size (\(uncompSize) bytes)")
                }
                guard compSize <= limits.maxCompressedEntrySize else {
                    throw DocumentError.resourceLimitExceeded("Compressed entry '\(validatedPath)' exceeds max size (\(compSize) bytes)")
                }
                let (nextTotal, overflow) = totalDeclaredUncompressed.addingReportingOverflow(uncompSize)
                if overflow || nextTotal > limits.maxTotalUncompressedSize {
                    throw DocumentError.resourceLimitExceeded(
                        "Archive total uncompressed size exceeds limit (\(limits.maxTotalUncompressedSize) bytes)"
                    )
                }
                totalDeclaredUncompressed = nextTotal
                if uncompSize >= limits.ratioCheckMinUncompressedBytes {
                    let ratio = Double(uncompSize) / max(1.0, Double(compSize))
                    let allowedRatio = limits.effectiveMaxCompressionRatio(forPath: validatedPath)
                    if ratio > allowedRatio {
                        throw DocumentError.resourceLimitExceeded("Suspicious compression ratio in '\(validatedPath)'")
                    }
                }
            }

            entries.append(
                ZIPEntry(
                    path: validatedPath,
                    compressionMethod: method,
                    crc32: crc,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localOffset,
                    isDirectory: isDir
                )
            )

            cursor = varEnd
        }

        return entries
    }

    private static func parseZIP64Extra(
        _ extra: Data,
        uncompressed: inout UInt64,
        compressed: inout UInt64,
        offset: inout UInt64
    ) {
        var pos = 0
        while pos + 4 <= extra.count {
            let headerID = extra.readUInt16LE(at: pos)
            let fieldSize = Int(extra.readUInt16LE(at: pos + 2))
            let bodyStart = pos + 4
            let bodyEnd = bodyStart + fieldSize
            guard bodyEnd <= extra.count else { break }

            if headerID == 0x0001 {
                var fPos = bodyStart
                if uncompressed == 0xFFFF_FFFF && fPos + 8 <= bodyEnd {
                    uncompressed = extra.readUInt64LE(at: fPos)
                    fPos += 8
                }
                if compressed == 0xFFFF_FFFF && fPos + 8 <= bodyEnd {
                    compressed = extra.readUInt64LE(at: fPos)
                    fPos += 8
                }
                if offset == 0xFFFF_FFFF && fPos + 8 <= bodyEnd {
                    offset = extra.readUInt64LE(at: fPos)
                }
                return
            }
            pos = bodyEnd
        }
    }

    // MARK: - Path Validation

    public static func validateAndNormalizeArchivePath(_ rawPath: String) throws -> String {
        if rawPath.contains("\0") {
            throw DocumentError.pathTraversalDetected(rawPath)
        }
        if rawPath.hasPrefix("/") || rawPath.hasPrefix("\\") {
            throw DocumentError.pathTraversalDetected(rawPath)
        }
        if rawPath.contains("\\") {
            throw DocumentError.pathTraversalDetected(rawPath)
        }
        // Reject Windows drive letters like C:... while allowing valid POSIX filenames like "1: Cover.jpg".
        if rawPath.count >= 2 {
            let first = rawPath[rawPath.startIndex]
            let second = rawPath[rawPath.index(after: rawPath.startIndex)]
            if second == ":", let scalar = first.unicodeScalars.first, first.unicodeScalars.count == 1,
               ((scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)) {
                throw DocumentError.pathTraversalDetected(rawPath)
            }
        }

        let trimmed = rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        var normalized: [String] = []
        for part in parts {
            let segment = String(part)
            if segment == ".." {
                throw DocumentError.pathTraversalDetected(rawPath)
            }
            if segment.isEmpty || segment == "." {
                continue
            }
            normalized.append(segment)
        }
        return normalized.joined(separator: "/")
    }

    private static func decodeEntryName(_ data: Data, isUTF8: Bool) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if isUTF8 {
            return String(data: data, encoding: .isoLatin1)
        }
        if let shiftJIS = String(data: data, encoding: .shiftJIS) {
            return shiftJIS
        }
        // DOS CP437 fallback for legacy ZIP archives.
        let cfEncoding = CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)
        let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        if let cp437 = String(data: data, encoding: String.Encoding(rawValue: nsEncoding)) {
            return cp437
        }
        return String(data: data, encoding: .isoLatin1)
    }

    public static func normalizeLookupPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        var stack: [String] = []
        for part in parts {
            let s = String(part)
            if s == "." { continue }
            if s == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(s)
            }
        }
        return stack.joined(separator: "/")
    }

    private static func preadBytes(fd: Int32, offset: UInt64, count: Int, fileSize: UInt64) throws -> Data {
        guard count >= 0, offset <= fileSize, UInt64(count) <= fileSize - offset else {
            throw DocumentError.corruptedArchive("Attempted read past end of archive")
        }
        if count == 0 { return Data() }

        var data = Data(count: count)
        let bytesRead = data.withUnsafeMutableBytes { buf -> Int in
            guard let ptr = buf.baseAddress else { return -1 }
            var total = 0
            while total < count {
                let n = Darwin.pread(fd, ptr.advanced(by: total), count - total, off_t(offset) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if n == 0 {
                    return total
                }
                total += n
            }
            return total
        }
        guard bytesRead == count else {
            throw DocumentError.corruptedArchive("Failed reading archive bytes")
        }
        return data
    }
}

private extension Data {
    func readUInt16LE(at index: Int) -> UInt16 {
        let b0 = UInt16(self[index])
        let b1 = UInt16(self[index + 1]) << 8
        return b0 | b1
    }

    func readUInt32LE(at index: Int) -> UInt32 {
        let b0 = UInt32(self[index])
        let b1 = UInt32(self[index + 1]) << 8
        let b2 = UInt32(self[index + 2]) << 16
        let b3 = UInt32(self[index + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    func readUInt64LE(at index: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(at: index))
        let hi = UInt64(readUInt32LE(at: index + 4)) << 32
        return lo | hi
    }
}
